import CoreMedia
import Foundation

/// One timed piece of final transcript text, in seconds relative to the audio input.
public struct TimedTranscriptRun: Sendable, Equatable {
    public let text: String
    public let start: Double
    public let end: Double

    public init(text: String, start: Double, end: Double) {
        self.text = text
        self.start = start
        self.end = end
    }
}

/// An incremental, model-independent description of a transcription attempt.
///
/// Each result starts with `result`, followed by zero or more `run` events. The producer must
/// emit `completed` only after input processing and finalization have both succeeded, and then
/// end the sequence. A sequence ending without it is not a successful transcription.
public enum TranscriptEvent: Sendable {
    case result(isFinal: Bool)
    case run(text: String, start: Double?, end: Double?)
    case completed
}

/// Per-attempt bounds supplied by the caller, not app-wide product limits. `duration` bounds
/// output timestamps, not input work. `results` counts volatile and final results; `events`
/// counts every event, including the completion marker.
public struct TranscriptValidationLimits: Sendable {
    public let duration: Double
    public let results: Int
    public let events: Int
    public let runs: Int
    public let utf8Bytes: Int

    public init(duration: Double, results: Int, events: Int, runs: Int, utf8Bytes: Int) {
        self.duration = duration
        self.results = results
        self.events = events
        self.runs = runs
        self.utf8Bytes = utf8Bytes
    }
}

public enum TranscriptValidationError: Error, Sendable, Equatable {
    case invalidLimits
    case limitExceeded
    case invalidSequence
    case invalidTimestamp
}

/// Validates events without publishing partial output. This does not start Speech, read audio,
/// prepare assets, or enforce bounds on a producer's own buffering. The producer must emit
/// events incrementally and stop its work when iteration fails or is cancelled. It must also
/// make a suspended iterator respond to cancellation. Final runs with absent, invalid or
/// backwards times fail the attempt; overlapping runs are accepted if both endpoints are
/// nondecreasing. Volatile runs are ignored.
///
/// A future caller must independently own an immutable source throughout analysis and arrange
/// session-safe publication; neither is established by this validator.
public enum TimedTranscriptValidator {
    public static func collect<Events: AsyncSequence>(
        _ events: Events, limits: TranscriptValidationLimits
    ) async throws -> [TimedTranscriptRun] where Events.Element == TranscriptEvent {
        var accumulator = try TranscriptAccumulator(limits: limits)
        try Task.checkCancellation()
        for try await event in events {
            try Task.checkCancellation()
            try accumulator.consume(event)
        }
        try Task.checkCancellation()
        return try accumulator.finish()
    }

    /// Runs are provisional: the caller must write only to a private transaction and discard
    /// it on every error or cancellation. Commit only after this method returns successfully,
    /// not on a completion event. The sink is awaited before pulling another event.
    /// Cancellation is cooperative; a caller must not block logout or playback waiting for an
    /// uncooperative sink or producer to return.
    static func stream<Events: AsyncSequence>(
        _ events: Events, limits: TranscriptValidationLimits, maxRunBytes: Int,
        sink: @Sendable (TimedTranscriptRun) async throws -> Void
    ) async throws where Events.Element == TranscriptEvent {
        var state = try TranscriptValidationState(limits: limits, maxRunBytes: maxRunBytes)
        try Task.checkCancellation()
        for try await event in events {
            try Task.checkCancellation()
            if let run = try state.consume(event) {
                try await sink(run)
                try Task.checkCancellation()
            }
        }
        try Task.checkCancellation()
        try state.finish()
    }
}

/// Private to one collection attempt. Its partial contents never leave this value.
struct TranscriptAccumulator {
    private var state: TranscriptValidationState
    private var runs: [TimedTranscriptRun] = []

    var remainingTextBytes: Int { state.remainingTextBytes }

    init(limits: TranscriptValidationLimits) throws {
        state = try TranscriptValidationState(limits: limits, maxRunBytes: limits.utf8Bytes)
    }

    func checkNextRunCapacity() throws {
        try state.checkNextRunCapacity()
    }

    mutating func consume(_ event: TranscriptEvent) throws {
        if let run = try state.consume(event) { runs.append(run) }
    }

    mutating func consumeSpeechRun(_ text: String, range: CMTimeRange?, audioEnd: CMTime?) throws {
        if let run = try state.consumeSpeechRun(text, range: range, audioEnd: audioEnd) { runs.append(run) }
    }

    func finish() throws -> [TimedTranscriptRun] {
        try state.finish()
        return runs
    }
}

