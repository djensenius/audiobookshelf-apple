import Dispatch
import Foundation
import Observation

/// Caller-supplied identity for the exact media source. A revision must change when the
/// source changes and must never be reused for a different source. This type does not
/// establish a file lease or validate a revision.
public struct TranscriptionSource: Sendable, Hashable {
    public let itemID: String
    public let episodeID: String?
    public let revision: String

    public init(itemID: String, episodeID: String?, revision: String) {
        self.itemID = itemID
        self.episodeID = episodeID
        self.revision = revision
    }
}

public struct TranscriptionJob: Sendable, Hashable {
    public let id: UUID
    public let identity: SessionIdentity
    public let sessionID: UInt64
    public let source: TranscriptionSource
}

/// A fake engine can return an opaque completion token or report unavailability.
/// The token is not transcript content or a file. Real engines and storage are not wired.
public enum TranscriptionEngineResult: Sendable, Equatable {
    case completed(UUID)
    case unavailable
}

public protocol TranscriptionJobEngine: Sendable {
    /// Performs one job. Call `working` only after work has actually begun, and await each
    /// call before sending another: this boundary does not create an unbounded update queue.
    /// A conformer must not publish or persist output itself, and must keep expensive work off
    /// the main actor. Its cancellation-handler scope must also run off the main actor:
    /// a blocking handler can otherwise block the scope's exit. Cancellation is cooperative.
    func run(_ job: TranscriptionJob, working: @escaping @Sendable () async -> Void) async throws
        -> TranscriptionEngineResult
}

public enum TranscriptionJobState: Sendable, Equatable {
    case queued
    case starting
    case working
    case awaitingReadiness
    case cancelling
    case cancelled
    case failed
    case unavailable
    case completed
}

public struct TranscriptionJobStatus: Sendable, Equatable {
    public let job: TranscriptionJob
    public let state: TranscriptionJobState
}

public enum TranscriptionJobStart: Sendable, Equatable {
    case accepted(UUID)
    case busy
    case stale
}

/// A one-way authorization for one exact lifecycle session. Revocation is synchronous and
/// permanent; a new session, even of the same account, needs a different authority.
@MainActor
public final class TranscriptionSessionAuthority {
    public let identity: SessionIdentity
    public let sessionID: UInt64
    public private(set) var isRevoked = false
    private var onRevoke: (@MainActor () -> Void)?

    public init(identity: SessionIdentity, sessionID: UInt64) {
        self.identity = identity
        self.sessionID = sessionID
    }

    public func revoke() {
        guard !isRevoked else { return }
        isRevoked = true
        let notify = onRevoke
        onRevoke = nil
        notify?()
    }

    fileprivate func attach(_ notify: @escaping @MainActor () -> Void) -> Bool {
        guard !isRevoked, onRevoke == nil else { return false }
        onRevoke = notify
        return true
    }

    fileprivate func detach() { onRevoke = nil }
}

/// Cancels off-main and acknowledges exactly once on the main actor after cancellation returns.
typealias TranscriptionCancellationDispatch =
    @MainActor (Task<Void, Never>, @escaping @MainActor @Sendable () -> Void) -> Void

/// One app-owned coordinator holds at most one live engine call and ten waiting jobs.
/// Its owner must retain one coordinator across views and sessions. This unwired foundation
/// does not guarantee execution while backgrounded or after process termination.
///
/// The caller must supply an authority bound to the exact account-source session at lifecycle
/// session creation, before any suspension. Its producer must synchronously revoke it when
/// that account session expires, leaves, or is replaced, even if the same identity returns
/// before lifecycle observation. It must also revoke before a sign-out, switch or removal
/// flush begins. Never recreate an authority for an existing lifecycle session.
/// `sessionWillEnd` and instantaneous phase/identity checks alone cannot provide this guarantee.
/// No production producer exists yet: do not integrate this coordinator until one does.
///
/// The caller also supplies current-session readiness and current-source authorization. The
/// former must require the matching lifecycle ready session and the live account source active
/// for that identity; ``SessionLifecycle/isReady(identity:sessionID:)`` checks both. These
/// synchronous callbacks must fail closed, not mutate authorization, reenter this coordinator
/// or do I/O. All three are checked at admission, before engine entry,
/// on updates, and before completion is published. Update the media authority and call
/// ``invalidateMedia(identity:sessionID:itemID:episodeID:)`` without an intervening suspension
/// when a source is replaced or removed. When readiness changes, the owner must call
/// ``readinessDidChange(identity:sessionID:)``; ``sessionDidReconnect(_:)`` also calls it.
/// A temporarily unready session retains at most one unstarted job or terminal outcome in the
/// active slot and keeps its bounded queue. No result is published until the same authority,
/// session and source pass all checks again.
/// Revocation immediately retires the session and requests cancellation of its worker.
/// Cancellation suppresses publication immediately and signals the engine off the main actor.
/// The live slot is held until both the engine and its cancellation signal return. A stuck
/// cancellation handler can therefore stall the queue, but cannot accumulate signal tasks.
///
/// Only a current successful completion invokes `publish`; the coordinator does not own,
/// clear, or retain prior results, audio or text. The synchronous callback receives an
/// opaque token; future asynchronous or durable publication needs its own atomic
/// session/source authorization and file ownership. Neither this coordinator nor its
/// engine protocol guarantees privacy, a stable input file, or speech-format compatibility.
@MainActor
@Observable
public final class TranscriptionJobs: SessionParticipant {
    public static let maximumWaiting = 10

