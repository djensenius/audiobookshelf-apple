import ABSCore
import ABSPlayback
import Testing

@Suite struct TimedTranscriptTests {
    typealias Segment = TimedTranscript.Segment

    @Test func mapsSourceIndicesAfterTrackSortingAndDoesNotSnapAcrossGaps() throws {
        let timeline = PlaybackTimeline(
            tracks: [
                AudioTrack(startOffset: 110, duration: 90),
                AudioTrack(startOffset: 5, duration: 95),
            ], chapters: [])
        let first = Segment(sourceIndex: 1, start: 10, end: 15, text: "first")
        let second = Segment(sourceIndex: 0, start: 0, end: 3, text: "second")
        let transcript = try TimedTranscript(segments: [second, first], timeline: timeline)

        #expect(transcript.cues.map(\.segment) == [first, second])
        #expect(transcript.cues.map(\.start) == [15, 110])
        #expect(transcript.cues.map(\.end) == [20, 113])
        #expect(transcript.cue(at: 15)?.segment == first)
        #expect(transcript.cue(at: 19.999)?.segment == first)
        #expect(transcript.cue(at: 20) == nil)
        #expect(transcript.cue(at: 105) == nil)
        #expect(transcript.cue(at: 110)?.segment == second)
        #expect(transcript.cue(at: 113) == nil)
        #expect(transcript.cue(at: .nan) == nil)
        #expect(transcript.cue(at: .infinity) == nil)
        #expect(transcript.cue(at: -.infinity) == nil)
    }

    @Test func clipsAtPlaybackEndAndOmitsSkippedTracks() throws {
        let timeline = PlaybackTimeline(
            tracks: [
                AudioTrack(startOffset: 0, duration: 100),
                AudioTrack(startOffset: 95, duration: 105),
                AudioTrack(startOffset: 100, duration: 20),
                AudioTrack(startOffset: 500, duration: 0),
            ], chapters: [])
        let clipped = Segment(sourceIndex: 0, start: 94, end: 98, text: "clipped")
        let next = Segment(sourceIndex: 1, start: 0, end: 3, text: "next")
        let transcript = try TimedTranscript(
            segments: [
                clipped, next, Segment(sourceIndex: 0, start: 95, end: 99, text: "not played"),
                Segment(sourceIndex: 2, start: 0, end: 1, text: "contained"),
                Segment(sourceIndex: 3, start: 0, end: 1, text: "empty"),
            ], timeline: timeline)

        #expect(transcript.cues.map(\.segment) == [clipped, next])
        #expect(transcript.cues.map(\.start) == [94, 95])
        #expect(transcript.cues.map(\.end) == [95, 98])
        #expect(transcript.cue(at: 94.5)?.segment == clipped)
        #expect(transcript.cue(at: 95)?.segment == next)
    }

    @Test func fractionalTrackBoundaryDoesNotCreateAnOverlap() throws {
        let timeline = PlaybackTimeline(
            tracks: [
                AudioTrack(startOffset: 0.3, duration: 1),
                AudioTrack(startOffset: 0.9, duration: 1),
            ], chapters: [])
        let first = Segment(sourceIndex: 0, start: 0, end: 1, text: "first")
        let second = Segment(sourceIndex: 1, start: 0, end: 0.1, text: "second")
        let transcript = try TimedTranscript(segments: [first, second], timeline: timeline)
        #expect(transcript.cues[0].end == timeline.tracks[0].playbackEnd)
        #expect(transcript.cue(at: 0.9.nextDown)?.segment == first)
        #expect(transcript.cue(at: 0.9)?.segment == second)
    }

