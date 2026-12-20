import ABSAPI
import ABSCore
import Foundation
import Observation

/// A scene phase, so ``SessionLifecycle`` doesn't import SwiftUI. The app maps
/// `ScenePhase` onto it.
public enum SessionScenePhase: Sendable, Hashable {
    case active
    case inactive
    case background
}

/// The ready session a change was chosen from (``SessionLifecycle/readySession``), including which
/// session of the account, so restarting it doesn't revive changes chosen from the earlier one.
public struct ReadySession: Hashable, Sendable {
    public let identity: SessionIdentity
    let sessionID: UInt64
    var readerActivation: ReaderAccountActivation? = nil

    // Reader proof is not ordinary lifecycle identity. Account actions and ConnectBackend must
    // remain valid when only credential proof becomes known or changes within the same session.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.identity == rhs.identity && lhs.sessionID == rhs.sessionID
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(identity)
        hasher.combine(sessionID)
    }
}

/// A derived-content-specific readiness key. Unlike ordinary ReadySession equality, this also
/// tracks credential proof, so a trusted readiness change can bind a NEW book/open source.
/// Captured values never upgrade themselves; stale work must retain its original source.
public struct ReaderContentReadiness: Hashable, Sendable {
    public let session: ReadySession

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.session == rhs.session && lhs.session.readerActivation == rhs.session.readerActivation
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(session)
        hasher.combine(session.readerActivation)
    }
}

/// Starts and ends the per-account session, in an order that keeps the library's progress seed
/// correct, and decides the ``AuthGate``.
///
/// One instance is shared by every window scene and CarPlay. Each part of the app with
/// per-account state registers as a ``SessionParticipant`` before ``start()``.
///
/// **Start order.** A session runs one fixed pipeline:
/// 1. ``SessionStage/connect`` participants, in registration order, with the
///    ``SessionSeeding`` seeder always first (the library connects).
/// 2. ``SessionSeeding/beginSeed(_:)``.
/// 3. ``SessionStage/progressSource`` participants, in registration order.
/// 4. ``SessionSeeding/seed(_:)`` (fetch progress, then seed), in its own task.
///
/// A participant's ``SessionStage`` is the only way into the pipeline, so anything that applies
/// progress is registered as ``SessionStage/progressSource`` and can't start before the seed
/// boundary: progress it applies is never dropped by the seed. When the same identity comes
/// back online or gets a new client, the session reconnects: the old seed is cancelled,
/// ``SessionSeeding/beginSeed(_:)`` marks a new boundary, every participant gets
/// ``SessionParticipant/sessionDidReconnect(_:)`` in start order, then a new seed runs. The
/// library stays connected to the same identity through a reconnect, so the boundary comes
/// first: the progress sources keep running, and anything they apply while a reconnect hook is
/// suspended lands after the boundary and survives the seed.
///
/// **End order.** The started participants end in reverse start order, so the progress sources
/// stop before the library clears, and only then does the account sign out, switch or get
/// removed. A switch from A to B ends A completely before B's pipeline starts. Before a sign-out,
/// switch or removal, every participant flushes, for at most `flushTimeout`; the teardown then
/// gets another `flushTimeout` in all. When the account's identity disappears by itself (the
/// server rejected the session), the same teardown runs with ``SessionEndReason/expired`` and
/// without a flush.
///
/// **A stale session.** The source can move on (expire, or show another account) before its
/// observation is reconciled. Every entry point that acts on the running session first checks
/// the source: a session it has left is ended (as expired, or as a switch) without a flush, and
/// participants never start, reconnect or flush for a session the source has already left.
///
/// Transitions run one at a time on the main actor, in call order. Participants must not await
/// a transition from inside one; they call ``requestSignOut(of:)``, which queues a sign-out
/// without waiting.
///
/// **Links.** ``linkEpoch`` advances whenever the account a waiting deep link was meant for goes
/// away, so a view that never saw the gate in between can still drop the link.
@MainActor @Observable
public final class SessionLifecycle {
    public private(set) var gate: AuthGate = .launching {
        didSet {
            if gate != oldValue, endsAccountOfWaitingLinks(gate) { linkEpoch += 1 }
        }
    }

    /// Advances each time the gate becomes one where the account a waiting link was meant for has
    /// gone: signing out, switching, connect or store unavailable. It never moves for
    /// `.launching` or `.ready`, so an `isOffline` change isn't a boundary. A ``PendingLink``
    /// carries the epoch it arrived in, which lets a view that missed a short-lived gate still
    /// tell that its link is stale. A `.ready` gate only follows one of these, or `.launching`,
    /// because the session ends (and the gate leaves `.ready`) before another identity starts.
    /// The epoch doesn't compare accounts, so a link that was waiting through a round trip back
    /// to the same account (a switch that lands where it began, or a sign-out that is reversed)
    /// is dropped as well; a mounted host normally takes a link at once, so this is rare.
    public private(set) var linkEpoch: UInt64 = 0

