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
