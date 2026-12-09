import CryptoKit
import Darwin
import Foundation
import Synchronization
import Testing

@testable import ABSAppModel

@Suite struct TranscriptStoreTests {
    private let root = FileManager.default.temporaryDirectory.appending(path: "transcripts-\(UUID())")
    private let scope = TranscriptStore.Scope(account: "../account", item: "../item", episode: "episode/1")

    enum ProtectionFailure: Sendable {
        case root
        case account
        case staging
    }

    private func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func read(_ store: TranscriptStore, _ scope: TranscriptStore.Scope, bound: Int = 3) throws -> [Data]? {
        var chunks: [Data] = []
        let found = try store.read(scope, maxChunkBytes: bound) { chunks.append($0) }
        return found ? chunks : nil
    }

    private func put(_ store: TranscriptStore, _ scope: TranscriptStore.Scope, _ bytes: [UInt8]) async throws {
        let steps = Steps(bytes.map { .chunk(Data([$0])) } + [.complete])
        try await store.replace(scope, maxChunkBytes: 2) { try await steps.next() }
    }

    @Test func isolationBoundsRestartAndNoEviction() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TranscriptStore(root: root)
        let otherAccount = TranscriptStore.Scope(account: "other", item: "../item", episode: "episode/1")
        let otherItem = TranscriptStore.Scope(account: "../account", item: "other", episode: "episode/1")
        let otherEpisode = TranscriptStore.Scope(account: "../account", item: "../item", episode: "other")
        let book = TranscriptStore.Scope(account: "../account", item: "../item")
        let emptyEpisode = TranscriptStore.Scope(account: "../account", item: "../item", episode: "")
        let scopes = [scope, otherAccount, otherItem, otherEpisode, book, emptyEpisode]
        for (index, key) in scopes.enumerated() {
            try await put(store, key, [UInt8(index), 1, 2, 3, 4, 5, 6])
        }
        #expect(try root.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        let restarted = TranscriptStore(root: root)
        for (index, key) in scopes.enumerated() {
            let chunks = try #require(try read(restarted, key))
            #expect(chunks.map(\.count) == [3, 3, 1])
            #expect(chunks.reduce(into: Data(), { $0.append($1) }) == Data([UInt8(index), 1, 2, 3, 4, 5, 6]))
        }
        try restarted.delete(scope)
        #expect(try read(store, scope) == nil)
        #expect(try read(store, otherEpisode) != nil)
        try restarted.deleteAccount("../account")
        #expect(try read(store, book) == nil)
        #expect(try read(store, otherAccount) != nil)
        try restarted.deleteAccount("../account")
        try restarted.delete(scope)
    }

    @Test func abandonedAndFailedWritesPreserveCompletedObject() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TranscriptStore(root: root)
        try await put(store, scope, [1, 2, 3])
        let abandoned = Steps([.chunk(Data([9, 9])), .abandon])
        try await store.replace(scope, maxChunkBytes: 2) { try await abandoned.next() }
        let failing = Steps([.chunk(Data([8]))], failure: .ENOSPC)
        await #expect(throws: POSIXError(.ENOSPC)) {
            try await store.replace(scope, maxChunkBytes: 2) { try await failing.next() }
        }
        await #expect(throws: TranscriptStore.StoreError.self) {
            try await store.replace(scope, maxChunkBytes: 2) { .chunk(Data([1, 2, 3])) }
        }
        #expect(try read(store, scope) == [Data([1, 2, 3])])
        let replacement = Steps([.chunk(Data([4, 5])), .chunk(Data([6])), .complete])
        try await store.replace(scope, maxChunkBytes: 2) { try await replacement.next() }
        #expect(try read(TranscriptStore(root: root), scope) == [Data([4, 5, 6])])
    }

    @Test(arguments: [ProtectionFailure.root, .account, .staging])
    func protectionFailurePreservesCompletedObject(failure: ProtectionFailure) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TranscriptStore(root: root)
        try await put(store, scope, [1, 2, 3])
        let account = root.appending(path: digest(scope.account), directoryHint: .isDirectory)
        let protectedStore = TranscriptStore(root: root) { url in
            if url == root, failure == .root { throw POSIXError(.EACCES) }
            if url == account, failure == .account { throw POSIXError(.EACCES) }
            if url.lastPathComponent.hasPrefix(".staging-"), failure == .staging {
                let attributes = try FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))
                #expect((attributes[.size] as? NSNumber)?.intValue == 0)
                throw POSIXError(.EACCES)
            }
        }
        let producerCalled = Mutex(false)
        await #expect(throws: POSIXError(.EACCES)) {
            try await protectedStore.replace(scope, maxChunkBytes: 2) {
                producerCalled.withLock { $0 = true }
                return .complete
            }
        }
        #expect(!producerCalled.withLock { $0 })
        #expect(try read(protectedStore, scope) == [Data([1, 2, 3])])
        let entries = try FileManager.default.contentsOfDirectory(atPath: account.path(percentEncoded: false))
        #expect(!entries.contains { $0.hasPrefix(".staging-") })
    }

    @Test func protectionPrecedesProducerAndBytes() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let account = root.appending(path: digest(scope.account), directoryHint: .isDirectory)
        let order = Mutex<[String]>([])
        let store = TranscriptStore(root: root) { url in
            if url == root {
                order.withLock { $0.append("root") }
            } else if url == account {
                order.withLock { $0.append("account") }
            } else if url.lastPathComponent.hasPrefix(".staging-") {
                let attributes = try FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))
                #expect((attributes[.size] as? NSNumber)?.intValue == 0)
                order.withLock { $0.append("staging") }
            } else {
                Issue.record("Unexpected protection target")
            }
        }
        let steps = Steps([.chunk(Data([1, 2])), .complete])
        try await store.replace(scope, maxChunkBytes: 2) {
            #expect(order.withLock { $0 } == ["root", "account", "staging"])
            return try await steps.next()
        }
        #expect(try read(store, scope) == [Data([1, 2])])
    }

    @Test func partialWriteFailurePreservesCompletedObject() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let original = TranscriptStore(root: root)
        try await put(original, scope, [1, 2, 3])
        let calls = Mutex<[Int]>([])
        let store = TranscriptStore(
            root: root,
            writeOperation: { fd, buffer, count in
                let attempt = calls.withLock { values in
                    values.append(count)
                    return values.count
                }
                if attempt == 1 {
                    let written = Darwin.write(fd, buffer, min(count, 2))
                    #expect(written == 2)
                    return written
                }
                errno = ENOSPC
                return -1
            },
            protection: { _ in })
        let steps = Steps([.chunk(Data([8, 9, 10, 11])), .complete])
        await #expect(throws: POSIXError(.ENOSPC)) {
            try await store.replace(scope, maxChunkBytes: 4) { try await steps.next() }
        }
        #expect(calls.withLock { $0 } == [4, 2])
        #expect(try read(store, scope) == [Data([1, 2, 3])])
        let account = root.appending(path: digest(scope.account), directoryHint: .isDirectory)
        let entries = try FileManager.default.contentsOfDirectory(atPath: account.path(percentEncoded: false))
        #expect(!entries.contains { $0.hasPrefix(".staging-") })
    }

    @Test func cancelledProducerCannotPublish() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TranscriptStore(root: root)
        try await put(store, scope, [1, 2, 3])
        let root = root
        let scope = scope
        let task = Task {
            let steps = CancelledSteps()
            try await TranscriptStore(root: root).replace(scope, maxChunkBytes: 2) { await steps.next() }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try read(store, scope) == [Data([1, 2, 3])])
        let entries = try FileManager.default.contentsOfDirectory(
            atPath: root.appending(path: digest(scope.account)).path())
        #expect(!entries.contains { $0.hasPrefix(".staging-") })
    }

    @Test func largeReadBoundUsesSmallBufferWithoutTruncation() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TranscriptStore(root: root)
        try await put(store, scope, [1, 2, 3])
        #expect(try read(store, scope, bound: .max) == [Data([1, 2, 3])])

        let bytes = Data(repeating: 42, count: 64 * 1024 + 3)
        let steps = Steps([.chunk(bytes), .complete])
        try await store.replace(scope, maxChunkBytes: bytes.count) { try await steps.next() }
        let chunks = try #require(try read(store, scope, bound: .max))
        #expect(chunks.map(\.count) == [64 * 1024, 3])
        #expect(chunks.reduce(into: Data(), { $0.append($1) }) == bytes)
    }

    @Test func cancelledReadStopsAfterFirstChunk() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TranscriptStore(root: root)
        try await put(store, scope, [1, 2, 3, 4, 5])
        let root = root
        let scope = scope
        let task = Task {
            var chunks: [Data] = []
            #expect(throws: CancellationError.self) {
                try TranscriptStore(root: root).read(scope, maxChunkBytes: 2) { chunk in
                    chunks.append(chunk)
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
            return chunks
        }
        #expect(await task.value == [Data([1, 2])])
        let alreadyCancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            var callbacks = 0
            #expect(throws: CancellationError.self) {
                try TranscriptStore(root: root).read(scope, maxChunkBytes: 2) { _ in callbacks += 1 }
            }
            return callbacks
        }
        #expect(await alreadyCancelled.value == 0)
        #expect(try read(store, scope) == [Data([1, 2, 3]), Data([4, 5])])
    }

    @Test func suspendedProducerRejectsOverlappingOperationsAndThenCommits() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TranscriptStore(root: root)
        try await put(store, scope, [1, 2, 3])
        let (arrivals, arrived) = AsyncStream<Void>.makeStream()
        let gate = ManualGate()
        let steps = GatedSteps(arrived: arrived, gate: gate, fail: false)
        let scope = scope
        let task = Task {
            defer { arrived.finish() }
            try await store.replace(scope, maxChunkBytes: 2) { try await steps.next() }
        }
        var iterator = arrivals.makeAsyncIterator()
        #expect(await iterator.next() != nil)
        expectBusy { try store.read(scope, maxChunkBytes: 2) { _ in } }
        expectBusy { try store.read(scope, maxChunkBytes: 0) { _ in } }
        expectBusy { try store.delete(scope) }
        expectBusy { try store.deleteAccount("different-account") }
        do {
            let other = TranscriptStore.Scope(account: "different-account", item: "different-item")
            try await store.replace(other, maxChunkBytes: 2) { .complete }
            Issue.record("Overlapping replacement succeeded")
        } catch {
            expectBusyError(error)
        }
        await gate.open()
        try await task.value
        #expect(try read(store, scope) == [Data([8, 9, 7])])
        try store.read(scope, maxChunkBytes: 2) { _ in
            expectBusy { try store.delete(scope) }
        }
        #expect(try read(store, scope) == [Data([8, 9, 7])])
    }

    @Test func suspendedProducerFailurePreservesOldBytesAndReleasesGate() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TranscriptStore(root: root)
        try await put(store, scope, [1, 2, 3])
        let (arrivals, arrived) = AsyncStream<Void>.makeStream()
        let gate = ManualGate()
        let steps = GatedSteps(arrived: arrived, gate: gate, fail: true)
        let scope = scope
        let task = Task {
            defer { arrived.finish() }
            try await store.replace(scope, maxChunkBytes: 2) { try await steps.next() }
        }
        var iterator = arrivals.makeAsyncIterator()
        #expect(await iterator.next() != nil)
        expectBusy { try store.delete(scope) }
        await gate.open()
        await #expect(throws: POSIXError(.ENOSPC)) { try await task.value }
        #expect(try read(store, scope) == [Data([1, 2, 3])])
        let entries = try FileManager.default.contentsOfDirectory(
            atPath: root.appending(path: digest(scope.account)).path())
        #expect(!entries.contains { $0.hasPrefix(".staging-") })
        try store.delete(scope)
        #expect(try read(store, scope) == nil)
    }

    @Test func suspendedCancellationPreservesOldBytesAndReleasesGate() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TranscriptStore(root: root)
        try await put(store, scope, [1, 2, 3])
        let (arrivals, arrived) = AsyncStream<Void>.makeStream()
        let gate = ManualGate()
        let steps = GatedSteps(arrived: arrived, gate: gate, fail: false)
        let scope = scope
        let task = Task {
            defer { arrived.finish() }
            try await store.replace(scope, maxChunkBytes: 2) { try await steps.next() }
        }
        var iterator = arrivals.makeAsyncIterator()
        #expect(await iterator.next() != nil)
        task.cancel()
        expectBusy { try store.delete(scope) }
        await gate.open()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try read(store, scope) == [Data([1, 2, 3])])
        let entries = try FileManager.default.contentsOfDirectory(
            atPath: root.appending(path: digest(scope.account)).path())
        #expect(!entries.contains { $0.hasPrefix(".staging-") })
    }

    private func expectBusy(_ operation: () throws -> Void) {
        do {
            try operation()
            Issue.record("Overlapping operation succeeded")
        } catch {
            expectBusyError(error)
        }
    }

    private func expectBusyError(_ error: any Error) {
        guard let error = error as? TranscriptStore.StoreError, case .busy = error else {
            Issue.record("Expected busy, got \(error)")
            return
        }
    }

    @Test func invalidBoundsAndStagingFailClosed() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TranscriptStore(root: root)
        await #expect(throws: TranscriptStore.StoreError.self) {
            try await store.replace(scope, maxChunkBytes: 0) { .complete }
        }

        #expect(throws: TranscriptStore.StoreError.self) {
            try store.read(scope, maxChunkBytes: -1) { _ in }
        }
        try await put(store, scope, [1])
        let account = root.appending(path: digest(scope.account))
        let staging = account.appending(path: ".staging-abandoned")
        try Data([99]).write(to: staging)
        try store.delete(scope)
        #expect(try read(TranscriptStore(root: root), scope) == nil)
        #expect(FileManager.default.fileExists(atPath: staging.path(percentEncoded: false)))
    }

    @Test func pathAndCommitFailuresAreNotAbsenceOrSuccess() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TranscriptStore(root: root)
        try await put(store, scope, [1])
        let account = root.appending(path: digest(scope.account))
        let name = "episode-\(digest(scope.item))-\(digest(scope.episode!))"
        let destination = account.appending(path: name)
        try FileManager.default.removeItem(at: destination)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let steps = Steps([.chunk(Data([2])), .complete])
        await #expect(throws: POSIXError.self) {
            try await store.replace(scope, maxChunkBytes: 1) { try await steps.next() }
        }
        #expect(throws: POSIXError.self) { try read(store, scope) }
        #expect(throws: POSIXError.self) { try store.delete(scope) }
        try FileManager.default.removeItem(at: account)
        try FileManager.default.createSymbolicLink(at: account, withDestinationURL: root.deletingLastPathComponent())
        #expect(throws: POSIXError.self) { try read(store, scope) }
        #expect(throws: POSIXError.self) { try store.deleteAccount(scope.account) }
        await #expect(throws: POSIXError.self) { try await put(store, scope, [3]) }
    }

    @Test func failedRenamePreservesOldResultAndReportsFailedCleanup() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TranscriptStore(root: root)
        try await put(store, scope, [1, 2])
        let account = root.appending(path: digest(scope.account)).path(percentEncoded: false)
        defer { chmod(account, 0o700) }
        let steps = PermissionSteps(account: account)
        do {
            try await store.replace(scope, maxChunkBytes: 2) { try await steps.next() }
            Issue.record("Rename unexpectedly succeeded")
        } catch {
            guard let storeError = error as? TranscriptStore.StoreError,
                case .cleanupFailed(original: let original, cleanup: let cleanup) = storeError
            else {
                Issue.record("Expected cleanup failure, got \(error)")
                return
            }
            #expect(original is POSIXError)
            #expect(cleanup is POSIXError)
        }
        #expect(chmod(account, 0o700) == 0)
        #expect(try read(store, scope) == [Data([1, 2])])
        let entries = try FileManager.default.contentsOfDirectory(atPath: account)
        #expect(entries.contains { $0.hasPrefix(".staging-") })
    }
}

