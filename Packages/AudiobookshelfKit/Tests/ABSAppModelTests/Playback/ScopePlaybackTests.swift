import ABSCore
import ABSData
import AVFoundation
import Darwin
import Foundation
import Observation
import SwiftData
import Testing

@testable import ABSAPI
@testable import ABSAppModel
@testable import ABSDownloads
@testable import ABSPlayback

/// An engine that loads at once, paused, and plays when asked.
@MainActor
@Observable
private final class InstantEngine: AudioEngineProtocol {
    var state: PlaybackState = .idle
    var currentTime: Double = 0
    var duration: Double { timeline?.duration ?? 0 }
    var currentTrackIndex: Int?
    var defaultRate: Float = 1
    var volume: Float = 1
    var isPlaybackRequested = false
    var wasPlaybackRequestedAtFailure = false
    var pendingSeekTarget: Double?
    var isAudioSessionActive = false
    var timeline: PlaybackTimeline?
    var onEvent: (@MainActor (AudioEngineEvent) -> Void)?

    func load(_ source: AudioEngineSource, at time: Double) async throws(AudioEngineError) {
        timeline = source.timeline
        currentTime = source.timeline.clamp(time)
        state = isPlaybackRequested ? .playing : .paused
        isAudioSessionActive = isPlaybackRequested
    }

    func play() {
        isPlaybackRequested = true
        isAudioSessionActive = timeline != nil
        if timeline != nil { state = .playing }
    }

    func pause() {
        isPlaybackRequested = false
        if timeline != nil { state = .paused }
    }

    func pauseForOutputLoss() { pause() }

    func stop() {
        isPlaybackRequested = false
        isAudioSessionActive = false
        timeline = nil
        state = .idle
    }

    func unload() { stop() }

    func seek(to time: Double) async -> SeekResult {
        currentTime = timeline?.clamp(time) ?? time
        return .completed
    }

    func setRate(_ rate: Float) { defaultRate = rate }
    func setVolume(_ volume: Float) { self.volume = volume }
}

/// A server with one two-track book per item, and no progress.
private struct BookServer: PlaybackSessionService, ProgressSyncService {
    let serverConnectionID: UUID

    func startSession(itemID: String, episodeID: String?, forceTranscode: Bool) async throws -> PlaybackSession {
        PlaybackSession(
            id: "s-\(itemID)", libraryItemId: itemID, episodeId: episodeID, mediaType: .book,
            displayTitle: "Title \(itemID)", duration: 3600, currentTime: 0,
            audioTracks: [
                AudioTrack(index: 1, startOffset: 0, duration: 1800, mimeType: "audio/mpeg"),
                AudioTrack(index: 2, startOffset: 1800, duration: 1800, mimeType: "audio/mpeg"),
            ])
    }

    func mediaProgress(itemID: String, episodeID: String?) async throws -> MediaProgress? { nil }

    func resolveStream(for session: PlaybackSession) async throws -> ResolvedStream {
        let tracks = session.audioTracks.map { track in
            PlayableTrack(
                url: URL(filePath: "/\(session.id)/\(track.index ?? 0)"), mimeType: track.mimeType,
                startOffset: track.startOffset ?? 0, duration: track.duration, authentication: .session)
        }
        return ResolvedStream(
            plan: StreamPlan(kind: .directPlay, transport: .urlAsset, tracks: tracks), urls: tracks.map(\.url))
    }

    func closeSession(id: String, report: PlaybackSyncReport?) async throws {}
    func refreshStreamAccess(replacing rejected: String?) async throws {}
    func fetchProgress(itemID: String, episodeID: String?) async throws -> MediaProgress? { nil }
    func syncSession(id: String, report: PlaybackSyncReport) async throws {}
    func updateProgress(itemID: String, episodeID: String?, _ update: MediaProgressUpdate) async throws {}
    func openSession(id: String) async throws -> PlaybackSession { throw URLError(.resourceUnavailable) }
    func listeningSessions(itemID: String, episodeID: String?) async throws -> ListeningSessionsPage {
        throw URLError(.resourceUnavailable)
    }
}

