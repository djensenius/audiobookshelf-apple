import ABSCore
import Foundation
import Observation

/// Asks WidgetKit to reload a widget kind's timelines; `WidgetCenter` in the app, a fake in tests.
@MainActor
public protocol WidgetTimelineReloading: AnyObject {
    func reloadTimelines(ofKind kind: String)
}

/// Writes the Continue Listening widget's ``WidgetSnapshot`` to the App Group and reloads the
/// widget's timelines (#89).
///
/// - It writes and reloads at once when anything but the position changes: another item, play
///   or pause, a new chapter, title, author or cover. A position-only change waits until
///   ``minimumInterval`` has passed since the last write, so playback's ticks don't spend the
///   widget's reload budget: the latest one is written then, even if nothing changes after it
///   (a seek while paused), or sooner when the session flushes (``flush()``, on background).
/// - It clears the snapshot (deletes the file and reloads) when the user signs out, removes the
///   active account or the server rejects the session (``SessionParticipant``), and when the
///   snapshot's connection is removed while another one is active (``followRemovals(of:)``). A
///   switch keeps it: the widget still opens that item, asking to switch back. It also clears
///   it when the launch's restore ends signed out (``followLaunch(of:)``), or a switch to its
///   connection does (``followRejectedSwitches(of:)``), since then no session starts or ends,
///   and when its connection's credentials expire while it isn't the running session's
///   (``connectionExpired(_:)``), or its running session ends as a switch after they did.
/// - A failed publication retries five times with backoff, retaining the latest snapshot;
///   a later update can start another retry sequence after that.
/// - It ignores snapshots for any connection but the running session's, so a tick from the
///   ending session can't write the snapshot back after a sign-out cleared it.
@MainActor
public final class WidgetSnapshotWriter: SessionParticipant {
    /// The shortest time between two writes that only move the position.
    public let minimumInterval: TimeInterval
    /// Where the snapshot goes; `nil` when nothing is written.
    public let fileURL: URL?
    public let reloader: any WidgetTimelineReloading
    private let pipeline: ImagePipeline?
    private var coverTask: Task<Void, Never>?
    private var preparingCover: ImageKey?
    private var preparedCover: (key: ImageKey, url: URL, stamp: CoverFileStamp?)?
    private struct CoverFileStamp: Equatable {
        let modified: Date
        let size: Int

        init?(_ url: URL) {
            var url = url
            url.removeAllCachedResourceValues()
            guard
                let values = try? url.resourceValues(forKeys: [
                    .isRegularFileKey, .contentModificationDateKey, .fileSizeKey,
                ]),
                values.isRegularFile == true, let modified = values.contentModificationDate, let size = values.fileSize
            else { return nil }
            self.modified = modified
            self.size = size
        }
    }
    private let now: () -> Date
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    /// The running session's connection; `nil` when none runs.
    private var connectionID: UUID?
    /// The running session's credentials expired (``connectionExpired(_:)``), so its end clears
    /// the snapshot even if that end is a switch.
    private var runningSessionExpired = false
    /// The snapshot on disk, or `nil` when there is none.
    private var written: WidgetSnapshot?
    private var lastWrite: Date?
    /// A throttled position, written when ``minimumInterval`` has passed.
    private var pending: WidgetSnapshot?
    private var pendingCoverKey: ImageKey?
    private var trailing: Task<Void, Never>?
    /// The latest snapshot whose immediate publication failed.
    private var publicationPending: (snapshot: WidgetSnapshot, coverKey: ImageKey?)?
    private var publicationRetry: Task<Void, Never>?
    private var following: Task<Void, Never>?
    private var removals: Task<Void, Never>?
    private var launch: Task<Void, Never>?
    private var rejectedSwitches: Task<Void, Never>?

    /// - Parameter fileURL: Where the snapshot goes (``WidgetSnapshot/defaultFileURL(appGroup:isAppGroupAvailable:)``);
    ///   `nil` without an App Group, when nothing is written but the session is still followed.
    /// - Parameters:
    ///   - pipeline: The shared cover cache; `nil` when no widget cover is written.
    ///   - now: The clock the interval is measured with.
    ///   - sleep: Waits the given seconds before a throttled position is written; tests resume
    ///     it by hand.
    public init(
        fileURL: URL?, reloader: any WidgetTimelineReloading, pipeline: ImagePipeline? = nil,
        minimumInterval: TimeInterval = 300,
        now: @escaping () -> Date = Date.init,
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    ) {
        self.fileURL = fileURL
        self.reloader = reloader
        self.pipeline = pipeline
        self.minimumInterval = minimumInterval
        self.now = now
        self.sleep = sleep
        written = fileURL.flatMap(WidgetSnapshot.read(from:))
        if let cover = written?.cover { setExemption(cover) }
    }

