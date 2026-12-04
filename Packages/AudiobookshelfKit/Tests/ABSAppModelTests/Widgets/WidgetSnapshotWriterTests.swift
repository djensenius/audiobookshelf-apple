import ABSCore
import CoreGraphics
import Foundation
import ImageIO
import Observation
import Synchronization
import Testing
import UniformTypeIdentifiers

@testable import ABSAppModel

private struct WidgetTestCovers: DownloadedCoverLookup {
    let file: URL
    func downloadedCover(for key: ImageKey) async -> DownloadedCover? {
        DownloadedCover(fileURL: file, updatedAt: Int.max)
    }
}

/// A switchable offline cover source for retry tests (#729).
private final class SwitchableWidgetCovers: DownloadedCoverLookup, Sendable {
    private let state = Mutex((available: false, requests: 0))
    let file: URL

    init(file: URL) { self.file = file }
    var requests: Int { state.withLock { $0.requests } }
    func makeAvailable() { state.withLock { $0.available = true } }
    func makeUnavailable() { state.withLock { $0.available = false } }
    func downloadedCover(for key: ImageKey) async -> DownloadedCover? {
        state.withLock {
            $0.requests += 1
            return $0.available ? DownloadedCover(fileURL: file, updatedAt: Int.max) : nil
        }
    }
}

@MainActor
private final class FakeReloader: WidgetTimelineReloading {
    private(set) var kinds: [String] = []
    var onReload: (() -> Void)?

    func reloadTimelines(ofKind kind: String) {
        kinds.append(kind)
        onReload?()
    }
}

/// A clock the test moves by hand.
@MainActor
private final class FakeClock {
    var now = Date(timeIntervalSince1970: 1_000_000)

    func advance(by seconds: TimeInterval) {
        now += seconds
    }
}

@MainActor
@Observable
private final class FakeConnections {
    var saved: Set<UUID> = []
}

@MainActor
@Observable
private final class FakeGate {
    var gate = AuthGate.launching
}

/// ``SessionLifecycle/signedOutSwitches`` and the connection the last of them tried.
@MainActor
@Observable
private final class FakeRejectedSwitches {
    var count = 0
    var connectionID: UUID?
}

/// The writer's trailing-write timer: it waits until the test wakes it, or it's cancelled.
@MainActor
private final class FakeSleeper {
    private(set) var waits: [TimeInterval] = []
    private var sleepers: [UUID: CheckedContinuation<Void, any Error>] = [:]
    var sleeping: Int { sleepers.count }

    func sleep(_ seconds: TimeInterval) async throws {
        let id = UUID()
        waits.append(seconds)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { sleepers[id] = $0 }
        } onCancel: {
            Task { @MainActor in self.sleepers.removeValue(forKey: id)?.resume(throwing: CancellationError()) }
        }
    }

    func wake() {
        let woken = sleepers
        sleepers = [:]
        for sleeper in woken.values { sleeper.resume() }
    }
}

private let serverA = UUID(uuidString: "0A0A0A0A-0000-4000-8000-000000000001")!
private let serverB = UUID(uuidString: "0B0B0B0B-0000-4000-8000-000000000002")!

private func snapshot(
    server: UUID = serverA, item: String = "li_1", at time: Double = 10, playing: Bool = true,
    chapter: String? = "One"
) -> WidgetSnapshot {
    WidgetSnapshot(
        serverID: server, itemID: item, title: "Dune", author: "Frank Herbert", chapterTitle: chapter,
        currentTime: time, duration: 400, isPlaying: playing,
        cover: CoverLocator(
            ImageKey(serverID: server, kind: .itemCover, entityID: item, updatedAt: 7, bucket: .small)))
}

private func context(_ server: UUID) -> SessionContext {
    SessionContext(
        identity: SessionIdentity(connectionID: server, userID: "u1"), client: nil, isOffline: false, sessionID: 1)
}

@MainActor
@Suite struct WidgetSnapshotWriterTests {
    private let directory: URL
    private let file: URL
    private let reloader = FakeReloader()
    private let clock = FakeClock()
    private let sleeper = FakeSleeper()

    init() throws {
        directory = FileManager.default.temporaryDirectory.appending(path: "WidgetSnapshotWriterTests-\(UUID())")
        file = directory.appending(path: "Widgets/continue-listening.json")
    }

    private func writer(server: UUID? = serverA) async -> WidgetSnapshotWriter {
        let clock = self.clock
        let sleeper = self.sleeper
        let writer = WidgetSnapshotWriter(
            fileURL: file, reloader: reloader, now: { clock.now }, sleep: { try await sleeper.sleep($0) })
        if let server { await writer.sessionDidStart(context(server)) }
        return writer
    }

    private var onDisk: WidgetSnapshot? { WidgetSnapshot.read(from: file) }

    /// Simulates an unwritable destination while preserving the published bytes for restoration.
    private func blockWrites() throws -> URL {
        let saved = directory.appending(path: "saved.json")
        try FileManager.default.moveItem(at: file, to: saved)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        return saved
    }