    /// How many ``switchAccount(to:from:)`` calls ended signed out (``AuthGate/connect``). The
    /// root watches this count, not the gate (whose changes SwiftUI may coalesce), to say why.
    public private(set) var signedOutSwitches = 0
    /// What the last of those threw, if it threw, such as an unreadable Keychain.
    public private(set) var signedOutSwitchError: (any Error)?
    /// The connection the last of those tried to switch to, whose session was rejected or
    /// unreadable; set before ``signedOutSwitches`` counts it.
    public private(set) var signedOutSwitchConnectionID: UUID?
    /// How many sessions finished their teardown: each participant's ``SessionParticipant/sessionWillEnd(_:)``
    /// returned, or was cut off after its synchronous part, so the library is cleared. Counted
    /// before the next session starts. Watch it to act on what an ended session leaves, such as the
    /// App Shortcuts' suggestions (``ShortcutParametersRefresher``).
    public private(set) var endedSessions = 0

    /// The session the gate shows as ready, for a screen to name as a change's origin; `nil`
    /// unless the gate is ready.
    public var readySession: ReadySession? {
        guard let identity = gate.identity, let running = session, running.context.identity == identity else {
            return nil
        }
        return ReadySession(
            identity: identity, sessionID: running.context.sessionID, readerActivation: running.readerActivation)
    }

    /// Trusted derived-ready projection. The immutable lifecycle-start fence/epoch is a ceiling:
    /// same-epoch unlock/migration/reauth can supply NEW proof, but departure/ABA cannot promote
    /// a stale lifecycle. No old ReadySession, source or callback is mutated or refreshed.
    public var readerContentReadiness: ReaderContentReadiness? {
        guard let ready = readySession, let anchor = ready.readerActivation,
            case .active(let live, _) = source.phase,
            live.connectionID == ready.identity.connectionID,
            live.userID.utf8.elementsEqual(ready.identity.userID.utf8)
        else { return nil }
        // Observe legitimate client replacement as well as account state. Token-only legacy
        // migration has no UI notification; it waits for a later trusted state/client event.
        _ = source.client
        guard let current = source.readerActivation(for: ready.identity),
            anchor.hasSameSourceEpoch(as: current), current.isCurrent
        else { return nil }
        var projected = ready
        projected.readerActivation = current
        return ReaderContentReadiness(session: projected)
    }

    /// Checks the ready gate, running session and live source synchronously, including offline
    /// sessions. This is not a session epoch: a source that leaves and returns to the same
    /// identity before reconciliation can still match. Long-running work also needs a separately
    /// revocable authority bound to the account session before it can suspend.
    public func isReady(identity: SessionIdentity, sessionID: UInt64) -> Bool {
        guard let ready = readySession, ready.identity == identity, ready.sessionID == sessionID,
            case .active(let sourceIdentity, _) = source.phase
        else { return false }
        return sourceIdentity == identity
    }

    @ObservationIgnored private let source: any AccountSessionSource
    @ObservationIgnored private let clock: any Clock<Duration>
    @ObservationIgnored private let flushTimeout: Duration
    @ObservationIgnored private var seeder: (any SessionSeeding)?
    @ObservationIgnored private var connectParticipants: [any SessionParticipant] = []
    @ObservationIgnored private var progressSources: [any SessionParticipant] = []
    @ObservationIgnored private var session: RunningSession?
    /// The session that ended last, if it expired: with none running, the first switch chosen
    /// from it still runs; one from a session another transition ended does nothing.
    @ObservationIgnored private var lastExpiredSession: UInt64?
    /// How many ``performAccountChange(from:_:)`` calls are running. No session starts until the
    /// last one finishes; an expiry still ends one.
    @ObservationIgnored private var accountChanges = 0
    @ObservationIgnored private var lastSessionID: UInt64 = 0
    @ObservationIgnored private var flushWorkers: [UInt64: [UInt64: Task<Void, Never>]] = [:]
    @ObservationIgnored private var lastFlushWorkerID: UInt64 = 0
    /// The session whose pipeline is starting, before it becomes ``session``.
    @ObservationIgnored private var beginning: SessionContext?
    @ObservationIgnored private var launch: Task<Void, Never>?
    @ObservationIgnored private var observation: Task<Void, Never>?
    /// The last queued transition; the next one waits for it.
    @ObservationIgnored private var tail: Task<Void, Never>?
    @ObservationIgnored private var lastTransitionID: UInt64 = 0
    /// The transition whose body is running, matched against ``TransitionScope/transitionID``.
    @ObservationIgnored private var runningTransition: UInt64?
    /// Reports a transition called from inside a running one, where it can't run. Tests record
    /// instead of stopping.
    @ObservationIgnored var reportMisuse: @MainActor (String) -> Void = { assertionFailure($0) }
    /// How many of the source's changes the observation has reconciled, its first value
    /// included. Tests wait for it so the observation is idle before they change the source.
    @ObservationIgnored private(set) var reconciledObservations = 0

