import ABSAPI
import ABSCore
import ABSData
import Foundation
import os

private let logger = Logger(subsystem: "org.davidjensenius.Audiobookshelf", category: "CloseRetryQueue")

/// The final `/close`s the server didn't acknowledge, kept in `LocalProgressStore` to retry (#382).
///
/// The coordinator makes one attempt. A close carrying listening time is stored while that
/// attempt is out, so a relaunch still finds it, and settled by its result:
/// - acknowledged: removed;
/// - 404: the server no longer had the session, so nothing applied: removed, and its listening
///   time carried into the media's next session (``CloseRetryQueue/carried``, ADR 0007);
/// - suppressed (the account ended), or rejected for good (400, 410, 422): removed, and its
///   listening time logged as dropped;
/// - 403 (ambiguous, #724): kept and quarantined, so no automatic drain resends it; only a drain
///   that releases the quarantine (``ProgressSyncer/drainPendingProgress(releasingQuarantine:)``) does;
/// - any other failure: kept. One that may have reached the server (a timeout, a lost
///   response, 5xx) isn't resent before ``ProgressSyncer/reconcileDelay``, so the original has
///   either applied (the server then answers the resend with 404, because a close removes the
///   session) or never will.
///
/// The drain's ``ProgressSyncer/retryRetainedCloses(holding:)`` resends each close that is due, oldest
/// first, once ``ProgressSyncer/admitDeferredReport(sessionID:key:currentTime:editedAt:)``
/// admits it. A resend answered 404, and a close skipped for a newer session or position, which
/// is never resent, are decided from the session's stored record
/// (``ProgressSyncer/reconcileMissingClose(_:)``): time that never counted is carried (#383).
@MainActor
final class CloseRetryQueue {
    /// Sessions whose coordinator `/close` hasn't settled yet: the drain leaves them alone.
    fileprivate(set) var capturing: Set<String> = []
    /// The sessions captured during the drain's close pass: those under way when it began and
    /// those begun since. Drains run one at a time, so one pass owns it; `nil` outside a pass.
    fileprivate(set) var passCaptures: Set<String>?
    fileprivate var captures: [UUID: Task<Void, Never>] = [:]
    /// Retained captures outlive their syncer. Keep the final account-end reason here so
    /// sign-out/expiry retention does not depend on that syncer still existing at settlement.
    var accountEndReason: PlaybackStopReason?
    /// Test seam: hears each admission verdict, in order. Nothing keeps them otherwise.
    var verdictGiven: (@MainActor (_ sessionID: String, _ verdict: DeferredReportAdmission) -> Void)?
    /// Captured closes kept to retry that the store couldn't save, their first save included:
    /// only this holds them, so each drain saves them first. At most ``unsavedLimit``, the oldest
    /// dropped first; dropped on detach, as no drain follows.
    fileprivate(set) var unsaved: [PendingSessionCloseDTO] = []
    /// A first 404 proved these final closes never applied, but deleting an older snapshot
    /// failed. Keep the newest DTO and that proof until local deletion can precede its carry.
    fileprivate(set) var missingSettlements: [PendingSessionCloseDTO] = []
    static let unsavedLimit = 16
    /// Listening time of closes the server never applied, by media, for that media's next loaded
    /// session to report (``ProgressSyncer/creditCarriedListening()``). At most ``unsavedLimit``
    /// media, the oldest dropped first. Only memory holds it: dropped on detach, and lost on a
    /// relaunch, which undercounts but never counts twice.
    fileprivate(set) var carried: [(key: MediaKey, seconds: TimeInterval)] = []
    /// The listening time of kept closes the server answered 403 (#724), by session. Their rows
    /// stay in the store; automatic drains skip them, and a drain that releases the quarantine
    /// resends them. Only memory holds the mark, so a new scope's first drain retries them.
    var quarantined: [String: TimeInterval] = [:] {
        didSet {
            if triedFor.count > quarantined.count || !triedFor.keys.allSatisfy({ quarantined[$0] != nil }) {
                triedFor = triedFor.filter { quarantined[$0.key] != nil }
            }
        }
    }
    /// The release request each quarantined close was last tried under (#724), so one request
    /// resends it once however many drains it takes. Follows ``quarantined``: an entry goes with
    /// its mark.
    var triedFor: [String: Int] = [:]

    /// Whether a quarantined close that no capture is settling is still untried for `request`.
    func hasUntriedQuarantine(for request: Int) -> Bool {
        quarantined.keys.contains { !capturing.contains($0) && (triedFor[$0] ?? 0) < request }
    }