    private func restoreWrites(from saved: URL) throws {
        try FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: saved, to: file)
    }

    // MARK: Encoding

    @Test func writesTheSnapshotWithoutTokensAndReloadsTheWidget() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = await writer()

        writer.update(snapshot())

        #expect(onDisk == snapshot())
        #expect(reloader.kinds == [WidgetSnapshot.continueListeningKind])
        let json = try #require(
            try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        #expect(
            Set(json.keys) == [
                "serverID", "itemID", "title", "author", "chapterTitle", "currentTime", "duration", "isPlaying",
                "cover",
            ])
        let text = try String(contentsOf: file, encoding: .utf8).lowercased()
        #expect(!text.contains("token"))
    }

    @Test func aSignedExternalCoverURLIsNotWritten() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = await writer()
        let key = ImageKey(
            serverID: serverA, kind: .itemCover, entityID: "li_1", updatedAt: 7, bucket: .small,
            externalURL: URL(string: "https://covers.example/image.jpg?token=secret"))
        var signed = snapshot()
        signed.cover = CoverLocator(key)

        writer.update(signed)

        let text = try String(contentsOf: file, encoding: .utf8).lowercased()
        for leak in ["token", "secret", "covers.example", "image.jpg", "http"] {
            #expect(!text.contains(leak), "\(leak)")
        }
        #expect(onDisk?.cover == CoverLocator(key))
        // The digest still tells it from the server route's cover of the same item.
        var route = key
        route.externalURL = nil
        #expect(onDisk?.cover != CoverLocator(route))
    }

    /// On macOS the container URL comes back without the entitlement, so only an available App
    /// Group gives the snapshot a file.
    @Test func theSnapshotFileNeedsAnAvailableAppGroup() {
        let group = AppSettings.appGroupIdentifier
        #expect(WidgetSnapshot.defaultFileURL(appGroup: group, isAppGroupAvailable: { _ in false }) == nil)
        #expect(
            WidgetSnapshot.defaultFileURL(appGroup: group, isAppGroupAvailable: { $0 == group })
                == FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)?
                .appending(path: "Library/Application Support/Widgets/continue-listening.json"))
    }

    /// The play/pause control shows the snapshot's play flag, and paused without a snapshot.
    @Test func thePlayPauseControlShowsTheSnapshotsPlayFlag() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(!WidgetSnapshot.isPlaying(at: nil))
        #expect(!WidgetSnapshot.isPlaying(at: file))

        try snapshot(playing: true).write(to: file)
        #expect(WidgetSnapshot.isPlaying(at: file))
        try snapshot(playing: false).write(to: file)
        #expect(!WidgetSnapshot.isPlaying(at: file))

        try Data("not a snapshot".utf8).write(to: file)
        #expect(!WidgetSnapshot.isPlaying(at: file))
    }

    @Test func deepLinkOpensTheItemOnItsServer() throws {
        var podcast = snapshot(item: "li/1+a&b%")
        podcast.episodeID = "ep 1+2"
        let url = try #require(podcast.deepLinkURL)

        #expect(
            DeepLink(url: url) == DeepLink(.item(id: "li/1+a&b%", episodeID: "ep 1+2"), serverID: serverA.uuidString))
        #expect(
            DeepLink(url: try #require(snapshot().deepLinkURL))
                == DeepLink(.item(id: "li_1", episodeID: nil), serverID: serverA.uuidString))
    }

    // MARK: Throttling

    @Test func failedPausedPublicationRetriesAndKeepsThePublishedSnapshot() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = await writer()
        let old = snapshot(playing: false)
        let next = snapshot(item: "li_2", playing: false)
        writer.update(old)
        let saved = try blockWrites()
        writer.update(next)
        #expect(WidgetSnapshot.read(from: saved) == old)
        #expect(reloader.kinds.count == 1)
        #expect(await eventually { sleeper.sleeping == 1 })
        try restoreWrites(from: saved)
        sleeper.wake()
        #expect(await eventually { onDisk == next })
        #expect(reloader.kinds.count == 2)
    }

    @Test func failedTransitionSupersedesAnOlderPendingPositionAndKeepsTheLatestPosition() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = await writer()
        writer.update(snapshot(playing: false))
        writer.update(snapshot(at: 20, playing: false))
        #expect(await eventually { sleeper.sleeping == 1 })
        let saved = try blockWrites()
        writer.update(snapshot(item: "li_2", at: 30, playing: false))
        writer.update(snapshot(item: "li_2", at: 40, playing: false))
        #expect(await eventually { sleeper.waits.count == 2 && sleeper.sleeping == 1 })
        try restoreWrites(from: saved)
        sleeper.wake()
        #expect(await eventually { onDisk == snapshot(item: "li_2", at: 40, playing: false) })
        await writer.flush()
        #expect(onDisk == snapshot(item: "li_2", at: 40, playing: false))
        #expect(reloader.kinds.count == 2)
    }

    @Test func newerItemSupersedesFailedPublication() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = await writer()
        writer.update(snapshot(playing: false))
        let saved = try blockWrites()
        writer.update(snapshot(item: "li_2", playing: false))
        #expect(await eventually { sleeper.sleeping == 1 })
        writer.update(snapshot(item: "li_3", playing: false))
        try restoreWrites(from: saved)
        sleeper.wake()
        #expect(await eventually { onDisk == snapshot(item: "li_3", playing: false) })
        #expect(reloader.kinds.count == 2)
    }

    @Test(arguments: [false, true])
    func clearingOrStoppingCancelsPublicationRecovery(clear: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = await writer()
        let old = snapshot(playing: false)
        writer.update(old)
        let saved = try blockWrites()
        writer.update(snapshot(item: "li_2", playing: false))
        #expect(await eventually { sleeper.sleeping == 1 })
        try restoreWrites(from: saved)
        if clear {
            writer.clear()
        } else {
            await writer.sessionWillEnd(.switch)
        }
        #expect(await eventually { sleeper.sleeping == 0 })
        sleeper.wake()
        await writer.flush()
        for _ in 0..<100 { await Task.yield() }
        #expect(onDisk == (clear ? nil : old))
    }

    @Test func publicationRecoveryStopsAfterBoundedBackoff() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = await writer()
        writer.update(snapshot(playing: false))
        let saved = try blockWrites()
        writer.update(snapshot(item: "li_2", playing: false))
        for count in 1...5 {
            #expect(await eventually { sleeper.waits.count == count && sleeper.sleeping == 1 })
            sleeper.wake()
        }
        #expect(await eventually { sleeper.sleeping == 0 })
        #expect(sleeper.waits == [30, 60, 120, 240, 300])
        for _ in 0..<100 { await Task.yield() }
        try restoreWrites(from: saved)
        writer.update(snapshot(item: "li_2", playing: false))
        #expect(onDisk == snapshot(item: "li_2", playing: false))
    }

    @Test func positionTicksWaitForTheMinimumInterval() async {
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = await writer()
        writer.update(snapshot(at: 10))

        clock.advance(by: 299)
        writer.update(snapshot(at: 309))
        #expect(onDisk?.currentTime == 10)
        #expect(reloader.kinds.count == 1)

        clock.advance(by: 1)
        writer.update(snapshot(at: 310))
        #expect(onDisk?.currentTime == 310)
        #expect(reloader.kinds.count == 2)
    }

    @Test func aThrottledPositionIsWrittenOnceTheIntervalPasses() async {
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = await writer()
        writer.update(snapshot(at: 10))
        clock.advance(by: 1)
        writer.update(snapshot(at: 11, playing: false))

        // A seek while paused: nothing follows it, so it's written when the interval passes.
        clock.advance(by: 5)
        writer.update(snapshot(at: 200, playing: false))
        #expect(onDisk?.currentTime == 11)
        #expect(await eventually { sleeper.sleeping == 1 })
        #expect(sleeper.waits == [295])

        clock.advance(by: 295)
        sleeper.wake()
        #expect(await eventually { onDisk?.currentTime == 200 })
        #expect(reloader.kinds.count == 3)
    }

    @Test func aThrottledPositionIsDroppedWhenSupersededOrCleared() async {
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = await writer()
        writer.update(snapshot(at: 10, playing: false))

        // Seeking back to the written position cancels the pending one.
        clock.advance(by: 5)
        writer.update(snapshot(at: 200, playing: false))
        #expect(await eventually { sleeper.sleeping == 1 })
        writer.update(snapshot(at: 10, playing: false))
        #expect(await eventually { sleeper.sleeping == 0 })
        #expect(onDisk?.currentTime == 10)

        // Signing out cancels it too, so it can't bring the snapshot back.
        writer.update(snapshot(at: 300, playing: false))
        #expect(await eventually { sleeper.sleeping == 1 })
        await writer.sessionWillEnd(.signOut)
        #expect(await eventually { sleeper.sleeping == 0 })
        #expect(onDisk == nil)
        #expect(reloader.kinds.count == 2)
    }

    @Test func aFlushWritesTheThrottledPositionAtOnce() async {
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = await writer()
        writer.update(snapshot(at: 10, playing: false))
        clock.advance(by: 5)
        writer.update(snapshot(at: 200, playing: false))
        #expect(await eventually { sleeper.sleeping == 1 })

        // Backgrounding flushes before the app can be suspended.
        await writer.flush()
        #expect(onDisk?.currentTime == 200)
        #expect(reloader.kinds.count == 2)
        #expect(await eventually { sleeper.sleeping == 0 })

        // The cancelled timer and a second flush write nothing more.
        clock.advance(by: 295)
        sleeper.wake()
        await writer.flush()
        for _ in 0..<100 { await Task.yield() }
        #expect(reloader.kinds.count == 2)
        // Nor does one after the session ends.
        writer.update(snapshot(at: 250, playing: false))
        await writer.sessionWillEnd(.switch)
        await writer.flush()
        #expect(onDisk?.currentTime == 200)
        #expect(reloader.kinds.count == 2)
    }

    @Test func playPauseChapterAndItemChangesWriteAtOnce() async {
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = await writer()
        writer.update(snapshot(at: 10))

        clock.advance(by: 1)
        writer.update(snapshot(at: 11, playing: false))
        #expect(onDisk == snapshot(at: 11, playing: false))
        writer.update(snapshot(at: 12, playing: false, chapter: "Two"))
        #expect(onDisk == snapshot(at: 12, playing: false, chapter: "Two"))
        writer.update(snapshot(item: "li_2", at: 13, playing: false, chapter: "Two"))
        #expect(onDisk?.itemID == "li_2")
        #expect(reloader.kinds.count == 4)
    }

    @Test func anUnchangedSnapshotOrNoItemWritesNothing() async {
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = await writer()
        writer.update(snapshot())

        clock.advance(by: 1_000)
        writer.update(snapshot())
        writer.update(nil)

        #expect(onDisk == snapshot())
        #expect(reloader.kinds.count == 1)
    }

    // MARK: Clearing

    @Test(arguments: [SessionEndReason.signOut, .removed, .expired])
    func signingOutClearsTheSnapshot(reason: SessionEndReason) async {
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = await writer()
        writer.update(snapshot())

        await writer.sessionWillEnd(reason)

        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(reloader.kinds.count == 2)
        // A late tick from the ended session doesn't bring it back.
        clock.advance(by: 1_000)
        writer.update(snapshot(at: 20, playing: false))
        #expect(onDisk == nil)
    }

    @Test func switchingAccountsKeepsTheSnapshot() async {
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = await writer()
        writer.update(snapshot())

        await writer.sessionWillEnd(.switch)
        await writer.sessionDidStart(context(serverB))

        #expect(onDisk == snapshot())
        #expect(reloader.kinds.count == 1)
    }

    @Test func snapshotsForAnotherConnectionThanTheSessionsAreIgnored() async {
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = await writer(server: serverB)

        writer.update(snapshot(server: serverA))

        #expect(onDisk == nil)
        #expect(reloader.kinds.isEmpty)
    }

    @Test func removingTheSnapshotsConnectionClearsIt() async {
        defer { try? FileManager.default.removeItem(at: directory) }
        let connections = FakeConnections()
        let writer = await writer()
        writer.update(snapshot())
        await writer.sessionWillEnd(.switch)
        await writer.sessionDidStart(context(serverB))
        writer.followRemovals { connections.saved }

        // The list loading (empty until then, at launch) and another connection's removal keep it.
        for _ in 0..<100 { await Task.yield() }
        #expect(onDisk == snapshot())
        connections.saved = [serverA, serverB]
        for _ in 0..<100 { await Task.yield() }
        connections.saved = [serverA]
        for _ in 0..<100 { await Task.yield() }
        #expect(onDisk == snapshot())

        connections.saved = []
        #expect(await eventually { reloader.kinds.count == 2 })
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func aRestoreThatEndsSignedOutAtLaunchClearsTheSnapshot() async {
        defer { try? FileManager.default.removeItem(at: directory) }
        await writer().update(snapshot())
        let launch = FakeGate()
        let relaunched = await writer(server: nil)
        relaunched.followLaunch { launch.gate }

        launch.gate = .connect

        #expect(await eventually { reloader.kinds.count == 2 })
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    /// A → B → A, and A's saved session is rejected: B's session ended with `.switch` and no A
    /// session starts, so only the rejected switch can clear A's snapshot.
    @Test func aRejectedSwitchBackToTheSnapshotsConnectionClearsIt() async {
        defer { try? FileManager.default.removeItem(at: directory) }
        let rejected = FakeRejectedSwitches()
        let writer = await writer()
        writer.followRejectedSwitches { (rejected.count, rejected.connectionID) }
        writer.update(snapshot())
        await writer.sessionWillEnd(.switch)
        await writer.sessionDidStart(context(serverB))
        await writer.sessionWillEnd(.switch)

        // A rejected switch to another connection keeps it.
        rejected.connectionID = serverB
        rejected.count = 1
        for _ in 0..<100 { await Task.yield() }
        #expect(onDisk == snapshot())

        rejected.connectionID = serverA
        rejected.count = 2

        #expect(await eventually { reloader.kinds.count == 2 })
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    /// A → B, then A's credentials expire (say, during an A download): A stays saved, signed out,
    /// so its snapshot is cleared rather than kept until A is removed (#480).
    @Test func anInactiveAccountsExpiryClearsItsSnapshot() async {
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = await writer()
        writer.update(snapshot())
        await writer.sessionWillEnd(.switch)
        await writer.sessionDidStart(context(serverB))

        writer.connectionExpired(serverA)

        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(reloader.kinds.count == 2)
    }

    /// Another connection's expiry keeps the snapshot and doesn't reload the widget.
    @Test func anotherAccountsExpiryKeepsTheSnapshot() async {
        defer { try? FileManager.default.removeItem(at: directory) }
        let serverC = UUID()
        let writer = await writer()
        writer.update(snapshot())
        await writer.sessionWillEnd(.switch)
        await writer.sessionDidStart(context(serverB))

        writer.connectionExpired(serverC)

        #expect(onDisk == snapshot())
        #expect(reloader.kinds.count == 1)
    }

    /// The running session's expiry is cleared by its end (`.expired`), once, not also when the
    /// credentials report it.
    @Test func theRunningSessionsExpiryClearsTheSnapshotOnce() async {
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = await writer()
        writer.update(snapshot())

        writer.connectionExpired(serverA)
        #expect(onDisk == snapshot())
        await writer.sessionWillEnd(.expired)

        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(reloader.kinds.count == 2)
    }

    /// The running session's credentials expire as a switch away from it begins: the switch
    /// ends it, which would keep the snapshot, but its account is signed out now. The next
    /// session's switch keeps the (empty) state without reloading again.
    @Test func aSwitchAfterTheRunningSessionExpiredClearsTheSnapshot() async {
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = await writer()
        writer.update(snapshot())

        writer.connectionExpired(serverA)
        await writer.sessionWillEnd(.switch)

        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(reloader.kinds.count == 2)
        await writer.sessionDidStart(context(serverB))
        await writer.sessionWillEnd(.switch)
        #expect(reloader.kinds.count == 2)
    }

    @Test func aRestoredSessionAtLaunchKeepsTheSnapshot() async {
        defer { try? FileManager.default.removeItem(at: directory) }
        await writer().update(snapshot())
        let launch = FakeGate()
        let relaunched = await writer(server: nil)
        relaunched.followLaunch { launch.gate }

        launch.gate = .ready(SessionIdentity(connectionID: serverA, userID: "u1"), isOffline: false)
        for _ in 0..<100 { await Task.yield() }
        // Only the launch counts: a later sign-out clears it as a session's end.
        launch.gate = .connect
        for _ in 0..<100 { await Task.yield() }

        #expect(onDisk == snapshot())
        #expect(reloader.kinds.count == 1)
    }

    @Test func aRelaunchedWriterKnowsTheSnapshotOnDisk() async {
        defer { try? FileManager.default.removeItem(at: directory) }
        await writer().update(snapshot())

        let relaunched = await writer()
        relaunched.update(snapshot())

        #expect(reloader.kinds.count == 1)
    }

    /// The trailing position retains the full key and retries an offline failure (#729).
    @Test func trailingPositionRetriesAPreviouslyFailedCover() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try makeCover()
        let covers = SwitchableWidgetCovers(file: source)
        let images = directory.appending(path: "Images")
        let pipeline = ImagePipeline(
            limits: .iPhone, fileStore: CoverFileStore(directory: images, limit: 1_000_000),
            downloadedCovers: covers, isOnline: { false })
        let clock = self.clock
        let sleeper = self.sleeper
        let writer = WidgetSnapshotWriter(
            fileURL: file, reloader: reloader, pipeline: pipeline, now: { clock.now },
            sleep: { try await sleeper.sleep($0) })
        await writer.sessionDidStart(context(serverA))
        let key = ImageKey(
            serverID: serverA, kind: .itemCover, entityID: "li_1", updatedAt: 7, bucket: .small,
            externalURL: URL(string: "https://covers.example/signed?token=secret"))
        var first = snapshot()
        first.cover = CoverLocator(key)
        writer.update(first, coverKey: key)
        #expect(await eventually { covers.requests == 1 })
        #expect(await eventually { sleeper.sleeping == 1 })
        var moved = first
        moved.currentTime = 20
        writer.update(moved, coverKey: key)
        #expect(await eventually { sleeper.sleeping == 2 })
        #expect(covers.requests == 1)

        covers.makeAvailable()
        clock.advance(by: 300)
        sleeper.wake()
        #expect(await eventually { self.onDisk == moved && self.reloader.kinds.count == 3 })
        #expect(covers.requests == 2)
        #expect(CoverFileStore.cachedFile(for: CoverLocator(key), in: images) != nil)
    }

    @Test func pausedCoverRetriesWithoutPlayerUpdates() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let covers = SwitchableWidgetCovers(file: try makeCover())
        let images = directory.appending(path: "Images")
        let pipeline = ImagePipeline(
            limits: .iPhone, fileStore: CoverFileStore(directory: images, limit: 1_000_000),
            downloadedCovers: covers, isOnline: { false })
        let sleeper = self.sleeper
        let writer = WidgetSnapshotWriter(
            fileURL: file, reloader: reloader, pipeline: pipeline, sleep: { try await sleeper.sleep($0) })
        await writer.sessionDidStart(context(serverA))
        let key = ImageKey(serverID: serverA, kind: .itemCover, entityID: "li_1", updatedAt: 7, bucket: .small)
        writer.update(snapshot(playing: false), coverKey: key)
        #expect(await eventually { sleeper.sleeping == 1 })
        #expect(sleeper.waits == [30])
        sleeper.wake()
        #expect(await eventually { sleeper.waits.count == 2 && sleeper.sleeping == 1 })
        #expect(sleeper.waits == [30, 60])
        for expectedCount in 3...6 {
            sleeper.wake()
            #expect(await eventually { sleeper.waits.count == expectedCount && sleeper.sleeping == 1 })
        }
        #expect(sleeper.waits == [30, 60, 120, 240, 300, 300])
        await writer.sessionWillEnd(.switch)
        await writer.sessionDidStart(context(serverB))
        covers.makeAvailable()
        sleeper.wake()
        #expect(await eventually { self.reloader.kinds.count == 2 })
        #expect(covers.requests == 7)
        #expect(onDisk?.serverID == serverA)
        #expect(CoverFileStore.cachedFile(for: CoverLocator(key), in: images) != nil)
    }

    @Test func corruptCachedCoverIsDiscardedAndRetriedUntilItDecodes() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let covers = SwitchableWidgetCovers(file: try makeCover())
        let images = directory.appending(path: "Images")
        let key = ImageKey(serverID: serverA, kind: .itemCover, entityID: "li_1", updatedAt: 7, bucket: .small)
        let seed = ImagePipeline(
            limits: .iPhone, fileStore: CoverFileStore(directory: images, limit: 1_000_000),
            downloadedCovers: WidgetTestCovers(file: covers.file), isOnline: { false })
        let corrupt = try await seed.ensureCoverFile(for: key)
        try Data("truncated".utf8).write(to: corrupt)
        let pipeline = ImagePipeline(
            limits: .iPhone, fileStore: CoverFileStore(directory: images, limit: 1_000_000),
            downloadedCovers: covers, isOnline: { false })
        let sleeper = self.sleeper
        let writer = WidgetSnapshotWriter(
            fileURL: file, reloader: reloader, pipeline: pipeline, sleep: { try await sleeper.sleep($0) })
        await writer.sessionDidStart(context(serverA))

        writer.update(snapshot(playing: false), coverKey: key)
        #expect(await eventually { sleeper.sleeping == 1 })
        #expect(CoverFileStore.cachedFile(for: CoverLocator(key), in: images) == nil)
        #expect(reloader.kinds.count == 1)
        covers.makeAvailable()
        sleeper.wake()
        #expect(await eventually { self.reloader.kinds.count == 2 })
        let recovered = try #require(CoverFileStore.cachedFile(for: CoverLocator(key), in: images))
        _ = try await ImageThumbnail.decode(contentsOf: recovered, maxPixelSize: 600)

        // A later player update notices that an already prepared file changed.
        try Data("broken again".utf8).write(to: recovered)
        writer.update(snapshot(playing: false), coverKey: key)
        #expect(await eventually { self.reloader.kinds.count == 3 })
        let repaired = try #require(CoverFileStore.cachedFile(for: CoverLocator(key), in: images))
        _ = try await ImageThumbnail.decode(contentsOf: repaired, maxPixelSize: 600)
    }

    @Test func failedTransitionKeepsOldCoverRetryUntilSuccessfulPublication() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let covers = SwitchableWidgetCovers(file: try makeCover())
        let images = directory.appending(path: "Images")
        let store = CoverFileStore(directory: images, limit: 1)
        let pipeline = ImagePipeline(limits: .iPhone, fileStore: store, downloadedCovers: covers, isOnline: { false })
        let sleeper = self.sleeper
        let writer = WidgetSnapshotWriter(
            fileURL: file, reloader: reloader, pipeline: pipeline, sleep: { try await sleeper.sleep($0) })
        await writer.sessionDidStart(context(serverA))
        let a = ImageKey(serverID: serverA, kind: .itemCover, entityID: "li_1", updatedAt: 7, bucket: .small)
        let b = ImageKey(serverID: serverA, kind: .itemCover, entityID: "li_2", updatedAt: 7, bucket: .small)
        writer.update(snapshot(playing: false), coverKey: a)
        #expect(await eventually { sleeper.sleeping == 1 })

        // Keep the published bytes aside while an unwritable destination forces a failed write.
        let saved = directory.appending(path: "saved.json")
        try FileManager.default.moveItem(at: file, to: saved)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        writer.update(snapshot(item: "li_2", playing: false), coverKey: b)
        #expect(sleeper.sleeping == 1)
        #expect(covers.requests == 1)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: saved, to: file)
        #expect(onDisk == snapshot(playing: false))
        // The player returned to the published item, superseding the failed transition.
        writer.update(snapshot(playing: false), coverKey: a)

        covers.makeAvailable()
        sleeper.wake()
        #expect(await eventually { self.reloader.kinds.count == 2 })
        let oldFile = try #require(CoverFileStore.cachedFile(for: CoverLocator(a), in: images))
        await store.fullPass()
        #expect(FileManager.default.fileExists(atPath: oldFile.path))
        _ = try await ImageThumbnail.decode(contentsOf: oldFile, maxPixelSize: 600)

        let oldData = try Data(contentsOf: oldFile)
        try FileManager.default.removeItem(at: oldFile)
        covers.makeUnavailable()
        writer.update(snapshot(playing: false), coverKey: a)
        #expect(await eventually { sleeper.sleeping == 1 && covers.requests == 3 })
        writer.update(snapshot(item: "li_2", playing: false), coverKey: b)
        #expect(onDisk?.cover == CoverLocator(b))
        #expect(await eventually { sleeper.sleeping == 1 && covers.requests == 4 })
        covers.makeAvailable()
        sleeper.wake()
        #expect(await eventually { self.reloader.kinds.count == 4 })
        #expect(covers.requests == 5)
        try oldData.write(to: oldFile)
        // The first pass may join a background listing that predates the restored file.
        await store.fullPass()
        await store.fullPass()
        #expect(!FileManager.default.fileExists(atPath: oldFile.path))
        let newFile = try #require(CoverFileStore.cachedFile(for: CoverLocator(b), in: images))
        _ = try await ImageThumbnail.decode(contentsOf: newFile, maxPixelSize: 600)
    }

    @Test func changingItemAndClearingCancelCoverRetries() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let covers = SwitchableWidgetCovers(file: try makeCover())
        let pipeline = ImagePipeline(
            limits: .iPhone,
            fileStore: CoverFileStore(directory: directory.appending(path: "Images"), limit: 1_000_000),
            downloadedCovers: covers, isOnline: { false })
        let sleeper = self.sleeper
        let writer = WidgetSnapshotWriter(
            fileURL: file, reloader: reloader, pipeline: pipeline, sleep: { try await sleeper.sleep($0) })
        await writer.sessionDidStart(context(serverA))
        let a = ImageKey(serverID: serverA, kind: .itemCover, entityID: "li_1", updatedAt: 7, bucket: .small)
        let b = ImageKey(serverID: serverA, kind: .itemCover, entityID: "li_2", updatedAt: 7, bucket: .small)
        writer.update(snapshot(playing: false), coverKey: a)
        #expect(await eventually { sleeper.sleeping == 1 })
        writer.update(snapshot(item: "li_2", playing: false), coverKey: b)
        #expect(await eventually { covers.requests == 2 && sleeper.sleeping == 1 })
        writer.clear()
        #expect(await eventually { sleeper.sleeping == 0 })
        sleeper.wake()
        for _ in 0..<100 { await Task.yield() }
        #expect(covers.requests == 2)
        #expect(onDisk == nil)
    }

    /// Run eviction at publication while the main actor cannot execute any queued tasks.
    @Test func publishedCoverIsProtectedFromCompetingEviction() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let images = directory.appending(path: "Images")
        let seed = ImagePipeline(
            limits: .iPhone, fileStore: CoverFileStore(directory: images, limit: 1_000_000),
            downloadedCovers: WidgetTestCovers(file: try makeCover()), isOnline: { false })
        let a = ImageKey(serverID: serverA, kind: .itemCover, entityID: "li_1", updatedAt: 7, bucket: .small)
        let b = ImageKey(serverID: serverA, kind: .itemCover, entityID: "li_2", updatedAt: 7, bucket: .small)
        let aURL = try await seed.ensureCoverFile(for: a)
        let bURL = try await seed.ensureCoverFile(for: b)
        try snapshot().write(to: file)
        let store = CoverFileStore(directory: images, limit: 1, exemptLocators: [CoverLocator(a)])
        let pipeline = ImagePipeline(limits: .iPhone, fileStore: store, isOnline: { false })
        let writer = WidgetSnapshotWriter(fileURL: file, reloader: reloader, pipeline: pipeline)
        await writer.sessionDidStart(context(serverA))
        reloader.onReload = {
            let done = DispatchSemaphore(value: 0)
            Task.detached {
                await store.fullPass()
                done.signal()
            }
            #expect(done.wait(timeout: .now() + 10) == .success)
        }
        writer.update(snapshot(item: "li_2"), coverKey: b)
        reloader.onReload = nil
        #expect(onDisk?.cover == CoverLocator(b))
        #expect(!FileManager.default.fileExists(atPath: aURL.path))
        #expect(FileManager.default.fileExists(atPath: bURL.path))
    }

    /// A file the OS purges is re-created on the next position tick (#729).
    @Test func purgedPreparedCoverIsRecreated() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try makeCover()
        let images = directory.appending(path: "Images")
        let pipeline = ImagePipeline(
            limits: .iPhone, fileStore: CoverFileStore(directory: images, limit: 1_000_000),
            downloadedCovers: WidgetTestCovers(file: source), isOnline: { false })
        let writer = WidgetSnapshotWriter(fileURL: file, reloader: reloader, pipeline: pipeline)
        await writer.sessionDidStart(context(serverA))
        let key = ImageKey(serverID: serverA, kind: .itemCover, entityID: "li_1", updatedAt: 7, bucket: .small)
        writer.update(snapshot(), coverKey: key)
        #expect(await eventually { self.reloader.kinds.count == 2 })
        let cached = try #require(CoverFileStore.cachedFile(for: CoverLocator(key), in: images))
        try FileManager.default.removeItem(at: cached)

        writer.update(snapshot(at: 20), coverKey: key)
        #expect(await eventually { self.reloader.kinds.count == 3 })
        #expect(CoverFileStore.cachedFile(for: CoverLocator(key), in: images) != nil)
    }

    /// Persisted signed locators survive the initial cache pass; rapid changes and clear replace
    /// the exemption in snapshot order even when the earlier cover tasks never start (#729).
    @Test func restoredAndRapidlyChangedCoversHaveTheCorrectEvictionExemption() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try makeCover()
        let images = directory.appending(path: "Images")
        let seed = ImagePipeline(
            limits: .iPhone, fileStore: CoverFileStore(directory: images, limit: 1_000_000),
            downloadedCovers: WidgetTestCovers(file: source), isOnline: { false })
        let a = ImageKey(
            serverID: serverA, kind: .itemCover, entityID: "li_1", updatedAt: 7, bucket: .small,
            externalURL: URL(string: "https://covers.example/signed?token=secret"))
        let b = ImageKey(serverID: serverA, kind: .itemCover, entityID: "li_2", updatedAt: 7, bucket: .small)
        let aURL = try await seed.ensureCoverFile(for: a)
        let bURL = try await seed.ensureCoverFile(for: b)
        let aData = try Data(contentsOf: aURL)
        let bData = try Data(contentsOf: bURL)
        var restored = snapshot()
        restored.cover = CoverLocator(a)
        try restored.write(to: file)
        let launchStore = CoverFileStore(directory: images, limit: 1, exemptLocators: [CoverLocator(a)])
        await launchStore.fullPass()
        #expect(FileManager.default.fileExists(atPath: aURL.path))
        #expect(!FileManager.default.fileExists(atPath: bURL.path))

        // The writer also restores the exemption when the store starts without one.
        let store = CoverFileStore(directory: images, limit: 1)
        let pipeline = ImagePipeline(limits: .iPhone, fileStore: store, isOnline: { false })
        let writer = WidgetSnapshotWriter(fileURL: file, reloader: reloader, pipeline: pipeline)
        await writer.sessionDidStart(context(serverA))
        writer.update(restored, coverKey: a)
        #expect(await eventually { self.reloader.kinds.count == 1 })
        await store.fullPass()
        #expect(FileManager.default.fileExists(atPath: aURL.path))
        try bData.write(to: bURL)

        writer.update(restored, coverKey: a)
        writer.update(snapshot(item: "li_2"), coverKey: b)
        #expect(await eventually { self.reloader.kinds.count == 3 })
        await store.fullPass()
        #expect(!FileManager.default.fileExists(atPath: aURL.path))
        #expect(FileManager.default.fileExists(atPath: bURL.path))

        // Queue several changes and a clear without yielding, then wait for the queued work.
        try aData.write(to: aURL)
        writer.update(restored, coverKey: a)
        writer.update(snapshot(item: "li_2"), coverKey: b)
        writer.clear()
        try await Task.sleep(for: .milliseconds(50))
        await store.fullPass()
        #expect(!FileManager.default.fileExists(atPath: aURL.path))
        #expect(!FileManager.default.fileExists(atPath: bURL.path))
        #expect(onDisk == nil)
    }

    private func makeCover() throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let source = directory.appending(path: "download.jpg")
        let bitmap = try #require(
            CGContext(
                data: nil, width: 400, height: 400, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let image = try #require(bitmap.makeImage())
        let destination = try #require(
            CGImageDestinationCreateWithURL(source as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        try #require(CGImageDestinationFinalize(destination))
        return source
    }

    // MARK: Player

    /// The player's full cover key populates the file named by the published locator (#729).
    @Test func playerCoverIsWrittenWhereTheWidgetReadsIt() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let source = directory.appending(path: "download.jpg")
        let bitmap = try #require(
            CGContext(
                data: nil, width: 400, height: 400, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let image = try #require(bitmap.makeImage())
        let destination = try #require(
            CGImageDestinationCreateWithURL(source as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        try #require(CGImageDestinationFinalize(destination))
        let images = directory.appending(path: "Images")
        let store = CoverFileStore(directory: images, limit: 1_000_000)
        let pipeline = ImagePipeline(
            limits: .iPhone, fileStore: store, downloadedCovers: WidgetTestCovers(file: source), isOnline: { false })
        let writer = WidgetSnapshotWriter(fileURL: file, reloader: reloader, pipeline: pipeline)
        await writer.sessionDidStart(context(FakePlaybackControl.serverID))
        let suite = "WidgetSnapshotWriterTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let playback = FakePlaybackControl()
        let player = PlayerViewModel(playback: playback, settings: AppSettings(defaults: defaults))
        writer.follow(player)
        playback.load(FakePlaybackControl.bookSession(), at: 150, playing: true)

        #expect(await eventually { self.onDisk?.cover != nil && self.reloader.kinds.count >= 2 })
        let locator = try #require(onDisk?.cover)
        let cached = try #require(CoverFileStore.cachedFile(for: locator, in: images))
        #expect(CGImageSourceCreateWithURL(cached as CFURL, nil) != nil)
        #expect(locator == player.coverKey.map { CoverLocator($0.with(bucket: .small)) })
    }

    @Test func playerSnapshotIsTheLoadedItemWithItsSmallCover() throws {
        let suite = "WidgetSnapshotWriterTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let playback = FakePlaybackControl()
        let player = PlayerViewModel(playback: playback, settings: AppSettings(defaults: defaults))
        #expect(player.widgetSnapshot == nil)

        playback.start(FakePlaybackControl.bookSession(), at: 50)
        // No duration while it loads: the last full snapshot stays.
        #expect(player.widgetSnapshot == nil)

        playback.load(FakePlaybackControl.bookSession(), at: 150, playing: true)
        let shown = try #require(player.widgetSnapshot)
        #expect(shown.serverID == FakePlaybackControl.serverID)
        #expect(shown.itemID == "li_book")
        #expect(shown.title == "Dune")
        #expect(shown.author == "Frank Herbert")
        #expect(shown.chapterTitle == "Middle")
        #expect(shown.currentTime == 150)
        #expect(shown.duration == 400)
        #expect(shown.isPlaying)
        #expect(shown.cover == player.coverKey.map { CoverLocator($0.with(bucket: .small)) })
        #expect(shown.cover?.bucket == .small)
    }
}
