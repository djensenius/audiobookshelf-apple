import Foundation

/// Bounded, immutable, historical ebook text with opaque per-node anchors.
///
/// The shape mirrors one prepared EPUB section (≤128 text nodes, ≤16,384 UTF-16 units) but is a separate package value.
/// It is *not* `Codable`, carries no provenance and grants no authority to highlight, seek or identify an edition or
/// narration. Anchors are opaque bytes: they are never parsed, only compared byte for byte. The section and its
/// segments are deliberately not `Equatable`: Swift `String ==` is canonical equivalence, which would contradict the
/// byte-exact anchor uniqueness below, so no whole-value equality is offered.
///
/// Original text is the concatenation of the segment texts with **no inserted separators**. Every offset in this file
/// is an original UTF-16 offset on a Unicode scalar boundary; conversions never snap to a nearby position.
struct AlignmentSection: Sendable {
    static let maxSegments = 128
    static let maxTextUnits = 16_384
    static let maxAnchorUnits = 2_048
    static let maxTotalAnchorUnits = 32_768

    struct Segment: Sendable {
        let text: String
        /// Opaque; the package never parses it.
        let anchor: String
        /// Presentation grouping. The first segment is 0 and each next value is the previous one or one more.
        let paragraph: Int
    }

    enum Rejection: Error, Sendable, Equatable {
        case noSegments, tooManySegments, emptyText, textTooLong
        case emptyAnchor, anchorTooLong, anchorsTooLong, duplicateAnchor
        case invalidParagraph
    }

    /// Position inside one segment, in UTF-16 units. Pure data; not a live DOM position.
    struct Endpoint: Sendable, Equatable {
        let segmentIndex: Int
        let utf16Offset: Int
    }

    let segments: [Segment]
    /// The original text: segment texts concatenated, nothing inserted.
    let text: String
    let utf16Count: Int
    /// Global UTF-16 offsets where a segment begins, plus `utf16Count` as the final element.
    let segmentBoundaries: [Int]
    /// Global offsets where the paragraph value changes; tokenization breaks tokens here.
    let paragraphBreakOffsets: [Int]
    private let scalarBoundaries: [Int]
    private let characterBoundaries: [Int]

    /// Validates before joining or scanning: segment count first, then each text and anchor with an early stop at
    /// the limit plus one unit, so oversized input is never fully measured or concatenated.
    init(segments: [Segment]) throws(Rejection) {
        guard !segments.isEmpty else { throw .noSegments }
        guard segments.count <= Self.maxSegments else { throw .tooManySegments }
        var boundaries = [0]
        var paragraphBreaks: [Int] = []
        var offset = 0
        var anchorUnits = 0
        var previousParagraph = 0
        var seenAnchors = Set<[UInt8]>()
        for (index, segment) in segments.enumerated() {
            guard let textUnits = Self.boundedUTF16Count(segment.text, limit: Self.maxTextUnits - offset) else {
                throw .textTooLong
            }
            guard textUnits > 0 else { throw .emptyText }
            guard let anchorCount = Self.boundedUTF16Count(segment.anchor, limit: Self.maxAnchorUnits) else {
                throw .anchorTooLong
            }
            guard anchorCount > 0 else { throw .emptyAnchor }
            anchorUnits += anchorCount
            guard anchorUnits <= Self.maxTotalAnchorUnits else { throw .anchorsTooLong }
            guard seenAnchors.insert(Array(segment.anchor.utf8)).inserted else { throw .duplicateAnchor }
            let maximumParagraph = previousParagraph + (index == 0 ? 0 : 1)
            guard segment.paragraph >= previousParagraph, segment.paragraph <= maximumParagraph else {
                throw .invalidParagraph
            }
            if index > 0, segment.paragraph != previousParagraph { paragraphBreaks.append(offset) }
            previousParagraph = segment.paragraph
            offset += textUnits
            boundaries.append(offset)
        }
        let joined = segments.map(\.text).joined()
        var scalarOffsets: [Int] = []
        var scalarOffset = 0
        for scalar in joined.unicodeScalars {
            scalarOffsets.append(scalarOffset)
            scalarOffset += scalar.utf16.count
        }
        scalarOffsets.append(scalarOffset)
        var characterOffsets: [Int] = []
        var characterOffset = 0
        for character in joined {
            characterOffsets.append(characterOffset)
            characterOffset += character.utf16.count
        }
        characterOffsets.append(characterOffset)
        self.segments = segments
        self.text = joined
        self.utf16Count = offset
        self.segmentBoundaries = boundaries
        self.paragraphBreakOffsets = paragraphBreaks
        self.scalarBoundaries = scalarOffsets
        self.characterBoundaries = characterOffsets
    }

