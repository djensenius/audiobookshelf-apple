import ABSPlayback
import Foundation

/// Caller-supplied engineering bounds, not retention or storage quotas.
struct TranscriptCandidateLimits: Sendable {
    let maxTracks: Int
    let maxSegmentTextBytes: Int
    let maxSegmentsPerTrack: Int
    let maxTrackTextBytes: Int
    let maxChunkBytes: Int

    init(maxTracks: Int, maxSegmentTextBytes: Int, maxSegmentsPerTrack: Int, maxTrackTextBytes: Int) throws {
        let (segmentChunk, overflow) = maxSegmentTextBytes.addingReportingOverflow(21)
        guard maxTracks > 0, UInt64(maxTracks) <= UInt64(UInt32.max), maxSegmentTextBytes > 0,
            maxSegmentsPerTrack > 0, maxTrackTextBytes > 0, !overflow,
            segmentChunk <= UInt32.max
        else { throw TranscriptCandidateCodecError.invalidLimits }
        self.maxTracks = maxTracks
        self.maxSegmentTextBytes = maxSegmentTextBytes
        self.maxSegmentsPerTrack = maxSegmentsPerTrack
        self.maxTrackTextBytes = maxTrackTextBytes
        maxChunkBytes = max(8 + 5 + CandidateWire.maximumHeaderBytes, segmentChunk)
    }
}

/// Scope fields are ignore-only hints; matching them never grants authority. No provenance in v1.
/// Adding provenance requires a format-version bump before production persistence.
struct TranscriptCandidateHeader: Sendable, Equatable {
    let candidateID: UUID
    let itemID: String
    let episodeID: String?
    let localeIdentifier: String
    let trackCount: Int
}

struct TranscriptCandidateTrack: Sendable, Equatable {
    let sourceIndex: Int
    let start: Double
    let duration: Double
    let playbackEnd: Double

    init(sourceIndex: Int, start: Double, duration: Double, playbackEnd: Double) {
        self.sourceIndex = sourceIndex
        self.start = start
        self.duration = duration
        self.playbackEnd = playbackEnd
    }

    init(_ track: PlaybackTimeline.Track) {
        self.init(
            sourceIndex: track.sourceIndex, start: track.start, duration: track.duration, playbackEnd: track.playbackEnd
        )
    }
}

/// FORMAT-COMPLETE only: not a receipt, durable result, path, capability or selection.
struct TranscriptCandidateSummary: Sendable, Equatable {
    let candidateID: UUID
    let trackCount: Int
    let totalSegments: UInt64
}

enum TranscriptCandidateRecord: Sendable, Equatable {
    case header(TranscriptCandidateHeader)
    case trackBegin(TranscriptCandidateTrack)
    case segment(TimedTranscript.Segment)
    case trackEnd(sourceIndex: Int, segments: UInt64, textBytes: UInt64)
    case end(TranscriptCandidateSummary)
}

enum TranscriptCandidateCodecError: Error, Equatable {
    case invalidLimits, invalidMagic, unsupportedVersion, unknownFrame, invalidFrameLength, limitExceeded
    case invalidUTF8, invalidField, invalidTime, outOfOrder, unexpectedFrame, countMismatch
    case truncated, trailingBytes, failed
}

/// Shared grammar and counters: both directions validate before exposing a frame.
private struct CandidateState: Sendable {
    let limits: TranscriptCandidateLimits
    var header: TranscriptCandidateHeader?
    var track: TranscriptCandidateTrack?
    var nextTrack = 0
    var segments: UInt64 = 0
    var textBytes: UInt64 = 0
    var totalSegments: UInt64 = 0
    var previousEnd: Double?
    var summary: TranscriptCandidateSummary?

