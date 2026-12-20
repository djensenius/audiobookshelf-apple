import ABSCore
import ABSPlayback
import Foundation
import Testing

@testable import ABSAppModel

@Suite struct AlignmentWindowTests {
    @Test func selectsOnlyRequestedGlobalCueIndicesAndPreservesTrackSourceIndices() throws {
        let timeline = PlaybackTimeline(
            tracks: [
                AudioTrack(startOffset: 20, duration: 10),
                AudioTrack(startOffset: 0, duration: 10),
            ], chapters: [])
        let transcript = try TimedTranscript(
            segments: [
                .init(sourceIndex: 0, start: 1, end: 2, text: "late"),
                .init(sourceIndex: 1, start: 1, end: 2, text: "early"),
                .init(sourceIndex: 1, start: 3, end: 4, text: "middle"),
            ], timeline: timeline)
        let window = try AlignmentWindow(transcript: transcript, cueIndices: 1..<3)
        #expect(window.cues.map(\.cueIndex) == [1, 2])
        #expect(window.cues.map(\.sourceIndex) == [1, 0])
        #expect(window.cues.map(\.start) == [3, 21])
        #expect(window.cues.map(\.end) == [4, 22])
        #expect(window.cues.map(\.text) == ["middle", "late"])
        #expect(window.utf16Count == 10)
    }

    @Test func emptyWindowIsValidButHasNoReliableAnchor() throws {
        let transcript = try ExactWindowFixtures.transcript([])
        let window = try AlignmentWindow(transcript: transcript, cueIndices: 0..<0)
        #expect(window.cues.isEmpty)
        let result = ExactWindowMatcher.align(section: try AlignmentFixtures.section(["a b"]), window: window)
        #expect(result.outcome == .rejected(.noReliableAnchor))
        #expect(result.spans.isEmpty)
    }

    @Test func invalidIndicesRefuseBeforeCueAccess() throws {
        let transcript = try ExactWindowFixtures.transcript(["a"])
        #expect(ExactWindowFixtures.windowRejection(transcript, -1..<0) == .invalidWindow)
        #expect(ExactWindowFixtures.windowRejection(transcript, 0..<2) == .invalidWindow)
        #expect(ExactWindowFixtures.windowRejection(transcript, 2..<2) == .invalidWindow)
        #expect(ExactWindowFixtures.windowRejection(transcript, 1..<1) == nil)
    }

    @Test func countCapAndPlusOneUseRealTranscriptBeforeTextValidation() throws {
        // The oversized final cue is also clipped: count must win over the distinct clippedTiming refusal.
        let texts = Array(repeating: "", count: AlignmentWindow.maxCues) + [String(repeating: "x", count: 4_097)]
        let segments = texts.enumerated().map { index, text in
            TimedTranscript.Segment(
                sourceIndex: 0, start: Double(index),
                end: Double(index + (index == AlignmentWindow.maxCues ? 2 : 1)), text: text)
        }
        let transcript = try TimedTranscript(
            segments: segments,
            timeline: PlaybackTimeline(
                tracks: [AudioTrack(startOffset: 0, duration: Double(texts.count))], chapters: []))
        #expect(transcript.cues.count == 2_049)
        #expect(transcript.cues[2_048].isClipped)
        let window = try AlignmentWindow(transcript: transcript, cueIndices: 0..<2_048)
        #expect(window.cues.count == AlignmentWindow.maxCues)
        #expect(ExactWindowFixtures.windowRejection(transcript, 0..<2_049) == .limitExceeded)
        #expect(ExactWindowFixtures.windowRejection(transcript, 2_048..<2_049) == .clippedTiming)
    }

    @Test func perCueUTF16CapAndPlusOneIncludingUTF8PrefilterBoundary() throws {
        for unit in ["a", "€"] {
            let exact = try ExactWindowFixtures.transcript([String(repeating: unit, count: 4_096)])
            let window = try AlignmentWindow(transcript: exact, cueIndices: 0..<1)
            #expect(window.utf16Count == 4_096)
            let excess = try ExactWindowFixtures.transcript([String(repeating: unit, count: 4_097)])
            #expect(ExactWindowFixtures.windowRejection(excess, 0..<1) == .limitExceeded)
        }
        let supplementary = try ExactWindowFixtures.transcript([String(repeating: "😀", count: 2_048)])
        #expect(try AlignmentWindow(transcript: supplementary, cueIndices: 0..<1).utf16Count == 4_096)
        let supplementaryPlusOne = try ExactWindowFixtures.transcript([String(repeating: "😀", count: 2_048) + "a"])
        #expect(ExactWindowFixtures.windowRejection(supplementaryPlusOne, 0..<1) == .limitExceeded)
    }

