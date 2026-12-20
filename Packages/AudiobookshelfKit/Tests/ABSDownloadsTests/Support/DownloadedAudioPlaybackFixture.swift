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
    /// Generated audio through the ordinary local-session/coordinator/real-engine path. Engine
    /// readiness is not evidence about waveform or recognition content. No user media is used.
    @MainActor struct DownloadedAudioPlaybackFixture {
        static let trackSeconds = 3.0

        @MainActor final class Settings: PlaybackSettingsProviding {
            var playbackRate = 1.0
            var disableAutoRewind = true
            var enableMp3IndexSeeking = false
            var streamingUsingCellular = CellularPolicy.always
        }

        @MainActor final class Policy: StreamingPolicyChecking {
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

        /// The remote route resolves its own generated file outside Downloads, independently of
        /// the local builder, store and original files. This is not a network transport test.
        final class Spy: PlaybackSessionService {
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
                    itemID: itemID, episodeID: episodeID, forceTranscode: forceTranscode, audioSet: .current,
                    allowStreamingFallback: true)
            }

            func startSession(
                itemID: String, episodeID: String?, forceTranscode: Bool, audioSet: LocalAudioSetIntent,
                allowStreamingFallback: Bool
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
                    itemID: itemID, episodeID: episodeID, forceTranscode: forceTranscode, audioSet: audioSet,
                    allowStreamingFallback: allowStreamingFallback)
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

        @MainActor final class LastPlayed: LastPlayedStoring {
            var record: LastPlayedRecord?
            func load() -> LastPlayedRecord? { record }
            func save(_ record: LastPlayedRecord) { self.record = record }
            func clear() { record = nil }
        }

        /// Holds the next progress capture before the start looks up its session's files.
        final class HeldProgress: LocalProgressReading {
            let store: LocalProgressStore
            let gate = Mutex<StubGate?>(nil)
            let arrived = Mutex(false)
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

        typealias ServiceFactory = @MainActor (ManagerFixture, LocalProgressStore) -> LocalPlaybackSessionService
        typealias CoordinatorFactory =
            @MainActor (
                AudioEngine, any PlaybackSessionService, HeldProgress, Policy,
                @escaping @Sendable (Duration) async -> Void
            ) -> PlaybackCoordinator

        let fixture: ManagerFixture
        let manager: DownloadManager
        let progress: LocalProgressStore
        let held: HeldProgress
        let remoteURL: URL
        let policy = Policy()
        private let serviceFactory: ServiceFactory
        private let coordinatorFactory: CoordinatorFactory

        init(
            fixture: ManagerFixture, manager: DownloadManager,
            serviceFactory: @escaping ServiceFactory = { fixture, progress in
                LocalPlaybackSessionService(
                    serverConnectionID: fixture.connectionID, items: fixture.localItems, progress: progress,
                    fileURL: { try fixture.locations.fileURL(forRelativePath: $0) })
            },
            coordinatorFactory: @escaping CoordinatorFactory = { engine, sessions, held, policy, recoveryWait in
                PlaybackCoordinator(
                    engine: engine, sessions: sessions, progressStore: held, settings: Settings(), policy: policy,
                    lastPlayedStore: LastPlayed(), recoveryWait: recoveryWait)
            }
        ) throws {
            self.fixture = fixture
            self.manager = manager
            let progress = LocalProgressStore(modelContainer: fixture.container)
            self.progress = progress
            held = HeldProgress(progress)
            self.serviceFactory = serviceFactory
            self.coordinatorFactory = coordinatorFactory
            remoteURL = fixture.locations.downloadsRoot.deletingLastPathComponent().appending(path: "remote.wav")
            try fixture.locations.prepare()
            try Self.writeWAV(to: remoteURL)
        }

        static func make() async throws -> Self {
            let fixture = try await makeManagerFixture()
            return try Self(fixture: fixture, manager: fixture.makeManager())
        }

        /// Canonicalize only a fresh, empty, owned temporary directory, pinning its inode before
        /// transferring cleanup to ManagerFixture. Do not relax DownloadLocations' path checks.
        static func makeManagerFixture(snapshotLayout: Bool = false) async throws -> ManagerFixture {
            let original = FileManager.default.temporaryDirectory.appending(
                path: "downloaded-audio-" + UUID().uuidString)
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
            else { throw CocoaError(.fileReadNoPermission) }
            defer { free(path) }
            let canonical = URL(filePath: String(cString: path), directoryHint: .isDirectory)
            var pinned = stat()
            guard lstat(canonical.path, &pinned) == 0, pinned.st_dev == owned.st_dev, pinned.st_ino == owned.st_ino,
                try FileManager.default.contentsOfDirectory(atPath: canonical.path).isEmpty
            else { throw CocoaError(.fileReadNoPermission) }
            let layout: AudioSnapshotFixtureLayout?
            if snapshotLayout { layout = try AudioSnapshotFixtureLayout(container: canonical) }
            else { layout = nil }
            let fixture = try await ManagerFixture(root: layout?.support ?? canonical, snapshotLayout: layout)
            transferred = true
            return fixture
        }

        func coordinator(
            remote: Bool = false, preferringLocal: Bool = false,
            recoveryWait: @escaping @Sendable (Duration) async -> Void = { _ in }
        ) -> (PlaybackCoordinator, AudioEngine, Spy) {
            let engine = AudioEngine()
            engine.setVolume(0)
            let service = serviceFactory(fixture, progress)
            let spy = Spy(service, remoteURL: remote || preferringLocal ? remoteURL : nil)
            let sessions: any PlaybackSessionService
            if preferringLocal {
                sessions = PreferringLocalSessionService(local: service, remote: spy)
            } else {
                sessions = spy
            }
            return (coordinatorFactory(engine, sessions, held, policy, recoveryWait), engine, spy)
        }

        static func wavBook(id: String = "li_book", tracks: Int = 3) -> LibraryItem {
            LibraryItemFixtures.book(
                id: id,
                files: (0..<tracks).map {
                    LibraryItemFixtures.BookFile(
                        ino: "\(id)-\($0)", path: "/books/\(id)/0\($0).wav", size: 100, title: "Part \($0)",
                        duration: trackSeconds, trackMimeType: "audio/wav", fileMimeType: "audio/wav")
                })
        }

        /// Stores unchanged fixture metadata and writes WAV bytes at its exact planned audio paths,
        /// including .mp3 paths: AVPlayer must sniff the bytes rather than rely on the suffix.
        @discardableResult
        func download(_ item: LibraryItem, episodeID: String? = nil) async throws -> LocalLibraryItemDTO {
            let stored = try await fixture.storeDownloaded(item, episodeID: episodeID)
            for file in stored.files where file.kind == .audio && file.episodeId == episodeID {
                let url = try fixture.locations.fileURL(forRelativePath: file.relativePath)
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Self.writeWAV(to: url)
            }
            return stored
        }

        static func writeWAV(to url: URL) throws {
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 8000.0, AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
            ]
            // AVAudioFile chooses its output container from the suffix. Encode as WAV first,
            // then copy those bytes to the unchanged planned path (which may end in .mp3).
            let generated = url.deletingLastPathComponent().appending(path: "generated-\(UUID().uuidString).wav")
            defer { try? FileManager.default.removeItem(at: generated) }
            let file = try AVAudioFile(forWriting: generated, settings: settings)
            let frames = AVAudioFrameCount(trackSeconds * 8000)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames))
            buffer.frameLength = frames
            for channel in UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList) {
                if let data = channel.mData { memset(data, 0, Int(channel.mDataByteSize)) }
            }
            try file.write(from: buffer)
            file.close()
            try Data(contentsOf: generated).write(to: url)
        }

        func untilLoaded(_ coordinator: PlaybackCoordinator) async -> Bool {
            await eventually { coordinator.phase == .loaded }
        }

        func eventually(timeout: Duration = .seconds(30), _ condition: () -> Bool) async -> Bool {
            let deadline = ContinuousClock.now + timeout
            while !condition() {
                if ContinuousClock.now > deadline { return false }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return true
        }

        func removeOriginals(_ item: LocalLibraryItemDTO) throws {
            for file in item.files where file.kind == .audio {
                try FileManager.default.removeItem(
                    at: fixture.locations.fileURL(forRelativePath: file.relativePath))
            }
        }

        /// Base has no deletion fence: callers explicitly stop before asking its manager to unlink.
        func loadLocalAndStop(_ item: LocalLibraryItemDTO, episodeID: String? = nil) async throws {
            let (coordinator, engine, _) = self.coordinator()
            defer { coordinator.stop() }
            await coordinator.play(itemID: item.libraryItemId, episodeID: episodeID)
            try #require(await untilLoaded(coordinator))
            #expect(coordinator.session?.playMethod == .local)
            #expect(engine.state != .idle)
            coordinator.stop()
            #expect(engine.state == .idle)
        }
    }
#endif