    mutating func accept(_ record: TranscriptCandidateRecord) throws {
        guard summary == nil else { throw TranscriptCandidateCodecError.trailingBytes }
        switch record {
        case .header(let value):
            guard header == nil else { throw TranscriptCandidateCodecError.unexpectedFrame }
            try CandidateWire.validate(value, limits: limits)
            header = value
        case .trackBegin(let value):
            guard let header, track == nil, nextTrack < header.trackCount else {
                throw TranscriptCandidateCodecError.unexpectedFrame
            }
            guard value.sourceIndex == nextTrack else { throw TranscriptCandidateCodecError.outOfOrder }
            guard value.start.isFinite, value.duration.isFinite, value.playbackEnd.isFinite,
                value.start >= 0, value.duration >= 0, (value.start + value.duration).isFinite,
                value.playbackEnd >= value.start, value.playbackEnd <= value.start + value.duration
            else { throw TranscriptCandidateCodecError.invalidTime }
            track = value
            segments = 0
            textBytes = 0
            previousEnd = nil
        case .segment(let value):
            guard let track else { throw TranscriptCandidateCodecError.unexpectedFrame }
            guard value.sourceIndex == track.sourceIndex else { throw TranscriptCandidateCodecError.outOfOrder }
            guard value.start.isFinite, value.end.isFinite, value.start >= 0, value.start < value.end else {
                throw TranscriptCandidateCodecError.invalidTime
            }
            if let previousEnd, value.start < previousEnd { throw TranscriptCandidateCodecError.outOfOrder }
            let bytes = value.text.utf8.count
            guard bytes <= limits.maxSegmentTextBytes, segments < UInt64(limits.maxSegmentsPerTrack),
                UInt64(bytes) <= UInt64(limits.maxTrackTextBytes) - textBytes,
                totalSegments < UInt64.max
            else { throw TranscriptCandidateCodecError.limitExceeded }
            segments += 1
            totalSegments += 1
            textBytes += UInt64(bytes)
            previousEnd = value.end
        case .trackEnd(let index, let count, let bytes):
            guard let track else { throw TranscriptCandidateCodecError.unexpectedFrame }
            guard index == track.sourceIndex, count == segments, bytes == textBytes else {
                throw TranscriptCandidateCodecError.countMismatch
            }
            self.track = nil
            nextTrack += 1
        case .end(let value):
            guard let header, track == nil, nextTrack == header.trackCount else {
                throw TranscriptCandidateCodecError.unexpectedFrame
            }
            guard value.candidateID == header.candidateID, value.trackCount == header.trackCount,
                value.totalSegments == totalSegments
            else { throw TranscriptCandidateCodecError.countMismatch }
            summary = value
        }
    }
}

private enum CandidateWire {
    static let prelude = Data([0x41, 0x42, 0x53, 0x54, 0x52, 0x43, 1, 0])
    // UUID + count + item length/text + episode flag/length/text + locale length/text.
    static let maximumHeaderBytes = 16 + 4 + 2 + 512 + 1 + 2 + 512 + 1 + 64

    static func validate(_ header: TranscriptCandidateHeader, limits: TranscriptCandidateLimits) throws {
        guard header.trackCount > 0, header.trackCount <= limits.maxTracks else {
            throw TranscriptCandidateCodecError.limitExceeded
        }
        guard (1...512).contains(header.itemID.utf8.count),
            header.episodeID.map({ (1...512).contains($0.utf8.count) }) ?? true,
            (1...64).contains(header.localeIdentifier.utf8.count),
            header.localeIdentifier.utf8.allSatisfy({ (0x21...0x7e).contains($0) })
        else { throw TranscriptCandidateCodecError.invalidField }
    }

    static func integer<T: FixedWidthInteger>(_ value: T, into data: inout Data) {
        for offset in 0..<MemoryLayout<T>.size { data.append(UInt8(truncatingIfNeeded: value >> (offset * 8))) }
    }

    static func double(_ value: Double, into data: inout Data) { integer(value.bitPattern, into: &data) }

    static func frame(_ record: TranscriptCandidateRecord) -> Data {
        var payload = Data()
        let kind: UInt8
        switch record {
        case .header(let header):
            kind = 1
            let u = header.candidateID.uuid
            payload.append(contentsOf: [
                u.0, u.1, u.2, u.3, u.4, u.5, u.6, u.7, u.8, u.9, u.10, u.11, u.12, u.13, u.14, u.15,
            ])
            integer(UInt32(header.trackCount), into: &payload)
            integer(UInt16(header.itemID.utf8.count), into: &payload)
            payload.append(contentsOf: header.itemID.utf8)
            payload.append(header.episodeID == nil ? 0 : 1)
            if let episode = header.episodeID {
                integer(UInt16(episode.utf8.count), into: &payload)
                payload.append(contentsOf: episode.utf8)
            }
            payload.append(UInt8(header.localeIdentifier.utf8.count))
            payload.append(contentsOf: header.localeIdentifier.utf8)
        case .trackBegin(let track):
            kind = 2
            integer(UInt32(track.sourceIndex), into: &payload)
            double(track.start, into: &payload)
            double(track.duration, into: &payload)
            double(track.playbackEnd, into: &payload)
        case .segment(let segment):
            kind = 3
            double(segment.start, into: &payload)
            double(segment.end, into: &payload)
            payload.append(contentsOf: segment.text.utf8)
        case .trackEnd(let index, let segments, let textBytes):
            kind = 4
            integer(UInt32(index), into: &payload)
            integer(segments, into: &payload)
            integer(textBytes, into: &payload)
        case .end(let summary):
            kind = 5
            integer(UInt32(summary.trackCount), into: &payload)
            integer(summary.totalSegments, into: &payload)
        }
        var result = Data([kind])
        integer(UInt32(payload.count), into: &result)
        result.append(payload)
        return result
    }

