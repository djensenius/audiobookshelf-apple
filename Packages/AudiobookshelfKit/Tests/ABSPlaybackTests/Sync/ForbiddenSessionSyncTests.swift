import ABSCore
import Foundation
import Testing

@testable import ABSAPI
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

    /// A quarantined close older than its session's lifetime isn't reconciled, and so never dropped,
    /// by an automatic drain; a releasing drain looks its record up, and a lookup answered 403
    /// quarantines it again instead of counting as a failed one.
    @Test func anOldQuarantinedCloseIsNeverDroppedByItsAge() async throws {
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
}
