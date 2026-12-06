/// An in-memory index of finalized, track-local transcript segments on one playback timeline.
///
/// Source indices refer to the audio track array used to construct the timeline, not server track
/// numbers or indices in the timeline's sorted array. They are not durable file identities. The
/// caller must only reuse this index with the same account, media, audio files and timeline.
///
/// Segments are half-open intervals in seconds. Only the portion of a segment on a playable track
/// is indexed; skipped tracks and portions beyond a track's playback end are omitted. Text is
/// preserved even when its interval is clipped. No interpolation or alignment accuracy is implied.
public struct TimedTranscript: Sendable {
    public struct Segment: Sendable, Equatable {
        public let sourceIndex: Int
        public let start: Double
        public let end: Double
        public let text: String

        public init(sourceIndex: Int, start: Double, end: Double, text: String) {
            self.sourceIndex = sourceIndex
            self.start = start
            self.end = end
            self.text = text
        }
    }

    public struct Cue: Sendable, Equatable {
        /// The original segment, including its unmodified track-local interval.
        public let segment: Segment
        /// Playable, normalized global interval, suitable for highlighting and seeking.
        public let start: Double
        public let end: Double
    }

    public enum IndexError: Error, Equatable {
        case invalidSourceIndex
        case invalidRange
        case overlappingSegments
    }

    public let cues: [Cue]

    /// Rejects invalid intervals and ambiguous overlapping playable segments rather than silently
    /// choosing a text. Callers must resolve overlapping recognition results before indexing.
    public init(segments: [Segment], timeline: PlaybackTimeline) throws {
        let tracks = Dictionary(uniqueKeysWithValues: timeline.tracks.map { ($0.sourceIndex, $0) })
        var result: [Cue] = []
        result.reserveCapacity(segments.count)
        for segment in segments {
            guard let track = tracks[segment.sourceIndex] else { throw IndexError.invalidSourceIndex }
            guard segment.start.isFinite, segment.end.isFinite, segment.start >= 0, segment.end > segment.start
            else { throw IndexError.invalidRange }
            guard track.isPlayable, segment.start < track.playbackDuration else { continue }
            let start = track.start + segment.start
            let end = track.start + min(segment.end, track.playbackDuration)
            guard start.isFinite, end.isFinite, end > start else { throw IndexError.invalidRange }
            result.append(Cue(segment: segment, start: start, end: end))
        }
        result.sort { $0.start < $1.start }
        for index in result.indices.dropFirst() where result[index].start < result[index - 1].end {
            throw IndexError.overlappingSegments
        }
        self.cues = result
    }

    /// Finds the cue containing a normalized global playback time, without snapping across gaps.
    /// Returns nil for non-finite times, silence, gaps and the exact end of a cue.
    public func cue(at time: Double) -> Cue? {
        guard time.isFinite else { return nil }
        var lower = 0
        var upper = cues.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if cues[middle].start <= time {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        guard lower > 0 else { return nil }
        let cue = cues[lower - 1]
        return time < cue.end ? cue : nil
    }
}
