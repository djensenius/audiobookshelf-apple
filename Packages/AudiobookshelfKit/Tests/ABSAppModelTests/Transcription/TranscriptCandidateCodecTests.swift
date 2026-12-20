import ABSPlayback
import Foundation
import Testing

@testable import ABSAppModel

@Suite struct TranscriptCandidateCodecTests {
    typealias CodecError = TranscriptCandidateCodecError
    static let id = UUID(uuid: (0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15))
    static let prelude = Data([65, 66, 83, 84, 82, 67, 1, 0])

    static func limits(tracks: Int = 3, text: Int = 64, segments: Int = 8, trackText: Int = 128) throws
        -> TranscriptCandidateLimits
    {
        try .init(
            maxTracks: tracks, maxSegmentTextBytes: text, maxSegmentsPerTrack: segments, maxTrackTextBytes: trackText)
    }
    static func header(tracks: Int = 1, item: String = "item", episode: String? = nil, locale: String = "en-US")
        -> TranscriptCandidateHeader
    {
        .init(candidateID: id, itemID: item, episodeID: episode, localeIdentifier: locale, trackCount: tracks)
    }
    static func track(_ index: Int = 0, start: Double = 0, duration: Double = 1, end: Double = 1)
        -> TranscriptCandidateTrack
    {
        .init(sourceIndex: index, start: start, duration: duration, playbackEnd: end)
    }
    static func run(_ text: String = "x", _ start: Double = 0, _ end: Double = 1) -> TimedTranscriptRun {
        .init(text: text, start: start, end: end)
    }
    static func integer<T: FixedWidthInteger>(_ value: T) -> Data {
        Data((0..<MemoryLayout<T>.size).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
    }
    static func doubles(_ values: Double...) -> Data {
        values.reduce(into: Data()) { $0.append(integer($1.bitPattern)) }
    }
    static func frame(_ kind: UInt8, _ payload: Data, length: UInt32? = nil) -> Data {
        Data([kind]) + integer(length ?? UInt32(payload.count)) + payload
    }
    static func rawTrack(_ index: UInt32 = 0, start: Double = 0, duration: Double = 1, end: Double = 1) -> Data {
        frame(2, integer(index) + doubles(start, duration, end))
    }
    static func rawSegment(_ text: Data = Data([120]), start: Double = 0, end: Double = 1) -> Data {
        frame(3, doubles(start, end) + text)
    }
    static func rawTrackEnd(_ index: UInt32 = 0, count: UInt64 = 0, bytes: UInt64 = 0) -> Data {
        frame(4, integer(index) + integer(count) + integer(bytes))
    }
    static func rawEnd(_ tracks: UInt32 = 1, count: UInt64 = 0) -> Data {
        frame(5, integer(tracks) + integer(count))
    }
    static func rawHeader(
        tracks: UInt32 = 1, item: Data = Data("item".utf8), episode: Data? = nil, locale: Data = Data("en-US".utf8),
        flag: UInt8? = nil
    ) -> Data {
        var payload = Data((0..<16).map { UInt8($0) }) + integer(tracks) + integer(UInt16(item.count)) + item
        payload.append(flag ?? (episode == nil ? 0 : 1))
        if let episode { payload += integer(UInt16(episode.count)) + episode }
        payload.append(UInt8(locale.count))
        payload += locale
        return frame(1, payload)
    }
    static func decode(_ data: Data, limits: TranscriptCandidateLimits? = nil) throws -> (
        [TranscriptCandidateRecord], TranscriptCandidateSummary
    ) {
        var decoder = TranscriptCandidateDecoder(limits: try limits ?? Self.limits())
        var records: [TranscriptCandidateRecord] = []
        try decoder.consume(data) { records.append($0) }
        return (records, try decoder.finish())
    }
    static func rejects(_ data: Data, _ error: CodecError, limits: TranscriptCandidateLimits? = nil) throws {
        var decoder = TranscriptCandidateDecoder(limits: try limits ?? Self.limits())
        #expect(throws: error) { try decoder.consume(data) { _ in } }
        #expect(throws: CodecError.failed) { try decoder.consume(Data()) { _ in } }
        #expect(throws: CodecError.failed) { try decoder.finish() }
    }
    static func fixture() throws -> (Data, [TranscriptCandidateRecord], TranscriptCandidateSummary) {
        let header = Self.header(tracks: 3, episode: "episode")
        let tracks = [track(0, duration: 0, end: 0), track(1, start: 10, duration: 2, end: 10), track(2)]
        let runs = [run("", -0.0, 1), run("e\u{301}👩‍🚀\u{0}\u{feff}", 1, 3)]
        var encoder = try TranscriptCandidateEncoder(header: header, limits: limits())
        var bytes = try encoder.begin()
        var records: [TranscriptCandidateRecord] = [.header(header)]
        for track in tracks {
            bytes += try encoder.beginTrack(track)
            records.append(.trackBegin(track))
            var textBytes: UInt64 = 0
            if track.sourceIndex != 0 {
                for run in runs {
                    bytes += try encoder.append(run)
                    records.append(
                        .segment(.init(sourceIndex: track.sourceIndex, start: run.start, end: run.end, text: run.text)))
                    textBytes += UInt64(run.text.utf8.count)
                }
            }
            bytes += try encoder.endTrack()
            records.append(
                .trackEnd(
                    sourceIndex: track.sourceIndex, segments: track.sourceIndex == 0 ? 0 : 2, textBytes: textBytes))
        }
        let (end, summary) = try encoder.end()
        bytes += end
        records.append(.end(summary))
        return (bytes, records, summary)
    }

    @Test func roundTripKeepsEmptySkippedPastPlacementUnicodeAndNegativeZero() throws {
        let (bytes, expected, summary) = try Self.fixture()
        let (records, actual) = try Self.decode(bytes)
        #expect(records == expected)
        #expect(actual == summary)
        #expect(
            Array(bytes.prefix(29))
                == Array(
                    (Self.prelude + Data([1]) + Self.integer(UInt32(42)) + Data((0..<16).map { UInt8($0) })).prefix(29))
        )
        let segments = records.compactMap { record -> TimedTranscript.Segment? in
            if case .segment(let segment) = record { return segment }; return nil
        }
        #expect(segments[0].start.bitPattern == (-0.0 as Double).bitPattern)
        #expect(segments[0].text.isEmpty)
        #expect(Array(segments[1].text.utf8) == Array("e\u{301}👩‍🚀\u{0}\u{feff}".utf8))
    }

