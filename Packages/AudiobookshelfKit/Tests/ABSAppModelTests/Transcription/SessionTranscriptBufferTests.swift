import ABSCore
import ABSPlayback
import Testing

@testable import ABSAppModel

struct SessionTranscriptBufferTests {
    private func segment(_ text: String, index: Int = 0) -> TimedTranscript.Segment {
        .init(sourceIndex: 0, start: Double(index), end: Double(index + 1), text: text)
    }

    @Test func utf16GroupCapCountsSurrogatePairsBeforeAppend() throws {
        var buffer = SessionTranscriptBuffer()
        let boundary = String(repeating: "😀", count: 2_048)
        try buffer.append(segment(boundary))
        #expect(buffer.count == 1)
        #expect(buffer.utf8Bytes == 8_192)
        #expect(throws: SessionTranscriptBuffer.LimitError.group) {
            try buffer.append(segment(boundary + "😀"))
        }
        #expect(buffer.count == 1)
        #expect(buffer.utf8Bytes == 8_192)
        // Grapheme clusters are not UTF-16 units either.
        let combining = String(repeating: "e\u{301}", count: 2_049)
        #expect(throws: SessionTranscriptBuffer.LimitError.group) {
            try buffer.append(segment(combining))
        }
        #expect(buffer.count == 1)
    }

    @Test func aggregateUTF8CapIsNotCharacterOrPerTrackBudget() throws {
        var buffer = SessionTranscriptBuffer()
        let text = String(repeating: "😀", count: 1_024)
        for index in 0..<2_048 { try buffer.append(segment(text, index: index)) }
        #expect(buffer.utf8Bytes == SessionTranscriptBuffer.maximumUTF8Bytes)
        #expect(buffer.count == 2_048)
        #expect(throws: SessionTranscriptBuffer.LimitError.text) { try buffer.append(segment("a")) }
        #expect(buffer.count == 2_048)
        #expect(buffer.utf8Bytes == SessionTranscriptBuffer.maximumUTF8Bytes)
    }

    @Test func groupCountCapAppliesEvenToEmptyText() throws {
        var buffer = SessionTranscriptBuffer()
        for index in 0..<SessionTranscriptBuffer.maximumGroups {
            try buffer.append(segment("", index: index))
        }
        #expect(throws: SessionTranscriptBuffer.LimitError.groups) { try buffer.append(segment("")) }
        #expect(buffer.count == SessionTranscriptBuffer.maximumGroups)
        #expect(buffer.utf8Bytes == 0)
    }

    @Test func indexPreservesGapsPartialTimingAndReleasesSegments() throws {
        var buffer = SessionTranscriptBuffer()
        try buffer.append(.init(sourceIndex: 0, start: 2, end: 4, text: "前半 😀"))
        try buffer.append(.init(sourceIndex: 0, start: 8, end: 12, text: "partial"))
        let timeline = PlaybackTimeline(
            tracks: [AudioTrack(index: 1, startOffset: 0, duration: 10)], chapters: [])
        let transcript = try buffer.finish(timeline: timeline)
        #expect(buffer.count == 0)
        #expect(buffer.utf8Bytes == 0)
        #expect(transcript.cue(at: 3)?.segment.text == "前半 😀")
        #expect(transcript.cue(at: 5) == nil)
        #expect(transcript.cue(at: 9)?.isClipped == true)
        #expect(transcript.cue(at: 10) == nil)
    }

    @Test func invalidIndexAlsoReleasesDuplicateSegments() throws {
        var buffer = SessionTranscriptBuffer()
        try buffer.append(segment("text"))
        #expect(throws: TimedTranscript.IndexError.invalidSourceIndex) {
            try buffer.finish(timeline: PlaybackTimeline(tracks: [], chapters: []))
        }
        #expect(buffer.count == 0)
        #expect(buffer.utf8Bytes == 0)
    }
}
