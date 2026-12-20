import Foundation

@testable import ABSAppModel

/// Original synthetic text only; no user books, audio or recognized speech.
enum AlignmentFixtures {
    /// Segments with distinct opaque anchors; paragraph defaults to 0 for every segment.
    static func segments(_ texts: [String], paragraphs: [Int]? = nil) -> [AlignmentSection.Segment] {
        texts.enumerated().map { index, text in
            AlignmentSection.Segment(text: text, anchor: "anchor-\(index)", paragraph: paragraphs?[index] ?? 0)
        }
    }

    static func section(_ texts: [String], paragraphs: [Int]? = nil) throws -> AlignmentSection {
        try AlignmentSection(segments: segments(texts, paragraphs: paragraphs))
    }

    static func rejection(_ segments: [AlignmentSection.Segment]) -> AlignmentSection.Rejection? {
        do throws(AlignmentSection.Rejection) {
            _ = try AlignmentSection(segments: segments)
            return nil
        } catch {
            return error
        }
    }

    /// The original text covered by a UTF-16 range that is on scalar boundaries.
    static func slice(_ section: AlignmentSection, _ range: Range<Int>) -> String {
        let utf16 = section.text.utf16
        let start = utf16.index(utf16.startIndex, offsetBy: range.lowerBound)
        let end = utf16.index(utf16.startIndex, offsetBy: range.upperBound)
        return String(section.text.unicodeScalars[start..<end])
    }

    /// Original text of every token, barriers included, in order.
    static func words(_ texts: [String], paragraphs: [Int]? = nil) throws -> [String] {
        let section = try section(texts, paragraphs: paragraphs)
        return try AlignmentTokenizer.tokens(in: section).map { slice(section, $0.utf16Range) }
    }

    static func keys(_ texts: [String], paragraphs: [Int]? = nil) throws -> [String] {
        try AlignmentTokenizer.tokens(in: section(texts, paragraphs: paragraphs)).compactMap { token -> String? in
            guard case .word(let key) = token.kind else { return nil }
            return key
        }
    }
}