    @Test func fractionalEndUsesExactBoundaryForClippedAndNearBoundarySegments() throws {
        for start in [0.2, 0.3] {
            let timeline = PlaybackTimeline(
                tracks: [
                    AudioTrack(startOffset: start, duration: 1),
                    AudioTrack(startOffset: 0.9, duration: 1),
                ], chapters: [])
            let track = timeline.tracks[0]
            for end in [track.playbackDuration.nextUp, Double.greatestFiniteMagnitude] {
                let transcript = try TimedTranscript(
                    segments: [Segment(sourceIndex: 0, start: 0, end: end, text: "first")], timeline: timeline)
                #expect(transcript.cues[0].end == track.playbackEnd)
                #expect(transcript.cue(at: track.playbackEnd.nextDown) != nil)
                #expect(transcript.cue(at: track.playbackEnd) == nil)
            }
            let near = try TimedTranscript(
                segments: [Segment(sourceIndex: 0, start: 0, end: track.playbackDuration.nextDown, text: "near")],
                timeline: timeline)
            #expect(near.cues[0].end <= track.playbackEnd)
            // The rounded playbackDuration itself can be shorter than the exact track interval.
            let equal = try TimedTranscript(
                segments: [Segment(sourceIndex: 0, start: 0, end: track.playbackDuration, text: "equal")],
                timeline: timeline)
            #expect(equal.cues[0].end == (start == 0.2 ? 0.9.nextDown : 0.9))
        }
    }