    isolated deinit {
        following?.cancel()
        coverTask?.cancel()
        removals?.cancel()
        launch?.cancel()
        rejectedSwitches?.cancel()
        trailing?.cancel()
        publicationRetry?.cancel()
    }

    /// Records the current item's snapshot, subject to the rules above. `nil` (no item, as after
    /// the player closes) keeps the last one, so the widget still offers it. Pass the original
    /// cover key, including any external URL, to prepare the file named by the snapshot locator.
    public func update(_ snapshot: WidgetSnapshot?, coverKey: ImageKey? = nil) {
        guard let snapshot, snapshot.serverID == connectionID else { return }
        guard snapshot != written else {
            // Back where it was written: a throttled position mustn't overwrite it later.
            cancelTrailingWrite()
            cancelPublicationRetry()
            prepareCover(coverKey)
            return
        }
        if publicationPending != nil {
            if publicationRetry != nil {
                // Keep the latest state without retrying on every playback tick.
                publicationPending = (snapshot, coverKey)
            } else {
                // A new observation can restart recovery after the bounded retries ended.
                publish(snapshot, coverKey: coverKey)
            }
            return
        }
        if let written, let lastWrite, Self.positionOnly(written, snapshot) {
            let wait = minimumInterval - now().timeIntervalSince(lastWrite)
            if wait > 0 {
                pending = snapshot
                pendingCoverKey = coverKey
                prepareCover(coverKey)
                if trailing == nil { scheduleTrailingWrite(after: wait) }
                return
            }
        }
        publish(snapshot, coverKey: coverKey)
    }

    /// Deletes the snapshot, so the widget shows its empty state.
    public func clear() {
        coverTask?.cancel()
        coverTask = nil
        preparingCover = nil
        preparedCover = nil
        if let fileURL {
            try? FileManager.default.removeItem(at: fileURL)
        }
        written = nil
        setExemptions([])
        lastWrite = nil
        cancelTrailingWrite()
        cancelPublicationRetry()
        reloader.reloadTimelines(ofKind: WidgetSnapshot.continueListeningKind)
    }

    /// Calls ``update(_:)`` with `player`'s ``PlayerViewModel/widgetSnapshot`` whenever it
    /// changes, until the writer is released or this is called again.
    public func follow(_ player: PlayerViewModel) {
        following?.cancel()
        following = Task { [weak self] in
            for await snapshot in Observations({ @MainActor in player.widgetSnapshot }) {
                guard !Task.isCancelled, let self else { return }
                self.update(snapshot, coverKey: player.coverKey)
            }
        }
    }

    /// Clears the snapshot once its connection leaves `savedConnections`, read with Observation
    /// (`AccountManager.connections`). Only a connection seen listed and then gone counts as
    /// removed, so a list that hasn't loaded yet (empty at launch) clears nothing. Follows until
    /// the writer is released or this is called again.
    public func followRemovals(of savedConnections: @escaping @MainActor @Sendable () -> Set<UUID>) {
        removals?.cancel()
        let initial = savedConnections()
        removals = Task { [weak self] in
            var known = initial
            for await saved in Observations({ @MainActor in savedConnections() }) {
                guard !Task.isCancelled, let self else { return }
                let removed = known.subtracting(saved)
                known = saved
                if let written = self.written, removed.contains(written.serverID) { self.clear() }
            }
        }
    }

    /// Clears the snapshot if `gate` (``SessionLifecycle/gate``) goes from launching to connect:
    /// the saved session was rejected, or there was none, so the app shows sign-in without a
    /// session starting or ending. Follows only until the gate first leaves launching.
    public func followLaunch(of gate: @escaping @MainActor @Sendable () -> AuthGate) {
        launch?.cancel()
        guard gate() == .launching else { return }
        launch = Task { [weak self] in
            for await current in Observations({ @MainActor in gate() }) {
                guard !Task.isCancelled, let self else { return }
                if current == .launching { continue }
                if current == .connect, self.written != nil { self.clear() }
                return
            }
        }
    }

