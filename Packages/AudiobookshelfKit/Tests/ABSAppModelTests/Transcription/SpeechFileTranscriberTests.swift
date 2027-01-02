import ABSTestSupport
import CoreMedia
import Foundation
import Speech
import Synchronization
import Testing

@testable import ABSAppModel

@Suite struct SpeechFileTranscriberTests {
    actor Gate {
        private var isOpen = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            if isOpen { return }
            await withCheckedContinuation { waiters.append($0) }
        }

        func open() {
            isOpen = true
            let pending = waiters
            waiters.removeAll()
            for waiter in pending { waiter.resume() }
        }

        func opened() -> Bool { isOpen }
    }

    enum Failure: Error, Equatable { case start, finish, collector, limit }

    final class CancellationFlag: Sendable {
        private let storage = Mutex(false)
        func mark() { storage.withLock { $0 = true } }
        var value: Bool { storage.withLock { $0 } }
    }

    actor FakeSession: SpeechFileSession {
        let startEntered = Gate()
        let startRelease = Gate()
        let finishEntered = Gate()
        let finishRelease = Gate()
        let collectEntered = Gate()
        let collectRelease = Gate()
        let cancelEntered = Gate()
        let cancelRelease = Gate()
        let postStartCancelRelease = Gate()
        let startTaskCancelled = CancellationFlag()

        let holdStart: Bool
        let holdFinish: Bool
        let holdCollect: Bool
        let holdCancel: Bool
        let holdPostStartCancel: Bool
        let failure: Failure?
        private(set) var started = false
        private(set) var beforeStartCancels = 0
        private(set) var afterStartCancels = 0
        private(set) var beforeStartCancelsCompleted = 0
        private(set) var afterStartCancelsCompleted = 0
        private(set) var collectExited = false
        private(set) var finishExited = false

        init(
            holdStart: Bool = false, holdFinish: Bool = false, holdCollect: Bool = false,
            holdCancel: Bool = false, holdPostStartCancel: Bool = false, failure: Failure? = nil
        ) {
            self.holdStart = holdStart
            self.holdFinish = holdFinish
            self.holdCollect = holdCollect
            self.holdCancel = holdCancel
            self.holdPostStartCancel = holdPostStartCancel
            self.failure = failure
        }

        func start() async throws {
            await startEntered.open()
            await withTaskCancellationHandler {
                if holdStart { await startRelease.wait() }
            } onCancel: {
                startTaskCancelled.mark()
            }
            if failure == .start { throw Failure.start }
            started = true
        }

        func finish() async throws {
            await finishEntered.open()
            if holdFinish { await finishRelease.wait() }
            finishExited = true
            if failure == .finish { throw Failure.finish }
        }

        func cancel() async {
            let startedAtEntry = started
            if startedAtEntry { afterStartCancels += 1 } else { beforeStartCancels += 1 }
            await cancelEntered.open()
            if holdCancel { await cancelRelease.wait() }
            if startedAtEntry && holdPostStartCancel { await postStartCancelRelease.wait() }
            await finishRelease.open()
            await collectRelease.open()
            if startedAtEntry { afterStartCancelsCompleted += 1 } else { beforeStartCancelsCompleted += 1 }
        }

        func collect(limits: TranscriptValidationLimits) async throws -> [TimedTranscriptRun] {
            await collectEntered.open()
            if holdCollect { await collectRelease.wait() }
            collectExited = true
            if failure == .collector {
                var accumulator = try TranscriptAccumulator(limits: limits)
                try accumulator.consume(.result(isFinal: true))
                try accumulator.consume(.run(text: "ok", start: 0, end: 1))
                throw Failure.collector
            }
            if failure == .limit {
                var accumulator = try TranscriptAccumulator(limits: limits)
                try accumulator.consume(.result(isFinal: true))
                try accumulator.consume(.run(text: "ok", start: 0, end: 1))
                try accumulator.consume(.run(text: "too much text", start: 1, end: 2))
            }
            return [TimedTranscriptRun(text: "ok", start: 0, end: 1)]
        }

        func stream(
            limits: TranscriptValidationLimits, maxRunBytes: Int,
            sink: @escaping @Sendable (TimedTranscriptRun) async throws -> Void
        ) async throws {
            await collectEntered.open()
            if holdCollect { await collectRelease.wait() }
            defer { collectExited = true }
            let events = TimedTranscriptValidatorTests.FakeEvents(
                events: [.result(isFinal: true), .run(text: "ok", start: 0, end: 1), .completed],
                failure: failure == .collector ? .failed : nil)
            try await TimedTranscriptValidator.stream(events, limits: limits, maxRunBytes: maxRunBytes, sink: sink)
        }
    }

    actor CompetingFailureSession: SpeechFileSession {
        let collectorEntered = Gate()
        let cancellationEntered = Gate()
        let cancellationRelease = Gate()
        let startChildCancelled = CancellationFlag()

        func start() async throws {
            await collectorEntered.wait()
            throw Failure.start
        }

        func finish() async throws {}

        func cancel() async {
            await cancellationEntered.open()
            await withTaskCancellationHandler {
                await cancellationRelease.wait()
            } onCancel: {
                startChildCancelled.mark()
            }
        }

        func collect(limits: TranscriptValidationLimits) async throws -> [TimedTranscriptRun] {
            await collectorEntered.open()
            await cancellationEntered.wait()
            throw Failure.collector
        }

        func stream(
            limits: TranscriptValidationLimits, maxRunBytes: Int,
            sink: @escaping @Sendable (TimedTranscriptRun) async throws -> Void
        ) async throws {
            _ = try await collect(limits: limits)
        }
    }

    enum CollectionMode: Sendable { case array, stream }

    let validation = TranscriptValidationLimits(duration: 4, results: 3, events: 10, runs: 3, utf8Bytes: 10)
    let fileLimits = SpeechFileLimits(
        maxFileBytes: 100, maxFrames: 100, maxDuration: 4,
        maxResults: 3, maxEvents: 10, maxRuns: 3, maxTextBytes: 10)

    func waitUntil(_ condition: () async -> Bool) async -> Bool {
        var budget = WaitBudget(.seconds(5))
        while budget.hasTimeLeft() {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    @Test func succeedsOnlyWhenBothChildrenSucceed() async throws {
        let fake = FakeSession()
        let output = try await SpeechSessionRunner.run(fake, limits: validation)
        #expect(output == [TimedTranscriptRun(text: "ok", start: 0, end: 1)])
        #expect(await fake.finishExited)
        #expect(await fake.collectExited)
        #expect(await fake.afterStartCancels == 0)
    }

    @Test func finishFailureDiscardsCollectedOutput() async {
        let fake = FakeSession(failure: .finish)
        await #expect(throws: Failure.finish) {
            try await SpeechSessionRunner.run(fake, limits: validation)
        }
        #expect(await fake.collectExited)
        #expect(await fake.afterStartCancels >= 1)
    }

    @Test func collectorFailureCancelsAndJoinsFinishingChild() async {
        let fake = FakeSession(holdFinish: true, holdCollect: true, failure: .collector)
        let task = Task { try await SpeechSessionRunner.run(fake, limits: validation) }
        #expect(await waitUntil { await fake.finishEntered.opened() })
        #expect(await waitUntil { await fake.collectEntered.opened() })
        await fake.collectRelease.open()
        #expect(await waitUntil { await fake.cancelEntered.opened() })
        #expect(await waitUntil { await fake.finishExited })
        await fake.finishRelease.open()
        await #expect(throws: Failure.collector) {
            try await task.value
        }
        #expect(await fake.collectExited)
        #expect(await fake.finishExited)
        #expect(await fake.beforeStartCancels + fake.afterStartCancels >= 1)
    }

    @Test func startFailureStopsCollector() async {
        let fake = FakeSession(holdCollect: true, failure: .start)
        let task = Task { try await SpeechSessionRunner.run(fake, limits: validation) }
        #expect(await waitUntil { await fake.cancelEntered.opened() })
        #expect(await waitUntil { await fake.collectExited })
        await fake.collectRelease.open()
        await #expect(throws: Failure.start) {
            try await task.value
        }
        #expect(await fake.collectExited)
        #expect(await fake.beforeStartCancels >= 1)
    }

    @Test(arguments: [CollectionMode.array, .stream])
    func initiatingStartFailureSurvivesCompetingCleanupFailure(mode: CollectionMode) async {
        let fake = CompetingFailureSession()
        let task = Task {
            switch mode {
            case .array:
                _ = try await SpeechSessionRunner.run(fake, limits: validation)
            case .stream:
                try await SpeechSessionRunner.stream(fake, limits: validation, maxRunBytes: 4) { _ in }
            }
        }
        #expect(await waitUntil { await fake.cancellationEntered.opened() })
        #expect(await waitUntil { fake.startChildCancelled.value })
        await fake.cancellationRelease.open()
        await #expect(throws: Failure.start) { try await task.value }
    }

    @Test(arguments: [CollectionMode.array, .stream])
    func parentCancellationWinsOverRecordedFailureDuringCleanup(mode: CollectionMode) async {
        let fake = CompetingFailureSession()
        let task = Task {
            switch mode {
            case .array:
                _ = try await SpeechSessionRunner.run(fake, limits: validation)
            case .stream:
                try await SpeechSessionRunner.stream(fake, limits: validation, maxRunBytes: 4) { _ in }
            }
        }
        #expect(await waitUntil { await fake.cancellationEntered.opened() })
        #expect(await waitUntil { fake.startChildCancelled.value })
        task.cancel()
        await fake.cancellationRelease.open()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func outputLimitCancelsAndJoinsFinishingChild() async {
        let fake = FakeSession(holdFinish: true, holdCollect: true, failure: .limit)
        let task = Task { try await SpeechSessionRunner.run(fake, limits: validation) }
        #expect(await waitUntil { await fake.finishEntered.opened() })
        #expect(await waitUntil { await fake.collectEntered.opened() })
        await fake.collectRelease.open()
        #expect(await waitUntil { await fake.cancelEntered.opened() })
        #expect(await waitUntil { await fake.finishExited })
        await fake.finishRelease.open()
        await #expect(throws: TranscriptValidationError.limitExceeded) { try await task.value }
        #expect(await fake.finishExited)
        #expect(await fake.afterStartCancels >= 1)
    }

    @Test func finishFailureStopsAndJoinsSuspendedCollector() async {
        let fake = FakeSession(holdCollect: true, failure: .finish)
        let task = Task { try await SpeechSessionRunner.run(fake, limits: validation) }
        #expect(await waitUntil { await fake.cancelEntered.opened() })
        #expect(await waitUntil { await fake.collectExited })
        await fake.collectRelease.open()
        await #expect(throws: Failure.finish) {
            try await task.value
        }
        #expect(await fake.collectExited)
        #expect(await fake.afterStartCancels >= 1)
    }

    @Test func cancellationDuringStartIsRepeatedAfterStartAndJoined() async {
        let fake = FakeSession(holdStart: true, holdCollect: true, holdCancel: true)
        let completed = Gate()
        let task = Task {
            do {
                let result = try await SpeechSessionRunner.run(fake, limits: validation)
                await completed.open()
                return result
            } catch {
                await completed.open()
                throw error
            }
        }
        #expect(await waitUntil { await fake.startEntered.opened() })
        #expect(await waitUntil { await fake.collectEntered.opened() })
        task.cancel()
        #expect(await waitUntil { await fake.cancelEntered.opened() })
        #expect(await fake.beforeStartCancels == 1)
        await fake.startRelease.open()
        // The first cancel is still blocked; the second must be sent after start took effect.
        #expect(await waitUntil { await fake.afterStartCancels > 0 })
        #expect(!(await completed.opened()))
        await fake.cancelRelease.open()
        await fake.collectRelease.open()
        await fake.finishRelease.open()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await fake.afterStartCancels >= 1)
        #expect(await fake.collectExited)
    }

    @Test func collectorFailureDuringStartRepeatsCompletedEarlyCancelAndJoinsCleanup() async {
        let fake = FakeSession(holdStart: true, holdCollect: true, holdPostStartCancel: true, failure: .collector)
        let completed = Gate()
        let parentCancelled = Gate()
        let task = Task {
            do {
                let result = try await SpeechSessionRunner.run(fake, limits: validation)
                await completed.open()
                return result
            } catch {
                if Task.isCancelled { await parentCancelled.open() }
                await completed.open()
                throw error
            }
        }

        #expect(await waitUntil { await fake.startEntered.opened() })
        #expect(await waitUntil { await fake.collectEntered.opened() })
        await fake.collectRelease.open()
        // The first cancel must finish while start is still held and inactive.
        #expect(await waitUntil { await fake.beforeStartCancelsCompleted == 1 })
        // The group has observed the collector's failure and cancelled its start child.
        #expect(await waitUntil { fake.startTaskCancelled.value })
        #expect(!(await fake.started))
        #expect(await fake.collectExited)
        #expect(!(await completed.opened()))

        await fake.startRelease.open()
        #expect(await waitUntil { await fake.afterStartCancels == 1 })
        // The runner must wait for the second cancel, not return a partial result.
        #expect(await fake.afterStartCancelsCompleted == 0)
        #expect(!(await completed.opened()))
        await fake.postStartCancelRelease.open()
        await #expect(throws: Failure.collector) { try await task.value }
        #expect(!(await parentCancelled.opened()))
        #expect(await fake.started)
        #expect(await fake.beforeStartCancelsCompleted == 1)
        #expect(await fake.afterStartCancelsCompleted == 1)
        #expect(await fake.collectExited)
        #expect(!(await fake.finishEntered.opened()))
    }

    @Test func cancellationDuringFinishStopsAndJoinsCollector() async {
        let fake = FakeSession(holdFinish: true, holdCollect: true)
        let task = Task { try await SpeechSessionRunner.run(fake, limits: validation) }
        #expect(await waitUntil { await fake.finishEntered.opened() })
        #expect(await waitUntil { await fake.collectEntered.opened() })
        task.cancel()
        #expect(await waitUntil { await fake.cancelEntered.opened() })
        await fake.finishRelease.open()
        await fake.collectRelease.open()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await fake.afterStartCancels >= 1)
        #expect(await fake.finishExited)
        #expect(await fake.collectExited)
    }

    @Test func availabilityIsExplicitWithoutInstalling() throws {
        try SpeechFileTranscriber.checkAssetStatus(.installed)
        #expect(throws: SpeechFileError.unavailable(.supported)) {
            try SpeechFileTranscriber.checkAssetStatus(.supported)
        }
        #expect(throws: SpeechFileError.unavailable(.downloading)) {
            try SpeechFileTranscriber.checkAssetStatus(.downloading)
        }
        #expect(throws: SpeechFileError.unavailable(.unsupported)) {
            try SpeechFileTranscriber.checkAssetStatus(.unsupported)
        }
    }

    @Test func validatesInputMetadataBeforeAnalysis() throws {
        #expect(try SpeechFileTranscriber.inputDuration(frames: 100, rate: 25, limits: fileLimits) == 4)
        #expect(throws: SpeechFileError.durationLimitExceeded) {
            try SpeechFileTranscriber.inputDuration(frames: 101, rate: 100, limits: fileLimits)
        }
        #expect(throws: SpeechFileError.durationLimitExceeded) {
            try SpeechFileTranscriber.inputDuration(frames: 100, rate: 20, limits: fileLimits)
        }
        #expect(throws: SpeechFileError.invalidLocalFile) {
            try SpeechFileTranscriber.inputDuration(frames: 0, rate: 20, limits: fileLimits)
        }
        #expect(throws: SpeechFileError.invalidLocalFile) {
            try SpeechFileTranscriber.inputDuration(frames: 100, rate: .nan, limits: fileLimits)
        }
        #expect(throws: SpeechFileError.invalidLocalFile) {
            try SpeechFileTranscriber.inputDuration(frames: 100, rate: 25.5, limits: fileLimits)
        }
    }

    @Test func rejectsRemoteURLWithoutPreparingAssets() async {
        await #expect(throws: SpeechFileError.invalidLocalFile) {
            try await SpeechFileTranscriber.transcribe(
                localFile: URL(string: "https://example.invalid/audio")!, locale: Locale(identifier: "en_US"),
                limits: fileLimits)
        }
    }

    @Test func rejectsInvalidLocalInputsBeforeSpeech() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "speech-preflight-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let empty = directory.appending(path: "empty")
        let oversized = directory.appending(path: "oversized")
        try Data().write(to: empty)
        try Data(repeating: 0, count: 101).write(to: oversized)
        var query = try #require(URLComponents(url: empty, resolvingAgainstBaseURL: true))
        query.query = "q=1"
        var fragment = try #require(URLComponents(url: empty, resolvingAgainstBaseURL: true))
        fragment.fragment = "part"
        for url in [directory, empty, try #require(query.url), try #require(fragment.url)] {
            await #expect(throws: SpeechFileError.invalidLocalFile) {
                try await SpeechFileTranscriber.transcribe(
                    localFile: url, locale: Locale(identifier: "en_US"), limits: fileLimits)
            }
        }
        await #expect(throws: SpeechFileError.fileSizeLimitExceeded) {
            try await SpeechFileTranscriber.transcribe(
                localFile: oversized, locale: Locale(identifier: "en_US"), limits: fileLimits)
        }
        await #expect(throws: TranscriptValidationError.invalidLimits) {
            try await SpeechFileTranscriber.stream(
                localFile: empty, locale: Locale(identifier: "en_US"), limits: fileLimits, maxRunBytes: 0
            ) { _ in }
        }
    }

    @Test func mapsActualAttributedRunsIncrementally() throws {
        var first = AttributedString("hi")
        first.audioTimeRange = CMTimeRange(start: .zero, end: CMTime(seconds: 1, preferredTimescale: 100))
        var second = AttributedString(" é")
        second.audioTimeRange = CMTimeRange(
            start: CMTime(seconds: 1, preferredTimescale: 100),
            end: CMTime(seconds: 2, preferredTimescale: 100))
        var accumulator = try TranscriptAccumulator(limits: validation)
        try accumulator.consumeSpeechResult(text: first + second, isFinal: true)
        try accumulator.consume(.completed)
        #expect(
            try accumulator.finish() == [
                TimedTranscriptRun(text: "hi", start: 0, end: 1),
                TimedTranscriptRun(text: " é", start: 1, end: 2),
            ])
    }

    @Test func speechEndpointRoundingPreservesTextForArrayAndStreaming() async throws {
        let duration = 74_679.0 / 22_050.0
        let limits = TranscriptValidationLimits(duration: duration, results: 3, events: 10, runs: 3, utf8Bytes: 100)
        var text = AttributedString(" path.")
        text.audioTimeRange = CMTimeRange(
            start: CMTime(value: 41_280, timescale: 16_000), duration: CMTime(value: 12_909, timescale: 16_000))
        var accumulator = try TranscriptAccumulator(limits: limits)
        try accumulator.consumeSpeechResult(
            text: text, isFinal: true, audioEnd: CMTime(value: 74_679, timescale: 22_050))
        try accumulator.consume(.completed)
        let expected = [TimedTranscriptRun(text: " path.", start: 2.58, end: duration)]
        #expect(try accumulator.finish() == expected)
        let received = ReceivedRuns()
        var state = try TranscriptValidationState(limits: limits, maxRunBytes: 100)
        try await state.streamSpeechResult(
            text: text, isFinal: true, audioEnd: CMTime(value: 74_679, timescale: 22_050)
        ) {
            await received.add($0)
        }
        #expect(await received.runs == expected)
    }

    @Test func speechEndpointToleranceIsBoundedAndDoesNotMaskInvalidRanges() async throws {
        let end = CMTime(value: 65_536, timescale: 16_384)
        let cases: [(CMTime, CMTime, CMTime, Bool)] = [
            (CMTime(value: 41, timescale: 10), .zero, end, true),
            (CMTime(value: 4, timescale: 1), .zero, end, true),
            (CMTime(value: 131_071, timescale: 32_768), .zero, end, true),
            (CMTime(value: 4_194_271, timescale: 1_048_576), .zero, end, false),
            (CMTime(value: 99_999, timescale: 25_000), .zero, CMTime(value: 4, timescale: 1), false),
            (CMTime(value: 131_071, timescale: 32_768), end, end, false),
            (CMTime(value: 131_071, timescale: 32_768), CMTime(value: 131_071, timescale: 32_768), end, false),
            (CMTime(value: 131_071, timescale: 32_768), CMTime(value: -1, timescale: 1), end, false),
        ]
        for (audioEnd, start, end, valid) in cases {
            let duration = audioEnd.seconds
            let limits = TranscriptValidationLimits(duration: duration, results: 3, events: 10, runs: 3, utf8Bytes: 100)
            var text = AttributedString("x")
            text.audioTimeRange = CMTimeRange(start: start, end: end)
            var state = try TranscriptValidationState(limits: limits, maxRunBytes: 100)
            let received = ReceivedRuns()
            if valid {
                try await state.streamSpeechResult(text: text, isFinal: true, audioEnd: audioEnd) {
                    await received.add($0)
                }
                #expect(
                    await received.runs
                        == [TimedTranscriptRun(text: "x", start: start.seconds, end: min(4, duration))])
            } else {
                await #expect(throws: TranscriptValidationError.invalidTimestamp) {
                    try await state.streamSpeechResult(text: text, isFinal: true, audioEnd: audioEnd) {
                        await received.add($0)
                    }
                }
                #expect(await received.runs.isEmpty)
            }
        }
    }

    @Test func normalizedSpeechEndDoesNotHideBackwardsRawEnd() async throws {
        let duration = 4 - 1.0 / 32_768
        let limits = TranscriptValidationLimits(duration: duration, results: 3, events: 10, runs: 3, utf8Bytes: 100)
        var first = AttributedString("a")
        first.audioTimeRange = CMTimeRange(start: .zero, end: CMTime(value: 65_536, timescale: 16_384))
        var second = AttributedString("b")
        second.audioTimeRange = CMTimeRange(start: .zero, end: CMTime(value: 131_071, timescale: 32_768))
        var state = try TranscriptValidationState(limits: limits, maxRunBytes: 100)
        let audioEnd = CMTime(value: 131_071, timescale: 32_768)
        try await state.streamSpeechResult(text: first, isFinal: true, audioEnd: audioEnd) { _ in }
        await #expect(throws: TranscriptValidationError.invalidTimestamp) {
            try await state.streamSpeechResult(text: second, isFinal: true, audioEnd: audioEnd) { _ in }
        }
    }

    @Test func mixedScaleSpeechEndpointUsesActualAudioResolution() async throws {
        let duration = 74_679.0 / 22_050.0
        let limits = TranscriptValidationLimits(duration: duration, results: 3, events: 10, runs: 3, utf8Bytes: 100)
        let expected = [TimedTranscriptRun(text: " path.", start: 2.58, end: duration)]
        for start in [CMTime(value: 41_280, timescale: 16_000), CMTime(value: 113_778, timescale: 44_100)] {
            var text = AttributedString(" path.")
            text.audioTimeRange = CMTimeRange(start: start, duration: CMTime(value: 12_909, timescale: 16_000))
            var accumulator = try TranscriptAccumulator(limits: limits)
            try accumulator.consumeSpeechResult(
                text: text, isFinal: true, audioEnd: CMTime(value: 74_679, timescale: 22_050))
            try accumulator.consume(.completed)
            #expect(try accumulator.finish() == expected)
            var state = try TranscriptValidationState(limits: limits, maxRunBytes: 100)
            let received = ReceivedRuns()
            try await state.streamSpeechResult(
                text: text, isFinal: true, audioEnd: CMTime(value: 74_679, timescale: 22_050)
            ) { await received.add($0) }
            #expect(await received.runs == expected)
        }
    }

    @Test func speechRejectsRoundedComputedEndpoint() async throws {
        let range = CMTimeRange(
            start: CMTime(value: 1, timescale: 2_000_000_000),
            duration: CMTime(value: 1, timescale: 2_000_000_001))
        #expect(range.end.hasBeenRounded)
        var text = AttributedString("x")
        text.audioTimeRange = range
        let limits = TranscriptValidationLimits(duration: 1, results: 3, events: 10, runs: 3, utf8Bytes: 100)
        var accumulator = try TranscriptAccumulator(limits: limits)
        #expect(throws: TranscriptValidationError.invalidTimestamp) {
            try accumulator.consumeSpeechResult(text: text, isFinal: true)
        }
        var state = try TranscriptValidationState(limits: limits, maxRunBytes: 100)
        await #expect(throws: TranscriptValidationError.invalidTimestamp) {
            try await state.streamSpeechResult(text: text, isFinal: true) { _ in }
        }
    }

    @Test(arguments: [nil, 0, 0.5, 1.5, -.infinity, .infinity, .nan, Double.greatestFiniteMagnitude, 1])
    func speechInvalidOrPathologicalSampleRateCannotExcuseLargeEnd(rate: Double?) async throws {
        let limits = TranscriptValidationLimits(duration: 1, results: 3, events: 10, runs: 3, utf8Bytes: 100)
        var text = AttributedString("x")
        text.audioTimeRange = CMTimeRange(start: .zero, end: CMTime(value: 25_001, timescale: 25_000))
        let audioEnd = rate.flatMap { speechAudioEnd(frames: 1, sampleRate: $0) }
        #expect((audioEnd != nil) == (rate == 1))
        var state = try TranscriptValidationState(limits: limits, maxRunBytes: 100)
        await #expect(throws: TranscriptValidationError.invalidTimestamp) {
            try await state.streamSpeechResult(text: text, isFinal: true, audioEnd: audioEnd) { _ in }
        }
    }

    @Test func speechRejectsInvalidOrMismatchedExactAudioEnd() async throws {
        let rounded = CMTimeConvertScale(CMTime(value: 1, timescale: 3), timescale: 2, method: .default)
        #expect(rounded.hasBeenRounded)
        let cases: [(Double, CMTime)] = [
            (0.5, rounded), (1, .invalid), (1, .indefinite),
            (1, .positiveInfinity), (1, CMTime(value: 2, timescale: 1)),
        ]
        for (duration, audioEnd) in cases {
            let limits = TranscriptValidationLimits(duration: duration, results: 3, events: 10, runs: 3, utf8Bytes: 100)
            var text = AttributedString("x")
            text.audioTimeRange = CMTimeRange(start: .zero, end: CMTime(value: 1, timescale: 4))
            var state = try TranscriptValidationState(limits: limits, maxRunBytes: 100)
            await #expect(throws: TranscriptValidationError.invalidTimestamp) {
                try await state.streamSpeechResult(text: text, isFinal: true, audioEnd: audioEnd) { _ in }
            }
        }
        #expect(speechAudioEnd(frames: 162_566, sampleRate: 48_000) == CMTime(value: 162_566, timescale: 48_000))
        #expect(speechAudioEnd(frames: 0, sampleRate: 48_000) == nil)
    }

    @Test(arguments: [49, 51])
    func speechToleranceIsIndependentOfInputSampleWidth(hundredths: Int64) async throws {
        let audioEnd = CMTime(value: 8_820_000 - hundredths, timescale: 2_205_000)
        let limits = TranscriptValidationLimits(
            duration: audioEnd.seconds, results: 3, events: 10, runs: 3, utf8Bytes: 100)
        var text = AttributedString("x")
        text.audioTimeRange = CMTimeRange(start: .zero, end: CMTime(value: 4, timescale: 1))
        var state = try TranscriptValidationState(limits: limits, maxRunBytes: 100)
        try await state.streamSpeechResult(text: text, isFinal: true, audioEnd: audioEnd) { _ in }
    }

    @Test func speechAcceptsExactHalfSampleBoundary() async throws {
        let duration = 8.0 / 16_000
        let limits = TranscriptValidationLimits(duration: duration, results: 3, events: 10, runs: 3, utf8Bytes: 100)
        var text = AttributedString("x")
        text.audioTimeRange = CMTimeRange(start: .zero, end: CMTime(value: 17, timescale: 32_000))
        var accumulator = try TranscriptAccumulator(limits: limits)
        let audioEnd = CMTime(value: 8, timescale: 16_000)
        try accumulator.consumeSpeechResult(text: text, isFinal: true, audioEnd: audioEnd)
        try accumulator.consume(.completed)
        #expect(try accumulator.finish() == [TimedTranscriptRun(text: "x", start: 0, end: duration)])
        var state = try TranscriptValidationState(limits: limits, maxRunBytes: 100)
        let received = ReceivedRuns()
        try await state.streamSpeechResult(text: text, isFinal: true, audioEnd: audioEnd) { await received.add($0) }
        #expect(await received.runs == [TimedTranscriptRun(text: "x", start: 0, end: duration)])
    }

    @Test func observedSpeechEndFor48kSourcePreservesText() async throws {
        let duration = 162_566.0 / 48_000
        let limits = TranscriptValidationLimits(duration: duration, results: 3, events: 10, runs: 3, utf8Bytes: 100)
        var text = AttributedString(" path.")
        text.audioTimeRange = CMTimeRange(
            start: CMTime(value: 41_280, timescale: 16_000), duration: CMTime(value: 12_909, timescale: 16_000))
        var accumulator = try TranscriptAccumulator(limits: limits)
        let audioEnd = CMTime(value: 162_566, timescale: 48_000)
        try accumulator.consumeSpeechResult(text: text, isFinal: true, audioEnd: audioEnd)
        try accumulator.consume(.completed)
        let expected = [TimedTranscriptRun(text: " path.", start: 2.58, end: duration)]
        #expect(try accumulator.finish() == expected)
        var state = try TranscriptValidationState(limits: limits, maxRunBytes: 100)
        let received = ReceivedRuns()
        try await state.streamSpeechResult(text: text, isFinal: true, audioEnd: audioEnd) { await received.add($0) }
        #expect(await received.runs == expected)
    }

    @Test(arguments: [62_500, 62_501])
    func speechExactToleranceBoundaryAndJustBeyond(ticks: Int64) async throws {
        let audioEnd = CMTime(value: 192_000, timescale: 48_000)
        let limits = TranscriptValidationLimits(duration: 4, results: 3, events: 10, runs: 3, utf8Bytes: 100)
        var text = AttributedString("x")
        text.audioTimeRange = CMTimeRange(
            start: .zero, end: CMTime(value: 8_000_000_000 + ticks, timescale: 2_000_000_000))
        var accumulator = try TranscriptAccumulator(limits: limits)
        var state = try TranscriptValidationState(limits: limits, maxRunBytes: 100)
        if ticks == 62_500 {
            try accumulator.consumeSpeechResult(text: text, isFinal: true, audioEnd: audioEnd)
            try accumulator.consume(.completed)
            #expect(try accumulator.finish() == [TimedTranscriptRun(text: "x", start: 0, end: 4)])
            try await state.streamSpeechResult(text: text, isFinal: true, audioEnd: audioEnd) { _ in }
        } else {
            #expect(throws: TranscriptValidationError.invalidTimestamp) {
                try accumulator.consumeSpeechResult(text: text, isFinal: true, audioEnd: audioEnd)
            }
            await #expect(throws: TranscriptValidationError.invalidTimestamp) {
                try await state.streamSpeechResult(text: text, isFinal: true, audioEnd: audioEnd) { _ in }
            }
        }
    }

    @Test func speechRejectsUnrepresentableCutoffRatherThanRounding() async throws {
        let cases = [
            (CMTime(value: Int64.max - 1, timescale: 1), CMTime(value: Int64.max, timescale: 1)),
            (CMTime(value: 2_000_000_000, timescale: 2_000_000_001), CMTime(value: 1_000_001, timescale: 1_000_000)),
        ]
        for (audioEnd, end) in cases {
            let maximum = CMTimeAdd(audioEnd, CMTime(value: 1, timescale: 32_000))
            #expect(!maximum.isNumeric || maximum.hasBeenRounded)
            let limits = TranscriptValidationLimits(
                duration: audioEnd.seconds, results: 3, events: 10, runs: 3, utf8Bytes: 100)
            var text = AttributedString("x")
            text.audioTimeRange = CMTimeRange(start: .zero, end: end)
            var accumulator = try TranscriptAccumulator(limits: limits)
            #expect(throws: TranscriptValidationError.invalidTimestamp) {
                try accumulator.consumeSpeechResult(text: text, isFinal: true, audioEnd: audioEnd)
            }
            var state = try TranscriptValidationState(limits: limits, maxRunBytes: 100)
            await #expect(throws: TranscriptValidationError.invalidTimestamp) {
                try await state.streamSpeechResult(text: text, isFinal: true, audioEnd: audioEnd) { _ in }
            }
        }
    }

    @Test func speechRejectsBeyondExactCutoffWhenDoubleEndpointsMatch() async throws {
        let audioEnd = CMTime(value: 1_000_000_000, timescale: 1)
        let end = CMTime(value: 2_000_000_000_000_062_501, timescale: 2_000_000_000)
        let maximum = CMTimeAdd(audioEnd, CMTime(value: 1, timescale: 32_000))
        #expect(CMTimeCompare(end, maximum) > 0)
        #expect(end.seconds == maximum.seconds)
        let limits = TranscriptValidationLimits(
            duration: audioEnd.seconds, results: 3, events: 10, runs: 3, utf8Bytes: 100)
        var text = AttributedString("x")
        text.audioTimeRange = CMTimeRange(start: .zero, end: end)
        var accumulator = try TranscriptAccumulator(limits: limits)
        #expect(throws: TranscriptValidationError.invalidTimestamp) {
            try accumulator.consumeSpeechResult(text: text, isFinal: true, audioEnd: audioEnd)
        }
        var state = try TranscriptValidationState(limits: limits, maxRunBytes: 100)
        await #expect(throws: TranscriptValidationError.invalidTimestamp) {
            try await state.streamSpeechResult(text: text, isFinal: true, audioEnd: audioEnd) { _ in }
        }
    }

    @Test func orderedMixedScaleSpeechRangesRemainValid() async throws {
        var first = AttributedString("a")
        first.audioTimeRange = CMTimeRange(
            start: CMTime(value: 1, timescale: 2), duration: CMTime(value: 3, timescale: 4))
        var second = AttributedString("b")
        second.audioTimeRange = CMTimeRange(
            start: CMTime(value: 3, timescale: 4), duration: CMTime(value: 4, timescale: 5))
        var state = try TranscriptValidationState(limits: validation, maxRunBytes: 100)
        let received = ReceivedRuns()
        try await state.streamSpeechResult(text: first + second, isFinal: true) { await received.add($0) }
        #expect(await received.runs.map(\.text) == ["a", "b"])
    }

    @Test(arguments: [false, true])
    func speechRejectsBackwardsCMTimesThatCollapseToSameDouble(startMovesBackwards: Bool) async throws {
        let a = CMTime(value: 2_000_000_001, timescale: 2_000_000_000)
        let b = CMTime(value: 2_000_000_002, timescale: 2_000_000_001)
        let first = CMTimeRange(
            start: startMovesBackwards ? a : .zero,
            duration: startMovesBackwards ? CMTime(value: 1_999_999_999, timescale: 2_000_000_000) : a)
        let second = CMTimeRange(
            start: startMovesBackwards ? b : .zero,
            duration: startMovesBackwards ? CMTime(value: 2_000_000_000, timescale: 2_000_000_001) : b)
        let later = startMovesBackwards ? first.start : first.end
        let earlier = startMovesBackwards ? second.start : second.end
        #expect(CMTimeCompare(later, earlier) > 0)
        #expect(later.seconds == earlier.seconds)
        var firstText = AttributedString("a")
        firstText.audioTimeRange = first
        var secondText = AttributedString("b")
        secondText.audioTimeRange = second
        let limits = TranscriptValidationLimits(duration: 4, results: 3, events: 10, runs: 3, utf8Bytes: 100)
        var accumulator = try TranscriptAccumulator(limits: limits)
        try accumulator.consumeSpeechResult(text: firstText, isFinal: true)
        #expect(throws: TranscriptValidationError.invalidTimestamp) {
            try accumulator.consumeSpeechResult(text: secondText, isFinal: true)
        }
        var state = try TranscriptValidationState(limits: limits, maxRunBytes: 100)
        try await state.streamSpeechResult(text: firstText, isFinal: true) { _ in }
        await #expect(throws: TranscriptValidationError.invalidTimestamp) {
            try await state.streamSpeechResult(text: secondText, isFinal: true) { _ in }
        }
    }

    @Test func attributedTextWithoutTimeOrOverLimitFails() throws {
        var accumulator = try TranscriptAccumulator(limits: validation)
        #expect(throws: TranscriptValidationError.invalidTimestamp) {
            try accumulator.consumeSpeechResult(text: AttributedString("no time"), isFinal: true)
        }
        let tiny = TranscriptValidationLimits(duration: 4, results: 3, events: 10, runs: 3, utf8Bytes: 1)
        var bounded = try TranscriptAccumulator(limits: tiny)
        #expect(throws: TranscriptValidationError.limitExceeded) {
            try bounded.consumeSpeechResult(text: AttributedString("é"), isFinal: true)
        }
    }

    @Test func exhaustedRunOrEventBudgetRejectsAnotherAttributedRun() async throws {
        var first = AttributedString("ok")
        first.audioTimeRange = CMTimeRange(start: .zero, end: CMTime(seconds: 1, preferredTimescale: 100))
        let text = first + AttributedString("no timestamp")
        let limits = [
            TranscriptValidationLimits(duration: 4, results: 3, events: 10, runs: 1, utf8Bytes: 100),
            TranscriptValidationLimits(duration: 4, results: 3, events: 2, runs: 3, utf8Bytes: 100),
        ]
        for limit in limits {
            var accumulator = try TranscriptAccumulator(limits: limit)
            #expect(throws: TranscriptValidationError.limitExceeded) {
                try accumulator.consumeSpeechResult(text: text, isFinal: true)
            }
            var state = try TranscriptValidationState(limits: limit, maxRunBytes: 100)
            let received = ReceivedRuns()
            await #expect(throws: TranscriptValidationError.limitExceeded) {
                try await state.streamSpeechResult(text: text, isFinal: true) { await received.add($0) }
            }
            #expect(await received.runs == [TimedTranscriptRun(text: "ok", start: 0, end: 1)])
        }
    }

    @Test func attributedStreamingAppliesPerRunAndCumulativeUnicodeBounds() async throws {
        var first = AttributedString("é")
        first.audioTimeRange = CMTimeRange(start: .zero, end: CMTime(seconds: 1, preferredTimescale: 100))
        var second = AttributedString("😀")
        second.audioTimeRange = CMTimeRange(
            start: CMTime(seconds: 0.5, preferredTimescale: 100),
            end: CMTime(seconds: 2, preferredTimescale: 100))
        let received = ReceivedRuns()
        var state = try TranscriptValidationState(limits: validation, maxRunBytes: 3)
        await #expect(throws: TranscriptValidationError.limitExceeded) {
            try await state.streamSpeechResult(text: first + second, isFinal: true) { await received.add($0) }
        }
        #expect(await received.runs == [TimedTranscriptRun(text: "é", start: 0, end: 1)])

        let tiny = TranscriptValidationLimits(duration: 4, results: 3, events: 10, runs: 3, utf8Bytes: 5)
        var cumulative = try TranscriptValidationState(limits: tiny, maxRunBytes: 4)
        await #expect(throws: TranscriptValidationError.limitExceeded) {
            try await cumulative.streamSpeechResult(text: first + second, isFinal: true) { _ in }
        }
        var overlap = try TranscriptValidationState(limits: validation, maxRunBytes: 4)
        let overlapping = ReceivedRuns()
        try await overlap.streamSpeechResult(text: first + second, isFinal: true) { await overlapping.add($0) }
        #expect(
            await overlapping.runs == [
                TimedTranscriptRun(text: "é", start: 0, end: 1),
                TimedTranscriptRun(text: "😀", start: 0.5, end: 2),
            ])
    }

    @Test(arguments: [1, 512])
    func attributedScalarBoundariesKeepBytesAndTimes(markCount: Int) async throws {
        var first = AttributedString("e")
        first.audioTimeRange = CMTimeRange(start: .zero, end: CMTime(seconds: 1, preferredTimescale: 100))
        var second = AttributedString(String(repeating: "\u{301}", count: markCount))
        second.audioTimeRange = CMTimeRange(
            start: CMTime(seconds: 1, preferredTimescale: 100),
            end: CMTime(seconds: 2, preferredTimescale: 100))
        let text = first + second
        #expect(text.runs.count == 2)
        let limits = TranscriptValidationLimits(duration: 4, results: 3, events: 10, runs: 3, utf8Bytes: 4096)
        let expectedBytes = [Array("e".utf8), Array(String(repeating: "\u{301}", count: markCount).utf8)]
        let received = ReceivedRuns()
        var state = try TranscriptValidationState(limits: limits, maxRunBytes: markCount * 2)
        try await state.streamSpeechResult(text: text, isFinal: true) { await received.add($0) }
        let runs = await received.runs
        #expect(runs.count == 2)
        #expect(runs.map(\.start) == [0, 1])
        #expect(runs.map(\.end) == [1, 2])
        #expect(runs.map { Array($0.text.utf8) } == expectedBytes)
        var accumulator = try TranscriptAccumulator(limits: limits)
        try accumulator.consumeSpeechResult(text: text, isFinal: true)
        try accumulator.consume(.completed)
        let collected = try accumulator.finish()
        #expect(collected.map(\.start) == [0, 1])
        #expect(collected.map(\.end) == [1, 2])
        #expect(collected.map { Array($0.text.utf8) } == expectedBytes)
        var bounded = try TranscriptValidationState(limits: limits, maxRunBytes: 1)
        let partial = ReceivedRuns()
        await #expect(throws: TranscriptValidationError.limitExceeded) {
            try await bounded.streamSpeechResult(text: text, isFinal: true) { await partial.add($0) }
        }
        #expect(await partial.runs.map { Array($0.text.utf8) } == [Array("e".utf8)])
    }

    actor ReceivedRuns {
        private(set) var runs: [TimedTranscriptRun] = []
        func add(_ run: TimedTranscriptRun) { runs.append(run) }
    }

    @Test func attributedResultWaitsForSinkBeforeCheckingNextRun() async {
        var first = AttributedString("a")
        first.audioTimeRange = CMTimeRange(start: .zero, end: CMTime(seconds: 1, preferredTimescale: 100))
        var second = AttributedString("😀")
        second.audioTimeRange = CMTimeRange(
            start: CMTime(seconds: 1, preferredTimescale: 100),
            end: CMTime(seconds: 2, preferredTimescale: 100))
        let text = first + second
        let entered = Gate()
        let release = Gate()
        let completed = Gate()
        let task = Task {
            do {
                var state = try TranscriptValidationState(limits: validation, maxRunBytes: 1)
                try await state.streamSpeechResult(text: text, isFinal: true) { _ in
                    await entered.open()
                    await release.wait()
                }
                await completed.open()
            } catch {
                await completed.open()
                throw error
            }
        }
        #expect(await waitUntil { await entered.opened() })
        #expect(!(await completed.opened()))
        await release.open()
        await #expect(throws: TranscriptValidationError.limitExceeded) { try await task.value }
    }

    @Test func streamingWaitsForFinalizationAfterResultStreamEnds() async throws {
        let fake = FakeSession(holdFinish: true)
        let received = ReceivedRuns()
        let completed = Gate()
        let task = Task {
            try await SpeechSessionRunner.stream(fake, limits: validation, maxRunBytes: 4) {
                await received.add($0)
            }
            await completed.open()
        }
        #expect(await waitUntil { await fake.finishEntered.opened() })
        #expect(await waitUntil { await fake.collectExited })
        #expect(await received.runs == [TimedTranscriptRun(text: "ok", start: 0, end: 1)])
        #expect(!(await completed.opened()))
        await fake.finishRelease.open()
        try await task.value
        #expect(await completed.opened())
    }

    @Test func streamingFailuresNeverSignalSuccess() async throws {
        for failure in [Failure.start, .finish, .collector] {
            let fake = FakeSession(failure: failure)
            await #expect(throws: (any Error).self) {
                try await SpeechSessionRunner.stream(fake, limits: validation, maxRunBytes: 4) { _ in }
            }
            #expect(await fake.beforeStartCancels + fake.afterStartCancels >= 1)
        }
        let fake = FakeSession(holdFinish: true)
        let entered = Gate()
        let release = Gate()
        let task = Task {
            try await SpeechSessionRunner.stream(fake, limits: validation, maxRunBytes: 4) { _ in
                await entered.open()
                while !(await release.opened()) {
                    try await Task.sleep(for: .milliseconds(10))
                }
                throw Failure.collector
            }
        }
        defer { task.cancel() }
        try #require(await waitUntil { await entered.opened() })
        try #require(await waitUntil { await fake.finishEntered.opened() })
        await release.open()
        await #expect(throws: Failure.collector) { try await task.value }
        #expect(await fake.finishExited)
        #expect(await fake.afterStartCancels >= 1)
    }

    @Test func cancellationWhileSinkSuspendedCancelsAndJoinsSession() async throws {
        let fake = FakeSession(holdFinish: true)
        let entered = Gate()
        let release = Gate()
        let task = Task {
            try await SpeechSessionRunner.stream(fake, limits: validation, maxRunBytes: 4) { _ in
                await entered.open()
                while !(await release.opened()) {
                    try await Task.sleep(for: .milliseconds(10))
                }
            }
        }
        defer { task.cancel() }
        try #require(await waitUntil { await entered.opened() })
        try #require(await waitUntil { await fake.finishEntered.opened() })
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await fake.collectExited)
        #expect(await fake.finishExited)
        #expect(await fake.afterStartCancels >= 1)
    }

    actor CoarseSession: SpeechFileSession {
        let events: [TranscriptEvent]
        let pulls = TimedTranscriptValidatorTests.Pulls()
        let failFinish: Bool
        let failStream: Bool
        private(set) var cancelled = false

        init(_ events: [TranscriptEvent], failFinish: Bool = false, failStream: Bool = false) {
            self.events = events
            self.failFinish = failFinish
            self.failStream = failStream
        }

        func start() async throws {}
        func finish() async throws { if failFinish { throw Failure.finish } }
        func cancel() async { cancelled = true }
        func collect(limits: TranscriptValidationLimits) async throws -> [TimedTranscriptRun] {
            try await TimedTranscriptValidator.collect(
                TimedTranscriptValidatorTests.FakeEvents(events: events), limits: limits)
        }
        func stream(
            limits: TranscriptValidationLimits, maxRunBytes: Int,
            sink: @escaping @Sendable (TimedTranscriptRun) async throws -> Void
        ) async throws {
            try await TimedTranscriptValidator.stream(
                TimedTranscriptValidatorTests.TrackedEvents(events: events, pulls: pulls),
                limits: limits, maxRunBytes: maxRunBytes, sink: sink)
            if failStream { throw Failure.collector }
        }
    }

    @Test func coarseGroupsPreserveBytesChainsAdjacencyGapsAndTrackBounds() async throws {
        let limits = TranscriptValidationLimits(duration: 10, results: 3, events: 30, runs: 20, utf8Bytes: 100)
        let events: [TranscriptEvent] = [
            .result(isFinal: true), .run(text: "e", start: 0, end: 2),
            .run(text: "\u{301}", start: 1, end: 3),
            .result(isFinal: true), .run(text: "😀 ", start: 2.5, end: 4),
            .run(text: "a", start: 4, end: 5), .run(text: " b", start: 6, end: 10), .completed,
        ]
        let received = ReceivedRuns()
        try await SpeechSessionRunner.streamCoarse(CoarseSession(events), limits: limits, maxGroupBytes: 10) {
            await received.add($0)
        }
        let runs = await received.runs
        #expect(runs.map(\.start) == [0, 4, 6])
        #expect(runs.map(\.end) == [4, 5, 10])
        #expect(Array(runs.flatMap { $0.text.utf8 }) == Array("e\u{301}😀 a b".utf8))

        // A new call is a new track: time may restart at zero and must not merge with the last.
        let track = CoarseSession([.result(isFinal: true), .run(text: "z", start: 0, end: 1), .completed])
        try await SpeechSessionRunner.streamCoarse(track, limits: limits, maxGroupBytes: 10) {
            await received.add($0)
        }
        #expect(await received.runs.last == TimedTranscriptRun(text: "z", start: 0, end: 1))
    }

    @Test func coarseGroupCapDoesNotBecomeTotalQuota() async throws {
        let limits = TranscriptValidationLimits(duration: 100, results: 2, events: 200, runs: 100, utf8Bytes: 200)
        var chain: [TranscriptEvent] = [.result(isFinal: true)]
        for i in 0..<20 {
            chain.append(.run(text: "é", start: Double(i) / 2, end: Double(i) / 2 + 1))
        }
        chain.append(.completed)
        let received = ReceivedRuns()
        await #expect(throws: SpeechCoarseGroupError.groupLimitExceeded) {
            try await SpeechSessionRunner.streamCoarse(CoarseSession(chain), limits: limits, maxGroupBytes: 10) {
                await received.add($0)
            }
        }
        #expect(await received.runs.isEmpty)
        var separate: [TranscriptEvent] = [.result(isFinal: true)]
        for i in 0..<20 {
            separate.append(.run(text: "é", start: Double(i), end: Double(i + 1)))
        }
        separate.append(.completed)
        try await SpeechSessionRunner.streamCoarse(CoarseSession(separate), limits: limits, maxGroupBytes: 2) {
            await received.add($0)
        }
        #expect(await received.runs.count == 20)
        await #expect(throws: TranscriptValidationError.limitExceeded) {
            try await SpeechSessionRunner.streamCoarse(
                CoarseSession([.result(isFinal: true), .run(text: "😀", start: 0, end: 1), .completed]),
                limits: limits, maxGroupBytes: 3
            ) { _ in }
        }
    }

    @Test func coarseRejectsInvalidOrderAndTimesAndNeverCompletesOnFailure() async {
        let badRuns: [[TranscriptEvent]] = [
            [.run(text: "b", start: 0, end: 1)],
            [.run(text: "b", start: 0.5, end: 1.5)],
            [.run(text: "b", start: 2, end: 5)],
            [.run(text: "b", start: .nan, end: 3)],
        ]
        for tail in badRuns {
            let fake = CoarseSession([.result(isFinal: true), .run(text: "a", start: 1, end: 2)] + tail + [.completed])
            await #expect(throws: TranscriptValidationError.invalidTimestamp) {
                try await SpeechSessionRunner.streamCoarse(fake, limits: validation, maxGroupBytes: 4) { _ in }
            }
        }
        let fake = CoarseSession(
            [.result(isFinal: true), .run(text: "a", start: 0, end: 1), .completed], failFinish: true)
        let received = ReceivedRuns()
        await #expect(throws: Failure.finish) {
            try await SpeechSessionRunner.streamCoarse(fake, limits: validation, maxGroupBytes: 4) {
                await received.add($0)
            }
        }
        #expect(await received.runs.isEmpty)
        let interrupted = CoarseSession(
            [
                .result(isFinal: true), .run(text: "a", start: 0, end: 1),
                .run(text: "b", start: 1, end: 2), .completed,
            ], failStream: true)
        await #expect(throws: Failure.collector) {
            try await SpeechSessionRunner.streamCoarse(interrupted, limits: validation, maxGroupBytes: 4) {
                await received.add($0)
            }
        }
        // Only provisional output escaped; no successful return permits its publication.
        #expect(await received.runs == [TimedTranscriptRun(text: "a", start: 0, end: 1)])
    }

    @Test func coarseBackpressureSinkFailureAndCancellation() async throws {
        let events: [TranscriptEvent] = [
            .result(isFinal: true), .run(text: "a", start: 0, end: 1),
            .run(text: "b", start: 1, end: 2), .run(text: "c", start: 2, end: 3), .completed,
        ]
        let fake = CoarseSession(events)
        let entered = Gate()
        let release = Gate()
        let task = Task {
            try await SpeechSessionRunner.streamCoarse(fake, limits: validation, maxGroupBytes: 4) { _ in
                await entered.open()
                await release.wait()
            }
        }
        #expect(await waitUntil { await entered.opened() })
        #expect(await fake.pulls.count == 3)
        await release.open()
        try await task.value

        let failing = CoarseSession(events)
        await #expect(throws: Failure.collector) {
            try await SpeechSessionRunner.streamCoarse(failing, limits: validation, maxGroupBytes: 4) { _ in
                throw Failure.collector
            }
        }
        #expect(await failing.cancelled)
        let cancelling = CoarseSession(events)
        let blocked = Gate()
        let cancelled = Task {
            try await SpeechSessionRunner.streamCoarse(cancelling, limits: validation, maxGroupBytes: 4) { _ in
                await blocked.open()
                try await Task.sleep(for: .seconds(30))
            }
        }
        #expect(await waitUntil { await blocked.opened() })
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        #expect(await cancelling.cancelled)
    }

    @Test func finalCoarseSinkCancellationWinsOverSinkError() async {
        let fake = CoarseSession([.result(isFinal: true), .run(text: "a", start: 0, end: 1), .completed])
        let entered = Gate()
        let release = Gate()
        let task = Task {
            try await SpeechSessionRunner.streamCoarse(fake, limits: validation, maxGroupBytes: 4) { _ in
                await entered.open()
                await release.wait()
                throw Failure.collector
            }
        }
        #expect(await waitUntil { await entered.opened() })
        task.cancel()
        await release.open()
        await #expect(throws: CancellationError.self) { try await task.value }
        let failing = CoarseSession([.result(isFinal: true), .run(text: "a", start: 0, end: 1), .completed])
        await #expect(throws: Failure.collector) {
            try await SpeechSessionRunner.streamCoarse(failing, limits: validation, maxGroupBytes: 4) { _ in
                throw Failure.collector
            }
        }
    }

    @Test func finalCoarseSinkReturningAfterCancellationStillThrows() async {
        let fake = CoarseSession([.result(isFinal: true), .run(text: "a", start: 0, end: 1), .completed])
        let entered = Gate()
        let release = Gate()
        let returned = Gate()
        let task = Task {
            try await SpeechSessionRunner.streamCoarse(fake, limits: validation, maxGroupBytes: 4) { _ in
                await entered.open()
                await release.wait()
                await returned.open()
            }
        }
        #expect(await waitUntil { await entered.opened() })
        task.cancel()
        await release.open()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await returned.opened())
    }

    @Test func coarseMergeReachingCapExactlySucceedsAndOneMoreByteFails() async throws {
        let limits = TranscriptValidationLimits(duration: 4, results: 3, events: 10, runs: 3, utf8Bytes: 20)
        let received = ReceivedRuns()
        let exact = CoarseSession([
            .result(isFinal: true), .run(text: "ab", start: 0, end: 2), .run(text: "cd", start: 1, end: 3), .completed,
        ])
        try await SpeechSessionRunner.streamCoarse(exact, limits: limits, maxGroupBytes: 4) { await received.add($0) }
        #expect(await received.runs == [TimedTranscriptRun(text: "abcd", start: 0, end: 3)])

        let over = CoarseSession([
            .result(isFinal: true), .run(text: "ab", start: 0, end: 2), .run(text: "cde", start: 1, end: 3), .completed,
        ])
        await #expect(throws: SpeechCoarseGroupError.groupLimitExceeded) {
            try await SpeechSessionRunner.streamCoarse(over, limits: limits, maxGroupBytes: 4) {
                await received.add($0)
            }
        }
        #expect(await received.runs.count == 1)
    }
}