    @Test func aggregateTextCapAndPlusOne() throws {
        let full = String(repeating: "a", count: AlignmentWindow.maxCueUnits)
        let exact = try ExactWindowFixtures.transcript(Array(repeating: full, count: 8))
        #expect(try AlignmentWindow(transcript: exact, cueIndices: 0..<8).utf16Count == AlignmentWindow.maxTextUnits)
        let excess = try ExactWindowFixtures.transcript(Array(repeating: full, count: 8) + ["a"])
        #expect(ExactWindowFixtures.windowRejection(excess, 0..<9) == .limitExceeded)
        // Selecting a genuinely smaller window does not scan or reject the rest of the book.
        #expect(try AlignmentWindow(transcript: excess, cueIndices: 8..<9).utf16Count == 1)
    }

    @Test func clippedTextComesFromRealProducerAndAnyClippedCueRefusesWindow() throws {
        let transcript = try TimedTranscript(
            segments: [
                .init(sourceIndex: 0, start: 0, end: 1, text: "valid"),
                .init(sourceIndex: 0, start: 1, end: 2.1, text: "includes unplayed words"),
            ], timeline: PlaybackTimeline(tracks: [AudioTrack(startOffset: 0, duration: 2)], chapters: []))
        #expect(transcript.cues.map(\.isClipped) == [false, true])
        #expect(ExactWindowFixtures.windowRejection(transcript, 0..<2) == .clippedTiming)
        #expect(ExactWindowFixtures.windowRejection(transcript, 0..<1) == nil)
        #expect(ExactWindowFixtures.windowRejection(transcript, 1..<2) == .clippedTiming)
    }

    @Test func exactBoundaryIsNotClippedButSubMicrosecondClipIsRefusedWithoutTolerance() throws {
        let timeline = PlaybackTimeline(tracks: [AudioTrack(startOffset: 0, duration: 2)], chapters: [])
        for end in [2.0, 2.0.nextUp] {
            let transcript = try TimedTranscript(
                segments: [
                    .init(sourceIndex: 0, start: 0, end: end, text: ExactWindowFixtures.passage)
                ], timeline: timeline)
            #expect(transcript.cues[0].isClipped == (end > 2))
            #expect(ExactWindowFixtures.windowRejection(transcript, 0..<1) == (end > 2 ? .clippedTiming : nil))
        }
    }

    @Test func overlapTrimClipAndRoundedBoundaryClipAreNotCallerOverridable() throws {
        let overlap = try TimedTranscript(
            segments: [
                .init(sourceIndex: 0, start: 8, end: 10, text: "trimmed")
            ],
            timeline: PlaybackTimeline(
                tracks: [
                    AudioTrack(startOffset: 0, duration: 10), AudioTrack(startOffset: 9, duration: 10),
                ], chapters: []))
        #expect(overlap.cues[0].isClipped)
        #expect(ExactWindowFixtures.windowRejection(overlap, 0..<1) == .clippedTiming)
        let rounded = try TimedTranscript(
            segments: [
                .init(sourceIndex: 0, start: 0, end: 5, text: "rounded boundary")
            ], timeline: PlaybackTimeline(tracks: [AudioTrack(startOffset: 1e16, duration: 5)], chapters: []))
        #expect(rounded.cues[0].isClipped)
        #expect(ExactWindowFixtures.windowRejection(rounded, 0..<1) == .clippedTiming)
    }

    @Test func invalidFiniteAndOverlappingTimingCannotEnterThroughPublicTranscriptFactory() {
        let timeline = PlaybackTimeline(tracks: [AudioTrack(startOffset: 0, duration: 10)], chapters: [])
        let invalidIntervals: [(Double, Double)] = [
            (.nan, 1), (.infinity, 2), (-.infinity, 1), (0, .nan), (0, .infinity),
            (0, -.infinity), (-1, 1), (1, 1), (2, 1),
        ]
        for interval in invalidIntervals {
            #expect(throws: TimedTranscript.IndexError.invalidRange) {
                try TimedTranscript(
                    segments: [
                        .init(sourceIndex: 0, start: interval.0, end: interval.1, text: "invalid")
                    ], timeline: timeline)
            }
        }
        #expect(throws: TimedTranscript.IndexError.overlappingSegments) {
            try TimedTranscript(
                segments: [
                    .init(sourceIndex: 0, start: 0, end: 2, text: "one"),
                    .init(sourceIndex: 0, start: 1, end: 3, text: "two"),
                ], timeline: timeline)
        }
    }
}
