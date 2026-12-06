import Foundation
import Synchronization
import Testing

@testable import ABSAppModel

@MainActor
private final class FakeTranscriptionEngine: TranscriptionJobEngine {
    struct Call {
        let job: TranscriptionJob
        let working: @Sendable () async -> Void
        var reply: CheckedContinuation<TranscriptionEngineResult, any Error>?
        var cancelledOnReturn = false
    }

    private(set) var calls: [Call] = []
    var onCancellation: (@Sendable () -> Void)?

    func run(_ job: TranscriptionJob, working: @escaping @Sendable () async -> Void) async throws
        -> TranscriptionEngineResult
    {
        let index = calls.count
        let onCancellation = self.onCancellation
        let result = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { reply in
                calls.append(Call(job: job, working: working, reply: reply))
            }
        } onCancel: {
            onCancellation?()
        }
        calls[index].cancelledOnReturn = Task.isCancelled
        return result
    }

    func complete(_ index: Int, _ result: Result<TranscriptionEngineResult, any Error>) {
        let reply = calls[index].reply
        calls[index].reply = nil
        reply?.resume(with: result)
    }

    func releaseAll() {
        for index in calls.indices { complete(index, .failure(CancellationError())) }
    }
}

private final class BlockingCancellation: Sendable {
    struct State {
        var entered = false
        var timedOut = false
        var invocations = 0
    }

    let state = Mutex(State())
    let release = DispatchSemaphore(value: 0)

    func wait() {
        state.withLock {
            $0.entered = true
            $0.invocations += 1
        }
        let timedOut = release.wait(timeout: .now() + .seconds(5)) == .timedOut
        state.withLock { $0.timedOut = timedOut }
    }
}

private final class BlockingTranscriptionEngine: TranscriptionJobEngine {
    struct State {
        var calls: [TranscriptionJob] = []
        var replies: [CheckedContinuation<TranscriptionEngineResult, any Error>?] = []
        var resumeAttempts = 0
    }

    let state = Mutex(State())
    let blocker: BlockingCancellation

    init(blocker: BlockingCancellation) { self.blocker = blocker }

    func run(_ job: TranscriptionJob, working: @escaping @Sendable () async -> Void) async throws
        -> TranscriptionEngineResult
    {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { reply in
                state.withLock {
                    $0.calls.append(job)
                    $0.replies.append(reply)
                }
            }
        } onCancel: {
            blocker.wait()
        }
    }

    func complete(_ index: Int) {
        let reply = state.withLock {
            let reply = $0.replies[index]
            $0.replies[index] = nil
            return reply
        }
        DispatchQueue.global().async { [self] in
            state.withLock { $0.resumeAttempts += 1 }
            reply?.resume(returning: .completed(UUID()))
        }
    }

    func releaseAll() {
        let replies = state.withLock {
            let replies = $0.replies.compactMap { $0 }
            $0.replies = Array(repeating: nil, count: $0.replies.count)
            return replies
        }
        DispatchQueue.global().async {
            for reply in replies { reply.resume(throwing: CancellationError()) }
        }
    }
}

@MainActor
private final class ControlledCancellationDispatch {
    struct Signal: Sendable {
        let task: Task<Void, Never>
        let acknowledge: @MainActor @Sendable () -> Void
    }

    private(set) var pending: [Signal] = []

    func dispatch(_ task: Task<Void, Never>, acknowledge: @escaping @MainActor @Sendable () -> Void) {
        pending.append(Signal(task: task, acknowledge: acknowledge))
    }

    func release() async {
        let signal = pending.removeFirst()
        await Task.detached { signal.task.cancel() }.value
        signal.acknowledge()
    }

    func releaseAll() {
        let signals = pending
        pending.removeAll()
        for signal in signals {
            Task {
                await Task.detached { signal.task.cancel() }.value
                signal.acknowledge()
            }
        }
    }
}

@MainActor
private final class JobHarness {
    struct Media: Hashable {
        let item: String
        let episode: String?
    }

    let engine = FakeTranscriptionEngine()
    var alternateEngine: (any TranscriptionJobEngine)?
    var versions: [Media: String] = [:]
    var authorities: [UInt64: TranscriptionSessionAuthority] = [:]
    var createAuthorityOnStart = true
    var readiness: @MainActor (TranscriptionJob) -> Bool = { _ in true }
    var published: [(TranscriptionJob, UUID)] = []
    var onPublish: (@MainActor (TranscriptionJob) -> Void)?
    var cancellationDispatch: TranscriptionCancellationDispatch?
    let previous = UUID()
    var callerResult: UUID
    lazy var jobs = TranscriptionJobs(
        engine: alternateEngine ?? engine,
        sessionAuthority: { [weak self] context in
            guard let self else { return nil }
            if let authority = authorities[context.sessionID] { return authority }
            guard createAuthorityOnStart else { return nil }
            let authority = TranscriptionSessionAuthority(identity: context.identity, sessionID: context.sessionID)
            authorities[context.sessionID] = authority
            return authority
        },
        isSessionReady: { [weak self] job in self?.readiness(job) ?? false },
        isSourceCurrent: { [weak self] job in
            guard let self else { return false }
            let media = Media(item: job.source.itemID, episode: job.source.episodeID)
            return (versions[media] ?? "v1") == job.source.revision
        },
        publish: { [weak self] job, token in
            self?.published.append((job, token))
            self?.callerResult = token
            self?.onPublish?(job)
        },
        cancellationDispatch: cancellationDispatch)

    init() { callerResult = previous }

    func context(_ identity: SessionIdentity = identityA, _ sessionID: UInt64 = 1) -> SessionContext {
        SessionContext(identity: identity, client: nil, isOffline: true, sessionID: sessionID)
    }

    func source(_ item: String, episode: String? = nil, revision: String = "v1") -> TranscriptionSource {
        TranscriptionSource(itemID: item, episodeID: episode, revision: revision)
    }

    func setVersion(_ revision: String, item: String, episode: String? = nil) {
        versions[Media(item: item, episode: episode)] = revision
    }

    func start(
        _ item: String, episode: String? = nil, revision: String = "v1",
        identity: SessionIdentity = identityA, sessionID: UInt64 = 1
    ) throws -> UUID {
        let result = jobs.start(
            identity: identity, sessionID: sessionID, source: source(item, episode: episode, revision: revision))
        guard case .accepted(let id) = result else {
            Issue.record("Expected an accepted job, got \(result)")
            throw TestError.unexpected
        }
        return id
    }

    func waitForCalls(_ count: Int) async throws {
        try #require(await eventually { self.engine.calls.count >= count })
    }