    @Test func everySplitSingleBytesAndEveryProperPrefix() throws {
        let (bytes, expected, summary) = try Self.fixture()
        for split in 0...bytes.count {
            var decoder = TranscriptCandidateDecoder(limits: try Self.limits())
            var records: [TranscriptCandidateRecord] = []
            try decoder.consume(bytes.prefix(split)) { records.append($0) }
            try decoder.consume(bytes.dropFirst(split)) { records.append($0) }
            #expect(records == expected)
            #expect(try decoder.finish() == summary)
        }
        var decoder = TranscriptCandidateDecoder(limits: try Self.limits())
        var records: [TranscriptCandidateRecord] = []
        for byte in bytes { try decoder.consume(Data([byte])) { records.append($0) } }
        #expect(records == expected)
        #expect(try decoder.finish() == summary)
        for length in 0..<bytes.count {
            var prefix = TranscriptCandidateDecoder(limits: try Self.limits())
            var ended = false
            try prefix.consume(bytes.prefix(length)) { if case .end = $0 { ended = true } }
            #expect(!ended)
            #expect(throws: CodecError.truncated) { try prefix.finish() }
            #expect(throws: CodecError.failed) { try prefix.consume(Data()) { _ in } }
        }
    }

    @Test func malformedPreludeTrailingAndFrameLengths() throws {
        let (bytes, _, _) = try Self.fixture()
        for suffix in [Data([0]), Self.prelude] { try Self.rejects(bytes + suffix, .trailingBytes) }
        var magic = Self.prelude
        magic[0] = 0
        try Self.rejects(magic, .invalidMagic)
        for version in [UInt16(0), 2, .max] {
            try Self.rejects(Self.prelude.prefix(6) + Self.integer(version), .unsupportedVersion)
        }
        try Self.rejects(Self.prelude + Self.frame(255, Data()), .unknownFrame)
        for (kind, length) in [(UInt8(2), UInt32(28)), (4, 20), (5, 12)] {
            for wrong in [length - 1, length + 1] {
                try Self.rejects(Self.prelude + Self.frame(kind, Data(), length: wrong), .invalidFrameLength)
            }
        }
        for length in [UInt32(0), 15] {
            try Self.rejects(Self.prelude + Self.frame(3, Data(), length: length), .invalidFrameLength)
        }
        for length in [UInt32(25), 1115] {
            try Self.rejects(Self.prelude + Self.frame(1, Data(), length: length), .invalidFrameLength)
        }
    }