    /// The store calls after which state may have moved on (tests).
    enum Step: Sendable {
        /// Admission read the stored position; its checks run again next.
        case positionRead
        /// A resend's attempt time was saved; admission's checks run again next.
        case attemptSaved
        /// A captured close was saved while the coordinator's attempt is out.
        case captureSaved
        /// The coordinator's attempt settled; the capture saves its result next.
        case transportSettled
        /// A drain's close pass noted the sessions being captured; it reads the queue next.
        case passStarted
    }

    /// Test seam: runs after each ``Step``.
    var reached: (@MainActor (Step) async -> Void)?

    /// Waits until every captured close settled (tests). A held `/close` holds this too.
    func waitForCaptures() async {
        while let (id, task) = captures.first {
            await task.value
            captures[id] = nil
        }
    }

    /// Whether the drain's close pass leaves a session's close alone: its capture was under way
    /// when the pass began, began since, is under way now, has a newer unsaved DTO, or has a known
    /// first-404 settlement waiting on deletion. The older stored row is not authoritative yet.
    func passLeavesAlone(_ sessionID: String) -> Bool {
        capturing.contains(sessionID) || passCaptures?.contains(sessionID) == true
            || unsaved.contains { $0.sessionID == sessionID }
            || missingSettlements.contains { $0.sessionID == sessionID }
    }

    /// Holds a known-unapplied close whose snapshot could not be removed. A later drain retries
    /// only local cleanup; another network attempt or record lookup would lose the first-404 proof.
    func holdMissingSettlement(_ close: PendingSessionCloseDTO) {
        if let index = missingSettlements.firstIndex(where: { $0.sessionID == close.sessionID }) {
            missingSettlements[index] = close
        } else {
            missingSettlements.append(close)
        }
        while missingSettlements.count > Self.unsavedLimit {
            ProgressSyncer.logDroppedClose(
                missingSettlements.removeFirst().timeListened, reason: "too many missing closes couldn't be settled")
        }
    }

    /// Holds a close the store couldn't save until a drain saves it. A close of the same session
    /// replaces the older one: the newest state is the one a retry saves.
    func holdUnsaved(_ close: PendingSessionCloseDTO) {
        unsaved.removeAll {
            $0.key.serverConnectionID == close.key.serverConnectionID && $0.sessionID == close.sessionID
        }
        unsaved.append(close)
        while unsaved.count > Self.unsavedLimit {
            ProgressSyncer.logDroppedClose(unsaved.removeFirst().timeListened, reason: "too many couldn't be saved")
        }
    }

    /// Drops the unsaved closes, known-unapplied receipts and carried listening time, which no
    /// drain or session will report once the syncer is detached.
    func dropUnsaved() {
        for close in unsaved {
            ProgressSyncer.logDroppedClose(close.timeListened, reason: "it was never saved and the syncer detached")
        }
        unsaved = []
        for close in missingSettlements {
            ProgressSyncer.logDroppedClose(
                close.timeListened, reason: "its missing-session settlement was never saved and the syncer detached")
        }
        missingSettlements = []
        quarantined = [:]
        for held in carried {
            ProgressSyncer.logDroppedClose(held.seconds, reason: "it was carried and the syncer detached")
        }
        carried = []
    }

    /// Holds `seconds` for `key`'s next loaded session.
    func carry(_ seconds: TimeInterval, for key: MediaKey) {
        if let index = carried.firstIndex(where: { $0.key == key }) {
            carried[index].seconds += seconds
            return
        }
        carried.append((key, seconds))
        while carried.count > Self.unsavedLimit {
            ProgressSyncer.logDroppedClose(carried.removeFirst().seconds, reason: "too many media had time carried")
        }
    }

    /// Takes the time carried for `key`.
    func takeCarried(for key: MediaKey) -> TimeInterval? {
        carried.firstIndex { $0.key == key }.map { carried.remove(at: $0).seconds }
    }
}

