import Foundation
import Testing

@testable import ABSAppModel

@Suite struct ExactWindowMatcherTests {
    private let passage = ExactWindowFixtures.passage

    @Test func exactPositiveMapsWholeCuesNotWords() throws {
        let first = ExactWindowFixtures.words.prefix(4).joined(separator: " ")
        let second = ExactWindowFixtures.words.suffix(4).joined(separator: " ")
        let result = try ExactWindowFixtures.align(passage, [first, second])
        #expect(result.outcome == .aligned)
        #expect(result.spans.map(\.cueIndex) == [0, 1])
        #expect(result.spans.map(\.start) == [0, 1])
        #expect(result.spans.map(\.end) == [1, 2])
        #expect(
            result.spans.map(\.sectionUTF16) == [0..<first.utf16.count, (first.utf16.count + 1)..<passage.utf16.count])
        #expect(result.diagnostics.rawBlocks == 1)
        #expect(result.diagnostics.keptBlocks == 1)
        #expect(result.diagnostics.matchedTokens == 8)
    }

    @Test func paragraphBreakAndInlineSplitUseExistingTokenizerRules() throws {
        let section = try AlignmentFixtures.section(
            ["am", "ber birch cedar dawn", "elm fern grove heath"], paragraphs: [0, 0, 1])
        let result = ExactWindowMatcher.align(section: section, window: try ExactWindowFixtures.window([passage]))
        #expect(result.outcome == .aligned)
        #expect(result.spans.count == 1)
        #expect(result.spans[0].startEndpoint == .init(segmentIndex: 0, utf16Offset: 0))
        #expect(result.spans[0].endEndpoint == .init(segmentIndex: 2, utf16Offset: 20))
        #expect(AlignmentFixtures.slice(section, result.spans[0].sectionUTF16) == section.text)
    }

    @Test func normalizedRightTextFromWrongWindowAlignsButIsNotProofOfIdentity() throws {
        let window = try ExactWindowFixtures.window(["unrelated earlier cue", passage], start: 500)
        let result = ExactWindowMatcher.align(section: try AlignmentFixtures.section([passage]), window: window)
        #expect(result.outcome == .aligned)
        #expect(result.spans.map(\.cueIndex) == [1])
        #expect(result.spans[0].start == 501)
        // The caller deliberately chose a wrong historical position; matching cannot detect this.
    }

    @Test func normalizationCompatibilityAndCaseCollisionsAreCandidatesNotIdentity() throws {
        let section = "US May ﬁ １２ ℌ ſ ① Ⅻ"
        let cues = ["us may fi 12 h s 1 xii"]
        let result = try ExactWindowFixtures.align(section, cues)
        #expect(result.outcome == .aligned)
        #expect(result.diagnostics.matchedTokens == 8)
    }

    @Test func wholeCompatibilityKeysContainingSpacesAreInternedWithoutSplitting() throws {
        let text = "ﷺ amber birch cedar dawn elm fern grove"
        let result = try ExactWindowFixtures.align(text, [text])
        #expect(AlignmentTokenizer.key(of: "ﷺ").contains(" "))
        #expect(result.outcome == .aligned)
        #expect(result.diagnostics.matchedTokens == 8)
        // Replacing one compatibility token by several ordinary words is NOT an equal token stream.
        let expanded = AlignmentTokenizer.key(of: "ﷺ") + " amber birch cedar dawn elm fern grove"
        let different = try ExactWindowFixtures.align(text, [expanded])
        #expect(different.spans.isEmpty)
    }

    @Test func accentPreservedWhileCaseAndCanonicalEquivalenceCollide() throws {
        let prefix = "amber birch cedar"
        let suffix = "elm fern grove heath"
        let section = "\(prefix) café \(suffix)"
        for spelling in ["CAFÉ", "cafe\u{301}"] {
            #expect(try ExactWindowFixtures.align(section, ["\(prefix) \(spelling) \(suffix)"]).outcome == .aligned)
        }
        let missingAccent = try ExactWindowFixtures.align(section, ["\(prefix) cafe \(suffix)"])
        #expect(missingAccent.outcome == .rejected(.noReliableAnchor))
        #expect(missingAccent.spans.isEmpty)
    }

    @Test func digitsDoNotBecomeSpokenNumberWords() throws {
        let result = try ExactWindowFixtures.align(
            "amber birch cedar 42 elm fern grove heath", ["amber birch cedar forty-two elm fern grove heath"])
        #expect(result.spans.isEmpty)
        #expect(result.outcome == .rejected(.noReliableAnchor))
    }

    @Test func fixedTurkishAndGreekKeysAreComparedExactly() throws {
        let text = "I İ Σ ς amber birch cedar dawn"
        let equal = try ExactWindowFixtures.align(text, ["i i\u{307} σ σ amber birch cedar dawn"])
        #expect(equal.outcome == .aligned)
        let unequal = try ExactWindowFixtures.align(text, ["i i σ σ amber birch cedar dawn"])
        #expect(unequal.spans.isEmpty)
    }

    @Test func emptyPunctuationHallucinatedRepetitionAndWrongLanguageHaveNoSpans() throws {
        let cases: [[String]] = [
            [], [""], ["… ♪ !!!"], Array(repeating: "Thank you.", count: 30),
            ["rouge bleu vert jaune noir blanc rose brun"], ["漢字かなカナ ไทย"],
        ]
        for cues in cases {
            let result = try ExactWindowFixtures.align(passage, cues)
            #expect(result.spans.isEmpty)
            #expect(result.outcome == .rejected(.noReliableAnchor))
        }
    }

    @Test func repeatedSeedsAloneAreDiagnosticNotAmbiguousCategory() throws {
        let text = Array(repeating: "amber", count: 20).joined(separator: " ")
        let result = try ExactWindowFixtures.align(text, [text])
        #expect(result.diagnostics.ambiguousSeeds > 0)
        #expect(result.diagnostics.rawBlocks == 0)
        #expect(result.diagnostics.droppedConflicts == 0)
        #expect(result.outcome == .rejected(.noReliableAnchor))
    }

    @Test func reorderedEqualBlocksDropBothInsteadOfChoosingOneByPosition() throws {
        let other = ExactWindowFixtures.second
        let result = try ExactWindowFixtures.align(passage + " " + other, [other, passage])
        #expect(result.diagnostics.rawBlocks == 2)
        #expect(result.diagnostics.droppedConflicts == 1)
        #expect(result.diagnostics.keptBlocks == 0)
        #expect(result.outcome == .rejected(.ambiguous))
        #expect(result.spans.isEmpty)
    }

    @Test func independentWholeCueSurvivesDroppingBothEqualCrossingAlternatives() throws {
        let other = ExactWindowFixtures.second
        let independent = "quartz reed sage thyme umber violet willow yew"
        let result = try ExactWindowFixtures.align(
            passage + " " + other + " " + independent, [other, passage, independent])
        #expect(result.outcome == .aligned)
        #expect(result.diagnostics.droppedConflicts == 1)
        #expect(result.diagnostics.keptBlocks == 1)
        #expect(result.spans.map(\.cueIndex) == [2])
        #expect(result.diagnostics.matchedTokens == 8)
    }

    @Test func maximumWeightMonotoneChainKeepsLongerUnconflictedBlock() throws {
        let longer = passage + " quartz reed"
        let shorter = ExactWindowFixtures.second
        let result = try ExactWindowFixtures.align(longer + " " + shorter, [shorter, longer])
        #expect(result.outcome == .aligned)
        #expect(result.spans.map(\.cueIndex) == [1])
        #expect(result.diagnostics.matchedTokens == 10)
        #expect(result.diagnostics.droppedConflicts == 0)
    }

    @Test func equalOverlappingSectionPositionsAreAmbiguousEvenWithoutCrossingOrder() throws {
        // Two unique seeds flank the same repeated interior, yielding equal overlapping section blocks.
        let common = "a b c d e f g h"
        let section = "leftone lefttwo leftthree leftfour \(common) rightone righttwo rightthree rightfour"
        let cues = ["leftone lefttwo leftthree leftfour \(common)", "\(common) rightone righttwo rightthree rightfour"]
        let result = try ExactWindowFixtures.align(section, cues)
        #expect(result.diagnostics.rawBlocks == 2)
        #expect(result.outcome == .rejected(.ambiguous))
        #expect(result.spans.isEmpty)
    }

    @Test func equalOverlappingCuePositionsDropBothSymmetrically() throws {
        let common = "a b c d e f g h"
        let section = "leftone lefttwo leftthree leftfour \(common) \(common) rightone righttwo rightthree rightfour"
        let cue = "leftone lefttwo leftthree leftfour \(common) rightone righttwo rightthree rightfour"
        let result = try ExactWindowFixtures.align(section, [cue])
        #expect(result.outcome == .rejected(.ambiguous))
        #expect(result.spans.isEmpty)
    }

    @Test func insertedDeletedAndAbridgedShortFragmentsDoNotBridgeMismatches() throws {
        let cases = [
            "amber birch cedar changed elm fern grove heath",
            "amber birch cedar elm fern grove heath",
            "amber birch cedar extra dawn elm fern grove heath",
            "elm fern grove heath amber birch cedar dawn",
        ]
        for cue in cases {
            let result = try ExactWindowFixtures.align(passage, [cue])
            #expect(result.spans.isEmpty)
            #expect(result.outcome == .rejected(.noReliableAnchor))
        }
    }

    @Test func partialCueHasRawMatchedTokensButNoWholeCueSpan() throws {
        let result = try ExactWindowFixtures.align(passage, ["before " + passage + " after"])
        #expect(result.diagnostics.rawBlocks == 1)
        #expect(result.diagnostics.matchedTokens == 8)
        #expect(result.diagnostics.keptBlocks == 1)
        #expect(result.spans.isEmpty)
        #expect(result.outcome == .rejected(.noReliableAnchor))
    }

    @Test func tokenlessMiddleCueHasNoSpanButDoesNotBreakExactBlock() throws {
        let first = ExactWindowFixtures.words.prefix(4).joined(separator: " ")
        let second = ExactWindowFixtures.words.suffix(4).joined(separator: " ")
        let result = try ExactWindowFixtures.align(passage, [first, "♪", "", second])
        #expect(result.outcome == .aligned)
        #expect(result.spans.map(\.cueIndex) == [0, 3])
        #expect(result.span(at: 1) == nil)
        #expect(result.span(at: 2) == nil)
        #expect(result.diagnostics.matchedTokens == 8)
    }

    @Test func barrierTokensNeverMatchEachOtherOrBridge() throws {
        for barrier in ["漢", String(repeating: "a", count: 65), String(repeating: "ﷺ", count: 15)] {
            let text = "amber birch cedar \(barrier) elm fern grove heath"
            let result = try ExactWindowFixtures.align(text, [text])
            #expect(result.spans.isEmpty)
            #expect(result.outcome == .rejected(.noReliableAnchor))
        }
    }

    @Test func graphemeSplittingEndIsDroppedNotExtendedIntoNextParagraph() throws {
        let section = try AlignmentFixtures.section([passage, "\u{301}"], paragraphs: [0, 1])
        #expect(!section.isCharacterBoundary(passage.utf16.count))
        let result = ExactWindowMatcher.align(section: section, window: try ExactWindowFixtures.window([passage]))
        #expect(result.diagnostics.matchedTokens == 8)
        #expect(result.spans.isEmpty)
        #expect(result.outcome == .rejected(.noReliableAnchor))
    }

    @Test func graphemeSplittingStartIsDroppedNotSnappedBackwardOverPrepend() throws {
        let text = "\u{600}1 birch cedar dawn elm fern grove heath"
        let section = try AlignmentFixtures.section([text])
        #expect(!section.isCharacterBoundary(1))
        let result = ExactWindowMatcher.align(
            section: section, window: try ExactWindowFixtures.window(["1 birch cedar dawn elm fern grove heath"]))
        #expect(result.diagnostics.matchedTokens == 8)
        #expect(result.spans.isEmpty)
    }

    @Test func unchangedDivAndFootnoteGlueUnderMapsRatherThanInventingWords() throws {
        // No paragraph change: div/li/td-like boundaries and numeric footnotes still concatenate.
        let section = try AlignmentFixtures.section(["amber birch cedar", "dawn elm fern grove heath"])
        let divided = ExactWindowMatcher.align(section: section, window: try ExactWindowFixtures.window([passage]))
        #expect(divided.spans.isEmpty)
        #expect(divided.outcome == .rejected(.noReliableAnchor))
        let footnote = try ExactWindowFixtures.align(
            "amber birch cedar12 dawn elm fern grove heath", [passage])
        #expect(footnote.spans.isEmpty)
        #expect(footnote.outcome == .rejected(.noReliableAnchor))
    }

    @Test func partialCueIsOmittedWhileIndependentWholeCueKeepsItsRealInterval() throws {
        let section = try AlignmentFixtures.section([passage + " " + ExactWindowFixtures.second])
        let window = try ExactWindowFixtures.window(["unmatched " + passage, ExactWindowFixtures.second], gap: 2)
        let result = ExactWindowMatcher.align(section: section, window: window)
        #expect(result.outcome == .aligned)
        #expect(result.diagnostics.matchedTokens == 16)
        #expect(result.spans.map(\.cueIndex) == [1])
        #expect(result.spans[0].start == 3)
        #expect(result.spans[0].end == 4)
        #expect(result.span(at: 0) == nil)
        #expect(result.span(at: 2) == nil)
        #expect(result.span(at: 3)?.cueIndex == 1)
    }

    @Test func sevenTokensAreTooShortButEightCanAlign() throws {
        let short = ExactWindowFixtures.words.prefix(7).joined(separator: " ")
        #expect(try ExactWindowFixtures.align(short, [short]).outcome == .rejected(.noReliableAnchor))
        #expect(try ExactWindowFixtures.align(passage, [passage]).outcome == .aligned)
    }

    @Test func inProcessEqualityIsDeterministicNotAProcessHashSeedStudy() throws {
        let section = try AlignmentFixtures.section([passage + " " + ExactWindowFixtures.second])
        let window = try ExactWindowFixtures.window([passage, ExactWindowFixtures.second])
        let first = ExactWindowMatcher.align(section: section, window: window)
        for _ in 0..<3 {
            let next = ExactWindowMatcher.align(section: section, window: window)
            #expect(next.outcome == first.outcome)
            #expect(next.spans == first.spans)
            #expect(next.diagnostics == first.diagnostics)
        }
    }
}
