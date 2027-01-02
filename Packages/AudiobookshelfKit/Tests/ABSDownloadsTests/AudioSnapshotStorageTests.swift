import ABSCore
import ABSPlayback
import Darwin
import Dispatch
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
            try #require(try FileManager.default.contentsOfDirectory(atPath: canonical.path).isEmpty)
            let layout = try AudioSnapshotFixtureLayout(container: canonical)
            let fixture = try await ManagerFixture(root: layout.support, snapshotLayout: layout)
            transferred = true
            return fixture
        }

        private func storage(
            _ fixture: ManagerFixture, bytes: Int64 = Int64.max,
            hooks: AudioSnapshotNamespace.Hooks = .init(),
            creationMode: AudioSnapshotCreationMode = .clone
        ) throws -> AudioSnapshotStorage {
            try AudioSnapshotStorage(
                locations: fixture.locations, fixture: #require(fixture.snapshotLayout).roots,
                capacity: Capacity(bytes: bytes), hooks: hooks, creationMode: creationMode)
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

        private actor SpeechBarrier {
            private var open = false
            private var waiters: [CheckedContinuation<Void, Never>] = []
            func wait() async {
                if open { return }
                await withCheckedContinuation { waiters.append($0) }
            }
            func release() {
                open = true
                let pending = waiters
                waiters.removeAll()
                for waiter in pending { waiter.resume() }
            }
        }

        private func issueSpeech(
            _ fixture: ManagerFixture, storage: AudioSnapshotStorage, manager: DownloadManager
        ) async throws -> TranscriptionInputOwner {
            manager.audioSets.install(storage)
            return try await manager.issueTranscriptionInput(
                key: fixture.key(LibraryItemFixtures.book()),
                serverAddress: "https://abs.example.com", serverUserID: "usr_1")
        }

        /// Generated host files exercise sequencing, never physical iOS protection enforcement.
        private struct CopyFileSystem: AudioProtectedTrackFileSystem, Sendable {
            var created: @Sendable (URL) throws -> Void = { _ in }
            var observed: @Sendable (URL) throws -> Void = { _ in }
            func createEmpty(at url: URL) throws {
                let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
                guard fd >= 0 else { throw AudioSnapshotError.system("generated empty leaf", errno) }
                close(fd)
                try created(url)
            }
            func protectionClass(at url: URL) throws -> FileProtectionType? {
                try observed(url)
                return .completeUntilFirstUserAuthentication
            }
        }

        private func prepareCopy(_ fixture: ManagerFixture) async throws -> LocalLibraryItemDTO {
            let item = try await prepare(fixture)
            for (index, file) in item.files.filter({ $0.kind == .audio }).enumerated() {
                try Data(repeating: UInt8(index + 1), count: AudioBoundedTrackCopy.bufferSize * 2 + 19)
                    .write(to: fixture.locations.fileURL(forRelativePath: file.relativePath))
            }
            return item
        }

        /// Real ordinary local session resolution, without opening a decoder or using Speech.
        private func ordinaryURLs(_ fixture: ManagerFixture, manager: DownloadManager) async throws -> [URL] {
            let service = LocalPlaybackSessionService(
                serverConnectionID: fixture.connectionID, items: fixture.localItems,
                progress: LocalProgressStore(modelContainer: fixture.container),
                fileURL: { try fixture.locations.fileURL(forRelativePath: $0) },
                audioSets: manager.audioSetProvider)
            let session = try await service.startSession(
                itemID: LibraryItemFixtures.book().id, episodeID: nil, forceTranscode: false)
            let resolved = try await service.resolveStream(for: session)
            #expect(resolved.audioSet == nil)
            try await service.closeSession(id: session.id, report: nil)
            return resolved.urls
        }

        @Test(arguments: ["pending", "dto", "admission"])
        func protectedCopySuspensionLeavesStoreFreeAndFinalTurnRejectsOriginalChange(_ change: String) async throws {
            let fixture = try await makeFixture()
            let item = try await prepareCopy(fixture)
            let manager = fixture.makeManager()
            let entered = SpeechBarrier()
            let resume = SpeechBarrier()
            let finished = Mutex<Set<String>>([])
            let fs = CopyFileSystem(observed: { url in
                if (try Data(contentsOf: url)).count > 0 { _ = finished.withLock { $0.insert(url.lastPathComponent) } }
            })
            let storage = try storage(
                fixture,
                hooks: .init(beforeProtectedCopy: {
                    await entered.release()
                    await resume.wait()
                }), creationMode: .protectedCopy(fs))
            let task = Task { try await issueSpeech(fixture, storage: storage, manager: manager) }
            await entered.wait()
            let ordinary = try await ordinaryURLs(fixture, manager: manager)
            #expect(ordinary.count == 3)
            #expect(try await fixture.localItems.item(id: item.id) == item)
            switch change {
            case "pending":
                let file = try #require(item.files.first { $0.kind == .audio })
                let part = DownloadPartDTO(
                    kind: .audio, serverPath: "/generated", filename: file.filename, mimeType: file.mimeType,
                    expectedBytes: file.size, destinationRelativePath: file.relativePath)
                let record = DownloadRecordDTO(
                    key: fixture.key(LibraryItemFixtures.book()), mediaType: .book, title: item.title,
                    relativeDirectory: item.relativeDirectory, media: item.media, parts: [part])
                _ = try await fixture.store.upsertRecord(record)
            case "dto":
                #expect(
                    try await fixture.localItems.updateCover(
                        itemID: item.id, relativePath: nil, updatedAt: nil))
            default:
                let closure = manager.sourceGate.beginClosing(fixture.key(LibraryItemFixtures.book()))
                closure.finish()  // New admissions would pass; the frozen original must not.
            }
            await resume.release()
            switch change {
            case "pending":
                await #expect(throws: LocalItemStore.StoreError.audioReplacementPending) { try await task.value }
            case "dto":
                await #expect(throws: AudioSnapshotError.invalidMetadata) { try await task.value }
            default:
                await #expect(throws: AudioSnapshotError.sourceChanged) { try await task.value }
            }
            if change != "admission" { #expect(finished.withLock { $0 } == ["0", "1", "2"]) }
            #expect(try snapshotDirectories(fixture).isEmpty)
            for url in ordinary { #expect((try Data(contentsOf: url)).count > AudioBoundedTrackCopy.bufferSize) }
        }

        @Test func protectedCopyOpensAllFDsBeforeFirstLeafAndRejectsPublishedReplacement() async throws {
            let fixture = try await makeFixture()
            let item = try await prepareCopy(fixture)
            let manager = fixture.makeManager()
            let last = try #require(item.files.filter { $0.kind == .audio }.last)
            let destination = try fixture.locations.fileURL(forRelativePath: last.relativePath)
            let original = try Data(contentsOf: destination)
            let replacement = Data(repeating: 9, count: original.count)
            let copiedLast = Mutex<Data?>(nil)
            let fs = CopyFileSystem(
                created: { url in
                    if url.lastPathComponent == "0" {
                        let incoming = fixture.locations.incomingRoot
                        try FileManager.default.createDirectory(at: incoming, withIntermediateDirectories: true)
                        let staged = incoming.appending(path: "\(UUID().uuidString).\(UUID().uuidString)")
                        try replacement.write(to: staged)
                        try DownloadLocations.publishFresh(staged: staged, to: destination)
                    }
                },
                observed: { url in
                    if url.lastPathComponent == "2", (try Data(contentsOf: url)).count > 0 {
                        let bytes = try Data(contentsOf: url)
                        copiedLast.withLock { $0 = bytes }
                    }
                })
            let storage = try storage(fixture, creationMode: .protectedCopy(fs))
            await #expect(throws: AudioSnapshotError.unsafeSource) {
                try await issueSpeech(fixture, storage: storage, manager: manager)
            }
            // Third source was replaced before first leaf bytes, yet its pinned OLD FD was copied.
            #expect(copiedLast.withLock { $0 } == original)
            #expect(try Data(contentsOf: destination) == replacement)
            #expect(try snapshotDirectories(fixture).isEmpty)
            #expect(try await fixture.localItems.item(id: item.id) == item)
            #expect(try await ordinaryURLs(fixture, manager: manager).count == 3)
        }

        @Test func protectedCopyResealsEveryTrackAndSpeechHoldStillRequiresJoinedNonceACK() async throws {
            let fixture = try await makeFixture()
            _ = try await prepareCopy(fixture)
            let manager = fixture.makeManager()
            let storage = try storage(fixture, creationMode: .protectedCopy(CopyFileSystem()))
            let owner = try await issueSpeech(fixture, storage: storage, manager: manager)
            let urls = owner.binding.entries.map(\.url)
            #expect(owner.binding.entries.map(\.sourceIndex) == [0, 1, 2])
            for (index, url) in urls.enumerated() {
                #expect(
                    try Data(contentsOf: url)
                        == Data(
                            repeating: UInt8(index + 1), count: AudioBoundedTrackCopy.bufferSize * 2 + 19))
            }
            try owner.verifyRetainedInput()  // No size-0 seal or terminal currency latch survived.
            let entered = SpeechBarrier()
            let join = SpeechBarrier()
            let running = Task {
                try await owner.withSpeechUsage { _, signal in
                    await entered.release()
                    await join.wait()
                    signal.finish()
                }
            }
            await entered.wait()
            let closure = manager.sourceGate.beginClosing(owner.binding.key)
            defer { closure.finish() }
            let revoked = try #require(manager.audioSets.closeAdmissions(for: closure))
            revoked.authorizeUnlink(after: await manager.sourceGate.stopPlayback(for: closure))
            await owner.abandonBeforeStart()  // Issued ACK cannot release a running hold.
            try await storage.retryCleanup()
            for url in urls { #expect(FileManager.default.fileExists(atPath: url.path)) }
            await join.release()
            try await running.value
            for url in urls { #expect(!FileManager.default.fileExists(atPath: url.path)) }
            #expect(try await ordinaryURLs(fixture, manager: manager).count == 3)
        }

        @Test(.serialized, arguments: ["cancel", "eof", "enospc", "replacement", "revoke"])
        func protectedCopyPartialFailureKeepsPlaybackAndCleansOnlyAfterWriterReturns(_ failure: String) async throws {
            let fixture = try await makeFixture()
            let item = try await prepareCopy(fixture)
            let manager = fixture.makeManager()
            let (entered, signal) = AsyncStream<Void>.makeStream()
            let release = DispatchSemaphore(value: 0)
            let armed = Mutex(true)
            let written = Mutex(0)
            let executor = DispatchQueue(
                label: "protected-copy-partial-failure-\(failure)", qos: .userInitiated, attributes: .concurrent)
            let onExecutor = DispatchSpecificKey<Bool>()
            executor.setSpecific(key: onExecutor, value: true)
            let blockedOnExecutor = Mutex(false)
            let storage = try storage(
                fixture,
                creationMode: .protectedCopy(
                    CopyFileSystem(),
                    io: {
                        var quota = false
                        return AudioTrackCopyIO(
                            read: { fd, buffer, count, offset in
                                if offset >= AudioBoundedTrackCopy.bufferSize,
                                    armed.withLock({ value in
                                        let first = value; value = false; return first
                                    })
                                {
                                    let onCopyQueue = DispatchQueue.getSpecific(key: onExecutor) == true
                                    blockedOnExecutor.withLock { $0 = onCopyQueue }
                                    signal.yield(())
                                    guard release.wait(timeout: .now() + 10) == .success else {
                                        errno = ETIMEDOUT; return -1
                                    }
                                    if failure == "eof" || failure == "replacement" { return 0 }
                                    quota = failure == "enospc"
                                }
                                return pread(fd, buffer, count, offset)
                            },
                            write: { fd, buffer, count, offset in
                                if quota { errno = ENOSPC; return -1 }
                                let progress = pwrite(fd, buffer, count, offset)
                                if progress > 0 { written.withLock { $0 += progress } }
                                return progress
                            })
                    }))
            let task = Task {
                defer { signal.finish() }
                // Keep the synchronous test barrier off Swift's width-limited cooperative pool.
                return try await withTaskExecutorPreference(executor) {
                    try await issueSpeech(fixture, storage: storage, manager: manager)
                }
            }
            var released = false
            func releaseWriter() {
                guard !released else { return }
                released = true
                release.signal()
            }
            defer {
                task.cancel()
                releaseWriter()
            }
            guard await entered.first(where: { _ in true }) != nil else {
                _ = try await task.value
                Issue.record("Copy did not reach partial-growth checkpoint")
                return
            }
            #expect(blockedOnExecutor.withLock { $0 })
            let directory = try #require(try snapshotDirectories(fixture).first)
            let partial = try #require(fixture.snapshotLayout).namespace.appending(path: directory).appending(path: "0")
            #expect((try Data(contentsOf: partial)).count == AudioBoundedTrackCopy.bufferSize)
            try await storage.retryCleanup()
            #expect(FileManager.default.fileExists(atPath: partial.path))  // Creator still owns its writer.
            let ordinary = try await ordinaryURLs(fixture, manager: manager)
            #expect(ordinary.count == 3)
            for (index, url) in ordinary.enumerated() {
                #expect(
                    try Data(contentsOf: url)
                        == Data(
                            repeating: UInt8(index + 1), count: AudioBoundedTrackCopy.bufferSize * 2 + 19))
            }
            let displaced = try #require(fixture.snapshotLayout).scratch.appending(path: "owned-partial")
            if failure == "replacement" {
                try FileManager.default.moveItem(at: partial, to: displaced)
                try Data("foreign replacement".utf8).write(to: partial)
            }
            if failure == "revoke" {
                // Real deletion closes admissions, obtains its matching stop ACK and tries reap.
                // Returning BEFORE releasing the writer also proves its item hold was released.
                #expect(try await manager.deleteLocalItem(id: item.id))
                #expect(try await fixture.localItems.item(id: item.id) == nil)
                for url in ordinary { #expect(!FileManager.default.fileExists(atPath: url.path)) }
                try await storage.retryCleanup()
                #expect((try Data(contentsOf: partial)).count == AudioBoundedTrackCopy.bufferSize)
            }
            if failure == "cancel" { task.cancel() }
            releaseWriter()
            switch failure {
            case "cancel": await #expect(throws: CancellationError.self) { try await task.value }
            case "eof", "replacement":
                await #expect(throws: AudioTrackCopyError.unexpectedEOF) { try await task.value }
            case "revoke": await #expect(throws: AudioSnapshotError.sourceChanged) { try await task.value }
            default: await #expect(throws: AudioSnapshotError.capacityUnavailable) { try await task.value }
            }
            if failure == "replacement" {
                #expect(try Data(contentsOf: partial) == Data("foreign replacement".utf8))
                await #expect(throws: AudioSnapshotError.unsafeNamespace) { try await storage.retryCleanup() }
                // Only restore our known displaced inode; cleanup never adopts the foreign name.
                try FileManager.default.removeItem(at: partial)
                try FileManager.default.moveItem(at: displaced, to: partial)
                try await storage.retryCleanup()
            }
            #expect(try snapshotDirectories(fixture).isEmpty)
            if failure == "revoke" {
                #expect(written.withLock { $0 } == AudioBoundedTrackCopy.bufferSize)
                _ = try await prepareCopy(fixture)  // Fresh fixture download, never a resurrected admission.
            } else {
                #expect(try await fixture.localItems.item(id: item.id) == item)
            }
            if failure == "enospc" { #expect(try await ordinaryURLs(fixture, manager: manager).count == 3) }
            let next = try await issueSpeech(fixture, storage: storage, manager: manager)
            try next.verifyRetainedInput()  // A fresh explicit request works after exact owned-partial cleanup.
            await next.abandonBeforeStart()
        }

        @Test func speechIssuerRejectsForeignStorageAndExposesStablePrivateBinding() async throws {
            let fixture = try await makeFixture()
            _ = try await prepare(fixture)
            let storage = try storage(fixture)
            let manager = fixture.makeManager()
            #expect(manager.audioSets.storage == nil)
            await #expect(throws: AudioSnapshotError.unsafeNamespace) {
                try await storage.captureForSpeech(
                    using: manager, key: fixture.key(LibraryItemFixtures.book()),
                    serverAddress: "https://abs.example.com", serverUserID: "usr_1")
            }
            let other = try await makeFixture()
            _ = try await prepare(other)
            let foreign = other.makeManager()
            foreign.audioSets.install(try self.storage(other))
            await #expect(throws: AudioSnapshotError.unsafeNamespace) {
                try await storage.captureForSpeech(
                    using: foreign, key: fixture.key(LibraryItemFixtures.book()),
                    serverAddress: "https://abs.example.com", serverUserID: "usr_1")
            }
            let owner = try await issueSpeech(fixture, storage: storage, manager: manager)
            let binding = owner.binding
            #expect(binding.entries.map(\.sourceIndex) == [0, 1, 2])
            switch manager.audioSets.admittedSet(for: owner.binding.key) {
            case .none: break
            default: Issue.record("Speech input must not change ordinary current playback")
            }
            await owner.abandonBeforeStart()
            #expect(owner.binding === binding)  // Stable exposure across abandonment, not a mint-count claim.
            await #expect(throws: AudioSnapshotError.busy) {
                try await owner.withSpeechUsage { _, _ in Issue.record("Abandoned input started") }
            }
        }

        @Test func retainedTranscriptCheckIsMetadataOnlyAndDeniesRevokedInput() async throws {
            let fixture = try await makeFixture()
            _ = try await prepare(fixture)
            let manager = fixture.makeManager()
            let currencyScans = Mutex(0)
            let storage = try storage(
                fixture, hooks: .init(beforeCurrency: { currencyScans.withLock { $0 += 1 } }))
            var owner: TranscriptionInputOwner? = try await issueSpeech(fixture, storage: storage, manager: manager)
            currencyScans.withLock { $0 = 0 }

            try #require(owner).checkRetainedInput()
            let result = try await #require(owner).withSpeechUsage { _, _ in 42 }
            #expect(result == 42)
            try #require(owner).checkRetainedInput()
            #expect(currencyScans.withLock { $0 } == 0)

            try #require(owner).cancelSpeech()
            #expect(throws: AudioSnapshotError.sourceChanged) { try #require(owner).checkRetainedInput() }
            owner = nil
            try await storage.retryCleanup()
            #expect(try snapshotDirectories(fixture).isEmpty)
        }

        @Test func speechCaptureGateFailureRollsBackClonesAndDoesNotStrandReservation() async throws {
            let fixture = try await makeFixture()
            _ = try await prepare(fixture)
            let manager = fixture.makeManager()
            let key = fixture.key(LibraryItemFixtures.book())
            let armed = Mutex(true)
            let clones = Mutex(0)
            let storage = try storage(
                fixture,
                hooks: .init(
                    beforeCapture: {
                        if armed.withLock({ value in
                            let first = value; value = false; return first
                        }) {
                            let closure = manager.sourceGate.beginClosing(key)
                            closure.finish()  // Epoch change survives reopening: outer validate must reject it.
                        }
                    }, verifyClone: { _ in clones.withLock { $0 += 1 } }))
            await #expect(throws: AudioSnapshotError.sourceChanged) {
                try await issueSpeech(fixture, storage: storage, manager: manager)
            }
            #expect(clones.withLock { $0 } == 3)  // Reached capture, not an earlier parent-open refusal.
            try await storage.retryCleanup()
            #expect(try snapshotDirectories(fixture).isEmpty)  // No leaked hold can pin the clones.
            let next = try await issueSpeech(fixture, storage: storage, manager: manager)
            await next.abandonBeforeStart()
        }

        @Test func failedSpeechHoldInstallAfterProtectionCanRollBackWithoutAJoinedACK() async throws {
            let fixture = try await makeFixture()
            let item = try await prepare(fixture)
            let namespace = try AudioSnapshotNamespace(
                locations: fixture.locations, fixture: #require(fixture.snapshotLayout).roots)
            let key = fixture.key(LibraryItemFixtures.book())
            let directory = try namespace.reserve(key: key)
            let capture = try AudioSnapshotCapture.captureUnderExternalCreator(
                item: item, key: key, namespace: namespace, directory: directory, capacity: Int64.max)
            try namespace.protectPlayback(directory.id)
            try namespace.revoke(directory.id)
            #expect(throws: AudioSnapshotError.busy) {
                try namespace.installSpeechHold(directory.id, cancellation: SpeechInputCancellation())
            }
            namespace.abandonUnissuedProtection(directory.id)
            namespace.finishCreating(directory)
            namespace.released(directory.id)
            try namespace.reap()
            #expect(capture.entries.allSatisfy { !FileManager.default.fileExists(atPath: $0.url.path) })
            let next = try namespace.reserve(key: key)
            namespace.finishCreating(next)
            namespace.released(next.id)
            try namespace.reap()
        }

        @Test(arguments: [false, true])
        func speechHoldRequiresActualJoinAndPlayerACKInEitherOrder(playerFirst: Bool) async throws {
            let fixture = try await makeFixture()
            _ = try await prepare(fixture)
            let storage = try storage(fixture)
            let manager = fixture.makeManager()
            let owner = try await issueSpeech(fixture, storage: storage, manager: manager)
            let urls = owner.binding.entries.map(\.url)
            let entered = SpeechBarrier()
            let received = SpeechBarrier()
            let joined = SpeechBarrier()
            let task = Task {
                try await owner.withSpeechUsage { _, signal in
                    var events = signal.requests.makeAsyncIterator()
                    await entered.release()
                    let first = await events.next()
                    await received.release()
                    await joined.wait()  // The actual resource frame is deliberately still live.
                    signal.finish()
                    let second = await events.next()
                    return first != nil && second == nil
                }
            }
            await entered.wait()
            await owner.abandonBeforeStart()  // Cannot acknowledge a running use.
            let closure = manager.sourceGate.beginClosing(owner.binding.key)
            defer { closure.finish() }
            let revoked = try #require(manager.audioSets.closeAdmissions(for: closure))
            await received.wait()  // Drain first: bufferingNewest(1) cannot hide a duplicate below.
            _ = manager.audioSets.closeAdmissions(for: closure)  // Repeated deletion must signal only once.
            if playerFirst { revoked.authorizeUnlink(after: await manager.sourceGate.stopPlayback(for: closure)) }
            try await storage.retryCleanup()
            for url in urls { #expect(FileManager.default.fileExists(atPath: url.path)) }
            #expect(throws: AudioSnapshotError.busy) { try owner.checkSpeechAdmission() }
            await joined.release()
            #expect(try await task.value)
            if !playerFirst {
                for url in urls { #expect(FileManager.default.fileExists(atPath: url.path)) }
                revoked.authorizeUnlink(after: await manager.sourceGate.stopPlayback(for: closure))
                try await storage.retryCleanup()
            }
            for url in urls { #expect(!FileManager.default.fileExists(atPath: url.path)) }
            // Retained owner does not secretly add an ARC-based unlink requirement.
            #expect(throws: AudioSnapshotError.busy) { try owner.checkSpeechAdmission() }
        }

        @Test func issuedAbandonmentClearsOnlyIssuedHoldAfterRepeatedCancellation() async throws {
            let fixture = try await makeFixture()
            _ = try await prepare(fixture)
            let storage = try storage(fixture)
            let manager = fixture.makeManager()
            let owner = try await issueSpeech(fixture, storage: storage, manager: manager)
            let url = try #require(owner.binding.entries.first?.url)
            let closure = manager.sourceGate.beginClosing(owner.binding.key)
            defer { closure.finish() }
            let revoked = try #require(manager.audioSets.closeAdmissions(for: closure))
            revoked.authorizeUnlink(after: await manager.sourceGate.stopPlayback(for: closure))
            owner.cancelSpeech()
            try await storage.retryCleanup()
            #expect(FileManager.default.fileExists(atPath: url.path))
            await owner.abandonBeforeStart()
            await owner.abandonBeforeStart()
            #expect(!FileManager.default.fileExists(atPath: url.path))
            await #expect(throws: AudioSnapshotError.busy) {
                try await owner.withSpeechUsage { _, _ in Issue.record("Revoked issuance started") }
            }
        }

        @Test func speechHoldInstalledWhileCreatingAndWrongOrLostACKNeverUnlinks() async throws {
            let fixture = try await makeFixture()
            let item = try await prepare(fixture)
            let namespace = try AudioSnapshotNamespace(
                locations: fixture.locations, fixture: #require(fixture.snapshotLayout).roots)
            let key = fixture.key(LibraryItemFixtures.book())
            let directory = try namespace.reserve(key: key)
            let capture = try AudioSnapshotCapture.captureUnderExternalCreator(
                item: item, key: key, namespace: namespace, directory: directory, capacity: Int64.max)
            let signal = SpeechInputCancellation()
            try namespace.installSpeechHold(directory.id, cancellation: signal)
            namespace.finishCreating(directory)
            #expect(throws: AudioSnapshotError.busy) {
                try namespace.installSpeechHold(directory.id, cancellation: SpeechInputCancellation())
            }
            try namespace.beginSpeech(directory.id, nonce: signal.nonce)
            #expect(throws: AudioSnapshotError.busy) { try namespace.beginSpeech(directory.id, nonce: signal.nonce) }
            #expect(!namespace.endSpeech(directory.id, nonce: UUID(), running: true))
            #expect(!namespace.endSpeech(directory.id, nonce: signal.nonce, running: false))
            try namespace.revoke(directory.id)
            namespace.released(directory.id)
            try namespace.reap()
            for entry in capture.entries { #expect(FileManager.default.fileExists(atPath: entry.url.path)) }
            // A missing ACK leaves bounded namespace pressure, not timeout/deinit release.
            #expect(throws: AudioSnapshotError.busy) { try namespace.reserve(key: key) }
            #expect(namespace.endSpeech(directory.id, nonce: signal.nonce, running: true))
            #expect(!namespace.endSpeech(directory.id, nonce: signal.nonce, running: true))
            try namespace.reap()
            for entry in capture.entries { #expect(!FileManager.default.fileExists(atPath: entry.url.path)) }
            signal.finish()
            var events = signal.requests.makeAsyncIterator()
            #expect(await events.next() != nil)
            #expect(await events.next() == nil)
        }

        @Test func heldSpeechCurrencyLossSignalsOnceAndDeniesAllFurtherUse() async throws {
            let fixture = try await makeFixture()
            _ = try await prepare(fixture)
            let failure = Mutex(false)
            let storage = try storage(
                fixture,
                hooks: .init(beforeCurrency: {
                    if failure.withLock({ $0 }) { throw AudioSnapshotError.system("generated loss", EIO) }
                }))
            let manager = fixture.makeManager()
            let owner = try await issueSpeech(fixture, storage: storage, manager: manager)
            let url = try #require(owner.binding.entries.first?.url)
            let entered = SpeechBarrier()
            let received = SpeechBarrier()
            let release = SpeechBarrier()
            let task = Task {
                try await owner.withSpeechUsage { _, signal in
                    var iterator = signal.requests.makeAsyncIterator()
                    await entered.release()
                    let first = await iterator.next()
                    await received.release()
                    await release.wait()
                    signal.finish()
                    let second = await iterator.next()
                    return first != nil && second == nil
                }
            }
            await entered.wait()
            failure.withLock { $0 = true }
            #expect(owner.binding.isRevoked)
            await received.wait()  // Subsequent signals cannot coalesce with the first event.
            #expect(owner.binding.isRevoked)
            owner.cancelSpeech()
            #expect(throws: AudioSnapshotError.busy) { try owner.checkSpeechAdmission() }
            try await storage.retryCleanup()
            #expect(FileManager.default.fileExists(atPath: url.path))
            await release.release()
            let once = try await task.value
            #expect(once)
            let closure = manager.sourceGate.beginClosing(owner.binding.key)
            defer { closure.finish() }
            let revoked = try #require(manager.audioSets.closeAdmissions(for: closure))
            revoked.authorizeUnlink(after: await manager.sourceGate.stopPlayback(for: closure))
            try await storage.retryCleanup()
            #expect(!FileManager.default.fileExists(atPath: url.path))  // Real joined ACK cleared the latched hold.
        }

        enum LostName: String, CaseIterable, Sendable {
            case caches, namespace, owner, anchor, set, firstClone, lastClone
        }

        private static func target(_ kind: LostName, set: OwnedAudioSnapshotSet, fixture: ManagerFixture) throws -> URL
        {
            let first = try #require(set.entries.first?.url)
            switch kind {
            case .caches: return try #require(fixture.snapshotLayout).caches
            case .anchor: return try #require(fixture.snapshotLayout).ownershipAnchor
            case .namespace: return try #require(fixture.snapshotLayout).namespace
            case .owner: return try #require(fixture.snapshotLayout).owner
            case .set: return first.deletingLastPathComponent()
            case .firstClone: return first
            case .lastClone: return try #require(set.entries.last?.url)
            }
        }

        /// Keep the displaced object alive so a same-byte replacement cannot recycle its inode.
        private static func displace(_ target: URL, replacement: Bool, fixtureRoot: URL) throws -> URL {
            var original = stat()
            #expect(lstat(target.path, &original) == 0)
            let displaced = fixtureRoot.appending(path: "displaced-" + UUID().uuidString)
            try FileManager.default.moveItem(at: target, to: displaced)
            if replacement {
                if original.st_mode & S_IFMT == S_IFDIR {
                    try FileManager.default.createDirectory(
                        at: target, withIntermediateDirectories: false,
                        attributes: [.posixPermissions: NSNumber(value: original.st_mode & 0o777)])
                } else {
                    try Data(contentsOf: displaced).write(to: target)
                    #expect(chmod(target.path, original.st_mode & 0o777) == 0)
                }
                var foreign = stat()
                #expect(lstat(target.path, &foreign) == 0)
                #expect(original.st_ino != foreign.st_ino)
                #expect(original.st_mode == foreign.st_mode)
                if original.st_mode & S_IFMT == S_IFREG {
                    #expect(original.st_size == foreign.st_size)
                    #expect(try Data(contentsOf: displaced) == Data(contentsOf: target))
                }
            }
            return displaced
        }

        @Test(arguments: LostName.allCases, [false, true])
        func missingOrSameByteReplacementLatchesAllSlotsAndRestorationCannotRecover(
            kind: LostName, replacement: Bool
        ) async throws {
            let fixture = try await makeFixture()
            _ = try await prepare(fixture)
            let storage = try storage(fixture)
            let active = try await capture(storage, fixture)
            try await storage.promoteCandidate(active)
            let candidate = try await capture(storage, fixture)
            let manager = fixture.makeManager()
            manager.audioSets.install(storage)
            let originals = active.entries.map(\.url) + candidate.entries.map(\.url)
            let pins = try originals.map(ownerIdentity)
            let bytes = try originals.map { try Data(contentsOf: $0) }
            let target = try Self.target(kind, set: active, fixture: fixture)
            let displaced = try Self.displace(
                target, replacement: replacement, fixtureRoot: #require(fixture.snapshotLayout).scratch)
            let preserved = originals.map { url -> URL in
                if url == target { return displaced }
                if url.path.hasPrefix(target.path + "/") {
                    return displaced.appending(path: String(url.path.dropFirst(target.path.count + 1)))
                }
                return url
            }
            let layout = try #require(fixture.snapshotLayout)
            let heldNamespace =
                kind == .caches
                ? displaced.appending(path: "AudioSourceSets-v2")
                : (kind == .namespace ? displaced : layout.namespace)
            let listing = try FileManager.default.contentsOfDirectory(atPath: heldNamespace.path).sorted()
            if kind != .owner && kind != .anchor {
                #expect(throws: AudioSnapshotError.busy) { try self.storage(fixture) }
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: heldNamespace.path).sorted() == listing)
            #expect(try preserved.map(ownerIdentity) == pins)
            #expect(try preserved.map { try Data(contentsOf: $0) } == bytes)
            #expect(active.isRevoked)
            #expect(candidate.isRevoked)
            #expect(throws: AudioSnapshotError.cacheUnavailable) { try candidate.protectPlayback() }
            #expect(throws: AudioSnapshotError.cacheUnavailable) { try manager.audioSets.admit(candidate) }
            await #expect(throws: AudioSnapshotError.cacheUnavailable) {
                try await storage.promoteCandidate(candidate)
            }
            await #expect(throws: AudioSnapshotError.cacheUnavailable) { try await capture(storage, fixture) }
            if replacement { try FileManager.default.removeItem(at: target) }
            try FileManager.default.moveItem(at: displaced, to: target)
            #expect(active.isRevoked && candidate.isRevoked)
            await #expect(throws: AudioSnapshotError.cacheUnavailable) { try await capture(storage, fixture) }
            if kind != .owner && kind != .anchor {
                #expect(throws: AudioSnapshotError.busy) { try self.storage(fixture) }
            }  // Durable replacement has no global new-inode exclusion guarantee.
        }

        @Test(arguments: [ENOENT, ESTALE, EMFILE, ENFILE, ENOMEM, EINTR, EIO])
        func provenAndInconclusiveCurrencyErrorsAreTerminal(code: Int32) async throws {
            let fixture = try await makeFixture()
            _ = try await prepare(fixture)
            let failure = Mutex<Int32?>(nil)
            let storage = try storage(
                fixture,
                hooks: .init(beforeCurrency: {
                    if let code = failure.withLock({ $0 }) {
                        throw AudioSnapshotError.system("generated currency failure", code)
                    }
                }))
            let set = try await capture(storage, fixture)
            failure.withLock { $0 = code }
            #expect(set.isRevoked)
            let expected: AudioSnapshotNamespace.CurrencyFailure =
                (code == ENOENT || code == ESTALE) ? .provenLoss : .inconclusive(code)
            #expect(
                AudioSnapshotNamespace.CurrencyFailure.classify(
                    AudioSnapshotError.system("generated currency failure", code)) == expected)
            failure.withLock { $0 = nil }
            #expect(set.isRevoked)
            #expect(throws: AudioSnapshotError.cacheUnavailable) { try set.protectPlayback() }
            await #expect(throws: AudioSnapshotError.cacheUnavailable) { try await capture(storage, fixture) }
        }

        private struct ForeignSetFacts: Sendable {
            let directory: URL
            let directoryIdentity: CapturedFileIdentity
            let trackIdentity: CapturedFileIdentity
            let bytes: Data
        }

        private static func expectForeignSetPreserved(_ facts: ForeignSetFacts) throws {
            var directory = stat()
            #expect(lstat(facts.directory.path, &directory) == 0)
            #expect(facts.directoryIdentity.matches(directory))
            let track = facts.directory.appending(path: "0")
            var file = stat()
            #expect(lstat(track.path, &file) == 0)
            #expect(facts.trackIdentity.matches(file))
            #expect(try Data(contentsOf: track) == facts.bytes)
            #expect(try FileManager.default.contentsOfDirectory(atPath: facts.directory.path) == ["0"])
        }

        @Test(arguments: [0, 1, 3], [false, true])
        func inFlightLossBeforeFirstBetweenAndAfterLastClonePublishesNothing(
            boundary: Int, replacement: Bool
        ) async throws {
            let fixture = try await makeFixture()
            let item = try await prepare(fixture)
            let root = try #require(fixture.snapshotLayout).namespace
            let removed = Mutex<URL?>(nil)
            let foreign = Mutex<ForeignSetFacts?>(nil)
            let lose: @Sendable () throws -> Void = {
                let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
                let name = try #require(names.first)
                let set = root.appending(path: name)
                let displaced = try Self.displace(
                    set, replacement: replacement, fixtureRoot: #require(fixture.snapshotLayout).scratch)
                removed.withLock { $0 = displaced }
                if replacement {
                    let track = set.appending(path: "0")
                    let bytes = Data("foreign in-flight replacement".utf8)
                    try bytes.write(to: track)
                    var directoryInfo = stat()
                    var trackInfo = stat()
                    try #require(lstat(set.path, &directoryInfo) == 0 && lstat(track.path, &trackInfo) == 0)
                    let facts = ForeignSetFacts(
                        directory: set, directoryIdentity: CapturedFileIdentity(name: name, info: directoryInfo),
                        trackIdentity: CapturedFileIdentity(name: "0", info: trackInfo), bytes: bytes)
                    foreign.withLock { $0 = facts }
                }
            }
            let storage = try storage(
                fixture,
                hooks: .init(
                    beforeClone: { index in if index == boundary { try lose() } },
                    verifyClone: { index in if boundary == 3 && index == 2 { try lose() } }))
            await #expect(throws: AudioSnapshotError.cacheUnavailable) { try await capture(storage, fixture) }
            #expect(removed.withLock { $0 } != nil)
            if replacement {
                let facts = try #require(foreign.withLock { $0 })
                try Self.expectForeignSetPreserved(facts)
                await #expect(throws: AudioSnapshotError.unsafeNamespace) { try await storage.retryCleanup() }
                await #expect(throws: AudioSnapshotError.cacheUnavailable) { try await capture(storage, fixture) }
                #expect(try snapshotDirectories(fixture) == [facts.directory.lastPathComponent])
                try Self.expectForeignSetPreserved(facts)
            }
            #expect(try await fixture.localItems.item(id: item.id) == item)
            for (index, file) in item.files.filter({ $0.kind == .audio }).enumerated() {
                let original = try fixture.locations.fileURL(forRelativePath: file.relativePath)
                #expect(try Data(contentsOf: original) == Data("generated track \(index)".utf8))
            }
            await #expect(throws: AudioSnapshotError.cacheUnavailable) { try await capture(storage, fixture) }
        }

        @Test func anOpenDescriptorMayDrainButFreshUseRevokesWithoutDeletingOtherTracks() async throws {
            let fixture = try await makeFixture()
            _ = try await prepare(fixture)
            let storage = try storage(fixture)
            let set = try await capture(storage, fixture)
            try set.protectPlayback()
            let first = try #require(set.entries.first?.url)
            let handle = try FileHandle(forReadingFrom: first)
            defer { try? handle.close() }
            let bytes = try Data(contentsOf: first)
            try FileManager.default.removeItem(at: first)
            #expect(try handle.readToEnd() == bytes)
            #expect(set.isRevoked)
            try await storage.retryCleanup()
            #expect(set.entries.dropFirst().allSatisfy { FileManager.default.fileExists(atPath: $0.url.path) })
            #expect(throws: AudioSnapshotError.cacheUnavailable) { try set.protectPlayback() }
            #expect(throws: AudioSnapshotError.busy) { try self.storage(fixture) }
        }

        @Test(arguments: [LostName.set, .firstClone, .lastClone])
        func authorizedCleanupPreservesSameNameForeignReplacements(kind: LostName) async throws {
            let fixture = try await makeFixture()
            _ = try await prepare(fixture)
            let storage = try storage(fixture)
            let set = try await capture(storage, fixture)
            let target = try Self.target(kind, set: set, fixture: fixture)
            _ = try Self.displace(target, replacement: true, fixtureRoot: #require(fixture.snapshotLayout).scratch)
            var foreign = stat()
            #expect(lstat(target.path, &foreign) == 0)
            #expect(set.isRevoked)
            #expect(throws: AudioSnapshotError.unsafeNamespace) { try set.revokeAndUnlink() }
            var remaining = stat()
            #expect(lstat(target.path, &remaining) == 0)
            #expect(remaining.st_ino == foreign.st_ino && remaining.st_dev == foreign.st_dev)
            // Directory replacements are empty: rmdir must not delete them either.
            if kind == .set {
                #expect(try FileManager.default.contentsOfDirectory(atPath: target.path).isEmpty)
            }
        }

        @Test func cleanupRefusesUnknownNamesBeforeDeletingAnyKnownClone() async throws {
            let fixture = try await makeFixture()
            _ = try await prepare(fixture)
            let storage = try storage(fixture)
            let set = try await capture(storage, fixture)
            let unknown = try #require(set.entries.first?.url).deletingLastPathComponent().appending(path: "foreign")
            try Data("generated unknown".utf8).write(to: unknown)
            #expect(throws: AudioSnapshotError.unsafeNamespace) { try set.revokeAndUnlink() }
            #expect(set.entries.allSatisfy { FileManager.default.fileExists(atPath: $0.url.path) })
            #expect(try Data(contentsOf: unknown) == Data("generated unknown".utf8))
        }

        @Test func lossDoesNotAuthorizeUnlinkAndOnlyMatchingStopAcknowledgmentDoes() async throws {
            let fixture = try await makeFixture()
            _ = try await prepare(fixture)
            let storage = try storage(fixture)
            let set = try await capture(storage, fixture)
            try set.protectPlayback()
            let first = try #require(set.entries.first?.url)
            try FileManager.default.removeItem(at: first)
            #expect(set.isRevoked)
            try await storage.retryCleanup()
            let remaining = set.entries.dropFirst().map(\.url)
            #expect(remaining.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
            let gate = LocalAudioSourceGate()
            let closure = gate.beginClosing(set.key)
            defer { closure.finish() }
            let revocation = storage.revokeSlots(for: closure)
            let foreign = gate.beginClosing(
                MediaKey(
                    serverConnectionID: set.key.serverConnectionID, libraryItemId: "unrelated-generated"))
            defer { foreign.finish() }
            revocation.authorizeUnlink(after: await gate.stopPlayback(for: foreign))
            try await storage.retryCleanup()
            #expect(remaining.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
            revocation.authorizeUnlink(after: await gate.stopPlayback(for: closure))
            try await storage.retryCleanup()
            #expect(remaining.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
            #expect(throws: AudioSnapshotError.busy) { try self.storage(fixture) }
            #expect(set.isRevoked)  // ACK unlinked, but retained invalid owner still holds the slot.
        }

        @Test func finalOwnerReleaseAllowsMissingCloneCleanupButManagerInstallIsNeverRecovery() async throws {
            let fixture = try await makeFixture()
            _ = try await prepare(fixture)
            let manager = fixture.makeManager()
            let storage = try storage(fixture)
            manager.audioSets.install(storage)
            var set: OwnedAudioSnapshotSet? = try await capture(storage, fixture, manager: manager)
            try set?.protectPlayback()
            let urls = try #require(set).entries.map(\.url)
            try FileManager.default.removeItem(at: #require(urls.first))
            #expect(set?.isRevoked == true)
            #expect(try manager.audioSets.installStorage() === storage)
            set = nil
            try await storage.retryCleanup()
            #expect(urls.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
            await #expect(throws: AudioSnapshotError.cacheUnavailable) { try await capture(storage, fixture) }
            #expect(throws: AudioSnapshotError.busy) { try self.storage(fixture) }
        }

        @Test func emptyProvisionalIdentityListCannotBecomeAnIssuedSet() async throws {
            let fixture = try await makeFixture()
            _ = try await prepare(fixture)
            let namespace = try AudioSnapshotNamespace(
                locations: fixture.locations, fixture: #require(fixture.snapshotLayout).roots)
            let directory = try namespace.reserve(key: fixture.key(LibraryItemFixtures.book()))
            #expect(throws: AudioSnapshotError.busy) { try namespace.commitCapture(directory, files: []) }
            #expect(throws: AudioSnapshotError.busy) { try namespace.verifyIssued(directory.id) }
            namespace.finishCreating(directory)
            namespace.released(directory.id)
            try namespace.reap()
            #expect(try snapshotDirectories(fixture).isEmpty)
        }

        @Test func oldCleanupCannotChangeAReplacementNamespaceWithIdenticalSetAndTrackNames() async throws {
            let fixture = try await makeFixture()
            _ = try await prepare(fixture)
            let storage = try storage(fixture)
            var set: OwnedAudioSnapshotSet? = try await capture(storage, fixture)
            try set?.protectPlayback()
            let entries = try #require(set).entries
            let id = try #require(set).id
            let root = try #require(fixture.snapshotLayout).namespace
            _ = try Self.displace(root, replacement: true, fixtureRoot: #require(fixture.snapshotLayout).scratch)
            let foreignSet = root.appending(path: id.uuidString)
            try FileManager.default.createDirectory(
                at: foreignSet, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let owner = root.appending(path: ".owner")
            try Data("foreign-owner".utf8).write(to: owner)
            #expect(chmod(owner.path, 0o600) == 0)
            let tracks = entries.map { foreignSet.appending(path: $0.url.lastPathComponent) }
            for track in tracks { try Data("foreign track \(track.lastPathComponent)".utf8).write(to: track) }
            let paths = [root, owner, foreignSet] + tracks
            let identities = try paths.map { path -> CapturedFileIdentity in
                var info = stat()
                try #require(lstat(path.path, &info) == 0)
                return CapturedFileIdentity(name: path.path, info: info)
            }
            let contents = try ([owner] + tracks).map { try Data(contentsOf: $0) }
            let rootNames = try FileManager.default.contentsOfDirectory(atPath: root.path).sorted()
            let setNames = try FileManager.default.contentsOfDirectory(atPath: foreignSet.path).sorted()
            #expect(set?.isRevoked == true)
            try await storage.retryCleanup()  // No ACK: even the old pinned tree is not ours to unlink yet.
            set = nil  // Actual final release authorizes cleanup, still through OLD pins only.
            try await storage.retryCleanup()
            for (path, identity) in zip(paths, identities) {
                var current = stat()
                #expect(lstat(path.path, &current) == 0)
                #expect(identity.matches(current))
            }
            #expect(try ([owner] + tracks).map { try Data(contentsOf: $0) } == contents)
            #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted() == rootNames)
            #expect(try FileManager.default.contentsOfDirectory(atPath: foreignSet.path).sorted() == setNames)
            await #expect(throws: AudioSnapshotError.cacheUnavailable) { try await capture(storage, fixture) }
            #expect(throws: AudioSnapshotError.busy) { try self.storage(fixture) }
        }

        @Test func ownerOnlyReplacementLatchesOldStorageAndCleanupNeverUnlinksTheReplacementOwner() async throws {
            let fixture = try await makeFixture()
            _ = try await prepare(fixture)
            let storage = try storage(fixture)
            let set = try await capture(storage, fixture)
            let owner = try Self.target(.owner, set: set, fixture: fixture)
            _ = try Self.displace(owner, replacement: true, fixtureRoot: #require(fixture.snapshotLayout).scratch)
            var foreign = stat()
            #expect(lstat(owner.path, &foreign) == 0)
            #expect(set.isRevoked)
            try set.revokeAndUnlink()
            var current = stat()
            #expect(lstat(owner.path, &current) == 0)
            #expect(current.st_ino == foreign.st_ino && current.st_dev == foreign.st_dev)
            #expect(set.entries.allSatisfy { !FileManager.default.fileExists(atPath: $0.url.path) })
            #expect(set.isRevoked)
        }

        @Test func failedIdentityRecordingPreservesUnknownCloneAndBlocksAdmissionRatherThanUnlinkingIt() async throws {
            let fixture = try await makeFixture()
            _ = try await prepare(fixture)
            let storage = try storage(fixture, hooks: .init(identityRecordingError: ENOMEM))
            await #expect(throws: AudioSnapshotError.system("record clone identity", ENOMEM)) {
                try await capture(storage, fixture)
            }
            let name = try #require(try snapshotDirectories(fixture).first)
            let clone = try #require(fixture.snapshotLayout).namespace.appending(path: name).appending(path: "0")
            let bytes = try Data(contentsOf: clone)
            var owned = stat()
            #expect(lstat(clone.path, &owned) == 0)
            await #expect(throws: AudioSnapshotError.unsafeNamespace) { try await storage.retryCleanup() }
            await #expect(throws: AudioSnapshotError.unsafeNamespace) { try await capture(storage, fixture) }
            var remaining = stat()
            #expect(lstat(clone.path, &remaining) == 0)
            #expect(remaining.st_ino == owned.st_ino)
            #expect(try Data(contentsOf: clone) == bytes)
            #expect(try snapshotDirectories(fixture).count == 1)
        }

        @Test(arguments: 0..<8)
        func sameInodeUnsafeMetadataAlsoLatchesInsteadOfOnlyCheckingNames(change: Int) async throws {
            let fixture = try await makeFixture()
            _ = try await prepare(fixture)
            let storage = try storage(fixture)
            let set = try await capture(storage, fixture)
            let first = try #require(set.entries.first?.url)
            let directory = first.deletingLastPathComponent()
            let root = directory.deletingLastPathComponent()
            switch change {
            case 0:
                var info = stat()
                try #require(lstat(first.path, &info) == 0)
                #expect(chmod(first.path, (info.st_mode & 0o777) ^ 0o200) == 0)
            case 1:
                let handle = try FileHandle(forWritingTo: first)
                try handle.truncate(atOffset: 1)
                try handle.close()
            case 2:
                try FileManager.default.linkItem(at: first, to: fixture.root.appending(path: "generated-link"))
            case 3: #expect(chmod(directory.path, 0o755) == 0)
            case 4: #expect(chmod(root.path, 0o755) == 0)
            default:
                let target = change == 5 ? first : (change == 6 ? directory : root)
                let text = "!#acl 1\ngroup:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:allow:read\n"
                let acl = try #require(acl_from_text(text))
                defer { acl_free(UnsafeMutableRawPointer(acl)) }
                try #require(acl_set_file(target.path, ACL_TYPE_EXTENDED, acl) == 0)
            }
            #expect(set.isRevoked)
            if change >= 5 {
                let target = change == 5 ? first : (change == 6 ? directory : root)
                let retained = try #require(acl_get_file(target.path, ACL_TYPE_EXTENDED))
                defer { acl_free(UnsafeMutableRawPointer(retained)) }
                var entry: acl_entry_t?
                #expect(acl_get_entry(retained, Int32(ACL_FIRST_ENTRY.rawValue), &entry) == 0)
            }
            #expect(throws: AudioSnapshotError.cacheUnavailable) { try set.protectPlayback() }
            await #expect(throws: AudioSnapshotError.cacheUnavailable) { try await capture(storage, fixture) }
        }

        enum DownloadsLoss: CaseIterable, Sendable { case renamed, removed, replaced, unsafeMode }

        @Test(arguments: DownloadsLoss.allCases)
        func issuedSnapshotsSurviveOriginalDownloadsLossAndSourceRejectionsDoNotLatch(loss: DownloadsLoss) async throws
        {
            let fixture = try await makeFixture()
            _ = try await prepare(fixture)
            let storage = try storage(fixture)
            let active = try await capture(storage, fixture)
            try await storage.promoteCandidate(active)
            let bytes = try active.entries.map { try Data(contentsOf: $0.url) }
            let downloads = fixture.locations.downloadsRoot
            let preserved = fixture.root.appending(path: "preserved-original-downloads")
            var original = stat()
            try #require(lstat(downloads.path, &original) == 0)
            if loss == .removed {
                try FileManager.default.removeItem(at: downloads)
            } else if loss == .unsafeMode {
                try #require(chmod(downloads.path, 0o775) == 0)
            } else {
                try FileManager.default.moveItem(at: downloads, to: preserved)
                if loss == .replaced {
                    try FileManager.default.createDirectory(
                        at: downloads, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                }
            }
            let expected: AudioSnapshotError
            switch loss {
            case .replaced: expected = .unsafeSource
            case .unsafeMode: expected = .system("directory owner or write policy", EACCES)
            default: expected = .system("open directory", ENOENT)
            }
            await #expect(throws: expected) { try await capture(storage, fixture) }
            #expect(!active.isRevoked)
            try active.verifyCurrent()
            try await storage.promoteCandidate(active)
            #expect(try active.entries.map { try Data(contentsOf: $0.url) } == bytes)
            if loss == .removed {
                // The original source inode is gone: a new directory is not its restoration.
                try FileManager.default.createDirectory(
                    at: downloads, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                await #expect(throws: AudioSnapshotError.unsafeSource) { try await capture(storage, fixture) }
                #expect(!active.isRevoked)
            } else {
                if loss == .unsafeMode {
                    try #require(chmod(downloads.path, original.st_mode & 0o777) == 0)
                } else {
                    if loss == .replaced { try FileManager.default.removeItem(at: downloads) }
                    try FileManager.default.moveItem(at: preserved, to: downloads)
                }
                let candidate = try await capture(storage, fixture)
                #expect(candidate.id != active.id && !candidate.isRevoked && !active.isRevoked)
            }
        }

        @Test(arguments: [false, true])
        func captureSourceFailureIndependentlyLatchesUnsafePrivateAncestry(library: Bool) async throws {
            let fixture = try await makeFixture()
            let layout = try #require(fixture.snapshotLayout)
            _ = try await prepare(fixture)
            let checks = Mutex(0)
            let storage = try storage(fixture, hooks: .init(beforeCurrency: { checks.withLock { $0 += 1 } }))
            let active = try await capture(storage, fixture)
            try await storage.promoteCandidate(active)
            let unsafeAncestor = library ? layout.library : layout.support
            let downloads = fixture.locations.downloadsRoot
            let preserved = layout.scratch.appending(path: "preserved-original-downloads")
            try FileManager.default.moveItem(at: downloads, to: preserved)
            try #require(chmod(unsafeAncestor.path, 0o775) == 0)
            defer { #expect(chmod(unsafeAncestor.path, 0o700) == 0) }
            checks.withLock { $0 = 0 }
            await #expect(throws: AudioSnapshotError.cacheUnavailable) { try await capture(storage, fixture) }
            #expect(checks.withLock { $0 } == 1)
            #expect(active.isRevoked)
            try #require(chmod(unsafeAncestor.path, 0o700) == 0)
            try FileManager.default.moveItem(at: preserved, to: downloads)
            #expect(active.isRevoked)
            await #expect(throws: AudioSnapshotError.cacheUnavailable) { try await capture(storage, fixture) }
        }

        @Test(arguments: [0, 1, 3], [false, true])
        func sourceLossDuringCaptureRejectsOnlyThatCaptureAndRestorationAllowsCandidate(
            boundary: Int, replacement: Bool
        ) async throws {
            let fixture = try await makeFixture()
            _ = try await prepare(fixture)
            let armed = Mutex(false)
            let downloads = fixture.locations.downloadsRoot
            let preserved = fixture.root.appending(path: "preserved-original-downloads")
            let lose: @Sendable () throws -> Void = {
                guard armed.withLock({ $0 }) else { return }
                try FileManager.default.moveItem(at: downloads, to: preserved)
                if replacement {
                    try FileManager.default.createDirectory(
                        at: downloads, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                }
            }
            let storage = try storage(
                fixture,
                hooks: .init(
                    beforeClone: { index in if index == boundary { try lose() } },
                    verifyClone: { index in if boundary == 3 && index == 2 { try lose() } }))
            let active = try await capture(storage, fixture)
            try await storage.promoteCandidate(active)
            armed.withLock { $0 = true }
            let expected: AudioSnapshotError = replacement ? .unsafeSource : .system("open directory", ENOENT)
            await #expect(throws: expected) { try await capture(storage, fixture) }
            armed.withLock { $0 = false }
            #expect(!active.isRevoked)
            #expect(try snapshotDirectories(fixture) == [active.id.uuidString])
            if replacement { try FileManager.default.removeItem(at: downloads) }
            try FileManager.default.moveItem(at: preserved, to: downloads)
            let candidate = try await capture(storage, fixture)
            #expect(!active.isRevoked && !candidate.isRevoked)
        }

        @Test(arguments: [false, true], [false, true])
        func concurrentCandidateCleanupRejectsStaleValidationWithoutPoisoningActive(
            reapInHook: Bool, sourceMissing: Bool
        ) async throws {
            let fixture = try await makeFixture()
            let item = try await prepare(fixture)
            let armed = Mutex(false)
            let checks = Mutex(0)
            let action = Mutex<(@Sendable () throws -> Void)?>(nil)
            defer {
                let dropped = action.withLock { value in
                    let old = value; value = nil; return old
                }
                withExtendedLifetime(dropped) {}
            }
            let namespace = try AudioSnapshotNamespace(
                locations: fixture.locations, fixture: #require(fixture.snapshotLayout).roots,
                hooks: .init(beforeCurrency: {
                    guard armed.withLock({ $0 }) else { return }
                    checks.withLock { $0 += 1 }
                    // Consume once before calling: reentrant operations cannot recursively run it.
                    let run = action.withLock { value in
                        let old = value; value = nil; return old
                    }
                    try run?()
                }))
            let key = fixture.key(LibraryItemFixtures.book())
            let active = try namespace.reserve(key: key)
            _ = try AudioSnapshotCapture.capture(
                item: item, key: key, namespace: namespace, directory: active, capacity: Int64.max)
            try namespace.promoteCandidate(active.id)
            let candidate = try namespace.reserve(key: key)
            _ = try AudioSnapshotCapture.capture(
                item: item, key: key, namespace: namespace, directory: candidate, capacity: Int64.max)
            action.withLock { value in
                value = {
                    namespace.released(candidate.id)
                    if reapInHook { try namespace.reap() }
                }
            }
            let downloads = fixture.locations.downloadsRoot
            let preserved = fixture.root.appending(path: "preserved-original-downloads")
            if sourceMissing { try FileManager.default.moveItem(at: downloads, to: preserved) }
            armed.withLock { $0 = true }
            let expected: AudioSnapshotError = sourceMissing ? .system("open directory", ENOENT) : .busy
            #expect(throws: expected) { try namespace.reserve(key: key) }
            armed.withLock { $0 = false }
            #expect(checks.withLock { $0 } == 1)  // One independent recheck, never a source retry loop.
            if sourceMissing { try FileManager.default.moveItem(at: preserved, to: downloads) }
            var retained = stat()
            #expect(fstat(candidate.fd, &retained) == 0)  // The outside Directory still owns its FD.
            #expect(!namespace.isRevoked(active.id))
            try namespace.verifyIssued(active.id)
            let root = try #require(fixture.snapshotLayout).namespace
            _ = try Self.displace(root, replacement: false, fixtureRoot: #require(fixture.snapshotLayout).scratch)
            #expect(namespace.isRevoked(active.id))
            #expect(throws: AudioSnapshotError.cacheUnavailable) { try namespace.reserve(key: key) }
        }

        @Test(arguments: [LostName.set, .lastClone], [false, true])
        func lossOriginatingInCandidateAlsoRevokesTheActiveSlot(kind: LostName, replacement: Bool) async throws {
            let fixture = try await makeFixture()
            _ = try await prepare(fixture)
            let storage = try storage(fixture)
            let active = try await capture(storage, fixture)
            try await storage.promoteCandidate(active)
            let candidate = try await capture(storage, fixture)
            _ = try Self.displace(
                try Self.target(kind, set: candidate, fixture: fixture), replacement: replacement,
                fixtureRoot: #require(fixture.snapshotLayout).scratch)
            #expect(candidate.isRevoked)
            #expect(active.isRevoked)
            #expect(throws: AudioSnapshotError.cacheUnavailable) { try active.protectPlayback() }
            await #expect(throws: AudioSnapshotError.cacheUnavailable) { try await storage.promoteCandidate(active) }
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
            let unknown = try #require(fixture.snapshotLayout).namespace.appending(path: "unknown-entry")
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

        @Test func cachesPlacementPrivateModeAndCommonDevicePrecedeCloneAndStrongerSourceModeIsPreserved() async throws
        {
            let fixture = try await makeFixture()
            defer { withExtendedLifetime(fixture) {} }
            let item = try await prepare(fixture)
            let file = try #require(item.files.first { $0.kind == .audio })
            let original = try fixture.locations.fileURL(forRelativePath: file.relativePath)
            #expect(chmod(original.path, 0o400) == 0)
            let layout = try #require(fixture.snapshotLayout)
            let root = layout.namespace
            let namespacePin = Mutex<OwnerIdentity?>(nil)
            let storage = try storage(
                fixture,
                hooks: .init(beforeClone: { _ in
                    #expect(root.deletingLastPathComponent().path.utf8.elementsEqual(layout.caches.path.utf8))
                    #expect(
                        try FileManager.default.contentsOfDirectory(atPath: layout.support.path).contains("ownership"))
                    #expect(!FileManager.default.fileExists(atPath: root.appending(path: ".owner").path))
                    let actual = try self.directoryIdentity(root)
                    let previous = namespacePin.withLock { value in
                        let old = value
                        value = actual
                        return old
                    }
                    if let previous { #expect(actual == previous) }
                    let sourceDevice = try self.ownerIdentity(original).device
                    #expect(try self.directoryIdentity(root).device == sourceDevice)
                    #expect(try self.directoryIdentity(layout.caches).device == sourceDevice)
                    let mode =
                        try FileManager.default.attributesOfItem(atPath: root.path)[.posixPermissions] as? NSNumber
                    #expect(mode?.intValue == 0o700)
                }))
            let set = try await capture(storage, fixture)
            #expect(set.entries.allSatisfy { $0.url.path.hasPrefix(layout.namespace.path + "/") })
            #expect(try directoryIdentity(layout.namespace) == #require(namespacePin.withLock { $0 }))
            let snapshot = try #require(set.entries.first { $0.file.id == file.id })
            let mode =
                try FileManager.default.attributesOfItem(atPath: snapshot.url.path)[.posixPermissions] as? NSNumber
            #expect(mode?.intValue == 0o400)
            try set.revokeAndUnlink()
        }

        @Test func rejectsNonprivateExistingNamespaceWithoutRepair() async throws {
            let fixture = try await makeFixture()
            _ = try await prepare(fixture)
            let root = try #require(fixture.snapshotLayout).namespace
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
                expected = .trackLimitExceeded
            }
            try await fixture.localItems.upsertFromDownload(record)
            let storage = try storage(fixture)
            if kind == 4 {
                // The shared-store guard now rejects before the downstream clone callback.
                await #expect(throws: LocalItemStore.StoreError.audioCaptureTrackLimitExceeded) {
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
            await #expect(throws: AudioSnapshotError.logicalBytesLimitExceeded) { try await capture(storage, fixture) }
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
            let layout = try #require(fixture.snapshotLayout)
            let alias = layout.scratch.appending(path: "generated-data-alias")
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: layout.data)
            defer { try? FileManager.default.removeItem(at: alias) }
            #expect(throws: AudioSnapshotError.system("open directory", ELOOP)) {
                try AudioSnapshotStorage(
                    locations: DownloadLocations(root: alias.appending(path: "Library/Application Support")),
                    fixture: .structuralFixture(dataDirectory: alias), capacity: Capacity())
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
            let layout = try #require(fixture.snapshotLayout)
            let owner = layout.owner
            let preserved = layout.scratch.appending(path: "preserved-owner")
            let before = try ownerIdentity(owner)
            try FileManager.default.moveItem(at: owner, to: preserved)
            let fd = open(owner.path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, mode_t(0o600))
            try #require(fd >= 0)
            close(fd)
            await #expect(throws: AudioSnapshotError.cacheUnavailable) { try await capture(storage, fixture) }
            #expect(active.isRevoked)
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
            let root = try #require(fixture.snapshotLayout).namespace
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
            let item = try await prepare(fixture)
            var storage: AudioSnapshotStorage? = try self.storage(fixture)
            var active: OwnedAudioSnapshotSet? = try await capture(#require(storage), fixture)
            try await storage?.promoteCandidate(#require(active))
            var candidate: OwnedAudioSnapshotSet? = try await capture(#require(storage), fixture)
            let oldIDs = [try #require(active).id, try #require(candidate).id]
            let oldFiles = try #require(active).entries.map(\.url) + #require(candidate).entries.map(\.url)
            let root = try #require(fixture.snapshotLayout).namespace
            let owner = try #require(fixture.snapshotLayout).owner
            let oldPins = try oldFiles.map(ownerIdentity)
            let oldBytes = try oldFiles.map { try Data(contentsOf: $0) }
            let sources = try item.files.filter { $0.kind == .audio }.map {
                try fixture.locations.fileURL(forRelativePath: $0.relativePath)
            }
            let sourcePins = try sources.map(ownerIdentity)
            let sourceBytes = try sources.map { try Data(contentsOf: $0) }
            let before = try ownerIdentity(owner)
            let listing = try FileManager.default.contentsOfDirectory(atPath: root.path).sorted()
            #expect(listing.count == 2)
            weak var releasedStorage = storage
            weak var releasedActive = active
            weak var releasedCandidate = candidate
            active = nil
            candidate = nil
            storage = nil
            try #require(releasedStorage == nil && releasedActive == nil && releasedCandidate == nil)
            #expect(oldFiles.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })

            let interpreter = try OwnerHelperInterpreter.selected()
            let helper = Process()
            let input = Pipe()
            let output = Pipe()
            let diagnostics = Pipe()
            helper.executableURL = interpreter
            // Isolate startup hooks; the historical timeout's cause remains unproven.
            helper.arguments = [
                "-I", "-S", "-c",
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
                interpreterPath: interpreter.path(percentEncoded: false),
                diagnosticFD: diagnostics.fileHandleForReading.fileDescriptor,
                redactions: [fixture.root.resolvingSymlinksInPath().path, fixture.root.path, NSHomeDirectory()])
            // Missing Python/run errors are test failures, never skipped qualification.
            try #require(Array(helper.arguments?.prefix(3) ?? []) == ["-I", "-S", "-c"])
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
                let layout = try #require(fixture.snapshotLayout)
                let saved = layout.scratch.appending(path: "helper-held-caches")
                try FileManager.default.moveItem(at: layout.caches, to: saved)
                for _ in 0..<3 {
                    #expect(throws: AudioSnapshotError.busy) { try self.storage(fixture) }
                }
                #expect(!FileManager.default.fileExists(atPath: layout.caches.path))
                #expect(
                    try FileManager.default.contentsOfDirectory(
                        atPath: saved.appending(path: "AudioSourceSets-v2").path
                    ).sorted() == listing)
                try FileManager.default.moveItem(at: saved, to: layout.caches)
                #expect(try oldFiles.map(ownerIdentity) == oldPins)
                #expect(try oldFiles.map { try Data(contentsOf: $0) } == oldBytes)
                #expect(try sources.map(ownerIdentity) == sourcePins)
                #expect(try sources.map { try Data(contentsOf: $0) } == sourceBytes)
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
            var fresh: AudioSnapshotNamespace? = try AudioSnapshotNamespace(
                locations: fixture.locations, fixture: #require(fixture.snapshotLayout).roots)
            #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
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

        enum CachePoison: CaseIterable, Sendable { case caches, privateNamespace, strayOwner, unknown }

        @Test(arguments: CachePoison.allCases, [false, true])
        func realConstructorBusyPrecedesEveryCacheErrorAndRetainedSetAloneKeepsOwner(
            poison: CachePoison, dropActor: Bool
        ) async throws {
            enum Row: Sendable { case owner(AudioSnapshotOwnerEvent), marker(StaticString) }
            let log = Mutex((rows: [Row](), truncated: false))
            let append: @Sendable (Row) -> Void = { row in
                log.withLock { value in
                    guard value.rows.count < 64 else { value.truncated = true; return }
                    value.rows.append(row)
                }
            }
            let hooks = AudioSnapshotNamespace.Hooks(ownerEvent: { append(.owner($0)) })
            var incomplete = true
            var failedDiagnostic = false
            defer {
                let snapshot = log.withLock { $0 }
                let truncated = snapshot.truncated
                #expect(!truncated)
                // Lifecycle/cap/incomplete failures only, not every unrelated pin/byte issue.
                if incomplete || failedDiagnostic || snapshot.truncated {
                    let label: String
                    switch poison {
                    case .caches: label = "caches"
                    case .privateNamespace: label = "privateNamespace"
                    case .strayOwner: label = "strayOwner"
                    case .unknown: label = "unknown"
                    }
                    print(
                        "[snapshot-owner] \(label) \(dropActor ? "retained-set" : "actor") truncated=\(snapshot.truncated)"
                    )
                    for row in snapshot.rows {
                        switch row {
                        case .marker(let name): print("marker \(name)")
                        case .owner(.acquired(let id)): print("acquired \(id.uuidString.prefix(8))")
                        case .owner(.busy(let id)): print("busy \(id.uuidString.prefix(8))")
                        case .owner(.namespaceDeinit(let id)): print("namespaceDeinit \(id.uuidString.prefix(8))")
                        case .owner(.closed(let id, let ownerClose, let anchorClose)):
                            print("closed \(id.uuidString.prefix(8)) \(ownerClose) \(anchorClose)")
                        }
                    }
                }
            }
            let fixture = try await makeFixture()
            defer { withExtendedLifetime(fixture) {} }
            let item = try await prepare(fixture)
            let layout = try #require(fixture.snapshotLayout)
            var actor: AudioSnapshotStorage? = try storage(fixture, hooks: hooks)
            var set: OwnedAudioSnapshotSet? = try await capture(#require(actor), fixture)
            weak var actorReleased = actor
            weak var setReleased = set
            let urls = try #require(set).entries.map(\.url)
            let pins = try urls.map(ownerIdentity)
            let bytes = try urls.map { try Data(contentsOf: $0) }
            let sourceURLs = try item.files.filter { $0.kind == .audio }.map {
                try fixture.locations.fileURL(forRelativePath: $0.relativePath)
            }
            let sourcePins = try sourceURLs.map(ownerIdentity)
            let sourceBytes = try sourceURLs.map { try Data(contentsOf: $0) }
            let ownerPin = try ownerIdentity(layout.owner)
            let rootListing = try FileManager.default.contentsOfDirectory(atPath: layout.namespace.path).sorted()
            let saved = layout.scratch.appending(path: "saved-caches")
            let foreign = layout.namespace.appending(path: poison == .strayOwner ? ".owner" : "unknown")
            let expected: AudioSnapshotError
            switch poison {
            case .caches:
                try FileManager.default.moveItem(at: layout.caches, to: saved)
                expected = .system("open private sandbox directory", ENOENT)
            case .privateNamespace:
                try #require(chmod(layout.namespace.path, 0o755) == 0)
                expected = .system("private directory access policy", EACCES)
            case .strayOwner, .unknown:
                try Data("foreign-cache-entry".utf8).write(to: foreign)
                expected = .system("abandoned namespace policy", EINVAL)
            }
            let currentRoot = poison == .caches ? saved.appending(path: "AudioSourceSets-v2") : layout.namespace
            let listing = try FileManager.default.contentsOfDirectory(atPath: currentRoot.path).sorted()
            if dropActor {
                actor = nil
                #expect(actorReleased == nil)
            }
            let acquired = log.withLock { $0.rows }.compactMap { row -> UUID? in
                if case .owner(.acquired(let id)) = row { return id }
                return nil
            }
            let acquiredCount = acquired.count
            failedDiagnostic = acquiredCount != 1
            #expect(acquiredCount == 1)
            let original = try #require(acquired.first)
            for _ in 0..<3 { #expect(throws: AudioSnapshotError.busy) { try self.storage(fixture, hooks: hooks) } }
            let busyCount = log.withLock { $0.rows }.count { row in
                if case .owner(.busy(_)) = row { return true }
                return false
            }
            failedDiagnostic = failedDiagnostic || busyCount != 3
            #expect(busyCount == 3)
            #expect(try ownerIdentity(layout.owner) == ownerPin)
            #expect(try FileManager.default.contentsOfDirectory(atPath: currentRoot.path).sorted() == listing)
            let currentURLs = urls.map {
                currentRoot.appending(path: $0.deletingLastPathComponent().lastPathComponent).appending(
                    path: $0.lastPathComponent)
            }
            #expect(try currentURLs.map(ownerIdentity) == pins)
            #expect(try currentURLs.map { try Data(contentsOf: $0) } == bytes)
            #expect(try sourceURLs.map(ownerIdentity) == sourcePins)
            #expect(try sourceURLs.map { try Data(contentsOf: $0) } == sourceBytes)
            if poison == .caches { #expect(!FileManager.default.fileExists(atPath: layout.caches.path)) }
            set = nil
            actor = nil
            try #require(actorReleased == nil && setReleased == nil)
            append(.marker("released"))
            let releasedRows = log.withLock { $0.rows }
            let namespaceEnded = releasedRows.contains { row in
                if case .owner(let event) = row { return event == .namespaceDeinit(owner: original) }
                return false
            }
            let closed = releasedRows.contains { row in
                if case .owner(let event) = row {
                    return event == .closed(owner: original, ownerClose: 0, anchorClose: 0)
                }
                return false
            }
            failedDiagnostic = failedDiagnostic || !namespaceEnded || !closed
            #expect(namespaceEnded)
            #expect(closed)
            // These distinguishable errors prove what cache work would have observed while busy.
            #expect(throws: expected) { try self.storage(fixture, hooks: hooks) }
            let postReleaseBusy = log.withLock { $0.rows }.dropFirst(releasedRows.count).contains { row in
                if case .owner(.busy(_)) = row { return true }
                return false
            }
            failedDiagnostic = failedDiagnostic || postReleaseBusy
            #expect(try currentURLs.map(ownerIdentity) == pins)
            #expect(try currentURLs.map { try Data(contentsOf: $0) } == bytes)
            switch poison {
            case .caches: try FileManager.default.moveItem(at: saved, to: layout.caches)
            case .privateNamespace: try #require(chmod(layout.namespace.path, 0o700) == 0)
            case .strayOwner, .unknown: try FileManager.default.removeItem(at: foreign)
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: layout.namespace.path).sorted() == rootListing)
            append(.marker("end"))
            incomplete = false
        }

        @Test func missingStandardCachesLeavesOnlyDurableMetadataAndExplicitFreshConstructionCanRecover() async throws {
            let fixture = try await makeFixture()
            defer { withExtendedLifetime(fixture) {} }
            _ = try await prepare(fixture)
            let layout = try #require(fixture.snapshotLayout)
            try FileManager.default.removeItem(at: layout.caches)
            let library = try FileManager.default.contentsOfDirectory(atPath: layout.library.path).sorted()
            var previous: OwnerIdentity?
            for _ in 0..<2 {
                #expect(throws: AudioSnapshotError.system("open private sandbox directory", ENOENT)) {
                    try self.storage(fixture)
                }
                #expect(try FileManager.default.contentsOfDirectory(atPath: layout.library.path).sorted() == library)
                #expect(try FileManager.default.contentsOfDirectory(atPath: layout.ownershipAnchor.path) == [".owner"])
                #expect(try Data(contentsOf: layout.owner).isEmpty)
                let current = try ownerIdentity(layout.owner)
                if let previous { #expect(current == previous) }
                previous = current
            }
            let owner = try ownerIdentity(layout.owner)
            try FileManager.default.createDirectory(
                at: layout.caches, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let fresh = try storage(fixture)
            let set = try await capture(fresh, fixture)
            #expect(!set.isRevoked && set.entries.allSatisfy { $0.url.path.hasPrefix(layout.namespace.path + "/") })
            #expect(try ownerIdentity(layout.owner) == owner)
        }

        @Test(arguments: [false, true])
        func allOwnersMustDrainBeforeFreshNamespaceAndIDsWhileRenamedCacheTreeStaysUntouched(parent: Bool) async throws
        {
            let fixture = try await makeFixture()
            defer { withExtendedLifetime(fixture) {} }
            _ = try await prepare(fixture)
            let layout = try #require(fixture.snapshotLayout)
            let (events, sink) = AsyncStream.makeStream(
                of: AudioSnapshotOwnerEvent.self, bufferingPolicy: .bufferingOldest(16))
            defer { sink.finish() }
            let log = Mutex((stage: "initial-ctor", events: [AudioSnapshotOwnerEvent](), truncated: false))
            let hooks = AudioSnapshotNamespace.Hooks(ownerEvent: { event in
                log.withLock { value in
                    if value.events.count < 16 { value.events.append(event) } else { value.truncated = true }
                }
                sink.yield(event)
            })
            var incomplete = true
            defer {
                let snapshot = log.withLock { $0 }
                #expect(!snapshot.truncated)
                if incomplete || snapshot.truncated {
                    print(
                        "[snapshot-owner-drain] parent=\(parent) stage=\(snapshot.stage) truncated=\(snapshot.truncated)"
                    )
                    for event in snapshot.events { print("\(event)") }
                }
            }
            var actor: AudioSnapshotStorage? = try storage(fixture, hooks: hooks)
            var iterator = events.makeAsyncIterator()
            guard case .acquired(let original)? = await iterator.next() else {
                Issue.record("Missing initial owner acquisition")
                return
            }
            log.withLock { $0.stage = "initial-capture" }
            var set: OwnedAudioSnapshotSet? = try await capture(#require(actor), fixture)
            weak var oldActor = actor
            weak var oldSet = set
            let oldID = try #require(set).id
            let oldNamespace = try directoryIdentity(layout.namespace)
            let owner = try ownerIdentity(layout.owner)
            let oldRoot = parent ? layout.caches : layout.namespace
            let saved = layout.scratch.appending(path: "saved-tree")
            try FileManager.default.moveItem(at: oldRoot, to: saved)
            let savedNamespace = parent ? saved.appending(path: "AudioSourceSets-v2") : saved
            let savedSet = savedNamespace.appending(path: oldID.uuidString)
            let files = try FileManager.default.contentsOfDirectory(atPath: savedSet.path).sorted()
            let urls = files.map { savedSet.appending(path: $0) }
            let pins = try urls.map(ownerIdentity)
            let bytes = try urls.map { try Data(contentsOf: $0) }
            #expect(set?.isRevoked == true)
            #expect(throws: AudioSnapshotError.busy) { try self.storage(fixture, hooks: hooks) }
            actor = nil
            #expect(oldActor == nil)
            #expect(throws: AudioSnapshotError.busy) { try self.storage(fixture, hooks: hooks) }
            set = nil
            try #require(oldSet == nil)
            log.withLock { $0.stage = "owner-drain" }
            var namespaceEnded = false
            var ownerClosed = false
            while let event = await iterator.next() {
                switch event {
                case .namespaceDeinit(let id):
                    try #require(id == original && !namespaceEnded)
                    namespaceEnded = true
                case .closed(let id, let ownerClose, let anchorClose):
                    try #require(id == original && namespaceEnded && ownerClose == 0 && anchorClose == 0)
                    ownerClosed = true
                case .busy: break
                case .acquired:
                    Issue.record("Unexpected owner acquisition before drain")
                    return
                }
                if ownerClosed { break }
            }
            try #require(ownerClosed)
            if parent {
                // The fixture, not living storage, stands in for OS/framework restoration.
                try FileManager.default.createDirectory(
                    at: layout.caches, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            }
            log.withLock { $0.stage = "fresh-ctor" }
            let fresh = try storage(fixture, hooks: hooks)
            log.withLock { $0.stage = "fresh-capture" }
            let current = try await capture(fresh, fixture)
            #expect(current.id != oldID && !current.isRevoked)
            #expect(try directoryIdentity(layout.namespace) != oldNamespace)
            #expect(try directoryIdentity(savedNamespace) == oldNamespace)
            #expect(try ownerIdentity(layout.owner) == owner)
            #expect(try urls.map(ownerIdentity) == pins)
            #expect(try urls.map { try Data(contentsOf: $0) } == bytes)
            #expect(try FileManager.default.contentsOfDirectory(atPath: savedSet.path).sorted() == files)
            incomplete = false
        }

        @Test func structuralDataCannotBindAnotherLocationsTree() async throws {
            let first = try await makeFixture()
            let second = try await makeFixture()
            defer { withExtendedLifetime((first, second)) {} }
            _ = try await prepare(first)
            _ = try await prepare(second)
            let selected = try #require(second.snapshotLayout)
            let cachesBefore = try FileManager.default.contentsOfDirectory(atPath: selected.caches.path).sorted()
            #expect(cachesBefore.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: selected.ownershipAnchor.path))
            #expect(throws: AudioSnapshotError.unsafeNamespace) {
                try AudioSnapshotStorage(
                    locations: first.locations, fixture: #require(second.snapshotLayout).roots, capacity: Capacity())
            }
            #expect(!FileManager.default.fileExists(atPath: try #require(first.snapshotLayout).ownershipAnchor.path))
            #expect(!FileManager.default.fileExists(atPath: selected.ownershipAnchor.path))
            #expect(try FileManager.default.contentsOfDirectory(atPath: selected.caches.path).sorted() == cachesBefore)
            #expect(!FileManager.default.fileExists(atPath: selected.namespace.path))
        }

        @Test func matchingLocationsRejectAnotherDownloadsDescriptorBeforeAnyOwnerOrCacheWork() async throws {
            let first = try await makeFixture()
            let second = try await makeFixture()
            defer { withExtendedLifetime((first, second)) {} }
            _ = try await prepare(first)
            _ = try await prepare(second)
            let layout = try #require(first.snapshotLayout)
            let selected = try AudioSnapshotRoots(locations: first.locations, fixture: layout.roots)
            let wrongFD = try AudioSnapshotNamespace.openDirectory(second.locations.downloadsRoot)
            defer { close(wrongFD) }
            let before = try FileManager.default.contentsOfDirectory(atPath: layout.caches.path).sorted()
            #expect(first.locations.downloadsRoot.path == layout.support.appending(path: "Downloads").path)
            #expect(!FileManager.default.fileExists(atPath: layout.ownershipAnchor.path))
            #expect(throws: AudioSnapshotError.unsafeSource) {
                try selected.validateSource(first.locations, sourceFD: wrongFD)
            }
            #expect(!FileManager.default.fileExists(atPath: layout.ownershipAnchor.path))
            #expect(try FileManager.default.contentsOfDirectory(atPath: layout.caches.path).sorted() == before)
        }

        @Test func actualFcloneEEXISTPreservesUnrecordedForeignLeafAndItsBoundedSlot() async throws {
            let fixture = try await makeFixture()
            defer { withExtendedLifetime(fixture) {} }
            _ = try await prepare(fixture)
            let layout = try #require(fixture.snapshotLayout)
            let foreign = Mutex<URL?>(nil)
            let actor = try storage(
                fixture,
                hooks: .init(beforeClone: { index in
                    guard index == 0 else { return }
                    let id = try #require(
                        try FileManager.default.contentsOfDirectory(atPath: layout.namespace.path).first)
                    let url = layout.namespace.appending(path: id).appending(path: "0")
                    try Data("foreign-numeric-leaf".utf8).write(to: url, options: .withoutOverwriting)
                    foreign.withLock { $0 = url }
                }))
            await #expect(throws: AudioSnapshotError.system("fclonefileat", EEXIST)) {
                try await capture(actor, fixture)
            }
            let url = try #require(foreign.withLock { $0 })
            let pin = try ownerIdentity(url)
            let bytes = try Data(contentsOf: url)
            await #expect(throws: AudioSnapshotError.unsafeNamespace) { try await actor.retryCleanup() }
            await #expect(throws: AudioSnapshotError.unsafeNamespace) { try await capture(actor, fixture) }
            #expect(try ownerIdentity(url) == pin)
            #expect(try Data(contentsOf: url) == bytes)
            #expect(try snapshotDirectories(fixture).count == 1)
        }

        @Test(arguments: 0..<3)
        func creatorOwnsSlotThroughCloneRecordingAndReapCanStillCleanAnotherSlot(boundary: Int) async throws {
            let fixture = try await makeFixture()
            defer { withExtendedLifetime(fixture) {} }
            let item = try await prepare(fixture)
            let action = Mutex<(@Sendable () throws -> Void)?>(nil)
            let run: @Sendable () throws -> Void = {
                let perform = action.withLock { value in
                    let old = value; value = nil; return old
                }
                try perform?()
            }
            let namespace = try AudioSnapshotNamespace(
                locations: fixture.locations, fixture: #require(fixture.snapshotLayout).roots,
                hooks: .init(
                    beforeClone: { _ in if boundary == 0 { try run() } },
                    beforeRecordClone: { if boundary == 1 { try run() } },
                    verifyClone: { _ in if boundary == 2 { try run() } }))
            defer {
                let dropped = action.withLock { value in
                    let old = value; value = nil; return old
                }
                withExtendedLifetime(dropped) {}
            }
            let key = fixture.key(LibraryItemFixtures.book())
            let active = try namespace.reserve(key: key)
            _ = try AudioSnapshotCapture.capture(
                item: item, key: key, namespace: namespace, directory: active, capacity: Int64.max)
            try namespace.promoteCandidate(active.id)
            let creating = try namespace.reserve(key: key)
            action.withLock { value in
                value = {
                    try namespace.revoke(active.id)  // Unrelated slot can reap: no global payload token.
                    namespace.released(active.id)
                    try namespace.reap()
                    #expect(!FileManager.default.fileExists(atPath: active.url.path))
                    try namespace.revoke(creating.id)
                    try namespace.reap()
                    #expect(FileManager.default.fileExists(atPath: creating.url.path))
                    let names = try FileManager.default.contentsOfDirectory(atPath: creating.url.path)
                    #expect(names.sorted() == (boundary == 0 ? [] : ["0"]))
                }
            }
            #expect(throws: AudioSnapshotError.busy) {
                try AudioSnapshotCapture.capture(
                    item: item, key: key, namespace: namespace, directory: creating, capacity: Int64.max)
            }
            try namespace.reap()  // Capture finished and all temporary FDs have closed.
            #expect(!FileManager.default.fileExists(atPath: creating.url.path))
            namespace.released(creating.id)
            try namespace.reap()
            #expect(try snapshotDirectories(fixture).isEmpty)
        }

        @Test func legacyV1HelperOwnerAndKnownUnknownContentsAreNeverAdoptedOrScanned() async throws {
            let fixture = try await makeFixture()
            defer { withExtendedLifetime(fixture) {} }
            _ = try await prepare(fixture)
            let layout = try #require(fixture.snapshotLayout)
            try FileManager.default.createDirectory(
                at: layout.legacyV1, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let owner = layout.legacyV1.appending(path: ".owner")
            let knownSet = layout.legacyV1.appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(
                at: knownSet, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let known = knownSet.appending(path: "0")
            let unknown = layout.legacyV1.appending(path: "unknown")
            try Data().write(to: owner)
            try #require(chmod(owner.path, 0o600) == 0)
            try Data("legacy-known".utf8).write(to: known)
            try Data("legacy-unknown".utf8).write(to: unknown)
            let directoryPins = try [layout.legacyV1, knownSet].map(directoryIdentity)
            let urls = [owner, known, unknown]
            let pins = try urls.map(ownerIdentity)
            let bytes = try urls.map { try Data(contentsOf: $0) }
            let listing = try FileManager.default.contentsOfDirectory(atPath: layout.legacyV1.path).sorted()
            let interpreter = try OwnerHelperInterpreter.selected()
            let helper = Process()
            let input = Pipe()
            let output = Pipe()
            let diagnostics = Pipe()
            helper.executableURL = interpreter
            // Keep this stdlib-only helper consistent with the shared isolated-launch receipt.
            helper.arguments = [
                "-I", "-S", "-c",
                """
                import fcntl, os, sys, time
                print('helper-stage body', time.monotonic_ns(), file=sys.stderr, flush=True)
                fd = os.open(sys.argv[1], os.O_RDWR | os.O_NOFOLLOW)
                print('helper-stage opened', time.monotonic_ns(), file=sys.stderr, flush=True)
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                print('helper-stage locked', time.monotonic_ns(), file=sys.stderr, flush=True)
                st = os.fstat(fd)
                print(os.getpid(), st.st_dev, st.st_ino, flush=True)
                if os.read(0, 1) != b'x':
                    raise RuntimeError('missing owned exit barrier')
                os.close(fd)
                """, owner.path,
            ]
            helper.standardInput = input
            helper.standardOutput = output
            helper.standardError = diagnostics
            var receipt = HelperReceipt(
                caseName: "legacy",
                interpreterPath: interpreter.path(percentEncoded: false),
                diagnosticFD: diagnostics.fileHandleForReading.fileDescriptor,
                redactions: [layout.container.path, NSHomeDirectory()])
            try #require(Array(helper.arguments?.prefix(3) ?? []) == ["-I", "-S", "-c"])
            try helper.run()
            defer {
                if helper.isRunning { _ = Darwin.kill(helper.processIdentifier, SIGKILL) }
                do { try helperExit(helper) } catch { Issue.record(error, "Legacy helper cleanup failed") }
                receipt.recordHelperState(helper)
                receipt.emit("legacy-cleanup")
                for pipe in [input, output, diagnostics] {
                    try? pipe.fileHandleForReading.close()
                    try? pipe.fileHandleForWriting.close()
                }
            }
            receipt.runReturned(pid: helper.processIdentifier)
            let line = try await helperBarrier(helper, output.fileHandleForReading.fileDescriptor, receipt: &receipt)
            let fields = line.split(separator: " ")
            try #require(fields.count == 3 && Int32(fields[0]) == helper.processIdentifier)
            #expect(UInt64(fields[1]) == pins[0].device && UInt64(fields[2]) == pins[0].inode)
            let actor = try storage(fixture)  // Not busy: v2 never opens the old lock.
            let set = try await capture(actor, fixture)
            #expect(!set.isRevoked)
            #expect(try [layout.legacyV1, knownSet].map(directoryIdentity) == directoryPins)
            #expect(try FileManager.default.contentsOfDirectory(atPath: knownSet.path) == ["0"])
            #expect(try urls.map(ownerIdentity) == pins)
            #expect(try urls.map { try Data(contentsOf: $0) } == bytes)
            #expect(try FileManager.default.contentsOfDirectory(atPath: layout.legacyV1.path).sorted() == listing)
            try input.fileHandleForWriting.write(contentsOf: Data([UInt8(ascii: "x")]))
            try helperExit(helper)
            #expect(helper.terminationReason == .exit && helper.terminationStatus == 0)
        }

        @Test func lastSourceOpenFailurePrecedesEveryCloneAttempt() async throws {
            let fixture = try await makeFixture()
            defer { withExtendedLifetime(fixture) {} }
            let item = try await prepare(fixture)
            let last = try #require(item.files.last { $0.kind == .audio })
            let url = try fixture.locations.fileURL(forRelativePath: last.relativePath)
            try FileManager.default.removeItem(at: url)
            let attempts = Mutex(0)
            let actor = try storage(fixture, hooks: .init(beforeClone: { _ in attempts.withLock { $0 += 1 } }))
            await #expect(throws: AudioSnapshotError.unsafeSource) { try await capture(actor, fixture) }
            #expect(attempts.withLock { $0 } == 0)
            #expect(try snapshotDirectories(fixture).isEmpty)
        }

        @Test(arguments: 0..<9)
        func abandonedPreflightPreservesAllSetsOnUnknownMetadataAndEmptyReplacement(kind: Int) async throws {
            let fixture = try await makeFixture()
            defer { withExtendedLifetime(fixture) {} }
            _ = try await prepare(fixture)
            let layout = try #require(fixture.snapshotLayout)
            var actor: AudioSnapshotStorage? = try storage(fixture)
            var first: OwnedAudioSnapshotSet? = try await capture(#require(actor), fixture)
            try await actor?.promoteCandidate(#require(first))
            var second: OwnedAudioSnapshotSet? = try await capture(#require(actor), fixture)
            let ids = [try #require(first).id, try #require(second).id]
            let urls = try #require(first).entries.map(\.url) + #require(second).entries.map(\.url)
            let bytes = try urls.map { try Data(contentsOf: $0) }
            let pins = try urls.map(ownerIdentity)
            weak var oldActor = actor
            weak var oldFirst = first
            weak var oldSecond = second
            first = nil
            second = nil
            actor = nil
            try #require(oldActor == nil && oldFirst == nil && oldSecond == nil)
            var directories = ids.map { layout.namespace.appending(path: $0.uuidString) }
            var extra: URL?
            if kind < 2 {
                try Data("preserve".utf8).write(
                    to: layout.namespace.appending(path: kind == 0 ? ".owner" : ".DS_Store"))
            } else if kind == 2 {
                try Data("preserve".utf8).write(
                    to: layout.namespace.appending(path: ids[1].uuidString).appending(path: "unknown"))
            } else if kind == 4 {
                let acl = try #require(
                    acl_from_text(
                        "!#acl 1\ngroup:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:allow:read\n"))
                defer { acl_free(UnsafeMutableRawPointer(acl)) }
                try #require(acl_set_file(urls[0].path, ACL_TYPE_EXTENDED, acl) == 0)
            } else if kind == 5 {
                try FileManager.default.linkItem(at: urls[0], to: layout.scratch.appending(path: "foreign-hardlink"))
            }
            if kind == 6 {
                let third = layout.namespace.appending(path: UUID().uuidString)
                try FileManager.default.createDirectory(
                    at: third, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                directories.append(third)
                extra = third.appending(path: "0")
            } else if kind == 7 || kind == 8 {
                extra = directories[1].appending(path: kind == 7 ? "00" : "128")
            }
            if let extra {
                try Data("preserved-extra".utf8).write(to: extra)
                let fd = open(extra.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
                try #require(fd >= 0)
                defer { close(fd) }
                let info = try AudioSnapshotNamespace.checkFile(fd)
                #expect(info.st_nlink == 1 && info.st_uid == geteuid())
            }
            let allFiles = urls + (extra.map { [$0] } ?? [])
            let allPins = try allFiles.map(ownerIdentity)
            let allBytes = try allFiles.map { try Data(contentsOf: $0) }
            let directoryPins = try directories.map(directoryIdentity)
            let listings = try directories.map { try FileManager.default.contentsOfDirectory(atPath: $0.path).sorted() }
            let namespaceListing = try FileManager.default.contentsOfDirectory(atPath: layout.namespace.path).sorted()
            let hook: @Sendable () throws -> Void = {
                guard kind == 3 else { return }
                for id in ids {
                    let url = layout.namespace.appending(path: id.uuidString)
                    try FileManager.default.moveItem(at: url, to: layout.scratch.appending(path: id.uuidString))
                    try FileManager.default.createDirectory(
                        at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                }
            }
            let expected: AudioSnapshotError =
                kind == 4 || kind == 5 ? .unsafeSource : .system("abandoned namespace policy", EINVAL)
            #expect(throws: expected) {
                try self.storage(fixture, hooks: .init(beforeRemove: hook))
            }
            let preservedURLs =
                kind == 3
                ? urls.map {
                    layout.scratch.appending(path: $0.deletingLastPathComponent().lastPathComponent).appending(
                        path: $0.lastPathComponent)
                } : urls
            #expect(try preservedURLs.map(ownerIdentity) == pins)
            #expect(try preservedURLs.map { try Data(contentsOf: $0) } == bytes)
            if kind >= 6 {
                #expect(try directories.map(directoryIdentity) == directoryPins)
                #expect(try allFiles.map(ownerIdentity) == allPins)
                #expect(try allFiles.map { try Data(contentsOf: $0) } == allBytes)
                #expect(
                    try directories.map { try FileManager.default.contentsOfDirectory(atPath: $0.path).sorted() }
                        == listings)
                #expect(
                    try FileManager.default.contentsOfDirectory(atPath: layout.namespace.path).sorted()
                        == namespaceListing)
            }
            if kind == 3 {
                for id in ids {
                    #expect(
                        try FileManager.default.contentsOfDirectory(
                            atPath: layout.namespace.appending(path: id.uuidString).path
                        ).isEmpty)
                }
            }
        }

        @Test(arguments: [false, true])
        func constructorReclaimsEmptyOrReadonlyAbandonedSetWithoutChangingDurableOwner(readonly: Bool) async throws {
            let fixture = try await makeFixture()
            defer { withExtendedLifetime(fixture) {} }
            _ = try await prepare(fixture)
            let layout = try #require(fixture.snapshotLayout)
            var actor: AudioSnapshotStorage? = try storage(fixture)
            weak var released = actor
            actor = nil
            try #require(released == nil)
            let owner = try ownerIdentity(layout.owner)
            let directory = layout.namespace.appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            if readonly {
                let file = directory.appending(path: "0")
                try Data("readonly-abandoned".utf8).write(to: file)
                try #require(chmod(file.path, 0o400) == 0)
            }
            let fresh = try storage(fixture)
            #expect(try snapshotDirectories(fixture).isEmpty)
            #expect(try ownerIdentity(layout.owner) == owner)
            withExtendedLifetime(fresh) {}
        }

        private struct OwnerIdentity: Equatable {
            let device: UInt64
            let inode: UInt64
        }

        private func directoryIdentity(_ url: URL) throws -> OwnerIdentity {
            var info = stat()
            try #require(lstat(url.path, &info) == 0)
            try #require(info.st_mode & S_IFMT == S_IFDIR)
            return OwnerIdentity(device: UInt64(info.st_dev), inode: UInt64(info.st_ino))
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
            private let interpreterPath: String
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

            init(caseName: String, interpreterPath: String, diagnosticFD: Int32, redactions: [String]) {
                let clock = ContinuousClock()
                self.clock = clock
                origin = clock.now
                self.caseName = caseName
                self.interpreterPath = interpreterPath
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
                    "launch=\(OwnerHelperInterpreter.launchLabel)",
                    "interpreter=\"\(escaped(Array(interpreterPath.utf8)))\"",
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
            try FileManager.default.contentsOfDirectory(atPath: #require(fixture.snapshotLayout).namespace.path)
        }
    }
#else
    @Suite struct AudioSnapshotUnsupportedPlatformTests {
        @Test func refusesUnverifiedCreationTimeProtection() throws {
            #expect(throws: AudioSnapshotError.unsupportedPlatform) {
                try AudioSnapshotStorage(
                    locations: DownloadLocations(root: .temporaryDirectory),
                    fixture: .structuralFixture(dataDirectory: URL(filePath: "/nonexistent-snapshot-data")),
                    capacity: UnsupportedCapacity())
            }
        }
        private struct UnsupportedCapacity: StorageCapacityProviding {
            func availableCapacity() -> Int64 { Int64.max }
        }
    }
#endif
