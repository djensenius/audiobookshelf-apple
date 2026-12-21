import ABSCore
import ABSDownloads
import ABSPlayback
import AVFoundation
import Foundation
import Synchronization
import Testing

@testable import ABSAppModel

@Suite(.timeLimit(.minutes(1))) struct SessionSpeechTranscriberTests {
    typealias Gate = SpeechFileTranscriberTests.Gate
    enum Failure: Error, Equatable { case admission, start, finish, output }
    final class Order: Sendable {
        let values = Mutex<[Int]>([])
    }

    /// Controls only Apple's session boundary. All coarse grouping, child cancellation,
    /// finalization and joining are exercised through the actual SpeechSessionRunner.
    actor Session: SpeechFileSession {
        let entered = Gate()
        let release = Gate()
        let cancelEntered = Gate()
        let cancelRelease = Gate()
        let finishEntered = Gate()
        let finishRelease = Gate()
        let runs: [TimedTranscriptRun]
        let holdOutput: Bool
        let holdFinish: Bool
        let holdCancel: Bool
        let failure: Failure?
        private(set) var outputExited = false
        private(set) var finishExited = false
        private(set) var cancelExited = false

        init(
            runs: [TimedTranscriptRun] = [.init(text: "ok", start: 0, end: 1)],
            holdOutput: Bool = false, holdFinish: Bool = false, holdCancel: Bool = false,
            failure: Failure? = nil
        ) {
            self.runs = runs
            self.holdOutput = holdOutput
            self.holdFinish = holdFinish
            self.holdCancel = holdCancel
            self.failure = failure
        }

        func start() async throws {
            if failure == .start { throw Failure.start }
        }

        func finish() async throws {
            await finishEntered.open()
            if holdFinish { await finishRelease.wait() }
            finishExited = true
            if failure == .finish { throw Failure.finish }
        }

        func cancel() async {
            await cancelEntered.open()
            if holdCancel { await cancelRelease.wait() }
            await release.open()
            await finishRelease.open()
            cancelExited = true
        }

        func collect(limits: TranscriptValidationLimits) async throws -> [TimedTranscriptRun] {
            throw Failure.output  // This adapter must use the streaming runner, never collect.
        }

        func stream(
            limits: TranscriptValidationLimits, maxRunBytes: Int,
            sink: @escaping @Sendable (TimedTranscriptRun) async throws -> Void
        ) async throws {
            await entered.open()
            if holdOutput { await release.wait() }
            defer { outputExited = true }
            var events: [TranscriptEvent] = [.result(isFinal: true)]
            events += runs.map { .run(text: $0.text, start: $0.start, end: $0.end) }
            events.append(.completed)
            let fake = TimedTranscriptValidatorTests.FakeEvents(events: events, failure: nil)
            try await TimedTranscriptValidator.stream(fake, limits: limits, maxRunBytes: maxRunBytes, sink: sink)
            if failure == .output { throw Failure.output }
        }
    }

    let limits = SpeechFileLimits(
        maxFileBytes: 1_000_000, maxFrames: 100_000, maxDuration: 10,
        maxResults: 100, maxEvents: 100, maxRuns: 100, maxTextBytes: 100_000)

    /// Generated silent media only; the fake preparation actually opens it, checks its bounds
    /// and keeps that file frame alive until the real runner returns. No Speech/model call.
    private func media() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "session-speech-" + UUID().uuidString + ".caf")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000))
        buffer.frameLength = 16_000
        let channels = try #require(buffer.floatChannelData)
        let samples = channels[0]
        samples.update(repeating: 0, count: 16_000)
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
        return url
    }

    private func tracks(_ url: URL) -> [SessionSpeechTranscriber.Track] {
        [10.0, 0, 30].enumerated().map {
            .init(sourceIndex: $0.offset, url: url, start: $0.element, duration: 2)
        }
    }

    private func transcriber(
        sessions: [Session], order: Order = Order(),
        bounds: SessionSpeechTranscriber.Bounds = .init(),
        authority: @escaping @Sendable () throws -> Void = {},
        afterTrack: @escaping @Sendable (Int) -> Void = { _ in }
    ) -> SessionSpeechTranscriber {
        SessionSpeechTranscriber(
            locale: Locale(identifier: "en-CA"), limits: limits, bounds: bounds, checkAuthority: authority,
            testingStream: { url, _, limits, bytes, sink in
                let index = order.values.withLock { value in
                    let index = value.count
                    value.append(index)
                    return index
                }
                guard index < sessions.count else { throw Failure.output }
                let file = try AVAudioFile(forReading: url)
                let duration = try SpeechFileTranscriber.inputDuration(
                    frames: file.length, rate: file.processingFormat.sampleRate, limits: limits)
                try await SpeechSessionRunner.streamCoarse(
                    sessions[index], limits: limits.validationLimits(duration: duration),
                    maxGroupBytes: bytes, sink: sink)
                withExtendedLifetime(file) {}
                afterTrack(index)
            })
    }

    @Test func allTracksUseOriginalOrderAndFrozenOffsetsWithoutGapSnapping() async throws {
        let url = try media()
        defer { try? FileManager.default.removeItem(at: url) }
        let sessions = [Session(), Session(), Session()]
        let order = Order()
        let adapter = transcriber(sessions: sessions, order: order)
        let result = try await adapter.transcribeTracks(tracks(url), checkInput: {}, verifyTrack: {})
        #expect(order.values.withLock { $0 } == [0, 1, 2])
        #expect(result.cues.map(\.segment.sourceIndex) == [1, 0, 2])
        #expect(result.cues.map(\.start) == [0, 10, 30])
        #expect(result.cues.map(\.end) == [1, 11, 31])
        #expect(result.cue(at: 5) == nil)
        for session in sessions {
            #expect(await session.outputExited)
            #expect(await session.finishExited)
        }
    }

    @Test(arguments: [false, true])
    func admissionFailsBeforeFirstOrSecondPrepare(second: Bool) async throws {
        let url = try media()
        defer { try? FileManager.default.removeItem(at: url) }
        let allowed = Mutex(second)
        let order = Order()
        let adapter = transcriber(
            sessions: [Session(), Session()], order: order,
            authority: { if !allowed.withLock({ $0 }) { throw Failure.admission } },
            afterTrack: { _ in allowed.withLock { $0 = false } })
        await #expect(throws: Failure.admission) {
            try await adapter.transcribeTracks(tracks(url), checkInput: {}, verifyTrack: {})
        }
        #expect(order.values.withLock { $0.count } == (second ? 1 : 0))
    }

    @Test(arguments: [Failure.start, .finish, .output])
    func actualRunnerFailureDiscardsAllProvisionalText(failure: Failure) async throws {
        let url = try media()
        defer { try? FileManager.default.removeItem(at: url) }
        let session = Session(failure: failure)
        let order = Order()
        let adapter = transcriber(sessions: [session], order: order)
        await #expect(throws: failure) {
            try await adapter.transcribeTracks(tracks(url), checkInput: {}, verifyTrack: {})
        }
        #expect(order.values.withLock { $0.count } == 1)
        #expect(await session.cancelExited)
        #expect(await session.outputExited)
    }

    @Test(arguments: ["bytes", "groups", "utf16"])
    func aggregateAndPerGroupCapsAreEnforcedOnActualRunnerOutput(kind: String) async throws {
        let url = try media()
        defer { try? FileManager.default.removeItem(at: url) }
        let bounds: SessionSpeechTranscriber.Bounds
        let runs: [TimedTranscriptRun]
        switch kind {
        case "bytes":
            bounds = .init(textBytes: 1)
            runs = [.init(text: "ok", start: 0, end: 1)]
        case "groups":
            bounds = .init(groups: 1)
            runs = [.init(text: "a", start: 0, end: 0.5), .init(text: "b", start: 1, end: 1.5)]
        default:
            bounds = .init(groupUTF16: 1)
            runs = [.init(text: "😀", start: 0, end: 1)]
        }
        let adapter = transcriber(sessions: [Session(runs: runs)], bounds: bounds)
        await #expect(throws: TranscriptValidationError.limitExceeded) {
            try await adapter.transcribeTracks(tracks(url), checkInput: {}, verifyTrack: {})
        }
    }

    @Test func lateOutputIsDeniedAndActualCancellationJoinsBeforeFailureReturns() async throws {
        let url = try media()
        defer { try? FileManager.default.removeItem(at: url) }
        let runs: [TimedTranscriptRun] = [
            .init(text: "first", start: 0, end: 0.5), .init(text: "late", start: 1, end: 1.5),
        ]
        let session = Session(runs: runs, holdOutput: true, holdFinish: true, holdCancel: true)
        let current = Mutex(true)
        let returned = Mutex(false)
        let adapter = transcriber(sessions: [session])
        let task = Task {
            defer { returned.withLock { $0 = true } }
            return try await adapter.transcribeTracks(
                tracks(url), checkInput: { if !current.withLock({ $0 }) { throw Failure.admission } }, verifyTrack: {})
        }
        await session.entered.wait()
        await session.finishEntered.wait()
        current.withLock { $0 = false }
        await session.release.open()
        await session.cancelEntered.wait()
        #expect(!returned.withLock { $0 })
        #expect(!(await session.cancelExited))
        await session.cancelRelease.open()
        await #expect(throws: Failure.admission) { try await task.value }
        #expect(await session.cancelExited)
        #expect(await session.outputExited)
        #expect(await session.finishExited)
    }

    @Test func mailboxCancellationJoinsActualRunnerChildrenAndCancellationResource() async throws {
        let url = try media()
        defer { try? FileManager.default.removeItem(at: url) }
        let session = Session(holdOutput: true, holdFinish: true, holdCancel: true)
        let adapter = transcriber(sessions: [session])
        let signal = SpeechInputCancellation()
        let returned = Mutex(false)
        let task = Task {
            defer { returned.withLock { $0 = true } }
            return try await SessionSpeechTranscriber.joined(
                requests: signal.requests, request: { signal.request() }, finish: { signal.finish() }
            ) {
                try await adapter.transcribeTracks(Array(tracks(url).prefix(1)), checkInput: {}, verifyTrack: {})
            }
        }
        await session.entered.wait()
        await session.finishEntered.wait()
        await MainActor.run { signal.request() }
        await session.cancelEntered.wait()
        #expect(!returned.withLock { $0 })
        #expect(!(await session.cancelExited))
        await session.cancelRelease.open()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await session.cancelExited)
        #expect(await session.outputExited)
        #expect(await session.finishExited)
    }

    @Test func realMailboxCancelsOffMainOnceAndJoinedWaitsForRunner() async throws {
        let signal = SpeechInputCancellation()
        let (events, event) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let calls = Mutex(0)
        let entered = Gate()
        let release = Gate()
        let returned = Mutex(false)
        let runnerExited = Mutex(false)
        let task = Task {
            defer { returned.withLock { $0 = true } }
            return try await SessionSpeechTranscriber.joined(
                requests: signal.requests, request: { signal.request() }, finish: { signal.finish() }
            ) {
                defer { runnerExited.withLock { $0 = true } }
                await withTaskCancellationHandler {
                    await entered.open()
                    await release.wait()
                } onCancel: {
                    calls.withLock { $0 += 1 }
                    event.yield(Thread.isMainThread)  // Nonblocking: never occupies a cooperative thread waiting.
                }
                try Task.checkCancellation()
            }
        }
        await entered.wait()
        await MainActor.run { signal.request() }
        var iterator = events.makeAsyncIterator()
        let onMain = await iterator.next()
        #expect(onMain == false)
        await MainActor.run { signal.request() }
        #expect(calls.withLock { $0 } == 1)
        #expect(!returned.withLock { $0 })
        #expect(!runnerExited.withLock { $0 })
        await release.open()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(runnerExited.withLock { $0 })
        #expect(returned.withLock { $0 })
        event.finish()
    }

    @Test func finalAuthorityFailureAndInvalidLimitsNeverYieldATranscript() async throws {
        let url = try media()
        defer { try? FileManager.default.removeItem(at: url) }
        let allowed = Mutex(true)
        let adapter = transcriber(
            sessions: [Session()], authority: { if !allowed.withLock({ $0 }) { throw Failure.admission } },
            afterTrack: { _ in allowed.withLock { $0 = false } })
        await #expect(throws: Failure.admission) {
            try await adapter.transcribeTracks(Array(tracks(url).prefix(1)), checkInput: {}, verifyTrack: {})
        }
        let invalid = transcriber(sessions: [], bounds: .init(groups: 0))
        await #expect(throws: SpeechFileError.invalidLimits) {
            try await invalid.transcribeTracks(tracks(url), checkInput: {}, verifyTrack: {})
        }
    }
}