    /// Clears the snapshot when a switch to its connection ends signed out (the saved session was
    /// rejected or unreadable). The switch ended the running session with
    /// ``SessionEndReason/switch``, which keeps the snapshot, and no session of that connection
    /// starts to expire. `rejected` reads ``SessionLifecycle/signedOutSwitches`` and
    /// ``SessionLifecycle/signedOutSwitchConnectionID``; a switch to another connection keeps it.
    /// Follows until the writer is released or this is called again.
    public func followRejectedSwitches(
        of rejected: @escaping @MainActor @Sendable () -> (count: Int, connectionID: UUID?)
    ) {
        rejectedSwitches?.cancel()
        let initial = rejected().count
        rejectedSwitches = Task { [weak self] in
            var seen = initial
            for await (count, connectionID) in Observations({ @MainActor in rejected() }) {
                guard !Task.isCancelled, let self else { return }
                guard count != seen else { continue }
                seen = count
                if let written = self.written, written.serverID == connectionID { self.clear() }
            }
        }
    }

    /// Clears the snapshot when `connectionID`'s credentials expire (`AccountManager`'s
    /// `credentialsExpired`) and the snapshot is that connection's: the widget mustn't keep
    /// showing an account that's signed out until it's removed. The running session's expiry is
    /// left to its end (``sessionWillEnd(_:)``), so the widget reloads once; that clears it even if
    /// the session ends as a switch. Another connection's expiry keeps the snapshot.
    public func connectionExpired(_ connectionID: UUID) {
        if connectionID == self.connectionID {
            runningSessionExpired = true
            return
        }
        if let written, written.serverID == connectionID { clear() }
    }

    // MARK: - SessionParticipant

    public func sessionDidStart(_ context: SessionContext) async {
        connectionID = context.identity.connectionID
        runningSessionExpired = false
    }

    /// Writes a throttled position now, on background or before the session ends, so the app
    /// isn't suspended before the trailing write (a seek while paused, then leaving the app).
    /// Nothing is pending after ``sessionWillEnd(_:)``, so a late flush writes nothing.
    public func flush() async {
        if let publicationPending, publicationPending.snapshot.serverID == connectionID {
            publish(publicationPending.snapshot, coverKey: publicationPending.coverKey)
            return
        }
        guard let pending, pending.serverID == connectionID else { return }
        let key = pendingCoverKey
        publish(pending, coverKey: key)
    }

    public func sessionWillEnd(_ reason: SessionEndReason) async {
        let expired = runningSessionExpired
        connectionID = nil
        runningSessionExpired = false
        cancelTrailingWrite()
        cancelPublicationRetry()
        switch reason {
        case .signOut, .removed, .expired: clear()
        // Its credentials expired while the switch began: it's signed out now.
        case .switch: if expired { clear() }
        }
    }

    // MARK: - Writing

    private func publish(_ snapshot: WidgetSnapshot, coverKey: ImageKey?) {
        if write(snapshot) {
            prepareCover(coverKey)
        } else {
            // A stale position must not overwrite a failed item transition.
            cancelTrailingWrite()
            publicationPending = (snapshot, coverKey)
            if publicationRetry == nil { schedulePublicationRetry() }
        }
    }

    /// Retry a bounded number of times without requiring a new player observation.
    private func schedulePublicationRetry() {
        let sleep = self.sleep
        publicationRetry = Task { [weak self] in
            var delay: TimeInterval = 30
            for _ in 0..<5 {
                do {
                    try await sleep(delay)
                } catch {
                    if !Task.isCancelled { self?.publicationRetry = nil }
                    return
                }
                guard !Task.isCancelled, let self, let pending = self.publicationPending,
                    pending.snapshot.serverID == self.connectionID
                else { return }
                if self.write(pending.snapshot) {
                    self.prepareCover(pending.coverKey)
                    return
                }
                delay = min(delay * 2, 300)
            }
            self?.publicationRetry = nil
        }
    }

    private func cancelPublicationRetry() {
        publicationRetry?.cancel()
        publicationRetry = nil
        publicationPending = nil
    }