extension ProgressSyncer {
    /// After a close with listening time: stores it once its position committed, while the
    /// coordinator's attempt is out, then settles it by that attempt's result. The store
    /// keeps it even if this syncer is detached meanwhile (an account switch lets the close go on).
    /// One kept to retry that was never saved, its settlement's save included, waits in
    /// ``CloseRetryQueue/unsaved`` for the next drain to save it. `ackedTotal` is the session's
    /// listening time the server acknowledged, and `inFlightTotal` that of its `/sync` still out,
    /// for a later 404's lookup.
    func retainClose(
        _ handoff: PlaybackCloseHandoff, for closing: ClosingSession, ackedTotal: TimeInterval,
        inFlightTotal: TimeInterval, token: PlaybackPositionToken?, quarantine: QuarantinedClose = .none
    ) {
        guard handoff.report.timeListened > 0, closing.key.serverConnectionID == service.serverConnectionID
        else { return }
        let queue = closeQueue
        let store = store
        let clock = clock
        let report = handoff.report
        let id = UUID()
        queue.capturing.insert(closing.sessionID)
        queue.passCaptures?.insert(closing.sessionID)
        queue.captures[id] = Task { [weak self] in
            defer {
                queue.capturing.remove(closing.sessionID)
                queue.captures[id] = nil
            }
            // A failed receipt means the position never committed: there is nothing to admit.
            var editedAt: Date?
            if (try? await handoff.position.wait()) != nil, let token {
                editedAt = await store.committedPlaybackEdit(token, for: closing.key)
            }
            var close = PendingSessionCloseDTO(
                key: closing.key, sessionID: closing.sessionID, currentTime: report.currentTime,
                timeListened: report.timeListened, duration: report.duration, positionEditedAt: editedAt,
                capturedAt: clock.now(), ackedTotal: ackedTotal, inFlightTotal: inFlightTotal)
            // A quarantined session's snapshot row (#724) is this close's row: settling it deletes it.
            var stored = quarantine.hasSnapshotRow
            if handoff.transport.result == nil, editedAt != nil {
                // The attempt may reach the server: a relaunch waits before resending it.
                var inFlight = close
                inFlight.lastAttemptAt = clock.now()
                do {
                    try await store.saveSessionClose(inFlight)
                    stored = true
                    await queue.reached?(.captureSaved)
                } catch {
                    logger.error("Saving a close to retry failed: \(Self.caseName(error), privacy: .public)")
                }
            }
            let result: Result<Bool, any Error>
            do { result = .success(try await handoff.transport.wait()) } catch { result = .failure(error) }
            if case .failure(let error) = result, !Self.isPermanent(error), editedAt == nil {
                // Admission could never send it (and it wasn't stored).
                Self.logDroppedClose(close.timeListened, reason: "its position never committed or was superseded")
                return
            }
            await queue.reached?(.transportSettled)
            let now = clock.now()
            let settlement: CloseSettlement
            // Read when the close settles: a sign-out can cancel a close that is out (#724).
            let endReason = queue.accountEndReason
            let keepsSuppressed = quarantine.keepsTime && (endReason == .signOut || endReason == .expired)
            if case .success(false) = result, keepsSuppressed {
                // A cancelled issued request may still run remotely. Preserve the ambiguity
                // delay even when suppression cannot tell whether anything was sent (#724).
                close.lastAttemptAt = now
                // Store the quarantined time for the next sign-in instead of dropping it.
                do {
                    try await store.saveSessionClose(close)
                    stored = true
                    settlement = .quarantined
                } catch {
                    logger.error("Saving a quarantined close failed: \(Self.caseName(error), privacy: .public)")
                    settlement = .storeFailed
                }
            } else if case .failure(let error) = result, Self.isNotFound(error), let self, !self.isDetached,
                !self.isTransportQuiesced
            {
                // The server no longer had the session when the attempt arrived, so nothing
                // applied (ADR 0007): its listening time goes to the media's next session.
                let settled = await self.settleMissingClose(close, .notApplied, stored: stored)
                if !settled, !self.isDetached, !self.isTransportQuiesced {
                    queue.holdMissingSettlement(close)
                }
                settlement = settled ? .finished : .storeFailed
            } else {
                settlement = await Self.settleClose(close, after: result, store: store, now: now, stored: stored)
            }
            // Kept to retry but never saved (the attempt failed before it could be, or its save
            // failed too): nothing but memory holds it now.
            // An older stored row (a quarantined session's snapshot) doesn't hold the newest state: a
            // failed save of the final close is kept too, so its extra time isn't lost (#724).
            var unsaved: PendingSessionCloseDTO?
            if settlement == .storeFailed {
                if case .failure(let error) = result, !Self.isPermanent(error) {
                    unsaved = Self.keptClose(close, after: error, now: now)
                } else if keepsSuppressed {
                    unsaved = close
                }
            }
            // A failed close of time already kept after 403 remains visible and waits for another
            // release. A transient failure is not evidence that the retained time synchronized.
            var isForbidden = false
            var keepsAfterFailure = false
            if case .failure(let error) = result {
                isForbidden = Self.isAmbiguousForbidden(error)
                keepsAfterFailure =
                    quarantine.keepsTime && endReason != .accountRemoved && !Self.isPermanent(error)
            }
            let keepsQuarantine =
                settlement != .finished && (isForbidden || settlement == .quarantined || keepsAfterFailure)
            queue.quarantined[closing.sessionID] = keepsQuarantine ? close.timeListened : nil
            self?.publishQuarantinedListening()
            // A close kept to retry, or one whose settlement couldn't be saved, waits for a drain.
            // A drain running now would end as completed and cancel that retry: mark it failed.
            // A quarantined close waits for the drain that releases it instead (#724).
            if settlement == .quarantined {
                return
            } else if settlement != .finished, let self, !self.isDetached, !self.isTransportQuiesced {
                if let unsaved { queue.holdUnsaved(unsaved) }
                self.drainOutcome.failed = true
                self.scheduleDrainRetry()
            } else if let unsaved {
                Self.logDroppedClose(unsaved.timeListened, reason: "it couldn't be saved to retry")
            }
        }
    }

