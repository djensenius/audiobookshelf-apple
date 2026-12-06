import Foundation
import Testing

@testable import ABSAppModel

@MainActor
private final class FakeTranscriptionEngine: TranscriptionJobEngine {
    struct Call {
        let job: TranscriptionJob
        let working: @Sendable () async -> Void
        var reply: CheckedContinuation<TranscriptionEngineResult, any Error>?
    }

    private(set) var calls: [Call] = []

    func run(_ job: TranscriptionJob, working: @escaping @Sendable () async -> Void) async throws
        -> TranscriptionEngineResult
    {
        try await withCheckedThrowingContinuation { reply in
            calls.append(Call(job: job, working: working, reply: reply))
        }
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

@MainActor
private final class JobHarness {
    struct Media: Hashable {
        let item: String
        let episode: String?
    }

    let engine = FakeTranscriptionEngine()
    var versions: [Media: String] = [:]
    var published: [(TranscriptionJob, UUID)] = []
    var onPublish: (@MainActor (TranscriptionJob) -> Void)?
    let previous = UUID()
    var callerResult: UUID
    lazy var jobs = TranscriptionJobs(
        engine: engine,
        isSourceCurrent: { [weak self] job in
            guard let self else { return false }
            let media = Media(item: job.source.itemID, episode: job.source.episodeID)
            return (versions[media] ?? "v1") == job.source.revision
        },
        publish: { [weak self] job, token in
            self?.published.append((job, token))
            self?.callerResult = token
            self?.onPublish?(job)
        })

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

@Suite @MainActor
struct TranscriptionJobsTests {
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

    @Test func reentrantPublicationDoesNotJumpTheQueue() async throws {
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
        h.engine.complete(0, .success(.completed(UUID())))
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
}