/// Constant-size validation state; no final text is retained between sink calls.
struct TranscriptValidationState {
    let limits: TranscriptValidationLimits
    let maxRunBytes: Int
    private var resultCount = 0
    private var eventCount = 0
    private var byteCount = 0
    private var runCount = 0
    private var previousStart: Double?
    private var previousEnd: Double?
    private var previousSpeechRange: CMTimeRange?
    private var finalResult: Bool?
    private var completed = false

    var remainingTextBytes: Int { limits.utf8Bytes - byteCount }
    var nextRunTextBytes: Int { min(maxRunBytes, remainingTextBytes) }

    init(limits: TranscriptValidationLimits, maxRunBytes: Int) throws {
        guard limits.duration.isFinite, limits.duration > 0, limits.results > 0, limits.events > 0,
            limits.runs > 0, limits.utf8Bytes > 0, maxRunBytes > 0
        else { throw TranscriptValidationError.invalidLimits }
        self.limits = limits
        self.maxRunBytes = maxRunBytes
    }

    func checkNextRunCapacity() throws {
        guard eventCount < limits.events, runCount < limits.runs else {
            throw TranscriptValidationError.limitExceeded
        }
    }

    @discardableResult
    mutating func consume(_ event: TranscriptEvent) throws -> TimedTranscriptRun? {
        guard eventCount < limits.events else { throw TranscriptValidationError.limitExceeded }
        eventCount += 1
        guard !completed else { throw TranscriptValidationError.invalidSequence }

        switch event {
        case .result(let isFinal):
            guard resultCount < limits.results else { throw TranscriptValidationError.limitExceeded }
            resultCount += 1
            finalResult = isFinal
        case .run(let text, let start, let end):
            guard let finalResult else { throw TranscriptValidationError.invalidSequence }
            guard finalResult else { return nil }
            guard let start, let end, start.isFinite, end.isFinite,
                start >= 0, start < end, start < limits.duration,
                end <= limits.duration
            else { throw TranscriptValidationError.invalidTimestamp }
            if let previousStart, let previousEnd {
                guard start >= previousStart, end >= previousEnd else {
                    throw TranscriptValidationError.invalidTimestamp
                }
            }
            guard runCount < limits.runs else { throw TranscriptValidationError.limitExceeded }
            let bytes = text.utf8.count
            guard bytes <= nextRunTextBytes else { throw TranscriptValidationError.limitExceeded }
            byteCount += bytes
            runCount += 1
            previousStart = start
            previousEnd = end
            return TimedTranscriptRun(text: text, start: start, end: min(end, limits.duration))
        case .completed:
            completed = true
        }
        return nil
    }

    mutating func consumeSpeechRun(
        _ text: String, range: CMTimeRange?, audioEnd: CMTime?
    ) throws -> TimedTranscriptRun? {
        guard let range else {
            return try consume(.run(text: text, start: nil, end: nil))
        }
        let end = range.end
        // A rounded operand or derived endpoint cannot prove exact ordering; fail closed.
        // `end` is start + duration, so rounding in either operand marks it as rounded too.
        guard end.isNumeric, end.epoch == 0, !end.hasBeenRounded else {
            throw TranscriptValidationError.invalidTimestamp
        }
        if let previousSpeechRange {
            guard CMTimeCompare(range.start, previousSpeechRange.start) >= 0,
                CMTimeCompare(end, previousSpeechRange.end) >= 0
            else { throw TranscriptValidationError.invalidTimestamp }
        }
        var validatedEnd = end.seconds
        if let audioEnd {
            guard audioEnd.isNumeric, audioEnd.epoch == 0, !audioEnd.hasBeenRounded,
                audioEnd.seconds == limits.duration, CMTimeCompare(range.start, audioEnd) < 0
            else { throw TranscriptValidationError.invalidTimestamp }
            if CMTimeCompare(end, audioEnd) > 0 {
                // Fixed tiny ceiling informed by observation, not a promise of Speech's grid.
                let maximum = CMTimeAdd(audioEnd, CMTime(value: 1, timescale: 32_000))
                guard maximum.isNumeric, maximum.epoch == 0, !maximum.hasBeenRounded,
                    CMTimeCompare(end, maximum) <= 0
                else { throw TranscriptValidationError.invalidTimestamp }
                validatedEnd = limits.duration
            }
        }
        let run = try consume(.run(text: text, start: range.start.seconds, end: validatedEnd))
        if run != nil { previousSpeechRange = range }
        return run
    }

    func finish() throws {
        guard completed else { throw TranscriptValidationError.invalidSequence }
    }
}