    /// The current session's active job, including one awaiting readiness; nil while a retired
    /// session's worker drains.
    public private(set) var active: TranscriptionJobStatus?
    public private(set) var waiting: [TranscriptionJobStatus] = []
    /// Only the latest terminal status for the current session is retained.
    public private(set) var latest: TranscriptionJobStatus?
    /// Also true while a cancelled or retired worker or its cancellation signal is draining.
    public private(set) var isWorkerBusy = false

    @ObservationIgnored private let engine: any TranscriptionJobEngine
    @ObservationIgnored private let sessionAuthority: @MainActor (SessionContext) -> TranscriptionSessionAuthority?
    @ObservationIgnored private let isSessionReady: @MainActor (TranscriptionJob) -> Bool
    @ObservationIgnored private let isSourceCurrent: @MainActor (TranscriptionJob) -> Bool
    @ObservationIgnored private let publish: @MainActor (TranscriptionJob, UUID) -> Void
    @ObservationIgnored private var cancellationDispatch: TranscriptionCancellationDispatch = { task, acknowledge in
        DispatchQueue.global(qos: .utility).async {
            task.cancel()
            Task { @MainActor in acknowledge() }
        }
    }
    @ObservationIgnored private var session: Session?
    @ObservationIgnored private var worker: Worker?
    @ObservationIgnored private var parked: Parked?

    private struct Session {
        let identity: SessionIdentity
        let id: UInt64
        let authority: TranscriptionSessionAuthority
    }

    private struct Worker {
        let job: TranscriptionJob
        var invalidated = false
        var discard = false
        var cancellationRequested = false
        var cancellationInFlight = false
        var exited = false
        var task: Task<Void, Never>?
    }

    private enum Parked {
        case unstarted(TranscriptionJob)
        case terminal(TranscriptionJob, TranscriptionJobState, UUID?)

        var job: TranscriptionJob {
            switch self {
            case .unstarted(let job), .terminal(let job, _, _): job
            }
        }
    }

    public init(
        engine: any TranscriptionJobEngine,
        sessionAuthority: @escaping @MainActor (SessionContext) -> TranscriptionSessionAuthority?,
        isSessionReady: @escaping @MainActor (TranscriptionJob) -> Bool,
        isSourceCurrent: @escaping @MainActor (TranscriptionJob) -> Bool,
        publish: @escaping @MainActor (TranscriptionJob, UUID) -> Void
    ) {
        self.engine = engine
        self.sessionAuthority = sessionAuthority
        self.isSessionReady = isSessionReady
        self.isSourceCurrent = isSourceCurrent
        self.publish = publish
    }

    convenience init(
        engine: any TranscriptionJobEngine,
        sessionAuthority: @escaping @MainActor (SessionContext) -> TranscriptionSessionAuthority?,
        isSessionReady: @escaping @MainActor (TranscriptionJob) -> Bool,
        isSourceCurrent: @escaping @MainActor (TranscriptionJob) -> Bool,
        publish: @escaping @MainActor (TranscriptionJob, UUID) -> Void,
        cancellationDispatch: TranscriptionCancellationDispatch?
    ) {
        self.init(
            engine: engine, sessionAuthority: sessionAuthority, isSessionReady: isSessionReady,
            isSourceCurrent: isSourceCurrent, publish: publish)
        if let cancellationDispatch { self.cancellationDispatch = cancellationDispatch }
    }