    private struct RunningSession {
        var context: SessionContext
        let readerActivation: ReaderAccountActivation?
        let seeder: (any SessionSeeding)?
        /// The seeder first, then the other connect participants.
        let connect: [any SessionParticipant]
        let progressSources: [any SessionParticipant]
        var seed: Task<Void, Never>?

        /// In start order.
        var participants: [any SessionParticipant] { connect + progressSources }
    }

    /// - Parameters:
    ///   - clock: Times the flush and teardown budgets; tests pass a manual clock.
    ///   - flushTimeout: How long the flush, and then the whole teardown, may take before the
    ///     lifecycle continues. Unsent work stays in the durable stores.
    public init(
        source: any AccountSessionSource,
        clock: any Clock<Duration> = ContinuousClock(),
        flushTimeout: Duration = .seconds(3)
    ) {
        self.source = source
        self.clock = clock
        self.flushTimeout = flushTimeout
    }

    /// A lifecycle whose gate shows ``AuthGate/storeUnavailable(_:)`` once started, for when the
    /// local store couldn't be opened and no account source can be built.
    public convenience init(storeUnavailable error: any Error) {
        self.init(source: UnavailableAccountSource(error: error))
    }

    // MARK: Registration

    /// Adds a participant to the pipeline. Register everything before ``start()``.
    public func register(_ participant: any SessionParticipant, stage: SessionStage) {
        if launch != nil { assertionFailure("Register session participants before start()") }
        switch stage {
        case .connect: connectParticipants.append(participant)
        case .progressSource: progressSources.append(participant)
        }
    }

    /// Sets the library seeder, which also starts first and ends last. Register it once, before
    /// ``start()``.
    public func register(seeder: any SessionSeeding) {
        precondition(self.seeder == nil, "A session lifecycle has one seeder")
        if launch != nil { assertionFailure("Register the seeder before start()") }
        self.seeder = seeder
    }

    // MARK: Transitions

    /// Restores the saved session and starts following the account. Safe to call from every
    /// scene and CarPlay: only the first call runs, and every call returns once it's done (a
    /// call from inside the launch returns at once).
    ///
    /// If the source's `restore()` throws, the gate shows ``AuthGate/storeUnavailable(_:)`` for
    /// the rest of this instance's life; nothing retries it.
    public func start() async {
        if launch == nil {
            let restore = enqueue { () -> Bool in
                do {
                    try await self.source.restore()
                } catch {
                    self.gate = .storeUnavailable(SessionStoreError(error))
                    return false
                }
                await self.reconcile()
                return true
            }
            launch = Task {
                guard await restore.value else { return }
                self.observeSource()
            }
        }
        guard !isReentrant, let launch else { return }
        await launch.value
    }

    /// Flushes and ends the session, then signs out. Does nothing when already signed out.
    /// From inside a transition, use ``requestSignOut(of:)`` instead.
    ///
    /// If the source signed out of the session by itself before the sign-out's turn, as when
    /// a reconnect queued before it found the server version unsupported, which keeps the
    /// tokens, the session ends as expired and the sign-out still signs out of its connection
    /// (``AccountSessionSource/logout(connectionID:)``), unless something else ran since.
    ///
    /// The same holds if the source signs out by itself while the flush runs, as when the server
    /// rejects the session during it: the sign-out still signs out of the connection through
    /// ``AccountSessionSource/logout(connectionID:)`` unless the source shows an account again
    /// by then. For `AccountManager` the rejected tokens (and OpenID session) are already
    /// discarded at that point, so it saves only the local sign-out marker: no server request and
    /// no end-session URL. The lifecycle itself returns whatever URL the source returns.
    /// - Parameter origin: The session chosen to sign out of. At its turn, the sign-out does
    ///   nothing unless that session still runs, and never signs out an account the source shows
    ///   instead while the session ends.
    /// - Returns: An OpenID end-session URL to open, if the server returned one.
    @discardableResult
    public func signOut(of origin: ReadySession? = nil) async -> URL? {
        if rejectReentrant("signOut()") {
            if let context = session?.context ?? beginning { requestSignOut(of: context) }
            return nil
        }
        let chosen =
            origin ?? session.map { ReadySession(identity: $0.context.identity, sessionID: $0.context.sessionID) }
        return await serialized {
            guard await self.isStillRunning(origin, strictly: true) else {
                return await self.signOutAfterExpiry(of: chosen)
            }
            let url = await self.performSignOut(
                expectedIdentity: self.session?.context.identity, signsOutIfExpiredDuringFlush: true)
            return await self.signOutAfterExpiry(of: chosen) ?? url
        }
    }

