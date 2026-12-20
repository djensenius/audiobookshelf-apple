import ABSTestSupport
import Foundation
import Synchronization
import Testing

@testable import ABSAppModel

@Suite(.timeLimit(.minutes(1)))
struct TranscriptProvisionalOutputTests {
    typealias Fixture = TranscriptCandidateCodecTests
    typealias CodecError = TranscriptCandidateCodecError
    enum Failure: Error, Equatable { case sink }

    /// Synchronous release permits defer cleanup even if an expectation or task fails.
    final class Gate: Sendable {
        private struct State {
            var open = false
            var waiters: [CheckedContinuation<Void, Never>] = []
        }
        private let state = Mutex(State())
        var isOpen: Bool { state.withLock { $0.open } }
        func wait() async {
            await withCheckedContinuation { continuation in
                let immediate = state.withLock { state in
                    if state.open { return true }
                    state.waiters.append(continuation)
                    return false
                }
                if immediate { continuation.resume() }
            }
        }
        func open() {
            let waiters = state.withLock { state in
                state.open = true
                let waiters = state.waiters
                state.waiters.removeAll()
                return waiters
            }
            for waiter in waiters { waiter.resume() }
        }
    }

    actor Sink {
        var chunks: [Data] = []
        let holdKind: UInt8?
        let throwsKind: UInt8?
        let entered = Gate()
        let release = Gate()
        init(holdKind: UInt8? = nil, throwsKind: UInt8? = nil) {
            self.holdKind = holdKind
            self.throwsKind = throwsKind
        }
        func accept(_ data: Data) async throws {
            if data.first == throwsKind { throw Failure.sink }
            chunks.append(data)
            if data.first == holdKind {
                entered.open()
                await release.wait()
            }
        }
        func count() -> Int { chunks.count }
    }

