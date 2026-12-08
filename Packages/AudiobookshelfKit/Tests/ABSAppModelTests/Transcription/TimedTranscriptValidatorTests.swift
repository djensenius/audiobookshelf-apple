import Foundation
import Testing

@testable import ABSAppModel

@Suite struct TimedTranscriptValidatorTests {
    enum FakeError: Error, Equatable {
        case unavailable
        case failed
    }

    /// Pull-based fake: no Speech framework, audio, assets, permissions or network.
    struct FakeEvents: AsyncSequence {
        typealias Element = TranscriptEvent

        let events: [TranscriptEvent]
        var failure: FakeError?
        var cancelAt: Int?

        func makeAsyncIterator() -> Iterator {
            Iterator(events: events, failure: failure, cancelAt: cancelAt)
        }

        struct Iterator: AsyncIteratorProtocol {
            let events: [TranscriptEvent]
            let failure: FakeError?
            let cancelAt: Int?
            var index = 0

            mutating func next() async throws -> TranscriptEvent? {
                if index == cancelAt {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
                guard index < events.count else {
                    if let failure { throw failure }
                    return nil
                }
                defer { index += 1 }
                return events[index]
            }
        }
    }

    let limits = TranscriptValidationLimits(duration: 4, results: 3, events: 10, runs: 3, utf8Bytes: 10)

    @Test func successPreservesFinalRunOrderAndText() async throws {
        let events: [TranscriptEvent] = [
            .result(isFinal: false), .run(text: "draft", start: nil, end: nil),
            .result(isFinal: true), .run(text: "A", start: 0, end: 1),
            .run(text: " é", start: 1, end: 2), .result(isFinal: true),
            .run(text: "!", start: 2, end: 4), .completed,
        ]
        let output = try await TimedTranscriptValidator.collect(FakeEvents(events: events), limits: limits)
        #expect(
            output == [
                TimedTranscriptRun(text: "A", start: 0, end: 1),
                TimedTranscriptRun(text: " é", start: 1, end: 2),
                TimedTranscriptRun(text: "!", start: 2, end: 4),
            ])
    }