    /// Replaces the session, even when the identity is the same. No work starts here.
    public func sessionDidStart(_ context: SessionContext) async {
        invalidateSession()
        guard let authority = sessionAuthority(context), !authority.isRevoked,
            authority.identity == context.identity, authority.sessionID == context.sessionID
        else { return }
        guard
            authority.attach({ [weak self, weak authority] in
                guard let self, let authority, self.session?.authority === authority else { return }
                self.invalidateSession()
            })
        else { return }
        session = Session(identity: context.identity, id: context.sessionID, authority: authority)
    }

    public func sessionDidReconnect(_ context: SessionContext) async {
        readinessDidChange(identity: context.identity, sessionID: context.sessionID)
    }

    /// Retries parked work and the queue after readiness changes. Calls from an old session
    /// do nothing; notifications never authorize work without rechecking all authorities.
    public func readinessDidChange(identity: SessionIdentity, sessionID: UInt64) {
        guard session?.identity == identity, session?.id == sessionID else { return }
        resumeParked()
    }

    /// Invalidates and requests cancellation before returning, without awaiting the engine.
    public func sessionWillEnd(_ reason: SessionEndReason) async {
        invalidateSession()
    }

    /// Only an explicit start can admit work. A busy response is not retained or queued.
    public func start(identity: SessionIdentity, sessionID: UInt64, source: TranscriptionSource)
        -> TranscriptionJobStart
    {
        let job = TranscriptionJob(id: UUID(), identity: identity, sessionID: sessionID, source: source)
        guard isCurrent(job) else { return .stale }
        if worker == nil && parked == nil && waiting.isEmpty {
            launch(job)
        } else {
            guard waiting.count < Self.maximumWaiting else { return .busy }
            waiting.append(TranscriptionJobStatus(job: job, state: .queued))
            resumeParked()
        }
        return .accepted(job.id)
    }

    /// Cancels a job belonging to the current session, even while readiness is temporarily
    /// unavailable, or removes it from the queue. Its completion and subsequent updates are ignored.
    public func cancel(_ id: UUID) {
        if let index = waiting.firstIndex(where: { $0.job.id == id }) {
            let job = waiting.remove(at: index).job
            if isCurrent(job) { latest = TranscriptionJobStatus(job: job, state: .cancelled) }
        } else if let parked, parked.job.id == id, belongsToSession(parked.job) {
            self.parked = nil
            active = nil
            if isCurrent(parked.job) { latest = TranscriptionJobStatus(job: parked.job, state: .cancelled) }
            startNext()
        } else if let worker, worker.job.id == id, !worker.invalidated, belongsToSession(worker.job) {
            self.worker?.invalidated = true
            active = TranscriptionJobStatus(job: worker.job, state: .cancelling)
            signalCancellation()
        }
    }

    /// Removes all queued jobs for this item/episode and cancels its active job, regardless
    /// of revision. Calls from a retired session cannot invalidate a newer session.
    public func invalidateMedia(identity: SessionIdentity, sessionID: UInt64, itemID: String, episodeID: String?) {
        guard session?.identity == identity, session?.id == sessionID else { return }
        func matches(_ job: TranscriptionJob) -> Bool {
            job.source.itemID == itemID && job.source.episodeID == episodeID
        }
        waiting.removeAll { matches($0.job) }
        if let parked, matches(parked.job) {
            self.parked = nil
            active = nil
        }
        if let job = worker?.job, matches(job), job.identity == identity, job.sessionID == sessionID {
            worker?.invalidated = true
            worker?.discard = true
            signalCancellation()
            active = nil
        }
        if let latest, matches(latest.job) { self.latest = nil }
        startNext()
    }

    private func invalidateSession() {
        session?.authority.detach()
        session = nil
        waiting.removeAll()
        latest = nil
        active = nil
        parked = nil
        worker?.invalidated = true
        worker?.discard = true
        signalCancellation()
    }

    private func belongsToSession(_ job: TranscriptionJob) -> Bool {
        guard let session, session.identity == job.identity, session.id == job.sessionID,
            !session.authority.isRevoked
        else { return false }
        return true
    }