@MainActor
private final class Policy: StreamingPolicyChecking {
    var decision = NetworkDecision.allowed
    func streamingDecision() async -> NetworkDecision { decision }
    func currentStreamingDecision() -> NetworkDecision { decision }
}

@MainActor
private final class LastPlayed: LastPlayedStoring {
    var record: LastPlayedRecord?
    init(_ record: LastPlayedRecord?) { self.record = record }
    func load() -> LastPlayedRecord? { record }
    func save(_ record: LastPlayedRecord) { self.record = record }
    func clear() { record = nil }
}

@MainActor
private final class PrimaryRequests: NowPlayingHandle {
    var count = 0
    func invalidate() {}
    func claimSystemPrimary(while isStillWanted: @MainActor () -> Bool) async {
        if isStillWanted() { count += 1 }
    }
}

private struct Device: DeviceIdentifying {
    func deviceIdentifier() async -> String { "device" }
}

/// A participant building real scopes over fakes, with A's last-played item restored, and each
/// connection's queue saved in ``queueStore``.
@MainActor
private struct ScopeHarness {
    let lifecycle: SessionLifecycle
    let current = CurrentPlayback()
    let policy = Policy()
    let primary = PrimaryRequests()
    let queueStore: UserDefaultsPlaybackQueueStore
    let participant: PlaybackSessionParticipant
    /// Each scope's engine, in the order the scopes were made.
    let engines = Engines()

    final class Engines {
        var all: [InstantEngine] = []
    }