    /// Signs out of `chosen`'s connection if the source signed out of that session by itself and
    /// it was the last session to end, with nothing active since.
    private func signOutAfterExpiry(of chosen: ReadySession?) async -> URL? {
        guard let chosen, session == nil, lastExpiredSession == chosen.sessionID, source.phase == .signedOut
        else { return nil }
        return await source.logout(connectionID: chosen.identity.connectionID)
    }

    /// Queues a sign-out of the session `context` describes, after the transitions already
    /// queued, without waiting for it. For participants and their tasks, for example on a
    /// rejected request; pass the participant's ``SessionContext``. When the sign-out's turn
    /// comes, it does nothing unless that same session (by ``SessionContext/sessionID``, not
    /// just the identity) is still running and the source hasn't moved to another identity, so
    /// a request from an ended session can't sign out a later one, even of the same account.
    /// If the source already signed out by itself, the session ends as expired instead, without
    /// a flush. There's no OpenID end-session URL to open this way.
    public func requestSignOut(of context: SessionContext) {
        _ = enqueue {
            if self.source.phase == .signedOut {
                await self.reconcile()
                return
            }
            guard let running = self.session, running.context.sessionID == context.sessionID,
                !self.sourceHasLeft(running.context.identity)
            else {
                Log.auth.info("Ignored a sign-out request from an ended session")
                return
            }
            _ = await self.performSignOut(expectedIdentity: running.context.identity)
        }
    }

    /// Flushes and ends the session, shows ``AuthGate/switching(from:)``, then switches to
    /// another saved connection and starts its session. If the switch fails and the account
    /// stays on the old connection, its session starts again.
    ///
    /// Returning doesn't mean `connectionID` is active: the server can reject its saved session
    /// or its version, which signs out (``AuthGate/connect``). Check ``gate``.
    /// - Parameter origin: The session the switch was chosen from, when it comes from its screen.
    ///   At its turn, the switch runs only if that session is still running, or expired meanwhile
    ///   (once): of two switches chosen from one session, even if the first failed, only it runs.
    public func switchAccount(to connectionID: UUID, from origin: ReadySession? = nil) async throws {
        if rejectReentrant("switchAccount(to:)") { return }
        let result: Result<Void, any Error> = await serialized {
            // A session an account change ended, while its sign-in runs, hasn't expired.
            guard await self.isStillRunning(origin, strictly: self.accountChanges > 0) else { return .success(()) }
            if self.session?.context.identity.connectionID == connectionID { return .success(()) }
            await self.endForAccountChange()
            let result: Result<Void, any Error>
            do {
                try await self.source.switch(to: connectionID)
                result = .success(())
            } catch {
                result = .failure(error)
            }
            await self.reconcile()
            if self.gate == .connect {
                if case .failure(let error) = result {
                    self.signedOutSwitchError = error
                } else {
                    self.signedOutSwitchError = nil
                }
                self.signedOutSwitchConnectionID = connectionID
                self.signedOutSwitches += 1
            }
            return result
        }
        try result.get()
    }

    /// Forgets a saved connection. Removing the active one flushes and ends its session with
    /// ``SessionEndReason/removed`` first; removing another one just calls through.
    /// - Returns: An OpenID end-session URL to open, if the server returned one.
    @discardableResult
    public func removeAccount(_ connectionID: UUID) async throws -> URL? {
        if rejectReentrant("removeAccount(_:)") { return nil }
        let result: Result<URL?, any Error> = await serialized {
            await self.endStaleSession()
            if let identity = self.session?.context.identity, identity.connectionID == connectionID {
                self.gate = .signingOut(from: identity)
                await self.endFlushing(.removed)
                self.showConnect()
            }
            let result: Result<URL?, any Error>
            do {
                result = .success(try await self.source.remove(connectionID))
            } catch {
                result = .failure(error)
            }
            await self.reconcile()
            return result
        }
        return try result.get()
    }

    /// Forgets a saved connection other than the active one, keeping the session running, as
    /// the server list does. Unlike ``removeAccount(_:)``, it never ends a session or signs out.
    /// - Parameters:
    ///   - connectionID: The connection to forget.
    ///   - origin: The session the removal was chosen from. At its turn, the removal does nothing
    ///     unless that session still runs.
    /// - Throws: ``AccountRemovalError/active`` when, at its turn, `connectionID` is the running
    ///   session's or the source's active connection, say after a switch queued before it from
    ///   another window; ``AccountRemovalError/originEnded`` when `origin` no longer runs. Either
    ///   way nothing is removed. Otherwise, whatever the source's removal throws.
    public func removeInactiveAccount(_ connectionID: UUID, from origin: ReadySession? = nil) async throws {
        if rejectReentrant("removeInactiveAccount(_:from:)") { return }
        let result: Result<Void, any Error> = await serialized {
            guard await self.isStillRunning(origin, strictly: true) else {
                return .failure(AccountRemovalError.originEnded)
            }
            if self.session?.context.identity.connectionID == connectionID
                || self.source.phase.identity?.connectionID == connectionID
            {
                Log.auth.info("Didn't remove the active account")
                return .failure(AccountRemovalError.active)
            }
            let result: Result<Void, any Error>
            do {
                _ = try await self.source.remove(connectionID)
                result = .success(())
            } catch {
                result = .failure(error)
            }
            await self.reconcile()
            return result
        }
        try result.get()
    }

