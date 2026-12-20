import ABSCore
import Darwin
import Foundation
import Synchronization
import Testing

@testable import ABSData
@testable import ABSDownloads

#if os(macOS)
    @Suite(.timeLimit(.minutes(1))) struct AudioSnapshotStorageTests {
        private struct Capacity: StorageCapacityProviding {
            var bytes: Int64 = Int64.max
            func availableCapacity() throws -> Int64 {
                if bytes < 0 { throw AudioSnapshotError.capacityUnavailable }
                return bytes
            }
        }

        private func prepare(_ fixture: ManagerFixture) async throws -> LocalLibraryItemDTO {
            let item = try await fixture.storeDownloaded(LibraryItemFixtures.book())
            try fixture.locations.prepare()
            for (index, file) in item.files.filter({ $0.kind == .audio }).enumerated() {
                let url = try fixture.locations.fileURL(forRelativePath: file.relativePath)
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("generated track \(index)".utf8).write(to: url)
            }
            return item
        }

        private func makeFixture() async throws -> ManagerFixture {
            let original = FileManager.default.temporaryDirectory.appending(path: "audio-snapshot-" + UUID().uuidString)
            try FileManager.default.createDirectory(
                at: original, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            var owned = stat()
            var transferred = false
            defer {
                var current = stat()
                if !transferred, lstat(original.path, &current) == 0,
                    current.st_dev == owned.st_dev, current.st_ino == owned.st_ino
                {
                    try? FileManager.default.removeItem(at: original)
                }
            }
            guard lstat(original.path, &owned) == 0, owned.st_mode & S_IFMT == S_IFDIR,
                owned.st_uid == geteuid(), let path = realpath(original.path, nil)
            else { throw AudioSnapshotError.unsafeNamespace }
            defer { free(path) }
            let canonical = URL(filePath: String(cString: path), directoryHint: .isDirectory)
            var pinned = stat()
            guard lstat(canonical.path, &pinned) == 0, pinned.st_dev == owned.st_dev, pinned.st_ino == owned.st_ino
            else {
                throw AudioSnapshotError.unsafeNamespace
            }
            try Data("generated-snapshot-test".utf8).write(to: canonical.appending(path: ".audio-source-test-root"))
            let fixture = try await ManagerFixture(root: canonical)
            transferred = true
            return fixture
        }

        private func storage(
            _ fixture: ManagerFixture, bytes: Int64 = Int64.max,
            hooks: AudioSnapshotNamespace.Hooks = .init()
        ) throws -> AudioSnapshotStorage {
            try AudioSnapshotStorage(locations: fixture.locations, capacity: Capacity(bytes: bytes), hooks: hooks)
        }

        private func capture(
            _ storage: AudioSnapshotStorage, _ fixture: ManagerFixture,
            manager: DownloadManager? = nil, episodeID: String? = nil
        ) async throws -> OwnedAudioSnapshotSet {
            try await storage.capture(
                using: manager ?? fixture.makeManager(),
                key: fixture.key(LibraryItemFixtures.book(), episodeID: episodeID),
                serverAddress: "https://abs.example.com", serverUserID: "usr_1")
        }

        @Test func capturesAllOriginalSourceIndicesAndPrivateBytesSurviveReplacementAndDeletion() async throws {
            let fixture = try await makeFixture()
            let item = try await prepare(fixture)
            let storage = try storage(fixture)
            let set = try await capture(storage, fixture)
            #expect(set.entries.count == item.media.audioTracks.count)
            #expect(set.entries.map(\.sourceIndex) == Array(item.media.audioTracks.indices))
            #expect(set.entries.map(\.track.index) == item.media.audioTracks.map(\.index))
            #expect(set.item == item)
            for entry in set.entries {
                let original = try fixture.locations.fileURL(forRelativePath: entry.file.relativePath)
                let bytes = try Data(contentsOf: entry.url)
                try Data("changed original".utf8).write(to: original)
                try FileManager.default.removeItem(at: original)
                #expect(try Data(contentsOf: entry.url) == bytes)
            }
            try set.revokeAndUnlink()
            #expect(set.isRevoked)
            #expect(set.entries.allSatisfy { !FileManager.default.fileExists(atPath: $0.url.path) })
            await #expect(throws: AudioSnapshotError.busy) { try await capture(storage, fixture) }
        }

        @Test func oneActiveAndOneCandidateAndRetainedSetKeepsExclusiveOwner() async throws {
            let fixture = try await makeFixture()
            _ = try await prepare(fixture)
            var storage: AudioSnapshotStorage? = try self.storage(fixture)
            var active: OwnedAudioSnapshotSet? = try await capture(#require(storage), fixture)
            try await storage?.promoteCandidate(#require(active))
            var candidate: OwnedAudioSnapshotSet? = try await capture(#require(storage), fixture)
            await #expect(throws: AudioSnapshotError.busy) { try await capture(#require(storage), fixture) }
            storage = nil
            #expect(throws: AudioSnapshotError.busy) { try self.storage(fixture) }
            candidate = nil
            #expect(active?.isRevoked == false)
            active = nil
            // A fresh owner reclaims abandoned sets only AFTER obtaining the exclusive flock.
            let reopened = try self.storage(fixture)
            let fresh = try await capture(reopened, fixture)
            #expect(!fresh.isRevoked)
            #expect(candidate == nil)
            try fresh.revokeAndUnlink()
        }

        @Test func promotionWaitsForOldConsumerReleaseAndReap() async throws {
            let fixture = try await makeFixture()
            _ = try await prepare(fixture)
            let storage = try storage(fixture)
            var old: OwnedAudioSnapshotSet? = try await capture(storage, fixture)
            try await storage.promoteCandidate(#require(old))
            let candidate = try await capture(storage, fixture)
            await #expect(throws: AudioSnapshotError.busy) { try await storage.promoteCandidate(candidate) }
            try old?.revokeAndUnlink()
            await #expect(throws: AudioSnapshotError.busy) { try await storage.promoteCandidate(candidate) }
            old = nil  // B must stop/release actual engine and input consumers before this handoff.
            try await storage.retryCleanup()
            try await storage.promoteCandidate(candidate)
            #expect(!candidate.isRevoked)
            try candidate.revokeAndUnlink()
        }

        @Test func cleanupHooksCanQueryRevokeAndReleaseWithoutHoldingNamespaceMutex() async throws {
            let fixture = try await makeFixture()
            _ = try await prepare(fixture)
            let activeOwner = Mutex<OwnedAudioSnapshotSet?>(nil)
            let otherOwner = Mutex<OwnedAudioSnapshotSet?>(nil)
            let first = Mutex(true)
            defer { activeOwner.withLock { $0 = nil }; otherOwner.withLock { $0 = nil } }
            let storage = try storage(
                fixture,
                hooks: .init(beforeRemove: {
                    guard
                        first.withLock({ value in
                            defer { value = false }; return value
                        })
                    else { return }
                    #expect(activeOwner.withLock { $0 }?.isRevoked == true)
                    if let other = otherOwner.withLock({ $0 }) {
                        #expect(throws: AudioSnapshotError.busy) { try other.revokeAndUnlink() }
                        #expect(other.isRevoked)
                    }
                    // Last candidate reference destruction calls released() reentrantly.
                    otherOwner.withLock { $0 = nil }
                }))
            let active = try await capture(storage, fixture)
            activeOwner.withLock { $0 = active }
            try await storage.promoteCandidate(active)
            var candidate: OwnedAudioSnapshotSet? = try await capture(storage, fixture)
            otherOwner.withLock { $0 = candidate }
            candidate = nil
            try active.revokeAndUnlink()
            #expect(active.isRevoked && candidate == nil)
            #expect(try snapshotDirectories(fixture).isEmpty)
            activeOwner.withLock { $0 = nil }
        }

        @Test func unknownAbandonedEntriesFailClosedUntilOwnerRemovesOnlyItsGeneratedEntry() async throws {
            let fixture = try await makeFixture()
            _ = try await prepare(fixture)
            var storage: AudioSnapshotStorage? = try self.storage(fixture)
            storage = nil
            let unknown = fixture.root.appending(path: "AudioSourceSets/unknown-entry")
            try Data("generated unknown".utf8).write(to: unknown)
            #expect(throws: AudioSnapshotError.system("abandoned namespace policy", EINVAL)) {
                try self.storage(fixture)
            }
            #expect(try Data(contentsOf: unknown) == Data("generated unknown".utf8))
            try FileManager.default.removeItem(at: unknown)  // Explicit fixture owner recovery, not auto-eviction.
            storage = try self.storage(fixture)
            let fresh = try await capture(#require(storage), fixture)
            try fresh.revokeAndUnlink()
        }

        @Test func episodeCapturePreservesOffsetAndOnlyMatchingReplacementBlocks() async throws {
            let fixture = try await makeFixture()
            let podcast = LibraryItemFixtures.podcast()
            var record = try DownloadPlanner(locations: fixture.locations).plan(
                item: podcast, episodeID: "ep_1",
                connectionID: fixture.connectionID, existingCoverPath: nil)
            record.media.episodes[0].track?.startOffset = 12
            for index in record.parts.indices { record.parts[index].state = .completed }
            let item = try await fixture.localItems.upsertFromDownload(record)
            try fixture.locations.prepare()
            for file in item.files {
                let url = try fixture.locations.fileURL(forRelativePath: file.relativePath)
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("generated episode".utf8).write(to: url)
            }
            let other = try DownloadPlanner(locations: fixture.locations).plan(
                item: podcast, episodeID: "ep_2",
                connectionID: fixture.connectionID, existingCoverPath: nil)
            _ = try await fixture.store.upsertRecord(other)
            let storage = try storage(fixture)
            var set: OwnedAudioSnapshotSet? = try await storage.capture(
                using: fixture.makeManager(),
                key: fixture.key(podcast, episodeID: "ep_1"), serverAddress: "https://abs.example.com",
                serverUserID: "usr_1")
            #expect(set?.entries.first?.track.startOffset == 12)  // B owns episode normalization, not A.
            #expect(set?.entries.first?.sourceIndex == 0)
            try set?.revokeAndUnlink()
            set = nil
            let matching = try DownloadPlanner(locations: fixture.locations).plan(
                item: podcast, episodeID: "ep_1",
                connectionID: fixture.connectionID, existingCoverPath: nil)
            _ = try await fixture.store.upsertRecord(matching)
            await #expect(throws: LocalItemStore.StoreError.audioReplacementPending) {
                try await storage.capture(
                    using: fixture.makeManager(), key: fixture.key(podcast, episodeID: "ep_1"),
                    serverAddress: "https://abs.example.com", serverUserID: "usr_1")
            }
        }

        @Test(arguments: [Int64(-1), 0, DownloadManager.storageHeadroom])
        func unknownOrInsufficientCapacityPublishesNothing(bytes: Int64) async throws {
            let fixture = try await makeFixture()
            let item = try await prepare(fixture)
            let storage = try storage(fixture, bytes: bytes)
            await #expect(throws: AudioSnapshotError.capacityUnavailable) { try await capture(storage, fixture) }
            #expect(try await fixture.localItems.item(id: item.id) == item)
            try await storage.retryCleanup()
            #expect(try snapshotDirectories(fixture).isEmpty)
        }

        @Test(arguments: [ENOSPC, ENOTSUP, EIO])
        func failureOnSecondClonePublishesNoneAndRetainsOriginals(code: Int32) async throws {
            let fixture = try await makeFixture()
            let item = try await prepare(fixture)
            let storage = try storage(
                fixture,
                hooks: .init(beforeClone: { index in
                    if index == 1 { throw AudioSnapshotError.system("injected clone", code) }
                }))
            await #expect(throws: AudioSnapshotError.system("injected clone", code)) {
                try await capture(storage, fixture)
            }
            #expect(try snapshotDirectories(fixture).isEmpty)
            for file in item.files where file.kind == .audio {
                #expect(
                    FileManager.default.fileExists(
                        atPath: try fixture.locations.fileURL(forRelativePath: file.relativePath).path))
            }
        }

        @Test func verificationFailureAndFailedCleanupRemainBoundedAndRetryable() async throws {
            let fixture = try await makeFixture()
            _ = try await prepare(fixture)
            let fails = Mutex(true)
            let storage = try storage(
                fixture,
                hooks: .init(
                    verifyClone: { _ in
                        throw AudioSnapshotError.unsafeSource
                    },
                    beforeRemove: {
                        if fails.withLock({ $0 }) { throw AudioSnapshotError.system("injected remove", EACCES) }
                    }))
            await #expect(throws: AudioSnapshotError.unsafeSource) { try await capture(storage, fixture) }
            #expect(try snapshotDirectories(fixture).count == 1)
            await #expect(throws: AudioSnapshotError.system("injected remove", EACCES)) {
                try await storage.retryCleanup()
            }
            await #expect(throws: AudioSnapshotError.system("injected remove", EACCES)) {
                try await capture(storage, fixture)
            }
            #expect(try snapshotDirectories(fixture).count == 1)
            fails.withLock { $0 = false }
            try await storage.retryCleanup()
            #expect(try snapshotDirectories(fixture).isEmpty)
        }

        @Test func privateExcludedAncestryPrecedesCloneAndStrongerSourceModeIsPreserved() async throws {
            let fixture = try await makeFixture()
            let item = try await prepare(fixture)
            let file = try #require(item.files.first { $0.kind == .audio })
            let original = try fixture.locations.fileURL(forRelativePath: file.relativePath)
            #expect(chmod(original.path, 0o400) == 0)
            let root = fixture.root.appending(path: "AudioSourceSets")
            let storage = try storage(
                fixture,
                hooks: .init(beforeClone: { _ in
                    #expect(
                        try URL(filePath: root.path).resourceValues(forKeys: [.isExcludedFromBackupKey])
                            .isExcludedFromBackup == true)
                    let mode =
                        try FileManager.default.attributesOfItem(atPath: root.path)[.posixPermissions] as? NSNumber
                    #expect(mode?.intValue == 0o700)
                }))
            let set = try await capture(storage, fixture)
            let snapshot = try #require(set.entries.first { $0.file.id == file.id })
            let mode =
                try FileManager.default.attributesOfItem(atPath: snapshot.url.path)[.posixPermissions] as? NSNumber
            #expect(mode?.intValue == 0o400)
            try set.revokeAndUnlink()
        }

        @Test func rejectsNonprivateExistingNamespaceWithoutRepair() async throws {
            let fixture = try await makeFixture()
            _ = try await prepare(fixture)
            let root = fixture.root.appending(path: "AudioSourceSets")
            try FileManager.default.createDirectory(
                at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
            #expect(throws: AudioSnapshotError.system("private directory access policy", EACCES)) {
                try storage(fixture)
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        }

        @Test func rejectsSymlinkComponentsHardLinksAndWorldWritableSources() async throws {
            for kind in 0..<4 {
                let fixture = try await makeFixture()
                let item = try await prepare(fixture)
                let file = try #require(item.files.first { $0.kind == .audio })
                let source = try fixture.locations.fileURL(forRelativePath: file.relativePath)
                switch kind {
                case 0:
                    let moved = source.appendingPathExtension("moved")
                    try FileManager.default.moveItem(at: source, to: moved)
                    try FileManager.default.createSymbolicLink(at: source, withDestinationURL: moved)
                case 1:
                    try FileManager.default.linkItem(at: source, to: source.appendingPathExtension("hard"))
                case 2:
                    #expect(chmod(source.path, 0o666) == 0)
                default:
                    let parent = source.deletingLastPathComponent()
                    let moved = parent.appendingPathExtension("moved")
                    try FileManager.default.moveItem(at: parent, to: moved)
                    try FileManager.default.createSymbolicLink(at: parent, withDestinationURL: moved)
                }
                let storage = try storage(fixture)
                await #expect(throws: AudioSnapshotError.unsafeSource) { try await capture(storage, fixture) }
                #expect(try snapshotDirectories(fixture).isEmpty)
            }
        }

        @Test(arguments: 0..<5)
        func rejectsMissingDuplicateUnsafeAndOverTrackLimitMetadata(kind: Int) async throws {
            let fixture = try await makeFixture()
            let item = try await prepare(fixture)
            var record = try DownloadPlanner(locations: fixture.locations).plan(
                item: LibraryItemFixtures.book(),
                episodeID: nil, connectionID: fixture.connectionID, existingCoverPath: nil)
            for index in record.parts.indices { record.parts[index].state = .completed }
            let expected: AudioSnapshotError
            switch kind {
            case 0:
                record.parts.removeAll { $0.kind == .audio && $0.trackIndex == 3 }
                expected = .invalidMetadata
            case 1:
                record.media.audioTracks[1].index = record.media.audioTracks[0].index
                expected = .invalidMetadata
            case 2:
                let index = try #require(record.parts.firstIndex { $0.kind == .audio })
                record.parts[index].destinationRelativePath = "other-item/audio.mp3"
                expected = .invalidMetadata
            case 3:
                let source = try fixture.locations.fileURL(
                    forRelativePath: #require(item.files.first { $0.kind == .audio }).relativePath)
                try FileManager.default.removeItem(at: source)
                expected = .unsafeSource
            default:
                let track = try #require(record.media.audioTracks.first)
                record.media.audioTracks = (0...AudioSnapshotStorage.maximumTracks).map { index in
                    var value = track; value.index = index; return value
                }
                expected = .limitExceeded
            }
            try await fixture.localItems.upsertFromDownload(record)
            let storage = try storage(fixture)
            if kind == 4 {
                // The shared-store guard now rejects before the downstream clone callback.
                await #expect(throws: LocalItemStore.StoreError.audioCaptureLimitExceeded) {
                    try await capture(storage, fixture)
                }
            } else {
                await #expect(throws: expected) { try await capture(storage, fixture) }
            }
            #expect(try snapshotDirectories(fixture).isEmpty)
        }

        @Test func freezesOriginalArrayOrderRatherThanSortingSourceIndicesByTrackNumber() async throws {
            let fixture = try await makeFixture()
            _ = try await prepare(fixture)
            var record = try DownloadPlanner(locations: fixture.locations).plan(
                item: LibraryItemFixtures.book(),
                episodeID: nil, connectionID: fixture.connectionID, existingCoverPath: nil)
            for index in record.parts.indices { record.parts[index].state = .completed }
            record.media.audioTracks.reverse()
            try await fixture.localItems.upsertFromDownload(record)
            let storage = try storage(fixture)
            let set = try await capture(storage, fixture)
            #expect(set.entries.map(\.sourceIndex) == [0, 1, 2])
            #expect(set.entries.map(\.track.index) == [3, 2, 1])
            #expect(set.entries.map(\.track.startOffset) == record.media.audioTracks.map(\.startOffset))
            try set.revokeAndUnlink()
        }

        @Test func capsLogicalBytesBeforeAnyClone() async throws {
            let fixture = try await makeFixture()
            let item = try await prepare(fixture)
            let url = try fixture.locations.fileURL(
                forRelativePath: #require(item.files.first { $0.kind == .audio }).relativePath)
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: UInt64(AudioSnapshotStorage.maximumLogicalBytes + 1))
            try handle.close()
            let storage = try storage(
                fixture, hooks: .init(beforeClone: { _ in Issue.record("Cloned over-limit source") }))
            await #expect(throws: AudioSnapshotError.limitExceeded) { try await capture(storage, fixture) }
            #expect(try snapshotDirectories(fixture).isEmpty)
        }

        @Test func admitsExactly128TracksWithoutDroppingAnySourceIndex() async throws {
            let fixture = try await makeFixture()
            let generated = LibraryItemFixtures.book(
                files: (0..<AudioSnapshotStorage.maximumTracks).map {
                    LibraryItemFixtures.BookFile(
                        ino: String($0 + 1000), path: "/generated/track\($0).wav", size: 1, duration: 1)
                })
            let item = try await fixture.storeDownloaded(generated)
            try fixture.locations.prepare()
            for file in item.files where file.kind == .audio {
                let url = try fixture.locations.fileURL(forRelativePath: file.relativePath)
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data([42]).write(to: url)
            }
            let storage = try storage(fixture)
            let set = try await capture(storage, fixture)
            #expect(set.entries.map(\.sourceIndex) == Array(0..<128))
            #expect(set.logicalBytes == 128)
            try set.revokeAndUnlink()
        }

        @Test func admitsExactlyFourGiBOfLogicalSparseGeneratedInput() async throws {
            let fixture = try await makeFixture()
            let item = try await prepare(fixture)
            let audio = item.files.filter { $0.kind == .audio }
            let others = try audio.dropFirst().reduce(Int64(0)) { sum, file in
                sum + Int64(try Data(contentsOf: fixture.locations.fileURL(forRelativePath: file.relativePath)).count)
            }
            let first = try fixture.locations.fileURL(forRelativePath: #require(audio.first).relativePath)
            let handle = try FileHandle(forWritingTo: first)
            try handle.truncate(atOffset: UInt64(AudioSnapshotStorage.maximumLogicalBytes - others))
            try handle.close()
            let storage = try storage(fixture)
            let set = try await capture(storage, fixture)
            #expect(set.logicalBytes == AudioSnapshotStorage.maximumLogicalBytes)
            try set.revokeAndUnlink()
        }

        @Test(arguments: [false, true])
        func activeReplacementRejectsButCancelledMixtureIsOnlyANewCapture(saveFails: Bool) async throws {
            let fixture = try await makeFixture()
            let item = try await prepare(fixture)
            let manager = fixture.makeManager()
            let storage = try storage(fixture)
            guard
                case .started(let id) = try await manager.enqueue(
                    item: LibraryItemFixtures.book(), episodeID: nil,
                    connectionID: fixture.connectionID, replacingExisting: true)
            else { Issue.record("not enqueued"); return }
            await #expect(throws: LocalItemStore.StoreError.audioReplacementPending) {
                try await capture(storage, fixture, manager: manager)
            }
            let original = try fixture.locations.fileURL(
                forRelativePath: #require(item.files.first { $0.kind == .audio }).relativePath)
            let record = try #require(try await fixture.store.record(id: id))
            let part = try #require(record.parts.first { $0.kind == .audio })
            let attempt = UUID()
            #expect(
                try await fixture.store.beginRunning(partID: part.id, expecting: [.queued], attempt: .begin(attempt)))
            let replacement = Data("cancelled replacement bytes".utf8)
            let publish: @Sendable () async throws -> Bool = {
                try await fixture.store.completePart(
                    partID: part.id, attemptID: attempt, finalBytes: Int64(replacement.count)
                ) {
                    try replacement.write(to: original)
                }
            }
            if saveFails {
                await fixture.store.failNextCommit(with: AudioSnapshotError.system("generated save", EIO))
                await #expect(throws: AudioSnapshotError.system("generated save", EIO)) { try await publish() }
            } else {
                #expect(try await publish())
            }
            try await manager.cancel(recordID: id)
            let set = try await capture(storage, fixture, manager: manager)
            #expect(try Data(contentsOf: #require(set.entries.first).url) == Data("cancelled replacement bytes".utf8))
            #expect(set.item.media == item.media)  // Intentionally old metadata; NO historical edition claim.
            try set.revokeAndUnlink()
        }

        @Test func cancellationBetweenClonesPublishesNothingAndCleansOwnedPartialNames() async throws {
            let fixture = try await makeFixture()
            let item = try await prepare(fixture)
            let (entered, signal) = AsyncStream<Void>.makeStream()
            let release = DispatchSemaphore(value: 0)
            let storage = try storage(
                fixture,
                hooks: .init(beforeClone: { index in
                    if index == 0 {
                        signal.yield(())
                        guard release.wait(timeout: .now() + 10) == .success else {
                            throw AudioSnapshotError.system("test cancellation deadline", ETIMEDOUT)
                        }
                    }
                }))
            let capturing = Task {
                defer { signal.finish() }; return try await capture(storage, fixture)
            }
            guard await entered.first(where: { _ in true }) != nil else {
                _ = try await capturing.value
                Issue.record("Capture ended without reaching its generated checkpoint")
                return
            }
            capturing.cancel()
            release.signal()
            await #expect(throws: CancellationError.self) { try await capturing.value }
            #expect(try snapshotDirectories(fixture).isEmpty)
            #expect(try await fixture.localItems.item(id: item.id) == item)
        }

        @Test(arguments: [false, true])
        func managerJanitorWaitsForCaptureHoldAndCancellationReleasesIt(cancelCapture: Bool) async throws {
            let fixture = try await makeFixture()
            let item = try await prepare(fixture)
            let manager = fixture.makeManager()
            let release = StubGate()
            defer { release.open() }
            let clones = Mutex<[Int]>([])
            let storage = try storage(
                fixture,
                hooks: .init(
                    beforeCapture: {
                        await withTaskCancellationHandler {
                            await withCheckedContinuation { continuation in release.run { continuation.resume() } }
                        } onCancel: {
                            release.open()
                        }
                        try Task.checkCancellation()
                    }, verifyClone: { index in clones.withLock { $0.append(index) } }))
            let orphan = item.relativeDirectory + "/generated-orphan"
            let orphanURL = try fixture.locations.fileURL(forRelativePath: orphan)
            try Data("orphan".utf8).write(to: orphanURL)
            let capturing = Task { try await capture(storage, fixture, manager: manager) }
            defer { capturing.cancel() }
            _ = await release.queued.first { _ in true }
            let (events, signal) = AsyncStream<Bool>.makeStream()
            let key = fixture.key(LibraryItemFixtures.book())
            let waiting = Task { _ = signal.yield(await fixture.nextCheckpoint() == .waiting(key)) }
            defer { waiting.cancel() }
            let deleting = Task {
                defer { signal.yield(false) }  // Negative control: cleanup before a wait receipt FAILS immediately.
                let result = try await manager.sweepItem(
                    key, files: [orphan], folders: [], protecting: [], changedBefore: .distantFuture)
                #expect(clones.withLock { $0 } == (cancelCapture ? [] : [0, 1, 2]))
                return result
            }
            // Genuine manager wait receipt BEFORE store capture begins. No store -> manager
            // callback/wait cycle and no assumption that a blocked store permits actor reentry.
            #expect(await events.first { _ in true } == true)
            if cancelCapture { capturing.cancel() }
            release.open()
            waiting.cancel()
            await waiting.value
            let captured = await capturing.result
            let cleaned = await deleting.result  // Acknowledge both tasks even when one failed.
            if cancelCapture {
                #expect(throws: CancellationError.self) { try captured.get() }
                #expect(try snapshotDirectories(fixture).isEmpty)
            } else {
                let set = try captured.get()
                #expect(set.entries.count == 3)
                for entry in set.entries { #expect(!(try Data(contentsOf: entry.url)).isEmpty) }
                try set.revokeAndUnlink()
            }
            #expect(try cleaned.get().removedFiles == [orphan])
            #expect(!FileManager.default.fileExists(atPath: orphanURL.path))
            #expect(try await fixture.localItems.item(id: item.id) == item)
        }

        @Test func observesPublicationAndHandOffAfterCaptureOnTheSameExecutor() async throws {
            let fixture = try await makeFixture()
            #expect((fixture.store.modelExecutor as AnyObject) === (fixture.localItems.modelExecutor as AnyObject))
            let item = try await prepare(fixture)
            let key = fixture.key(LibraryItemFixtures.book())
            let part = DownloadPartDTO(
                kind: .cover, serverPath: "/generated-cover", filename: "cover.jpg", mimeType: "image/jpeg",
                expectedBytes: 4, destinationRelativePath: item.relativeDirectory + "/cover.jpg")
            let record = DownloadRecordDTO(
                key: key, mediaType: .book, title: item.title,
                relativeDirectory: item.relativeDirectory, media: item.media, parts: [part])
            _ = try await fixture.store.upsertRecord(record)
            let attempt = UUID()
            #expect(
                try await fixture.store.beginRunning(partID: part.id, expecting: [.queued], attempt: .begin(attempt)))
            let (entered, signal) = AsyncStream<Void>.makeStream()
            let (attempted, didAttempt) = AsyncStream<Void>.makeStream()
            let release = DispatchSemaphore(value: 0)
            let events = Mutex<[String]>([])
            let storage = try storage(
                fixture,
                hooks: .init(
                    beforeClone: { index in
                        if index == 0 {
                            signal.yield(())
                            guard release.wait(timeout: .now() + 10) == .success else {
                                throw AudioSnapshotError.system("test publication deadline", ETIMEDOUT)
                            }
                        }
                    }, verifyClone: { index in events.withLock { $0.append("clone\(index)") } }))
            let capturing = Task {
                defer { signal.finish() }; return try await capture(storage, fixture)
            }
            guard await entered.first(where: { _ in true }) != nil else {
                _ = try await capturing.value
                Issue.record("Capture ended without reaching its generated checkpoint")
                return
            }
            let cover = try fixture.locations.fileURL(forRelativePath: part.destinationRelativePath)
            let publishing = Task {
                didAttempt.yield(())
                let result = try await fixture.store.completePart(partID: part.id, attemptID: attempt, finalBytes: 4) {
                    events.withLock { $0.append("publish") }
                    try Data("test".utf8).write(to: cover)
                }
                _ = try await fixture.localItems.handOff(recordID: record.id)
                events.withLock { $0.append("handOff") }
                return result
            }
            _ = await attempted.first { _ in true }
            // Task-start is NOT a queued-executor receipt. This records observed order only;
            // exclusion evidence is the shared executor identity + non-suspending capture code.
            release.signal()
            let set = try await capturing.value
            #expect(try await publishing.value)
            #expect(events.withLock { $0 } == ["clone0", "clone1", "clone2", "publish", "handOff"])
            #expect(set.item == item)
            #expect(try await fixture.store.record(id: record.id) == nil)
            try set.revokeAndUnlink()
        }

        @Test func rejectsSymlinkAliasAtTrustedRootInsteadOfResolvingIt() async throws {
            let fixture = try await makeFixture()
            _ = try await prepare(fixture)
            let alias = fixture.root.appending(path: "generated-root-alias")
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.root)
            defer { try? FileManager.default.removeItem(at: alias) }
            #expect(throws: AudioSnapshotError.system("open directory", ELOOP)) {
                try AudioSnapshotStorage(locations: DownloadLocations(root: alias), capacity: Capacity())
            }
        }

        @Test func mismatchedManagerRootCannotSupplyMetadataForOtherBytes() async throws {
            let source = try await makeFixture()
            _ = try await prepare(source)
            let other = try await makeFixture()
            _ = try await prepare(other)
            let storage = try storage(source)
            await #expect(throws: AudioSnapshotError.unsafeSource) {
                try await storage.capture(
                    using: other.makeManager(), key: other.key(LibraryItemFixtures.book()),
                    serverAddress: "https://abs.example.com", serverUserID: "usr_1")
            }
            #expect(try snapshotDirectories(source).isEmpty)
        }

        @Test func captureRevalidatesOwnerInodeWithoutReplacingOrUnlinkingEitherName() async throws {
            let fixture = try await makeFixture()
            _ = try await prepare(fixture)
            let storage = try storage(fixture)
            let active = try await capture(storage, fixture)
            try await storage.promoteCandidate(active)
            let root = fixture.root.appending(path: "AudioSourceSets")
            let owner = root.appending(path: ".owner")
            let preserved = root.appending(path: ".owner-preserved-by-test")
            let before = try ownerIdentity(owner)
            try FileManager.default.moveItem(at: owner, to: preserved)
            let fd = open(owner.path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, mode_t(0o600))
            try #require(fd >= 0)
            close(fd)
            await #expect(throws: AudioSnapshotError.unsafeNamespace) { try await capture(storage, fixture) }
            #expect(try ownerIdentity(preserved) == before)
            #expect(try ownerIdentity(owner) != before)
            #expect(active.entries.allSatisfy { FileManager.default.fileExists(atPath: $0.url.path) })
        }

        @Test func captureRevalidatesDownloadsAndNamespaceWithoutRepairingThem() async throws {
            let fixture = try await makeFixture()
            _ = try await prepare(fixture)
            let storage = try storage(fixture)
            let moved = fixture.root.appending(path: "preserved-generated-downloads")
            try FileManager.default.moveItem(at: fixture.locations.downloadsRoot, to: moved)
            try FileManager.default.createSymbolicLink(at: fixture.locations.downloadsRoot, withDestinationURL: moved)
            await #expect(throws: (any Error).self) { try await capture(storage, fixture) }
            #expect(try snapshotDirectories(fixture).isEmpty)
            // Restore only this generated fixture so the second refusal reaches namespace checks.
            try FileManager.default.removeItem(at: fixture.locations.downloadsRoot)
            try FileManager.default.moveItem(at: moved, to: fixture.locations.downloadsRoot)
            let root = fixture.root.appending(path: "AudioSourceSets")
            #expect(chmod(root.path, 0o770) == 0)
            await #expect(throws: (any Error).self) { try await capture(storage, fixture) }
            var unchanged = stat()
            #expect(lstat(root.path, &unchanged) == 0)
            #expect(unchanged.st_mode & 0o777 == 0o770)
        }

        /// Only lock exclusion/release and actual constructor cleanup, not app-mid-clone crash proof.
        @Test(arguments: [false, true])
        func independentOwnerExcludesCleanupThenExitOrKillReleasesExactInode(killHelper: Bool) async throws {
            let fixture = try await makeFixture()
            _ = try await prepare(fixture)
            var storage: AudioSnapshotStorage? = try self.storage(fixture)
            var active: OwnedAudioSnapshotSet? = try await capture(#require(storage), fixture)
            try await storage?.promoteCandidate(#require(active))
            var candidate: OwnedAudioSnapshotSet? = try await capture(#require(storage), fixture)
            let oldIDs = [try #require(active).id, try #require(candidate).id]
            let oldFiles = try #require(active).entries.map(\.url) + #require(candidate).entries.map(\.url)
            let root = fixture.root.appending(path: "AudioSourceSets")
            let owner = root.appending(path: ".owner")
            let before = try ownerIdentity(owner)
            let listing = try FileManager.default.contentsOfDirectory(atPath: root.path).sorted()
            #expect(listing.count == 3)
            weak var releasedStorage = storage
            weak var releasedActive = active
            weak var releasedCandidate = candidate
            active = nil
            candidate = nil
            storage = nil
            try #require(releasedStorage == nil && releasedActive == nil && releasedCandidate == nil)
            #expect(oldFiles.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })

            let helper = Process()
            let input = Pipe()
            let output = Pipe()
            let diagnostics = Pipe()
            helper.executableURL = URL(filePath: "/usr/bin/python3")
            helper.arguments = [
                "-c",
                """
                import fcntl, os, sys, time
                def mark(stage):
                    print('helper-stage', stage, time.monotonic_ns(), file=sys.stderr, flush=True)
                mark('body')
                fd = os.open(sys.argv[1], os.O_RDWR | os.O_NOFOLLOW)
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                mark('locked')
                st = os.fstat(fd)
                mark('ready-before-flush')
                print(os.getpid(), st.st_dev, st.st_ino, flush=True)
                mark('ready-after-flush')
                if os.read(0, 1) != b'x':
                    raise RuntimeError('missing owned exit barrier')
                os.close(fd)
                """,
                owner.path,
            ]
            helper.standardInput = input
            helper.standardOutput = output
            helper.standardError = diagnostics
            var receipt = HelperReceipt(
                caseName: killHelper ? "sigkill" : "exit",
                diagnosticFD: diagnostics.fileHandleForReading.fileDescriptor,
                redactions: [fixture.root.resolvingSymlinksInPath().path, fixture.root.path, NSHomeDirectory()])
            // Missing Python/run errors are test failures, never skipped qualification.
            try helper.run()
            let pid = helper.processIdentifier
            receipt.runReturned(pid: pid)
            defer {
                if helper.isRunning { _ = Darwin.kill(pid, SIGKILL) }
                do { try helperExit(helper) } catch { Issue.record(error) }
                try? input.fileHandleForWriting.close()
                try? input.fileHandleForReading.close()
                try? output.fileHandleForReading.close()
                try? output.fileHandleForWriting.close()
                try? diagnostics.fileHandleForReading.close()
                try? diagnostics.fileHandleForWriting.close()
            }
            do {
                let barrier = try await helperBarrier(
                    helper, output.fileHandleForReading.fileDescriptor, receipt: &receipt)
                let fields = barrier.split(separator: " ")
                try #require(fields.count == 3)
                try #require(Int32(fields[0]) == pid)
                try #require(UInt64(fields[1]) == before.device && UInt64(fields[2]) == before.inode)
                #expect(throws: AudioSnapshotError.busy) { try self.storage(fixture) }
                #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted() == listing)
                #expect(try ownerIdentity(owner) == before)
                #expect(oldFiles.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
                if killHelper {
                    try #require(Darwin.kill(pid, SIGKILL) == 0)
                } else {
                    try input.fileHandleForWriting.write(contentsOf: Data([UInt8(ascii: "x")]))
                }
                try helperExit(helper)
                #expect(helper.terminationReason == (killHelper ? .uncaughtSignal : .exit))
                #expect(helper.terminationStatus == (killHelper ? SIGKILL : 0))
                receipt.recordHelperState(helper)
                receipt.emit("returned")
            } catch {
                receipt.recordHelperState(helper)
                receipt.emit("failure")
                if helper.isRunning { _ = Darwin.kill(pid, SIGKILL) }
                try helperExit(helper)
                throw error
            }
            var fresh: AudioSnapshotNamespace? = try AudioSnapshotNamespace(locations: fixture.locations)
            #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == [".owner"])
            #expect(try ownerIdentity(owner) == before)
            #expect(oldFiles.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
            // Unknown inert IDs are denied; only the file checks above prove artifact cleanup.
            for id in oldIDs { #expect(try #require(fresh).isRevoked(id)) }
            fresh = nil
            let unknown = root.appending(path: "unknown-generated-entry")
            try Data("preserve".utf8).write(to: unknown)
            #expect(throws: (any Error).self) { try self.storage(fixture) }
            #expect(try Data(contentsOf: unknown) == Data("preserve".utf8))
            #expect(try ownerIdentity(owner) == before)
        }

        private struct OwnerIdentity: Equatable {
            let device: UInt64
            let inode: UInt64
        }

        private func ownerIdentity(_ url: URL) throws -> OwnerIdentity {
            var info = stat()
            try #require(lstat(url.path, &info) == 0)
            try #require(info.st_mode & S_IFMT == S_IFREG)
            return OwnerIdentity(device: UInt64(info.st_dev), inode: UInt64(info.st_ino))
        }

        private func barrierPipe(_ bytes: [UInt8]) throws -> (reader: Int32, writer: Int32) {
            var descriptors: [Int32] = [-1, -1]
            try #require(pipe(&descriptors) == 0)
            let (reader, writer) = (descriptors[0], descriptors[1])
            var transferred = false
            defer {
                if !transferred { close(reader); close(writer) }
            }
            // Set CLOEXEC immediately, before any await; unrelated children must not retain these ends.
            try #require(fcntl(reader, F_SETFD, FD_CLOEXEC) == 0 && fcntl(writer, F_SETFD, FD_CLOEXEC) == 0)
            let flags = fcntl(reader, F_GETFL)
            try #require(flags >= 0 && fcntl(reader, F_SETFL, flags | O_NONBLOCK) == 0)
            let written = bytes.withUnsafeBytes { Darwin.write(writer, $0.baseAddress, $0.count) }
            try #require(written == bytes.count)
            transferred = true
            return (reader, writer)
        }

        private struct BarrierScript: Sendable {
            let base = ContinuousClock.now
            var deadline: ContinuousClock.Instant { base.advanced(by: .seconds(5)) }
            struct State: Sendable {
                var now: ContinuousClock.Instant
                var polls = 0
                var reads = 0
            }
            func io(
                lateStart: Bool = false, lateRead: Bool = false, retries: Bool = false, hup: Bool = false
            ) -> BarrierIO {
                let deadline = deadline
                let state = Mutex(State(now: lateStart ? deadline.advanced(by: .nanoseconds(1)) : base))
                return BarrierIO(
                    now: { state.withLock { $0.now } },
                    poll: { fd, milliseconds in
                        state.withLock { state in
                            state.polls += 1
                            // Exhaustion always crosses the deadline, even if a regression stops reading.
                            if state.polls > 8 {
                                state.now = deadline.advanced(by: .seconds(10))
                                return (0, 0, 0)
                            }
                            if retries && state.polls == 1 { return (-1, 0, EINTR) }
                            let result = BarrierIO.live.poll(fd, milliseconds)
                            return (
                                result.result, hup && result.result > 0 ? Int16(POLLHUP) : result.revents, result.error
                            )
                        }
                    },
                    read: { fd, limit in
                        state.withLock { state in
                            state.reads += 1
                            if fd < 0 || state.reads > 8 {
                                state.now = deadline.advanced(by: .seconds(10))
                                return ([], -1, EAGAIN)
                            }
                            if retries && state.reads == 1 { return ([], -1, EAGAIN) }
                            let result = BarrierIO.live.read(fd, limit)
                            if lateRead { state.now = deadline.advanced(by: .nanoseconds(1)) }
                            return result
                        }
                    })
            }
        }

        /// Value mapping has no clock dependency; this does not simulate a delayed real Swift executor.
        @Test func helperBarrierAcceptsOnTimeDecisionDespiteLateMapping() async throws {
            let pipe = try barrierPipe(Array("ready\n".utf8))
            defer { close(pipe.reader); close(pipe.writer) }
            let script = BarrierScript()
            let io = script.io()
            let wait = try await Self.barrierLine(fd: pipe.reader, deadline: script.deadline, io: io)
            _ = io.read(-1, 0)  // Advance only the injected clock, after the worker has decided.
            #expect(io.now() > script.deadline)
            #expect(wait.decided < script.deadline)
            #expect(try Self.barrierValue(wait) == "ready")
        }

        @Test func helperBarrierLateWorkerDoesNotReadBufferedLine() async throws {
            let pipe = try barrierPipe(Array("ready\n".utf8))
            defer { close(pipe.reader); close(pipe.writer) }
            let script = BarrierScript()
            let wait = try await Self.barrierLine(
                fd: pipe.reader, deadline: script.deadline, io: script.io(lateStart: true))
            #expect(wait.outcome == .timeout && wait.polls == 0 && wait.reads == 0)
            #expect(wait.bytes.isEmpty)
            #expect(throws: AudioSnapshotError.system("helper barrier timeout", ETIMEDOUT)) {
                try Self.barrierValue(wait)
            }
            // Diagnostic-only drain on the original descriptor, never a second chance to pass.
            #expect(BarrierIO.live.read(pipe.reader, 256).bytes == Array("ready\n".utf8))
        }

        @Test func helperBarrierReadFinishingAfterDeadlineCannotPass() async throws {
            let pipe = try barrierPipe(Array("ready\n".utf8))
            defer { close(pipe.reader); close(pipe.writer) }
            let script = BarrierScript()
            let wait = try await Self.barrierLine(
                fd: pipe.reader, deadline: script.deadline, io: script.io(lateRead: true))
            #expect(wait.outcome == .timeout)
            #expect(wait.bytes == Array("ready\n".utf8))
            #expect(wait.decided == script.deadline.advanced(by: .nanoseconds(1)))
        }

        @Test func helperBarrierRetriesInterruptedPollAndUnavailableRead() async throws {
            let pipe = try barrierPipe(Array("ready\n".utf8))
            defer { close(pipe.reader); close(pipe.writer) }
            let script = BarrierScript()
            let wait = try await Self.barrierLine(
                fd: pipe.reader, deadline: script.deadline, io: script.io(retries: true))
            #expect(wait.outcome == .ready("ready"))
            #expect(wait.polls == 3 && wait.reads == 2)
        }

        @Test func helperBarrierReadsHangupDataBeforeExactEOFError() async throws {
            let pipe = try barrierPipe(Array("abc".utf8))
            defer { close(pipe.reader) }
            close(pipe.writer)
            let script = BarrierScript()
            let wait = try await Self.barrierLine(
                fd: pipe.reader, deadline: script.deadline, io: script.io(hup: true))
            #expect(wait.outcome == .eof && wait.bytes == Array("abc".utf8))
            #expect(wait.polls == 2 && wait.reads == 2)
            #expect(throws: AudioSnapshotError.system("helper barrier eof", EPIPE)) { try Self.barrierValue(wait) }
        }

        @Test func helperBarrierBoundsOverLimitReadAt1025Bytes() async throws {
            let pipe = try barrierPipe([UInt8](repeating: 97, count: 1025))
            defer { close(pipe.reader); close(pipe.writer) }
            let script = BarrierScript()
            let wait = try await Self.barrierLine(fd: pipe.reader, deadline: script.deadline, io: script.io())
            #expect(wait.outcome == .overLimit && wait.bytes.count == 1025)
            #expect(wait.polls == 5 && wait.reads == 5)
        }

        @Test func helperBarrierClosesDuplicateBeforeReturning() async throws {
            let pipe = try barrierPipe(Array("ready\n".utf8))
            var readerOpen = true
            defer {
                if readerOpen { close(pipe.reader) }
                close(pipe.writer)
            }
            try #require(fcntl(pipe.writer, F_SETNOSIGPIPE, 1) == 0)
            let wait = try await Self.barrierLine(
                fd: pipe.reader, deadline: ContinuousClock.now.advanced(by: .seconds(5)))
            #expect(try Self.barrierValue(wait) == "ready")
            close(pipe.reader)
            readerOpen = false
            // Kernel ownership evidence, not an fd-number check subject to parallel reuse.
            // A child inheriting an end in the pipe/fcntl window can only cause a false failure.
            var byte: UInt8 = 120
            let written = Darwin.write(pipe.writer, &byte, 1)
            let error = errno
            #expect(written == -1 && error == EPIPE)
        }

        private struct BarrierIO: Sendable {
            var now: @Sendable () -> ContinuousClock.Instant
            var poll: @Sendable (Int32, Int32) -> (result: Int32, revents: Int16, error: Int32)
            var read: @Sendable (Int32, Int) -> (bytes: [UInt8], count: Int, error: Int32)

            static let live = BarrierIO(
                now: { ContinuousClock.now },
                poll: { fd, milliseconds in
                    var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                    let result = Darwin.poll(&descriptor, 1, milliseconds)
                    let error = errno
                    return (result, descriptor.revents, error)
                },
                read: { fd, limit in
                    var buffer = [UInt8](repeating: 0, count: limit)
                    let result = buffer.withUnsafeMutableBytes { bytes in
                        let count = Darwin.read(fd, bytes.baseAddress, bytes.count)
                        let error = errno
                        return (count, error)
                    }
                    return (Array(buffer.prefix(max(0, result.0))), result.0, result.1)
                })
        }

        private enum BarrierOutcome: Sendable, Equatable {
            case ready(String), timeout, eof, overLimit, failed(String, Int32)
        }

        private struct BarrierWait: Sendable {
            var outcome: BarrierOutcome = .timeout
            var bytes = [UInt8]()
            var polls = 0
            var reads = 0
            var workerStarted: ContinuousClock.Instant
            var decided: ContinuousClock.Instant
        }

        private static func waitForLine(
            fd: Int32, deadline: ContinuousClock.Instant, io: BarrierIO
        ) -> BarrierWait {
            let started = io.now()
            var wait = BarrierWait(workerStarted: started, decided: started)
            while true {
                wait.decided = io.now()
                guard wait.decided < deadline else { return wait }
                let remaining = (deadline - wait.decided).components
                let milliseconds = min(
                    100,
                    max(
                        1,
                        remaining.seconds > 0
                            ? 100 : (remaining.attoseconds + 999_999_999_999_999) / 1_000_000_000_000_000))
                wait.polls += 1
                let polled = io.poll(fd, Int32(milliseconds))
                if polled.result < 0 {
                    if polled.error == EINTR || polled.error == EAGAIN { continue }
                    wait.outcome = .failed("poll", polled.error)
                } else if polled.result == 0 {
                    continue
                } else if polled.revents & Int16(POLLNVAL) != 0 {
                    wait.outcome = .failed("poll", EBADF)
                } else if polled.revents & Int16(POLLIN | POLLHUP | POLLERR) != 0 {
                    wait.reads += 1
                    let read = io.read(fd, min(256, 1025 - wait.bytes.count))
                    wait.decided = io.now()
                    if read.count > 0 { wait.bytes.append(contentsOf: read.bytes) }
                    // The worker decides AFTER the read; late buffered lines never pass.
                    guard wait.decided < deadline else { return wait }
                    if read.count < 0 {
                        if read.error == EINTR || read.error == EAGAIN { continue }
                        wait.outcome = .failed("read", read.error)
                    } else if read.count == 0 {
                        wait.outcome = .eof
                    } else if wait.bytes.count > 1024 {
                        wait.outcome = .overLimit
                    } else if wait.bytes.last == 10 {
                        wait.outcome = .ready(String(decoding: wait.bytes.dropLast(), as: UTF8.self))
                    } else {
                        continue
                    }
                    return wait
                } else {
                    continue
                }
                wait.decided = io.now()
                return wait
            }
        }

        private static func barrierLine(
            fd: Int32, deadline: ContinuousClock.Instant, io: BarrierIO = .live
        ) async throws -> BarrierWait {
            let duplicate = fcntl(fd, F_DUPFD_CLOEXEC, 0)
            let error = errno
            guard duplicate >= 0 else { throw AudioSnapshotError.system("helper barrier dup", error) }
            // Off the cooperative executor, without claiming a dedicated thread or an OS deadline.
            // Cancellation cannot release ownership before the actual I/O has finished.
            return await withCheckedContinuation { continuation in
                DispatchQueue(label: "helper-barrier-\(UUID().uuidString)", qos: .userInitiated).async {
                    let wait = waitForLine(fd: duplicate, deadline: deadline, io: io)
                    close(duplicate)
                    continuation.resume(returning: wait)
                }
            }
        }

        private static func barrierValue(_ wait: BarrierWait) throws -> String {
            switch wait.outcome {
            case .ready(let line): return line
            case .timeout: throw AudioSnapshotError.system("helper barrier timeout", ETIMEDOUT)
            // EOF has no meaningful errno; do not reuse a previous syscall's stale errno.
            case .eof: throw AudioSnapshotError.system("helper barrier eof", EPIPE)
            case .failed(let operation, let error):
                throw AudioSnapshotError.system("helper barrier " + operation, error)
            case .overLimit:
                try #require(wait.bytes.count <= 1024)
                throw AudioSnapshotError.system("helper barrier over limit", EOVERFLOW)
            }
        }

        private func helperBarrier(
            _ helper: Process, _ fd: Int32, receipt: inout HelperReceipt
        ) async throws -> String {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(5))
            let flags = fcntl(fd, F_GETFL)
            try #require(flags >= 0 && fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0)
            receipt.beginBarrier()
            defer { receipt.endBarrier() }
            let wait = try await Self.barrierLine(fd: fd, deadline: deadline)
            receipt.record(wait, resumed: clock.now)
            receipt.drainDiagnostics()
            if case .ready = wait.outcome {
                receipt.barrier = .ready
            } else if wait.outcome == .timeout {
                // Diagnostic drain only: bytes seen after the deadline never turn a timeout into success.
                receipt.recordTimeout(
                    helper, stdoutFD: fd, partialStdout: wait.bytes, afterDeadline: wait.decided - deadline)
            }
            return try Self.barrierValue(wait)
        }

        /// Diagnostic evidence for hosted helper-barrier failures; it never decides pass or fail.
        /// Python marker times are its `time.monotonic_ns()`; their equality with `uptimeRawNs` is unverified.
        private struct HelperReceipt {
            enum Barrier: String { case pending, ready, timeout }
            var barrier = Barrier.pending
            private var polls = 0
            private var reads = 0
            private let clock: ContinuousClock
            private let origin: ContinuousClock.Instant
            private let originUptimeNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            private let caseName: String
            private let diagnosticFD: Int32?
            private let redactions: [String]
            private var pid: Int32?
            private var runReturnedMs: Int?
            private var barrierStartMs: Int?
            private var barrierEndMs: Int?
            private var workerStartMs: Int?
            private var decidedMs: Int?
            private var awaitResumeLatenessMs: Int?
            private var timeoutLatenessMs: Int?
            private var stderrFirstDrainedMs: Int?
            private var running: Bool?
            private var termination: String?
            private var helperStderr = [UInt8]()
            private var lateStdout = [UInt8]()

            init(caseName: String, diagnosticFD: Int32, redactions: [String]) {
                let clock = ContinuousClock()
                self.clock = clock
                origin = clock.now
                self.caseName = caseName
                self.redactions = redactions.sorted { $0.count > $1.count }
                let flags = fcntl(diagnosticFD, F_GETFL)
                // A failed nonblocking setup disables diagnostics reads instead of risking a blocking read.
                self.diagnosticFD =
                    flags >= 0 && fcntl(diagnosticFD, F_SETFL, flags | O_NONBLOCK) == 0 ? diagnosticFD : nil
            }

            private var elapsedMs: Int { Self.milliseconds(clock.now - origin) }
            private static func milliseconds(_ duration: Duration) -> Int {
                let parts = duration.components
                return max(0, Int(parts.seconds) * 1000 + Int(parts.attoseconds / 1_000_000_000_000_000))
            }

            mutating func runReturned(pid: Int32) {
                self.pid = pid
                runReturnedMs = elapsedMs
            }
            mutating func beginBarrier() { barrierStartMs = elapsedMs }
            mutating func endBarrier() { barrierEndMs = elapsedMs }
            mutating func record(_ wait: BarrierWait, resumed: ContinuousClock.Instant) {
                polls = wait.polls
                reads = wait.reads
                workerStartMs = Self.milliseconds(wait.workerStarted - origin)
                decidedMs = Self.milliseconds(wait.decided - origin)
                awaitResumeLatenessMs = Self.milliseconds(resumed - wait.decided)
            }
            mutating func drainDiagnostics() {
                let before = helperStderr.count
                if let diagnosticFD { Self.drain(diagnosticFD, into: &helperStderr) }
                if stderrFirstDrainedMs == nil && helperStderr.count > before { stderrFirstDrainedMs = elapsedMs }
            }
            mutating func recordTimeout(
                _ helper: Process, stdoutFD: Int32, partialStdout: [UInt8], afterDeadline: Duration
            ) {
                barrier = .timeout
                timeoutLatenessMs = Self.milliseconds(afterDeadline)
                lateStdout = partialStdout
                Self.drain(stdoutFD, into: &lateStdout)
                recordHelperState(helper)
            }
            /// `terminationStatus` raises while the child still runs, so read it only after exit.
            mutating func recordHelperState(_ helper: Process) {
                running = helper.isRunning
                if helper.isRunning == false {
                    termination = "\(helper.terminationReason == .exit ? "exit" : "signal"):\(helper.terminationStatus)"
                }
                drainDiagnostics()
            }

            func emit(_ label: String) {
                func field(_ value: Int?) -> String { value.map(String.init) ?? "n/a" }
                func flag(_ value: Bool?) -> String { value.map(String.init) ?? "n/a" }
                let fields: [String] = [
                    "[helper-receipt] \(label)",
                    "case=\(caseName)",
                    "barrier=\(barrier.rawValue)",
                    "pid=\(pid.map(String.init) ?? "n/a")",
                    "running=\(flag(running))",
                    "termination=\(termination ?? "n/a")",
                    "runReturnedMs=\(field(runReturnedMs))",
                    "barrierStartMs=\(field(barrierStartMs))",
                    "barrierEndMs=\(field(barrierEndMs))",
                    "polls=\(polls)",
                    "reads=\(reads)",
                    "workerStartMs=\(field(workerStartMs))",
                    "decidedMs=\(field(decidedMs))",
                    "awaitResumeLatenessMs=\(field(awaitResumeLatenessMs))",
                    "timeoutLatenessMs=\(field(timeoutLatenessMs))",
                    "stderrReads=\(diagnosticFD == nil ? "disabled" : "enabled")",
                    "stderrFirstDrainedMs=\(field(stderrFirstDrainedMs))",
                    "stderrBytes=\(helperStderr.count)",
                    "stderrAtCap=\(helperStderr.count >= Self.captureLimit)",
                    "lateStdoutBytes=\(lateStdout.count)",
                    "lateStdoutAtCap=\(lateStdout.count >= Self.captureLimit)",
                    "uptimeRawNs=\(originUptimeNs)",
                    "cpus=\(ProcessInfo.processInfo.activeProcessorCount)",
                    "stderr=\"\(escaped(helperStderr))\"",
                    "lateStdout=\"\(escaped(lateStdout))\"",
                ]
                print(fields.joined(separator: " "))
            }

            /// Raw capture cap per stream; reaching it means output may have been clipped, not that it was.
            private static let captureLimit = 1024

            private static func drain(_ fd: Int32, into bytes: inout [UInt8]) {
                var buffer = [UInt8](repeating: 0, count: 256)
                while bytes.count < captureLimit {
                    let count = read(fd, &buffer, min(buffer.count, captureLimit - bytes.count))
                    if count <= 0 { return }
                    bytes.append(contentsOf: buffer.prefix(count))
                }
            }

            /// Redacts generated and home paths, escapes non-printable text and caps the result at 512 bytes.
            private func escaped(_ bytes: [UInt8]) -> String {
                var text = String(decoding: bytes, as: UTF8.self)
                for path in redactions where !path.isEmpty {
                    text = text.replacingOccurrences(of: path, with: "<redacted>")
                }
                var output = ""
                for scalar in text.unicodeScalars {
                    let piece: String
                    switch scalar.value {
                    case 0x22, 0x5C: piece = "\\" + String(scalar)
                    case 0x20...0x7E: piece = String(scalar)
                    case 10: piece = "\\n"
                    default: piece = "\\u{" + String(scalar.value, radix: 16) + "}"
                    }
                    if output.utf8.count + piece.utf8.count > 512 { return output + "[truncated]" }
                    output += piece
                }
                return output
            }
        }

        /// Bounded owned-child reap even when the surrounding test task has been cancelled.
        private func helperExit(_ helper: Process) throws {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(5))
            while helper.isRunning && clock.now < deadline { usleep(10_000) }
            try #require(!helper.isRunning)
        }

        private func snapshotDirectories(_ fixture: ManagerFixture) throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: fixture.root.appending(path: "AudioSourceSets").path)
                .filter { $0 != ".owner" }
        }
    }
#else
    @Suite struct AudioSnapshotUnsupportedPlatformTests {
        @Test func refusesUnverifiedCreationTimeProtection() throws {
            #expect(throws: AudioSnapshotError.unsupportedPlatform) {
                try AudioSnapshotStorage(
                    locations: DownloadLocations(root: .temporaryDirectory), capacity: UnsupportedCapacity())
            }
        }
        private struct UnsupportedCapacity: StorageCapacityProviding {
            func availableCapacity() -> Int64 { Int64.max }
        }
    }
#endif
