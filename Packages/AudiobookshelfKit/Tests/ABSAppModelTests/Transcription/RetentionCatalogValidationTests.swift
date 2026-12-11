import CryptoKit
import Darwin
import Foundation
import Testing

@testable import ABSAppModel

private typealias Validator = RetentionCatalogValidation
private typealias Journal = RetentionJournal
private typealias Format = JournalFormat

@Suite(.timeLimit(.minutes(1))) struct RetentionCatalogValidationTests {
    private let retirement = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    private let completion = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
    private let reserved = UUID(uuidString: "00000000-0000-0000-0000-000000000003")!

    private func id(_ value: Int) -> UUID {
        UUID(uuidString: String(format: "10000000-0000-0000-0000-%012X", value))!
    }

    private func pointer(_ account: Int, _ epoch: Int) -> Format.Entry {
        Format.Entry(scope: .init(item: id(account), episode: nil), candidate: id(epoch))
    }

    private func marker(_ epoch: Int, _ account: Int, tag: UUID? = nil) -> Format.Entry {
        Format.Entry(scope: .init(item: id(epoch), episode: tag ?? retirement), candidate: id(account))
    }

    private var format: Validator.Format {
        .init(retirement: retirement, completion: completion, reservedEpoch: reserved)
    }

    private func withFixture(
        _ entries: [Format.Entry], expectedUnresolved: () -> String? = { nil },
        body: (URL, Int32, Format.OpenFile) throws -> Void
    ) throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("catalog-validation-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer {
            do { try FileManager.default.removeItem(at: url) } catch { Issue.record("Fixture cleanup: \(error)") }
        }
        let directory = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw POSIXError(.EIO) }
        defer { if close(directory) != 0 { Issue.record("Directory close failed") } }
        let reservation = Journal.Reservation.fresh(account: id(999))
        let header = Format.Header(reservation: reservation, generation: id(998), revision: id(997), state: .active)
        var data = Format.encode(header)
        for entry in entries.sorted(by: { Format.less($0.scope, $1.scope) }) {
            data.append(Format.encode(entry))
        }
        data.append(Data(SHA256.hash(data: data)))
        let path = url.appendingPathComponent("journal")
        try data.write(to: path)
        let fd = open(path.path, O_RDWR | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        defer { if close(fd) != 0 { Issue.record("Journal close failed") } }
        let file = try Format.read(fd, reservation: reservation)
        defer {
            do {
                let names = try FileManager.default.contentsOfDirectory(atPath: url.path)
                let expected = ["journal"] + (expectedUnresolved().map { [$0] } ?? [])
                #expect(names.sorted() == expected.sorted())
            } catch {
                Issue.record("Fixture directory listing failed: \(error)")
            }
        }
        try body(url, directory, file)
    }

    private func validate(
        _ entries: [Format.Entry], runRecords: Int = 3, limit: Int64 = RetentionScratchStorage.maximumLength,
        hooks: RetentionExternalSort.Hooks = .init()
    ) throws {
        try withFixture(entries) { url, directory, file in
            try Validator.validate(
                file: file, directory: directory, directoryURL: url, format: format,
                runRecords: runRecords, limit: limit, hooks: hooks)
        }
    }

    @Test func validEmptyAndHistoricalTombstones() throws {
        try validate([])
        try validate([pointer(1, 101)])
        try validate([pointer(1, 101), marker(101, 1), marker(101, 1, tag: completion)])
        // Historical ownership is not inferred: an account pointer may name a later epoch.
        try validate([pointer(1, 102), marker(101, 1), marker(101, 1, tag: completion)])
        try validate([pointer(1, 102), marker(100, 1), marker(101, 1)])
    }

    @Test func invalidGlobalRelationships() throws {
        let invalid: [[Format.Entry]] = [
            [pointer(1, 101), pointer(2, 101)],
            [pointer(1, 101), pointer(2, 102), marker(101, 2)],
            [pointer(1, 101), marker(101, 1, tag: completion)],
            [pointer(1, 101), marker(101, 1), marker(101, 2, tag: completion)],
            [pointer(1, 102), marker(101, 2)],
            [pointer(1, 101), marker(101, 1, tag: id(5))],
            [.init(scope: .init(item: id(1), episode: nil), candidate: reserved)],
            [pointer(1, 101), .init(scope: .init(item: reserved, episode: retirement), candidate: id(1))],
            [
                pointer(1, 101), .init(scope: .init(item: reserved, episode: retirement), candidate: id(1)),
                .init(scope: .init(item: reserved, episode: completion), candidate: id(1)),
            ],
        ]
        for (index, entries) in invalid.enumerated() {
            #expect(throws: (any Error).self, "invalid case \(index)") { try validate(entries) }
        }
    }

    @Test func emptyRawFileAndAmbiguousTagsFail() throws {
        try withFixture([]) { url, directory, file in
            let ambiguous = Validator.Format(retirement: retirement, completion: retirement, reservedEpoch: reserved)
            #expect(throws: (any Error).self) {
                try Validator.validate(file: file, directory: directory, directoryURL: url, format: ambiguous)
            }
            #expect(ftruncate(file.fd, 0) == 0)
            #expect(throws: (any Error).self) { _ = try Format.read(file.fd, reservation: file.header.reservation) }
            #expect(throws: (any Error).self) { _ = try Format.Cursor(file) }
        }
    }

    @Test func duplicateOutsideSmallSelectedPageStillFails() throws {
        var entries = (1...140).map { pointer($0, 1000 + $0) }
        entries.append(pointer(500, 1140))
        #expect(throws: (any Error).self) { try validate(entries, runRecords: 8) }
    }

    @Test func validMultipleRunsCompleteBothSorts() throws {
        let entries = (1...140).map { pointer($0, 1000 + $0) }
        var merges = 0
        var closes = 0
        var hooks = RetentionExternalSort.Hooks()
        hooks.seam = { seam, _, storage in
            if case .merge = seam { merges += 1 }
            let total = try storage.length(of: .first) + storage.length(of: .second)
            #expect(total <= Int64(entries.count * 65 * 2))
        }
        hooks.storage.didClose = { _, result in
            #expect(result == 0)
            closes += 1
        }
        try validate(entries, runRecords: 8, hooks: hooks)
        #expect(merges == 10)
        #expect(closes == 4)
    }

    @Test func cursorIsIndependentOrderedAndChecksDigest() throws {
        let entries = [pointer(1, 101), pointer(2, 102), marker(101, 1)]
        try withFixture(entries) { _, _, file in
            #expect(lseek(file.fd, 7, SEEK_SET) == 7)
            var first = try Format.Cursor(file)
            var second = try Format.Cursor(file)
            let firstEntry = try first.next()
            let secondEntry = try second.next()
            let a = try #require(firstEntry)
            let b = try #require(secondEntry)
            #expect(a.scope == b.scope)
            #expect(a.candidate == b.candidate)
            var count = 1
            while try first.next() != nil { count += 1 }
            #expect(count == entries.count)
            #expect(try first.next() == nil)
            #expect(lseek(file.fd, 0, SEEK_CUR) == 7)
            let byte: [UInt8] = [255]
            #expect(pwrite(file.fd, byte, 1, 89 + 49 + 33) == 1)
            #expect(throws: (any Error).self) {
                while try second.next() != nil {}
            }
        }
    }

    @Test func cursorRejectsTruncationAndInvalidCount() throws {
        try withFixture([pointer(1, 101)]) { _, _, file in
            let invalid = Format.OpenFile(fd: file.fd, header: file.header, count: Int64.max, scan: {})
            #expect(throws: (any Error).self) { _ = try Format.Cursor(invalid) }
            var cursor = try Format.Cursor(file)
            #expect(ftruncate(file.fd, 100) == 0)
            #expect(throws: (any Error).self) { while try cursor.next() != nil {} }
        }
    }

    @Test func malformedAndOutOfOrderRecordsFailDuringCursorTraversal() throws {
        for kind in 0...2 {
            try withFixture([pointer(1, 101), pointer(2, 102)]) { _, _, file in
                switch kind {
                case 0:
                    #expect(pwrite(file.fd, [UInt8(2)], 1, 89 + 16) == 1)
                case 1:
                    #expect(pwrite(file.fd, [UInt8(1)], 1, 89 + 17) == 1)
                default:
                    // Copy the first scope over the second; checksum failure alone is not the check.
                    var scope = [UInt8](repeating: 0, count: 33)
                    #expect(pread(file.fd, &scope, 33, 89) == 33)
                    #expect(pwrite(file.fd, scope, 33, 89 + 49) == 33)
                }
                // Recompute the digest so each rejection depends on record checks, not hashing.
                var bytes = [UInt8](repeating: 0, count: 89 + 2 * 49)
                #expect(pread(file.fd, &bytes, bytes.count, 0) == bytes.count)
                let digest = Array(SHA256.hash(data: Data(bytes)))
                #expect(pwrite(file.fd, digest, digest.count, off_t(bytes.count)) == digest.count)
                var cursor = try Format.Cursor(file)
                if kind == 2 { _ = try cursor.next() }
                #expect(throws: (any Error).self) { _ = try cursor.next() }
            }
        }
    }

    @Test func corruptScratchAndProtectionFailuresPropagate() throws {
        let entries = [pointer(1, 101), pointer(2, 102), pointer(3, 103)]
        for operation in [RetentionScratchFiles.Operation.getProtection, .unlink, .close] {
            var closes = 0
            var hooks = RetentionExternalSort.Hooks()
            hooks.storage.fileFailure = { file, current in file == .second && current == operation }
            hooks.storage.didClose = { _, result in
                #expect(result == 0)
                closes += 1
            }
            #expect(throws: (any Error).self) { try validate(entries, hooks: hooks) }
            #expect(closes == 2)
        }
        var damaged = false
        var hooks = RetentionExternalSort.Hooks()
        hooks.seam = { seam, file, storage in
            if case .initial = seam, !damaged {
                damaged = true
                try storage.write(file, offset: 0, bytes: Data([255]))
            }
        }
        #expect(throws: (any Error).self) { try validate(entries, hooks: hooks) }
        #expect(damaged)
    }

    @Test func failedCleanupReportsItsUnresolvedNamedFile() throws {
        var unresolved: String?
        try withFixture([pointer(1, 101)], expectedUnresolved: { unresolved }) { url, directory, file in
            var closes = 0
            var hooks = RetentionExternalSort.Hooks()
            hooks.storage.fileFailure = { file, operation in
                file == .second && (operation == .unlink || operation == .cleanupUnlink)
            }
            hooks.storage.didClose = { _, result in
                #expect(result == 0)
                closes += 1
            }
            do {
                try Validator.validate(
                    file: file, directory: directory, directoryURL: url, format: format, hooks: hooks)
                Issue.record("Expected cleanup failure")
            } catch let outer as RetentionScratchFiles.Failure {
                let inner = try #require(outer.cause as? RetentionScratchFiles.Failure)
                #expect(inner.phase == .unlink)
                #expect(inner.cleanup == [.unlink])
                let name = try #require(inner.unresolvedName)
                unresolved = name
                #expect(name.hasPrefix(".scratch-"))
                var info = stat()
                #expect(fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0)
                #expect(info.st_size == 0)
            }
            #expect(closes == 2)
        }
    }

    @Test func boundedSortCapAndInjectedFailuresCloseAllScratch() throws {
        let entries = (1...12).map { pointer($0, 1000 + $0) }
        var closes = 0
        var hooks = RetentionExternalSort.Hooks()
        hooks.storage.didClose = { _, result in
            #expect(result == 0)
            closes += 1
        }
        #expect(throws: (any Error).self) { try validate(entries, runRecords: 2, limit: 12 * 65 * 2 - 1, hooks: hooks) }
        #expect(closes == 2)

        for operation in [RetentionScratchStorage.IO.read, .write, .truncate] {
            closes = 0
            var injected = false
            hooks.storage.action = { current in
                if current == operation, !injected { injected = true; return .fail }
                return .proceed
            }
            #expect(throws: (any Error).self) { try validate(entries, runRecords: 2, hooks: hooks) }
            #expect(injected)
            #expect(closes == 2)
        }
    }

    @Test func secondSortCloseFailureDoesNotReturnSuccess() throws {
        let entries = [pointer(1, 102), marker(101, 1)]
        var closes = 0
        var hooks = RetentionExternalSort.Hooks()
        hooks.storage.didClose = { _, result in
            #expect(result == 0)
            closes += 1
        }
        hooks.storage.fileFailure = { file, operation in
            closes == 2 && file == .second && operation == .close
        }
        #expect(throws: (any Error).self) { try validate(entries, hooks: hooks) }
        #expect(closes == 4)
    }
}
