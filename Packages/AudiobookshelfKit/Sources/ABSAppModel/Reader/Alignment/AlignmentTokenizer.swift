import Foundation

/// A word-like run of the original section text with a comparison key, or a barrier no key may be joined across.
///
/// `utf16Range` is on the **original** text and on scalar boundaries; it is never derived from the key. Equal keys mean
/// "equal after the documented normalization", which deliberately collides case, compatibility forms and canonical
/// equivalents (`US`/`us`, `ﬁ`/`fi`, full-width forms, `İ`/`i̇`, `ς`/`σ`). Keys are not evidence of the same edition,
/// recording, book position or current playback.
struct AlignmentToken: Sendable, Equatable {
    enum Barrier: Sendable, Equatable {
        /// Contains Han, Kana, Bopomofo, Thai, Lao, Khmer or Myanmar. No locale support is claimed.
        case unsupportedScript
        /// The original run is longer than `AlignmentTokenizer.maxOriginalTokenUnits` (URLs, blobs).
        case overlongToken
        /// The normalized key is longer than `AlignmentTokenizer.maxKeyUnits`.
        case overlongKey
    }

    enum Kind: Sendable, Equatable {
        case word(key: String)
        case barrier(Barrier)
    }

    let utf16Range: Range<Int>
    let kind: Kind
}

/// Deterministic scalar tokenizer and comparison-key normalizer. Pure; unmeasured engineering defaults throughout.
///
/// - A token starts at an alphabetic or numeric scalar (never a combining mark) and continues over alphabetic, numeric
///   and combining-mark scalars, ignorable format scalars (soft hyphen, ZWNJ, ZWJ, word joiner, variation selectors)
///   and one apostrophe (`'`, `’`) directly followed by a token-starting scalar. Whitespace, punctuation, hyphens,
///   symbols, emoji, `U+FFFD`, controls and `U+200B` separate tokens.
/// - Joining uses the original scalars with nothing inserted: an inline split (`T` + `he`) is one token, but a
///   paragraph change *splits* a token. It is only a token break, not a barrier: neighbouring words stay adjacent.
///   `div`/`li`/`td` and footnote markers do not change the paragraph, so `word` + `12` still glues (under-maps, never
///   invents a word).
/// - Unsupported scripts and overlong tokens or keys become barrier tokens; they never join or reject the section.
///   The script list covers the named blocks only (Han, Kana, Bopomofo, Thai, Lao, Khmer, Myanmar); other unspaced
///   scripts are not listed and rely on the length barrier. No locale or language support is claimed.
/// - Key = NFKD → case fold with a fixed `en_US_POSIX` locale (never the user's or system locale) → `ς`→`σ` → NFC,
///   after dropping ignorables and unifying `’` to `'`. Diacritics and digits are kept (`café`≠`cafe`,
///   `42`≠`forty-two`); there is no stemming, numeral, homophone or ASR normalization. Collisions are intentional
///   and not an edition-identity claim.
/// - Keys come from the running OS's Foundation Unicode tables, so they are valid only within one process: never
///   persist them or compare them across devices or OS versions.
/// - Compatibility decomposition can put spaces or punctuation inside a key (`U+FDFA` expands to four words, `⑴` to
///   `(1)`). A future matcher must intern whole keys to integer IDs and never split or join keys on such characters.
/// - A scalar-aligned token end is not always a grapheme boundary: a combining mark in the next paragraph's first text
///   node, or a prepend mark such as `U+0600` before digits, leaves `isCharacterBoundary` false at the token edge. A
///   future span must drop such an endpoint, never extend or snap it. A valid scalar offset is plain coordinate
///   data, not permission to highlight or seek.
enum AlignmentTokenizer {
    static let maxOriginalTokenUnits = 64
    static let maxKeyUnits = 256
    static let maxTokens = 8_192
    /// Total computed key units across the section, so NFKD expansion (up to 18×) stays bounded.
    static let maxTotalKeyUnits = 65_536
    private static let straightApostrophe: Unicode.Scalar = "'"
    private static let foldingLocale = Locale(identifier: "en_US_POSIX")

    enum Failure: Error, Sendable, Equatable {
        case limitExceeded
    }

