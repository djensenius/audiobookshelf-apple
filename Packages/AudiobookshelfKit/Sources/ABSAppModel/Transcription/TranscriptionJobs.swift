import Foundation
import Observation

/// Caller-supplied identity for the exact media source. A revision must change when the
/// source changes; this type does not establish a file lease or validate a revision.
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
    /// the main actor. Cancellation is cooperative.
    func run(_ job: TranscriptionJob, working: @escaping @Sendable () async -> Void) async throws
        -> TranscriptionEngineResult
}

public enum TranscriptionJobState: Sendable, Equatable {
    case queued
    case starting
    case working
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

/// One app-owned coordinator holds at most one live engine call and ten waiting jobs.
/// Its owner must retain one coordinator across views and sessions. This unwired foundation
/// does not guarantee execution while backgrounded or after process termination.
///
/// The caller supplies current-source authorization. It must be synchronous and must not
/// reenter this coordinator or do I/O. It is checked at admission, before a queued job starts,
/// on updates, and before completion is published. Update that authority and call
/// ``invalidateMedia(identity:sessionID:itemID:episodeID:)`` without an intervening suspension
/// when a source is replaced or removed, and end the session on sign-out.
/// Cancellation suppresses publication immediately but does not free the live slot until
/// the engine actually returns, even if it ignores cancellation.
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

    /// The current session's active job; nil while a retired session's worker drains.
    public private(set) var active: TranscriptionJobStatus?
    public private(set) var waiting: [TranscriptionJobStatus] = []
    /// Only the latest terminal status for the current session is retained.
    public private(set) var latest: TranscriptionJobStatus?
    /// Also true when a cancelled or retired worker has not actually returned.
    public private(set) var isWorkerBusy = false

    @ObservationIgnored private let engine: any TranscriptionJobEngine
    @ObservationIgnored private let isSourceCurrent: @MainActor (TranscriptionJob) -> Bool
    @ObservationIgnored private let publish: @MainActor (TranscriptionJob, UUID) -> Void
    @ObservationIgnored private var session: Session?
    @ObservationIgnored private var worker: Worker?

    private struct Session: Equatable {
        let identity: SessionIdentity
        let id: UInt64
    }

    private struct Worker {
        let job: TranscriptionJob
        var invalidated = false
        var discard = false
        var task: Task<Void, Never>?
    }

    public init(
        engine: any TranscriptionJobEngine,
        isSourceCurrent: @escaping @MainActor (TranscriptionJob) -> Bool,
        publish: @escaping @MainActor (TranscriptionJob, UUID) -> Void
    ) {
        self.engine = engine
        self.isSourceCurrent = isSourceCurrent
        self.publish = publish
    }

    /// Replaces the session, even when the identity is the same. No work starts here.
    public func sessionDidStart(_ context: SessionContext) async {
        invalidateSession()
        session = Session(identity: context.identity, id: context.sessionID)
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
        if worker == nil {
            launch(job)
        } else {
            guard waiting.count < Self.maximumWaiting else { return .busy }
            waiting.append(TranscriptionJobStatus(job: job, state: .queued))
        }
        return .accepted(job.id)
    }

    /// Cancels a current job or removes it from the queue. An active worker keeps its slot
    /// until it exits. Its completion and all subsequent updates are ignored.
    public func cancel(_ id: UUID) {
        if let index = waiting.firstIndex(where: { $0.job.id == id }) {
            let job = waiting.remove(at: index).job
            if isCurrent(job) { latest = TranscriptionJobStatus(job: job, state: .cancelled) }
        } else if let worker, worker.job.id == id, !worker.invalidated, isCurrent(worker.job) {
            self.worker?.invalidated = true
            active = TranscriptionJobStatus(job: worker.job, state: .cancelling)
            self.worker?.task?.cancel()
        }
    }

    /// Removes all queued jobs for this item/episode and cancels its active job, regardless
    /// of revision. Calls from a retired session cannot invalidate a newer session.
    public func invalidateMedia(identity: SessionIdentity, sessionID: UInt64, itemID: String, episodeID: String?) {
        guard session == Session(identity: identity, id: sessionID) else { return }
        func matches(_ job: TranscriptionJob) -> Bool {
            job.source.itemID == itemID && job.source.episodeID == episodeID
        }
        waiting.removeAll { matches($0.job) }
        if let job = worker?.job, matches(job), job.identity == identity, job.sessionID == sessionID {
            worker?.invalidated = true
            worker?.discard = true
            worker?.task?.cancel()
            active = nil
        }
        if let latest, matches(latest.job) { self.latest = nil }
    }

    private func invalidateSession() {
        session = nil
        waiting.removeAll()
        latest = nil
        active = nil
        worker?.invalidated = true
        worker?.discard = true
        worker?.task?.cancel()
    }

    private func isCurrent(_ job: TranscriptionJob) -> Bool {
        session == Session(identity: job.identity, id: job.sessionID) && isSourceCurrent(job)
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
        worker = nil
        isWorkerBusy = false
        active = nil
        var completion: UUID?
        if !finished.discard && isCurrent(finished.job) {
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
            latest = TranscriptionJobStatus(job: finished.job, state: state)
        }
        // Start older waiters before calling out, so a reentrant start cannot jump the queue.
        startNext()
        if let completion, isCurrent(finished.job) { publish(finished.job, completion) }
    }

    private func startNext() {
        while worker == nil && !waiting.isEmpty {
            let next = waiting.removeFirst().job
            if isCurrent(next) { launch(next) }
        }
    }
}