    /// Signs in to another account while signed in: flushes and ends the session with
    /// ``SessionEndReason/switch``, shows ``AuthGate/switching(from:)``, runs `body` (the
    /// connect flow's sign-in), then follows wherever the account ended up, whether `body`
    /// returned, threw or was cancelled. If the account is still the old one, its session starts
    /// again. No session starts while any change's body runs, so overlapping calls (say, from
    /// two scenes) follow the account once, when the last one finishes. An expiry during a body
    /// still ends whatever is running.
    ///
    /// The gate changes while `body` runs, so present the sign-in UI (the web sign-in's
    /// presentation anchor) outside the gated content, or keep the current shell on screen
    /// while the gate is ``AuthGate/switching(from:)``; otherwise the sign-in is torn down
    /// with the shell.
    /// - Parameter origin: The session the change was chosen from (the add-server sheet's). At
    ///   its turn, the change does nothing unless that session still runs.
    /// - Returns: Whether `body` ran.
    @discardableResult
    public func performAccountChange(
        from origin: ReadySession? = nil, _ body: @MainActor () async throws -> Void
    ) async rethrows -> Bool {
        if rejectReentrant("performAccountChange(_:)") { return false }
        let proceeds = await serialized { () -> Bool in
            if origin != nil, await !self.isStillRunning(origin, strictly: true) { return false }
            // Counted at its turn, so a change refused here never holds up a queued switch.
            self.accountChanges += 1
            await self.endForAccountChange()
            return true
        }
        guard proceeds else { return false }
        do {
            try await body()
        } catch {
            await finishAccountChange()
            throw error
        }
        await finishAccountChange()
        return true
    }

    /// Runs `body`, which reconnects `origin`'s offline account (``AccountManager/reconnect(_:)``),
    /// in turn with the other transitions, so it never overlaps a sign-out's or a switch's
    /// teardown: one queued before it leaves nothing to reconnect, and one queued after it waits
    /// until the reconnect has signed in, stayed offline or signed out. At its turn it does
    /// nothing unless `origin` still runs offline.
    /// - Returns: Whether `body` ran.
    @discardableResult
    public func reconnect(_ origin: ReadySession, using body: @escaping @MainActor @Sendable () async -> Void) async
        -> Bool
    {
        if rejectReentrant("reconnect(_:using:)") { return false }
        return await serialized {
            guard await self.isStillRunning(origin, strictly: true),
                self.gate == .ready(origin.identity, isOffline: true)
            else { return false }
            await body()
            return true
        }
    }

    /// Resolves a continued Handoff activity's account to a connection on this device through
    /// the account source (``HandoffActivity/resolve(using:)``), before the scene opens its link.
    /// It waits for the launch first (``start()``), whose restore loads the saved connections: on
    /// a cold launch the activity can arrive before them.
    public func resolve(_ activity: HandoffActivity) async -> HandoffResolution {
        await start()
        return await activity.resolve(using: source)
    }

    /// Flushes the running session when a scene goes to the background, for at most the flush
    /// timeout. It doesn't wait for, or hold up, other transitions. Called from a participant's
    /// task, its flush tasks carry that task's stale transition ID, which is harmless: they
    /// start no transitions. When the source has already left the session (expired, or shows
    /// another account), it doesn't flush; it queues a reconcile, which ends the session.
    public func handle(scenePhase: SessionScenePhase) async {
        guard scenePhase == .background, let running = session else { return }
        guard !sourceHasLeft(running.context.identity) else {
            _ = enqueue { await self.reconcile() }
            return
        }
        await flush(running.participants, sessionID: running.context.sessionID)
    }

    /// - Parameter signsOutIfExpiredDuringFlush: Whether the source signing out by itself while the
    ///   flush runs (an expiry) still signs out of the session's connection afterwards, as a
    ///   screen's explicit sign-out does; a participant's request doesn't.
    private func performSignOut(
        expectedIdentity: SessionIdentity? = nil, signsOutIfExpiredDuringFlush: Bool = false
    ) async -> URL? {
        await endStaleSession()
        guard source.phase != .signedOut else {
            // Signed out by itself and not reconciled yet: an expiry, not a sign-out.
            await reconcile()
            return nil
        }
        // The source's client at this transition's turn, not the session context's, which a queued
        // reconnect leaves stale until it is reconciled. Held strongly, until this returns, so a
        // freed client's address can't match a new one. No credential snapshot is captured, but
        // the client keeps its credentials actor and cookie jar alive meanwhile. A different client
        // for an active account is a sign-in that completed since, including one with identical
        // tokens: the sign-out never signs it out.
        let endingClient = source.client
        if let identity = session?.context.identity { gate = .signingOut(from: identity) }
        await endFlushing(.signOut)
        if let expectedIdentity, sourceHasLeft(expectedIdentity) || sourceReplacedClient(of: endingClient) {
            let expired = source.phase == .signedOut
            await reconcile()
            guard expired, signsOutIfExpiredDuringFlush else { return nil }
            return await signOutAfterExpiryDuringFlush(of: expectedIdentity)
        }
        showConnect()
        let url = await source.logout()
        await reconcile()
        return url
    }