    func waitForIdle() async throws {
        try #require(await eventually { !self.jobs.isWorkerBusy })
    }
}

/// The first participant simulates a producer binding an authority to the source session.
/// The real account source/lifecycle has no such producer yet.
@MainActor
private final class LifecycleJobHarness {
    let jobs = JobHarness()
    let log = CallLog()
    let source: FakeAccountSource
    let binder: FakeParticipant
    let flusher: FakeParticipant
    let lifecycle: SessionLifecycle

    init() {
        source = FakeAccountSource(log: log)
        source.restoredPhase = .active(identityA, isOffline: true)
        binder = FakeParticipant("binder", log: log)
        flusher = FakeParticipant("flusher", log: log)
        lifecycle = SessionLifecycle(source: source, clock: ManualClock())
        jobs.createAuthorityOnStart = false
        binder.onStart = { [weak jobs] in
            guard let jobs, let context = self.binder.context else { return }
            jobs.authorities[context.sessionID] = TranscriptionSessionAuthority(
                identity: context.identity, sessionID: context.sessionID)
        }
        jobs.readiness = { [lifecycle] job in
            lifecycle.isReady(identity: job.identity, sessionID: job.sessionID)
        }
        lifecycle.register(binder, stage: .connect)
        lifecycle.register(jobs.jobs, stage: .connect)
        lifecycle.register(flusher, stage: .progressSource)
    }

    func started() async throws -> SessionContext {
        await lifecycle.start()
        try #require(await eventually { lifecycle.reconciledObservations > 0 })
        return try #require(binder.context)
    }
}

@Suite @MainActor
struct TranscriptionJobsTests {
    @Test func directReconnectNotificationPreservesCompletionAndQueuedWork() async throws {
        let h = LifecycleJobHarness()
        defer { h.jobs.engine.releaseAll() }
        let context = try await h.started()
        let first = try h.jobs.start("first", sessionID: context.sessionID)
        try await h.jobs.waitForCalls(1)
        let queued = try h.jobs.start("queued", sessionID: context.sessionID)
        h.source.publishUnobserved(.restoring)
        let token = UUID()
        h.jobs.engine.complete(0, .success(.completed(token)))
        try await h.jobs.waitForIdle()
        #expect(h.jobs.published.isEmpty)
        #expect(h.jobs.callerResult == h.jobs.previous)
        #expect(h.jobs.jobs.active?.state == .awaitingReadiness)
        #expect(h.jobs.jobs.waiting.map(\.job.id) == [queued])
        h.jobs.jobs.readinessDidChange(identity: identityA, sessionID: context.sessionID)
        #expect(h.jobs.published.isEmpty)
        h.source.publishUnobserved(.active(identityA, isOffline: true))
        await h.jobs.jobs.sessionDidReconnect(context)
        h.jobs.jobs.readinessDidChange(identity: identityA, sessionID: context.sessionID)
        #expect(h.jobs.published.map(\.0.id) == [first])
        #expect(h.jobs.callerResult == token)
        #expect(await eventually { h.jobs.engine.calls.count == 2 })
        if h.jobs.engine.calls.count == 2 {
            #expect(h.jobs.engine.calls[1].job.id == queued)
            h.jobs.engine.complete(1, .success(.completed(UUID())))
            try await h.jobs.waitForIdle()
        }
    }

    @Test func lifecycleReconnectDeliversParkedCompletionBeforeFinalGateUpdate() async throws {
        let h = LifecycleJobHarness()
        let reconnectGate = Gate()
        h.flusher.reconnectGate = reconnectGate
        defer {
            reconnectGate.open()
            h.jobs.engine.releaseAll()
        }
        let context = try await h.started()
        let first = try h.jobs.start("first", sessionID: context.sessionID)
        try await h.jobs.waitForCalls(1)
        let queued = try h.jobs.start("queued", sessionID: context.sessionID)
        let beforeRestoring = h.lifecycle.reconciledObservations
        h.source.phase = .restoring
        try #require(await eventually { h.lifecycle.reconciledObservations > beforeRestoring })
        #expect(h.lifecycle.gate == .ready(identityA, isOffline: true))
        let token = UUID()
        h.jobs.engine.complete(0, .success(.completed(token)))
        try await h.jobs.waitForIdle()
        #expect(h.jobs.jobs.active?.state == .awaitingReadiness)
        #expect(h.jobs.jobs.waiting.map(\.job.id) == [queued])
        #expect(h.jobs.published.isEmpty)

        h.source.client = try makeClient()
        h.source.phase = .active(identityA, isOffline: false)
        try #require(await eventually { h.log.entries.contains("flusher.reconnect(a)") })
        #expect(h.log.entries.contains("binder.reconnect(a)"))
        #expect(h.lifecycle.gate == .ready(identityA, isOffline: true))
        #expect(h.lifecycle.readySession?.sessionID == context.sessionID)
        #expect(h.flusher.context?.sessionID == context.sessionID)
        #expect(h.jobs.published.map(\.0.id) == [first])
        #expect(h.jobs.callerResult == token)
        try await h.jobs.waitForCalls(2)
        #expect(h.jobs.engine.calls[1].job.id == queued)
        reconnectGate.open()
        try #require(await eventually { h.lifecycle.gate == .ready(identityA, isOffline: false) })
        #expect(h.jobs.published.map(\.0.id) == [first])
        h.jobs.engine.complete(1, .success(.completed(UUID())))
        try await h.jobs.waitForIdle()
        #expect(h.jobs.published.map(\.0.id) == [first, queued])
    }