    private func write(_ snapshot: WidgetSnapshot) -> Bool {
        // Keep both covers protected until the new snapshot is on disk. A failed write keeps
        // the old exemption; eviction and exemption changes are serialized by the store.
        let oldCover = written?.cover
        setExemptions(Set([oldCover, snapshot.cover].compactMap { $0 }))
        if let fileURL {
            do {
                try snapshot.write(to: fileURL)
            } catch {
                setExemptions(Set(oldCover.map { [$0] } ?? []))
                let reason = Log.redact(String(describing: error))
                Log.data.error("The widget snapshot couldn't be written: \(reason, privacy: .public)")
                return false
            }
        }
        setExemption(snapshot.cover)
        written = snapshot
        lastWrite = now()
        cancelTrailingWrite()
        cancelPublicationRetry()
        reloader.reloadTimelines(ofKind: WidgetSnapshot.continueListeningKind)
        return true
    }

    private func setExemption(_ locator: CoverLocator?) {
        setExemptions(Set(locator.map { [$0] } ?? []))
    }

    private func setExemptions(_ locators: Set<CoverLocator>) {
        guard let pipeline, fileURL != nil else { return }
        pipeline.exemptLocatorsFromEviction(locators)
    }

    /// The locator omits external URLs, so use the player's full key for the fetch (#729).
    /// Reload once the file is ready without holding up snapshot and play-state updates. Failures
    /// retry with backoff even while paused. After success, an OS purge is unobservable here:
    /// the next player update detects it, but a paused item without updates cannot.
    private func prepareCover(_ key: ImageKey?) {
        guard let pipeline, fileURL != nil else { return }
        if key == nil, written?.cover != nil,
            preparingCover.map(CoverLocator.init) == written?.cover
                || preparedCover.map({ CoverLocator($0.key) }) == written?.cover
        {
            return
        }
        let key = key?.with(bucket: .small)
        guard let key, written?.cover == CoverLocator(key) else {
            coverTask?.cancel()
            coverTask = nil
            preparingCover = nil
            preparedCover = nil
            return
        }
        guard key != preparingCover else { return }
        if let preparedCover, preparedCover.key == key,
            let stamp = preparedCover.stamp, stamp == CoverFileStamp(preparedCover.url)
        {
            return
        }
        coverTask?.cancel()
        preparingCover = key
        preparedCover = nil
        let sleep = self.sleep
        coverTask = Task { [weak self] in
            // At most one attempt per five minutes after the initial exponential backoff.
            var delay: TimeInterval = 30
            while !Task.isCancelled {
                let url = try? await pipeline.ensureCoverFile(for: key)
                guard !Task.isCancelled, self?.written?.cover == CoverLocator(key) else { return }
                if let url {
                    guard let self else { return }
                    self.coverTask = nil
                    self.preparingCover = nil
                    self.preparedCover = (key, url, CoverFileStamp(url))
                    self.reloader.reloadTimelines(ofKind: WidgetSnapshot.continueListeningKind)
                    return
                }
                do { try await sleep(delay) } catch { return }
                delay = min(delay * 2, 300)
            }
        }
    }

    private func scheduleTrailingWrite(after wait: TimeInterval) {
        let sleep = self.sleep
        trailing = Task { [weak self] in
            do { try await sleep(wait) } catch { return }
            guard !Task.isCancelled, let self else { return }
            self.trailing = nil
            if let pending = self.pending { self.update(pending, coverKey: self.pendingCoverKey) }
        }
    }

    private func cancelTrailingWrite() {
        trailing?.cancel()
        trailing = nil
        pending = nil
        pendingCoverKey = nil
    }

    /// Whether `new` differs from `old` only in its position.
    private static func positionOnly(_ old: WidgetSnapshot, _ new: WidgetSnapshot) -> Bool {
        var moved = old
        moved.currentTime = new.currentTime
        return moved == new
    }
}

extension PlayerViewModel {
    /// The Continue Listening widget's snapshot of the current item; `nil` without one, or before
    /// its duration is known (a restored item before its media loads), so the widget keeps the
    /// last full snapshot rather than showing no progress.
    public var widgetSnapshot: WidgetSnapshot? {
        guard let key = playback.mediaKey, hasSession, playback.duration > 0 else { return nil }
        return WidgetSnapshot(
            serverID: key.serverConnectionID, itemID: key.libraryItemId, episodeID: key.episodeId, title: title,
            author: author, chapterTitle: chapterTitle, currentTime: playback.currentTime,
            duration: playback.duration, isPlaying: playback.isPlaybackRequested,
            cover: coverKey.map { CoverLocator($0.with(bucket: .small)) })
    }
}
