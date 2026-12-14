import ABSAPI
import ABSCore
import ABSPlayback
import AVFoundation
import Darwin
import Foundation
import Synchronization
import Testing

@testable import ABSData
@testable import ABSDownloads

#if os(macOS)
    /// #897: the real manager, shared stores, snapshot storage, `LocalPlaybackSessionService`,
    /// `PlaybackCoordinator` and `AudioEngine` over generated multitrack WAV files (no user media,
    /// no Speech). Readiness, seeks and ticks prove the engine opened the files, not waveform or
    /// recognition content.
    @MainActor @Suite(.timeLimit(.minutes(3))) struct AudioSourcePlaybackBindingTests {
        private static let trackSeconds = 3.0

        private struct Capacity: StorageCapacityProviding {
            func availableCapacity() throws -> Int64 { Int64.max }
        }

        @MainActor private final class Settings: PlaybackSettingsProviding {
            var playbackRate = 1.0
            var disableAutoRewind = true
            var enableMp3IndexSeeking = false
            var streamingUsingCellular = CellularPolicy.always
        }

        /// Holds the next streaming check until opened, then answers `decision`.
        @MainActor private final class Policy: StreamingPolicyChecking {
            var decision = NetworkDecision.allowed
            var gate: StubGate?
            private(set) var arrived = false
            func streamingDecision() async -> NetworkDecision {
                if let held = gate {
                    gate = nil
                    arrived = true
                    await withCheckedContinuation { continuation in held.run { continuation.resume() } }
                }
                return decision
            }
            func currentStreamingDecision() -> NetworkDecision { decision }
        }

        /// Records resolutions. The remote route starts and resolves its own session and generated
        /// source outside Downloads, independently of the local builder, store and original files.
        private final class Spy: PlaybackSessionService {
            let inner: LocalPlaybackSessionService
            let remoteURL: URL?
            let resolved = Mutex<[ResolvedStream]>([])
            let starts = Mutex<[String]>([])
            let startError = Mutex<APIError?>(nil)
            var serverConnectionID: UUID { inner.serverConnectionID }
            init(_ inner: LocalPlaybackSessionService, remoteURL: URL?) {
                self.inner = inner
                self.remoteURL = remoteURL
            }
            func startSession(itemID: String, episodeID: String?, forceTranscode: Bool) async throws -> PlaybackSession
            {
                try await startSession(
                    itemID: itemID, episodeID: episodeID, forceTranscode: forceTranscode, audioSet: .current)
            }
            func startSession(
                itemID: String, episodeID: String?, forceTranscode: Bool, audioSet: LocalAudioSetIntent
            ) async throws -> PlaybackSession {
                starts.withLock { $0.append(itemID) }
                if let error = startError.withLock({ $0 }) { throw error }
                if let remoteURL {
                    return PlaybackSession(
                        id: UUID().uuidString, libraryItemId: itemID, episodeId: episodeID, mediaType: .book,
                        duration: 3, playMethod: .directPlay,
                        audioTracks: [
                            AudioTrack(
                                index: 0, startOffset: 0, duration: 3, contentUrl: remoteURL.absoluteString,
                                mimeType: "audio/wav")
                        ])
                }
                return try await inner.startSession(
                    itemID: itemID, episodeID: episodeID, forceTranscode: forceTranscode, audioSet: audioSet)
            }
            func mediaProgress(itemID: String, episodeID: String?) async throws -> MediaProgress? {
                try await inner.mediaProgress(itemID: itemID, episodeID: episodeID)
            }
            func resolveStream(for session: PlaybackSession) async throws -> ResolvedStream {
                let stream: ResolvedStream
                if let remoteURL {
                    stream = ResolvedStream(
                        plan: .localFiles([(url: remoteURL, mimeType: "audio/wav", startOffset: 0, duration: 3)]),
                        urls: [remoteURL])
                } else {
                    stream = try await inner.resolveStream(for: session)
                }
                resolved.withLock { $0.append(stream) }
                return stream
            }
            func closeSession(id: String, report: PlaybackSyncReport?) async throws {
                if remoteURL == nil { try await inner.closeSession(id: id, report: report) }
            }
            func refreshStreamAccess(replacing rejected: String?) async throws {}
            func sessionStatus(id: String) async -> PlaybackSessionStatus { await inner.sessionStatus(id: id) }
        }

        @MainActor private final class LastPlayed: LastPlayedStoring {
            var record: LastPlayedRecord?
            func load() -> LastPlayedRecord? { record }
            func save(_ record: LastPlayedRecord) { self.record = record }
            func clear() { record = nil }
        }

        /// Holds the next start's progress capture until opened, so a deletion can land mid-start.
        private final class HeldProgress: LocalProgressReading {
            let store: LocalProgressStore
            let gate = Mutex<StubGate?>(nil)
            let arrived = Mutex(false)
            /// Holds the next read of local progress, which a start makes after its session and
            /// stream were resolved and before the engine loads.
            let sessionGate = Mutex<StubGate?>(nil)
            let sessionArrived = Mutex(false)
            init(_ store: LocalProgressStore) { self.store = store }
            func progress(for key: MediaKey) async throws -> LocalMediaProgressDTO? {
                if let held = sessionGate.withLock({ gate in
                    defer { gate = nil }; return gate
                }) {
                    sessionArrived.withLock { $0 = true }
                    await withCheckedContinuation { continuation in held.run { continuation.resume() } }
                }
                return try await store.progress(for: key)
            }
            func captureStartProgress(for key: MediaKey) async throws -> PlaybackStartProgressCapture {
                if let held = gate.withLock({ gate in
                    defer { gate = nil }; return gate
                }) {
                    arrived.withLock { $0 = true }
                    await withCheckedContinuation { continuation in held.run { continuation.resume() } }
                }
                return try await store.captureStartProgress(for: key)
            }
            func applyStartProgressChange(
                _ progress: MediaProgress, captured: PlaybackStartProgressCapture
            ) async throws -> ServerAudioPositionChange? {
                try await store.applyStartProgressChange(progress, captured: captured)
            }
        }

        @MainActor private struct Env {
            let fixture: ManagerFixture
            let gate: LocalAudioSourceGate
            let manager: DownloadManager
            let storage: AudioSnapshotStorage
            let progress: LocalProgressStore
            let held: HeldProgress
            let remoteURL: URL
            let policy = Policy()

            func coordinator(
                remote: Bool = false, preferringLocal: Bool = false,
                recoveryWait: @escaping @Sendable (Duration) async -> Void = { _ in }
            ) -> (PlaybackCoordinator, AudioEngine, Spy) {
                let engine = AudioEngine()
                let fixture = fixture
                let service = LocalPlaybackSessionService(
                    serverConnectionID: fixture.connectionID, items: fixture.localItems, progress: progress,
                    fileURL: { try fixture.locations.fileURL(forRelativePath: $0) },
                    audioSets: manager.audioSetProvider)
                let spy = Spy(service, remoteURL: remote || preferringLocal ? remoteURL : nil)
                let sessions: any PlaybackSessionService
                if preferringLocal {
                    sessions = PreferringLocalSessionService(local: service, remote: spy)
                } else {
                    sessions = spy
                }
                let coordinator = PlaybackCoordinator(
                    engine: engine, sessions: sessions, progressStore: held, settings: Settings(), policy: policy,
                    lastPlayedStore: LastPlayed(), recoveryWait: recoveryWait, localAudioGate: gate)
                return (coordinator, engine, spy)
            }
        }

        private func makeEnv(hooks: AudioSnapshotNamespace.Hooks = .init()) async throws -> Env {
            let original = FileManager.default.temporaryDirectory.appending(path: "audio-binding-" + UUID().uuidString)
            try FileManager.default.createDirectory(
                at: original, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            // The snapshot namespace refuses symlinked ancestors (/var): use this fresh root's real path.
            guard let path = realpath(original.path, nil) else { throw AudioSnapshotError.unsafeNamespace }
            defer { free(path) }
            let fixture = try await ManagerFixture(
                root: URL(filePath: String(cString: path), directoryHint: .isDirectory))
            try fixture.locations.prepare()
            let gate = LocalAudioSourceGate()
            let manager = fixture.makeManager(sourceGate: gate)
            let storage = try AudioSnapshotStorage(locations: fixture.locations, capacity: Capacity(), hooks: hooks)
            manager.audioSets.install(storage)
            let progress = LocalProgressStore(modelContainer: fixture.container)
            let remoteURL = fixture.locations.downloadsRoot.deletingLastPathComponent().appending(path: "remote.wav")
            try Self.writeWAV(to: remoteURL)
            return Env(
                fixture: fixture, gate: gate, manager: manager, storage: storage, progress: progress,
                held: HeldProgress(progress), remoteURL: remoteURL)
        }

        private func wavBook(id: String = "li_book", tracks: Int = 3) -> LibraryItem {
            LibraryItemFixtures.book(
                id: id,
                files: (0..<tracks).map {
                    LibraryItemFixtures.BookFile(
                        ino: "\(id)-\($0)", path: "/books/\(id)/0\($0).wav", size: 100, title: "Part \($0)",
                        duration: Self.trackSeconds, trackMimeType: "audio/wav", fileMimeType: "audio/wav")
                })
        }

        /// A download whose generated tracks exist on disk.
        private func download(_ env: Env, _ item: LibraryItem, episodeID: String? = nil) async throws
            -> LocalLibraryItemDTO
        {
            let stored = try await env.fixture.storeDownloaded(item, episodeID: episodeID)
            for file in stored.files where file.kind == .audio && file.episodeId == episodeID {
                let url = try env.fixture.locations.fileURL(forRelativePath: file.relativePath)
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Self.writeWAV(to: url)
            }
            return stored
        }

        private static func writeWAV(to url: URL) throws {
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 8000.0, AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
            ]
            let file = try AVAudioFile(forWriting: url, settings: settings)
            let frames = AVAudioFrameCount(trackSeconds * 8000)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames))
            buffer.frameLength = frames
            try file.write(from: buffer)
            file.close()
        }

        private func admit(_ env: Env, _ item: LocalLibraryItemDTO, episodeID: String? = nil) async throws
            -> OwnedAudioSnapshotSet
        {
            let set = try await env.storage.capture(
                using: env.manager,
                key: MediaKey(
                    serverConnectionID: env.fixture.connectionID, libraryItemId: item.libraryItemId,
                    episodeId: episodeID),
                serverAddress: "https://abs.example.com", serverUserID: "usr_1")
            try env.manager.audioSets.admit(set)
            return set
        }

        private func untilLoaded(_ coordinator: PlaybackCoordinator) async -> Bool {
            await eventually { coordinator.phase == .loaded }
        }

        private func eventually(timeout: Duration = .seconds(30), _ condition: () -> Bool) async -> Bool {
            let deadline = ContinuousClock.now + timeout
            while !condition() {
                if ContinuousClock.now > deadline { return false }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return true
        }

        private func removeOriginals(_ env: Env, _ item: LocalLibraryItemDTO) throws {
            for file in item.files where file.kind == .audio {
                try FileManager.default.removeItem(
                    at: env.fixture.locations.fileURL(forRelativePath: file.relativePath))
            }
        }

        @Test func ordinaryDownloadPlaysItsOwnFilesWhenNoSetIsAdmitted() async throws {
            let env = try await makeEnv()
            let item = try await download(env, wavBook())
            let (coordinator, engine, _) = env.coordinator()
            await coordinator.play(itemID: item.libraryItemId)
            #expect(await untilLoaded(coordinator))
            #expect(coordinator.timeline?.tracks.map(\.sourceIndex) == [0, 1, 2])
            #expect(engine.state != .idle)
            #expect(env.manager.audioSets.admittedSet(for: coordinator.mediaKey!).isNone)
            coordinator.stop()
        }

        @Test func boundSetPlaysEveryEntryThroughLazySeeksAndIsRetainedByTheEngineUntilStop() async throws {
            let env = try await makeEnv()
            let item = try await download(env, wavBook())
            let key = env.fixture.key(wavBook())
            weak var weakSet: OwnedAudioSnapshotSet?
            do {
                let set = try await admit(env, item)
                weakSet = set
                #expect(set.entries.map(\.sourceIndex) == [0, 1, 2])
            }
            // Only the set's private clones can play now.
            try removeOriginals(env, item)
            let (coordinator, engine, spy) = env.coordinator()
            await coordinator.play(itemID: item.libraryItemId)
            #expect(await untilLoaded(coordinator))
            let session = try #require(coordinator.session)
            #expect(coordinator.timeline?.tracks.map(\.sourceIndex) == [0, 1, 2])
            // The session closing and the reader's mapping withdrawing do not stop audio or release the set.
            try await spy.inner.closeSession(id: session.id, report: nil)
            env.manager.audioSets.withdraw(key)
            #expect(env.manager.audioSets.admittedSet(for: key).isNone)
            #expect(weakSet != nil)
            #expect(coordinator.phase == .loaded)
            // Tracks opened lazily after that, forward, back and again forward.
            #expect(await coordinator.seek(to: 7) != nil)
            #expect(engine.currentTrackIndex == 2)
            #expect(await coordinator.seek(to: 1) != nil)
            #expect(engine.currentTrackIndex == 0)
            #expect(await coordinator.seek(to: 4) != nil)
            #expect(engine.currentTrackIndex == 1)
            coordinator.pause()
            #expect(engine.state == .paused)
            #expect(weakSet != nil)
            spy.resolved.withLock { $0 = [] }  // The spy's record is not an owner.
            coordinator.stop()
            #expect(engine.state == .idle)
            #expect(await eventually { weakSet == nil })
        }

        @Test func deletionStopsTheRealPlayerBeforeUnlinkingAndDoesNotWaitForARetainedReader() async throws {
            let env = try await makeEnv()
            let item = try await download(env, wavBook())
            let set = try await admit(env, item)
            let urls = set.entries.map(\.url)
            let (coordinator, engine, _) = env.coordinator()
            let originals = try item.files.filter { $0.kind == .audio }.map {
                try env.fixture.locations.fileURL(forRelativePath: $0.relativePath)
            }
            // What exists the moment the real player is stopped: BOTH the clones and the originals.
            let atStop = Mutex<[Bool]>([])
            _ = coordinator.addObserver { event in
                if case .sessionWillClose = event {
                    atStop.withLock {
                        $0.append((urls + originals).allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
                    }
                }
            }
            await coordinator.play(itemID: item.libraryItemId)
            #expect(await untilLoaded(coordinator))
            // An uncooperative reader that never lets go of its binding.
            guard case .admitted(let reader) = env.manager.audioSetProvider.admittedSet(for: set.key) else {
                throw AudioSnapshotError.busy
            }
            #expect(urls.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
            try await env.manager.deleteLocalItem(id: item.id)
            #expect(atStop.withLock { $0 } == [true])
            #expect(originals.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
            #expect(engine.state == .idle)
            #expect(coordinator.phase == .unloaded)
            #expect(reader.isRevoked)
            #expect(urls.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
            #expect(env.manager.audioSetProvider.admittedSet(for: set.key).isNone)
            for file in item.files where file.kind == .audio {
                let original = try env.fixture.locations.fileURL(forRelativePath: file.relativePath)
                #expect(!FileManager.default.fileExists(atPath: original.path))
            }
            // The retained reader holds only its bounded slot: no second set is admitted meanwhile.
            await #expect(throws: AudioSnapshotError.busy) {
                try await env.storage.capture(
                    using: env.manager, key: set.key, serverAddress: "https://abs.example.com", serverUserID: "usr_1")
            }
        }

        @Test func aStartHeldBeforeItsFilesAreResolvedCannotLoadAfterTheDeletion() async throws {
            let env = try await makeEnv()
            let item = try await download(env, wavBook())
            let (coordinator, engine, _) = env.coordinator()
            let gate = StubGate()
            env.held.gate.withLock { $0 = gate }
            let start = Task { @MainActor in await coordinator.play(itemID: item.libraryItemId) }
            #expect(await eventually { env.held.arrived.withLock { $0 } })
            #expect(coordinator.phase == .starting)
            try await env.manager.deleteLocalItem(id: item.id)
            gate.open()
            await start.value
            #expect(engine.state == .idle)
            #expect(coordinator.phase != .loaded)
            #expect(coordinator.session == nil)
        }

        @Test func aClosureAfterResolutionIsRejectedByThePreloadValidationAlone() async throws {
            let env = try await makeEnv()
            let item = try await download(env, wavBook())
            let (coordinator, engine, _) = env.coordinator()
            let gate = StubGate()
            env.held.sessionGate.withLock { $0 = gate }
            let start = Task { @MainActor in await coordinator.play(itemID: item.libraryItemId) }
            #expect(await eventually { env.held.sessionArrived.withLock { $0 } })
            #expect(coordinator.session != nil)
            let key = env.fixture.key(wavBook())
            // Resolution and validation 1 have finished. No stopper, generation bump, revocation
            // or unlink: only validation 2 can reject these otherwise playable files.
            let closure = env.gate.beginClosing(key)
            defer { closure.finish() }
            gate.open()
            await start.value
            #expect(engine.state == .idle)
            #expect(coordinator.phase == .unloaded)
            #expect(coordinator.error == .downloadFilesMissing(key))
        }

        @Test func episodeDeletionStopsOnlyThatEpisodeAndUnrelatedMediaKeepsPlaying() async throws {
            let env = try await makeEnv()
            let podcast = LibraryItemFixtures.podcast(
                episodes: [wavEpisode("ep_1", ino: "301"), wavEpisode("ep_2", ino: "302")])
            let first = try await download(env, podcast, episodeID: "ep_1")
            let second = try await download(env, podcast, episodeID: "ep_2")
            let other = try await download(env, wavBook(id: "li_other"))
            let (coordinator, engine, _) = env.coordinator()
            await coordinator.play(itemID: first.libraryItemId, episodeID: "ep_1")
            #expect(await untilLoaded(coordinator))
            _ = (second, other)
            try await env.manager.deleteEpisode(itemID: second.id, episodeId: "ep_2")
            try await env.manager.deleteLocalItem(id: other.id)
            #expect(coordinator.phase == .loaded)
            #expect(engine.state != .idle)
            try await env.manager.deleteEpisode(itemID: first.id, episodeId: "ep_1")
            #expect(engine.state == .idle)
            #expect(coordinator.phase == .unloaded)
        }

        @Test func accountSwitchRetiresItsStopperAndTheNextCoordinatorForTheSameConnectionIsTheOneStopped() async throws
        {
            let env = try await makeEnv()
            let item = try await download(env, wavBook())
            let (first, firstEngine, _) = env.coordinator()
            await first.play(itemID: item.libraryItemId)
            #expect(await untilLoaded(first))
            first.stop(reason: .accountSwitch)
            #expect(first.isRetired)
            let (second, secondEngine, _) = env.coordinator()
            await second.play(itemID: item.libraryItemId)
            #expect(await untilLoaded(second))
            try await env.manager.deleteLocalItem(id: item.id)
            #expect(secondEngine.state == .idle)
            #expect(second.phase == .unloaded)
            #expect(firstEngine.state == .idle)
            #expect(first.phase == .idle)
        }

        @Test func aCaptureAdmittedBeforeADeletionIsRevokedAndNeverPublished() async throws {
            let captureGate = StubGate()
            let reached = Mutex(false)
            let env = try await makeEnv(
                hooks: .init(beforeCapture: {
                    reached.withLock { $0 = true }
                    await withCheckedContinuation { continuation in captureGate.run { continuation.resume() } }
                }))
            let item = try await download(env, wavBook())
            let key = MediaKey(serverConnectionID: env.fixture.connectionID, libraryItemId: item.libraryItemId)
            let capture = Task {
                try await env.storage.capture(
                    using: env.manager, key: key, serverAddress: "https://abs.example.com", serverUserID: "usr_1")
            }
            // The hook runs inside the capture's manager hold, after its admission was taken.
            #expect(await eventually { reached.withLock { $0 } })
            let deletion = Task { try await env.manager.deleteLocalItem(id: item.id) }
            #expect(await eventually { env.gate.openClosures == 1 })
            captureGate.open()
            await #expect(throws: (any Error).self) { try await capture.value }
            #expect(try await deletion.value)
            #expect(env.manager.audioSets.admittedSet(for: key).isNone)
            try await env.storage.retryCleanup()
            let namespace = env.fixture.locations.downloadsRoot.deletingLastPathComponent().appending(
                path: "AudioSourceSets")
            let remaining = try FileManager.default.contentsOfDirectory(atPath: namespace.path)
            #expect(remaining.filter { $0 != ".owner" }.isEmpty)
        }

        // MARK: Deletion and plays waiting on their pre-check

        @Test(arguments: [false, true])
        func deletingLoadedMediaStopsItBeforeUnlinkWhileAnotherPlayWaitsOnItsCheck(bound: Bool) async throws {
            let env = try await makeEnv()
            let item = try await download(env, wavBook())
            let clones = bound ? try await admit(env, item).entries.map(\.url) : []
            let originals = try item.files.filter { $0.kind == .audio }.map {
                try env.fixture.locations.fileURL(forRelativePath: $0.relativePath)
            }
            let (coordinator, engine, _) = env.coordinator()
            let atStop = Mutex<[Bool]>([])
            _ = coordinator.addObserver { event in
                if case .sessionWillClose = event {
                    atStop.withLock {
                        $0.append((clones + originals).allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
                    }
                }
            }
            await coordinator.play(itemID: item.libraryItemId)
            #expect(await untilLoaded(coordinator))
            let waiting = StubGate()
            env.policy.gate = waiting
            env.policy.decision = .askUser(.cellular)
            let other = "li_streamed"
            let pending = Task { @MainActor in await coordinator.play(itemID: other) }
            #expect(await eventually { env.policy.arrived })
            #expect(coordinator.pendingPlayKey?.libraryItemId == other)
            try await env.manager.deleteLocalItem(id: item.id)
            #expect(atStop.withLock { $0 } == [true])
            #expect(engine.state == .idle)
            #expect((clones + originals).allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
            // The waiting play was not the media deleted: its check still ends in its own answer.
            waiting.open()
            await pending.value
            let otherKey = MediaKey(serverConnectionID: env.fixture.connectionID, libraryItemId: other)
            #expect(coordinator.error == .streamingNeedsConfirmation(.cellular, key: otherKey))
        }

        @Test func deletingMediaWhoseCheckIsPendingCancelsOnlyThatCheckAndKeepsOtherMediaPlaying() async throws {
            let env = try await makeEnv()
            let playing = try await download(env, wavBook(id: "li_other"))
            let target = try await download(env, wavBook())
            let (coordinator, engine, _) = env.coordinator()
            await coordinator.play(itemID: playing.libraryItemId)
            #expect(await untilLoaded(coordinator))
            let waiting = StubGate()
            env.policy.gate = waiting
            let pending = Task { @MainActor in await coordinator.play(itemID: target.libraryItemId) }
            #expect(await eventually { env.policy.arrived })
            try await env.manager.deleteLocalItem(id: target.id)
            #expect(coordinator.pendingPlayKey == nil)
            #expect(coordinator.phase == .loaded)
            #expect(engine.state != .idle)
            waiting.open()
            await pending.value
            // The cancelled check started nothing, and the other media was never touched.
            #expect(coordinator.mediaKey?.libraryItemId == playing.libraryItemId)
            #expect(coordinator.phase == .loaded)
            #expect(engine.state != .idle)
        }

        // MARK: Recovery and restarts keep the set

        private func networkFailure() -> AudioEngineEvent {
            .failed(
                .playerFailed(PlaybackFailure(kind: .network, domain: "test", code: -1, description: "dropped")))
        }

        @Test(arguments: [false, true], [false, true])
        func aWithdrawnSetSurvivesRecoveryOrSessionReplacementWithoutSwapping(episode: Bool, replacement: Bool)
            async throws
        {
            let env = try await makeEnv()
            let episodeID: String? = episode ? "ep_1" : nil
            let media =
                episode
                ? LibraryItemFixtures.podcast(episodes: [wavEpisode("ep_1", ino: "301")]) : wavBook()
            let item = try await download(env, media, episodeID: episodeID)
            let first = try await admit(env, item, episodeID: episodeID)
            try await env.storage.promoteCandidate(first)
            let (coordinator, engine, spy) = env.coordinator()
            await coordinator.play(itemID: item.libraryItemId, episodeID: episodeID)
            #expect(await untilLoaded(coordinator))
            // The session closed and the reader withdrew; then another set is admitted for the media.
            let sessionID = try #require(coordinator.session).id
            try await spy.inner.closeSession(id: sessionID, report: nil)
            env.manager.audioSets.withdraw(first.key)
            let second = try await admit(env, item, episodeID: episodeID)
            try removeOriginals(env, item)
            if replacement {
                await coordinator.replaceGoneSession(sessionID)
            } else {
                engine.onEvent?(networkFailure())
            }
            #expect(await eventually { spy.resolved.withLock { $0.count } == 2 && coordinator.phase == .loaded })
            let sets = spy.resolved.withLock { $0.map { $0.audioSet?.id } }
            #expect(sets == [first.id, first.id])
            #expect(!sets.contains(second.id))
            #expect(engine.state != .idle)
            coordinator.stop()
        }

        @Test func aRevokedAdmittedSetFailsTheStartWithoutPlayingTheOriginals() async throws {
            let env = try await makeEnv()
            let item = try await download(env, wavBook())
            let set = try await admit(env, item)
            try set.revokeAndUnlink()
            let (coordinator, engine, spy) = env.coordinator()
            await coordinator.play(itemID: item.libraryItemId)
            #expect(coordinator.error == .downloadFilesMissing(set.key))
            #expect(engine.state == .idle)
            #expect(spy.resolved.withLock { $0.isEmpty })
        }

        @Test func aRevokedSetKeptByRecoveryFailsTheRebuildInsteadOfFallingBack() async throws {
            let env = try await makeEnv()
            let item = try await download(env, wavBook())
            let set = try await admit(env, item)
            let (coordinator, engine, spy) = env.coordinator()
            await coordinator.play(itemID: item.libraryItemId)
            #expect(await untilLoaded(coordinator))
            try await spy.inner.closeSession(id: #require(coordinator.session).id, report: nil)
            env.manager.audioSets.withdraw(set.key)
            try set.revokeAndUnlink()
            engine.onEvent?(networkFailure())
            #expect(await eventually { coordinator.phase == .unloaded })
            #expect(spy.resolved.withLock { $0.count } == 1)  // Only the first start's: never the originals.
            #expect(engine.state == .idle)
        }

        @Test(arguments: [false, true], [false, true])
        func aUserResumeAfterGiveUpKeepsTheWithdrawnSet(revoked: Bool, userPlay: Bool) async throws {
            let env = try await makeEnv()
            let item = try await download(env, wavBook())
            let first = try await admit(env, item)
            try await env.storage.promoteCandidate(first)
            let (coordinator, engine, spy) = env.coordinator()
            await coordinator.play(itemID: item.libraryItemId)
            #expect(await untilLoaded(coordinator))
            env.manager.audioSets.withdraw(first.key)
            engine.onEvent?(
                .failed(
                    .playerFailed(
                        PlaybackFailure(kind: .tls, domain: "test", code: -1, description: "fatal"))))
            #expect(coordinator.phase == .unloaded)
            #expect(!coordinator.isRecovering)
            let second = try await admit(env, item)
            if revoked { try first.revokeAndUnlink() }
            if userPlay {
                await coordinator.play(itemID: item.libraryItemId)
            } else {
                await coordinator.resume()
            }
            if revoked {
                #expect(coordinator.error == .downloadFilesMissing(first.key))
                #expect(engine.state == .idle)
                #expect(spy.resolved.withLock { $0.count } == 1)
            } else {
                #expect(await untilLoaded(coordinator))
                #expect(spy.resolved.withLock { $0.map { $0.audioSet?.id } } == [first.id, first.id])
            }
            #expect(!spy.resolved.withLock { $0.contains { $0.audioSet?.id == second.id } })
            coordinator.stop()
        }

        @Test func resumingAnInitiallyRejectedBoundLoadKeepsItsSetInsteadOfANewAdmission() async throws {
            let env = try await makeEnv()
            let item = try await download(env, wavBook())
            let first = try await admit(env, item)
            try await env.storage.promoteCandidate(first)
            let (coordinator, engine, spy) = env.coordinator()
            let held = StubGate()
            env.held.sessionGate.withLock { $0 = held }
            let start = Task { @MainActor in await coordinator.play(itemID: item.libraryItemId) }
            #expect(await eventually { env.held.sessionArrived.withLock { $0 } })
            let closure = env.gate.beginClosing(first.key)
            held.open()
            await start.value
            #expect(coordinator.error == .downloadFilesMissing(first.key))
            #expect(coordinator.phase == .unloaded)
            #expect(engine.state == .idle)
            closure.finish()
            env.manager.audioSets.withdraw(first.key)
            let second = try await admit(env, item)
            await coordinator.resume()
            #expect(await untilLoaded(coordinator))
            #expect(spy.resolved.withLock { $0.map { $0.audioSet?.id } } == [first.id, first.id])
            #expect(!spy.resolved.withLock { $0.contains { $0.audioSet?.id == second.id } })
            coordinator.stop()
        }

        @Test func deletingAfterARebuildCannotRearmAnAlreadyStalePendingPlay() async throws {
            let env = try await makeEnv()
            let item = try await download(env, wavBook())
            let other = try await download(env, wavBook(id: "li_waiting"))
            let (coordinator, engine, spy) = env.coordinator()
            await coordinator.play(itemID: item.libraryItemId)
            #expect(await untilLoaded(coordinator))
            let waiting = StubGate()
            env.policy.gate = waiting
            let pending = Task { @MainActor in await coordinator.play(itemID: other.libraryItemId) }
            #expect(await eventually { env.policy.arrived })
            try await spy.inner.closeSession(id: #require(coordinator.session).id, report: nil)
            engine.onEvent?(networkFailure())
            #expect(
                await eventually {
                    spy.resolved.withLock { $0.count } == 2 && coordinator.phase == .loaded && !coordinator.isRecovering
                })
            // The actual recovery rebuild advanced generation while L's policy check still waits.
            #expect(coordinator.pendingPlayKey?.libraryItemId == other.libraryItemId)
            try await env.manager.deleteLocalItem(id: item.id)
            waiting.open()
            await pending.value
            #expect(coordinator.mediaKey?.libraryItemId == item.libraryItemId)
            #expect(coordinator.phase == .unloaded)
            #expect(engine.state == .idle)
            #expect(spy.starts.withLock { $0 } == [item.libraryItemId, item.libraryItemId])
        }

        @Test func deletionBetweenFailedLocalRebuildsCancelsRecoveryWhileUnloaded() async throws {
            let env = try await makeEnv()
            let item = try await download(env, wavBook())
            let waiting = StubGate()
            let waits = Mutex(0)
            let departed = Mutex(false)
            let (coordinator, engine, spy) = env.coordinator(recoveryWait: { _ in
                let call = waits.withLock {
                    $0 += 1; return $0
                }
                if call >= 2 {
                    await withCheckedContinuation { continuation in waiting.run { continuation.resume() } }
                    departed.withLock { $0 = true }
                }
            })
            await coordinator.play(itemID: item.libraryItemId)
            #expect(await untilLoaded(coordinator))
            try await spy.inner.closeSession(id: #require(coordinator.session).id, report: nil)
            spy.startError.withLock { $0 = .timedOut }
            engine.onEvent?(networkFailure())
            // Wait 2 is reached only after rebuild 1 failed transiently and updated its generation.
            #expect(await eventually { waits.withLock { $0 } == 2 })
            #expect(coordinator.phase == .unloaded)
            #expect(coordinator.isRecovering)
            #expect(engine.state == .idle)
            #expect(spy.starts.withLock { $0.count } == 2)
            try await env.manager.deleteLocalItem(id: item.id)
            // This must fail if the stopper's recovery.isRecovering clause alone is removed.
            #expect(!coordinator.isRecovering)
            #expect(engine.state == .idle)
            spy.startError.withLock { $0 = nil }
            waiting.open()
            #expect(await eventually { departed.withLock { $0 } })
            #expect(!coordinator.isRecovering)
            #expect(spy.starts.withLock { $0.count } == 2)
            #expect(spy.resolved.withLock { $0.count } == 1)
            #expect(engine.state == .idle)
        }

        @Test(arguments: [false, true])
        func anIntentionalStreamRestartSurvivesDeletionWhileStarting(metered: Bool) async throws {
            let env = try await makeEnv()
            let item = try await download(env, wavBook())
            let (coordinator, engine, remote) = env.coordinator(preferringLocal: true)
            await coordinator.play(itemID: item.libraryItemId)
            #expect(await untilLoaded(coordinator))
            #expect(coordinator.session?.playMethod == .local)
            try removeOriginals(env, item)
            engine.onEvent?(
                .failed(
                    .playerFailed(
                        PlaybackFailure(kind: .tls, domain: "test", code: -1, description: "fatal"))))
            await coordinator.resume()
            #expect(coordinator.error == .downloadFilesMissing(env.fixture.key(wavBook())))
            if metered { env.policy.decision = .askUser(.cellular) }
            let held = StubGate()
            env.held.gate.withLock { $0 = held }
            let start = Task { @MainActor in
                await coordinator.streamInsteadOfDownload()
                if metered { await coordinator.confirmMeteredStreaming() }
            }
            #expect(await eventually { env.held.arrived.withLock { $0 } })
            #expect(coordinator.phase == .starting)
            try await env.manager.deleteLocalItem(id: item.id)
            #expect(coordinator.phase == .starting)
            held.open()
            await start.value
            #expect(await untilLoaded(coordinator))
            #expect(coordinator.session?.playMethod == .directPlay)
            #expect(remote.resolved.withLock { $0.map(\.urls) } == [[env.remoteURL]])
            #expect(engine.state != .idle)
            coordinator.stop()
        }

        @Test(arguments: [false, true], [false, true])
        func aDeferredStreamChoiceSurvivesDeletionDuringPlainRetry(userPlay: Bool, confirm: Bool) async throws {
            let env = try await makeEnv()
            let item = try await download(env, wavBook())
            let key = env.fixture.key(wavBook())
            let (coordinator, engine, remote) = env.coordinator(preferringLocal: true)
            await coordinator.play(itemID: item.libraryItemId)
            #expect(await untilLoaded(coordinator))
            try removeOriginals(env, item)
            engine.onEvent?(
                .failed(
                    .playerFailed(
                        PlaybackFailure(kind: .tls, domain: "test", code: -1, description: "fatal"))))
            await coordinator.resume()
            #expect(coordinator.error == .downloadFilesMissing(key))
            env.policy.decision = .askUser(.cellular)
            await coordinator.streamInsteadOfDownload()
            #expect(coordinator.error == .streamingNeedsConfirmation(.cellular, key: key))
            #expect(coordinator.phase == .unloaded)
            #expect(remote.starts.withLock { $0.isEmpty })
            // Declining forgets the coordinator's route-change reason, not the service's choice.
            coordinator.declineMeteredStreaming()
            if !confirm { env.policy.decision = .allowed }
            let stopped = Mutex(false)
            _ = coordinator.addObserver { event in
                if case .sessionWillClose(let closing) = event, closing.reason == .stopped {
                    stopped.withLock { $0 = true }
                }
            }
            let held = StubGate()
            defer { held.open() }
            env.held.gate.withLock { $0 = held }
            let start = Task { @MainActor in
                if userPlay {
                    await coordinator.play(itemID: item.libraryItemId)
                } else {
                    await coordinator.resume()
                }
                if confirm { await coordinator.confirmMeteredStreaming() }
            }
            #expect(await eventually { env.held.arrived.withLock { $0 } })
            #expect(coordinator.phase == .starting)
            try await env.manager.deleteLocalItem(id: item.id)
            #expect(coordinator.phase == .starting)
            held.open()
            await start.value
            #expect(await untilLoaded(coordinator))
            #expect(coordinator.session?.playMethod == .directPlay)
            #expect(remote.resolved.withLock { $0.map(\.urls) } == [[env.remoteURL]])
            #expect(engine.state != .idle)
            #expect(!stopped.withLock { $0 })
            coordinator.stop()
        }

        @Test func aSetRevokedAfterSessionCreationFailsResolutionWithItsTypedKey() async throws {
            let env = try await makeEnv()
            let item = try await download(env, wavBook())
            let set = try await admit(env, item)
            let (_, _, spy) = env.coordinator()
            let session = try await spy.inner.startSession(itemID: item.libraryItemId, episodeID: nil)
            try set.revokeAndUnlink()
            await #expect(throws: LocalPlaybackError.audioSetUnavailable(set.key)) {
                try await spy.inner.resolveStream(for: session)
            }
            try await spy.inner.closeSession(id: session.id, report: nil)
        }

        @Test(arguments: [false, true])
        func aRequiredSetCannotBeRoutedToTheRemoteService(forceTranscode: Bool) async throws {
            let env = try await makeEnv()
            let item = try await download(env, wavBook())
            let set = try await admit(env, item)
            guard case .admitted(let binding) = env.manager.audioSetProvider.admittedSet(for: set.key) else {
                throw AudioSnapshotError.busy
            }
            let (_, _, remote) = env.coordinator(remote: true)
            let service = PreferringLocalSessionService(local: remote.inner, remote: remote)
            if !forceTranscode { service.streamInstead(set.key) }
            await #expect(throws: LocalPlaybackError.audioSetUnavailable(set.key)) {
                try await service.startSession(
                    itemID: item.libraryItemId, episodeID: nil, forceTranscode: forceTranscode,
                    audioSet: .required(binding))
            }
            #expect(remote.starts.withLock { $0.isEmpty })
        }

        // MARK: Which unlinks stop playback

        @Test(arguments: [false, true])
        func cancelOrPurgeOfARedownloadOfPlayingFilesStopsNothing(purge: Bool) async throws {
            let env = try await makeEnv()
            let book = wavBook()
            let item = try await download(env, book)
            let stopped = Mutex(0)
            let registration = env.gate.registerPlayer { _ in stopped.withLock { $0 += 1 } }
            let (coordinator, engine, _) = env.coordinator()
            await coordinator.play(itemID: item.libraryItemId)
            #expect(await untilLoaded(coordinator))
            let result = try await env.manager.enqueue(
                item: book, episodeID: nil, connectionID: env.fixture.connectionID, replacingExisting: true)
            guard case .started(let id) = result else { throw UnexpectedResult(result: result) }
            if purge {
                #expect(try await env.manager.purgeRecord(id: id))
            } else {
                #expect(try await env.manager.cancel(recordID: id))
            }
            // Every path the record planned is used by the playing item: nothing may be removed, so
            // nothing closes.
            #expect(stopped.withLock { $0 } == 0)
            #expect(coordinator.phase == .loaded)
            #expect(engine.state != .idle)
            withExtendedLifetime(registration) {}
        }

        @Test func sweepingACoverAndAnotherEpisodesOrphansLeavesTheEpisodePlaying() async throws {
            let env = try await makeEnv()
            let podcast = LibraryItemFixtures.podcast(episodes: [wavEpisode("ep_1", ino: "301")])
            let item = try await download(env, podcast, episodeID: "ep_1")
            let stopped = Mutex(0)
            let registration = env.gate.registerPlayer { _ in stopped.withLock { $0 += 1 } }
            let (coordinator, engine, _) = env.coordinator()
            await coordinator.play(itemID: item.libraryItemId, episodeID: "ep_1")
            #expect(await untilLoaded(coordinator))
            let orphans = ["cover-old.jpg", "episodes/ep_2/ep_2.wav"].map { item.relativeDirectory + "/" + $0 }
            for orphan in orphans {
                let url = try env.fixture.locations.fileURL(forRelativePath: orphan)
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("orphan".utf8).write(to: url)
            }
            let key = MediaKey(serverConnectionID: env.fixture.connectionID, libraryItemId: item.libraryItemId)
            let swept = try await env.manager.sweepItem(
                key, files: orphans, folders: [], protecting: [], changedBefore: .distantFuture)
            #expect(Set(swept.removedFiles) == Set(orphans))
            // The fence ran for those files and left this playback alone.
            #expect(stopped.withLock { $0 } == 1)
            #expect(coordinator.phase == .loaded)
            #expect(engine.state != .idle)
            withExtendedLifetime(registration) {}
        }

        @Test func sweepingTheActualPlayingFilesOfAnOrdinaryPlayerStopsItBeforeTheyAreUnlinked() async throws {
            let env = try await makeEnv()
            let item = try await download(env, wavBook())
            let (coordinator, engine, _) = env.coordinator()
            let paths = item.files.filter { $0.kind == .audio }.map(\.relativePath)
            let urls = try paths.map { try env.fixture.locations.fileURL(forRelativePath: $0) }
            let atStop = Mutex<[Bool]>([])
            _ = coordinator.addObserver { event in
                if case .sessionWillClose = event {
                    atStop.withLock { $0.append(urls.allSatisfy { FileManager.default.fileExists(atPath: $0.path) }) }
                }
            }
            await coordinator.play(itemID: item.libraryItemId)
            #expect(await untilLoaded(coordinator))
            // The item left the store while its player still reads the files (a redownload renamed
            // them): they are now orphans, and the sweep that unlinks them stops that player first.
            _ = try await env.fixture.localItems.deleteItemDiscardingCompletions(id: item.id)
            let key = MediaKey(serverConnectionID: env.fixture.connectionID, libraryItemId: item.libraryItemId)
            let swept = try await env.manager.sweepItem(
                key, files: paths, folders: [], protecting: [], changedBefore: .distantFuture)
            #expect(Set(swept.removedFiles) == Set(paths))
            #expect(atStop.withLock { $0 } == [true])
            #expect(engine.state == .idle)
            #expect(urls.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        }

        @Test func aStreamedLoadedOrStartingPlayIsNotStoppedByDeletingTheLocalCopy() async throws {
            let env = try await makeEnv()
            let item = try await download(env, wavBook())
            let (coordinator, engine, _) = env.coordinator(remote: true)
            await coordinator.play(itemID: item.libraryItemId)
            #expect(await untilLoaded(coordinator))
            try await env.manager.deleteLocalItem(id: item.id)
            #expect(coordinator.phase == .loaded)
            #expect(engine.state != .idle)
            // A start still before its session, in a coordinator with no local files, is not stopped.
            let second = try await download(env, wavBook(id: "li_next"))
            let (starting, startingEngine, _) = env.coordinator(remote: true)
            let held = StubGate()
            env.held.gate.withLock { $0 = held }
            let start = Task { @MainActor in await starting.play(itemID: second.libraryItemId) }
            #expect(await eventually { env.held.arrived.withLock { $0 } })
            #expect(starting.phase == .starting)
            try await env.manager.deleteLocalItem(id: second.id)
            #expect(starting.phase == .starting)
            #expect(startingEngine.state == .idle)
            held.open()
            await start.value
            #expect(await untilLoaded(starting))
            #expect(starting.session?.playMethod == .directPlay)
            #expect(startingEngine.state != .idle)
            coordinator.stop()
            starting.stop()
        }

        // MARK: Admission during an open closure

        @Test func aStartAdmittedWhileAClosureWasOpenCannotLoadAfterItFinished() async throws {
            let env = try await makeEnv()
            let item = try await download(env, wavBook())
            let key = MediaKey(serverConnectionID: env.fixture.connectionID, libraryItemId: item.libraryItemId)
            // A closure of the item is open and no stopper is run for it: nothing but the admission's
            // own validation can refuse the start below, and the files and item stay in place.
            let closure = env.gate.beginClosing(key)
            let (coordinator, engine, _) = env.coordinator()
            let held = StubGate()
            env.held.gate.withLock { $0 = held }
            let start = Task { @MainActor in await coordinator.play(itemID: item.libraryItemId) }
            #expect(await eventually { env.held.arrived.withLock { $0 } })
            closure.finish()
            #expect(env.gate.openClosures == 0)
            held.open()
            await start.value
            #expect(engine.state == .idle)
            #expect(coordinator.phase != .loaded)
            #expect(coordinator.error == .downloadFilesMissing(key))
        }

        private func wavEpisode(_ id: String, ino: String) -> PodcastEpisode {
            let base = LibraryItemFixtures.episode(id: id, ino: ino)
            let metadata = LibraryItemFixtures.fileMetadata(path: "/podcasts/The Show/\(id).wav", size: 100)
            return PodcastEpisode(
                id: id, libraryItemId: "li_pod", season: "1", episode: "2", title: "Episode \(id)",
                chapters: base.chapters,
                audioFile: AudioFile(ino: ino, metadata: metadata, duration: Self.trackSeconds, mimeType: "audio/wav"),
                audioTrack: AudioTrack(
                    index: nil, startOffset: 0, duration: Self.trackSeconds, title: "Episode \(id)",
                    contentUrl: "/api/items/li_pod/file/url-\(ino)", mimeType: "audio/wav", metadata: metadata),
                publishedAt: 1_690_000_000_000, duration: Self.trackSeconds, size: 100)
        }
    }

    extension LocalAudioSetAdmission {
        fileprivate var isNone: Bool {
            if case .none = self { return true }
            return false
        }
    }
#endif