    @Test func lifecycleUnchangedReconnectNeedsExplicitReadinessNotification() async throws {
        let h = LifecycleJobHarness()
        defer { h.jobs.engine.releaseAll() }
        let client = try makeClient()
        h.source.restoredClient = client
        h.source.restoredPhase = .active(identityA, isOffline: false)
        let context = try await h.started()
        #expect(context.client === client)
        let first = try h.jobs.start("first", sessionID: context.sessionID)
        try await h.jobs.waitForCalls(1)
        let queued = try h.jobs.start("queued", sessionID: context.sessionID)
        let beforeRestoring = h.lifecycle.reconciledObservations
        h.source.phase = .restoring
        try #require(await eventually { h.lifecycle.reconciledObservations > beforeRestoring })
        let token = UUID()
        h.jobs.engine.complete(0, .success(.completed(token)))
        try await h.jobs.waitForIdle()
        #expect(h.jobs.jobs.active?.state == .awaitingReadiness)
        #expect(h.jobs.jobs.waiting.map(\.job.id) == [queued])

        let beforeRecovery = h.lifecycle.reconciledObservations
        h.source.phase = .active(identityA, isOffline: false)
        try #require(await eventually { h.lifecycle.reconciledObservations > beforeRecovery })
        #expect(h.lifecycle.gate == .ready(identityA, isOffline: false))
        #expect(h.source.client === client)
        #expect(h.lifecycle.readySession?.sessionID == context.sessionID)
        #expect(!h.log.entries.contains("binder.reconnect(a)"))
        #expect(!h.log.entries.contains("flusher.reconnect(a)"))
        #expect(h.jobs.published.isEmpty)
        #expect(h.jobs.engine.calls.count == 1)

        // The lifecycle emits no reconnect hook for an unchanged client/offline state.
        // The future owner must notify readiness independently of that hook.
        h.jobs.jobs.readinessDidChange(identity: identityA, sessionID: context.sessionID)
        #expect(h.jobs.published.map(\.0.id) == [first])
        #expect(h.jobs.callerResult == token)
        try await h.jobs.waitForCalls(2)
        #expect(h.jobs.engine.calls[1].job.id == queued)
        h.jobs.engine.complete(1, .success(.completed(UUID())))
        try await h.jobs.waitForIdle()
        #expect(h.jobs.published.map(\.0.id) == [first, queued])
    }

    @Test func explicitReadinessNotificationResumesAnUnchangedLifecycleSession() async throws {
        let h = LifecycleJobHarness()
        defer { h.jobs.engine.releaseAll() }
        let context = try await h.started()
        let first = try h.jobs.start("book", sessionID: context.sessionID)
        try await h.jobs.waitForCalls(1)
        h.source.phase = .restoring
        let token = UUID()
        h.jobs.engine.complete(0, .success(.completed(token)))
        try await h.jobs.waitForIdle()
        #expect(h.jobs.jobs.active?.state == .awaitingReadiness)
        h.source.phase = .active(identityA, isOffline: true)
        #expect(h.jobs.published.isEmpty)
        h.jobs.jobs.readinessDidChange(identity: identityA, sessionID: context.sessionID)
        #expect(h.jobs.published.map(\.0.id) == [first])
        #expect(h.jobs.callerResult == token)
    }

    enum DeferredInvalidation: CaseIterable {
        case cancel, signOut, revoke, replacement, media, revision
    }

    @Test(arguments: DeferredInvalidation.allCases)
    func deferredCompletionIsDiscardedWhenInvalidated(path: DeferredInvalidation) async throws {
        let h = JobHarness()
        defer { h.engine.releaseAll() }
        await h.jobs.sessionDidStart(h.context())
        let id = try h.start("book", episode: "episode")
        try await h.waitForCalls(1)
        h.readiness = { _ in false }
        h.engine.complete(0, .success(.completed(UUID())))
        try await h.waitForIdle()
        #expect(h.jobs.active?.state == .awaitingReadiness)
        switch path {
        case .cancel:
            h.jobs.cancel(id)
        case .signOut:
            await h.jobs.sessionWillEnd(.signOut)
        case .revoke:
            try #require(h.authorities[1]).revoke()
        case .replacement:
            await h.jobs.sessionDidStart(h.context(identityA, 2))
        case .media:
            h.setVersion("v2", item: "book", episode: "episode")
            h.jobs.invalidateMedia(identity: identityA, sessionID: 1, itemID: "book", episodeID: "episode")
            h.setVersion("v1", item: "book", episode: "episode")
        case .revision:
            h.setVersion("v2", item: "book", episode: "episode")
        }
        h.readiness = { _ in true }
        h.jobs.readinessDidChange(identity: identityA, sessionID: 1)
        h.jobs.readinessDidChange(identity: identityA, sessionID: 1)
        #expect(h.jobs.active == nil)
        #expect(h.published.isEmpty)
        #expect(h.callerResult == h.previous)
    }

    @Test(arguments: DeferredInvalidation.allCases)
    func unstartedJobIsDiscardedWhenInvalidated(path: DeferredInvalidation) async throws {
        let h = JobHarness()
        defer { h.engine.releaseAll() }
        await h.jobs.sessionDidStart(h.context())
        let id = try h.start("book", episode: "episode")
        h.readiness = { _ in false }
        try await h.waitForIdle()
        #expect(h.jobs.active?.state == .awaitingReadiness)
        #expect(h.engine.calls.isEmpty)
        switch path {
        case .cancel:
            h.jobs.cancel(id)
        case .signOut:
            await h.jobs.sessionWillEnd(.signOut)
        case .revoke:
            try #require(h.authorities[1]).revoke()
        case .replacement:
            await h.jobs.sessionDidStart(h.context(identityA, 2))
        case .media:
            h.setVersion("v2", item: "book", episode: "episode")
            h.jobs.invalidateMedia(identity: identityA, sessionID: 1, itemID: "book", episodeID: "episode")
        case .revision:
            h.setVersion("v2", item: "book", episode: "episode")
        }
        h.readiness = { _ in true }
        h.jobs.readinessDidChange(identity: identityA, sessionID: 1)
        #expect(h.jobs.active == nil)
        #expect(h.engine.calls.isEmpty)
        #expect(h.published.isEmpty)
        #expect(h.callerResult == h.previous)
    }

    @Test func unstartedJobWaitsForReadinessWithoutExceedingQueueCapacity() async throws {
        let h = JobHarness()
        defer { h.engine.releaseAll() }
        await h.jobs.sessionDidStart(h.context())
        let first = try h.start("first")
        var waiting: [UUID] = []
        for i in 0..<10 { waiting.append(try h.start("item-\(i)")) }
        h.readiness = { _ in false }
        try await h.waitForIdle()
        #expect(h.engine.calls.isEmpty)
        #expect(h.jobs.active?.job.id == first)
        #expect(h.jobs.active?.state == .awaitingReadiness)
        #expect(h.jobs.waiting.map(\.job.id) == waiting)
        h.jobs.readinessDidChange(identity: identityA, sessionID: 1)
        #expect(h.engine.calls.isEmpty)
        h.readiness = { _ in true }
        #expect(h.jobs.start(identity: identityA, sessionID: 1, source: h.source("overflow")) == .busy)
        h.jobs.readinessDidChange(identity: identityA, sessionID: 1)
        try await h.waitForCalls(1)
        #expect(h.engine.calls[0].job.id == first)
        h.engine.complete(0, .success(.completed(UUID())))
        for (index, id) in waiting.enumerated() {
            try await h.waitForCalls(index + 2)
            #expect(h.engine.calls[index + 1].job.id == id)
            h.engine.complete(index + 1, .success(.completed(UUID())))
        }
        try await h.waitForIdle()
        #expect(h.published.map(\.0.id) == [first] + waiting)
    }

