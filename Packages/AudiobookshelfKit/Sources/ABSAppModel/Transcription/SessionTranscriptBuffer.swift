import ABSPlayback

/// Engineering caps for this session-only slice, not a measured device-memory guarantee.
struct SessionTranscriptBuffer: Sendable {
    static let maximumUTF8Bytes = 8 * 1024 * 1024
    static let maximumGroups = 65_536
    static let maximumGroupUTF16 = 4_096

    enum LimitError: Error, Equatable { case text, groups, group }

    private var segments: [TimedTranscript.Segment] = []
    private(set) var utf8Bytes = 0
    var count: Int { segments.count }

    mutating func append(_ segment: TimedTranscript.Segment) throws {
        guard segments.count < Self.maximumGroups else { throw LimitError.groups }
        guard segment.text.utf16.count <= Self.maximumGroupUTF16 else { throw LimitError.group }
        let bytes = segment.text.utf8.count
        guard bytes <= Self.maximumUTF8Bytes - utf8Bytes else { throw LimitError.text }
        segments.append(segment)
        utf8Bytes += bytes
    }

    /// The worker builds the immutable index off-main, then releases its duplicate segment array.
    mutating func finish(timeline: PlaybackTimeline) throws -> TimedTranscript {
        defer {
            segments.removeAll()
            utf8Bytes = 0
        }
        return try TimedTranscript(segments: segments, timeline: timeline)
    }
}