    /// Retries local writes and first-404 settlement cleanup before each drain's network work.
    /// Only memory holds unsaved closes and known-unapplied receipts; a relaunch loses them. If
    /// a write fails again its DTO stays held, and this drain's failure schedules another try.
    func saveUnsavedCloses() async {
        while let close = closeQueue.unsaved.first {
            do {
                try await store.saveSessionClose(close)
            } catch {
                logger.error("Saving an unsaved close failed: \(Self.caseName(error), privacy: .public)")
                drainOutcome.failed = true
                return
            }
            if let index = closeQueue.unsaved.firstIndex(of: close) { closeQueue.unsaved.remove(at: index) }
        }
        // Preserve the exact known-unapplied final DTO if its older snapshot could not be
        // deleted. Delete first, then carry once; a failure leaves its stored row excluded below.
        for close in closeQueue.missingSettlements {
            guard !isDetached, !isTransportQuiesced else { return }
            guard await settleMissingClose(close, .notApplied, stored: true) else {
                drainOutcome.failed = true
                continue
            }
            if let index = closeQueue.missingSettlements.firstIndex(of: close) {
                closeQueue.missingSettlements.remove(at: index)
            }
        }
    }

    /// The drain's close step: resends each retained close that is due and admitted, settling
    /// it by the result. Returns `false` when the drain should stop.
    ///
    /// A close of a media in `held` waits for a later drain: its row's edits didn't all reach the
    /// server in this pass. A resend carries an older position, so it must follow them: after a
    /// mark as finished, the position alone would un-finish the item on the server, which then
    /// wins the next merge (the finished PATCH that would restore it is still pending).
    func retryRetainedCloses(holding held: Set<MediaKey>) async -> Bool {
        // A close being captured when the queue is read, or whose capture begins during this
        // pass, may settle while the pass is suspended on an earlier one, so the copy read here
        // is stale: the whole pass leaves it alone. A settlement that keeps the close schedules
        // another drain.
        assert(closeQueue.passCaptures == nil, "Drains run one at a time, so close passes never overlap")
        closeQueue.passCaptures = closeQueue.capturing
        defer { closeQueue.passCaptures = nil }
        await closeQueue.reached?(.passStarted)
        let closes: [PendingSessionCloseDTO]
        do {
            closes = try await store.sessionCloses(for: service.serverConnectionID)
        } catch {
            logger.error("Reading closes to retry failed: \(Self.caseName(error), privacy: .public)")
            drainOutcome.failed = true
            return false
        }
        // Another scope may have settled a quarantined close since: only stored or unsaved ones count.
        let known = Set(
            closes.map(\.sessionID) + closeQueue.unsaved.map(\.sessionID) + Array(closeQueue.capturing))
        closeQueue.quarantined = closeQueue.quarantined.filter { known.contains($0.key) }
        publishQuarantinedListening()
        for close in closes where !closeQueue.passLeavesAlone(close.sessionID) {
            // The row of the session playing now is a snapshot of its quarantine, not a close (#724).
            if current?.sessionID == close.sessionID { continue }
            // A 403 stopped the automatic retries (#724): only a releasing drain resends it.
            let isQuarantined = closeQueue.quarantined[close.sessionID] != nil
            if isQuarantined {
                // One try per release request: a close tried for it (it may have met 403 again)
                // waits for the next trigger.
                guard let request = drainReleaseRequest, (closeQueue.triedFor[close.sessionID] ?? 0) < request
                else { continue }
            }
            await waitForPendingWrites()
            guard !isDetached, !isTransportQuiesced, pendingPositions.isEmpty else { return false }
            if let last = close.lastAttemptAt, clock.now() < last + closeRetryDelay(afterAttempts: close.attempts) {
                // Not yet: the drain backs off and comes back.
                drainOutcome.failed = true
                continue
            }
            if close.failedLookups > 0 || clock.now() >= close.capturedAt + Self.closeSessionLifetime {
                // The server answered 404 and the lookup failed, or the session must have ended:
                // its stored record decides, and nothing is resent (admission can't hold it).
                guard await reconcileMissingClose(close) else { return false }
                noteTried(close)
                continue
            }
            guard !held.contains(close.key) else {
                drainOutcome.failed = true
                continue
            }
            var verdict = await admitDeferredReport(
                sessionID: close.sessionID, key: close.key, currentTime: close.currentTime,
                editedAt: close.positionEditedAt)
            if verdict == .send {
                guard let checked = await recordCloseAttempt(close) else {
                    drainOutcome.failed = true
                    return false
                }
                verdict = checked
            }
            closeQueue.verdictGiven?(close.sessionID, verdict)
            switch verdict {
            case .send:
                break
            case .skip(.quiesced):
                return false
            case .skip(.lookupFailed):
                drainOutcome.failed = true
                return false
            case .skip(.closeChanged), .skip(.finishedUnsent):
                // Its settlement may have kept it with no drain to come (a retired scope's):
                // the next drain reads it as saved. Or the row's finished edit must reach the
                // server first, which a later drain sends before it (#557).
                drainOutcome.failed = true
                continue
            case .skip:
                // Never resent (a newer session or position), so its session's stored record
                // decides if it counted, as for a 404: the retry delay above let any attempt that
                // reached the server apply first. Never counted, its time is carried (#383).
                guard await reconcileMissingClose(close) else { return false }
                noteTried(close)
                continue
            }
            guard
                let report = PlaybackSyncReport(
                    currentTime: close.currentTime, timeListened: close.timeListened, duration: close.duration)
            else {
                guard await deleteRetainedClose(close) else { return false }
                continue
            }
            let result: Result<Bool, any Error>
            do {
                try await service.closeSession(id: close.sessionID, report: report)
                result = .success(true)
            } catch {
                result = .failure(error)
            }
            if case .failure(let error) = result, Self.isNotFound(error) {
                // The session is gone: its stored record tells whether the close counted.
                guard await reconcileMissingClose(close) else { return false }
                noteTried(close)
                continue
            }
            let settlement = await Self.settleClose(close, after: result, store: store, now: clock.now())
            var isForbidden = false
            var keepsAfterFailure = false
            if case .failure(let error) = result {
                isForbidden = Self.isAmbiguousForbidden(error)
                keepsAfterFailure = isQuarantined && !Self.isPermanent(error)
            }
            if settlement != .finished && (settlement == .quarantined || isForbidden || keepsAfterFailure) {
                // Keep a failed release marked even when the outcome could not be saved: the
                // notice remains honest and only a new trigger may make another attempt.
                closeQueue.quarantined[close.sessionID] = close.timeListened
                if settlement == .storeFailed, case .failure(let error) = result {
                    closeQueue.holdUnsaved(Self.keptClose(close, after: error, now: clock.now()))
                }
            } else if settlement != .storeFailed {
                closeQueue.quarantined[close.sessionID] = nil
            }
            noteTried(close)
            publishQuarantinedListening()
            switch settlement {
            case .finished, .quarantined:
                continue
            case .kept:
                drainOutcome.failed = true
                if case .failure(let error) = result, Self.isOffline(error) { return false }
            case .storeFailed:
                drainOutcome.failed = true
                return false
            }
        }
        return true
    }