    @Test func deferredCompletionKeepsBoundedFifoUntilReadiness() async throws {
        let h = JobHarness()
        defer { h.engine.releaseAll() }
        await h.jobs.sessionDidStart(h.context())
        let first = try h.start("first")
        try await h.waitForCalls(1)
        var waiting: [UUID] = []
        for i in 0..<10 { waiting.append(try h.start("item-\(i)")) }
        h.readiness = { _ in false }
        let token = UUID()
        h.engine.complete(0, .success(.completed(token)))
        try await h.waitForIdle()
        for _ in 0..<3 { h.jobs.readinessDidChange(identity: identityA, sessionID: 1) }
        #expect(h.jobs.active?.state == .awaitingReadiness)
        #expect(h.jobs.waiting.map(\.job.id) == waiting)
        #expect(h.engine.calls.count == 1)
        #expect(h.published.isEmpty)
        h.readiness = { _ in true }
        h.jobs.readinessDidChange(identity: identityA, sessionID: 2)
        #expect(h.published.isEmpty)
        #expect(h.jobs.start(identity: identityA, sessionID: 1, source: h.source("overflow")) == .busy)
        h.jobs.cancel(waiting.remove(at: 4))
        let replacement = try h.start("replacement")
        waiting.append(replacement)
        #expect(h.published.map(\.0.id) == [first])
        #expect(h.callerResult == token)
        for (index, id) in waiting.enumerated() {
            try await h.waitForCalls(index + 2)
            #expect(h.engine.calls[index + 1].job.id == id)
            h.engine.complete(index + 1, .success(.completed(UUID())))
        }
        try await h.waitForIdle()
        #expect(h.published.map(\.0.id) == [first] + waiting)
    }

    @Test func restoredQueueDropsReplacedRevisionBeforeStartingNext() async throws {
        let h = JobHarness()
        defer { h.engine.releaseAll() }
        await h.jobs.sessionDidStart(h.context())
        _ = try h.start("first")
        try await h.waitForCalls(1)
        _ = try h.start("stale")
        let next = try h.start("next")
        h.readiness = { _ in false }
        h.engine.complete(0, .success(.completed(UUID())))
        try await h.waitForIdle()
        h.setVersion("v2", item: "stale")
        h.readiness = { _ in true }
        h.jobs.readinessDidChange(identity: identityA, sessionID: 1)
        try await h.waitForCalls(2)
        #expect(h.engine.calls[1].job.id == next)
        h.engine.complete(1, .success(.completed(UUID())))
        try await h.waitForIdle()
        #expect(h.published.map(\.0.source.itemID) == ["first", "next"])
    }

    @Test func failedWorkerKeepsQueueUntilReadinessReturns() async throws {
        let h = JobHarness()
        defer { h.engine.releaseAll() }
        await h.jobs.sessionDidStart(h.context())
        _ = try h.start("first")
        try await h.waitForCalls(1)
        let queued = try h.start("queued")
        h.readiness = { _ in false }
        h.engine.complete(0, .failure(TestError.unexpected))
        try await h.waitForIdle()
        #expect(h.jobs.active?.state == .awaitingReadiness)
        #expect(h.jobs.waiting.map(\.job.id) == [queued])
        #expect(h.engine.calls.count == 1)
        h.readiness = { _ in true }
        h.jobs.readinessDidChange(identity: identityA, sessionID: 1)
        try await h.waitForCalls(2)
        #expect(h.jobs.latest?.state == .failed)
        #expect(h.engine.calls[1].job.id == queued)
        h.engine.complete(1, .success(.completed(UUID())))
        try await h.waitForIdle()
    }

    @Test(arguments: [false, true])
    func terminalStateWaitsForReadinessWithoutPublishing(cancelled: Bool) async throws {
        let h = JobHarness()
        defer { h.engine.releaseAll() }
        await h.jobs.sessionDidStart(h.context())
        let first = try h.start("first")
        try await h.waitForCalls(1)
        let next = try h.start("next")
        h.readiness = { _ in false }
        if cancelled { h.jobs.cancel(first) }
        h.engine.complete(0, .success(cancelled ? .completed(UUID()) : .unavailable))
        try await h.waitForIdle()
        #expect(h.jobs.active?.state == .awaitingReadiness)
        #expect(h.jobs.waiting.map(\.job.id) == [next])
        #expect(h.published.isEmpty)
        h.readiness = { _ in true }
        h.jobs.readinessDidChange(identity: identityA, sessionID: 1)
        try await h.waitForCalls(2)
        #expect(h.jobs.latest?.state == (cancelled ? .cancelled : .unavailable))
        #expect(h.engine.calls[1].job.id == next)
        #expect(h.published.isEmpty)
        h.engine.complete(1, .success(.completed(UUID())))
        try await h.waitForIdle()
    }

    @Test func temporarilyNotReadyCancellationStillSuppressesPublication() async throws {
        let h = LifecycleJobHarness()
        defer { h.jobs.engine.releaseAll() }
        let context = try await h.started()
        let first = try h.jobs.start("book", sessionID: context.sessionID)
        try await h.jobs.waitForCalls(1)
        h.source.publishUnobserved(.restoring)
        h.jobs.jobs.cancel(first)
        #expect(h.jobs.jobs.active?.state == .cancelling)
        h.source.publishUnobserved(.active(identityA, isOffline: true))
        h.jobs.engine.complete(0, .success(.completed(UUID())))
        try await h.jobs.waitForIdle()
        #expect(h.jobs.jobs.latest?.state == .cancelled)
        #expect(h.jobs.published.isEmpty)
        #expect(h.jobs.callerResult == h.jobs.previous)
    }

    enum CancellationPath: CaseIterable {
        case user, media, session, revocation
    }

