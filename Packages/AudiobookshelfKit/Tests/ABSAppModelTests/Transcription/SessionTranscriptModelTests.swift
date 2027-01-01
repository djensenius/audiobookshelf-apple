import ABSCore
import ABSData
import ABSPlayback
import Dispatch
import Foundation
import Synchronization
import Testing

@testable import ABSAppModel

private actor TranscriptEngineGate {
    nonisolated let entered = AsyncStream<Void>.makeStream()
    private var continuation: CheckedContinuation<Void, Never>?

    func run() async throws -> SessionTranscriptBuffer {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            entered.continuation.yield(())
        }
        // Deliberately ignores cancellation: ownership and generation must still fence it.
        return try transcriptBuffer()
    }

    func release() {
        continuation?.resume()
        continuation = nil
    }
}

private func transcriptBuffer() throws -> SessionTranscriptBuffer {
    var buffer = SessionTranscriptBuffer()
    try buffer.append(.init(sourceIndex: 0, start: 10, end: 20, text: "First paragraph"))
    try buffer.append(.init(sourceIndex: 0, start: 30, end: 40, text: "Read ahead"))
    try buffer.append(.init(sourceIndex: 0, start: 390, end: 410, text: "Partial ending"))
    return buffer
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct SessionTranscriptModelTests {
    private func context(_ id: UInt64 = 1) -> SessionContext {
        SessionContext(
            identity: SessionIdentity(connectionID: FakePlaybackControl.serverID, userID: "reader"),
            client: nil, isOffline: true, sessionID: id)
    }

    private func setup(playing: Bool = false) async throws
        -> (SessionTranscriptModel, CurrentPlayback, FakePlaybackControl)
    {
        let current = CurrentPlayback()
        let control = FakePlaybackControl()
        control.load(FakePlaybackControl.bookSession(), at: 12, playing: playing)
        current.bind(control)
        let model = SessionTranscriptModel(playback: current) { _ in try transcriptBuffer() }
        await model.sessionDidStart(context())
        #expect(model.generate(for: FakePlaybackControl.key()))
        await model.waitForAttempt()
        return (model, current, control)
    }

    @Test func productionHasNoEngine() async {
        let current = CurrentPlayback()
        let model = SessionTranscriptModel(playback: current)
        await model.sessionDidStart(context())
        let key = FakePlaybackControl.key()
        #expect(!model.isAvailable)
        #expect(!model.generate(for: key))
        #expect(model.startIssue(for: key) == .unavailable)
        #expect(!model.isBusy)
    }

    @Test(arguments: ["limit", "failure"])
    func terminalStateFromOneItemDoesNotLeakIntoAnotherItem(kind: String) async throws {
        let current = CurrentPlayback()
        let control = FakePlaybackControl()
        control.load(FakePlaybackControl.bookSession())
        current.bind(control)
        let calls = Mutex(0)
        let model = SessionTranscriptModel(playback: current) { _ in
            let call = calls.withLock { count -> Int in
                count += 1
                return count
            }
            if call == 1 {
                if kind == "limit" { throw TranscriptValidationError.limitExceeded }
                throw URLError(.cannotLoadFromNetwork)
            }
            return try transcriptBuffer()
        }
        await model.sessionDidStart(context())
        let first = FakePlaybackControl.key()
        #expect(model.generate(for: first))
        await model.waitForAttempt()
        #expect(model.limitationReached(for: first) == (kind == "limit"))
        #expect(model.failed(for: first) == (kind == "failure"))
        if kind == "limit" {
            model.clearNotice()
            #expect(model.limitationReached(for: first))  // UI still explains why Generate is disabled.
        }

        let second = FakePlaybackControl.key(item: "second-book")
        control.mediaKey = second
        #expect(!model.limitationReached(for: second))
        #expect(!model.failed(for: second))
        #expect(model.notice(for: second) == nil)
        #expect(model.generate(for: second))
        await model.waitForAttempt()
        #expect(model.transcript(for: second) != nil)
        #expect(model.limitationReached(for: first) == (kind == "limit"))
        #expect(model.failed(for: first) == (kind == "failure"))
    }

    @Test func generateExplainsWhenTheLifecycleSessionIsNotReady() {
        let current = CurrentPlayback()
        let control = FakePlaybackControl()
        control.load(FakePlaybackControl.bookSession())
        current.bind(control)
        let model = SessionTranscriptModel(playback: current) { _ in try transcriptBuffer() }

        let key = FakePlaybackControl.key()
        #expect(!model.generate(for: key))
        #expect(model.startIssue(for: key) == .noActiveSession)
        #expect(!model.isBusy)
    }

    @Test func openFollowAndGapAreReadOnly() async throws {
        let (model, _, control) = try await setup()
        let key = FakePlaybackControl.key()
        let first = try #require(model.currentParagraph(for: key))
        #expect(first.cueIndex == 0)
        #expect(model.transcript(for: key)?.cues.count == 3)
        #expect(model.transcript(for: key)?.cues.last?.isClipped == true)
        control.currentTime = 25
        #expect(model.currentParagraph(for: key) == nil)
        control.currentTime = 35
        #expect(model.currentParagraph(for: key)?.cueIndex == 1)
        #expect(control.calls.isEmpty)
        // Opening B is an empty view, not replacement of the one completed A slot.
        #expect(model.transcript(for: FakePlaybackControl.key(item: "other")) == nil)
        #expect(model.transcript(for: key) != nil)
    }

    @Test(arguments: [false, true])
    func paragraphSeekPreservesPlayIntent(playing: Bool) async throws {
        let (model, _, control) = try await setup(playing: playing)
        let key = FakePlaybackControl.key()
        let id = try #require(model.paragraphID(at: 1, for: key))
        await model.userRead(id, for: key)
        #expect(control.calls == [.seek(30)])
        #expect(control.currentTime == 30)
        #expect(control.isPlaybackRequested == playing)
        #expect(control.isPlaying == playing)
    }

    @Test func scrollSettleReadAheadDeduplicatesAndRejectsOldIDs() async throws {
        let (model, _, control) = try await setup()
        let key = FakePlaybackControl.key()
        let id = try #require(model.paragraphID(at: 1, for: key))
        await model.scrollSettled(from: .decelerating, to: .idle, top: id, linked: true, key: key)
        await model.scrollSettled(from: .interacting, to: .idle, top: id, linked: true, key: key)
        #expect(control.calls == [.seek(30)])
        #expect(model.generate(for: key))
        await model.waitForAttempt()
        await model.userRead(id, for: key)
        #expect(control.calls == [.seek(30)])
        let fresh = try #require(model.paragraphID(at: 1, for: key))
        await model.userRead(fresh, for: key)
        #expect(control.calls == [.seek(30), .seek(30)])
    }

    @Test func repeatParagraphTapsSeekAgainToRelisten() async throws {
        let (model, _, control) = try await setup()
        let key = FakePlaybackControl.key()
        let id = try #require(model.paragraphID(at: 1, for: key))
        await model.userRead(id, for: key)
        #expect(control.calls == [.seek(30)])
        control.currentTime = 35
        await model.userRead(id, for: key)
        #expect(control.calls == [.seek(30), .seek(30)])
        #expect(control.currentTime == 30)
        #expect(!control.isPlaybackRequested)
        #expect(!control.isPlaying)
    }

    @Test func completedTranscriptSurvivesBackgroundAndCanSeek() async throws {
        let (model, _, control) = try await setup()
        let key = FakePlaybackControl.key()
        let generation = model.generation
        let ids = model.paragraphIDs(for: key)
        #expect(ids.count == 3)
        #expect(ids.map(\.cueIndex) == [0, 1, 2])
        #expect(ids.allSatisfy { $0.generation == generation })
        let id = try #require(model.paragraphID(at: 1, for: key))
        #expect(ids[1] == id)
        model.handle(scenePhase: .background)
        #expect(model.generation == generation)
        #expect(model.transcript(for: key) != nil)
        #expect(model.paragraphIDs(for: key) == ids)
        await model.userRead(id, for: key)
        #expect(control.calls == [.seek(30)])
        #expect(control.currentTime == 30)
    }

    @Test func appOwnedAttemptSurvivesTranscriptDismissalAndBackgroundWhileProcessLives() async throws {
        let current = CurrentPlayback()
        let control = FakePlaybackControl()
        control.load(FakePlaybackControl.bookSession())
        current.bind(control)
        let gate = TranscriptEngineGate()
        let model = SessionTranscriptModel(playback: current) { _ in try await gate.run() }
        let key = FakePlaybackControl.key()
        await model.sessionDidStart(context())
        #expect(model.generate(for: key))
        var entered = gate.entered.stream.makeAsyncIterator()
        _ = await entered.next()

        model.dismiss(for: key)
        model.handle(scenePhase: .background)
        #expect(model.isBusy)
        #expect(model.generationProgress?.phase == .checkingSession)
        #expect(!model.generate(for: key))

        await gate.release()
        await model.waitForAttempt()
        #expect(!model.isBusy)
        #expect(model.transcript(for: key) != nil)
    }

    @Test func explicitCancelLeavesAVisibleCancelledNoticeWithoutPartialTranscript() async throws {
        let current = CurrentPlayback()
        let control = FakePlaybackControl()
        control.load(FakePlaybackControl.bookSession())
        current.bind(control)
        let gate = TranscriptEngineGate()
        let model = SessionTranscriptModel(playback: current) { _ in try await gate.run() }
        let key = FakePlaybackControl.key()
        await model.sessionDidStart(context())
        #expect(model.generate(for: key))
        var entered = gate.entered.stream.makeAsyncIterator()
        _ = await entered.next()

        model.cancelByUser()
        #expect(model.generationProgress?.phase == .cancelling)
        #expect(model.notice(for: key)?.kind == .cancelled)
        await gate.release()
        await model.waitForAttempt()

        #expect(!model.isBusy)
        #expect(model.notice(for: key)?.kind == .cancelled)
        #expect(model.transcript(for: key) == nil)
    }

    @Test func onlyOptedInSettledGesturesSeek() async throws {
        let (model, _, control) = try await setup()
        let key = FakePlaybackControl.key()
        let id = try #require(model.paragraphID(at: 1, for: key))
        for old in [SessionTranscriptModel.ScrollPhase.idle, .tracking, .animating] {
            await model.scrollSettled(from: old, to: .idle, top: id, linked: true, key: key)
        }
        for old in [SessionTranscriptModel.ScrollPhase.interacting, .decelerating] {
            await model.scrollSettled(from: old, to: .idle, top: id, linked: false, key: key)
            await model.scrollSettled(from: old, to: .animating, top: id, linked: true, key: key)
            await model.scrollSettled(from: old, to: .idle, top: nil, linked: true, key: key)
        }
        #expect(control.calls.isEmpty)
        await model.scrollSettled(from: .interacting, to: .idle, top: id, linked: true, key: key)
        #expect(control.calls == [.seek(30)])
    }

    @Test(arguments: ["starting", "unloaded", "idle", "rebind", "start", "timeline", "source", "connection"])
    func stalePlaybackCannotReadOrSeek(change: String) async throws {
        let (model, current, control) = try await setup()
        let key = FakePlaybackControl.key()
        let id = try #require(model.paragraphID(at: 1, for: key))
        switch change {
        case "starting": control.phase = .starting
        case "unloaded": control.phase = .unloaded
        case "idle": control.phase = .idle
        case "rebind": current.bind(control)  // Even ABA rebinding the identical object is stale.
        case "start": control.startGeneration += 1
        case "timeline": control.timeline = PlaybackTimeline(tracks: [], chapters: [])
        case "source": control.mediaKey = FakePlaybackControl.key(item: "replacement")
        default:
            control.mediaKey = MediaKey(serverConnectionID: UUID(), libraryItemId: key.libraryItemId)
        }
        #expect(model.transcript(for: key) == nil)
        #expect(model.paragraphIDs(for: key).isEmpty)
        await model.userRead(id, for: key)
        #expect(control.calls.isEmpty)
    }

    @Test func replacedControlIsNotForwardedToAndNilLandingIsNotRetried() async throws {
        let (model, current, control) = try await setup()
        let key = FakePlaybackControl.key()
        let id = try #require(model.paragraphID(at: 1, for: key))
        control.seeksLand = false
        await model.scrollSettled(from: .interacting, to: .idle, top: id, linked: true, key: key)
        await model.scrollSettled(from: .decelerating, to: .idle, top: id, linked: true, key: key)
        #expect(control.calls == [.seek(30)])
        let replacement = FakePlaybackControl()
        replacement.load(FakePlaybackControl.bookSession())
        current.bind(replacement)
        await model.userRead(id, for: key)
        #expect(replacement.calls.isEmpty)
        #expect(control.calls == [.seek(30)])
    }

    @Test(arguments: ["cancel", "end", "sessionABA", "timeline", "binding"])
    func ignoredCancellationCannotPublishAndOwnsOneDrainingSlot(change: String) async throws {
        let current = CurrentPlayback()
        let control = FakePlaybackControl()
        control.load(FakePlaybackControl.bookSession())
        current.bind(control)
        let gate = TranscriptEngineGate()
        let cancelled = AsyncStream<Bool>.makeStream()
        let model = SessionTranscriptModel(playback: current) { _ in
            try await withTaskCancellationHandler {
                try await gate.run()
            } onCancel: {
                cancelled.continuation.yield(Thread.isMainThread)
            }
        }
        let key = FakePlaybackControl.key()
        await model.sessionDidStart(context())
        #expect(model.generate(for: key))
        var entered = gate.entered.stream.makeAsyncIterator()
        _ = await entered.next()
        switch change {
        case "cancel": model.cancel()
        case "end": await model.sessionWillEnd(.signOut)
        case "sessionABA":
            await model.sessionWillEnd(.switch)
            await model.sessionDidStart(context())
        case "timeline": control.timeline = PlaybackTimeline(tracks: [], chapters: [])
        default: current.bind(control)
        }
        #expect(model.isBusy)
        if change == "end" || change == "sessionABA" {
            #expect(model.activeKey == nil && model.activeTitle == nil)
        }
        #expect(!model.generate(for: key))
        #expect(model.transcript(for: key) == nil)
        if ["cancel", "end", "sessionABA"].contains(change) {
            var events = cancelled.stream.makeAsyncIterator()
            let handlerWasMain = await events.next()
            #expect(handlerWasMain == false)
        }
        await gate.release()
        await model.waitForAttempt()
        #expect(!model.isBusy)
        #expect(model.transcript(for: key) == nil)
        #expect(control.calls.isEmpty)
        // A replacement is admitted only after the ignored-cancel runner actually joined.
        await model.sessionDidStart(context(2))
        control.load(FakePlaybackControl.bookSession())
        current.bind(control)
        #expect(model.generate(for: key))
        _ = await entered.next()
        await gate.release()
        await model.waitForAttempt()
        #expect(model.transcript(for: key)?.cues.count == 3)
    }

    @Test func blockingCancellationHandlerDoesNotBlockMainActorOrReleaseBusySlot() async {
        let current = CurrentPlayback()
        let control = FakePlaybackControl()
        control.load(FakePlaybackControl.bookSession())
        current.bind(control)
        let gate = TranscriptEngineGate()
        let cancelling = AsyncStream<Bool>.makeStream()
        let releaseSignal = DispatchSemaphore(value: 0)
        defer { releaseSignal.signal() }
        let model = SessionTranscriptModel(playback: current) { _ in
            try await withTaskCancellationHandler {
                try await gate.run()
            } onCancel: {
                cancelling.continuation.yield(Thread.isMainThread)
                releaseSignal.wait()
            }
        }
        await model.sessionDidStart(context())
        let key = FakePlaybackControl.key()
        #expect(model.generate(for: key))
        var entered = gate.entered.stream.makeAsyncIterator()
        _ = await entered.next()
        model.cancel()
        var signals = cancelling.stream.makeAsyncIterator()
        let handlerWasMain = await signals.next()
        #expect(handlerWasMain == false)
        // Reaching these MainActor assertions while the handler is blocked is the regression.
        model.cancel()  // Repeated requests must not touch the blocked worker's Task status lock.
        #expect(model.isBusy)
        #expect(!model.generate(for: key))
        #expect(model.transcript(for: key) == nil)
        // Resuming a continuation also takes the cancelled task's status lock. Release the
        // test handler first; awaiting gate.release() before this creates a test-only deadlock.
        releaseSignal.signal()
        #expect(model.isBusy)  // The engine is still suspended at its gate.
        #expect(model.transcript(for: key) == nil)
        await gate.release()
        await model.waitForAttempt()
        #expect(!model.isBusy)
        #expect(model.transcript(for: key) == nil)
    }

    @Test func newAttemptAfterDrainCannotReviveEarlierSession() async throws {
        let (model, _, control) = try await setup()
        let key = FakePlaybackControl.key()
        let old = try #require(model.paragraphID(at: 0, for: key))
        await model.sessionWillEnd(.expired)
        await model.sessionDidStart(context(2))
        #expect(model.transcript(for: key) == nil)
        #expect(model.generate(for: key))
        await model.waitForAttempt()
        await model.userRead(old, for: key)
        #expect(control.calls.isEmpty)
        #expect(model.transcript(for: key) != nil)
    }

    @Test func overLimitEngineCannotPublishOrAffectPlayback() async {
        let current = CurrentPlayback()
        let control = FakePlaybackControl()
        control.load(FakePlaybackControl.bookSession(), at: 12, playing: true)
        current.bind(control)
        let model = SessionTranscriptModel(playback: current) { _ in
            var buffer = SessionTranscriptBuffer()
            try buffer.append(
                .init(
                    sourceIndex: 0, start: 0, end: 1,
                    text: String(repeating: "a", count: SessionTranscriptBuffer.maximumGroupUTF16 + 1)))
            return buffer
        }
        await model.sessionDidStart(context())
        let key = FakePlaybackControl.key()
        #expect(model.generate(for: key))
        await model.waitForAttempt()
        #expect(model.failed)
        #expect(!model.isBusy)
        #expect(model.transcript(for: key) == nil)
        #expect(control.calls.isEmpty)
        #expect(control.currentTime == 12)
        #expect(control.isPlaybackRequested)
    }

    @Test func noLoadedAudioOrWrongSessionDeclinesGeneration() async {
        let current = CurrentPlayback()
        let control = FakePlaybackControl()
        current.bind(control)
        let model = SessionTranscriptModel(playback: current) { _ in try transcriptBuffer() }
        let key = FakePlaybackControl.key()
        #expect(!model.generate(for: key))
        #expect(model.startIssue(for: key) == .noActiveSession)
        await model.sessionDidStart(context())
        #expect(!model.generate(for: key))
        #expect(model.startIssue(for: key) == .playbackNotReady)
        control.start(FakePlaybackControl.bookSession())
        #expect(!model.generate(for: key))
        #expect(model.startIssue(for: key) == .playbackNotReady)
        control.load(FakePlaybackControl.bookSession())
        let wrongAccountKey = MediaKey(serverConnectionID: UUID(), libraryItemId: "li_book")
        #expect(!model.generate(for: wrongAccountKey))
        #expect(model.startIssue(for: wrongAccountKey) == .differentAccount)
    }
}