    init(sessions: (@MainActor (UUID) -> any PlaybackSessionService)? = nil) throws {
        let queueStore = UserDefaultsPlaybackQueueStore(
            defaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
        self.queueStore = queueStore
        let source = FakeAccountSource(log: CallLog())
        source.restoredPhase = .active(identityA, isOffline: false)
        lifecycle = SessionLifecycle(source: source, clock: ManualClock())
        let writer = LocalProgressStore(modelContainer: try DataStack(location: .inMemory).container)
        let settings = AppSettings(defaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
        settings.disableAutoRewind = true
        let policy = policy
        let primary = primary
        let engines = engines
        participant = PlaybackSessionParticipant(
            current: current, writer: writer, deviceIdentifiers: Device(),
            features: { _ in ServerFeatures(version: ServerVersion(2, 37, 2)) },
            requestSignOut: { _ in },
            makeScope: { request in
                let server = BookServer(serverConnectionID: request.connectionID)
                let engine = InstantEngine()
                engines.all.append(engine)
                let coordinator = PlaybackCoordinator(
                    engine: engine, sessions: sessions?(request.connectionID) ?? server, progressStore: writer,
                    settings: settings,
                    policy: policy,
                    lastPlayedStore: LastPlayed(
                        LastPlayedRecord(
                            serverConnectionID: request.connectionID, libraryItemID: "a", episodeID: nil,
                            position: 42, duration: 3600, timestamp: Date(timeIntervalSince1970: 1_800_000_000),
                            title: "Title a")))
                let syncer = ProgressSyncer(source: coordinator, service: server, store: writer)
                return PlaybackScope(
                    coordinator: coordinator, syncer: syncer, services: nil, nowPlaying: primary,
                    queue: PlaybackQueue(serverConnectionID: request.connectionID, store: queueStore))
            })
        lifecycle.register(participant, stage: .progressSource)
    }

    /// Starts A's session, with its last-played item restored and bound.
    func started() async throws {
        await lifecycle.start()
        try #require(await eventually { current.phase == .unloaded })
    }
}

/// The player's play button resumes through the scope, so a user resume (like a user play)
/// asks to become the system's primary Now Playing session.
@MainActor
@Suite struct ScopePlaybackTests {
    @Test func aUserResumeThroughCurrentPlaybackAsksToBecomePrimaryOnce() async throws {
        let harness = try ScopeHarness()
        try await harness.started()

        await harness.current.resume(rewindingBy: nil)

        #expect(harness.current.isPlaybackRequested)
        #expect(harness.primary.count == 1)
    }

    @Test func aRefusedResumeDoesNotAsk() async throws {
        let harness = try ScopeHarness()
        try await harness.started()
        harness.policy.decision = .denied(.cellular)

        await harness.current.resume(rewindingBy: nil)

        #expect(!harness.current.isPlaybackRequested)
        #expect(harness.current.error != nil)
        #expect(harness.primary.count == 0)
    }

    /// A view still holding the ended session's playback can't make it primary.
    @Test func aRetiredScopeDoesNotAsk() async throws {
        let harness = try ScopeHarness()
        try await harness.started()
        let ended = try #require(harness.current.current)

        try await harness.lifecycle.switchAccount(to: identityB.connectionID)
        await ended.resume(rewindingBy: nil)

        #expect(harness.primary.count == 0)
    }

    /// Everything but resume reads and drives the coordinator itself.
    @Test func everythingElseForwardsToTheCoordinator() async throws {
        let harness = try ScopeHarness()
        try await harness.started()
        let playback = try #require(harness.current.current as? ScopePlayback)

        await playback.resume(rewindingBy: nil)
        playback.pause()
        await playback.seek(to: 100)
        playback.setRate(1.5)

        let coordinator = playback.coordinator
        #expect(!coordinator.isPlaybackRequested)
        #expect(coordinator.currentTime == 100 && playback.currentTime == 100)
        #expect(coordinator.rate == 1.5 && playback.rate == 1.5)
        #expect(playback.mediaKey == coordinator.mediaKey && playback.session?.id == "s-a")
        #expect(harness.primary.count == 1)
    }

    #if os(macOS)
        /// Capture uses a real manager/store but never schedules a network download.
        private struct SnapshotDownloadEngine: DownloadEngineControlling {
            var updates: AsyncStream<DownloadUpdate> { AsyncStream { $0.finish() } }
            var progress: AsyncStream<DownloadProgress> { AsyncStream { $0.finish() } }
            func start(partIDs: [UUID]) async {}
            func stop(partIDs: [UUID], keepingResumeData: Bool) async {}
            func attachSurvivingTransfers() async -> Bool { false }
            func pause(recordID: UUID) async throws -> Bool { false }
            func resume(recordID: UUID) async throws -> Bool { false }
            func resume(recordID: UUID, unlessQuiescedSince generation: Int) async throws -> Bool { false }
            func quiesceGeneration() async -> Int { 0 }
            func hasQuiesced(connectionID: UUID, since generation: Int) async -> Bool { false }
        }
        private struct SnapshotCapacity: StorageCapacityProviding {
            func availableCapacity() async throws -> Int64 { .max }
        }

        @Test func currentPlaybackThroughScopeLinksAndObservesAGenuineCapturedSource() async throws {
            // Same temporary structural layout as the download snapshot fixtures, local to this
            // test target. Only the real capture/admit producer creates playback authority.
            let canonical = try #require(realpath(FileManager.default.temporaryDirectory.path, nil))
            defer { free(canonical) }
            let root = URL(filePath: String(cString: canonical), directoryHint: .isDirectory).appending(
                path: "scope-audio-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let data = root.appending(path: "Data")
            let library = data.appending(path: "Library")
            let support = library.appending(path: "Application Support")
            for directory in [root, data, library, support, library.appending(path: "Caches")] {
                try FileManager.default.createDirectory(
                    at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            }
            let locations = DownloadLocations(root: support)
            try locations.prepare()
            let generated = root.appending(path: "generated.wav")
            let audio = try AVAudioFile(
                forWriting: generated,
                settings: [
                    AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 8000.0,
                    AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
                ])
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 480_000))
            buffer.frameLength = buffer.frameCapacity
            for channel in UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList) {
                if let bytes = channel.mData { memset(bytes, 0, Int(channel.mDataByteSize)) }
            }
            try audio.write(from: buffer)
            audio.close()
            let size = try Data(contentsOf: generated).count
            let metadata = FileMetadata(filename: "one.wav", ext: ".wav", path: "/books/one.wav", size: size)
            let book = LibraryItem(
                id: "a", libraryId: "lib", mediaType: .book,
                media: .book(
                    Book(
                        id: "book-a", libraryItemId: "a", metadata: BookMetadata(title: "Generated"),
                        audioFiles: [
                            AudioFile(index: 1, ino: "one", metadata: metadata, duration: 60, mimeType: "audio/wav")
                        ],
                        tracks: [
                            AudioTrack(
                                index: 1, startOffset: 0, duration: 60,
                                contentUrl: "/api/items/a/file/one", mimeType: "audio/wav", metadata: metadata)
                        ])))
            let container = try DataStack(location: .inMemory).container
            container.mainContext.insert(
                ServerConnectionRecord(
                    id: identityA.connectionID, address: "https://abs.example.com", userId: identityA.userID,
                    username: "reader", authMethod: .local))
            try container.mainContext.save()
            let downloads = DownloadStore(modelContainer: container)
            let items = LocalItemStore(sharingWith: downloads)
            let progress = LocalProgressStore(modelContainer: container)
            var record = try DownloadPlanner(locations: locations).plan(
                item: book, episodeID: nil, connectionID: identityA.connectionID, existingCoverPath: nil)
            for index in record.parts.indices {
                record.parts[index].state = .completed
                record.parts[index].bytesWritten = record.parts[index].expectedBytes
            }
            let item = try await items.upsertFromDownload(record)
            let file = try #require(item.files.first)
            let destination = try locations.fileURL(forRelativePath: file.relativePath)
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: generated, to: destination)
            let manager = DownloadManager(
                store: downloads, localItems: items, engine: SnapshotDownloadEngine(),
                locations: locations, capacity: SnapshotCapacity())
            let storage = try AudioSnapshotStorage(
                locations: locations, fixture: .structuralFixture(dataDirectory: data), capacity: SnapshotCapacity())
            manager.audioSets.install(storage)
            let local = LocalPlaybackSessionService(
                serverConnectionID: identityA.connectionID, items: items, progress: progress,
                fileURL: { try locations.fileURL(forRelativePath: $0) }, audioSets: manager.audioSetProvider)
            let harness = try ScopeHarness(sessions: { connection in
                if connection == identityA.connectionID { return local }
                return BookServer(serverConnectionID: connection)
            })
            try await harness.started()
            defer { harness.current.stop(reason: .user) }
            let playback = try #require(harness.current.current as? ScopePlayback)
            let coordinator = playback.coordinator
            let key = try #require(coordinator.mediaKey)
            let set = try await storage.capture(
                using: manager, key: key,
                serverAddress: "https://abs.example.com", serverUserID: identityA.userID)
            try manager.audioSets.admit(set)
            guard case .admitted(let binding) = manager.audioSetProvider.admittedSet(for: set.key) else {
                throw AudioSnapshotError.busy
            }
            manager.audioSets.withdraw(set.key)
            try #require(!binding.isRevoked && binding.entries.count == 1)
            let unloadedGeneration = coordinator.startGeneration
            #expect(harness.current.loadedAudioSet == nil)
            #expect(await harness.current.linkAudioSet(binding) == false)
            #expect(coordinator.startGeneration == unloadedGeneration)
            await harness.current.resume(rewindingBy: nil)
            harness.current.pause()
            #expect(harness.current.loadedAudioSet == nil && coordinator.phase == .loaded)
            #expect(await harness.current.linkAudioSet(binding))
            #expect(coordinator.loadedAudioSet === binding)
            #expect(playback.loadedAudioSet === binding && harness.current.loadedAudioSet === binding)
            #expect(!harness.current.isPlaybackRequested && harness.current.currentTime == 42)
            try await harness.lifecycle.switchAccount(to: identityB.connectionID)
            try #require(!binding.isRevoked)
            let retiredGeneration = coordinator.startGeneration
            #expect(playback.loadedAudioSet == nil && harness.current.loadedAudioSet == nil)
            #expect(await playback.linkAudioSet(binding) == false)
            #expect(coordinator.startGeneration == retiredGeneration && harness.primary.count == 1)
            await harness.lifecycle.signOut()
        }
    #endif

