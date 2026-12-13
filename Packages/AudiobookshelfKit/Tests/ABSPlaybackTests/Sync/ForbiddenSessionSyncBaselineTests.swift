import ABSCore
import Foundation
import Testing

@testable import ABSAPI
@testable import ABSPlayback

/// #724 (owner decision, 2026-12-12): an ambiguous 403 from a session endpoint stops the
/// automatic retries, keeps the listening time, and waits for a sign-in, a reconnect or the
/// user's Retry sync. These tests use no quarantine API, so they also run against the build
/// that retried a 403 indefinitely. In ``CloseRetryFixture`` reports go out every 15 s, and the
/// stub server stores each session's listening time.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct ForbiddenSessionSyncBaselineTests {
    /// The first report (15 s) meets 403, so the session sends no more: the 60 s played reach the
    /// server once, with the session's `/close`.
    @Test func aForbiddenSyncStopsTheAutomaticReportsAndKeepsTheTime() async throws {
        let f = try CloseRetryFixture()
        f.s.service.state.withLock { $0.syncErrors = [.forbidden(message: nil)] }
        await f.s.coordinator.play(itemID: "a")
        await f.s.play(for: 60)

        #expect(f.s.service.reports.count == 1)

        f.s.coordinator.stop()
        await f.s.coordinator.waitForPendingCloses()
        await f.s.settle()
        await f.s.syncer.closeQueue.waitForCaptures()

        #expect(try await f.listened("session-1") == 60)
        #expect(try await f.queued().isEmpty)
    }

    /// A `/close` the server answers 403 stays stored, and neither a backoff drain nor any
    /// number of automatic drains resends it, however long they wait.
    @Test func aForbiddenCloseIsKeptAndNoAutomaticDrainResendsIt() async throws {
        let f = try CloseRetryFixture()
        try await f.stopSessionOneForbidden()

        let kept = try #require(try await f.queued().first)
        #expect(kept.sessionID == "session-1" && kept.timeListened == 5)
        #expect(f.s.syncer.drainWake == nil)

        await f.drainWhenDue()
        await f.drainWhenDue()

        #expect(f.s.service.closes.isEmpty)
        #expect(try await f.queued().map(\.sessionID) == ["session-1"])
        #expect(f.s.syncer.drainWake == nil)
    }
}

extension CloseRetryFixture {
    /// Plays 20 s and stops session 1 with its `/close` answered 403: 15 s were reported, 5 s are kept.
    func stopSessionOneForbidden() async throws {
        await s.coordinator.play(itemID: "a")
        await s.play(for: 20)
        s.h.service.state.withLock { $0.closeFailure = .forbidden(message: nil) }
        s.coordinator.stop()
        await s.coordinator.waitForPendingCloses()
        await s.settle()
        await s.syncer.closeQueue.waitForCaptures()
    }
}