    /// Whether `offset` (0 through `utf16Count`) is not inside a surrogate pair.
    func isScalarBoundary(_ offset: Int) -> Bool {
        Self.contains(offset, in: scalarBoundaries)
    }

    /// Whether `offset` (0 through `utf16Count`) begins or ends a grapheme cluster of the original text. A scalar
    /// boundary can still split a cluster, e.g. a combining mark or a ZWJ continuation placed in the next text node.
    func isCharacterBoundary(_ offset: Int) -> Bool {
        Self.contains(offset, in: characterBoundaries)
    }

    /// Start (caret-before-unit) endpoint for a global offset: the segment holding the unit that follows the caret, so
    /// a segment-length position normalizes to the next segment's 0. The section end and offsets inside a surrogate
    /// pair have no following unit and return nil.
    func startEndpoint(atGlobalOffset offset: Int) -> Endpoint? {
        guard offset >= 0, offset < utf16Count, isScalarBoundary(offset) else { return nil }
        let index = Self.insertionPoint(of: offset, in: segmentBoundaries) - 1
        return Endpoint(segmentIndex: index, utf16Offset: offset - segmentBoundaries[index])
    }

    /// Exclusive end endpoint for a global offset, in the segment holding the last included unit (offset ≥ 1).
    func endEndpoint(atGlobalOffset offset: Int) -> Endpoint? {
        guard offset > 0, offset <= utf16Count, isScalarBoundary(offset) else { return nil }
        let index = Self.insertionPoint(of: offset - 1, in: segmentBoundaries) - 1
        return Endpoint(segmentIndex: index, utf16Offset: offset - segmentBoundaries[index])
    }

    /// Inverse of `startEndpoint`. Accepts `0...segmentLength` (a segment-length caret is the next segment's 0) and
    /// returns nil at the section end, inside a surrogate pair or for an out-of-range endpoint.
    func globalOffset(ofStart endpoint: Endpoint) -> Int? {
        guard let length = segmentLength(at: endpoint.segmentIndex), (0...length).contains(endpoint.utf16Offset) else {
            return nil
        }
        let global = segmentBoundaries[endpoint.segmentIndex] + endpoint.utf16Offset
        return startEndpoint(atGlobalOffset: global) == nil ? nil : global
    }

    /// Inverse of `endEndpoint`: `1...segmentLength` only, never inside a surrogate pair.
    func globalOffset(ofEnd endpoint: Endpoint) -> Int? {
        guard let length = segmentLength(at: endpoint.segmentIndex), (1...length).contains(endpoint.utf16Offset) else {
            return nil
        }
        let global = segmentBoundaries[endpoint.segmentIndex] + endpoint.utf16Offset
        return isScalarBoundary(global) ? global : nil
    }

    private func segmentLength(at index: Int) -> Int? {
        segments.indices.contains(index) ? segmentBoundaries[index + 1] - segmentBoundaries[index] : nil
    }

    /// UTF-16 length, or nil when it exceeds `limit`; stops at `limit + 1` units. UTF-16 units are at least a third of
    /// the UTF-8 bytes, so grossly oversized strings are rejected without iterating.
    private static func boundedUTF16Count(_ string: String, limit: Int) -> Int? {
        guard limit >= 0, string.utf8.count <= limit * 3 else { return nil }
        var count = 0
        for _ in string.utf16 {
            count += 1
            if count > limit { return nil }
        }
        return count
    }

    /// First index whose element is greater than `value` in a sorted array.
    private static func insertionPoint(of value: Int, in sorted: [Int]) -> Int {
        var low = 0
        var high = sorted.count
        while low < high {
            let middle = (low + high) / 2
            if sorted[middle] <= value { low = middle + 1 } else { high = middle }
        }
        return low
    }

    private static func contains(_ value: Int, in sorted: [Int]) -> Bool {
        let point = insertionPoint(of: value, in: sorted)
        return point > 0 && sorted[point - 1] == value
    }
}