    // MARK: Queue

    /// Each session publishes its own connection's queue, and none between sessions; a control
    /// kept from an ended session changes nothing, neither its own account's queue nor the next's.
    @Test func eachSessionHasItsOwnConnectionsQueue() async throws {
        let harness = try ScopeHarness()
        harness.queueStore.save(
            [QueueItem(libraryItemID: "b1", title: "B1")], serverConnectionID: identityB.connectionID)
        try await harness.started()
        let queueA = try #require(harness.participant.queue)
        #expect(queueA.serverConnectionID == identityA.connectionID)
        queueA.addToEnd(QueueItem(libraryItemID: "x", title: "X"))
        #expect(queueA.items.map(\.libraryItemID) == ["x"])

        try await harness.lifecycle.switchAccount(to: identityB.connectionID)
        let queueB = try #require(harness.participant.queue)
        queueA.playNext(QueueItem(libraryItemID: "y", title: "Y"))
        queueA.clear()

        #expect(queueB !== queueA)
        #expect(queueB.serverConnectionID == identityB.connectionID)
        #expect(queueB.items.map(\.libraryItemID) == ["b1"])
        #expect(queueA.items.map(\.libraryItemID) == ["x"])
        #expect(harness.queueStore.load(serverConnectionID: identityA.connectionID).map(\.libraryItemID) == ["x"])
        #expect(harness.queueStore.load(serverConnectionID: identityB.connectionID).map(\.libraryItemID) == ["b1"])

        await harness.lifecycle.signOut()
        #expect(harness.participant.queue == nil)
    }