    /// Whether the source shows an account with another client than `client`: an account that
    /// signed in again, even as the same account, since the sign-out began.
    private func sourceReplacedClient(of client: APIClient?) -> Bool {
        guard case .active = source.phase else { return false }
        return source.client !== client
    }

    /// Signs out of `identity`'s connection after its session expired during an explicit sign-out's
    /// flush, unless the source shows an account by now. The source's own checks
    /// (``AccountSessionSource/logout(connectionID:)``) keep a newer sign-in of the same connection
    /// signed in while it is active, pending or has stored its session since the connection left. A
    /// newer sign-in that itself left again is not told apart from the expired session.
    private func signOutAfterExpiryDuringFlush(of identity: SessionIdentity) async -> URL? {
        guard session == nil, source.phase == .signedOut else { return nil }
        return await source.logout(connectionID: identity.connectionID)
    }

    /// Whether `origin` (`nil` matches any) is still running, ending a session the source left
    /// first. Unless `strictly`, so does an `origin` that expired with nothing running since.
    private func isStillRunning(_ origin: ReadySession?, strictly: Bool) async -> Bool {
        await endStaleSession()
        guard let origin else { return true }
        let running = session?.context
        if running.map({ $0.identity == origin.identity && $0.sessionID == origin.sessionID }) ?? false { return true }
        if running == nil, !strictly, lastExpiredSession == origin.sessionID {
            // Only the first switch from it, even if that one fails without starting a session.
            lastExpiredSession = nil
            return true
        }
        Log.auth.info("Ignored an account change chosen from an account that is no longer signed in")
        // Follows the source, in case the stale session just ended.
        await reconcile()
        return false
    }

    private func finishAccountChange() async {
        await serialized {
            self.accountChanges -= 1
            guard self.accountChanges == 0 else { return }
            await self.reconcile()
        }
    }

    // MARK: Pipeline

    private func observeSource() {
        let source = self.source
        // Not cancelled on deinit: the app keeps one lifecycle for the whole process. The loop
        // holds it weakly, so a released lifecycle's loop ends at the source's next change.
        observation = Task { [weak self] in
            let changes = Observations { @MainActor in
                (source.phase, source.client.map { ObjectIdentifier($0) })
            }
            for await _ in changes {
                guard let self else { return }
                await self.serialized { await self.reconcile() }
                self.reconciledObservations += 1
            }
        }
    }

    /// Brings the session and gate in line with the source, until the source stops changing.
    private func reconcile() async {
        if case .storeUnavailable = gate { return }
        var handled: AccountSessionPhase?
        var handledClient: APIClient?
        while handled != source.phase || handledClient !== source.client {
            let phase = source.phase
            let client = source.client
            handled = phase
            handledClient = client
            switch phase {
            case .restoring:
                // Keep the gate: launching at launch, or switching during a switch.
                break
            case .signedOut:
                await end(.expired)
                showConnect()
            case .active(let identity, let isOffline):
                // Deferred to the last account change's end; the gate stays switching.
                guard accountChanges == 0 else { break }
                if let running = session, running.context.identity == identity {
                    await update(running, to: running.context.with(client: client, isOffline: isOffline))
                } else if session != nil {
                    await end(.switch)
                    // The source may have moved on during the teardown; look again before starting.
                    handled = nil
                    continue
                } else {
                    lastSessionID += 1
                    await begin(
                        SessionContext(
                            identity: identity, client: client, isOffline: isOffline, sessionID: lastSessionID))
                }
                if session?.context.identity == identity, !sourceHasLeft(identity) {
                    gate = .ready(identity, isOffline: isOffline)
                }
            }
        }
    }