    func waitUntil(_ condition: () -> Bool) async -> Bool {
        var budget = WaitBudget(.seconds(5))
        while budget.hasTimeLeft() {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }
    func make(_ sink: Sink, tracks: Int = 1) throws -> TranscriptProvisionalOutput {
        try TranscriptProvisionalOutput(header: Fixture.header(tracks: tracks), limits: Fixture.limits()) {
            try await sink.accept($0)
        }
    }
    func expectPoisoned(_ output: TranscriptProvisionalOutput) async {
        await #expect(throws: CodecError.failed) { try await output.begin() }
        await #expect(throws: CodecError.failed) { try await output.beginTrack(Fixture.track()) }
        await #expect(throws: CodecError.failed) { try await output.append(Fixture.run()) }
        await #expect(throws: CodecError.failed) { try await output.endTrack() }
        await #expect(throws: CodecError.failed) { try await output.finish() }
    }

    @Test func happyPathIsOrderedBoundedAndOnlyFormatComplete() async throws {
        let sink = Sink()
        let output = try make(sink)
        try await output.begin()
        try await output.beginTrack(Fixture.track())
        try await output.append(Fixture.run("e\u{301}👩‍🚀\u{0}\u{feff}", -0.0, 2))
        try await output.append(Fixture.run("", 2, 3))
        try await output.endTrack()
        let summary = try await output.finish()
        let chunks = await sink.chunks
        #expect(chunks.map { $0.first! } == [65, 2, 3, 3, 4, 5])
        let maximum = try Fixture.limits().maxChunkBytes
        #expect(chunks.allSatisfy { $0.count <= maximum })
        let (records, decoded) = try Fixture.decode(chunks.reduce(into: Data()) { $0.append($1) })
        #expect(summary == decoded)
        #expect(summary.totalSegments == 2)
        #expect(records.count == 6)
    }

    @Test(arguments: [false, true])
    func suspendedSinkRejectsOverlapAndCannotReturnSuccessAfterPoison(duringEnd: Bool) async throws {
        let sink = Sink(holdKind: duringEnd ? 5 : 2)
        let output = try make(sink)
        let release = sink.release
        let entered = sink.entered
        defer { release.open() }
        try await output.begin()
        if duringEnd { try await output.beginTrack(Fixture.track()); try await output.endTrack() }
        let first = Task {
            if duringEnd { _ = try await output.finish() } else { try await output.beginTrack(Fixture.track()) }
        }
        defer { first.cancel() }
        #expect(await waitUntil { entered.isOpen })
        let count = await sink.count()
        await #expect(throws: CodecError.failed) { try await output.append(Fixture.run()) }
        release.open()
        await #expect(throws: CodecError.failed) { try await first.value }
        await expectPoisoned(output)
        #expect(await sink.count() == count)
        #expect(await sink.chunks.map { $0.first! } == (duringEnd ? [65, 2, 4, 5] : [65, 2]))
    }

    @Test func sinkFailurePoisonsWithoutSendingEnd() async throws {
        let sink = Sink(throwsKind: 3)
        let output = try make(sink)
        try await output.begin(); try await output.beginTrack(Fixture.track())
        await #expect(throws: Failure.sink) { try await output.append(Fixture.run()) }
        await expectPoisoned(output)
        #expect(await sink.chunks.map { $0.first! } == [65, 2])
    }

    @Test func failedFinalWriteCannotReturnFormatCompleteSummary() async throws {
        let sink = Sink(throwsKind: 5)
        let output = try make(sink)
        try await output.begin(); try await output.beginTrack(Fixture.track()); try await output.endTrack()
        await #expect(throws: Failure.sink) { try await output.finish() }
        await expectPoisoned(output)
        #expect(await sink.chunks.map { $0.first! } == [65, 2, 4])
    }

    @Test(arguments: [false, true])
    func cancellationBeforeOrDuringSinkPoisonsWithoutEnd(duringSink: Bool) async throws {
        let sink = Sink(holdKind: duringSink ? 3 : nil)
        let output = try make(sink)
        let release = sink.release
        let entered = sink.entered
        defer { release.open() }
        if duringSink { try await output.begin(); try await output.beginTrack(Fixture.track()) }
        let beforeCall = Gate()
        defer { beforeCall.open() }
        let task = Task {
            if !duringSink { await beforeCall.wait() }
            if duringSink { try await output.append(Fixture.run()) } else { try await output.begin() }
        }
        defer { task.cancel() }
        if duringSink { #expect(await waitUntil { entered.isOpen }) }
        task.cancel()
        beforeCall.open()
        release.open()
        await #expect(throws: CancellationError.self) { try await task.value }
        await expectPoisoned(output)
        #expect(await sink.chunks.map { $0.first! }.contains(5) == false)
        #expect(await sink.count() == (duringSink ? 3 : 0))
    }

    @Test func invalidRunEarlyFinishAndAfterFinishSendNoBytesForInvalidCall() async throws {
        for mode in 0..<3 {
            let sink = Sink()
            let output = try make(sink)
            try await output.begin()
            if mode != 1 { try await output.beginTrack(Fixture.track()) }
            if mode == 2 { try await output.endTrack(); _ = try await output.finish() }
            let before = await sink.count()
            switch mode {
            case 0:
                await #expect(throws: CodecError.invalidTime) { try await output.append(Fixture.run("x", .nan, 1)) }
            case 1:
                await #expect(throws: CodecError.unexpectedFrame) { try await output.finish() }
            default:
                await #expect(throws: CodecError.failed) { try await output.begin() }
            }
            await expectPoisoned(output)
            #expect(await sink.count() == before)
        }
    }

    @Test func handoffDecodesBeforeAcknowledgementAndFinishesAfterOutput() async throws {
        let limits = try Fixture.limits()
        let handoff = try TranscriptChunkHandoff(maximumBytes: limits.maxChunkBytes)
        defer { handoff.fail(CancellationError()) }
        let output = try TranscriptProvisionalOutput(header: Fixture.header(), limits: limits) {
            try await handoff.send($0)
        }
        let consumer = Task {
            try await withTaskCancellationHandler {
                do {
                    var decoder = TranscriptCandidateDecoder(limits: limits)
                    var records: [TranscriptCandidateRecord] = []
                    while let delivery = try await handoff.receive() {
                        try Task.checkCancellation()
                        try decoder.consume(delivery.data) { records.append($0) }
                        try handoff.acknowledge(delivery)
                    }
                    return (records, try decoder.finish())
                } catch { handoff.fail(error); throw error }
            } onCancel: {
                handoff.fail(CancellationError())
            }
        }
        defer { consumer.cancel() }
        do {
            try await output.begin(); try await output.beginTrack(Fixture.track())
            try await output.append(Fixture.run("sample")); try await output.endTrack()
            let summary = try await output.finish()
            try handoff.finish()
            let (records, actual) = try await consumer.value
            #expect(actual == summary)
            #expect(records.count == 5)
            #expect(actual.totalSegments == 1)
        } catch { handoff.fail(error); _ = try? await consumer.value; throw error }
    }

    @Test func handoffProducerRemainsSuspendedUntilDecodedDeliveryIsAcknowledged() async throws {
        let handoff = try TranscriptChunkHandoff(maximumBytes: Fixture.limits().maxChunkBytes)
        defer { handoff.fail(CancellationError()) }
        let returned = Gate()
        let output = try TranscriptProvisionalOutput(header: Fixture.header(), limits: Fixture.limits()) {
            try await handoff.send($0)
        }
        let producer = Task {
            do { try await output.begin(); returned.open() } catch { handoff.fail(error); throw error }
        }
        defer { producer.cancel() }
        let delivery = try #require(try await handoff.receive())
        var decoder = TranscriptCandidateDecoder(limits: try Fixture.limits())
        try decoder.consume(delivery.data) { _ in }
        #expect(!returned.isOpen)
        try handoff.acknowledge(delivery)
        try await producer.value
        #expect(returned.isOpen)
        handoff.fail(CancellationError())
    }

    @Test func actualCoarseRunnerWithValidatedFakeSessionAcceptsOverlapEmptyAndZeroTracks() async throws {
        let sink = Sink()
        let output = try make(sink, tracks: 3)
        let validation = TranscriptValidationLimits(duration: 10, results: 2, events: 20, runs: 8, utf8Bytes: 64)
        let inputs: [[TranscriptEvent]] = [
            [
                .result(isFinal: true), .run(text: "a", start: 0, end: 2), .run(text: "b", start: 1, end: 3),
                .run(text: "", start: 3, end: 4), .completed,
            ],
            [.result(isFinal: true), .completed], [.completed],
        ]
        try await output.begin()
        for (index, events) in inputs.enumerated() {
            try await output.beginTrack(Fixture.track(index))
            let session = SpeechFileTranscriberTests.CoarseSession(events)
            try await SpeechSessionRunner.streamCoarse(session, limits: validation, maxGroupBytes: 64) {
                try await output.append($0)
            }
            try await output.endTrack()
        }
        let summary = try await output.finish()
        let chunks = await sink.chunks
        let (records, decoded) = try Fixture.decode(chunks.reduce(into: Data()) { $0.append($1) })
        #expect(summary == decoded)
        let segments = records.compactMap { record -> TimedTranscriptRun? in
            if case .segment(let value) = record { return .init(text: value.text, start: value.start, end: value.end) };
            return nil
        }
        #expect(segments == [Fixture.run("ab", 0, 3), Fixture.run("", 3, 4)])
        let counts = records.compactMap { record -> UInt64? in
            if case .trackEnd(_, let count, _) = record { return count }; return nil
        }
        #expect(counts == [2, 0, 0])
    }
}
