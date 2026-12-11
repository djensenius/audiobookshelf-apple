import Darwin
import Foundation
import Testing

@testable import ABSAppModel

private typealias Storage = RetentionScratchStorage
private typealias Files = RetentionScratchFiles
private struct StorageTestError: Error {}

@Suite(.timeLimit(.minutes(1))) struct RetentionScratchStorageTests {
    private func withDirectory(_ body: (URL, Int32) throws -> Void) throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("scratch-storage-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer {
            do { try FileManager.default.removeItem(at: url) } catch {
                Issue.record("Fixture cleanup failed: \(error)")
            }
        }
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw StorageTestError() }
        defer { if close(fd) != 0 { Issue.record("Fixture directory close failed") } }
        try body(url, fd)
    }

    private func underlying(_ error: any Error) -> (any Error) {
        if let fileError = error as? Files.Failure, let cause = fileError.cause {
            return underlying(cause)
        }
        return error
    }

    private func expectFailure(_ expected: Storage.Error, _ body: () throws -> Void) {
        do {
            try body()
            Issue.record("Expected failure \(expected)")
        } catch {
            #expect(underlying(error) as? Storage.Error == expected)
        }
    }

    @Test func combinedCapCountsOverwriteAndAllowsShrinkBeforeGrowth() throws {
        try withDirectory { url, directory in
            let output = try Storage.withFiles(directory: directory, directoryURL: url, limit: 10) { files in
                try files.write(.first, offset: 0, bytes: Data([1, 2, 3, 4, 5, 6]))
                try files.write(.second, offset: 0, bytes: Data([7, 8, 9, 10]))
                try files.write(.first, offset: 1, bytes: Data([11, 12]))
                #expect(try files.length(of: .first) == 6)
                try files.truncate(.first, to: 2)
                try files.truncate(.second, to: 8)
                #expect(try files.length(of: .second) == 8)
                #expect(try files.read(.first, offset: 0, count: 2) == Data([1, 11]))
                #expect(try files.read(.second, offset: 0, count: 8) == Data([7, 8, 9, 10, 0, 0, 0, 0]))
                return 42
            }
            #expect(output == 42)
            #expect(try FileManager.default.contentsOfDirectory(atPath: url.path).isEmpty)
        }
    }

    @Test(arguments: [false, true])
    func combinedCapFailurePoisonsBothFiles(truncate: Bool) throws {
        try withDirectory { url, directory in
            var closes: [Storage.File] = []
            var ioCalls = 0
            let hooks = Storage.Hooks(
                action: { _ in
                    ioCalls += 1
                    return .proceed
                },
                didClose: { file, result in
                    #expect(result == 0)
                    closes.append(file)
                })
            expectFailure(.poisoned) {
                try Storage.withFiles(directory: directory, directoryURL: url, limit: 10, hooks: hooks) { files in
                    try files.write(.first, offset: 0, bytes: Data(repeating: 1, count: 6))
                    try files.write(.second, offset: 0, bytes: Data(repeating: 2, count: 4))
                    let before = ioCalls
                    expectFailure(.limit) {
                        if truncate {
                            try files.truncate(.second, to: 5)
                        } else {
                            try files.write(.first, offset: 6, bytes: Data([3]))
                        }
                        #expect(ioCalls == before)
                    }
                    expectFailure(.poisoned) { _ = try files.length(of: .second) }
                }
            }
            #expect(closes == [.second, .first])
            let names = try FileManager.default.contentsOfDirectory(atPath: url.path)
            #expect(names.isEmpty)
        }
    }

    @Test func shortIOAndInterruptionsPreserveBytes() throws {
        try withDirectory { url, directory in
            var reads = 0
            var writes = 0
            var truncates = 0
            let hooks = Storage.Hooks(action: { operation in
                switch operation {
                case .read:
                    reads += 1
                    return reads == 1 ? .interrupt : .short(2)
                case .write:
                    writes += 1
                    return writes == 1 ? .interrupt : .short(2)
                case .truncate:
                    truncates += 1
                    return truncates == 1 ? .interrupt : .proceed
                }
            })
            let expected = Data((0..<13).map(UInt8.init))
            try Storage.withFiles(directory: directory, directoryURL: url, limit: 40, hooks: hooks) { files in
                try files.write(.first, offset: 0, bytes: expected)
                try files.truncate(.second, to: 4)
                #expect(try files.read(.first, offset: 0, count: expected.count) == expected)
            }
            #expect(writes > 2)
            #expect(reads > 2)
            #expect(truncates == 2)
        }
    }

    @Test(arguments: [false, true])
    func partialIOErrorPermanentlyPoisonsStorage(read: Bool) throws {
        try withDirectory { url, directory in
            var calls = 0
            var closes = 0
            let hooks = Storage.Hooks(
                action: { operation in
                    guard (read && operation == .read) || (!read && operation == .write) else { return .proceed }
                    calls += 1
                    return calls == 1 ? .short(2) : .fail
                },
                didClose: { _, result in
                    #expect(result == 0)
                    closes += 1
                })
            expectFailure(.poisoned) {
                try Storage.withFiles(directory: directory, directoryURL: url, limit: 20, hooks: hooks) { files in
                    if read { try files.write(.first, offset: 0, bytes: Data([1, 2, 3, 4])) }
                    expectFailure(.io) {
                        if read {
                            _ = try files.read(.first, offset: 0, count: 4)
                        } else {
                            try files.write(.first, offset: 0, bytes: Data([1, 2, 3, 4]))
                        }
                    }
                    expectFailure(.poisoned) { _ = try files.read(.second, offset: 0, count: 0) }
                }
            }
            #expect(calls == 2)
            #expect(closes == 2)
        }
    }

    @Test(arguments: [Storage.IO.read, .write, .truncate])
    fileprivate func zeroOrFailedIOPoisonsStorage(operation: Storage.IO) throws {
        try withDirectory { url, directory in
            let hooks = Storage.Hooks(action: { current in
                guard current == operation else { return .proceed }
                return operation == .truncate ? .fail : .zero
            })
            expectFailure(.poisoned) {
                try Storage.withFiles(directory: directory, directoryURL: url, limit: 10, hooks: hooks) { files in
                    if operation == .read { try files.truncate(.first, to: 1) }
                    expectFailure(.io) {
                        switch operation {
                        case .read: _ = try files.read(.first, offset: 0, count: 1)
                        case .write: try files.write(.first, offset: 0, bytes: Data([1]))
                        case .truncate: try files.truncate(.first, to: 1)
                        }
                    }
                }
            }
        }
    }

    @Test(arguments: [0, 1, 2, 3, 4, 5, 6])
    func invalidOffsetsAndEOFPreventSuccessfulReturn(index: Int) throws {
        try withDirectory { url, directory in
            expectFailure(.poisoned) {
                try Storage.withFiles(directory: directory, directoryURL: url, limit: 10) { files in
                    expectFailure(.invalid) {
                        switch index {
                        case 0: _ = try files.read(.first, offset: -1, count: 1)
                        case 1: _ = try files.read(.first, offset: 0, count: 1)
                        case 2: try files.write(.first, offset: .max, bytes: Data([1]))
                        case 3: try files.truncate(.first, to: -1)
                        case 4: _ = try files.read(.first, offset: 0, count: Storage.maximumTransfer + 1)
                        case 5: try files.write(.first, offset: 1, bytes: Data())
                        default:
                            try files.write(
                                .first, offset: 0, bytes: Data(repeating: 0, count: Storage.maximumTransfer + 1))
                        }
                    }
                }
            }
        }
    }

    @Test func escapedStorageIsClosedBeforeReturn() throws {
        try withDirectory { url, directory in
            var retained: Storage.Storage?
            try Storage.withFiles(directory: directory, directoryURL: url, limit: 10) { files in
                retained = files
                #expect(Mirror(reflecting: files).children.isEmpty)
                try files.write(.first, offset: 0, bytes: Data([1]))
            }
            let files = try #require(retained)
            expectFailure(.closed) { try files.write(.first, offset: 0, bytes: Data([2])) }
            expectFailure(.closed) { _ = try files.read(.first, offset: 0, count: 1) }
        }
    }

    @Test func optionalNilResultCanReturnSuccessfully() throws {
        try withDirectory { url, directory in
            let result: Int? = try Storage.withFiles(directory: directory, directoryURL: url, limit: 0) { _ in nil }
            #expect(result == nil)
        }
    }

    @Test func rejectedLimitCreatesNoScratchFiles() throws {
        try withDirectory { url, directory in
            var closed = 0
            let hooks = Storage.Hooks(didClose: { _, _ in closed += 1 })
            expectFailure(.invalid) {
                try Storage.withFiles(
                    directory: directory, directoryURL: url, limit: Storage.maximumLength + 1, hooks: hooks
                ) { _ in }
            }
            expectFailure(.invalid) {
                try Storage.withFiles(directory: directory, directoryURL: url, limit: -1, hooks: hooks) { _ in }
            }
            #expect(closed == 0)
            let names = try FileManager.default.contentsOfDirectory(atPath: url.path)
            #expect(names.isEmpty)
        }
    }

    @Test func defaultCapRejectsSparseWriteBeforeIO() throws {
        try withDirectory { url, directory in
            var writes = 0
            let hooks = Storage.Hooks(action: { operation in
                if operation == .write { writes += 1 }
                return .proceed
            })
            #expect(Storage.maximumLength == 1_073_741_824)
            expectFailure(.poisoned) {
                try Storage.withFiles(directory: directory, directoryURL: url, hooks: hooks) { files in
                    expectFailure(.limit) {
                        try files.write(.first, offset: Storage.maximumLength, bytes: Data([1]))
                    }
                }
            }
            #expect(writes == 0)
        }
    }

    @Test func checkedLengthOverflowIsRejectedBeforeTruncation() throws {
        try withDirectory { url, directory in
            var truncates = 0
            let hooks = Storage.Hooks(action: { operation in
                if operation == .truncate { truncates += 1 }
                return .proceed
            })
            expectFailure(.poisoned) {
                try Storage.withFiles(directory: directory, directoryURL: url, limit: 10, hooks: hooks) { files in
                    try files.truncate(.first, to: 1)
                    expectFailure(.limit) { try files.truncate(.second, to: .max) }
                    #expect(truncates == 1)
                }
            }
        }
    }

    @Test func reentrantUsePoisonsBeforeWriting() throws {
        try withDirectory { url, directory in
            var current: Storage.Storage?
            var called = false
            let hooks = Storage.Hooks(action: { operation in
                if operation == .write {
                    called = true
                    expectFailure(.poisoned) { _ = try current?.length(of: .second) }
                }
                return .proceed
            })
            expectFailure(.poisoned) {
                try Storage.withFiles(directory: directory, directoryURL: url, limit: 10, hooks: hooks) { files in
                    current = files
                    expectFailure(.poisoned) { try files.write(.first, offset: 0, bytes: Data([1])) }
                }
            }
            #expect(called)
        }
    }

    @Test func secondFileFailureClosesBothOwnedDescriptors() throws {
        try withDirectory { url, directory in
            var closes: [Storage.File] = []
            var bodyCalled = false
            let hooks = Storage.Hooks(
                fileFailure: { file, operation in file == .second && operation == .getProtection },
                didClose: { file, result in
                    #expect(result == 0)
                    closes.append(file)
                })
            do {
                try Storage.withFiles(directory: directory, directoryURL: url, hooks: hooks) { _ in bodyCalled = true }
                Issue.record("Expected second file protection failure")
            } catch let outer as Files.Failure {
                let inner = try #require(outer.cause as? Files.Failure)
                #expect(inner.phase == .protection)
                #expect(inner.cleanup.isEmpty)
            }
            #expect(!bodyCalled)
            #expect(closes == [.second, .first])
            #expect(try FileManager.default.contentsOfDirectory(atPath: url.path).isEmpty)
        }
    }

    @Test func secondFileResidualAndFirstCloseFailureAreBothObservable() throws {
        try withDirectory { url, directory in
            var closes: [Storage.File] = []
            let hooks = Storage.Hooks(
                fileFailure: { file, operation in
                    (file == .first && operation == .close)
                        || (file == .second && (operation == .unlink || operation == .cleanupUnlink))
                },
                didClose: { file, result in
                    #expect(result == 0)
                    closes.append(file)
                })
            do {
                try Storage.withFiles(directory: directory, directoryURL: url, hooks: hooks) { _ in
                    Issue.record("Unexpected body")
                    return ()
                }
                Issue.record("Expected cleanup failures")
            } catch let outer as Files.Failure {
                #expect(outer.cleanup == [.close])
                let inner = try #require(outer.cause as? Files.Failure)
                #expect(inner.phase == .unlink)
                #expect(inner.cleanup == [.unlink])
                let name = try #require(inner.unresolvedName)
                #expect(try url.appendingPathComponent(name).resourceValues(forKeys: [.fileSizeKey]).fileSize == 0)
            }
            #expect(closes == [.second, .first])
        }
    }

    @Test func bothCloseFailuresRemainObservable() throws {
        try withDirectory { url, directory in
            var closes: [Storage.File] = []
            let hooks = Storage.Hooks(
                fileFailure: { _, operation in operation == .close },
                didClose: { file, result in
                    #expect(result == 0)
                    closes.append(file)
                })
            do {
                try Storage.withFiles(directory: directory, directoryURL: url, limit: 10, hooks: hooks) { _ in }
                Issue.record("Expected close failures")
            } catch let outer as Files.Failure {
                #expect(outer.cleanup == [.close])
                let inner = try #require(outer.cause as? Files.Failure)
                #expect(inner.cleanup == [.close])
            }
            #expect(closes == [.second, .first])
            #expect(try FileManager.default.contentsOfDirectory(atPath: url.path).isEmpty)
        }
    }
}