    static func payloadLength(_ head: Data, limits: TranscriptCandidateLimits) throws -> Int {
        var reader = CandidateReader(data: head, offset: 1)
        let length = Int(try reader.integer(UInt32.self))
        let valid: Bool
        switch head[head.startIndex] {
        case 1: valid = (26...maximumHeaderBytes).contains(length)
        case 2: valid = length == 28
        case 3: valid = length >= 16 && length - 16 <= limits.maxSegmentTextBytes
        case 4: valid = length == 20
        case 5: valid = length == 12
        default: throw TranscriptCandidateCodecError.unknownFrame
        }
        guard valid else { throw TranscriptCandidateCodecError.invalidFrameLength }
        return length
    }

    static func record(_ frame: Data, state: CandidateState) throws -> TranscriptCandidateRecord {
        var reader = CandidateReader(data: frame, offset: 5)
        let record: TranscriptCandidateRecord
        switch frame[frame.startIndex] {
        case 1:
            let b = try reader.bytes(16)
            let uuid = UUID(
                uuid: (
                    b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]
                ))
            let count = Int(try reader.integer(UInt32.self))
            let itemLength = Int(try reader.integer(UInt16.self))
            let item = try reader.string(itemLength)
            let flag = try reader.integer(UInt8.self)
            guard flag <= 1 else { throw TranscriptCandidateCodecError.invalidField }
            var episode: String?
            if flag == 1 {
                let episodeLength = Int(try reader.integer(UInt16.self))
                episode = try reader.string(episodeLength)
            }
            let localeLength = Int(try reader.integer(UInt8.self))
            let locale = try reader.string(localeLength)
            record = .header(
                .init(candidateID: uuid, itemID: item, episodeID: episode, localeIdentifier: locale, trackCount: count))
        case 2:
            record = .trackBegin(
                .init(
                    sourceIndex: Int(try reader.integer(UInt32.self)), start: try reader.double(),
                    duration: try reader.double(), playbackEnd: try reader.double()))
        case 3:
            let start = try reader.double()
            let end = try reader.double()
            let text = try reader.string(reader.remaining)
            record = .segment(.init(sourceIndex: state.track?.sourceIndex ?? -1, start: start, end: end, text: text))
        case 4:
            record = .trackEnd(
                sourceIndex: Int(try reader.integer(UInt32.self)), segments: try reader.integer(UInt64.self),
                textBytes: try reader.integer(UInt64.self))
        case 5:
            guard let header = state.header else { throw TranscriptCandidateCodecError.unexpectedFrame }
            record = .end(
                .init(
                    candidateID: header.candidateID, trackCount: Int(try reader.integer(UInt32.self)),
                    totalSegments: try reader.integer(UInt64.self)))
        default: throw TranscriptCandidateCodecError.unknownFrame
        }
        guard reader.remaining == 0 else { throw TranscriptCandidateCodecError.invalidFrameLength }
        return record
    }
}

/// Bytewise little-endian reads avoid alignment assumptions and preserve Float64 bits.
private struct CandidateReader {
    let data: Data
    var offset: Int
    var remaining: Int { data.count - offset }

    mutating func integer<T: FixedWidthInteger>(_ type: T.Type) throws -> T {
        guard remaining >= MemoryLayout<T>.size else { throw TranscriptCandidateCodecError.invalidFrameLength }
        var result: T = 0
        for byte in 0..<MemoryLayout<T>.size {
            result |= T(data[data.startIndex + offset]) << (byte * 8)
            offset += 1
        }
        return result
    }

    mutating func double() throws -> Double { Double(bitPattern: try integer(UInt64.self)) }

