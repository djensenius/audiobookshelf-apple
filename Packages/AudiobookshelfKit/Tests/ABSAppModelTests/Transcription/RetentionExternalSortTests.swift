import Darwin
import Foundation
import Testing

@testable import ABSAppModel

private typealias Sort = RetentionExternalSort
private typealias ScratchStorage = RetentionScratchStorage
private typealias ScratchFiles = RetentionScratchFiles
private struct SortFixtureError: Error {}

private final class ReleasedBuffers: @unchecked Sendable {
    private let lock = NSLock()
    private var released = 0

    func recordRelease() {
        lock.lock()
        defer { lock.unlock() }
        released += 1
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return released
    }
}

@Suite(.timeLimit(.minutes(1))) struct RetentionExternalSortTests {
    private func withDirectory(_ body: (URL, Int32) throws -> Void) throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("external-sort-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer {
            do { try FileManager.default.removeItem(at: url) } catch {
                Issue.record("Fixture cleanup failed: \(error)")
            }
        }
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw SortFixtureError() }
        defer { if close(fd) != 0 { Issue.record("Fixture directory close failed") } }
        try body(url, fd)
    }

    private func underlying(_ error: any Error) -> any Error {
        if let failure = error as? ScratchFiles.Failure, let cause = failure.cause {
            return underlying(cause)
        }
        return error
    }

    private func records(_ count: Int) -> [Data] {
        (0..<count).map { index in
            let value = (index * 37 + 13) % 29
            return Data([UInt8(value / 256), UInt8(value % 256)])
        }
    }

    private func run(
        _ input: [Data], url: URL, directory: Int32, runRecords: Int = 3,
        limit: Int64 = ScratchStorage.maximumLength, hooks: Sort.Hooks = .init(),
        provisional: (Data) throws -> Void
    ) throws {
        var index = 0
        try Sort.sort(
            directory: directory, directoryURL: url, recordLength: 2, runRecords: runRecords,
            limit: limit, hooks: hooks,
            next: {
                guard index < input.count else { return nil }
                defer { index += 1 }
                return input[index]
            }, provisional: provisional)
    }

    @Test(arguments: [0, 1, 3, 4, 17, 103])
    func generatedMultisetAndOrderAcrossPasses(count: Int) throws {
        try withDirectory { url, directory in
            let input = records(count)
            var output: [Data] = []
            var passes = 0
            var hooks = Sort.Hooks()
            hooks.seam = { seam, _, storage in
                if case .merge = seam { passes += 1 }
                let total = try storage.length(of: .first) + storage.length(of: .second)
                #expect(total <= Int64(count * 34 * 2))
            }
            try run(input, url: url, directory: directory, hooks: hooks) { output.append($0) }
            #expect(output == input.sorted { $0.lexicographicallyPrecedes($1) })
            if count == 103 { #expect(passes >= 5) }
            #expect(Sort.maximumRunRecords == 128)
            #expect(Sort.maximumRecordLength == 256)
            let names = try FileManager.default.contentsOfDirectory(atPath: url.path)
            #expect(names.isEmpty)
        }
    }

    @Test(arguments: [1, Sort.maximumRunRecords])
    func runCapacityBoundariesPreserveMultiset(runRecords: Int) throws {
        try withDirectory { url, directory in
            let input = records(300)
            var output: [Data] = []
            var passes = 0
            var hooks = Sort.Hooks()
            hooks.seam = { seam, _, _ in
                if case .merge = seam { passes += 1 }
            }
            try run(input, url: url, directory: directory, runRecords: runRecords, hooks: hooks) { output.append($0) }
            #expect(output == input.sorted { $0.lexicographicallyPrecedes($1) })
            #expect(passes == (runRecords == 1 ? 9 : 2))
        }
    }

    @Test func initialRunDoesNotRetainProducerBackingBuffers() throws {
        try withDirectory { url, directory in
            let recordCount = 32
            let recordSize = Sort.maximumRecordLength
            let backingSize = 262_144
            let released = ReleasedBuffers()
            var produced = 0
            var consumed = 0
            try Sort.sort(
                directory: directory, directoryURL: url, recordLength: recordSize,
                next: {
                    // This is checked while the first run is still filling, not after its flush.
                    #expect(released.count == produced)
                    guard produced < recordCount else { return nil }
                    let bytes = UnsafeMutableRawPointer.allocate(byteCount: backingSize, alignment: 1)
                    bytes.initializeMemory(as: UInt8.self, repeating: UInt8(recordCount - produced), count: backingSize)
                    let owner = Data(
                        bytesNoCopy: bytes, count: backingSize,
                        deallocator: .custom { pointer, _ in
                            pointer.deallocate()
                            released.recordRelease()
                        })
                    let slice = owner[1024..<(1024 + recordSize)]
                    #expect(released.count == produced)
                    produced += 1
                    return slice
                },
                provisional: { value in
                    consumed += 1
                    #expect(value == Data(repeating: UInt8(consumed), count: recordSize))
                })
            #expect(produced == recordCount)
            #expect(consumed == recordCount)
            #expect(released.count == recordCount)
        }
    }

    @Test(arguments: [0, 1, 2, 3, 4, 5, 6, 7])
    func damageAtPassSeamsFailsClosed(kind: Int) throws {
        try withDirectory { url, directory in
            var mutated = false
            var callbacks = 0
            var stale: Data?
            var hooks = Sort.Hooks()
            hooks.seam = { seam, file, storage in
                guard !mutated else { return }
                if kind == 6, case .initial = seam {
                    stale = try storage.read(file, offset: 0, count: 34)
                    return
                }
                if kind == 6, case .merge = seam, file != .first { return }
                if (kind < 2 || kind >= 4), case .merge = seam {
                    mutated = true
                } else if (kind == 2 || kind == 3), case .initial = seam {
                    mutated = true
                } else {
                    return
                }
                switch kind {
                case 0:
                    try storage.truncate(file, to: try storage.length(of: file) - 1)
                case 1:
                    try storage.write(file, offset: 0, bytes: Data([255]))
                case 2:
                    // Copying a complete tagged slot duplicates a record but not its index binding.
                    let slot = try storage.read(file, offset: 0, count: 34)
                    try storage.write(file, offset: 34, bytes: slot)
                case 3:
                    let first = try storage.read(file, offset: 0, count: 34)
                    let second = try storage.read(file, offset: 34, count: 34)
                    try storage.write(file, offset: 0, bytes: second)
                    try storage.write(file, offset: 34, bytes: first)
                case 4:
                    // Damage the consumed source before it is discarded.
                    try storage.write(.first, offset: 0, bytes: Data([255]))
                case 5:
                    // A valid source slot cannot be replayed as a destination pass slot.
                    let oldSlot = try storage.read(.first, offset: 0, count: 34)
                    try storage.write(file, offset: 0, bytes: oldSlot)
                case 6:
                    // Same file and slot, but from pass zero rather than pass two.
                    try storage.write(file, offset: 0, bytes: try #require(stale))
                default:
                    let oldTagByte = try storage.read(file, offset: 2, count: 1)
                    try storage.write(file, offset: 2, bytes: Data([oldTagByte[0] ^ 1]))
                }
            }
            do {
                try run(records(17), url: url, directory: directory, hooks: hooks) { _ in callbacks += 1 }
                Issue.record("Expected corruption failure")
            } catch {
                #expect(underlying(error) as? Sort.Error == .corrupt)
            }
            #expect(mutated)
            #expect(callbacks == 0)
            let names = try FileManager.default.contentsOfDirectory(atPath: url.path)
            #expect(names.isEmpty)
        }
    }

    @Test func combinedCapFailureClosesBothFilesBeforeAnyCallback() throws {
        try withDirectory { url, directory in
            #expect(ScratchStorage.maximumLength == 1_073_741_824)
            let input = records(12)
            var closes = 0
            var callbacks = 0
            var hooks = Sort.Hooks()
            hooks.storage.didClose = { _, result in
                #expect(result == 0)
                closes += 1
            }
            do {
                try run(input, url: url, directory: directory, limit: Int64(input.count * 34 * 2 - 1), hooks: hooks) {
                    _ in callbacks += 1
                }
                Issue.record("Expected cap failure")
            } catch {
                #expect(underlying(error) as? ScratchStorage.Error == .limit)
            }
            #expect(closes == 2)
            #expect(callbacks == 0)
            var result: [Data] = []
            try run(input, url: url, directory: directory, limit: Int64(input.count * 34 * 2)) {
                result.append($0)
            }
            #expect(result == input.sorted { $0.lexicographicallyPrecedes($1) })
        }
    }

    @Test func producerAndProvisionalErrorsCloseBothFiles() throws {
        try withDirectory { url, directory in
            for failProducer in [true, false] {
                var closes = 0
                var calls = 0
                var hooks = Sort.Hooks()
                hooks.storage.didClose = { _, result in
                    #expect(result == 0)
                    closes += 1
                }
                do {
                    try Sort.sort(
                        directory: directory, directoryURL: url, recordLength: 2, hooks: hooks,
                        next: {
                            if failProducer { throw SortFixtureError() }
                            calls += 1
                            return calls == 1 ? Data([0, 1]) : nil
                        },
                        provisional: { _ in throw SortFixtureError() })
                    Issue.record("Expected callback failure")
                } catch {
                    #expect(underlying(error) is SortFixtureError)
                }
                #expect(closes == 2)
            }
        }
    }

    @Test func protectionFailureNeverCallsProducer() throws {
        try withDirectory { url, directory in
            var hooks = Sort.Hooks()
            var calls = 0
            var closes = 0
            hooks.storage.fileFailure = { file, operation in file == .second && operation == .getProtection }
            hooks.storage.didClose = { _, result in
                #expect(result == 0)
                closes += 1
            }
            do {
                try Sort.sort(
                    directory: directory, directoryURL: url, recordLength: 2, hooks: hooks,
                    next: {
                        calls += 1; return nil
                    }, provisional: { _ in calls += 1 })
                Issue.record("Expected protection failure")
            } catch let outer as ScratchFiles.Failure {
                let inner = try #require(outer.cause as? ScratchFiles.Failure)
                #expect(inner.phase == .protection)
            }
            #expect(calls == 0)
            #expect(closes == 2)
        }
    }

    @Test(arguments: [ScratchStorage.IO.read, .write, .truncate])
    fileprivate func injectedIOFailuresCloseBothFiles(operation: ScratchStorage.IO) throws {
        try withDirectory { url, directory in
            var closes = 0
            var failed = false
            var hooks = Sort.Hooks()
            hooks.storage.action = { current in
                if current == operation, !failed {
                    failed = true
                    return .fail
                }
                return .proceed
            }
            hooks.storage.didClose = { _, result in
                #expect(result == 0)
                closes += 1
            }
            do {
                try run(records(17), url: url, directory: directory, hooks: hooks) { _ in }
                Issue.record("Expected I/O failure")
            } catch {
                #expect(underlying(error) as? ScratchStorage.Error == .io)
            }
            #expect(failed)
            #expect(closes == 2)
            let names = try FileManager.default.contentsOfDirectory(atPath: url.path)
            #expect(names.isEmpty)
        }
    }

    @Test func closeFailureInvalidatesProvisionalCallbacks() throws {
        try withDirectory { url, directory in
            var output: [Data] = []
            var closes = 0
            var hooks = Sort.Hooks()
            hooks.storage.fileFailure = { file, operation in file == .first && operation == .close }
            hooks.storage.didClose = { _, result in
                #expect(result == 0)
                closes += 1
            }
            do {
                try run(records(7), url: url, directory: directory, hooks: hooks) { output.append($0) }
                Issue.record("Expected close failure")
            } catch let failure as ScratchFiles.Failure {
                #expect(failure.cleanup == [.close])
            }
            #expect(output.count == 7)  // These values must be discarded.
            #expect(closes == 2)
        }
    }

    @Test func everyOutputReadChecksItsTagAfterThePreScan() throws {
        try withDirectory { url, directory in
            var retained: ScratchStorage.Storage?
            var callbacks = 0
            var closes = 0
            var hooks = Sort.Hooks()
            hooks.seam = { _, _, storage in retained = storage }
            hooks.storage.didClose = { _, result in
                #expect(result == 0)
                closes += 1
            }
            do {
                try run(records(7), url: url, directory: directory, runRecords: 10, hooks: hooks) { _ in
                    callbacks += 1
                    if callbacks == 1 {
                        let storage = try #require(retained)
                        try storage.write(.first, offset: 34, bytes: Data([255]))
                    }
                }
                Issue.record("Expected corrupted output failure")
            } catch {
                #expect(underlying(error) as? Sort.Error == .corrupt)
            }
            #expect(callbacks == 1)  // The callback's first value is provisional too.
            #expect(closes == 2)
        }
    }

    @Test func boundsAndInvalidRecordAreRejected() throws {
        try withDirectory { url, directory in
            for (recordLength, runRecords) in [
                (0, 1), (Sort.maximumRecordLength + 1, 1), (1, 0), (1, Sort.maximumRunRecords + 1),
            ] {
                do {
                    try Sort.sort(
                        directory: directory, directoryURL: url, recordLength: recordLength, runRecords: runRecords,
                        next: { nil }, provisional: { _ in Issue.record("Unexpected callback") })
                    Issue.record("Expected invalid configuration")
                } catch {
                    #expect(underlying(error) as? Sort.Error == .invalid)
                }
            }
            var closes = 0
            var hooks = Sort.Hooks()
            hooks.storage.didClose = { _, result in
                #expect(result == 0)
                closes += 1
            }
            do {
                try run([Data([1])], url: url, directory: directory, hooks: hooks) { _ in
                    Issue.record("Unexpected callback")
                }
                Issue.record("Expected invalid record")
            } catch {
                #expect(underlying(error) as? Sort.Error == .invalid)
            }
            #expect(closes == 2)
        }
    }

    @Test func shortIOAndInterruptionsStillSortExactly() throws {
        try withDirectory { url, directory in
            var reads = 0
            var writes = 0
            var hooks = Sort.Hooks()
            hooks.storage.action = { operation in
                switch operation {
                case .read:
                    reads += 1
                    return reads == 1 ? .interrupt : .short(7)
                case .write:
                    writes += 1
                    return writes == 1 ? .interrupt : .short(7)
                case .truncate:
                    return .proceed
                }
            }
            let input = records(17)
            var output: [Data] = []
            try run(input, url: url, directory: directory, hooks: hooks) { output.append($0) }
            #expect(output == input.sorted { $0.lexicographicallyPrecedes($1) })
            #expect(reads > 2)
            #expect(writes > 2)
        }
    }

    @Test func protectionAndCleanupFailureNeverCallProducer() throws {
        try withDirectory { url, directory in
            var hooks = Sort.Hooks()
            var calls = 0
            hooks.storage.fileFailure = { file, operation in
                file == .second && (operation == .unlink || operation == .cleanupUnlink)
            }
            do {
                try Sort.sort(
                    directory: directory, directoryURL: url, recordLength: 2, hooks: hooks,
                    next: {
                        calls += 1; return nil
                    }, provisional: { _ in calls += 1 })
                Issue.record("Expected cleanup failure")
            } catch let outer as ScratchFiles.Failure {
                let inner = try #require(outer.cause as? ScratchFiles.Failure)
                #expect(inner.cleanup == [.unlink])
                #expect(inner.unresolvedName != nil)
            }
            #expect(calls == 0)
        }
    }
}