    private func begin(_ context: SessionContext) async {
        let readerActivation = source.readerActivation(for: context.identity)
        beginning = context
        defer { beginning = nil }
        let seeder = self.seeder
        let connect: [any SessionParticipant] = (seeder.map { [$0] } ?? []) + connectParticipants
        // Once the source leaves the identity, start nothing more: the session keeps only what
        // started, and the reconcile loop ends it next.
        var startedConnect: [any SessionParticipant] = []
        var startedSources: [any SessionParticipant] = []
        for participant in connect {
            guard !sourceHasLeft(context.identity) else { break }
            await participant.sessionDidStart(context)
            startedConnect.append(participant)
        }
        if startedConnect.count == connect.count, !sourceHasLeft(context.identity) {
            await seeder?.beginSeed(context)
            for participant in progressSources {
                guard !sourceHasLeft(context.identity) else { break }
                await participant.sessionDidStart(context)
                startedSources.append(participant)
            }
        }
        let isComplete = startedSources.count == progressSources.count && !sourceHasLeft(context.identity)
        session = RunningSession(
            context: context, readerActivation: readerActivation, seeder: startedConnect.isEmpty ? nil : seeder,
            connect: startedConnect, progressSources: startedSources,
            seed: isComplete ? startSeed(seeder, context) : nil)
    }

    /// Runs the online part of the pipeline again when the identity came back online or got a
    /// new client.
    private func update(_ running: RunningSession, to context: SessionContext) async {
        let reconnected =
            (running.context.isOffline && !context.isOffline) || running.context.client !== context.client
        session?.context = context
        guard reconnected else { return }
        running.seed?.cancel()
        // The boundary first: progress applied while a hook below is suspended survives the seed.
        await running.seeder?.beginSeed(context)
        for participant in running.participants {
            guard !sourceHasLeft(context.identity) else { return }
            await participant.sessionDidReconnect(context)
        }
        guard !sourceHasLeft(context.identity) else { return }
        session?.seed = startSeed(running.seeder, context)
    }

    private func startSeed(_ seeder: (any SessionSeeding)?, _ context: SessionContext) -> Task<Void, Never>? {
        guard let seeder else { return nil }
        return Task { await seeder.seed(context) }
    }

    /// Ends the running session, if any, without flushing.
    ///
    /// Before anything suspends, a gate still showing ``AuthGate/ready(_:isOffline:)`` moves on,
    /// so the root never shows a shell whose services are stopping: to
    /// ``AuthGate/switching(from:)`` for a switch, which also covers the next session's start,
    /// and to ``AuthGate/signingOut(from:)`` otherwise. A gate a transition already set is kept.
    ///
    /// The whole teardown shares one `flushTimeout` budget. Every participant is still called in
    /// order, but once the budget is spent the lifecycle waits for each only until its
    /// synchronous part ran, then cancels it and moves on.
    private func end(_ reason: SessionEndReason) async {
        guard let running = session else { return }
        session = nil
        source.endActivation(of: running.context.identity)
        lastExpiredSession = reason == .expired ? running.context.sessionID : nil
        running.seed?.cancel()
        if let workers = flushWorkers.removeValue(forKey: running.context.sessionID) {
            for worker in workers.values { worker.cancel() }
        }
        if case .ready = gate {
            let identity = running.context.identity
            gate = reason == .switch ? .switching(from: identity) : .signingOut(from: identity)
        }
        let clock = clock
        let timeout = flushTimeout
        let deadline = Deadline()
        let timer = Task {
            try? await clock.sleep(for: timeout)
            deadline.pass()
        }
        for participant in running.participants.reversed() {
            let started = Signal()
            let step = Signal()
            let finished = Signal()
            let worker = Task {
                started.fire()
                await participant.sessionWillEnd(reason)
                finished.fire()
                step.fire()
            }
            // The worker's synchronous part runs in the same main-actor job as `started.fire()`.
            await started.wait()
            await deadline.wait(for: step)
            if !finished.isFired { worker.cancel() }
        }
        timer.cancel()
        endedSessions += 1
    }

    /// Flushes and ends the session with `reason`; or, when the source already signed out by
    /// itself (an expiry not reconciled yet), ends it as expired without flushing.
    private func endFlushing(_ reason: SessionEndReason) async {
        guard let running = session else { return }
        guard source.phase != .signedOut else {
            await end(.expired)
            return
        }
        await flush(running.participants, sessionID: running.context.sessionID)
        await end(reason)
    }

    /// Whether the source no longer shows `identity`: it signed out or shows another account.
    /// While it restores, it hasn't left yet.
    private func sourceHasLeft(_ identity: SessionIdentity) -> Bool {
        switch source.phase {
        case .signedOut: true
        case .restoring: false
        case .active(let current, _): current != identity
        }
    }

    /// Ends the running session, without a flush, if the source has left it before its
    /// observation was reconciled: as expired when the source signed out, as a switch when it
    /// shows another account. Starts nothing; the caller's reconcile does.
    private func endStaleSession() async {
        guard let identity = session?.context.identity, sourceHasLeft(identity) else { return }
        if source.phase == .signedOut {
            await end(.expired)
            showConnect()
        } else {
            gate = .switching(from: identity)
            await end(.switch)
        }
    }

    private func endForAccountChange() async {
        await endStaleSession()
        guard let identity = session?.context.identity else { return }
        gate = .switching(from: identity)
        await endFlushing(.switch)
    }