    @Test(arguments: CancellationPath.allCases)
    func blockedCancellationHandlerDoesNotBlockInvalidation(path: CancellationPath) async throws {
        let h = JobHarness()
        let blocker = BlockingCancellation()
        let engine = BlockingTranscriptionEngine(blocker: blocker)
        h.alternateEngine = engine
        var next: UUID?
        defer {
            blocker.release.signal()
            if let next { h.jobs.cancel(next) }
            engine.releaseAll()
        }
        await h.jobs.sessionDidStart(h.context())
        let old = try h.start("old")
        try #require(await eventually { engine.state.withLock { $0.calls.count == 1 } })
        h.readiness = { _ in false }
        switch path {
        case .user:
            h.jobs.cancel(old)
        case .media:
            h.jobs.invalidateMedia(identity: identityA, sessionID: 1, itemID: "old", episodeID: nil)
        case .session:
            await h.jobs.sessionWillEnd(.signOut)
        case .revocation:
            try #require(h.authorities[1]).revoke()
        }
        await h.jobs.sessionDidStart(h.context(identityA, 2))
        h.readiness = { _ in true }
        next = try h.start("new", sessionID: 2)
        h.jobs.readinessDidChange(identity: identityA, sessionID: 2)
        try #require(await eventually { blocker.state.withLock { $0.entered } })
        #expect(!blocker.state.withLock { $0.timedOut })
        #expect(blocker.state.withLock { $0.invocations } == 1)
        #expect(h.jobs.isWorkerBusy)
        #expect(engine.state.withLock { $0.calls.count } == 1)
        #expect(h.jobs.waiting.map(\.job.id) == [next])
        engine.complete(0)
        try #require(await eventually { engine.state.withLock { $0.resumeAttempts == 1 } })
        #expect(h.jobs.isWorkerBusy)
        #expect(engine.state.withLock { $0.calls.count } == 1)
        #expect(h.published.isEmpty)
        blocker.release.signal()
        try #require(await eventually { engine.state.withLock { $0.calls.count == 2 } })
        #expect(engine.state.withLock { $0.calls[1].id } == next)
        engine.complete(1)
        try await h.waitForIdle()
    }

    @Test func fifoAllowsTenWaitingAndCancelsAQueuedJob() async throws {
        let h = JobHarness()
        defer { h.engine.releaseAll() }
        await h.jobs.sessionDidStart(h.context())
        let first = try h.start("active")
        try await h.waitForCalls(1)
        var ids: [UUID] = []
        for i in 0..<10 { ids.append(try h.start("item-\(i)")) }
        #expect(Set([first] + ids).count == 11)
        #expect(h.jobs.active?.job.id == first)
        #expect(h.jobs.active?.state == .starting)
        #expect(h.jobs.waiting.map(\.state) == Array(repeating: .queued, count: 10))
        #expect(h.jobs.start(identity: identityA, sessionID: 1, source: h.source("overflow")) == .busy)
        #expect(h.jobs.waiting.map(\.job.id) == ids)
        h.jobs.cancel(ids[4])
        #expect(h.jobs.latest?.job.id == ids[4])
        #expect(h.jobs.latest?.state == .cancelled)
        ids.remove(at: 4)
        let replacement = try h.start("replacement")
        ids.append(replacement)
        #expect(h.jobs.waiting.map(\.job.id) == ids)

        h.engine.complete(0, .success(.completed(UUID())))
        for (index, id) in ids.enumerated() {
            try await h.waitForCalls(index + 2)
            #expect(h.engine.calls[index + 1].job.id == id)
            h.engine.complete(index + 1, .success(.completed(UUID())))
        }
        try await h.waitForIdle()
        #expect(h.published.map(\.0.id) == [first] + ids)
        #expect(h.jobs.waiting.isEmpty)
        #expect(h.jobs.latest?.job.id == replacement)
        #expect(h.jobs.latest?.state == .completed)
    }

    @Test func activeCancellationHoldsSlotAndDropsLateActivityAndResult() async throws {
        let h = JobHarness()
        defer { h.engine.releaseAll() }
        await h.jobs.sessionDidStart(h.context())
        let first = try h.start("first")
        try await h.waitForCalls(1)
        await h.engine.calls[0].working()
        #expect(h.jobs.active?.state == .working)
        let next = try h.start("next")
        h.jobs.cancel(first)
        #expect(h.jobs.active?.state == .cancelling)
        #expect(h.jobs.isWorkerBusy)
        await h.engine.calls[0].working()
        #expect(h.jobs.active?.state == .cancelling)
        #expect(h.engine.calls.count == 1)
        h.engine.complete(0, .success(.completed(UUID())))
        try await h.waitForCalls(2)
        #expect(h.engine.calls[1].job.id == next)
        await h.engine.calls[0].working()
        #expect(h.jobs.active?.job.id == next)
        #expect(h.jobs.active?.state == .starting)
        #expect(h.jobs.latest?.job.id == first)
        #expect(h.jobs.latest?.state == .cancelled)
        #expect(h.published.isEmpty)
        #expect(h.callerResult == h.previous)
        let newResult = UUID()
        h.engine.complete(1, .success(.completed(newResult)))
        try await h.waitForIdle()
        #expect(h.callerResult == newResult)
        #expect(h.published.map(\.0.id) == [next])
    }

    enum CancellationDrainOrder: CaseIterable {
        case workerFirst, signalFirst
    }

    @Test(arguments: CancellationDrainOrder.allCases)
    func cancellationHoldsSlotUntilBothWorkerAndSignalExit(order: CancellationDrainOrder) async throws {
        let h = JobHarness()
        let dispatch = ControlledCancellationDispatch()
        h.cancellationDispatch = { task, acknowledge in dispatch.dispatch(task, acknowledge: acknowledge) }
        var next: UUID?
        defer {
            if let next { h.jobs.cancel(next) }
            h.engine.releaseAll()
            dispatch.releaseAll()
        }
        await h.jobs.sessionDidStart(h.context())
        let first = try h.start("first")
        try await h.waitForCalls(1)
        next = try h.start("next")
        h.jobs.cancel(first)
        h.jobs.cancel(first)
        #expect(dispatch.pending.count == 1)
        let signal = try #require(dispatch.pending.first)
        var workerExited = false
        let observer = Task {
            await signal.task.value
            workerExited = true
        }
        defer { observer.cancel() }

        switch order {
        case .workerFirst:
            h.engine.complete(0, .success(.completed(UUID())))
            try #require(await eventually { workerExited })
            // Awaiting the actual worker proves finish returned, not merely a resume attempt.
            await signal.task.value
        case .signalFirst:
            await dispatch.release()
            #expect(signal.task.isCancelled)
            #expect(dispatch.pending.isEmpty)
            #expect(h.engine.calls[0].reply != nil)
            #expect(!workerExited)
        }
        #expect(h.jobs.isWorkerBusy)
        #expect(h.jobs.active?.state == .cancelling)
        #expect(h.jobs.waiting.map(\.job.id) == [next])
        #expect(h.engine.calls.count == 1)
        #expect(h.published.isEmpty)
        #expect(h.callerResult == h.previous)

        switch order {
        case .workerFirst:
            await dispatch.release()
        case .signalFirst:
            h.engine.complete(0, .success(.completed(UUID())))
            try #require(await eventually { workerExited })
            await signal.task.value
        }
        try await h.waitForCalls(2)
        #expect(dispatch.pending.isEmpty)
        #expect(h.engine.calls.count == 2)
        #expect(h.engine.calls[1].job.id == next)
        #expect(h.jobs.waiting.isEmpty)
        #expect(h.jobs.latest?.job.id == first)
        #expect(h.jobs.latest?.state == .cancelled)
        #expect(h.published.isEmpty)
        let token = UUID()
        h.engine.complete(1, .success(.completed(token)))
        try await h.waitForIdle()
        #expect(h.engine.calls.count == 2)
        #expect(h.published.map(\.0.id) == [next])
        #expect(h.callerResult == token)
    }