    private func isCurrent(_ job: TranscriptionJob) -> Bool {
        belongsToSession(job) && isSessionReady(job) && isSourceCurrent(job)
    }

    /// Task.cancel() invokes cancellation handlers synchronously. Keep both the signal and
    /// worker in the single slot, so a blocked handler cannot block the main actor or cause
    /// an unbounded accumulation of cancellation signals.
    private func signalCancellation() {
        guard let worker, !worker.cancellationRequested, let task = worker.task else { return }
        self.worker?.cancellationRequested = true
        self.worker?.cancellationInFlight = true
        let id = worker.job.id
        cancellationDispatch(task) { [weak self] in
            self?.cancellationSignalled(id)
        }
    }

    private func cancellationSignalled(_ id: UUID) {
        guard let worker, worker.job.id == id, worker.cancellationInFlight else { return }
        self.worker?.cancellationInFlight = false
        if worker.exited { finish(id, result: .failure(CancellationError())) }
    }

    private func launch(_ job: TranscriptionJob) {
        worker = Worker(job: job)
        isWorkerBusy = true
        active = TranscriptionJobStatus(job: job, state: .starting)
        let engine = engine
        worker?.task = Task { [self] in
            let result: Result<TranscriptionEngineResult, any Error>
            do {
                try Task.checkCancellation()
                guard let worker, worker.job.id == job.id, !worker.invalidated, belongsToSession(job) else {
                    finish(job.id, result: .failure(CancellationError()))
                    return
                }
                if !isSessionReady(job) {
                    self.worker = nil
                    isWorkerBusy = false
                    park(.unstarted(job))
                    return
                }
                guard isSourceCurrent(job) else {
                    finish(job.id, result: .failure(CancellationError()))
                    return
                }
                result = .success(
                    try await engine.run(job) { [weak self] in
                        await self?.working(job.id)
                    })
            } catch {
                result = .failure(error)
            }
            finish(job.id, result: result)
        }
    }

    private func working(_ id: UUID) {
        guard let worker, worker.job.id == id, !worker.invalidated, isCurrent(worker.job) else { return }
        active = TranscriptionJobStatus(job: worker.job, state: .working)
    }

    private func finish(_ id: UUID, result: Result<TranscriptionEngineResult, any Error>) {
        guard let finished = worker, finished.job.id == id else { return }
        if finished.cancellationInFlight {
            worker?.exited = true
            return
        }
        worker = nil
        isWorkerBusy = false
        active = nil
        var completion: UUID?
        if !finished.discard && belongsToSession(finished.job) {
            let state: TranscriptionJobState
            if finished.invalidated {
                state = .cancelled
            } else {
                switch result {
                case .success(.completed(let token)):
                    state = .completed
                    completion = token
                case .success(.unavailable):
                    state = .unavailable
                case .failure(let error):
                    state = error is CancellationError ? .cancelled : .failed
                }
            }
            if !isSessionReady(finished.job) {
                park(.terminal(finished.job, state, completion))
                return
            }
            if isSourceCurrent(finished.job) {
                latest = TranscriptionJobStatus(job: finished.job, state: state)
            } else {
                completion = nil
            }
        }
        // Start older waiters before calling out, so a reentrant start cannot jump the queue.
        startNext()
        if let completion, isCurrent(finished.job) { publish(finished.job, completion) }
    }

    private func startNext() {
        while worker == nil && parked == nil && !waiting.isEmpty {
            let next = waiting[0].job
            guard belongsToSession(next) else {
                waiting.removeFirst()
                continue
            }
            guard isSessionReady(next) else { return }
            waiting.removeFirst()
            if isSourceCurrent(next) { launch(next) }
        }
    }

    private func park(_ job: Parked) {
        parked = job
        active = TranscriptionJobStatus(job: job.job, state: .awaitingReadiness)
    }

    private func resumeParked() {
        guard let parked else {
            startNext()
            return
        }
        let job = parked.job
        guard belongsToSession(job), isSessionReady(job) else { return }
        self.parked = nil
        active = nil
        guard isSourceCurrent(job) else {
            startNext()
            return
        }
        switch parked {
        case .unstarted:
            launch(job)
        case .terminal(_, let state, let token):
            latest = TranscriptionJobStatus(job: job, state: state)
            // Older waiters start before a reentrant publication can enqueue newer work.
            startNext()
            if let token, isCurrent(job) { publish(job, token) }
        }
    }
}