    /// Records that the releasing drain's request tried `close`, if it is still quarantined (it met
    /// 403 again); a close the attempt settled has no mark left (#724).
    private func noteTried(_ close: PendingSessionCloseDTO) {
        if let request = drainReleaseRequest, closeQueue.quarantined[close.sessionID] != nil {
            closeQueue.triedFor[close.sessionID] = request
        }
    }

    /// Saves a resend's attempt time before it goes out, as the coordinator's attempt is saved,
    /// so a relaunch while it is out waits ``reconcileDelay`` for it. The save is a claim: it
    /// happens only if the stored close is still the one the pass read, so a close that a
    /// capture settled meanwhile (another scope's included, which ``CloseRetryQueue/capturing``
    /// doesn't see) is neither recreated nor resent early. The save suspends, so admission's
    /// checks run again after it, with nothing after them before the send; the mark
    /// is taken in the same turn as admission's last check, so a reset or discard of the row
    /// meanwhile skips it. Returns the verdict that stands, or `nil` when the save failed and
    /// nothing may be sent. A skip after the save leaves that attempt time, which can only delay
    /// the close's next resend.
    private func recordCloseAttempt(_ close: PendingSessionCloseDTO) async -> DeferredReportAdmission? {
        let mark = deferredReportMark(for: close.key)
        do {
            guard try await store.claimSessionCloseAttempt(close, at: clock.now()) else { return .skip(.closeChanged) }
        } catch {
            logger.error("Saving a close's attempt failed: \(Self.caseName(error), privacy: .public)")
            return nil
        }
        await closeQueue.reached?(.attemptSaved)
        return deferredReportSkip(sessionID: close.sessionID, key: close.key, since: mark).map { .skip($0) }
            ?? .send
    }

