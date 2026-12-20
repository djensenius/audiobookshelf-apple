import Foundation
import Testing

@testable import ABSAppModel

@Suite struct AlignmentSectionTests {
    private typealias Section = AlignmentSection

    private func reject(_ texts: [String], paragraphs: [Int]? = nil) -> Section.Rejection? {
        AlignmentFixtures.rejection(AlignmentFixtures.segments(texts, paragraphs: paragraphs))
    }

    private func anchor(_ index: Int, units: Int) -> String {
        let tag = "\(index)"
        return tag + String(repeating: "x", count: units - tag.count)
    }

    // MARK: Bounds, each cap and cap + 1

    @Test func emptyInputAndSegmentCountBounds() throws {
        #expect(AlignmentFixtures.rejection([]) == .noSegments)
        #expect(reject(Array(repeating: "a", count: 129)) == .tooManySegments)
        let full = try AlignmentFixtures.section(Array(repeating: "a", count: 128))
        #expect(full.segments.count == 128)
        #expect(full.segmentBoundaries == Array(0...128))
        #expect(full.utf16Count == 128)
    }

    @Test func textLengthBoundIsInUTF16UnitsAndCumulative() throws {
        let atLimit = try AlignmentFixtures.section([String(repeating: "a", count: 16_384)])
        #expect(atLimit.utf16Count == 16_384)
        #expect(reject([String(repeating: "a", count: 16_385)]) == .textTooLong)
        #expect(reject([String(repeating: "a", count: 100_000)]) == .textTooLong)
        #expect(
            reject([String(repeating: "a", count: 8_192), String(repeating: "a", count: 8_193)]) == .textTooLong)
        // Supplementary-plane scalars are two UTF-16 units each.
        let pairs = try AlignmentFixtures.section([String(repeating: "😀", count: 8_192)])
        #expect(pairs.utf16Count == 16_384)
        #expect(reject([String(repeating: "😀", count: 8_193)]) == .textTooLong)
        #expect(reject([String(repeating: "😀", count: 8_192), "a"]) == .textTooLong)
    }

    @Test func utf8PrefilterBoundaryIsExact() throws {
        // Three UTF-8 bytes per UTF-16 unit is the prefilter's limit: 16,384 euro signs are exactly 49,152 bytes.
        let atLimit = try AlignmentFixtures.section([String(repeating: "\u{20AC}", count: 16_384)])
        #expect(atLimit.utf16Count == 16_384)
        #expect(reject([String(repeating: "\u{20AC}", count: 16_385)]) == .textTooLong)
        // A 2,048-unit anchor is 6,144 bytes but still within its unit limit.
        func segment(euros: Int) -> [Section.Segment] {
            [Section.Segment(text: "a", anchor: String(repeating: "\u{20AC}", count: euros), paragraph: 0)]
        }
        #expect(AlignmentFixtures.rejection(segment(euros: 2_048)) == nil)
        #expect(AlignmentFixtures.rejection(segment(euros: 2_049)) == .anchorTooLong)
    }

    @Test func emptyTextIsRejectedIncludingMidSection() {
        #expect(reject([""]) == .emptyText)
        #expect(reject(["a", "", "b"]) == .emptyText)
    }

    @Test func anchorBoundsAreOpaqueByteExactAndFailClosed() throws {
        let long = Section.Segment(text: "a", anchor: anchor(0, units: 2_048), paragraph: 0)
        #expect(AlignmentFixtures.rejection([long]) == nil)
        let tooLong = Section.Segment(text: "a", anchor: anchor(0, units: 2_049), paragraph: 0)
        #expect(AlignmentFixtures.rejection([tooLong]) == .anchorTooLong)
        #expect(AlignmentFixtures.rejection([Section.Segment(text: "a", anchor: "", paragraph: 0)]) == .emptyAnchor)

        let sixteen = (0..<16).map { Section.Segment(text: "a", anchor: anchor($0, units: 2_048), paragraph: 0) }
        #expect(AlignmentFixtures.rejection(sixteen) == nil)
        let seventeen = sixteen + [Section.Segment(text: "a", anchor: anchor(16, units: 2_048), paragraph: 0)]
        #expect(AlignmentFixtures.rejection(seventeen) == .anchorsTooLong)
        let oneOver = sixteen + [Section.Segment(text: "a", anchor: "x", paragraph: 0)]
        #expect(AlignmentFixtures.rejection(oneOver) == .anchorsTooLong)

        // Anchors are never parsed, so any non-empty opaque string is accepted.
        #expect(AlignmentFixtures.rejection([Section.Segment(text: "a", anchor: "not a cfi", paragraph: 0)]) == nil)
    }

    @Test func duplicateAnchorsAreComparedByBytes() {
        let duplicate = [
            Section.Segment(text: "a", anchor: "same", paragraph: 0),
            Section.Segment(text: "b", anchor: "same", paragraph: 0),
        ]
        #expect(AlignmentFixtures.rejection(duplicate) == .duplicateAnchor)
        // Canonically equivalent or case-different anchors are different bytes, so both are kept.
        let distinct = [
            Section.Segment(text: "a", anchor: "caf\u{E9}", paragraph: 0),
            Section.Segment(text: "b", anchor: "cafe\u{301}", paragraph: 0),
            Section.Segment(text: "c", anchor: "CAF\u{C9}", paragraph: 0),
        ]
        #expect(AlignmentFixtures.rejection(distinct) == nil)
    }

    @Test func paragraphShapeMatchesPreparedSections() throws {
        #expect(reject(["a", "b", "c", "d", "e"], paragraphs: [0, 0, 1, 1, 2]) == nil)
        #expect(reject(["a"], paragraphs: [1]) == .invalidParagraph)
        #expect(reject(["a", "b"], paragraphs: [0, 2]) == .invalidParagraph)
        #expect(reject(["a", "b", "c"], paragraphs: [0, 1, 0]) == .invalidParagraph)
        #expect(reject(["a"], paragraphs: [-1]) == .invalidParagraph)
        let section = try AlignmentFixtures.section(["ab", "cd", "ef", "gh"], paragraphs: [0, 0, 1, 2])
        #expect(section.paragraphBreakOffsets == [4, 6])
    }

    @Test func textIsOriginalConcatenationWithNothingInserted() throws {
        let section = try AlignmentFixtures.section(["Chapter One", "It was", " late"], paragraphs: [0, 1, 1])
        #expect(section.text == "Chapter OneIt was late")
        #expect(section.segmentBoundaries == [0, 11, 17, 22])
    }

    // MARK: Endpoint conversion

    /// "abc" | "😀d" | "é" (e + combining acute): segment lengths 3, 3, 2; the emoji occupies global units 3 and 4.
    private func endpointSection() throws -> AlignmentSection {
        try AlignmentFixtures.section(["abc", "😀d", "e\u{301}"])
    }

    @Test func startEndpointsFollowTheUnitAfterTheCaret() throws {
        let section = try endpointSection()
        #expect(section.segmentBoundaries == [0, 3, 6, 8])
        #expect(section.startEndpoint(atGlobalOffset: 0) == Section.Endpoint(segmentIndex: 0, utf16Offset: 0))
        #expect(section.startEndpoint(atGlobalOffset: 2) == Section.Endpoint(segmentIndex: 0, utf16Offset: 2))
        // A segment-length caret is the next segment's 0.
        #expect(section.startEndpoint(atGlobalOffset: 3) == Section.Endpoint(segmentIndex: 1, utf16Offset: 0))
        #expect(section.startEndpoint(atGlobalOffset: 4) == nil)  // inside the surrogate pair
        #expect(section.startEndpoint(atGlobalOffset: 5) == Section.Endpoint(segmentIndex: 1, utf16Offset: 2))
        #expect(section.startEndpoint(atGlobalOffset: 6) == Section.Endpoint(segmentIndex: 2, utf16Offset: 0))
        #expect(section.startEndpoint(atGlobalOffset: 7) == Section.Endpoint(segmentIndex: 2, utf16Offset: 1))
        #expect(section.startEndpoint(atGlobalOffset: 8) == nil)  // section end has no following unit
        #expect(section.startEndpoint(atGlobalOffset: -1) == nil)
        #expect(section.startEndpoint(atGlobalOffset: 9) == nil)
    }

    @Test func endEndpointsUseTheSegmentOfTheLastIncludedUnit() throws {
        let section = try endpointSection()
        #expect(section.endEndpoint(atGlobalOffset: 0) == nil)
        #expect(section.endEndpoint(atGlobalOffset: 3) == Section.Endpoint(segmentIndex: 0, utf16Offset: 3))
        #expect(section.endEndpoint(atGlobalOffset: 4) == nil)  // inside the surrogate pair
        #expect(section.endEndpoint(atGlobalOffset: 5) == Section.Endpoint(segmentIndex: 1, utf16Offset: 2))
        #expect(section.endEndpoint(atGlobalOffset: 6) == Section.Endpoint(segmentIndex: 1, utf16Offset: 3))
        #expect(section.endEndpoint(atGlobalOffset: 8) == Section.Endpoint(segmentIndex: 2, utf16Offset: 2))
        #expect(section.endEndpoint(atGlobalOffset: 9) == nil)
        #expect(section.endEndpoint(atGlobalOffset: -1) == nil)
    }

    @Test func reverseConversionNormalizesSegmentLengthAndNeverSnaps() throws {
        let section = try endpointSection()
        #expect(section.globalOffset(ofStart: Section.Endpoint(segmentIndex: 0, utf16Offset: 3)) == 3)
        #expect(section.globalOffset(ofStart: Section.Endpoint(segmentIndex: 1, utf16Offset: 3)) == 6)
        #expect(section.globalOffset(ofStart: Section.Endpoint(segmentIndex: 2, utf16Offset: 2)) == nil)  // global end
        #expect(section.globalOffset(ofStart: Section.Endpoint(segmentIndex: 1, utf16Offset: 1)) == nil)  // inside pair
        #expect(section.globalOffset(ofStart: Section.Endpoint(segmentIndex: 0, utf16Offset: 4)) == nil)
        #expect(section.globalOffset(ofStart: Section.Endpoint(segmentIndex: 0, utf16Offset: -1)) == nil)
        #expect(section.globalOffset(ofStart: Section.Endpoint(segmentIndex: 3, utf16Offset: 0)) == nil)
        #expect(section.globalOffset(ofStart: Section.Endpoint(segmentIndex: -1, utf16Offset: 0)) == nil)

        #expect(section.globalOffset(ofEnd: Section.Endpoint(segmentIndex: 0, utf16Offset: 0)) == nil)
        #expect(section.globalOffset(ofEnd: Section.Endpoint(segmentIndex: 0, utf16Offset: 3)) == 3)
        #expect(section.globalOffset(ofEnd: Section.Endpoint(segmentIndex: 1, utf16Offset: 1)) == nil)  // inside pair
        #expect(section.globalOffset(ofEnd: Section.Endpoint(segmentIndex: 1, utf16Offset: 2)) == 5)
        #expect(section.globalOffset(ofEnd: Section.Endpoint(segmentIndex: 2, utf16Offset: 2)) == 8)
        #expect(section.globalOffset(ofEnd: Section.Endpoint(segmentIndex: 0, utf16Offset: 4)) == nil)
        #expect(section.globalOffset(ofEnd: Section.Endpoint(segmentIndex: 3, utf16Offset: 1)) == nil)
    }

    @Test func everyOffsetRoundTripsOrIsInvalid() throws {
        let sections = [
            try endpointSection(),
            try AlignmentFixtures.section(["👨", "\u{200D}👩", "x", "😀😀"]),
            try AlignmentFixtures.section(Array(repeating: "ab😀", count: 128)),
        ]
        for section in sections {
            for offset in -1...(section.utf16Count + 1) {
                let isScalar = offset >= 0 && offset <= section.utf16Count && section.isScalarBoundary(offset)
                if let start = section.startEndpoint(atGlobalOffset: offset) {
                    #expect(isScalar && offset < section.utf16Count)
                    #expect(section.globalOffset(ofStart: start) == offset)
                } else {
                    #expect(!isScalar || offset == section.utf16Count)
                }
                if let end = section.endEndpoint(atGlobalOffset: offset) {
                    #expect(isScalar && offset > 0)
                    #expect(end.utf16Offset >= 1)
                    #expect(section.globalOffset(ofEnd: end) == offset)
                } else {
                    #expect(!isScalar || offset == 0)
                }
            }
        }
    }

    // MARK: Scalar and Character boundary knowledge

    @Test func characterBoundariesDifferFromScalarBoundariesAcrossSegments() throws {
        let combining = try AlignmentFixtures.section(["e", "\u{301}x"])
        #expect((0...3).map(combining.isScalarBoundary) == [true, true, true, true])
        #expect((0...3).map(combining.isCharacterBoundary) == [true, false, true, true])

        // A ZWJ sequence split over two text nodes is one Character 5 units long.
        let family = try AlignmentFixtures.section(["👨", "\u{200D}👩"])
        #expect((0...5).map(family.isScalarBoundary) == [true, false, true, true, false, true])
        #expect((0...5).map(family.isCharacterBoundary) == [true, false, false, false, false, true])

        // Offsets outside the section are not boundaries.
        #expect(!family.isScalarBoundary(-1))
        #expect(!family.isCharacterBoundary(6))
    }
}
