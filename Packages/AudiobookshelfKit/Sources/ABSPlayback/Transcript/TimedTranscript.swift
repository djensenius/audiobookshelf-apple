/// An in-memory index of finalized, track-local transcript segments on one playback timeline.
///
/// Source indices refer to the audio track array used to construct the timeline, not server track
/// numbers or indices in the timeline's sorted array. They are not durable file identities. The
/// caller must only reuse this index with the same account, media, audio files and timeline.
///
/// Segments are half-open intervals in seconds. Only the portion of a segment on a playable track
/// is indexed; skipped tracks and portions beyond a track's playback end are omitted. Text is
/// preserved even when its interval is clipped and may include unplayed words. ``Cue/isClipped``
/// reports this. Consumers should omit text whose timing has been clipped or clearly indicate that
/// its timing is partial; do not imply every word was played. No interpolation or alignment
/// accuracy is implied.
///
/// Translation rounds each endpoint inward when the exact sum of the binary floating-point inputs
/// is not representable. It rejects intervals with no positive representable range; it never
/// extends a segment to cover extra audio. Consumers must account for this rounding as well as
/// clipping when presenting text.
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
        /// Whether the segment's track-local end lies beyond the audio that plays: past the track's
        /// duration, or past the track's normalized global playback end
        /// (``PlaybackTimeline/Track/playbackEnd``). That end is where a later track takes over or,
        /// for the last kept track, the track's own end rounded to a Double, which can lie below
        /// the exact sum. The text may then include unplayed words. This is the timeline's
        /// normalization boundary, not extra inward rounding of the cue: a segment ending exactly
        /// at the track's duration is clipped when that rounded boundary lies below its exact end.
        /// False only says the end was not cut at the boundary; inward rounding of an end that
        /// stays below it does not set it. It records historical interval metadata only, not
        /// recording identity, a narration match or authority to highlight or seek.
        public let isClipped: Bool
    }

    public enum IndexError: Error, Equatable {
        case invalidSourceIndex
        case invalidRange
        case overlappingSegments
    }

    public let cues: [Cue]

    /// Rejects invalid or unrepresentable intervals and ambiguous overlapping playable segments
    /// rather than silently choosing a text. Callers must resolve overlaps before indexing.
    public init(segments: [Segment], timeline: PlaybackTimeline) throws {
        let tracks = Dictionary(uniqueKeysWithValues: timeline.tracks.map { ($0.sourceIndex, $0) })
        var playable: [(segment: Segment, track: PlaybackTimeline.Track)] = []
        playable.reserveCapacity(segments.count)
        for segment in segments {
            guard let track = tracks[segment.sourceIndex] else { throw IndexError.invalidSourceIndex }
            guard segment.start.isFinite, segment.end.isFinite, segment.start >= 0, segment.end > segment.start
            else { throw IndexError.invalidRange }
            guard track.isPlayable, segment.start < track.duration else { continue }
            let startSum = Self.exactSum(track.start, segment.start)
            // Compare against the normalized global boundary, not the rounded playbackDuration.
            // An overflowing start is beyond a finite boundary, but must be rejected later if the
            // boundary also overflowed.
            if startSum.value > track.playbackEnd
                || (startSum.value.isFinite && startSum.value == track.playbackEnd && startSum.error >= 0)
            {
                continue
            }
            playable.append((segment, track))
        }
        playable.sort {
            $0.segment.sourceIndex != $1.segment.sourceIndex
                ? $0.segment.sourceIndex < $1.segment.sourceIndex : $0.segment.start < $1.segment.start
        }
        // Check before rounding: rounding inward can turn overlapping local ranges into adjacent cues.
        // Both starts are playable, so an overlap extending past the playback end still overlaps
        // before that end; ranges starting at or beyond it were excluded above.
        for index in playable.indices.dropFirst() {
            let previous = playable[index - 1].segment
            let current = playable[index].segment
            if previous.sourceIndex == current.sourceIndex && current.start < previous.end {
                throw IndexError.overlappingSegments
            }
        }

        var result: [Cue] = []
        result.reserveCapacity(playable.count)
        for (segment, track) in playable {
            let startSum = Self.exactSum(track.start, segment.start)
            guard startSum.value.isFinite else { throw IndexError.invalidRange }
            let start = startSum.error > 0 ? startSum.value.nextUp : startSum.value
            // playbackEnd can itself be the rounded-up source end. Bound in local time first,
            // then round that actual source end inward before applying the normalized boundary.
            let endSum = Self.exactSum(track.start, min(segment.end, track.duration))
            let end: Double
            var isClipped = segment.end > track.duration
            if !endSum.value.isFinite {
                // Both inputs are nonnegative; overflow lies beyond any finite playback end.
                end = track.playbackEnd
                isClipped = true
            } else if endSum.value > track.playbackEnd
                || (endSum.value == track.playbackEnd && endSum.error >= 0)
            {
                end = track.playbackEnd
                // An exact sum equal to the boundary (error 0) is not cut.
                if endSum.value > track.playbackEnd || endSum.error > 0 { isClipped = true }
            } else {
                end = endSum.error < 0 ? endSum.value.nextDown : endSum.value
            }
            guard start.isFinite, end.isFinite, end > start else { throw IndexError.invalidRange }
            result.append(Cue(segment: segment, start: start, end: end, isClipped: isClipped))
        }
        result.sort { $0.start < $1.start }
        for index in result.indices.dropFirst() where result[index].start < result[index - 1].end {
            throw IndexError.overlappingSegments
        }
        self.cues = result
    }

    /// TwoSum: for a finite sum, `value + error` is the exact sum of the two Double inputs.
    private static func exactSum(_ lhs: Double, _ rhs: Double) -> (value: Double, error: Double) {
        let value = lhs + rhs
        guard value.isFinite else { return (value, 0) }
        let virtualRHS = value - lhs
        let error = (lhs - (value - virtualRHS)) + (rhs - virtualRHS)
        return (value, error)
    }

    /// Finds the cue containing a normalized global playback time, without snapping across gaps.
    /// Cues are half-open: at an end shared with the next cue, the next cue is returned.
    /// Returns nil for non-finite times, silence, gaps and ends without an adjacent cue.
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