    mutating func bytes(_ count: Int) throws -> [UInt8] {
        guard count <= remaining else { throw TranscriptCandidateCodecError.invalidFrameLength }
        defer { offset += count }
        return Array(data[(data.startIndex + offset)..<(data.startIndex + offset + count)])
    }

    mutating func string(_ count: Int) throws -> String {
        guard count <= remaining else { throw TranscriptCandidateCodecError.invalidFrameLength }
        let slice = data[(data.startIndex + offset)..<(data.startIndex + offset + count)]
        guard let value = String(validating: slice, as: UTF8.self) else {
            throw TranscriptCandidateCodecError.invalidUTF8
        }
        offset += count
        return value
    }
}

/// Serial value owner. No text is retained, and every first error poisons all later calls.
struct TranscriptCandidateEncoder: Sendable {
    private let header: TranscriptCandidateHeader
    private var state: CandidateState
    private var failed = false

    init(header: TranscriptCandidateHeader, limits: TranscriptCandidateLimits) throws {
        try CandidateWire.validate(header, limits: limits)
        self.header = header
        state = CandidateState(limits: limits)
    }

    private mutating func encode(_ record: TranscriptCandidateRecord) throws -> Data {
        guard !failed else { throw TranscriptCandidateCodecError.failed }
        do {
            try state.accept(record)
            return CandidateWire.frame(record)
        } catch {
            failed = true
            throw error
        }
    }

    mutating func begin() throws -> Data { try CandidateWire.prelude + encode(.header(header)) }
    mutating func beginTrack(_ track: TranscriptCandidateTrack) throws -> Data { try encode(.trackBegin(track)) }
    mutating func append(_ run: TimedTranscriptRun) throws -> Data {
        try encode(
            .segment(.init(sourceIndex: state.track?.sourceIndex ?? -1, start: run.start, end: run.end, text: run.text))
        )
    }
    mutating func endTrack() throws -> Data {
        try encode(
            .trackEnd(sourceIndex: state.track?.sourceIndex ?? -1, segments: state.segments, textBytes: state.textBytes)
        )
    }
    mutating func end() throws -> (Data, TranscriptCandidateSummary) {
        let summary = TranscriptCandidateSummary(
            candidateID: header.candidateID, trackCount: header.trackCount, totalSegments: state.totalSegments)
        return (try encode(.end(summary)), summary)
    }
}

/// Only the current partial frame is buffered. Emitted records remain PROVISIONAL until finish.
/// Framing detects structural truncation, not text bit flips; this provides no authenticity.
struct TranscriptCandidateDecoder {
    private var state: CandidateState
    private var pending = Data()
    private var target = 8
    private var hasPrelude = false
    private var failed = false
    /// Test-only observation of the bounded partial-frame buffer.
    var pendingByteCount: Int { pending.count }

    init(limits: TranscriptCandidateLimits) { state = CandidateState(limits: limits) }

    mutating func consume(_ chunk: Data, emit: (TranscriptCandidateRecord) throws -> Void) throws {
        guard !failed else { throw TranscriptCandidateCodecError.failed }
        do {
            var index = chunk.startIndex
            while index < chunk.endIndex {
                guard state.summary == nil else { throw TranscriptCandidateCodecError.trailingBytes }
                let count = min(target - pending.count, chunk.endIndex - index)
                pending.append(contentsOf: chunk[index..<(index + count)])
                index += count
                guard pending.count == target else { continue }
                if !hasPrelude {
                    guard pending.prefix(6) == CandidateWire.prelude.prefix(6) else {
                        throw TranscriptCandidateCodecError.invalidMagic
                    }
                    guard pending == CandidateWire.prelude else {
                        throw TranscriptCandidateCodecError.unsupportedVersion
                    }
                    hasPrelude = true
                    pending = Data()
                    target = 5
                } else if target == 5 {
                    // Reject hostile hints before reserving or buffering any payload.
                    target = 5 + (try CandidateWire.payloadLength(pending, limits: state.limits))
                } else {
                    let record = try CandidateWire.record(pending, state: state)
                    try state.accept(record)
                    pending = Data()
                    target = 5
                    try emit(record)
                }
            }
        } catch {
            failed = true
            throw error
        }
    }

    mutating func finish() throws -> TranscriptCandidateSummary {
        guard !failed else { throw TranscriptCandidateCodecError.failed }
        guard let summary = state.summary else {
            failed = true
            throw TranscriptCandidateCodecError.truncated
        }
        return summary
    }
}
