import Foundation

/// Ephemeral historical coordinates, not a permission to highlight, seek or identify narration.
struct EPUBPreparedSection: Decodable {
    enum Status: String, Decodable {
        case prepared, busy, cancelled, unavailable, sourceDenied, contentUnsupported, ambiguous, limitExceeded, stale

        var messageKey: String {
            switch self {
            case .prepared: "MessageReaderPreparationHistorical"
            case .busy: "MessageReaderPreparationBusy"
            case .cancelled, .stale: "MessageReaderPreparationCancelled"
            case .unavailable: "MessageReaderPreparationUnavailable"
            case .sourceDenied: "MessageReaderPreparationSourceDenied"
            case .contentUnsupported, .ambiguous, .limitExceeded: "MessageReaderPreparationUnsupported"
            }
        }
    }

    struct Segment: Decodable {
        let text: String
        let start: Int
        let end: Int
        let cfi: String
    }

    let status: Status
    let segments: [Segment]?
    let requestID: String?
    let rendererEpoch: Int?
    let openGeneration: Int?

    /// Shape validation only. The controller separately validates this original request's receipt
    /// against JS's current book/render/cancellation generation; a positive epoch is NOT authority.
    var validatedText: String? {
        guard status == .prepared, let segments, !segments.isEmpty, segments.count <= 128 else { return nil }
        var offset = 0
        var cfiUnits = 0
        for segment in segments {
            let count = segment.text.utf16.count
            cfiUnits += segment.cfi.utf16.count
            guard count > 0, segment.start == offset, count <= 16384 - offset,
                segment.end == offset + count, segment.cfi.hasPrefix("epubcfi("),
                segment.cfi.utf16.count <= 2048, cfiUnits <= 32768
            else { return nil }
            offset += count
        }
        return segments.map(\.text).joined()
    }
}