    /// Tokens in original text order. Throws only when a total cap would be exceeded; never returns a partial list.
    static func tokens(in section: AlignmentSection) throws(Failure) -> [AlignmentToken] {
        let scalars = Array(section.text.unicodeScalars)
        let breaks = section.paragraphBreakOffsets
        var breakIndex = 0
        var tokens: [AlignmentToken] = []
        var totalKeyUnits = 0
        var index = 0
        var offset = 0

        func isParagraphBreak(at position: Int) -> Bool {
            while breakIndex < breaks.count, breaks[breakIndex] < position { breakIndex += 1 }
            return breakIndex < breaks.count && breaks[breakIndex] == position
        }

        while index < scalars.count {
            guard startsToken(scalars[index]) else {
                offset += scalars[index].utf16.count
                index += 1
                continue
            }
            let start = offset
            var body = String.UnicodeScalarView()
            var originalUnits = 0
            var hasUnsupportedScript = false
            var cursor = index
            var end = offset
            scan: while cursor < scalars.count {
                let scalar = scalars[cursor]
                if cursor > index, isParagraphBreak(at: end) { break }
                let unit = scalar.utf16.count
                if isApostrophe(scalar) {
                    guard cursor > index, cursor + 1 < scalars.count, startsToken(scalars[cursor + 1]),
                        !isParagraphBreak(at: end + unit)
                    else { break scan }
                } else if !continuesToken(scalar) {
                    break scan
                }
                hasUnsupportedScript = hasUnsupportedScript || isUnsupportedScript(scalar)
                originalUnits += unit
                if originalUnits <= maxOriginalTokenUnits, !isIgnorable(scalar) {
                    body.append(isApostrophe(scalar) ? straightApostrophe : scalar)
                }
                end += unit
                cursor += 1
            }
            tokens.append(
                try token(
                    range: start..<end, body: body, originalUnits: originalUnits,
                    hasUnsupportedScript: hasUnsupportedScript, totalKeyUnits: &totalKeyUnits))
            guard tokens.count <= maxTokens else { throw .limitExceeded }
            index = cursor
            offset = end
        }
        return tokens
    }

    /// The comparison key of an already-delimited token body (ignorables removed, apostrophes unified).
    static func key(of body: String) -> String {
        body.decomposedStringWithCompatibilityMapping
            .folding(options: .caseInsensitive, locale: foldingLocale)
            .replacingOccurrences(of: "\u{3C2}", with: "\u{3C3}", options: .literal)
            .precomposedStringWithCanonicalMapping
    }

    private static func token(
        range: Range<Int>, body: String.UnicodeScalarView, originalUnits: Int, hasUnsupportedScript: Bool,
        totalKeyUnits: inout Int
    ) throws(Failure) -> AlignmentToken {
        if hasUnsupportedScript { return AlignmentToken(utf16Range: range, kind: .barrier(.unsupportedScript)) }
        if originalUnits > maxOriginalTokenUnits {
            return AlignmentToken(utf16Range: range, kind: .barrier(.overlongToken))
        }
        let normalized = key(of: String(body))
        let keyUnits = normalized.utf16.count
        totalKeyUnits += keyUnits
        guard totalKeyUnits <= maxTotalKeyUnits else { throw .limitExceeded }
        if keyUnits > maxKeyUnits { return AlignmentToken(utf16Range: range, kind: .barrier(.overlongKey)) }
        return AlignmentToken(utf16Range: range, kind: .word(key: normalized))
    }

    private static func isMark(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark: true
        default: false
        }
    }

    private static func isApostrophe(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value == 0x27 || scalar.value == 0x2019
    }

    private static func isIgnorable(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0xAD, 0x200C, 0x200D, 0x2060, 0xFE00...0xFE0F, 0xE0100...0xE01EF: true
        default: false
        }
    }

    private static func startsToken(_ scalar: Unicode.Scalar) -> Bool {
        !isMark(scalar) && (scalar.properties.isAlphabetic || scalar.properties.numericType != nil)
    }

    private static func continuesToken(_ scalar: Unicode.Scalar) -> Bool {
        startsToken(scalar) || isMark(scalar) || isIgnorable(scalar)
    }

    private static func isUnsupportedScript(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0E00...0x0EFF,  // Thai, Lao
            0x1000...0x109F, 0xA9E0...0xA9FF, 0xAA60...0xAA7F,  // Myanmar
            0x1780...0x17FF, 0x19E0...0x19FF,  // Khmer
            0x2E80...0x2FDF, 0x3005, 0x3007, 0x3021...0x3029, 0x3038...0x303B,  // CJK radicals, Han marks
            0x3040...0x30FF, 0x31F0...0x31FF, 0xFF66...0xFF9F,  // Hiragana, Katakana
            0x3100...0x312F, 0x31A0...0x31BF,  // Bopomofo
            0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF,  // Han
            0x20000...0x2FA1F, 0x30000...0x323AF:  // Han extensions
            true
        default: false
        }
    }
}
