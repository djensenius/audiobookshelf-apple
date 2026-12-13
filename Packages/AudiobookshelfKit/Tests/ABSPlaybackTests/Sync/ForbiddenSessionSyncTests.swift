import ABSCore
import Foundation
import Testing

@testable import ABSAPI
@testable import ABSData
@testable import ABSPlayback

/// #724: what releases listening time kept after an ambiguous 403, and what never does. See
/// ``ForbiddenSessionSyncBaselineTests`` for the stop itself.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct ForbiddenSessionSyncTests {
    /// A drain that releases the quarantine resends the kept `/close` once. Answered, its time
    /// counts once and nothing stays kept; answered 403 again, it is kept again, and only the
    /// next releasing drain tries it.
    @Test(arguments: [false, true])
    func aReleasingDrainResendsAQuarantinedCloseOnce(forbiddenAgain: Bool) async throws {
        let f = try CloseRetryFixture()
        try await f.stopSessionOneForbidden()
        #expect(f.s.syncer.quarantinedListening == QuarantinedListening(sessionCount: 1, seconds: 5))
        if forbiddenAgain { f.s.service.state.withLock { $0.closeErrors = [.forbidden(message: nil)] } }

        f.s.h.clock.advance(by: f.s.syncer.reconcileDelay)
        await f.s.syncer.drainPendingProgress(releasingQuarantine: true)

        #expect(f.s.service.closes.map(\.id) == ["session-1"])
        if forbiddenAgain {
            #expect(try await f.queued().map(\.timeListened) == [5])
            #expect(f.s.syncer.quarantinedListening == QuarantinedListening(sessionCount: 1, seconds: 5))
            await f.drainWhenDue()
            #expect(f.s.service.closes.count == 1)
            await f.s.syncer.drainPendingProgress(releasingQuarantine: true)
            #expect(f.s.service.closes.count == 2)
        }
        #expect(try await f.queued().isEmpty)
        #expect(f.s.syncer.quarantinedListening == .empty)
        #expect(try await f.listened("session-1") == 20)
    }

    /// The live session's quarantine ends with a releasing drain: it reports at once, with every
    /// second kept, and a flush or an automatic drain never does it.
    @Test func aReleasingDrainReportsTheLiveSessionAgain() async throws {
        let f = try CloseRetryFixture()
        var changes: [QuarantinedListening] = []
        f.s.syncer.onQuarantinedListeningChange = { changes.append($0) }
        f.s.service.state.withLock { $0.syncErrors = [.forbidden(message: nil)] }
        await f.s.coordinator.play(itemID: "a")
        await f.s.play(for: 30)
        #expect(f.s.service.reports.count == 1)
        #expect(f.s.syncer.quarantinedListening == QuarantinedListening(sessionCount: 1, seconds: 30))

        await f.s.syncer.flush()
        await f.s.syncer.drainPendingProgress()
        #expect(f.s.service.reports.count == 1)

        await f.s.syncer.drainPendingProgress(releasingQuarantine: true)

        #expect(f.s.service.reports.map(\.timeListened) == [15, 30])
        #expect(try await f.queued().isEmpty)
        #expect(f.s.syncer.quarantinedListening == .empty)
        #expect(changes.contains(where: { !$0.isEmpty }) && changes.last == QuarantinedListening.empty)
        #expect(try await f.listened("session-1") == 30)
    }

    /// A relaunch is a new syncer over the same store and connection: its releasing first drain
    /// resends the stored close, while another account's connection never touches it.
    @Test func aRelaunchRetriesTheStoredCloseAndAnotherAccountNeverDoes() async throws {
        let f = try CloseRetryFixture()
        try await f.stopSessionOneForbidden()
        f.s.syncer.detach()
        let other = try CloseRetryFixture(progressStore: f.s.store, connectionID: UUID(), model: f.model)
        let relaunched = try CloseRetryFixture(
            progressStore: f.s.store, connectionID: f.s.h.connectionID, model: f.model)
        for scope in [other, relaunched] {
            scope.s.h.clock.advance(by: f.s.h.clock.now.timeIntervalSince(scope.s.h.clock.now) + 60)
        }

        await other.s.syncer.drainPendingProgress(releasingQuarantine: true)

        #expect(other.s.service.closes.isEmpty)
        #expect(try await f.queued().map(\.sessionID) == ["session-1"])

        await relaunched.s.syncer.drainPendingProgress(releasingQuarantine: true)

        #expect(relaunched.s.service.closes.map(\.id) == ["session-1"])
        #expect(try await f.queued().isEmpty)
        #expect(try await f.listened("session-1") == 20)
    }

    /// An automatic drain never reconciles a quarantined close by its age, which would carry or drop
    /// its time. A releasing drain does what it does for any close past its session's lifetime: it
    /// looks the record up (ADR 0007). A lookup answered 403 quarantines it again instead of counting
    /// as a failed one, and the next one settles it by the record: the 5 s are carried here.
    @Test func anAutomaticDrainNeverReconcilesAnOldQuarantinedCloseByAge() async throws {
        let f = try CloseRetryFixture()
        try await f.stopSessionOneForbidden()
        f.s.h.clock.advance(by: ProgressSyncer.closeSessionLifetime + 3600)

        await f.s.syncer.drainPendingProgress()

        #expect(!f.s.service.log.contains("records a"))
        #expect(try await f.queued().count == 1)

        f.s.service.state.withLock { $0.recordsErrors = [APIError.forbidden(message: nil)] }
        await f.s.syncer.drainPendingProgress(releasingQuarantine: true)

        #expect(f.s.service.log.filter { $0 == "records a" }.count == 1)
        let kept = try #require(try await f.queued().first)
        #expect(kept.failedLookups == 0)
        #expect(f.s.syncer.quarantinedListening == QuarantinedListening(sessionCount: 1, seconds: 5))
        #expect(f.s.service.closes.isEmpty)

        await f.s.syncer.drainPendingProgress(releasingQuarantine: true)

        #expect(try await f.queued().isEmpty)
        #expect(f.s.syncer.quarantinedListening == .empty)
    }

    /// The scope releases the quarantine on a sign-in or reconnect sync and on the user's Retry
    /// sync, never on its local-save sync, and forwards what is kept.
    @Test func theScopeReleasesTheQuarantineOnlyForASignInAReconnectOrARetry() async throws {
        let f = try CloseRetryFixture()
        try await f.stopSessionOneForbidden()
        let scope = PlaybackScope(
            coordinator: f.s.coordinator, syncer: f.s.syncer, services: nil, nowPlaying: RecordingNowPlaying())
        var heard: [QuarantinedListening] = []
        scope.onQuarantinedListeningChange = { heard.append($0) }
        f.s.h.clock.advance(by: f.s.syncer.reconcileDelay)

        scope.syncWithServer(isFirstSync: false, releasingQuarantine: false)
        await scope.waitForServerSync()
        #expect(f.s.service.closes.isEmpty)
        #expect(scope.quarantinedListening == QuarantinedListening(sessionCount: 1, seconds: 5))

        f.s.service.state.withLock { $0.closeErrors = [.forbidden(message: nil)] }
        scope.syncWithServer(isFirstSync: false)
        await scope.waitForServerSync()
        #expect(f.s.service.closes.count == 1)
        #expect(scope.quarantinedListening.seconds == 5)

        await scope.retryQuarantinedSync()

        #expect(f.s.service.closes.count == 2)
        #expect(scope.quarantinedListening == .empty)
        #expect(heard == [.empty])
        #expect(try await f.listened("session-1") == 20)
    }

    // MARK: Durable live quarantine (F2)

    /// The quarantined live session's time is stored as a close row of its own session, refreshed
    /// with each trigger, but no drain of this syncer resends it while the session plays: only a
    /// new scope's releasing drain does, once the session is dead locally, and counts it once.
    @Test func aQuarantinedLiveSessionIsStoredAndOnlyARelaunchResendsIt() async throws {
        let f = try CloseRetryFixture()
        f.s.service.state.withLock { $0.syncErrors = [.forbidden(message: nil)] }
        await f.s.coordinator.play(itemID: "a")
        await f.s.play(for: 30)

        let row = try #require(try await f.queued().first)
        #expect(row.sessionID == "session-1" && row.timeListened == 30 && row.currentTime == 30)
        #expect(row.positionEditedAt != nil && row.lastAttemptAt != nil)

        f.s.h.clock.advance(by: f.s.syncer.reconcileDelay)
        await f.s.syncer.drainPendingProgress()
        #expect(f.s.service.closes.isEmpty)

        f.s.syncer.detach()
        let relaunched = try CloseRetryFixture(
            progressStore: f.s.store, connectionID: f.s.h.connectionID, model: f.model)
        relaunched.s.h.clock.advance(
            by: f.s.h.clock.now.timeIntervalSince(relaunched.s.h.clock.now) + relaunched.s.syncer.reconcileDelay)
        await relaunched.s.syncer.drainPendingProgress(releasingQuarantine: true)

        #expect(relaunched.s.service.closes.map(\.id) == ["session-1"])
        #expect(relaunched.s.service.closes.first?.report?.timeListened == 30)
        #expect(try await f.queued().isEmpty)
        #expect(try await f.listened("session-1") == 30)
    }

    /// A sign-out or expiry suppresses the close, and the quarantined time is stored for the next
    /// sign-in instead of dropped; the next scope's releasing drain sends it once. Account removal
    /// still drops it, with the snapshot row.
    @Test(arguments: [PlaybackStopReason.signOut, .expired, .accountRemoved])
    func aQuarantinedSessionSurvivesSignOutAndExpiryButNotRemoval(reason: PlaybackStopReason) async throws {
        let f = try CloseRetryFixture()
        f.s.service.state.withLock { $0.syncErrors = [.forbidden(message: nil)] }
        await f.s.coordinator.play(itemID: "a")
        await f.s.play(for: 30)
        f.s.coordinator.stop(reason: reason)
        await f.s.coordinator.waitForPendingCloses()
        await f.s.syncer.closeQueue.waitForCaptures()
        f.s.syncer.detach()

        #expect(f.s.service.closes.isEmpty)
        #expect(f.s.h.service.state.withLock { $0.closes.isEmpty })
        let kept = try await f.queued()
        if reason == .accountRemoved {
            #expect(kept.isEmpty)
            return
        }
        #expect(kept.map(\.timeListened) == [30])

        let next = try CloseRetryFixture(progressStore: f.s.store, connectionID: f.s.h.connectionID, model: f.model)
        next.s.h.clock.advance(by: f.s.h.clock.now.timeIntervalSince(next.s.h.clock.now) + 60)
        await next.s.syncer.drainPendingProgress(releasingQuarantine: true)

        #expect(next.s.service.closes.map(\.id) == ["session-1"])
        #expect(try await f.queued().isEmpty)
        #expect(try await f.listened("session-1") == 30)
    }

    // MARK: A release stays owed (F3)

    /// A release the close step never reached (a pending row's lookup failed first) stays owed, so
    /// the retry drain sends the close; once every quarantined close was tried, a close that meets
    /// 403 again isn't retried by itself.
    @Test func aReleaseStaysOwedUntilTheCloseWasTried() async throws {
        let f = try CloseRetryFixture()
        try await f.stopSessionOneForbidden()
        try await f.s.store.recordEdit(ActiveRefreshFixture.edit(50), for: f.s.h.key("b"), now: f.s.h.clock.now)
        f.s.service.state.withLock { $0.fetchErrors = [.timedOut] }
        f.s.h.clock.advance(by: f.s.syncer.reconcileDelay)

        await f.s.syncer.drainPendingProgress(releasingQuarantine: true)

        #expect(f.s.service.closes.isEmpty)
        #expect(f.s.syncer.isReleaseOwed)
        #expect(f.s.syncer.drainWake != nil)

        f.s.service.state.withLock { $0.closeErrors = [.forbidden(message: nil)] }
        f.s.h.clock.advance(by: f.s.syncer.reconcileDelay)
        await f.s.syncer.drainPendingProgress()

        #expect(f.s.service.closes.map(\.id) == ["session-1"])
        #expect(!f.s.syncer.isReleaseOwed)
        #expect(f.s.syncer.quarantinedListening == QuarantinedListening(sessionCount: 1, seconds: 5))

        await f.drainWhenDue()
        #expect(f.s.service.closes.count == 1)
        #expect(f.s.syncer.drainWake == nil)
    }

    // MARK: The published total (F4)

    /// A session paused before it is stopped queues no drain, yet its close's success empties the
    /// published total at once: closing the session and settling the close both publish.
    @Test func theTotalEmptiesWhenAPausedQuarantinedSessionCloses() async throws {
        let f = try CloseRetryFixture()
        var changes: [QuarantinedListening] = []
        f.s.syncer.onQuarantinedListeningChange = { changes.append($0) }
        f.s.service.state.withLock { $0.syncErrors = [.forbidden(message: nil)] }
        await f.s.coordinator.play(itemID: "a")
        await f.s.play(for: 30)
        f.s.coordinator.pause()
        await f.s.settle()
        #expect(f.s.syncer.quarantinedListening.seconds == 30)

        f.s.coordinator.stop()
        await f.s.coordinator.waitForPendingCloses()
        await f.s.settle()
        await f.s.syncer.closeQueue.waitForCaptures()

        #expect(f.s.syncer.quarantinedListening == .empty)
        #expect(changes.last == QuarantinedListening.empty)
        #expect(try await f.queued().isEmpty)
        #expect(try await f.listened("session-1") == 30)
    }

    // MARK: The syncer's own reconnect

    /// Coming back online releases the quarantine through the syncer's own path watch.
    @Test func theSyncersOwnReconnectReleasesTheQuarantine() async throws {
        let paths = StubNetworkPathSource()
        let f = try CloseRetryFixture(paths: paths)
        let (stream, continuation) = AsyncStream.makeStream(of: (NetworkPath, Bool).self)
        f.s.syncer.pathHandled = { path, drained in continuation.yield((path, drained)) }
        var handled = stream.makeAsyncIterator()
        try await f.stopSessionOneForbidden()
        f.s.h.clock.advance(by: f.s.syncer.reconcileDelay)

        paths.send(.offline)
        _ = await handled.next(isolation: #isolation)
        paths.send(.wifi)
        let reconnect = await handled.next(isolation: #isolation)
        await f.s.settle()

        #expect(reconnect?.1 == true)
        #expect(f.s.service.closes.map(\.id) == ["session-1"])
        #expect(try await f.queued().isEmpty)
        #expect(f.s.syncer.quarantinedListening == .empty)
    }

    // MARK: One attempt per trigger (R1)

    /// A proxy that answers 403 to the session and to every lookup: the release's one chance for
    /// the live session is used once, and the lookups that stop each drain before the close step
    /// don't keep it owed, so the session isn't reported every interval.
    @Test func aPersistent403LookupNeverLoopsTheLiveRelease() async throws {
        let f = try CloseRetryFixture()
        f.s.service.state.withLock {
            $0.syncErrors = Array(repeating: .forbidden(message: nil), count: 20)
            $0.fetchErrors = Array(repeating: .forbidden(message: nil), count: 40)
        }
        await f.s.coordinator.play(itemID: "a")
        await f.s.play(for: 15)
        #expect(f.s.service.reports.count == 1)
        // A pending row whose lookup is answered 403 stops every drain before its close step.
        try await f.s.store.recordEdit(ActiveRefreshFixture.edit(50), for: f.key, now: f.s.h.clock.now)

        await f.s.syncer.drainPendingProgress(releasingQuarantine: true)
        await f.s.play(for: 60)

        #expect(f.s.service.reports.count == 2)
        #expect(!f.s.syncer.isReleaseOwed)
        #expect(f.s.syncer.quarantinedListening.sessionCount == 1)
    }

    /// A close held behind its media's failing PATCH keeps the release owed, but the quarantined
    /// close that can be tried is resent once per trigger, however many drains follow.
    @Test func aHeldCloseDoesNotMakeATriableCloseRetryWithoutANewTrigger() async throws {
        let f = try CloseRetryFixture()
        try await f.stopSessionOneForbidden()
        await f.s.coordinator.play(itemID: "b")
        await f.s.play(for: 20)
        f.s.coordinator.stop()
        await f.s.coordinator.waitForPendingCloses()
        await f.s.settle()
        await f.s.syncer.closeQueue.waitForCaptures()
        await f.drainWhenDue()
        #expect(try await f.queued().map(\.sessionID) == ["session-1", "session-2"])
        try await f.s.store.recordEdit(ActiveRefreshFixture.edit(50), for: f.key, now: f.s.h.clock.now)
        f.s.service.state.withLock {
            $0.patchErrors = Array(repeating: .http(status: 500, message: nil), count: 40)
            $0.closeErrors = Array(repeating: .forbidden(message: nil), count: 10)
        }
        f.s.h.clock.advance(by: f.s.syncer.reconcileDelay)

        await f.s.syncer.drainPendingProgress(releasingQuarantine: true)
        await f.s.syncer.drainPendingProgress()
        await f.s.syncer.drainPendingProgress()

        #expect(f.s.service.closes.filter { $0.id == "session-2" }.count == 1)
        #expect(f.s.syncer.isReleaseOwed)

        f.s.service.state.withLock { $0.patchErrors = [] }
        await f.s.syncer.drainPendingProgress()
        #expect(f.s.service.closes.filter { $0.id == "session-2" }.count == 1)
        #expect(!f.s.syncer.isReleaseOwed)
    }

    // MARK: The snapshot outlives a failed release (R2)

    /// The release keeps the snapshot until the `/sync` is about to go out, and puts the time back
    /// in it after a failure that never reached the server: nothing is lost for a relaunch, and
    /// the relaunch counts it once.
    @Test(arguments: [APIError.network(.cannotConnectToHost), .http(status: 429, message: nil)])
    func aReleaseThatNeverReachedTheServerKeepsTheTimeStored(error: APIError) async throws {
        let f = try CloseRetryFixture()
        f.s.service.state.withLock { $0.syncErrors = [.forbidden(message: nil), error] }
        await f.s.coordinator.play(itemID: "a")
        await f.s.play(for: 30)

        await f.s.syncer.drainPendingProgress(releasingQuarantine: true)

        #expect(f.s.service.reports.count == 2)
        let row = try #require(try await f.queued().first)
        #expect(row.timeListened == 30)

        f.s.syncer.detach()
        let relaunched = try CloseRetryFixture(
            progressStore: f.s.store, connectionID: f.s.h.connectionID, model: f.model)
        relaunched.s.h.clock.advance(
            by: f.s.h.clock.now.timeIntervalSince(relaunched.s.h.clock.now) + relaunched.s.syncer.reconcileDelay)
        await relaunched.s.syncer.drainPendingProgress(releasingQuarantine: true)

        #expect(relaunched.s.service.closes.map(\.id) == ["session-1"])
        #expect(try await f.listened("session-1") == 30)
        #expect(try await f.queued().isEmpty)
    }

    /// A release whose `/sync` is ambiguous (a timeout) stores only the safe remainder: the possibly
    /// applied report isn't stored again, so a relaunch can't send it twice.
    @Test func anAmbiguousReleaseNeverStoresTheReportedTimeAgain() async throws {
        let f = try CloseRetryFixture()
        f.s.service.state.withLock { $0.syncErrors = [.forbidden(message: nil), .timedOut] }
        await f.s.coordinator.play(itemID: "a")
        await f.s.play(for: 30)

        await f.s.syncer.drainPendingProgress(releasingQuarantine: true)

        #expect(f.s.service.reports.count == 2)
        #expect(try await f.queued().isEmpty)
    }

    /// The snapshot stays stored while a release's drain is still working through its pending
    /// rows: it goes only when the `/sync` is about to be sent.
    @Test func theSnapshotIsKeptUntilTheSyncGoesOut() async throws {
        let f = try CloseRetryFixture()
        f.s.service.state.withLock { $0.syncErrors = [.forbidden(message: nil)] }
        await f.s.coordinator.play(itemID: "a")
        await f.s.play(for: 30)
        try await f.s.store.recordEdit(ActiveRefreshFixture.edit(50), for: f.key, now: f.s.h.clock.now)
        let started = Gate()
        let patch = Gate()
        defer { patch.open() }
        f.s.service.state.withLock {
            $0.patchStarted = started
            $0.patchGates = [patch]
        }
        let release = Task { await f.s.syncer.drainPendingProgress(releasingQuarantine: true) }
        await started.wait()

        #expect(try await f.queued().map(\.timeListened) == [30])

        patch.open()
        await release.value
        #expect(f.s.service.reports.count == 2)
        #expect(try await f.queued().isEmpty)
    }

    /// A sign-out while a quarantined session's `/close` is out cancels it, and the time is stored
    /// for the next sign-in instead of dropped as "the account ended".
    @Test func aSignOutCancellingAQuarantinedCloseInFlightKeepsTheTime() async throws {
        let f = try CloseRetryFixture()
        f.s.service.state.withLock { $0.syncErrors = [.forbidden(message: nil)] }
        await f.s.coordinator.play(itemID: "a")
        await f.s.play(for: 30)
        let gate = Gate()
        defer { gate.open() }
        f.s.h.service.state.withLock { $0.closeGates["session-1"] = gate }
        f.s.coordinator.stop()
        for _ in 0..<400 where f.s.h.service.state.withLock({ $0.closes.isEmpty }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(f.s.h.service.state.withLock { $0.closes } == ["session-1"])

        f.s.coordinator.stop(reason: .signOut)
        await f.s.syncer.closeQueue.waitForCaptures()
        f.s.syncer.detach()

        #expect(try await f.queued().map(\.timeListened) == [30])
        let next = try CloseRetryFixture(progressStore: f.s.store, connectionID: f.s.h.connectionID, model: f.model)
        next.s.h.clock.advance(by: f.s.h.clock.now.timeIntervalSince(next.s.h.clock.now) + 60)
        await next.s.syncer.drainPendingProgress(releasingQuarantine: true)

        #expect(next.s.service.closes.map(\.id) == ["session-1"])
        #expect(try await f.listened("session-1") == 30)
    }

    /// A suppressed/cancelled close may still execute remotely. Re-entry must retain the
    /// ordinary ambiguity delay rather than replacing the stored attempt timestamp with nil.
    @Test(arguments: [PlaybackStopReason.signOut, .expired], [false, true])
    func rapidReentryWaitsBeforeRetryingASuppressedQuarantinedClose(
        reason: PlaybackStopReason, alreadyIssued: Bool
    ) async throws {
        let f = try CloseRetryFixture()
        f.s.service.state.withLock { $0.syncErrors = [.forbidden(message: nil)] }
        await f.s.coordinator.play(itemID: "a")
        await f.s.play(for: 35)
        let original = CloseRetryFixture.Request()
        defer { original.release() }
        if alreadyIssued {
            await f.model.enqueue(original, for: .close)
            f.s.coordinator.stop()
            await original.arrived.wait()
        }
        f.s.coordinator.stop(reason: reason)
        await f.s.syncer.closeQueue.waitForCaptures()
        let retained = try #require(try await f.queued().first)
        #expect(retained.timeListened == 35)
        #expect(retained.lastAttemptAt == f.s.h.clock.now)
        f.s.syncer.detach()

        let next = try CloseRetryFixture(progressStore: f.s.store, connectionID: f.s.h.connectionID, model: f.model)
        next.s.h.clock.advance(by: f.s.h.clock.now.timeIntervalSince(next.s.h.clock.now))
        await next.s.syncer.drainPendingProgress(releasingQuarantine: true)
        #expect(next.s.service.closes.isEmpty)
        #expect(try await f.queued().map(\.timeListened) == [35])

        // Let the original operation finish, then allow one resend only after the delay.
        // The model is atomic; this checks the client's barrier, not server race ordering.
        original.release()
        if alreadyIssued { await original.completed.wait() }
        next.s.h.clock.advance(by: next.s.syncer.reconcileDelay)
        await next.s.syncer.drainPendingProgress(releasingQuarantine: true)
        #expect(next.s.service.closes.map(\.id) == ["session-1"])
        #expect(try await f.queued().isEmpty)
        #expect(try await f.listened("session-1") == 35)
    }

    /// Retirement may release the syncer before a retained close settles. Its queue must
    /// remember why transport ended so a sign-out or expiry still keeps quarantined time.
    @Test(arguments: [PlaybackStopReason.signOut, .expired, .accountRemoved])
    func aQuarantinedCloseKeepsItsEndReasonAfterTheSyncerIsReleased(reason: PlaybackStopReason) async throws {
        var fixture: CloseRetryFixture? = try CloseRetryFixture()
        let coordinator = try #require(fixture?.s.coordinator)
        let store = try #require(fixture?.s.store)
        let connectionID = try #require(fixture?.s.h.connectionID)
        let queue = try #require(fixture?.s.syncer.closeQueue)
        weak var releasedSyncer = fixture?.s.syncer
        fixture?.s.service.state.withLock { $0.syncErrors = [.forbidden(message: nil)] }
        await coordinator.play(itemID: "a")
        await fixture?.s.play(for: 30)
        let settled = Gate()
        let release = Gate()
        defer { release.open() }
        queue.reached = { step in
            if step == .transportSettled {
                settled.open()
                await release.wait()
            }
        }

        coordinator.stop(reason: reason)
        await settled.wait()
        await coordinator.waitForPendingCloses()
        fixture?.s.syncer.detach()
        fixture = nil
        #expect(releasedSyncer == nil)
        release.open()
        await queue.waitForCaptures()
        queue.reached = nil

        let closes = try await store.sessionCloses(for: connectionID)
        #expect(closes.map(\.timeListened) == (reason == .accountRemoved ? [] : [30]))
    }

    // MARK: Failing stores (Copilot C1, C2)

    /// The final close adds time to an older snapshot row, meets 403, and its settlement can't be
    /// saved: the newest state is held in memory, a drain that releases nothing saves it, and the
    /// extra time isn't lost to the stale row.
    @Test func aFailedSaveOfTheFinalCloseKeepsTheNewestTimeNotTheStaleSnapshot() async throws {
        let f = try CloseRetryFixture()
        f.s.service.state.withLock { $0.syncErrors = [.forbidden(message: nil)] }
        await f.s.coordinator.play(itemID: "a")
        await f.s.play(for: 35)
        #expect(try await f.queued().map(\.timeListened) == [30])
        f.s.h.service.state.withLock { $0.closeFailure = .forbidden(message: nil) }
        // The closing position commits only once the `/close` failed, so no attempt is stored first.
        let persistence = Gate()
        defer { persistence.open() }
        f.s.syncer.beforePositionPersistence = { await persistence.wait() }
        f.s.syncer.closeQueue.reached = { step in
            if step == .transportSettled { await f.s.store.failNextCommit(with: CocoaError(.fileWriteNoPermission)) }
        }
        f.s.coordinator.stop()
        await f.s.coordinator.waitForPendingCloses()
        persistence.open()
        await f.s.syncer.closeQueue.waitForCaptures()
        f.s.syncer.closeQueue.reached = nil

        #expect(f.s.syncer.closeQueue.unsaved.map(\.timeListened) == [35])
        #expect(try await f.queued().map(\.timeListened) == [30])
        #expect(f.s.syncer.quarantinedListening.sessionCount == 1)

        await f.drainWhenDue()

        #expect(f.s.syncer.closeQueue.unsaved.isEmpty)
        #expect(try await f.queued().map(\.timeListened) == [35])
        #expect(f.s.service.closes.isEmpty)
    }

    /// A first 404 proves the final close never applied. If removing an older snapshot fails,
    /// the newest time and that proof must survive until local cleanup can finish.
    @Test(arguments: [false, true])
    func aFirst404WithFailedSnapshotDeletionKeepsTheNewestUnappliedTime(deletionFailsAgain: Bool) async throws {
        let f = try CloseRetryFixture()
        f.s.service.state.withLock { $0.syncErrors = [.forbidden(message: nil)] }
        await f.s.coordinator.play(itemID: "a")
        await f.s.play(for: 35)
        #expect(try await f.queued().map(\.timeListened) == [30])
        f.s.h.service.state.withLock { $0.closeFailure = .notFound }
        let persistence = Gate()
        defer { persistence.open() }
        f.s.syncer.beforePositionPersistence = { await persistence.wait() }
        f.s.syncer.closeQueue.reached = { step in
            if step == .transportSettled { await f.s.store.failNextCommit(with: CocoaError(.fileWriteNoPermission)) }
        }
        f.s.coordinator.stop()
        await f.s.coordinator.waitForPendingCloses()
        persistence.open()
        await f.s.syncer.closeQueue.waitForCaptures()
        f.s.syncer.closeQueue.reached = nil
        #expect(try await f.queued().map(\.timeListened) == [30])
        #expect(f.s.syncer.closeQueue.carried.isEmpty)

        if deletionFailsAgain {
            await f.s.store.failNextCommit(with: CocoaError(.fileWriteNoPermission))
            await f.drainWhenDue()
            #expect(try await f.queued().map(\.timeListened) == [30])
            #expect(f.s.syncer.closeQueue.carried.isEmpty)
        }
        await f.drainWhenDue()

        #expect(try await f.queued().isEmpty)
        #expect(f.s.service.closes.isEmpty)
        #expect(f.given.value.isEmpty)
        #expect(!f.s.service.log.contains("records a"))
        #expect(f.s.syncer.closeQueue.carried.map { $0.seconds } == [35])
        await f.s.coordinator.play(itemID: "a")
        await f.s.play(for: 15)
        #expect(try await f.listened("session-2") == 50)
    }

    @Test func missingCloseReceiptsAreBoundedCoalescedAndDroppedOnDetach() async throws {
        let f = try CloseRetryFixture()
        try await f.stopSessionOneForbidden()
        let close = try #require(try await f.queued().first)
        let queue = f.s.syncer.closeQueue
        queue.holdMissingSettlement(close)
        var latest = close
        latest.timeListened = 35
        queue.holdMissingSettlement(latest)
        #expect(queue.missingSettlements.map(\.timeListened) == [35])
        #expect(queue.passLeavesAlone(close.sessionID))
        #expect(!queue.passLeavesAlone("an-unrelated-session"))
        for index in 0..<(CloseRetryQueue.unsavedLimit + 1) {
            var other = close
            other.sessionID = "missing-\(index)"
            queue.holdMissingSettlement(other)
        }
        #expect(queue.missingSettlements.count == CloseRetryQueue.unsavedLimit)
        #expect(!queue.passLeavesAlone(close.sessionID))
        f.s.syncer.detach()
        #expect(queue.missingSettlements.isEmpty)
    }

    /// A failed retry of the newest local save must not let a release reconcile its older
    /// snapshot. Carrying that snapshot and later sending the newest close would count it twice.
    @Test func aReleasingDrainWaitsForTheUnsavedReplacementInsteadOfCarryingItsStaleSnapshot() async throws {
        let f = try CloseRetryFixture()
        f.s.service.state.withLock { $0.syncErrors = [.forbidden(message: nil)] }
        await f.s.coordinator.play(itemID: "a")
        await f.s.play(for: 35)
        #expect(try await f.queued().map(\.timeListened) == [30])
        f.s.h.service.state.withLock { $0.closeFailure = .forbidden(message: nil) }
        let persistence = Gate()
        defer { persistence.open() }
        f.s.syncer.beforePositionPersistence = { await persistence.wait() }
        f.s.syncer.closeQueue.reached = { step in
            if step == .transportSettled { await f.s.store.failNextCommit(with: CocoaError(.fileWriteNoPermission)) }
        }
        f.s.coordinator.stop()
        await f.s.coordinator.waitForPendingCloses()
        persistence.open()
        await f.s.syncer.closeQueue.waitForCaptures()
        f.s.syncer.closeQueue.reached = nil
        #expect(f.s.syncer.closeQueue.unsaved.map(\.timeListened) == [35])

        await f.s.store.failNextCommit(with: CocoaError(.fileWriteNoPermission))
        f.s.h.clock.advance(by: f.s.syncer.reconcileDelay)
        await f.s.syncer.drainPendingProgress(releasingQuarantine: true)

        #expect(f.s.syncer.closeQueue.unsaved.map(\.timeListened) == [35])
        #expect(try await f.queued().map(\.timeListened) == [30])
        #expect(f.s.syncer.closeQueue.carried.isEmpty)
        #expect(f.s.service.closes.isEmpty)
        #expect(f.given.value.isEmpty)

        // The owed request may proceed once its latest DTO can actually be saved.
        await f.drainWhenDue()
        #expect(f.s.syncer.closeQueue.unsaved.isEmpty)
        #expect(try await f.queued().isEmpty)
        #expect(f.s.service.closes.map(\.id) == ["session-1"])
        #expect(try await f.listened("session-1") == 35)
        await f.s.coordinator.play(itemID: "a")
        await f.s.play(for: 15)
        #expect(try await f.listened("session-2") == 15)
    }

    /// A retried close meets its first 403 and its outcome can't be saved: it is marked quarantined
    /// anyway, so the failing store can't restart the automatic retries, and the newest state is
    /// saved by the next drain without another `/close`.
    @Test func aFailedSaveOfAFirst403DoesNotRestartTheAutomaticRetries() async throws {
        let f = try CloseRetryFixture()
        f.s.h.service.state.withLock { $0.closeFailure = .network(.notConnectedToInternet) }
        await f.s.coordinator.play(itemID: "a")
        await f.s.play(for: 20)
        f.s.coordinator.stop()
        await f.s.coordinator.waitForPendingCloses()
        await f.s.settle()
        await f.s.syncer.closeQueue.waitForCaptures()
        #expect(f.s.syncer.quarantinedListening.isEmpty)
        f.s.service.state.withLock { $0.closeErrors = [.forbidden(message: nil)] }
        f.s.syncer.closeQueue.reached = { step in
            if step == .attemptSaved { await f.s.store.failNextCommit(with: CocoaError(.fileWriteNoPermission)) }
        }

        await f.drainWhenDue()
        f.s.syncer.closeQueue.reached = nil

        #expect(f.s.service.closes.count == 1)
        #expect(f.s.syncer.quarantinedListening.sessionCount == 1)
        #expect(f.s.syncer.closeQueue.unsaved.map(\.sessionID) == ["session-1"])

        await f.drainWhenDue()
        await f.drainWhenDue()

        #expect(f.s.service.closes.count == 1)
        #expect(f.s.syncer.closeQueue.unsaved.isEmpty)
        #expect(try await f.queued().first?.attempts == 2)
    }

    @Test(arguments: [0.0, 0.2, 0.49, 0.5, 1.0])
    func theNoticeRequiresADisplayableWholeSecondWithoutDiscardingTime(seconds: Double) {
        let listening = QuarantinedListening(sessionCount: 1, seconds: seconds)
        #expect(listening.hasDisplayableDuration == (seconds >= 0.5))
        #expect(listening.seconds == seconds)
        #expect(!QuarantinedListening(sessionCount: 0, seconds: seconds).hasDisplayableDuration)
    }

    // MARK: A failed close retry keeps the notice

    @Test(arguments: [APIError.network(.cannotConnectToHost), .timedOut, .http(status: 429, message: nil)])
    func aFailedReleasedCloseKeepsTheNoticeAndWaitsForAnotherTrigger(error: APIError) async throws {
        let f = try CloseRetryFixture()
        try await f.stopSessionOneForbidden()
        f.s.service.state.withLock { $0.closeErrors = [error] }
        f.s.h.clock.advance(by: f.s.syncer.reconcileDelay)

        await f.s.syncer.drainPendingProgress(releasingQuarantine: true)

        #expect(f.s.syncer.quarantinedListening == QuarantinedListening(sessionCount: 1, seconds: 5))
        #expect(try await f.queued().map(\.timeListened) == [5])
        await f.drainWhenDue()
        #expect(f.s.service.closes.count == 1)
        await f.s.syncer.drainPendingProgress(releasingQuarantine: true)
        #expect(f.s.service.closes.count == 2)
        #expect(f.s.syncer.quarantinedListening == .empty)
        #expect(try await f.queued().isEmpty)
        #expect(try await f.listened("session-1") == 20)
    }

    @Test(arguments: [APIError.network(.cannotConnectToHost), .timedOut, .http(status: 429, message: nil)])
    func aQuarantinedLiveSessionsFailedCloseKeepsTheNotice(error: APIError) async throws {
        let f = try CloseRetryFixture()
        f.s.service.state.withLock { $0.syncErrors = [.forbidden(message: nil)] }
        await f.s.coordinator.play(itemID: "a")
        await f.s.play(for: 30)
        f.s.h.service.state.withLock { $0.closeFailure = error }

        f.s.coordinator.stop()
        await f.s.coordinator.waitForPendingCloses()
        await f.s.syncer.closeQueue.waitForCaptures()

        #expect(f.s.syncer.quarantinedListening == QuarantinedListening(sessionCount: 1, seconds: 30))
        #expect(try await f.queued().map(\.timeListened) == [30])
        await f.drainWhenDue()
        #expect(f.s.service.closes.isEmpty)
        await f.s.syncer.drainPendingProgress(releasingQuarantine: true)
        #expect(f.s.service.closes.map(\.id) == ["session-1"])
        #expect(f.s.syncer.quarantinedListening == .empty)
        #expect(try await f.queued().isEmpty)
        #expect(try await f.listened("session-1") == 30)
    }

    // MARK: A failed live retry (Copilot C4)

    /// A live retry that never reaches the server keeps the notice, with the safe time, and the
    /// next Retry sync sends the report again though the session is no longer quarantined.
    @Test func aFailedLiveRetryKeepsTheNoticeAndTheNextRetryResends() async throws {
        let f = try CloseRetryFixture()
        f.s.service.state.withLock { $0.syncErrors = [.forbidden(message: nil), .network(.cannotConnectToHost)] }
        await f.s.coordinator.play(itemID: "a")
        await f.s.play(for: 30)

        await f.s.syncer.drainPendingProgress(releasingQuarantine: true)

        #expect(f.s.service.reports.count == 2)
        #expect(f.s.syncer.quarantinedListening == QuarantinedListening(sessionCount: 1, seconds: 30))

        await f.s.syncer.drainPendingProgress(releasingQuarantine: true)

        #expect(f.s.service.reports.map(\.timeListened) == [15, 30, 30])
        #expect(f.s.syncer.quarantinedListening == .empty)
        #expect(try await f.queued().isEmpty)
        #expect(try await f.listened("session-1") == 30)
    }

    /// An ambiguous failed retry shows no time: the possibly applied report isn't counted as kept.
    @Test func anAmbiguousLiveRetryIsNotPublishedAsKept() async throws {
        let f = try CloseRetryFixture()
        f.s.service.state.withLock { $0.syncErrors = [.forbidden(message: nil), .timedOut] }
        await f.s.coordinator.play(itemID: "a")
        await f.s.play(for: 30)

        await f.s.syncer.drainPendingProgress(releasingQuarantine: true)

        #expect(f.s.syncer.quarantinedListening == .empty)
    }
}