private actor Steps {
    private var steps: [TranscriptStore.ProducerStep]
    private let failure: POSIXErrorCode

    init(_ steps: [TranscriptStore.ProducerStep], failure: POSIXErrorCode = .EINVAL) {
        self.steps = steps
        self.failure = failure
    }

    func next() throws -> TranscriptStore.ProducerStep {
        guard !steps.isEmpty else { throw POSIXError(failure) }
        return steps.removeFirst()
    }
}

private actor CancelledSteps {
    private var first = true
    func next() -> TranscriptStore.ProducerStep {
        if first {
            first = false
            return .chunk(Data([8, 9]))
        }
        withUnsafeCurrentTask { $0?.cancel() }
        return .complete
    }
}

private actor PermissionSteps {
    private let account: String
    private var first = true
    init(account: String) { self.account = account }
    func next() throws -> TranscriptStore.ProducerStep {
        if first {
            first = false
            return .chunk(Data([8, 9]))
        }
        guard chmod(account, 0o500) == 0 else { throw POSIXError(.EIO) }
        return .complete
    }
}

private actor GatedSteps {
    private let arrived: AsyncStream<Void>.Continuation
    private let gate: ManualGate
    private let fail: Bool
    private var index = 0

    init(arrived: AsyncStream<Void>.Continuation, gate: ManualGate, fail: Bool) {
        self.arrived = arrived
        self.gate = gate
        self.fail = fail
    }

    func next() async throws -> TranscriptStore.ProducerStep {
        index += 1
        if index == 1 { return .chunk(Data([8, 9])) }
        if index == 2 {
            arrived.yield()
            await gate.wait()
            if fail { throw POSIXError(.ENOSPC) }
            return .chunk(Data([7]))
        }
        return .complete
    }
}

private actor ManualGate {
    private var released = false
    private var waiter: CheckedContinuation<Void, Never>?

    func wait() async {
        if released { return }
        await withCheckedContinuation { waiter = $0 }
    }

    func open() {
        released = true
        waiter?.resume()
        waiter = nil
    }
}