    /// No resend before ``reconcileDelay`` after an attempt that may have reached the server,
    /// backed off like `/sync` after repeated failures.
    func closeRetryDelay(afterAttempts attempts: Int) -> TimeInterval {
        max(reconcileDelay, Self.syncBackoff(afterFailures: attempts))
    }

    enum CloseSettlement: Equatable {
        /// Acknowledged, or dropped for good.
        case finished
        /// Kept to retry.
        case kept
        /// Kept after an ambiguous 403 (#724), with no automatic retry.
        case quarantined
        /// The store couldn't save the result; the close stays as it was (in memory, for a
        /// capture's close never saved: ``CloseRetryQueue/unsaved``).
        case storeFailed
    }

    /// Removes an acknowledged or moot close and keeps one worth retrying (``keptClose(_:after:now:)``).
    static func settleClose(
        _ close: PendingSessionCloseDTO, after result: Result<Bool, any Error>, store: LocalProgressStore,
        now: Date, stored: Bool = true
    ) async -> CloseSettlement {
        switch result {
        case .success(true):
            break
        case .success(false):
            logDroppedClose(close.timeListened, reason: "the account ended")
        case .failure(let error) where isPermanent(error):
            // A 404 reaches here only for a capture whose syncer detached: nothing would report
            // its time (ADR 0007).
            logDroppedClose(close.timeListened, reason: "the server answered \(caseName(error))")
        case .failure(let error):
            do {
                try await store.saveSessionClose(keptClose(close, after: error, now: now))
                return isAmbiguousForbidden(error) ? .quarantined : .kept
            } catch {
                logger.error("Saving a close to retry failed: \(caseName(error), privacy: .public)")
                return .storeFailed
            }
        }
        guard stored else { return .finished }
        do {
            try await store.deleteSessionClose(
                serverConnectionID: close.key.serverConnectionID, sessionID: close.sessionID)
            return .finished
        } catch {
            logger.error("Removing a settled close failed: \(caseName(error), privacy: .public)")
            return .storeFailed
        }
    }

    /// The close kept to retry after `error`: one attempt more. Only an attempt that may have
    /// reached the server moves `lastAttemptAt`.
    static func keptClose(_ close: PendingSessionCloseDTO, after error: any Error, now: Date) -> PendingSessionCloseDTO
    {
        var kept = close
        kept.attempts += 1
        if !neverReachedServer(error), !wasTurnedAway(error) { kept.lastAttemptAt = now }
        return kept
    }

    private func deleteRetainedClose(_ close: PendingSessionCloseDTO) async -> Bool {
        do {
            try await store.deleteSessionClose(
                serverConnectionID: close.key.serverConnectionID, sessionID: close.sessionID)
            closeQueue.quarantined[close.sessionID] = nil
            publishQuarantinedListening()
            return true
        } catch {
            logger.error("Removing a skipped close failed: \(Self.caseName(error), privacy: .public)")
            drainOutcome.failed = true
            return false
        }
    }

    static func logDroppedClose(_ listened: TimeInterval, reason: String) {
        logger.info(
            "Dropped \(listened, privacy: .public) s of listening time from a session's close: \(reason, privacy: .public)"
        )
    }
}