    /// Flushes `participants` concurrently, for at most `flushTimeout` in all; then cancels the
    /// flushes still running. The timeout doesn't wait for a flush that ignores cancellation.
    private func flush(_ participants: [any SessionParticipant], sessionID: UInt64) async {
        let clock = clock
        let timeout = flushTimeout
        let done = Signal()
        lastFlushWorkerID += 1
        let workerID = lastFlushWorkerID
        let worker = Task { [weak self] in
            await withTaskGroup(of: Void.self) { group in
                for participant in participants.reversed() {
                    group.addTask { await participant.flush() }
                }
            }
            self?.removeFlushWorker(sessionID: sessionID, workerID: workerID)
            done.fire()
        }
        flushWorkers[sessionID, default: [:]][workerID] = worker
        let timer = Task {
            try? await clock.sleep(for: timeout)
            done.fire()
        }
        await done.wait()
        worker.cancel()
        timer.cancel()
    }

    private func removeFlushWorker(sessionID: UInt64, workerID: UInt64) {
        flushWorkers[sessionID]?[workerID] = nil
        if flushWorkers[sessionID]?.isEmpty == true {
            flushWorkers[sessionID] = nil
        }
    }

    private func endsAccountOfWaitingLinks(_ gate: AuthGate) -> Bool {
        if case .switching = gate { return true }
        return !SceneContent(gate).holdsLinks
    }

    private func showConnect() {
        if case .storeUnavailable = gate { return }
        gate = .connect
    }

    // MARK: Queue

    /// Whether the caller runs inside the transition that's running now, where awaiting the
    /// queue would deadlock. A task a participant spawned carries its transition's ID, which
    /// stops matching once that transition finishes.
    private var isReentrant: Bool {
        guard let id = TransitionScope.transitionID else { return false }
        return id == runningTransition
    }

    /// Fails `operation` when called from inside the running transition.
    private func rejectReentrant(_ operation: StaticString) -> Bool {
        guard isReentrant else { return false }
        Log.auth.fault("\(operation, privacy: .public) was called from inside a session transition")
        reportMisuse("\(operation) was called from inside a session transition")
        return true
    }

    /// Queues `body` after every transition queued before it.
    private func enqueue<T: Sendable>(_ body: @escaping @MainActor @Sendable () async -> T) -> Task<T, Never> {
        let previous = tail
        let task = Task {
            await previous?.value
            self.lastTransitionID += 1
            let id = self.lastTransitionID
            self.runningTransition = id
            let value = await TransitionScope.$transitionID.withValue(id) { await body() }
            self.runningTransition = nil
            return value
        }
        tail = Task { _ = await task.value }
        return task
    }

    private func serialized<T: Sendable>(_ body: @escaping @MainActor @Sendable () async -> T) async -> T {
        await enqueue(body).value
    }
}

/// Why ``SessionLifecycle/removeInactiveAccount(_:from:)`` removed nothing.
public enum AccountRemovalError: Error, Sendable, Equatable {
    /// The connection is the active one; signing out of it is Log Out's job.
    case active
    /// The session the removal was chosen from no longer runs.
    case originEnded
}

/// The ``SessionLifecycle`` transition the current task belongs to, including the participant
/// calls it makes and the tasks they start.
private enum TransitionScope {
    @TaskLocal static var transitionID: UInt64?
}

/// Lets its waiter through once fired.
@MainActor
private final class Signal {
    private(set) var isFired = false
    private var continuation: CheckedContinuation<Void, Never>?

    func fire() {
        guard !isFired else { return }
        isFired = true
        continuation?.resume()
        continuation = nil
    }

    func wait() async {
        guard !isFired else { return }
        await withCheckedContinuation { continuation = $0 }
    }
}

/// A teardown budget: waits for a step only until the budget is spent.
@MainActor
private final class Deadline {
    private var hasPassed = false
    private var step: Signal?

    func pass() {
        hasPassed = true
        step?.fire()
    }

    func wait(for step: Signal) async {
        guard !hasPassed else { return }
        self.step = step
        await step.wait()
        self.step = nil
    }
}

/// The source of ``SessionLifecycle/init(storeUnavailable:)``: never signed in, and its restore
/// throws the store's error.
@MainActor @Observable
private final class UnavailableAccountSource: AccountSessionSource {
    let phase = AccountSessionPhase.signedOut
    let client: APIClient? = nil
    private let error: any Error

    init(error: any Error) {
        self.error = error
    }

    func restore() async throws { throw error }
    func logout() async -> URL? { nil }
    func `switch`(to connectionID: UUID) async throws { throw error }
    func remove(_ connectionID: UUID) async throws -> URL? { throw error }
}

extension SessionContext {
    fileprivate func with(client: APIClient?, isOffline: Bool) -> SessionContext {
        SessionContext(identity: identity, client: client, isOffline: isOffline, sessionID: sessionID)
    }
}