    @Test func hostileLengthsRejectedAtFiveByteHeadWithoutPayloadBuffering() throws {
        let limits = try Self.limits(text: 64)
        for kind in [UInt8(1), 2, 3, 4, 5, 255] {
            for length in [UInt32.max, 81] {
                var decoder = TranscriptCandidateDecoder(limits: limits)
                try decoder.consume(Self.prelude) { _ in }
                let head = Self.frame(kind, Data(), length: length)
                let error: CodecError = kind == 255 ? .unknownFrame : .invalidFrameLength
                if kind == 1 && length == 81 { continue }
                #expect(throws: error) { try decoder.consume(head) { _ in } }
                #expect(decoder.pendingByteCount <= 5)
            }
        }
    }

    @Test func invalidUTF8AndTextBoundary() throws {
        let prefix = Self.prelude + Self.rawHeader() + Self.rawTrack()
        for bytes in [[0xc0, 0xaf], [0xed, 0xa0, 0x80], [0xff], [0xe2, 0x82], [0xf4, 0x90, 0x80, 0x80]] as [[UInt8]] {
            try Self.rejects(prefix + Self.rawSegment(Data(bytes)), .invalidUTF8)
        }
        let limits = try Self.limits(text: 4)
        let text = "😀"
        let complete =
            prefix + Self.rawSegment(Data(text.utf8)) + Self.rawTrackEnd(count: 1, bytes: 4) + Self.rawEnd(count: 1)
        #expect(try Self.decode(complete, limits: limits).1.totalSegments == 1)
        try Self.rejects(prefix + Self.rawSegment(Data("😀x".utf8)), .invalidFrameLength, limits: limits)
        var encoder = try TranscriptCandidateEncoder(header: Self.header(), limits: limits)
        _ = try encoder.begin(); _ = try encoder.beginTrack(Self.track())
        _ = try encoder.append(Self.run(text))
        #expect(throws: CodecError.limitExceeded) { try encoder.append(Self.run("😀x", 1, 2)) }
    }

    @Test func invalidSegmentTimesInBothDirectionsAndOverlap() throws {
        let cases: [(Double, Double)] = [
            (.nan, 1), (0, .nan), (.infinity, 1), (0, .infinity), (-.infinity, 1), (0, -.infinity), (-1, 1), (1, 1),
            (2, 1),
        ]
        let prefix = Self.prelude + Self.rawHeader() + Self.rawTrack()
        for (start, end) in cases {
            var encoder = try TranscriptCandidateEncoder(header: Self.header(), limits: Self.limits())
            _ = try encoder.begin(); _ = try encoder.beginTrack(Self.track())
            #expect(throws: CodecError.invalidTime) { try encoder.append(Self.run("x", start, end)) }
            #expect(throws: CodecError.failed) { try encoder.endTrack() }
            try Self.rejects(prefix + Self.rawSegment(start: start, end: end), .invalidTime)
        }
        var encoder = try TranscriptCandidateEncoder(header: Self.header(), limits: Self.limits())
        _ = try encoder.begin(); _ = try encoder.beginTrack(Self.track())
        _ = try encoder.append(Self.run("a", 0, 2))
        #expect(throws: CodecError.outOfOrder) { try encoder.append(Self.run("b", 1, 3)) }
        try Self.rejects(prefix + Self.rawSegment(start: 0, end: 2) + Self.rawSegment(start: 1, end: 3), .outOfOrder)
    }