    @Test func cancellationBeforeEngineStartsDoesNotInvokeIt() async throws {
        let h = JobHarness()
        defer { h.engine.releaseAll() }
        await h.jobs.sessionDidStart(h.context())
        let id = try h.start("book")
        h.jobs.cancel(id)
        #expect(h.jobs.active?.state == .cancelling)
        try await h.waitForIdle()
        #expect(h.engine.calls.isEmpty)
        #expect(h.jobs.latest?.state == .cancelled)
        #expect(h.callerResult == h.previous)
    }

    @Test func sessionSwitchAndSameAccountReentryDiscardStaleWorkerAndQueue() async throws {
        let h = JobHarness()
        defer { h.engine.releaseAll() }
        let sameConnectionOtherUser = SessionIdentity(connectionID: identityA.connectionID, userID: "other")
        await h.jobs.sessionDidStart(h.context())
        let original = try h.start("book", episode: "ep")
        try await h.waitForCalls(1)
        _ = try h.start("queued")
        await h.jobs.sessionWillEnd(.switch)
        #expect(h.jobs.active == nil)
        #expect(h.jobs.waiting.isEmpty)
        #expect(h.jobs.latest == nil)
        #expect(h.jobs.isWorkerBusy)
        await h.jobs.sessionDidStart(h.context(sameConnectionOtherUser, 2))
        #expect(h.jobs.start(identity: identityA, sessionID: 1, source: h.source("book")) == .stale)
        let newUser = try h.start("book", identity: sameConnectionOtherUser, sessionID: 2)
        h.jobs.invalidateMedia(identity: identityA, sessionID: 1, itemID: "book", episodeID: "ep")
        #expect(h.jobs.waiting.map(\.job.id) == [newUser])
        await h.engine.calls[0].working()
        #expect(h.jobs.active == nil)
        h.engine.complete(0, .success(.completed(UUID())))
        try await h.waitForCalls(2)
        #expect(h.engine.calls[0].job.id == original)
        #expect(h.engine.calls[1].job.id == newUser)
        #expect(h.published.isEmpty)
        #expect(h.jobs.latest == nil)
        await h.jobs.sessionWillEnd(.signOut)
        await h.jobs.sessionDidStart(h.context(identityA, 3))
        let reentry = try h.start("book", sessionID: 3)
        await h.engine.calls[1].working()
        #expect(h.jobs.active == nil)
        h.engine.complete(1, .success(.completed(UUID())))
        try await h.waitForCalls(3)
        #expect(h.engine.calls[2].job.id == reentry)
        #expect(h.published.isEmpty)
        let token = UUID()
        h.engine.complete(2, .success(.completed(token)))
        try await h.waitForIdle()
        #expect(h.published.map(\.0.id) == [reentry])
        #expect(h.callerResult == token)
    }

    @Test func differentConnectionCannotSubmitOrPublishInTheCurrentSession() async throws {
        let h = JobHarness()
        defer { h.engine.releaseAll() }
        await h.jobs.sessionDidStart(h.context())
        #expect(h.jobs.start(identity: identityB, sessionID: 1, source: h.source("book")) == .stale)
        _ = try h.start("book")
        try await h.waitForCalls(1)
        await h.jobs.sessionDidStart(h.context(identityB, 2))
        #expect(h.jobs.active == nil)
        #expect(h.jobs.isWorkerBusy)
        let newJob = try h.start("book", identity: identityB, sessionID: 2)
        h.engine.complete(0, .success(.completed(UUID())))
        try await h.waitForCalls(2)
        #expect(h.engine.calls[1].job.id == newJob)
        #expect(h.published.isEmpty)
        h.engine.complete(1, .success(.completed(UUID())))
        try await h.waitForIdle()
        #expect(h.published.map(\.0.id) == [newJob])
    }

    @Test func replacingOneEpisodeInvalidatesOnlyThatMediaAndRejectsOldRevision() async throws {
        let h = JobHarness()
        defer { h.engine.releaseAll() }
        await h.jobs.sessionDidStart(h.context())
        _ = try h.start("podcast", episode: "one")
        try await h.waitForCalls(1)
        _ = try h.start("podcast", episode: "one")
        let other = try h.start("podcast", episode: "two")
        h.setVersion("v2", item: "podcast", episode: "one")
        h.jobs.invalidateMedia(identity: identityA, sessionID: 1, itemID: "podcast", episodeID: "one")
        #expect(h.jobs.active == nil)
        #expect(h.jobs.waiting.map(\.job.id) == [other])
        #expect(h.jobs.isWorkerBusy)
        // The authority is responsible for matching a stable revision to the source.
        #expect(h.jobs.start(identity: identityA, sessionID: 1, source: h.source("podcast", episode: "one")) == .stale)
        let replacement = try h.start("podcast", episode: "one", revision: "v2")
        #expect(h.jobs.waiting.map(\.job.id) == [other, replacement])
        h.engine.complete(0, .success(.completed(UUID())))
        try await h.waitForCalls(2)
        #expect(h.engine.calls[1].job.id == other)
        #expect(h.jobs.latest == nil)
        #expect(h.published.isEmpty)
        h.engine.complete(1, .success(.completed(UUID())))
        try await h.waitForCalls(3)
        #expect(h.engine.calls[2].job.id == replacement)
        h.engine.complete(2, .success(.completed(UUID())))
        try await h.waitForIdle()
        #expect(h.published.map(\.0.id) == [other, replacement])
    }

