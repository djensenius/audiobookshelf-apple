import ABSCore
import ABSPlayback
import Foundation
import Testing

@testable import ABSAppModel

@Suite struct ExactWindowLookupAndLimitsTests {
    private let passage = ExactWindowFixtures.passage

    @Test func timeLookupIsHalfOpenAtSharedEndpointsAndNeverSnapsAcrossGaps() throws {
        let first = ExactWindowFixtures.words.prefix(4).joined(separator: " ")
        let second = ExactWindowFixtures.words.suffix(4).joined(separator: " ")
        let section = try AlignmentFixtures.section([passage])
        for gap in [0.0, 2.0] {
            let result = ExactWindowMatcher.align(
                section: section, window: try ExactWindowFixtures.window([first, second], gap: gap))
            #expect(result.outcome == .aligned)
            #expect(result.span(at: 0)?.cueIndex == 0)
            #expect(result.span(at: 1.0.nextDown)?.cueIndex == 0)
            #expect(result.span(at: 1)?.cueIndex == (gap == 0 ? 1 : nil))
            #expect(result.span(at: 1 + gap)?.cueIndex == 1)
            #expect(result.span(at: 2 + gap) == nil)
            #expect(result.span(at: -1) == nil)
            #expect(result.span(at: .nan) == nil)
            #expect(result.span(at: .infinity) == nil)
            #expect(result.span(at: -.infinity) == nil)
            if gap > 0 { #expect(result.span(at: 2) == nil) }
        }
    }

    @Test func globalSegmentAndOpaqueAnchorLookupsNormalizeSegmentLength() throws {
        let first = "amber birch cedar dawn "
        let second = "elm fern grove heath"
        let section = try AlignmentFixtures.section([first, second])
        let result = ExactWindowMatcher.align(
            section: section, window: try ExactWindowFixtures.window([String(first.dropLast()), second]))
        #expect(result.outcome == .aligned)
        let boundary = first.utf16.count
        #expect(result.span(atGlobalUTF16: 0)?.cueIndex == 0)
        #expect(result.span(atGlobalUTF16: boundary)?.cueIndex == 1)
        #expect(result.span(at: .init(segmentIndex: 0, utf16Offset: boundary))?.cueIndex == 1)
        #expect(result.span(at: .init(segmentIndex: 1, utf16Offset: 0))?.cueIndex == 1)
        #expect(result.span(anchor: "anchor-0", utf16Offset: boundary)?.cueIndex == 1)
        #expect(result.span(anchor: "anchor-1", utf16Offset: 0)?.cueIndex == 1)
        #expect(result.span(atGlobalUTF16: section.utf16Count) == nil)
        #expect(result.span(at: .init(segmentIndex: 1, utf16Offset: second.utf16.count)) == nil)
        for span in result.spans {
            #expect(section.globalOffset(ofStart: span.startEndpoint) == span.sectionUTF16.lowerBound)
            #expect(section.globalOffset(ofEnd: span.endEndpoint) == span.sectionUTF16.upperBound)
            #expect(result.span(at: span.startEndpoint) == span)
        }
    }

    @Test func whitespacePunctuationQuotesAndUnknownAnchorsNeverSnap() throws {
        let first = ExactWindowFixtures.words.prefix(4).joined(separator: " ")
        let second = ExactWindowFixtures.words.suffix(4).joined(separator: " ")
        let text = "“" + first + ",   " + second + "."
        let result = try ExactWindowFixtures.align(text, [first, second])
        #expect(result.outcome == .aligned)
        #expect(result.span(atGlobalUTF16: 0) == nil)
        let end = 1 + first.utf16.count
        for offset in end..<(end + 4) { #expect(result.span(atGlobalUTF16: offset) == nil) }
        #expect(result.span(atGlobalUTF16: end + 4)?.cueIndex == 1)
        #expect(result.span(atGlobalUTF16: text.utf16.count - 1) == nil)
        #expect(result.span(anchor: "unknown", utf16Offset: 0) == nil)
        #expect(result.span(anchor: "anchor-0", utf16Offset: -1) == nil)
        #expect(result.span(anchor: "anchor-0", utf16Offset: text.utf16.count + 1) == nil)
        #expect(result.span(at: .init(segmentIndex: -1, utf16Offset: 0)) == nil)
        #expect(result.span(at: .init(segmentIndex: 1, utf16Offset: 0)) == nil)
        #expect(result.span(atGlobalUTF16: -1) == nil)
    }

    @Test func adjacentSpanUpperBoundBelongsToNextSpanWithoutInsertedWhitespace() throws {
        let first = "amber birch cedar dawn"
        let second = "elm fern grove heath"
        let section = try AlignmentFixtures.section([first, second], paragraphs: [0, 1])
        let result = ExactWindowMatcher.align(
            section: section, window: try ExactWindowFixtures.window([first, second]))
        #expect(result.outcome == .aligned)
        let boundary = first.utf16.count
        #expect(result.spans[0].sectionUTF16.upperBound == boundary)
        #expect(result.span(atGlobalUTF16: boundary)?.cueIndex == 1)
        #expect(result.span(at: result.spans[0].endEndpoint)?.cueIndex == 1)
    }

    @Test func independentKeptBlocksPreserveGapAndSecondBlockLookupsWithoutSnapping() throws {
        let second = ExactWindowFixtures.second
        let section = try AlignmentFixtures.section([passage, " zz ", second])
        let result = ExactWindowMatcher.align(
            section: section, window: try ExactWindowFixtures.window([passage, "yy", second]))
        #expect(result.outcome == .aligned)
        #expect(result.diagnostics.keptBlocks == 2)
        #expect(result.spans.map(\.cueIndex) == [0, 2])
        #expect(result.span(at: 0)?.cueIndex == 0)
        #expect(result.span(at: 1.0.nextDown)?.cueIndex == 0)
        #expect(result.span(at: 1) == nil)
        #expect(result.span(at: 1.5) == nil)
        #expect(result.span(at: 2.0.nextDown) == nil)
        #expect(result.span(at: 2)?.cueIndex == 2)
        #expect(result.span(at: 3) == nil)
        let secondStart = passage.utf16.count + 4
        for offset in passage.utf16.count..<secondStart {
            #expect(result.span(atGlobalUTF16: offset) == nil)
        }
        #expect(result.span(anchor: "anchor-1", utf16Offset: 1) == nil)
        let secondSpan = try #require(result.spans.last)
        #expect(secondSpan.sectionUTF16 == secondStart..<section.utf16Count)
        #expect(result.span(at: 2.5) == secondSpan)
        #expect(result.span(atGlobalUTF16: secondStart) == secondSpan)
        #expect(secondSpan.startEndpoint == .init(segmentIndex: 2, utf16Offset: 0))
        #expect(secondSpan.endEndpoint == .init(segmentIndex: 2, utf16Offset: second.utf16.count))
        #expect(result.span(at: secondSpan.startEndpoint) == secondSpan)
        #expect(result.span(at: secondSpan.endEndpoint) == nil)
        #expect(result.span(anchor: "anchor-2", utf16Offset: 0) == secondSpan)
        #expect(result.span(anchor: "anchor-2", utf16Offset: second.utf16.count) == nil)
        #expect(result.span(atGlobalUTF16: section.utf16Count) == nil)
    }

    @Test func surrogateInsideAndNonCharacterCaretsAreInvalidEvenWithinCoarseSpan() throws {
        let text = "amber😀birch cedar dawn elm fern grove heath"
        let result = try ExactWindowFixtures.align(text, [passage])
        #expect(result.outcome == .aligned)
        #expect(result.span(atGlobalUTF16: 5) != nil)  // Whole scalar, inside the coarse cue range.
        #expect(result.span(atGlobalUTF16: 6) == nil)  // Inside emoji surrogate pair.
        #expect(result.span(at: .init(segmentIndex: 0, utf16Offset: 6)) == nil)
        let combining = "cafe\u{301} birch cedar dawn elm fern grove heath"
        let combined = try ExactWindowFixtures.align(combining, [combining])
        #expect(combined.outcome == .aligned)
        #expect(combined.span(atGlobalUTF16: 4) == nil)  // Scalar boundary inside grapheme, never snap.
        #expect(combined.span(atGlobalUTF16: 3) != nil)
    }

    @Test func anchorLookupIsByteExactNotCanonicalEquivalence() throws {
        let section = try AlignmentSection(segments: [
            .init(text: passage, anchor: "\u{E9}", paragraph: 0)
        ])
        let result = ExactWindowMatcher.align(section: section, window: try ExactWindowFixtures.window([passage]))
        #expect(result.span(anchor: "\u{E9}", utf16Offset: 0) != nil)
        #expect(result.span(anchor: "e\u{301}", utf16Offset: 0) == nil)
    }

    @Test func globalCueAndSourceIndicesSurviveSortingWindowingAndLookup() throws {
        let timeline = PlaybackTimeline(
            tracks: [
                AudioTrack(startOffset: 20, duration: 10), AudioTrack(startOffset: 0, duration: 10),
            ], chapters: [])
        let transcript = try TimedTranscript(
            segments: [
                .init(sourceIndex: 0, start: 0, end: 1, text: ExactWindowFixtures.second),
                .init(sourceIndex: 1, start: 0, end: 1, text: "omitted earlier cue"),
                .init(sourceIndex: 1, start: 2, end: 3, text: passage),
            ], timeline: timeline)
        let window = try AlignmentWindow(transcript: transcript, cueIndices: 1..<3)
        let result = ExactWindowMatcher.align(
            section: try AlignmentFixtures.section([passage + " " + ExactWindowFixtures.second]), window: window)
        #expect(result.outcome == .aligned)
        #expect(result.spans.map(\.cueIndex) == [1, 2])
        #expect(result.spans.map(\.sourceIndex) == [1, 0])
        #expect(result.span(at: 2)?.sourceIndex == 1)
        #expect(result.span(at: 10) == nil)
        #expect(result.span(at: 20)?.sourceIndex == 0)
    }

    @Test func lookupQueryOrderHasNoPlaybackRateSeekOrInterruptionState() throws {
        let result = try ExactWindowFixtures.align(passage, [passage])
        let span = result.spans[0]
        #expect(result.span(at: 0.75) == span)
        #expect(result.span(at: 100) == nil)
        #expect(result.span(at: 0) == span)
        #expect(result.span(at: 0.25) == span)
        #expect(result.span(at: 1) == nil)
        #expect(result.span(at: 0.75) == span)
        #expect(ExactWindowMatcher.Budget(workUnits: Int.max).workUnits == ExactWindowMatcher.maxWorkUnits)
        #expect(ExactWindowMatcher.Budget(workUnits: -1).workUnits == 0)
        // Stateless synthetic queries only: not evidence of a real player's rate or interruption behavior.
    }

    @Test func actualRawBlockCapAndPlusOneCountBeforeMinimumLengthFilter() throws {
        let exact = ExactWindowFixtures.rawBlocks(ExactWindowMatcher.maxRawBlocks)
        let accepted = try ExactWindowFixtures.align(exact.section, exact.cues)
        #expect(accepted.diagnostics.rawBlocks == 1_024)
        #expect(accepted.diagnostics.keptBlocks == 0)
        #expect(accepted.outcome == .rejected(.noReliableAnchor))
        let excess = ExactWindowFixtures.rawBlocks(ExactWindowMatcher.maxRawBlocks + 1)
        let rejected = try ExactWindowFixtures.align(excess.section, excess.cues)
        #expect(rejected.diagnostics.rawBlocks == 1_025)
        #expect(rejected.outcome == .rejected(.limitExceeded))
        #expect(rejected.spans.isEmpty)
        #expect(rejected.diagnostics.workUnits <= ExactWindowMatcher.maxWorkUnits)
    }

    @Test func workBudgetExactBoundaryAndOneMoreRequiredOperationReturnNoPartialSpans() throws {
        let section = try AlignmentFixtures.section([passage])
        let window = try ExactWindowFixtures.window([
            ExactWindowFixtures.words.prefix(4).joined(separator: " "),
            ExactWindowFixtures.words.suffix(4).joined(separator: " "),
        ])
        let complete = ExactWindowMatcher.align(section: section, window: window)
        #expect(complete.outcome == .aligned)
        #expect(complete.spans.count == 2)
        let units = complete.diagnostics.workUnits
        let exact = ExactWindowMatcher.align(section: section, window: window, budget: .init(workUnits: units))
        #expect(exact.spans == complete.spans)
        let excess = ExactWindowMatcher.align(section: section, window: window, budget: .init(workUnits: units - 1))
        #expect(excess.outcome == .rejected(.limitExceeded))
        #expect(excess.spans.isEmpty)
        #expect(excess.diagnostics.workUnits <= units - 1)
        let zero = ExactWindowMatcher.align(section: section, window: window, budget: .init(workUnits: 0))
        #expect(zero.outcome == .rejected(.limitExceeded))
        #expect(zero.diagnostics.workUnits == 0)
    }

    @Test func adversarialUniqueSeedsOnDifferentDiagonalsRemainWorkBounded() throws {
        let groups = (0..<40).map { index in "s\(index) t\(index) u\(index) v\(index) a b c d e f g h" }
        let text = groups.joined(separator: " ")
        let window = try ExactWindowFixtures.window(Array(groups.reversed()))
        let section = try AlignmentFixtures.section([text])
        let complete = ExactWindowMatcher.align(section: section, window: window)
        #expect(complete.diagnostics.rawBlocks > 1)
        #expect(complete.diagnostics.workUnits <= ExactWindowMatcher.maxWorkUnits)
        // Find the first budget that gets through two raw expansions. This tests refusal amid the
        // adversarial search, not merely a pre-normalization refusal or a changed tokenizer limit.
        var low = 0
        var high = complete.diagnostics.workUnits
        while low < high {
            let middle = low + (high - low) / 2
            let result = ExactWindowMatcher.align(section: section, window: window, budget: .init(workUnits: middle))
            if result.diagnostics.rawBlocks >= 2 { high = middle } else { low = middle + 1 }
        }
        let stopped = ExactWindowMatcher.align(section: section, window: window, budget: .init(workUnits: low))
        #expect(stopped.diagnostics.rawBlocks >= 2)
        #expect(stopped.diagnostics.rawBlocks < complete.diagnostics.rawBlocks)
        #expect(stopped.outcome == .rejected(.limitExceeded))
        #expect(stopped.spans.isEmpty)
        #expect(stopped.diagnostics.workUnits <= low)
    }

    @Test func actualParagraphShapeReachesLowerTokenCapWithoutChangingConstants() throws {
        let exact = try AlignmentFixtures.section(["a" + String(repeating: " a", count: 8_191)])
        let window = try ExactWindowFixtures.window(["a"])
        let within = ExactWindowMatcher.align(section: exact, window: window)
        #expect(within.outcome == .rejected(.noReliableAnchor))
        let first = "a" + String(repeating: " a", count: 8_190)
        let excess = try AlignmentFixtures.section([first, "a a"], paragraphs: [0, 1])
        #expect(excess.utf16Count == AlignmentSection.maxTextUnits)
        let result = ExactWindowMatcher.align(section: excess, window: window)
        #expect(result.outcome == .rejected(.limitExceeded))
        #expect(result.spans.isEmpty)
    }

    @Test func aggregateWindowTokenCapAndPlusOneAreNotOnlyPerCueCaps() throws {
        let chunk = Array(repeating: "a", count: 1_024).joined(separator: " ")
        let exact = try ExactWindowFixtures.align("a", Array(repeating: chunk, count: 8))
        #expect(exact.outcome == .rejected(.noReliableAnchor))
        let excess = try ExactWindowFixtures.align("a", Array(repeating: chunk, count: 8) + ["a"])
        #expect(excess.outcome == .rejected(.limitExceeded))
        #expect(excess.spans.isEmpty)
    }

    @Test func aggregateNormalizedKeyCapIncludesEveryCueAndExactBoundary() throws {
        let expanded = String(repeating: "ﷺ", count: 14)
        let chunk = Array(repeating: expanded, count: 100).joined(separator: " ")
        let tail = Array(repeating: expanded, count: 60).joined(separator: " ")
        // 260 * 252 + 16 = 65,536, all individual cues below the lower total-key cap.
        let texts = [chunk, chunk, tail, String(repeating: "a", count: 16)]
        let exact = try ExactWindowFixtures.align("a", texts)
        #expect(exact.outcome == .rejected(.noReliableAnchor))
        let excess = try ExactWindowFixtures.align("a", texts + ["b"])
        #expect(excess.outcome == .rejected(.limitExceeded))
        #expect(excess.spans.isEmpty)
    }

    @Test func lowerNormalizationLimitAlsoReturnsNoPartialResult() throws {
        let blob = String(repeating: "ﷺ", count: 14) + " "
        let section = try AlignmentFixtures.section([String(repeating: blob, count: 1_000)])
        let result = ExactWindowMatcher.align(section: section, window: try ExactWindowFixtures.window([passage]))
        #expect(result.outcome == .rejected(.limitExceeded))
        #expect(result.spans.isEmpty)
    }
}