    @Test func invalidPlacementsInBothDirections() throws {
        let huge = Double.greatestFiniteMagnitude
        let cases: [(Double, Double, Double)] = [
            (.nan, 1, 1), (0, .nan, 1), (0, 1, .nan),
            (.infinity, 1, 1), (0, .infinity, 1), (0, 1, .infinity),
            (-.infinity, 1, 1), (0, -.infinity, 1), (0, 1, -.infinity),
            (-1, 1, 0), (0, -1, 0), (1, 1, 0), (0, 1, 2), (huge, huge, huge),
        ]
        for (start, duration, end) in cases {
            var encoder = try TranscriptCandidateEncoder(header: Self.header(), limits: Self.limits())
            _ = try encoder.begin()
            #expect(throws: CodecError.invalidTime) {
                try encoder.beginTrack(Self.track(start: start, duration: duration, end: end))
            }
            try Self.rejects(
                Self.prelude + Self.rawHeader() + Self.rawTrack(start: start, duration: duration, end: end),
                .invalidTime)
        }
        var encoder = try TranscriptCandidateEncoder(header: Self.header(), limits: Self.limits())
        let begin = try encoder.begin()
        let track = Self.track(start: -0.0, duration: -0.0, end: -0.0)
        let data = begin + (try encoder.beginTrack(track)) + (try encoder.endTrack()) + (try encoder.end().0)
        let records = try Self.decode(data).0
        if case .trackBegin(let actual) = records[1] {
            #expect(actual.start.bitPattern == track.start.bitPattern)
            #expect(actual.duration.bitPattern == track.duration.bitPattern)
            #expect(actual.playbackEnd.bitPattern == track.playbackEnd.bitPattern)
        } else {
            Issue.record("missing placement")
        }
    }

    @Test func exactGrammarCountsAndHeaderPayloadConsumption() throws {
        let h = Self.prelude + Self.rawHeader()
        let t = h + Self.rawTrack()
        let invalid: [(Data, CodecError)] = [
            (Self.prelude + Self.rawTrack(), .unexpectedFrame), (h + Self.rawHeader(), .unexpectedFrame),
            (h + Self.rawSegment(), .unexpectedFrame), (t + Self.rawTrack(), .unexpectedFrame),
            (h + Self.rawTrack(1), .outOfOrder), (h + Self.rawTrack(2), .outOfOrder),
            (h + Self.rawEnd(), .unexpectedFrame), (t + Self.rawEnd(), .unexpectedFrame),
            (t + Self.rawTrackEnd(count: 1), .countMismatch), (t + Self.rawTrackEnd(bytes: 1), .countMismatch),
            (t + Self.rawTrackEnd(1), .countMismatch),
            (t + Self.rawTrackEnd() + Self.rawEnd(2), .countMismatch),
            (t + Self.rawTrackEnd() + Self.rawEnd(count: 1), .countMismatch),
            (Self.prelude + Self.rawHeader(tracks: 0), .limitExceeded),
            (Self.prelude + Self.rawHeader(tracks: 4), .limitExceeded),
        ]
        for (bytes, error) in invalid { try Self.rejects(bytes, error) }
        let first = Self.prelude + Self.rawHeader(tracks: 3) + Self.rawTrack() + Self.rawTrackEnd()
        for index in [UInt32(0), 2] { try Self.rejects(first + Self.rawTrack(index), .outOfOrder) }
        try Self.rejects(first + Self.rawEnd(3), .unexpectedFrame)
        var extra = Self.rawHeader()
        extra[1] += 1
        extra.append(0)
        try Self.rejects(Self.prelude + extra, .invalidFrameLength)
        var cut = Self.rawHeader()
        cut[25] = 255; cut[26] = 1
        try Self.rejects(Self.prelude + cut, .invalidFrameLength)
        let allEmpty = t + Self.rawTrackEnd() + Self.rawEnd()
        #expect(try Self.decode(allEmpty).1.totalSegments == 0)
    }

    @Test func encoderGrammarErrorsAreStickyAcrossEveryMethod() throws {
        for operation in 0..<5 {
            var encoder = try TranscriptCandidateEncoder(header: Self.header(), limits: Self.limits())
            #expect(throws: CodecError.unexpectedFrame) {
                switch operation {
                case 0: _ = try encoder.beginTrack(Self.track())
                case 1: _ = try encoder.append(Self.run())
                case 2: _ = try encoder.endTrack()
                default: _ = try encoder.end()
                }
            }
            #expect(throws: CodecError.failed) { try encoder.begin() }
            #expect(throws: CodecError.failed) { try encoder.beginTrack(Self.track()) }
            #expect(throws: CodecError.failed) { try encoder.append(Self.run()) }
            #expect(throws: CodecError.failed) { try encoder.endTrack() }
            #expect(throws: CodecError.failed) { try encoder.end() }
        }
        var duplicate = try TranscriptCandidateEncoder(header: Self.header(), limits: Self.limits())
        _ = try duplicate.begin()
        #expect(throws: CodecError.unexpectedFrame) { try duplicate.begin() }
        for index in [1, 2] {
            var encoder = try TranscriptCandidateEncoder(header: Self.header(), limits: Self.limits())
            _ = try encoder.begin()
            #expect(throws: CodecError.outOfOrder) { try encoder.beginTrack(Self.track(index)) }
        }
        var nested = try TranscriptCandidateEncoder(header: Self.header(), limits: Self.limits())
        _ = try nested.begin(); _ = try nested.beginTrack(Self.track())
        #expect(throws: CodecError.unexpectedFrame) { try nested.beginTrack(Self.track()) }
        for index in [0, 2] {
            var encoder = try TranscriptCandidateEncoder(header: Self.header(tracks: 3), limits: Self.limits())
            _ = try encoder.begin(); _ = try encoder.beginTrack(Self.track()); _ = try encoder.endTrack()
            #expect(throws: CodecError.outOfOrder) { try encoder.beginTrack(Self.track(index)) }
        }
        var missing = try TranscriptCandidateEncoder(header: Self.header(tracks: 3), limits: Self.limits())
        _ = try missing.begin(); _ = try missing.beginTrack(Self.track()); _ = try missing.endTrack()
        #expect(throws: CodecError.unexpectedFrame) { try missing.end() }
    }

    @Test func limitsHeaderCapsAndLocalesBothDirections() throws {
        for field in 0..<4 {
            for invalid in [0, -1] {
                var values = [3, 64, 8, 128]; values[field] = invalid
                #expect(throws: CodecError.invalidLimits) {
                    try TranscriptCandidateLimits(
                        maxTracks: values[0], maxSegmentTextBytes: values[1], maxSegmentsPerTrack: values[2],
                        maxTrackTextBytes: values[3])
                }
            }
        }
        for oversized in [Int.max, Int(UInt32.max) - 20] {
            #expect(throws: CodecError.invalidLimits) { try Self.limits(text: oversized) }
        }
        #expect(throws: CodecError.invalidLimits) { try Self.limits(tracks: Int(UInt32.max) + 1) }
        let accepted = try Self.limits(text: Int(UInt32.max) - 21)
        #expect(accepted.maxChunkBytes == Int(UInt32.max))
        let badHeaders =
            [
                Self.header(item: ""), Self.header(item: String(repeating: "x", count: 513)), Self.header(episode: ""),
                Self.header(episode: String(repeating: "x", count: 513)),
            ]
            + ["", "é", "a b", "a\n", "\u{7f}", String(repeating: "a", count: 65)].map { Self.header(locale: $0) }
        for header in badHeaders {
            #expect(throws: CodecError.invalidField) {
                try TranscriptCandidateEncoder(header: header, limits: Self.limits())
            }
            let raw = Self.rawHeader(
                item: Data(header.itemID.utf8), episode: header.episodeID.map { Data($0.utf8) },
                locale: Data(header.localeIdentifier.utf8))
            try Self.rejects(Self.prelude + raw, .invalidField)
        }
        for tracks in [0, 4] {
            #expect(throws: CodecError.limitExceeded) {
                try TranscriptCandidateEncoder(header: Self.header(tracks: tracks), limits: Self.limits())
            }
        }
        try Self.rejects(Self.prelude + Self.rawHeader(flag: 2), .invalidField)
        try Self.rejects(Self.prelude + Self.rawHeader(item: Data([0xff])), .invalidUTF8)
        for locale in ["en-US", "!~", String(repeating: "a", count: 64)] {
            let header = Self.header(
                item: String(repeating: "é", count: 256), episode: String(repeating: "x", count: 512), locale: locale)
            var encoder = try TranscriptCandidateEncoder(header: header, limits: Self.limits())
            let data = try encoder.begin()
            #expect(data.count <= (try Self.limits()).maxChunkBytes)
            if locale.utf8.count == 64 { #expect(data.count == 1127) }
            var decoder = TranscriptCandidateDecoder(limits: try Self.limits())
            var records: [TranscriptCandidateRecord] = []
            try decoder.consume(data) { records.append($0) }
            #expect(records == [.header(header)])
        }
    }

    @Test func cumulativeSegmentAndTextLimitsAtBoundaryAndBeyond() throws {
        for limits in [try Self.limits(segments: 2), try Self.limits(trackText: 4)] {
            var encoder = try TranscriptCandidateEncoder(header: Self.header(), limits: limits)
            var bytes = try encoder.begin()
            bytes += try encoder.beginTrack(Self.track())
            bytes += try encoder.append(Self.run("é", 0, 1))
            bytes += try encoder.append(Self.run("é", 1, 2))
            #expect(throws: CodecError.limitExceeded) { try encoder.append(Self.run("x", 2, 3)) }
            try Self.rejects(bytes + Self.rawSegment(start: 2, end: 3), .limitExceeded, limits: limits)
            let complete = bytes + Self.rawTrackEnd(count: 2, bytes: 4) + Self.rawEnd(count: 2)
            #expect(try Self.decode(complete, limits: limits).1.totalSegments == 2)
        }
    }

    @Test func throwingEmitPoisonsEmptyConsumeCannotReviveAndEmissionsAreBounded() throws {
        enum Failure: Error { case emit }
        var decoder = TranscriptCandidateDecoder(limits: try Self.limits())
        try decoder.consume(Data()) { _ in Issue.record("empty input emitted") }
        #expect(decoder.pendingByteCount == 0)
        #expect(throws: Failure.self) {
            try decoder.consume(Self.prelude + Self.rawHeader()) { _ in throw Failure.emit }
        }
        #expect(throws: CodecError.failed) { try decoder.consume(Data()) { _ in } }
        #expect(throws: CodecError.failed) { try decoder.finish() }
        let (fixture, records, _) = try Self.fixture()
        for throwingIndex in records.indices {
            var decoder = TranscriptCandidateDecoder(limits: try Self.limits())
            var index = 0
            #expect(throws: Failure.self) {
                try decoder.consume(fixture) { _ in
                    defer { index += 1 }
                    if index == throwingIndex { throw Failure.emit }
                }
            }
            #expect(throws: CodecError.failed) { try decoder.finish() }
            #expect(throws: CodecError.failed) { try decoder.consume(Data()) { _ in } }
        }
        let limits = try Self.limits(text: 2048, trackText: 2048)
        var encoder = try TranscriptCandidateEncoder(header: Self.header(), limits: limits)
        let chunks = [
            try encoder.begin(), try encoder.beginTrack(Self.track()),
            try encoder.append(Self.run(String(repeating: "x", count: 2048))), try encoder.endTrack(),
            try encoder.end().0,
        ]
        #expect(chunks.allSatisfy { !$0.isEmpty && $0.count <= limits.maxChunkBytes })
        #expect(throws: CodecError.trailingBytes) { try encoder.end() }
        #expect(throws: CodecError.failed) { try encoder.begin() }
    }
}