    /// A retired scope refuses the edit, so an add through a control kept from it reports nothing
    /// queued, while the next session's control adds.
    @Test func anAddThroughARetiredScopeReportsNothingQueued() async throws {
        let harness = try ScopeHarness()
        try await harness.started()
        let ended = try #require(harness.participant.queue)

        try await harness.lifecycle.switchAccount(to: identityB.connectionID)
        let queueB = try #require(harness.participant.queue)

        #expect(!ended.add(QueueItem(libraryItemID: "x", title: "X"), at: .end))
        #expect(ended.items.isEmpty)
        #expect(queueB.add(QueueItem(libraryItemID: "y", title: "Y"), at: .end))
        #expect(queueB.items.map(\.libraryItemID) == ["y"])
    }

    /// Play Next and Add to Queue refuse the loaded media, which the advancer would skip: when it
    /// ends, the item queued after it plays and the queue is left empty, with no stale entry.
    @Test func theLoadedMediaIsntQueuedSoTheQueuedItemPlaysWhenItEnds() async throws {
        let harness = try ScopeHarness()
        try await harness.started()
        let queue = try #require(harness.participant.queue)
        await harness.current.resume(rewindingBy: nil)
        #expect(await eventually { harness.current.session?.libraryItemId == "a" })

        #expect(!queue.add(QueueItem(libraryItemID: "a", title: "A"), at: .next))
        #expect(queue.add(QueueItem(libraryItemID: "b", title: "B"), at: .end))
        #expect(!queue.add(QueueItem(libraryItemID: "a", title: "A"), at: .end))
        #expect(queue.items.map(\.libraryItemID) == ["b"])

        let engine = try #require(harness.engines.all.last)
        engine.onEvent?(.endOfMedia)

        // The queue drops "b" once its session starts, after it becomes the loaded media.
        #expect(await eventually { harness.current.mediaKey?.libraryItemId == "b" && queue.items.isEmpty })
        #expect(harness.current.session?.libraryItemId == "b")
    }
}
