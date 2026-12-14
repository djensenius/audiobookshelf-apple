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

        @MainActor private final class Policy: StreamingPolicyChecking {
            func streamingDecision() async -> NetworkDecision { .allowed }
            func currentStreamingDecision() -> NetworkDecision { .allowed }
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

            func coordinator() -> (PlaybackCoordinator, AudioEngine, LocalPlaybackSessionService) {
                let engine = AudioEngine()
                let fixture = fixture
                let service = LocalPlaybackSessionService(
                    serverConnectionID: fixture.connectionID, items: fixture.localItems, progress: progress,
                    fileURL: { try fixture.locations.fileURL(forRelativePath: $0) },
                    audioSets: manager.audioSetProvider)
                let coordinator = PlaybackCoordinator(
                    engine: engine, sessions: service, progressStore: held, settings: Settings(), policy: Policy(),
                    lastPlayedStore: LastPlayed(), localAudioGate: gate)
                return (coordinator, engine, service)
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
            return Env(
                fixture: fixture, gate: gate, manager: manager, storage: storage, progress: progress,
                held: HeldProgress(progress))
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
            #expect(env.manager.audioSets.admittedSet(for: coordinator.mediaKey!) == nil)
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
            let (coordinator, engine, service) = env.coordinator()
            await coordinator.play(itemID: item.libraryItemId)
            #expect(await untilLoaded(coordinator))
            let session = try #require(coordinator.session)
            #expect(coordinator.timeline?.tracks.map(\.sourceIndex) == [0, 1, 2])
            // The session closing and the reader's mapping withdrawing do not stop audio or release the set.
            try await service.closeSession(id: session.id, report: nil)
            env.manager.audioSets.withdraw(key)
            #expect(env.manager.audioSets.admittedSet(for: key) == nil)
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
            let order = Mutex<[String]>([])
            _ = coordinator.addObserver { event in
                if case .sessionWillClose = event { order.withLock { $0.append("stopped") } }
            }
            await coordinator.play(itemID: item.libraryItemId)
            #expect(await untilLoaded(coordinator))
            // An uncooperative reader that never lets go of its binding.
            let reader = try #require(env.manager.audioSetProvider.admittedSet(for: set.key))
            #expect(urls.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
            order.withLock { $0.append("deleting") }
            try await env.manager.deleteLocalItem(id: item.id)
            #expect(Array(order.withLock { $0 }.prefix(2)) == ["deleting", "stopped"])
            #expect(engine.state == .idle)
            #expect(coordinator.phase == .unloaded)
            #expect(reader.isRevoked)
            #expect(urls.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
            #expect(env.manager.audioSetProvider.admittedSet(for: set.key) == nil)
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

        @Test func aStartHeldAfterItsFilesWereResolvedCannotLoadThemAfterTheDeletion() async throws {
            let env = try await makeEnv()
            let item = try await download(env, wavBook())
            let (coordinator, engine, _) = env.coordinator()
            let gate = StubGate()
            env.held.sessionGate.withLock { $0 = gate }
            let start = Task { @MainActor in await coordinator.play(itemID: item.libraryItemId) }
            #expect(await eventually { env.held.sessionArrived.withLock { $0 } })
            #expect(coordinator.session != nil)
            try await env.manager.deleteLocalItem(id: item.id)
            gate.open()
            await start.value
            // The engine never took the resolved URLs of the deleted files (a load would have failed).
            #expect(engine.state == .idle)
            #expect(coordinator.phase != .loaded)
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
            #expect(env.manager.audioSets.admittedSet(for: key) == nil)
            try await env.storage.retryCleanup()
            let namespace = env.fixture.locations.downloadsRoot.deletingLastPathComponent().appending(
                path: "AudioSourceSets")
            let remaining = try FileManager.default.contentsOfDirectory(atPath: namespace.path)
            #expect(remaining.filter { $0 != ".owner" }.isEmpty)
        }

        @Test func cancellingARecordClosesItsMediaThroughTheGateWithoutTouchingOtherMedia() async throws {
            let env = try await makeEnv()
            let stopped = Mutex<[MediaKey]>([])
            let registration = env.gate.registerPlayer { key in stopped.withLock { $0.append(key) } }
            let result = try await env.manager.enqueue(
                item: LibraryItemFixtures.podcast(), episodeID: "ep_1", connectionID: env.fixture.connectionID)
            guard case .started(let id) = result else { throw UnexpectedResult(result: result) }
            #expect(try await env.manager.cancel(recordID: id))
            #expect(stopped.withLock { $0 } == [env.fixture.key(LibraryItemFixtures.podcast(), episodeID: "ep_1")])
            withExtendedLifetime(registration) {}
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
#endif