    @Test(arguments: [
        (Double?.none, Double?.some(1)), (.some(0), .none), (.some(.nan), .some(1)),
        (.some(0), .some(.infinity)), (.some(-1), .some(1)), (.some(1), .some(1)),
        (.some(2), .some(1)), (.some(0), .some(4.01)),
    ])
    func invalidOrMissingTimesFail(start: Double?, end: Double?) async {
        let events: [TranscriptEvent] = [
            .result(isFinal: true), .run(text: "x", start: start, end: end), .completed,
        ]
        await #expect(throws: TranscriptValidationError.invalidTimestamp) {
            try await TimedTranscriptValidator.collect(FakeEvents(events: events), limits: limits)
        }
    }

    @Test func backwardsTimesFailRatherThanReorder() async {
        let events: [TranscriptEvent] = [
            .result(isFinal: true), .run(text: "a", start: 1, end: 2),
            .run(text: "b", start: 0, end: 3), .completed,
        ]
        await #expect(throws: TranscriptValidationError.invalidTimestamp) {
            try await TimedTranscriptValidator.collect(FakeEvents(events: events), limits: limits)
        }
    }

    @Test func genericEventsRemainStrictWithoutSpeechTimeResolution() async {
        let events: [TranscriptEvent] = [
            .result(isFinal: true), .run(text: "x", start: 0, end: 4 + 0.00001), .completed,
        ]
        await #expect(throws: TranscriptValidationError.invalidTimestamp) {
            try await TimedTranscriptValidator.collect(FakeEvents(events: events), limits: limits)
        }
    }

    @Test func rejectsInvalidLimits() async {
        let bad = TranscriptValidationLimits(duration: .infinity, results: 1, events: 1, runs: 1, utf8Bytes: 1)
        await #expect(throws: TranscriptValidationError.invalidLimits) {
            try await TimedTranscriptValidator.collect(FakeEvents(events: [.completed]), limits: bad)
        }
    }

    @Test func boundsResultsEventsRunsAndUTF8Bytes() async {
        let cases: [([TranscriptEvent], TranscriptValidationLimits)] = [
            (
                [.result(isFinal: false), .result(isFinal: true), .completed],
                TranscriptValidationLimits(duration: 4, results: 1, events: 10, runs: 3, utf8Bytes: 10)
            ),
            (
                [.result(isFinal: false), .run(text: "x", start: nil, end: nil), .completed],
                TranscriptValidationLimits(duration: 4, results: 3, events: 2, runs: 3, utf8Bytes: 10)
            ),
            (
                [
                    .result(isFinal: true), .run(text: "a", start: 0, end: 1),
                    .run(text: "b", start: 1, end: 2), .completed,
                ],
                TranscriptValidationLimits(duration: 4, results: 3, events: 10, runs: 1, utf8Bytes: 10)
            ),
            (
                [.result(isFinal: true), .run(text: "é", start: 0, end: 1), .completed],
                TranscriptValidationLimits(duration: 4, results: 3, events: 10, runs: 3, utf8Bytes: 1)
            ),
        ]
        for (events, limits) in cases {
            await #expect(throws: TranscriptValidationError.limitExceeded) {
                try await TimedTranscriptValidator.collect(FakeEvents(events: events), limits: limits)
            }
        }
    }

    @Test func incompleteOrMalformedStreamsNeverReturnPartialOutput() async {
        let cases: [[TranscriptEvent]] = [
            [.run(text: "x", start: 0, end: 1), .completed],
            [.result(isFinal: true), .run(text: "x", start: 0, end: 1)],
            [.completed, .result(isFinal: true)],
            [.completed, .completed],
        ]
        for events in cases {
            await #expect(throws: TranscriptValidationError.invalidSequence) {
                try await TimedTranscriptValidator.collect(FakeEvents(events: events), limits: limits)
            }
        }
    }

    @Test func producerFailuresNeverReturnPartialOutput() async {
        for failure in [FakeError.unavailable, .failed] {
            let events: [TranscriptEvent] = [.result(isFinal: true), .run(text: "x", start: 0, end: 1)]
            await #expect(throws: failure) {
                try await TimedTranscriptValidator.collect(FakeEvents(events: events, failure: failure), limits: limits)
            }
        }
        // Even a producer that fails after its completion marker cannot return output.
        await #expect(throws: FakeError.failed) {
            try await TimedTranscriptValidator.collect(
                FakeEvents(events: [.completed], failure: .failed), limits: limits)
        }
    }

    @Test func cancellationAfterPartialInputDoesNotReturnOutput() async {
        let events: [TranscriptEvent] = [
            .result(isFinal: true), .run(text: "x", start: 0, end: 1), .completed,
        ]
        let task = Task {
            try await TimedTranscriptValidator.collect(FakeEvents(events: events, cancelAt: 2), limits: limits)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    actor Pulls {
        private(set) var count = 0
        func next() { count += 1 }
    }

    struct TrackedEvents: AsyncSequence {
        typealias Element = TranscriptEvent
        let events: [TranscriptEvent]
        let pulls: Pulls

        func makeAsyncIterator() -> Iterator { Iterator(events: events, pulls: pulls) }

        struct Iterator: AsyncIteratorProtocol {
            let events: [TranscriptEvent]
            let pulls: Pulls
            var index = 0

            mutating func next() async -> TranscriptEvent? {
                await pulls.next()
                guard index < events.count else { return nil }
                defer { index += 1 }
                return events[index]
            }
        }
    }

    @Test func sinkBackpressurePreservesOrderAndOverlappingTimes() async throws {
        let pulls = Pulls()
        let entered = SpeechFileTranscriberTests.Gate()
        let release = SpeechFileTranscriberTests.Gate()
        let received = SpeechFileTranscriberTests.ReceivedRuns()
        let events: [TranscriptEvent] = [
            .result(isFinal: false), .run(text: "draft", start: nil, end: nil),
            .result(isFinal: true), .run(text: "é", start: 0, end: 2),
            .run(text: "b", start: 1, end: 3), .completed,
        ]
        let task = Task {
            try await TimedTranscriptValidator.stream(
                TrackedEvents(events: events, pulls: pulls), limits: limits, maxRunBytes: 2
            ) { run in
                await received.add(run)
                if run.text == "é" {
                    await entered.open()
                    await release.wait()
                }
            }
        }
        let helper = SpeechFileTranscriberTests()
        #expect(await helper.waitUntil { await entered.opened() })
        #expect(await pulls.count == 4)
        #expect(await received.runs == [TimedTranscriptRun(text: "é", start: 0, end: 2)])
        await release.open()
        try await task.value
        #expect(
            await received.runs == [
                TimedTranscriptRun(text: "é", start: 0, end: 2),
                TimedTranscriptRun(text: "b", start: 1, end: 3),
            ])
        #expect(await pulls.count == 7)
    }

    @Test func streamingLimitsAndFailuresLeaveOnlyProvisionalRuns() async {
        let received = SpeechFileTranscriberTests.ReceivedRuns()
        let events: [TranscriptEvent] = [
            .result(isFinal: true), .run(text: "é", start: 0, end: 1),
            .run(text: "😀", start: 1, end: 2), .completed,
        ]
        await #expect(throws: TranscriptValidationError.invalidLimits) {
            try await TimedTranscriptValidator.stream(FakeEvents(events: events), limits: limits, maxRunBytes: 0) { _ in
            }
        }
        await #expect(throws: TranscriptValidationError.limitExceeded) {
            try await TimedTranscriptValidator.stream(FakeEvents(events: events), limits: limits, maxRunBytes: 3) {
                await received.add($0)
            }
        }
        #expect(await received.runs == [TimedTranscriptRun(text: "é", start: 0, end: 1)])
        let cumulative = TranscriptValidationLimits(duration: 4, results: 3, events: 10, runs: 3, utf8Bytes: 5)
        await #expect(throws: TranscriptValidationError.limitExceeded) {
            try await TimedTranscriptValidator.stream(FakeEvents(events: events), limits: cumulative, maxRunBytes: 4) {
                _ in
            }
        }
        await #expect(throws: FakeError.failed) {
            try await TimedTranscriptValidator.stream(
                FakeEvents(events: events, failure: .failed), limits: limits, maxRunBytes: 4
            ) { _ in }
        }
        await #expect(throws: FakeError.unavailable) {
            try await TimedTranscriptValidator.stream(FakeEvents(events: events), limits: limits, maxRunBytes: 4) {
                _ in throw FakeError.unavailable
            }
        }
    }
}