    @Test func roundedPlaybackDurationDoesNotHideAnUnrepresentablePlayableStart() throws {
        let timeline = PlaybackTimeline(
            tracks: [
                AudioTrack(startOffset: 0.2, duration: 1),
                AudioTrack(startOffset: 0.9, duration: 1),
            ], chapters: [])
        #expect(timeline.tracks[0].playbackDuration == 0.7)
        #expect(throws: TimedTranscript.IndexError.invalidRange) {
            try TimedTranscript(
                segments: [Segment(sourceIndex: 0, start: 0.7, end: 0.8, text: "collapsed")],
                timeline: timeline)
        }
        let near = try TimedTranscript(
            segments: [Segment(sourceIndex: 0, start: 0.7.nextDown, end: 0.8, text: "near")],
            timeline: timeline)
        #expect(near.cues[0].start == 0.9.nextDown)
        #expect(near.cues[0].end == 0.9)
        let beyond = try TimedTranscript(
            segments: [Segment(sourceIndex: 0, start: 0.7.nextUp, end: 0.8, text: "not played")],
            timeline: timeline)
        #expect(beyond.cues.isEmpty)
    }

    @Test func roundedUpSourceEndDoesNotExtendCues() throws {
        let timeline = PlaybackTimeline(
            tracks: [AudioTrack(startOffset: 0.1, duration: 0.2)], chapters: [])
        #expect(timeline.tracks[0].playbackEnd == 0.1 + 0.2)
        let transcript = try TimedTranscript(
            segments: [Segment(sourceIndex: 0, start: 0, end: 0.3, text: "clipped")],
            timeline: timeline)
        #expect(transcript.cues[0].end == 0.3)
        #expect(transcript.cue(at: 0.3) == nil)
        let beyond = try TimedTranscript(
            segments: [Segment(sourceIndex: 0, start: 0.2, end: 0.3, text: "not played")],
            timeline: timeline)
        #expect(beyond.cues.isEmpty)
        #expect(throws: TimedTranscript.IndexError.invalidRange) {
            try TimedTranscript(
                segments: [Segment(sourceIndex: 0, start: 0.2.nextDown, end: 0.3, text: "collapsed")],
                timeline: timeline)
        }
    }

    @Test func overflowedSegmentEndClipsToFiniteNormalizedBoundary() throws {
        let timeline = PlaybackTimeline(
            tracks: [
                AudioTrack(startOffset: 1e308, duration: 6e307),
                AudioTrack(startOffset: 1.5e308, duration: 2e307),
            ], chapters: [])
        let transcript = try TimedTranscript(
            segments: [Segment(sourceIndex: 0, start: 0, end: 1e308, text: "clipped")],
            timeline: timeline)
        #expect(transcript.cues[0].end == 1.5e308)
        #expect(transcript.cue(at: 1.5e308) == nil)
    }

    @Test func isClippedIsFalseForSegmentsEndingAtOrBeforeTheTrackEnd() throws {
        let timeline = PlaybackTimeline(
            tracks: [AudioTrack(startOffset: 0, duration: 100)], chapters: [])
        let transcript = try TimedTranscript(
            segments: [
                Segment(sourceIndex: 0, start: 0, end: 50, text: "inside"),
                Segment(sourceIndex: 0, start: 50, end: 100, text: "exact track end"),
            ], timeline: timeline)
        #expect(transcript.cues.map(\.isClipped) == [false, false])
    }

    @Test func isClippedIsTrueWhenTheSegmentEndsPastTheTrackDuration() throws {
        let timeline = PlaybackTimeline(
            tracks: [AudioTrack(startOffset: 0, duration: 100)], chapters: [])
        let transcript = try TimedTranscript(
            segments: [Segment(sourceIndex: 0, start: 90, end: 100.5, text: "past duration")],
            timeline: timeline)
        #expect(transcript.cues[0].end == 100)
        #expect(transcript.cues[0].isClipped)
    }

    @Test func isClippedIsTrueWhenALaterTrackTrimsTheSegment() throws {
        let timeline = PlaybackTimeline(
            tracks: [
                AudioTrack(startOffset: 0, duration: 100),
                AudioTrack(startOffset: 95, duration: 105),
            ], chapters: [])
        let transcript = try TimedTranscript(
            segments: [
                Segment(sourceIndex: 0, start: 90, end: 95, text: "ends at overlap"),
                Segment(sourceIndex: 0, start: 95, end: 98, text: "not played"),
                Segment(sourceIndex: 0, start: 80, end: 90, text: "inside"),
            ], timeline: timeline)
        #expect(transcript.cues.map(\.segment.text) == ["inside", "ends at overlap"])
        #expect(transcript.cues.map(\.isClipped) == [false, false])
        let clipped = try TimedTranscript(
            segments: [Segment(sourceIndex: 0, start: 94, end: 98, text: "clipped")],
            timeline: timeline)
        #expect(clipped.cues[0].end == 95)
        #expect(clipped.cues[0].isClipped)
    }

    @Test func isClippedUsesTheSignOfTheExactEndSumAtTheBoundary() throws {
        let timeline = PlaybackTimeline(
            tracks: [
                AudioTrack(startOffset: 1e16, duration: 10),
                AudioTrack(startOffset: 1e16 + 4, duration: 8),
            ], chapters: [])
        let boundary = timeline.tracks[1].start
        // The exact end sums 1e16 + 3.5, + 4 and + 4.5 all round to the boundary; only the 3.5 cue
        // end then goes one step below it by inward rounding, which is not clipping.
        let below = try TimedTranscript(
            segments: [Segment(sourceIndex: 0, start: 0, end: 3.5, text: "below")], timeline: timeline)
        #expect(below.cues[0].end == boundary.nextDown)
        #expect(!below.cues[0].isClipped)
        let equal = try TimedTranscript(
            segments: [Segment(sourceIndex: 0, start: 0, end: 4, text: "equal")], timeline: timeline)
        #expect(equal.cues[0].end == boundary)
        #expect(!equal.cues[0].isClipped)
        let above = try TimedTranscript(
            segments: [Segment(sourceIndex: 0, start: 0, end: 4.5, text: "above")], timeline: timeline)
        #expect(above.cues[0].end == boundary)
        #expect(above.cues[0].isClipped)
    }

    @Test func isClippedIsTrueWhenTheTracksOwnEndRoundsDownWithoutALaterTrack() throws {
        // Doubles near 1e16 are 2 apart: 1e16 + 5 is a tie that rounds to even, 1e16 + 4.
        let timeline = PlaybackTimeline(
            tracks: [AudioTrack(startOffset: 1e16, duration: 5)], chapters: [])
        #expect(timeline.tracks[0].playbackEnd == 1e16 + 4)
        let transcript = try TimedTranscript(
            segments: [Segment(sourceIndex: 0, start: 0, end: 5, text: "whole track")],
            timeline: timeline)
        #expect(transcript.cues[0].end == 1e16 + 4)
        #expect(transcript.cues[0].isClipped)
    }

    @Test func isClippedIsFalseWhenOnlyInwardRoundingChangesTheInterval() throws {
        let timeline = PlaybackTimeline(
            tracks: [AudioTrack(startOffset: 0.3, duration: 2)], chapters: [])
        let transcript = try TimedTranscript(
            segments: [Segment(sourceIndex: 0, start: 0.6, end: 0.7, text: "fractional")],
            timeline: timeline)
        #expect(transcript.cues[0].start == 0.9)
        #expect(transcript.cues[0].end == 1.0.nextDown)
        #expect(!transcript.cues[0].isClipped)
    }

    @Test func isClippedIsTrueWhenRoundedUpSourceEndIsExceeded() throws {
        let timeline = PlaybackTimeline(
            tracks: [AudioTrack(startOffset: 0.1, duration: 0.2)], chapters: [])
        let clipped = try TimedTranscript(
            segments: [Segment(sourceIndex: 0, start: 0, end: 0.3, text: "clipped")], timeline: timeline)
        #expect(clipped.cues[0].isClipped)
        let contained = try TimedTranscript(
            segments: [Segment(sourceIndex: 0, start: 0, end: 0.2, text: "contained")], timeline: timeline)
        #expect(!contained.cues[0].isClipped)
    }

    @Test func rejectsUnrepresentableGlobalIntervals() {
        let collapsed = PlaybackTimeline(
            tracks: [AudioTrack(startOffset: 1e16, duration: 4)], chapters: [])
        #expect(throws: TimedTranscript.IndexError.invalidRange) {
            try TimedTranscript(
                segments: [Segment(sourceIndex: 0, start: 0.1, end: 0.2, text: "collapsed")],
                timeline: collapsed)
        }
        let overflow = PlaybackTimeline(
            tracks: [AudioTrack(startOffset: 1e308, duration: 1e308)], chapters: [])
        #expect(throws: TimedTranscript.IndexError.invalidRange) {
            try TimedTranscript(
                segments: [Segment(sourceIndex: 0, start: 0, end: 1e308, text: "overflow")],
                timeline: overflow)
        }
        #expect(throws: TimedTranscript.IndexError.invalidRange) {
            try TimedTranscript(
                segments: [Segment(sourceIndex: 0, start: 9e307, end: 1e308, text: "start overflow")],
                timeline: overflow)
        }
    }

    @Test func rejectsIntervalsThatWouldExpandAtLargeOffsets() {
        let timeline = PlaybackTimeline(
            tracks: [AudioTrack(startOffset: 1e16, duration: 10)], chapters: [])
        #expect(throws: TimedTranscript.IndexError.invalidRange) {
            try TimedTranscript(
                segments: [Segment(sourceIndex: 0, start: 1, end: 3, text: "not representable")],
                timeline: timeline)
        }
    }

    @Test func rejectsLocalOverlapEvenWhenInwardRoundingHidesIt() {
        let timeline = PlaybackTimeline(
            tracks: [AudioTrack(startOffset: 1e16, duration: 10)], chapters: [])
        let first = Segment(sourceIndex: 0, start: 0, end: 3, text: "first")
        let second = Segment(sourceIndex: 0, start: 1, end: 5, text: "second")
        #expect(throws: TimedTranscript.IndexError.overlappingSegments) {
            try TimedTranscript(segments: [second, first], timeline: timeline)
        }
    }

    @Test func localOverlapCheckRespectsPlayableTrackRanges() throws {
        let timeline = PlaybackTimeline(
            tracks: [
                AudioTrack(startOffset: 1e16, duration: 10),
                AudioTrack(startOffset: 1e16 + 4, duration: 8),
                AudioTrack(startOffset: 1e16 + 4, duration: 2),
            ], chapters: [])
        let clipped = Segment(sourceIndex: 0, start: 0, end: 7, text: "clipped")
        let laterTrack = Segment(sourceIndex: 1, start: 0, end: 4, text: "later")
        let transcript = try TimedTranscript(
            segments: [
                Segment(sourceIndex: 0, start: 4, end: 8, text: "not played"),
                Segment(sourceIndex: 0, start: 5, end: 9, text: "also not played"),
                Segment(sourceIndex: 2, start: 0, end: 2, text: "skipped"),
                Segment(sourceIndex: 2, start: 0, end: 2, text: "also skipped"),
                laterTrack, clipped,
            ], timeline: timeline)
        #expect(transcript.cues.map(\.segment) == [clipped, laterTrack])
        #expect(throws: TimedTranscript.IndexError.overlappingSegments) {
            try TimedTranscript(
                segments: [clipped, Segment(sourceIndex: 0, start: 2, end: 8, text: "overlap")],
                timeline: timeline)
        }

        let singleTrack = PlaybackTimeline(
            tracks: [AudioTrack(startOffset: 1e16, duration: 10)], chapters: [])
        let adjacent = try TimedTranscript(
            segments: [
                Segment(sourceIndex: 0, start: 3, end: 7, text: "second"),
                Segment(sourceIndex: 0, start: 0, end: 3, text: "first"),
            ], timeline: singleTrack)
        #expect(adjacent.cues.map(\.segment.text) == ["first", "second"])
        #expect(adjacent.cues[0].end <= adjacent.cues[1].start)
    }

    @Test func roundsRepresentableIntervalsInwardAndSeeksWithinLocalRange() throws {
        let large = PlaybackTimeline(
            tracks: [AudioTrack(startOffset: 1e16, duration: 10)], chapters: [])
        let wide = Segment(sourceIndex: 0, start: 1, end: 5, text: "wide")
        let largeTranscript = try TimedTranscript(segments: [wide], timeline: large)
        let largeCue = try #require(largeTranscript.cues.first)
        #expect(largeCue.start == 1e16 + 2)
        #expect(largeCue.end == 1e16 + 4)
        #expect(try #require(large.position(at: largeCue.start)).offset >= wide.start)
        #expect(largeCue.end - large.tracks[0].start <= wide.end)
        #expect(largeTranscript.cue(at: 1e16) == nil)
        #expect(largeTranscript.cue(at: largeCue.start)?.segment == wide)
        #expect(largeTranscript.cue(at: largeCue.end) == nil)

        let fractional = PlaybackTimeline(
            tracks: [AudioTrack(startOffset: 0.3, duration: 2)], chapters: [])
        let segment = Segment(sourceIndex: 0, start: 0.6, end: 0.7, text: "fractional")
        let transcript = try TimedTranscript(segments: [segment], timeline: fractional)
        let cue = try #require(transcript.cues.first)
        #expect(cue.start == 0.9)
        #expect(cue.end == 1.0.nextDown)
        #expect(try #require(fractional.position(at: cue.start)).offset >= segment.start)
        #expect(transcript.cue(at: cue.start)?.segment == segment)
        #expect(transcript.cue(at: cue.end) == nil)

        let ordinary = try TimedTranscript(
            segments: [Segment(sourceIndex: 0, start: 0.1, end: 0.6, text: "ordinary")],
            timeline: fractional)
        #expect(ordinary.cues[0].start == 0.4)
        #expect(ordinary.cues[0].end == 0.9.nextDown)
    }

    @Test func rejectsInvalidAndOverlappingSegments() throws {
        let timeline = TimelineFixture.m4b.timeline
        let valid = Segment(sourceIndex: 0, start: 1, end: 2, text: "valid")
        for invalid in [
            Segment(sourceIndex: -1, start: 0, end: 1, text: ""),
            Segment(sourceIndex: 1, start: 0, end: 1, text: ""),
        ] {
            #expect(throws: TimedTranscript.IndexError.invalidSourceIndex) {
                try TimedTranscript(segments: [invalid], timeline: timeline)
            }
        }
        for invalid in [
            Segment(sourceIndex: 0, start: -1, end: 1, text: ""),
            Segment(sourceIndex: 0, start: 1, end: 1, text: ""),
            Segment(sourceIndex: 0, start: 2, end: 1, text: ""),
            Segment(sourceIndex: 0, start: .nan, end: 1, text: ""),
            Segment(sourceIndex: 0, start: 0, end: .infinity, text: ""),
        ] {
            #expect(throws: TimedTranscript.IndexError.invalidRange) {
                try TimedTranscript(segments: [invalid], timeline: timeline)
            }
        }
        #expect(throws: TimedTranscript.IndexError.overlappingSegments) {
            try TimedTranscript(
                segments: [valid, Segment(sourceIndex: 0, start: 1.5, end: 3, text: "overlap")],
                timeline: timeline)
        }
        let adjacent = try TimedTranscript(
            segments: [valid, Segment(sourceIndex: 0, start: 2, end: 3, text: "adjacent")],
            timeline: timeline)
        #expect(adjacent.cue(at: 2)?.segment.text == "adjacent")
        #expect(try TimedTranscript(segments: [], timeline: timeline).cue(at: 0) == nil)
    }
}