    @Test func failedUnavailableAndStaleResultsNeverReplacePrevious() async throws {
        let h = JobHarness()
        defer { h.engine.releaseAll() }
        await h.jobs.sessionDidStart(h.context())
        let failed = try h.start("failed")
        try await h.waitForCalls(1)
        h.engine.complete(0, .failure(TestError.unexpected))
        try await h.waitForIdle()
        #expect(h.jobs.latest == TranscriptionJobStatus(job: h.engine.calls[0].job, state: .failed))
        #expect(h.jobs.latest?.job.id == failed)
        #expect(h.callerResult == h.previous)
        _ = try h.start("unavailable")
        try await h.waitForCalls(2)
        h.engine.complete(1, .success(.unavailable))
        try await h.waitForIdle()
        #expect(h.jobs.latest?.state == .unavailable)
        #expect(h.callerResult == h.previous)
        _ = try h.start("stale")
        try await h.waitForCalls(3)
        h.setVersion("v2", item: "stale")
        await h.engine.calls[2].working()
        #expect(h.jobs.active?.state == .starting)
        h.engine.complete(2, .success(.completed(UUID())))
        try await h.waitForIdle()
        #expect(h.published.isEmpty)
        #expect(h.callerResult == h.previous)
    }

    @Test func staleQueuedJobIsNotStartedAndCancellationErrorIsNotFailure() async throws {
        let h = JobHarness()
        defer { h.engine.releaseAll() }
        #expect(h.jobs.start(identity: identityA, sessionID: 1, source: h.source("first")) == .stale)
        await h.jobs.sessionDidStart(h.context())
        _ = try h.start("first")
        try await h.waitForCalls(1)
        _ = try h.start("stale")
        let last = try h.start("last")
        h.setVersion("v2", item: "stale")
        h.engine.complete(0, .failure(CancellationError()))
        try await h.waitForCalls(2)
        #expect(h.jobs.latest?.state == .cancelled)
        #expect(h.engine.calls[1].job.id == last)
        #expect(h.jobs.waiting.isEmpty)
        #expect(h.callerResult == h.previous)
        h.engine.complete(1, .success(.completed(UUID())))
        try await h.waitForIdle()
    }

    @Test(arguments: [false, true])
    func reentrantPublicationDoesNotJumpTheQueue(deferred: Bool) async throws {
        let h = JobHarness()
        defer { h.engine.releaseAll() }
        await h.jobs.sessionDidStart(h.context())
        _ = try h.start("first")
        try await h.waitForCalls(1)
        let waiting = try h.start("waiting")
        var reentrant: UUID?
        h.onPublish = { [weak h] _ in
            guard reentrant == nil, let h else { return }
            reentrant = try? h.start("reentrant")
        }
        if deferred { h.readiness = { _ in false } }
        h.engine.complete(0, .success(.completed(UUID())))
        if deferred {
            try await h.waitForIdle()
            h.readiness = { _ in true }
            h.jobs.readinessDidChange(identity: identityA, sessionID: 1)
        }
        try await h.waitForCalls(2)
        let reentrantID = try #require(reentrant)
        #expect(h.engine.calls[1].job.id == waiting)
        #expect(h.jobs.waiting.map(\.job.id) == [reentrantID])
        h.engine.complete(1, .success(.completed(UUID())))
        try await h.waitForCalls(3)
        #expect(h.engine.calls[2].job.id == reentrantID)
        h.engine.complete(2, .success(.completed(UUID())))
        try await h.waitForIdle()
    }

