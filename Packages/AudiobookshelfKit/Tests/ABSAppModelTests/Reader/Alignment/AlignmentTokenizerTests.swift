import Foundation
import Testing

@testable import ABSAppModel

/// Original synthetic fixtures only. Unicode folding assertions depend on Foundation's NFKD/fold behavior and pin the
/// documented collisions; they say nothing about locale or edition support.
@Suite struct AlignmentTokenizerTests {
    private typealias Fixtures = AlignmentFixtures

    // MARK: Paragraphs, inline joins and documented gluing limits

    @Test func paragraphChangeSplitsTokensAndInlineJoinKeepsThem() throws {
        // Compact XHTML: a heading directly followed by a paragraph has no whitespace between the text nodes.
        let compact = ["Chapter One", "It was late"]
        #expect(try Fixtures.words(compact, paragraphs: [0, 1]) == ["Chapter", "One", "It", "was", "late"])
        #expect(try Fixtures.words(compact, paragraphs: [0, 0]) == ["Chapter", "OneIt", "was", "late"])
        #expect(try Fixtures.words(["ab", "cd"], paragraphs: [0, 1]) == ["ab", "cd"])
        // Drop cap: an inline element inside one paragraph joins.
        let dropCap = try Fixtures.section(["T", "he end"], paragraphs: [0, 0])
        let tokens = try AlignmentTokenizer.tokens(in: dropCap)
        #expect(tokens.map(\.utf16Range) == [0..<3, 4..<7])
        #expect(try Fixtures.keys(["T", "he end"]) == ["the", "end"])
    }

    @Test func apostropheNeverJoinsAcrossAParagraphChange() throws {
        #expect(try Fixtures.words(["don'", "t"], paragraphs: [0, 1]) == ["don", "t"])
        #expect(try Fixtures.words(["don", "'t"], paragraphs: [0, 1]) == ["don", "t"])
        #expect(try Fixtures.words(["don'", "t"], paragraphs: [0, 0]) == ["don't"])
    }

