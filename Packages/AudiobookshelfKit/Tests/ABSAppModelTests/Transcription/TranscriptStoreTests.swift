import CryptoKit
import Darwin
import Foundation
import Testing

@testable import ABSAppModel

@Suite struct TranscriptStoreTests {
    private let root = FileManager.default.temporaryDirectory.appending(path: "transcripts-\(UUID())")
    private let scope = TranscriptStore.Scope(account: "../account", item: "../item", episode: "episode/1")

    private func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func read(_ store: TranscriptStore, _ scope: TranscriptStore.Scope, bound: Int = 3) throws -> [Data]? {
        var chunks: [Data] = []
        let found = try store.read(scope, maxChunkBytes: bound) { chunks.append($0) }
        return found ? chunks : nil
    }

    private func put(_ store: TranscriptStore, _ scope: TranscriptStore.Scope, _ bytes: [UInt8]) throws {
        try store.replace(scope, maxChunkBytes: 2) { writer in
            for byte in bytes { try writer.append(Data([byte])) }
            return .complete
        }
    }

    @Test func isolationBoundsRestartAndNoEviction() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TranscriptStore(root: root)
        let otherAccount = TranscriptStore.Scope(account: "other", item: "../item", episode: "episode/1")
        let otherItem = TranscriptStore.Scope(account: "../account", item: "other", episode: "episode/1")
        let otherEpisode = TranscriptStore.Scope(account: "../account", item: "../item", episode: "other")
        let book = TranscriptStore.Scope(account: "../account", item: "../item")
        let emptyEpisode = TranscriptStore.Scope(account: "../account", item: "../item", episode: "")
        let scopes = [scope, otherAccount, otherItem, otherEpisode, book, emptyEpisode]
        for (index, key) in scopes.enumerated() {
            try put(store, key, [UInt8(index), 1, 2, 3, 4, 5, 6])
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

    @Test func abandonedAndFailedWritesPreserveCompletedObject() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TranscriptStore(root: root)
        try put(store, scope, [1, 2, 3])
        try store.replace(scope, maxChunkBytes: 2) { writer in
            try writer.append(Data([9, 9]))
            return .abandon
        }
        #expect(throws: POSIXError(.ENOSPC)) {
            try store.replace(scope, maxChunkBytes: 2) { writer in
                try writer.append(Data([8]))
                throw POSIXError(.ENOSPC)
            }
        }
        #expect(throws: TranscriptStore.StoreError.self) {
            try store.replace(scope, maxChunkBytes: 2) { writer in
                do { try writer.append(Data([1, 2, 3])) } catch {}
                return .complete
            }
        }
        #expect(try read(store, scope) == [Data([1, 2, 3])])
        var savedWriter: TranscriptStore.Writer?
        try store.replace(scope, maxChunkBytes: 2) { writer in
            savedWriter = writer
            try writer.append(Data([4, 5]))
            try writer.append(Data([6]))
            return .complete
        }
        #expect(throws: TranscriptStore.StoreError.self) { try savedWriter?.append(Data([7])) }
        #expect(try read(TranscriptStore(root: root), scope) == [Data([4, 5, 6])])
    }

    @Test func cancelledProducerCannotPublish() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TranscriptStore(root: root)
        try put(store, scope, [1, 2, 3])
        let root = root
        let scope = scope
        let task = Task {
            try TranscriptStore(root: root).replace(scope, maxChunkBytes: 2) { writer in
                try writer.append(Data([8, 9]))
                withUnsafeCurrentTask { $0?.cancel() }
                return .complete
            }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try read(store, scope) == [Data([1, 2, 3])])
        let entries = try FileManager.default.contentsOfDirectory(
            atPath: root.appending(path: digest(scope.account)).path())
        #expect(!entries.contains { $0.hasPrefix(".staging-") })
    }

    @Test func largeReadBoundUsesSmallBufferWithoutTruncation() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TranscriptStore(root: root)
        try put(store, scope, [1, 2, 3])
        #expect(try read(store, scope, bound: .max) == [Data([1, 2, 3])])

        let bytes = Data(repeating: 42, count: 64 * 1024 + 3)
        try store.replace(scope, maxChunkBytes: bytes.count) { writer in
            try writer.append(bytes)
            return .complete
        }
        let chunks = try #require(try read(store, scope, bound: .max))
        #expect(chunks.map(\.count) == [64 * 1024, 3])
        #expect(chunks.reduce(into: Data(), { $0.append($1) }) == bytes)
    }

    @Test func cancelledReadStopsAfterFirstChunk() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TranscriptStore(root: root)
        try put(store, scope, [1, 2, 3, 4, 5])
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

    @Test func invalidBoundsAndStagingFailClosed() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TranscriptStore(root: root)
        #expect(throws: TranscriptStore.StoreError.self) {
            try store.replace(scope, maxChunkBytes: 0) { _ in .complete }
        }
        #expect(throws: TranscriptStore.StoreError.self) {
            try store.read(scope, maxChunkBytes: -1) { _ in }
        }
        try put(store, scope, [1])
        let account = root.appending(path: digest(scope.account))
        let staging = account.appending(path: ".staging-abandoned")
        try Data([99]).write(to: staging)
        try store.delete(scope)
        #expect(try read(TranscriptStore(root: root), scope) == nil)
        #expect(FileManager.default.fileExists(atPath: staging.path(percentEncoded: false)))
    }

    @Test func pathAndCommitFailuresAreNotAbsenceOrSuccess() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TranscriptStore(root: root)
        try put(store, scope, [1])
        let account = root.appending(path: digest(scope.account))
        let name = "episode-\(digest(scope.item))-\(digest(scope.episode!))"
        let destination = account.appending(path: name)
        try FileManager.default.removeItem(at: destination)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        #expect(throws: POSIXError.self) {
            try store.replace(scope, maxChunkBytes: 1) { writer in
                try writer.append(Data([2]))
                return .complete
            }
        }
        #expect(throws: POSIXError.self) { try read(store, scope) }
        #expect(throws: POSIXError.self) { try store.delete(scope) }
        try FileManager.default.removeItem(at: account)
        try FileManager.default.createSymbolicLink(at: account, withDestinationURL: root.deletingLastPathComponent())
        #expect(throws: POSIXError.self) { try read(store, scope) }
        #expect(throws: POSIXError.self) { try store.deleteAccount(scope.account) }
        #expect(throws: POSIXError.self) { try put(store, scope, [3]) }
    }

    @Test func failedRenamePreservesOldResultAndReportsFailedCleanup() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TranscriptStore(root: root)
        try put(store, scope, [1, 2])
        let account = root.appending(path: digest(scope.account)).path(percentEncoded: false)
        defer { chmod(account, 0o700) }
        #expect(throws: TranscriptStore.StoreError.self) {
            try store.replace(scope, maxChunkBytes: 2) { writer in
                try writer.append(Data([8, 9]))
                guard chmod(account, 0o500) == 0 else { throw POSIXError(.EIO) }
                return .complete
            }
        }
        #expect(chmod(account, 0o700) == 0)
        #expect(try read(store, scope) == [Data([1, 2])])
        let entries = try FileManager.default.contentsOfDirectory(atPath: account)
        #expect(entries.contains { $0.hasPrefix(".staging-") })
    }
}