    @Test(arguments: [false, true])
    func lifecycleFlushWindowRejectsStaleWork(switching: Bool) async throws {
        let h = LifecycleJobHarness()
        let flush = Gate()
        h.flusher.flushGate = flush
        defer {
            flush.open()
            h.jobs.engine.releaseAll()
        }
        let context = try await h.started()
        let first = try h.jobs.start("first", sessionID: context.sessionID)
        try await h.jobs.waitForCalls(1)
        let queued = try h.jobs.start("queued", sessionID: context.sessionID)
        let transition = Task { () throws in
            if switching {
                try await h.lifecycle.switchAccount(to: identityB.connectionID)
            } else {
                await h.lifecycle.signOut()
            }
        }
        try #require(await eventually { h.log.entries.contains("flusher.flush") })
        #expect(h.lifecycle.gate == (switching ? .switching(from: identityA) : .signingOut(from: identityA)))
        #expect(
            h.jobs.jobs.start(identity: identityA, sessionID: context.sessionID, source: h.jobs.source("new")) == .stale
        )
        await h.jobs.engine.calls[0].working()
        #expect(h.jobs.jobs.active?.job.id == first)
        #expect(h.jobs.jobs.active?.state == .starting)
        h.jobs.engine.complete(0, .success(.completed(UUID())))
        try await h.jobs.waitForIdle()
        #expect(h.jobs.engine.calls.count == 1)
        #expect(h.jobs.jobs.active?.state == .awaitingReadiness)
        #expect(h.jobs.jobs.waiting.map(\.job.id) == [queued])
        #expect(h.jobs.jobs.latest == nil)
        #expect(h.jobs.published.isEmpty)
        #expect(h.jobs.callerResult == h.jobs.previous)
        flush.open()
        try await transition.value
        #expect(h.jobs.jobs.active == nil)
        #expect(h.jobs.jobs.waiting.isEmpty)
        #expect(h.lifecycle.gate == (switching ? .ready(identityB, isOffline: false) : .connect))
    }

    @Test func unreconciledExpiryAndSameAccountRoundTripCannotReviveAuthority() async throws {
        let h = LifecycleJobHarness()
        let cancellationSeen = Mutex(false)
        h.jobs.engine.onCancellation = { cancellationSeen.withLock { $0 = true } }
        defer { h.jobs.engine.releaseAll() }
        let context = try await h.started()
        _ = try h.jobs.start("first", sessionID: context.sessionID)
        try await h.jobs.waitForCalls(1)
        _ = try h.jobs.start("queued", sessionID: context.sessionID)

        // The fake producer revokes synchronously with expiry, before observation can reconcile.
        let authority = try #require(h.jobs.authorities[context.sessionID])
        authority.revoke()
        h.source.expireUnobserved()
        #expect(h.jobs.jobs.active == nil)
        #expect(h.jobs.jobs.waiting.isEmpty)
        #expect(h.jobs.jobs.isWorkerBusy)
        #expect(
            h.jobs.jobs.start(identity: identityA, sessionID: context.sessionID, source: h.jobs.source("new")) == .stale
        )
        h.source.publishUnobserved(.active(identityA, isOffline: true))
        #expect(h.lifecycle.readySession?.sessionID == context.sessionID)
        #expect(
            h.jobs.jobs.start(identity: identityA, sessionID: context.sessionID, source: h.jobs.source("new")) == .stale
        )
        await h.jobs.engine.calls[0].working()
        #expect(h.jobs.jobs.active == nil)
        try #require(await eventually { cancellationSeen.withLock { $0 } })
        h.jobs.engine.complete(0, .success(.completed(UUID())))
        try await h.jobs.waitForIdle()
        #expect(h.jobs.engine.calls[0].cancelledOnReturn)
        #expect(h.jobs.engine.calls.count == 1)
        #expect(h.jobs.published.isEmpty)
        #expect(h.jobs.callerResult == h.jobs.previous)

        // Reconcile an actual end and start a fresh session of the same identity.
        h.source.expire()
        try #require(await eventually { h.lifecycle.gate == .connect })
        // FakeParticipant's onStart is one-shot: bind the new authority before the coordinator.
        h.binder.onStart = { [weak jobs = h.jobs, weak binder = h.binder] in
            guard let jobs, let context = binder?.context else { return }
            jobs.authorities[context.sessionID] = TranscriptionSessionAuthority(
                identity: context.identity, sessionID: context.sessionID)
        }
        h.source.phase = .active(identityA, isOffline: true)
        try #require(await eventually { h.lifecycle.readySession?.identity == identityA })
        let reentry = try #require(h.binder.context)
        #expect(reentry.sessionID != context.sessionID)
        let newJob = try h.jobs.start("book", sessionID: reentry.sessionID)
        try await h.jobs.waitForCalls(2)
        await h.jobs.engine.calls[0].working()
        #expect(h.jobs.jobs.active?.job.id == newJob)
        let token = UUID()
        h.jobs.engine.complete(1, .success(.completed(token)))
        try await h.jobs.waitForIdle()
        #expect(h.jobs.published.map(\.0.id) == [newJob])
        #expect(h.jobs.callerResult == token)
    }

    @Test func revocationBeforeEngineEntrySkipsTheCall() async throws {
        let h = JobHarness()
        defer { h.engine.releaseAll() }
        await h.jobs.sessionDidStart(h.context())
        _ = try h.start("book")
        try #require(h.authorities[1]).revoke()
        try await h.waitForIdle()
        #expect(h.engine.calls.isEmpty)
        #expect(h.published.isEmpty)
        #expect(h.callerResult == h.previous)
    }

    @Test func missingMismatchedOrRevokedAuthorityCannotStart() async {
        let h = JobHarness()
        h.createAuthorityOnStart = false
        await h.jobs.sessionDidStart(h.context())
        #expect(h.jobs.start(identity: identityA, sessionID: 1, source: h.source("book")) == .stale)
        h.authorities[1] = TranscriptionSessionAuthority(identity: identityB, sessionID: 1)
        await h.jobs.sessionDidStart(h.context())
        #expect(h.jobs.start(identity: identityA, sessionID: 1, source: h.source("book")) == .stale)
        let revoked = TranscriptionSessionAuthority(identity: identityA, sessionID: 1)
        revoked.revoke()
        h.authorities[1] = revoked
        await h.jobs.sessionDidStart(h.context())
        #expect(h.jobs.start(identity: identityA, sessionID: 1, source: h.source("book")) == .stale)
        #expect(!h.jobs.isWorkerBusy)
    }

    @Test func authorityCannotBeAttachedToTwoCoordinators() async {
        let first = JobHarness()
        let second = JobHarness()
        first.createAuthorityOnStart = false
        second.createAuthorityOnStart = false
        let authority = TranscriptionSessionAuthority(identity: identityA, sessionID: 1)
        first.authorities[1] = authority
        second.authorities[1] = authority
        await first.jobs.sessionDidStart(first.context())
        await second.jobs.sessionDidStart(second.context())
        #expect(second.jobs.start(identity: identityA, sessionID: 1, source: second.source("book")) == .stale)
        authority.revoke()
        #expect(first.jobs.start(identity: identityA, sessionID: 1, source: first.source("book")) == .stale)
    }

    @Test func revokingRetiredAuthorityDoesNotCancelNewSession() async throws {
        let h = JobHarness()
        defer { h.engine.releaseAll() }
        await h.jobs.sessionDidStart(h.context())
        let old = try h.start("old")
        try await h.waitForCalls(1)
        let oldAuthority = try #require(h.authorities[1])
        await h.jobs.sessionDidStart(h.context(identityA, 2))
        let newJob = try h.start("new", sessionID: 2)
        oldAuthority.revoke()
        #expect(h.jobs.waiting.map(\.job.id) == [newJob])
        h.jobs.cancel(old)
        h.engine.complete(0, .success(.completed(UUID())))
        try await h.waitForCalls(2)
        #expect(h.engine.calls[1].job.id == newJob)
        h.jobs.cancel(old)
        #expect(h.jobs.active?.state == .starting)
        h.engine.complete(1, .success(.completed(UUID())))
        try await h.waitForIdle()
        #expect(h.published.map(\.0.id) == [newJob])
    }

    @Test func liveSourceIsCheckedBeforeUnreconciledExpiryAndDuringRestoring() async throws {
        let h = LifecycleJobHarness()
        defer { h.jobs.engine.releaseAll() }
        let context = try await h.started()
        #expect(h.lifecycle.isReady(identity: identityA, sessionID: context.sessionID))
        #expect(!h.lifecycle.isReady(identity: identityB, sessionID: context.sessionID))
        #expect(!h.lifecycle.isReady(identity: identityA, sessionID: context.sessionID + 1))
        _ = try h.jobs.start("book", sessionID: context.sessionID)
        try await h.jobs.waitForCalls(1)
        // Even independently of revocation, readiness must check the live source.
        h.source.publishUnobserved(.active(identityB, isOffline: false))
        #expect(!h.lifecycle.isReady(identity: identityA, sessionID: context.sessionID))
        h.source.expireUnobserved()
        #expect(h.lifecycle.readySession?.sessionID == context.sessionID)
        #expect(
            h.jobs.jobs.start(identity: identityA, sessionID: context.sessionID, source: h.jobs.source("new")) == .stale
        )
        await h.jobs.engine.calls[0].working()
        #expect(h.jobs.jobs.active?.state == .starting)
        h.source.publishUnobserved(.restoring)
        #expect(!h.lifecycle.isReady(identity: identityA, sessionID: context.sessionID))
        h.jobs.engine.complete(0, .success(.completed(UUID())))
        try await h.jobs.waitForIdle()
        #expect(h.jobs.published.isEmpty)
        #expect(h.jobs.callerResult == h.jobs.previous)
    }
}