    @Test func blockMarkupWithoutAParagraphChangeStillGluesAndUnderMaps() throws {
        // div/li/td/footnote markers do not change `paragraph`, so adjacent text nodes glue. This only loses matches.
        #expect(try Fixtures.words(["alpha", "beta"], paragraphs: [0, 0]) == ["alphabeta"])
        #expect(try Fixtures.words(["word", "12"], paragraphs: [0, 0]) == ["word12"])
        #expect(try Fixtures.words(["word", " 12"], paragraphs: [0, 0]) == ["word", "12"])
        #expect(
            try Fixtures.words(["Heading", "Body", "Next"], paragraphs: [0, 1, 2]) == ["Heading", "Body", "Next"])
    }

    @Test func whitespacePunctuationAndSymbolsOnlyProduceNoTokens() throws {
        #expect(try Fixtures.words([" ", "\n\t", "\u{A0}"], paragraphs: [0, 1, 1]).isEmpty)
        #expect(try Fixtures.words(["...!?—–-", "\u{201C}\u{201D}"]).isEmpty)
        #expect(try Fixtures.words(["♪ 😀 \u{FFFD}"]).isEmpty)
    }

    // MARK: Separators and joiners

    @Test func separatorsAndTokenContinuations() throws {
        #expect(try Fixtures.words(["quick-brown well\u{2014}known"]) == ["quick", "brown", "well", "known"])
        #expect(try Fixtures.words(["a\u{200B}b a\u{FFFD}b a\u{7}b"]) == ["a", "b", "a", "b", "a", "b"])
        #expect(
            try Fixtures.words(["fox\u{2019}s fox's rock 'n' roll 'quoted'"])
                == ["fox\u{2019}s", "fox's", "rock", "n", "roll", "quoted"])
        #expect(try Fixtures.keys(["fox\u{2019}s fox's"]) == ["fox's", "fox's"])
        #expect(try Fixtures.words(["co\u{AD}op co\u{200D}op"]) == ["co\u{AD}op", "co\u{200D}op"])
        #expect(try Fixtures.keys(["co\u{AD}op co\u{200C}op coop"]) == Array(repeating: "coop", count: 3))
        // A combining mark after a separator does not start a token.
        #expect(try Fixtures.words([" \u{301}x"]) == ["x"])
        #expect(try Fixtures.words(["42 times"]) == ["42", "times"])
    }

    @Test func emojiSeparateWithoutSplittingSurrogatePairs() throws {
        let section = try Fixtures.section(["go😀now 𐐀𐐁 end"])
        let tokens = try AlignmentTokenizer.tokens(in: section)
        #expect(tokens.map(\.utf16Range) == [0..<2, 4..<7, 8..<12, 13..<16])
        #expect(tokens.allSatisfy { section.isScalarBoundary($0.utf16Range.lowerBound) })
        #expect(tokens.allSatisfy { section.isScalarBoundary($0.utf16Range.upperBound) })
        // Supplementary-plane letters are one token; only the scalar count of the key is pinned.
        guard case .word(let key) = tokens[2].kind else {
            Issue.record("expected a word token")
            return
        }
        #expect(key.unicodeScalars.count == 2)
    }

    @Test func combiningMarksAndSplitTextNodesStayInTheirToken() throws {
        #expect(try Fixtures.keys(["caf", "e\u{301} au"]) == ["caf\u{E9}", "au"])
        #expect(try Fixtures.words(["caf", "e\u{301}"]).count == 1)
        #expect(try Fixtures.words(["e\u{301}\u{301}x"]) == ["e\u{301}\u{301}x"])
    }

    // MARK: Keys: documented collisions and non-collisions

    @Test func caseCompatibilityAndCanonicalFormsCollideOnPurpose() {
        let key = AlignmentTokenizer.key(of:)
        #expect(key("US") == key("us"))
        #expect(key("May") == key("may"))
        #expect(key("\u{FB01}ne") == key("fine"))
        #expect(key("\u{FF21}\u{FF22}\u{FF23}") == key("abc"))
        #expect(key("caf\u{E9}") == key("cafe\u{301}"))
        #expect(key("CAF\u{C9}") == key("caf\u{E9}"))
    }

    @Test func accentsAndDigitsAreNeverFolded() throws {
        let key = AlignmentTokenizer.key(of:)
        #expect(key("caf\u{E9}") != key("cafe"))
        #expect(key("na\u{EF}ve") != key("naive"))
        #expect(try Fixtures.keys(["42"]) != Fixtures.keys(["forty-two"]))
        #expect(try Fixtures.keys(["forty-two"]) == ["forty", "two"])
        #expect(try Fixtures.keys(["1 one 2 two"]) == ["1", "one", "2", "two"])
    }

    @Test func localeFreeFoldingTurkishIAndGreekSigma() {
        let key = AlignmentTokenizer.key(of:)
        // `I` folds to `i` regardless of locale; dotted capital İ decomposes to I + combining dot above.
        #expect(key("ISTANBUL") == key("istanbul"))
        #expect(key("\u{130}stanbul") == key("i\u{307}stanbul"))
        #expect(key("\u{130}STANBUL") != key("ISTANBUL"))
        #expect(key("\u{131}") != key("i"))
        // Capital, medial and final sigma share one key.
        #expect(key("\u{3A3}\u{39F}\u{3A6}\u{39F}\u{3A3}") == key("\u{3C3}\u{3BF}\u{3C6}\u{3BF}\u{3C2}"))
        #expect(key("\u{3C3}\u{3BF}\u{3C6}\u{3BF}\u{3C3}") == key("\u{3C3}\u{3BF}\u{3C6}\u{3BF}\u{3C2}"))
    }

    // MARK: Barriers and caps

    @Test func unsupportedScriptsAndOverlongTokensAreBarriersNotRejections() throws {
        func kinds(_ text: String) throws -> [AlignmentToken.Kind] {
            try AlignmentTokenizer.tokens(in: Fixtures.section([text])).map(\.kind)
        }
        let barrier = AlignmentToken.Kind.barrier(.unsupportedScript)
        #expect(try kinds("\u{65E5}\u{672C}\u{8A9E}") == [barrier])
        #expect(try kinds("\u{3072}\u{3089}\u{304C}\u{306A} \u{30AB}\u{30BF}") == [barrier, barrier])
        #expect(try kinds("\u{E2A}\u{E27}\u{E31}\u{E2A}\u{E14}\u{E35}") == [barrier])
        #expect(try kinds("before \u{65E5}\u{672C} after") == [.word(key: "before"), barrier, .word(key: "after")])
        // A mixed run never joins across the script change: it is one barrier over the whole run.
        let section = try Fixtures.section(["ab\u{65E5}cd ef"])
        let tokens = try AlignmentTokenizer.tokens(in: section)
        #expect(tokens.map(\.utf16Range) == [0..<5, 6..<8])
        #expect(tokens.map(\.kind) == [barrier, .word(key: "ef")])
    }

    @Test func tokenAndKeyLengthCaps() throws {
        func kinds(_ text: String) throws -> [AlignmentToken.Kind] {
            try AlignmentTokenizer.tokens(in: Fixtures.section([text])).map(\.kind)
        }
        #expect(try kinds(String(repeating: "a", count: 64)) == [.word(key: String(repeating: "a", count: 64))])
        #expect(try kinds(String(repeating: "a", count: 65)) == [.barrier(.overlongToken)])
        #expect(
            try kinds("https://example.test/" + String(repeating: "x", count: 100)) == [
                .word(key: "https"), .word(key: "example"), .word(key: "test"), .barrier(.overlongToken),
            ])
        // U+FDFA normalizes to 18 units under NFKD: 14 of them fit the 256-unit key cap, 15 do not.
        let fits = try AlignmentTokenizer.tokens(in: Fixtures.section([String(repeating: "\u{FDFA}", count: 14)]))
        guard case .word(let key) = fits[0].kind else {
            Issue.record("expected a word token")
            return
        }
        #expect(key.utf16.count == 252)
        #expect(try kinds(String(repeating: "\u{FDFA}", count: 15)) == [.barrier(.overlongKey)])
        // 128 inline-joined one-letter nodes make one overlong token; with paragraph breaks they are 128 tokens.
        let letters = Array(repeating: "x", count: 128)
        #expect(try Fixtures.words(letters, paragraphs: Array(repeating: 0, count: 128)).count == 1)
        #expect(try Fixtures.words(letters, paragraphs: Array(0..<128)).count == 128)
    }

    @Test func totalKeyUnitCapFailsClosedBeforeBlowingUp() throws {
        let blob = String(repeating: "\u{FDFA}", count: 14) + " "
        let section = try Fixtures.section([String(repeating: blob, count: 1_000)])
        #expect(throws: AlignmentTokenizer.Failure.limitExceeded) { try AlignmentTokenizer.tokens(in: section) }
        // 100 such tokens are 25,200 key units, well within the 65,536 total.
        let small = try Fixtures.section([String(repeating: blob, count: 100)])
        #expect(try AlignmentTokenizer.tokens(in: small).count == 100)
    }

    @Test func tokenCapBoundaryWithoutParagraphSplitsIsAccepted() throws {
        let section = try Fixtures.section(["a" + String(repeating: " a", count: 8_191)])
        #expect(section.utf16Count == 16_383)
        #expect(try AlignmentTokenizer.tokens(in: section).count == AlignmentTokenizer.maxTokens)
    }

    @Test func paragraphSplitsReachTheTokenCapAndFailClosed() throws {
        // A paragraph change splits words without a separator unit: 8,191 + 2 tokens in 16,384 units.
        let first = "a" + String(repeating: " a", count: 8_190)
        let section = try Fixtures.section([first, "a a"], paragraphs: [0, 1])
        #expect(section.utf16Count == 16_384)
        #expect(throws: AlignmentTokenizer.Failure.limitExceeded) { try AlignmentTokenizer.tokens(in: section) }
    }

    @Test func tokenEdgesNeedNotBeCharacterBoundaries() throws {
        // A combining mark starting the next paragraph's text node cannot join the token before it.
        let combining = try Fixtures.section(["cafe", "\u{301}x"], paragraphs: [0, 1])
        #expect(try AlignmentTokenizer.tokens(in: combining).map(\.utf16Range) == [0..<4, 5..<6])
        #expect(combining.isScalarBoundary(4))
        #expect(!combining.isCharacterBoundary(4))
        // A prepend mark (Arabic number sign) is a separator but forms one grapheme with the digit after it.
        let prepend = try Fixtures.section(["\u{600}123"])
        #expect(try AlignmentTokenizer.tokens(in: prepend).map(\.utf16Range) == [1..<4])
        #expect(prepend.isScalarBoundary(1))
        #expect(!prepend.isCharacterBoundary(1))
    }

    // MARK: Reversibility, ordering and determinism

    private static let mixedFixture = [
        "Caf", "e\u{301} 👨", "\u{200D}👩 fox\u{2019}s ", "\u{FB01}ne \u{65E5}\u{672C} naïve",
        " ﷺ 42x ΣΟΦΟΣ \u{130}stanbul co\u{AD}op 😀 end.",
    ]

    @Test func everyTokenSlicesToValidOriginalTextAndRetokenizesToTheSameKey() throws {
        let section = try Fixtures.section(Self.mixedFixture, paragraphs: [0, 0, 1, 1, 2])
        let tokens = try AlignmentTokenizer.tokens(in: section)
        #expect(tokens.count >= 10)
        var previousEnd = 0
        for token in tokens {
            let range = token.utf16Range
            #expect(range.lowerBound >= previousEnd && range.lowerBound < range.upperBound)
            previousEnd = range.upperBound
            #expect(section.isScalarBoundary(range.lowerBound) && section.isScalarBoundary(range.upperBound))
            guard case .word(let key) = token.kind else { continue }
            let slice = Fixtures.slice(section, range)
            let again = try AlignmentTokenizer.tokens(in: Fixtures.section([slice]))
            #expect(again.map(\.kind) == [.word(key: key)])
            #expect(again.map(\.utf16Range) == [0..<slice.utf16.count])
        }
    }

    @Test func tokenizingIsDeterministicAndPositionOrdered() throws {
        let section = try Fixtures.section(Self.mixedFixture, paragraphs: [0, 0, 1, 1, 2])
        let first = try AlignmentTokenizer.tokens(in: section)
        for _ in 0..<20 { #expect(try AlignmentTokenizer.tokens(in: section) == first) }
        #expect(first.map(\.utf16Range.lowerBound) == first.map(\.utf16Range.lowerBound).sorted())
    }

    @Test func fullSectionOf128SegmentsKeepsGlobalRanges() throws {
        let section = try Fixtures.section(Array(repeating: "alpha ", count: 128), paragraphs: Array(0..<128))
        let tokens = try AlignmentTokenizer.tokens(in: section)
        #expect(tokens.count == 128)
        #expect(tokens.map(\.utf16Range.lowerBound) == (0..<128).map { $0 * 6 })
        #expect(tokens.allSatisfy { $0.utf16Range.count == 5 })
    }
}
