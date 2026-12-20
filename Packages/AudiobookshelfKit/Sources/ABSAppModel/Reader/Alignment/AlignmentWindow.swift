import ABSPlayback

/// One bounded historical proposal, not a recording identity or current playback binding.
/// Only the real transcript adapter constructs this value; no caller-supplied timing-validity flag exists.
struct AlignmentWindow: Sendable {
    static let maxCues = 2_048
    static let maxCueUnits = 4_096
    static let maxTextUnits = 32_768

    struct Cue: Sendable {
        /// Index in the original transcript's globally ordered cues, not in this window.
        let cueIndex: Int
        /// Original audio-track-array index, never the sorted timeline track index.
        let sourceIndex: Int
        let start: Double
        let end: Double
        let text: String
        let utf16Count: Int
    }

    let cues: [Cue]
    let utf16Count: Int

    /// Checks indices and count before accessing or copying cues. Never converts a whole book implicitly.
    init(transcript: TimedTranscript, cueIndices: Range<Int>) throws(ExactAlignmentRejection) {
        guard cueIndices.lowerBound >= 0, cueIndices.upperBound <= transcript.cues.count else {
            throw .invalidWindow
        }
        guard cueIndices.count <= Self.maxCues else { throw .limitExceeded }
        var total = 0
        var previousEnd: Double?
        // Validate the entire requested window before retaining any text proposal.
        for index in cueIndices {
            let cue = transcript.cues[index]
            guard !cue.isClipped else { throw .clippedTiming }
            guard cue.start.isFinite, cue.end.isFinite, cue.start >= 0, cue.end > cue.start,
                previousEnd.map({ cue.start >= $0 }) ?? true
            else { throw .invalidTiming }
            guard
                let units = Self.boundedCount(cue.segment.text, limit: min(Self.maxCueUnits, Self.maxTextUnits - total))
            else { throw .limitExceeded }
            total += units
            previousEnd = cue.end
        }
        var result: [Cue] = []
        result.reserveCapacity(cueIndices.count)
        for index in cueIndices {
            let cue = transcript.cues[index]
            // Already bounded above; this second count never visits oversized input.
            result.append(
                Cue(
                    cueIndex: index, sourceIndex: cue.segment.sourceIndex, start: cue.start, end: cue.end,
                    text: cue.segment.text, utf16Count: cue.segment.text.utf16.count))
        }
        self.cues = result
        self.utf16Count = total
    }

    private static func boundedCount(_ text: String, limit: Int) -> Int? {
        guard limit >= 0 else { return nil }
        // UTF-8 is at most three bytes per UTF-16 unit. Both scans stop at their cap + 1.
        var bytes = 0
        for _ in text.utf8 {
            bytes += 1
            if bytes > limit * 3 { return nil }
        }
        var units = 0
        for _ in text.utf16 {
            units += 1
            if units > limit { return nil }
        }
        return units
    }
}
