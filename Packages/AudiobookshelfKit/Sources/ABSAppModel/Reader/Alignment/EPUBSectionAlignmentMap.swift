import ABSCore
import ABSPlayback
import Foundation

/// One ephemeral session-memory alignment map joining a user-confirmed current pair, a completed
/// session transcript slot (with its exact loaded `LocalAudioSetBinding`), an active
/// `ReaderContentSource`, and one currently prepared EPUB section receipt.
///
/// Aligns a bounded contiguous transcript cue window around the current playback position at
/// confirmation time (not a full-book verified match) and offers coarse node-start navigation
/// plus bounded extracted EPUB passage quotes and read-only original slot-capture projection.
/// Does NOT verify EPUB bytes, prove narration identity, persist pairings, alter playback, or
/// confer JS/frame/seek authority on its own. Every read and navigation revalidates all captured
/// origins and irreversibly withdraws on any mismatch.
@MainActor
public final class EPUBSectionAlignmentMap {
    public static let maxPassageQuoteUTF16 = 240
    public struct PreparedSegment: Sendable {
        public let text: String
        public let start: Int
        public let end: Int
        public let cfi: String
        public let paragraph: Int

        public init(text: String, start: Int, end: Int, cfi: String, paragraph: Int) {
            self.text = text
            self.start = start
            self.end = end
            self.cfi = cfi
            self.paragraph = paragraph
        }
    }

    /// Native extraction receipt proving only one current rendered-frame preparation, not EPUB bytes.
    public struct PreparedReceipt: Sendable, Equatable {
        public let requestID: String
        public let rendererEpoch: Int
        public let openGeneration: Int
        public let locationCFI: String

        public init(requestID: String, rendererEpoch: Int, openGeneration: Int, locationCFI: String) {
            self.requestID = requestID
            self.rendererEpoch = rendererEpoch
            self.openGeneration = openGeneration
            self.locationCFI = locationCFI
        }

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.requestID.utf8.elementsEqual(rhs.requestID.utf8) && lhs.rendererEpoch == rhs.rendererEpoch
                && lhs.openGeneration == rhs.openGeneration && lhs.locationCFI.utf8.elementsEqual(rhs.locationCFI.utf8)
        }
    }

    /// Read-only candidate projection for explicit user pair confirmation; never confirms a pair.
    public struct PairCandidate: Sendable, Equatable {
        public let ebookTitle: String
        public let audioTitle: String
        public let pair: EPUBPairIdentity
    }

    /// One unambiguously matched whole transcript cue mapped to its first matching segment node.
    public struct MatchedCue: Sendable, Identifiable, Equatable {
        public let cueIndex: Int
        public let startTime: Double
        public let endTime: Double
        public let text: String
        /// Bounded quote sliced from the actual extracted EPUB segments covered by this cue's
        /// alignment span (never transcript text). Display only while derived content is admitted.
        public let passageQuote: String
        public let startSegmentIndex: Int
        public let startSegmentUTF16Offset: Int
        public var id: Int { cueIndex }
    }

    /// Opaque navigation target issued only after synchronous revalidation of all captured origins.
    public struct VerifiedTarget: Sendable, Equatable {
        public let receipt: PreparedReceipt
        public let segmentCFI: String
        public let cueIndex: Int

        fileprivate init(receipt: PreparedReceipt, segmentCFI: String, cueIndex: Int) {
            self.receipt = receipt
            self.segmentCFI = segmentCFI
            self.cueIndex = cueIndex
        }

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.receipt == rhs.receipt && lhs.segmentCFI.utf8.elementsEqual(rhs.segmentCFI.utf8)
                && lhs.cueIndex == rhs.cueIndex
        }
    }

    public enum Refusal: Error, Sendable, Equatable {
        case unavailable, invalidSection, pairRejected, noCurrentCue
        case invalidWindow, invalidTiming, clippedTiming, limitExceeded, noReliableAnchor, ambiguous

        public var messageKey: String {
            switch self {
            case .noCurrentCue: "MessageReaderLinkedNoCurrentCue"
            case .unavailable, .pairRejected, .invalidSection: "MessageReaderLinkedUnavailable"
            case .limitExceeded, .invalidWindow: "MessageReaderLinkedLimitExceeded"
            case .invalidTiming, .clippedTiming: "MessageReaderLinkedInvalidTiming"
            case .noReliableAnchor, .ambiguous: "MessageReaderLinkedNoMatch"
            }
        }
    }

    public enum AdmissionResult {
        case ready(EPUBSectionAlignmentMap)
        case refused(Refusal)
    }

    struct CueWindowSelection: Sendable, Equatable {
        let anchorIndex: Int
        let cueIndices: Range<Int>
    }

    public let pair: EPUBPairIdentity
    public let receipt: PreparedReceipt
    /// Historical confirmation-time window selection data (never live playback authority).
    public let anchorCueIndex: Int
    public let windowCueIndices: Range<Int>
    public let anchorPlaybackTime: Double

    private let origin: ReaderContentSource
    private let pairingSessionToken: EPUBPairingSessionAuthority.SessionToken
    private let confirmedSelectionToken: EPUBPairing.SelectionToken
    private let transcriptCapture: SessionTranscriptModel.CurrentSlotCapture
    private var segments: [PreparedSegment]
    private var alignment: ExactWindowAlignment?
    private var cues: [MatchedCue]
    private var withdrawn = false

    private init(
        origin: ReaderContentSource, pair: EPUBPairIdentity,
        pairingSessionToken: EPUBPairingSessionAuthority.SessionToken,
        confirmedSelectionToken: EPUBPairing.SelectionToken,
        transcriptCapture: SessionTranscriptModel.CurrentSlotCapture,
        receipt: PreparedReceipt, anchorCueIndex: Int, windowCueIndices: Range<Int>,
        anchorPlaybackTime: Double, segments: [PreparedSegment],
        alignment: ExactWindowAlignment, cues: [MatchedCue]
    ) {
        self.origin = origin
        self.pair = pair
        self.pairingSessionToken = pairingSessionToken
        self.confirmedSelectionToken = confirmedSelectionToken
        self.transcriptCapture = transcriptCapture
        self.receipt = receipt
        self.anchorCueIndex = anchorCueIndex
        self.windowCueIndices = windowCueIndices
        self.anchorPlaybackTime = anchorPlaybackTime
        self.segments = segments
        self.alignment = alignment
        self.cues = cues
    }

    /// Evaluates whether genuine, non-blank, same-account identities exist for an explicit pair
    /// confirmation prompt. Fails closed when any library, item, or source identity is missing.
    public static func pairCandidate(
        origin: ReaderContentSource, readerModel: ReaderContainerModel, ebookLibraryID: String?,
        ebookTitle: String, transcriptModel: SessionTranscriptModel,
        capture: SessionTranscriptModel.CurrentSlotCapture
    ) -> PairCandidate? {
        guard readerModel.admitsDerivedContent(from: origin), transcriptModel.isCurrent(capture),
            capture.key.episodeId == nil, capture.key.serverConnectionID == origin.request.connectionID,
            origin.account.connectionID == capture.account.connectionID,
            origin.account.userID.utf8.elementsEqual(capture.account.userID.utf8),
            origin.pairingAuthority.sessionToken != nil,
            let ebookLibraryID, let audioLibraryID = capture.audioLibraryID,
            let ebookSourceID = origin.request.fileIno,
            let ebookItem = EPUBPairIdentity.Item(libraryID: ebookLibraryID, itemID: origin.request.itemID),
            let audioItem = EPUBPairIdentity.Item(libraryID: audioLibraryID, itemID: capture.key.libraryItemId),
            let pair = EPUBPairIdentity(
                account: capture.account, ebookItem: ebookItem, ebookSourceID: ebookSourceID,
                audioItem: audioItem, audioSourceIDs: capture.audioSourceIDs)
        else { return nil }
        return PairCandidate(ebookTitle: ebookTitle, audioTitle: capture.audioItemTitle, pair: pair)
    }

    /// Invoked only from an explicit user pair-confirmation action. Requires the fresh live
    /// candidate pair to equal `expectedPair` byte for byte before calling `EPUBPairing` with
    /// `.unverifiable` (never `.verified`, never persisted), then aligns a bounded contiguous cue
    /// window around the captured player's current cue via ``ExactWindowMatcher``.
    public static func confirmAndBuild(
        origin: ReaderContentSource, readerModel: ReaderContainerModel, ebookLibraryID: String?,
        ebookTitle: String, expectedPair: EPUBPairIdentity,
        transcriptModel: SessionTranscriptModel, capture: SessionTranscriptModel.CurrentSlotCapture,
        receipt: PreparedReceipt, segments: [PreparedSegment]
    ) -> AdmissionResult {
        guard
            let candidate = pairCandidate(
                origin: origin, readerModel: readerModel, ebookLibraryID: ebookLibraryID,
                ebookTitle: ebookTitle, transcriptModel: transcriptModel, capture: capture)
        else { return .refused(.unavailable) }
        guard candidate.pair == expectedPair else { return .refused(.pairRejected) }
        guard !receipt.requestID.isEmpty, receipt.rendererEpoch >= 0, receipt.openGeneration > 0,
            receipt.locationCFI.hasPrefix("epubcfi("), let section = makeAlignmentSection(from: segments)
        else { return .refused(.invalidSection) }
        guard let (transcript, playbackTime) = transcriptModel.currentTranscriptAndPlaybackTime(for: capture) else {
            return .refused(.unavailable)
        }
        let authority = origin.pairingAuthority
        guard let sessionToken = authority.sessionToken,
            let intent = authority.pairing.beginSelection(
                session: sessionToken, suggestion: EPUBPairSuggestion(pair: candidate.pair)),
            authority.pairing.applyEvidence(intent, evidence: .unverifiable),
            let preConfirm = authority.pairing.selectionToken(for: sessionToken),
            let request = authority.pairing.requestConfirmation(for: preConfirm),
            authority.pairing.confirm(request),
            let confirmedToken = authority.pairing.selectionToken(for: sessionToken)
        else { return .refused(.pairRejected) }

        func fail(_ refusal: Refusal) -> AdmissionResult {
            _ = authority.pairing.beginRevocation(for: confirmedToken)
            return .refused(refusal)
        }
        let selection: CueWindowSelection
        switch selectCueWindow(in: transcript, at: playbackTime) {
        case .success(let value): selection = value
        case .failure(let refusal): return fail(refusal)
        }
        let window: AlignmentWindow
        do throws(ExactAlignmentRejection) {
            window = try AlignmentWindow(transcript: transcript, cueIndices: selection.cueIndices)
        } catch {
            return fail(Self.mapRejection(error))
        }
        let alignment = ExactWindowMatcher.align(section: section, window: window)
        if case .rejected(let rejection) = alignment.outcome { return fail(Self.mapRejection(rejection)) }
        guard !alignment.spans.isEmpty else { return fail(.noReliableAnchor) }
        var matched: [MatchedCue] = []
        matched.reserveCapacity(alignment.spans.count)
        for span in alignment.spans {
            // ExactWindowMatcher emits scalar-aligned endpoints validated against AlignmentSection;
            // failing quote extraction is a defensive fail-closed check revoking the pair.
            guard transcript.cues.indices.contains(span.cueIndex),
                segments.indices.contains(span.startEndpoint.segmentIndex),
                let passageQuote = Self.extractPassageQuote(from: segments, span: span)
            else { return fail(.invalidSection) }
            matched.append(
                MatchedCue(
                    cueIndex: span.cueIndex, startTime: span.start, endTime: span.end,
                    text: transcript.cues[span.cueIndex].segment.text, passageQuote: passageQuote,
                    startSegmentIndex: span.startEndpoint.segmentIndex,
                    startSegmentUTF16Offset: span.startEndpoint.utf16Offset))
        }
        return .ready(
            EPUBSectionAlignmentMap(
                origin: origin, pair: candidate.pair, pairingSessionToken: sessionToken,
                confirmedSelectionToken: confirmedToken, transcriptCapture: capture, receipt: receipt,
                anchorCueIndex: selection.anchorIndex, windowCueIndices: selection.cueIndices,
                anchorPlaybackTime: playbackTime, segments: segments, alignment: alignment, cues: matched))
    }

    /// Deterministically builds a contiguous cue index range around the cue containing
    /// `playbackTime` under `AlignmentWindow`'s caps without snapping across gaps or skipping
    /// invalid/clipped/oversized cues.
    static func selectCueWindow(
        in transcript: TimedTranscript, at playbackTime: Double
    ) -> Result<CueWindowSelection, Refusal> {
        guard playbackTime.isFinite, let anchor = transcript.cue(at: playbackTime) else {
            return .failure(.noCurrentCue)
        }
        var low = 0
        var high = transcript.cues.count
        while low < high {
            let mid = (low + high) / 2
            if transcript.cues[mid].start < anchor.start { low = mid + 1 } else { high = mid }
        }
        guard low < transcript.cues.count,
            transcript.cues[low].start == anchor.start, transcript.cues[low].end == anchor.end
        else { return .failure(.noCurrentCue) }
        let anchorIndex = low
        guard !anchor.isClipped else { return .failure(.clippedTiming) }
        guard anchor.start.isFinite, anchor.end.isFinite, anchor.start >= 0, anchor.end > anchor.start else {
            return .failure(.invalidTiming)
        }
        guard
            let anchorUnits = boundedUTF16Count(
                anchor.segment.text, limit: min(AlignmentWindow.maxCueUnits, AlignmentWindow.maxTextUnits))
        else { return .failure(.limitExceeded) }

        func adjacentUnits(at index: Int, afterLeft: Bool, neighborTime: Double, remaining: Int) -> Int? {
            let cue = transcript.cues[index]
            guard !cue.isClipped, cue.start.isFinite, cue.end.isFinite, cue.start >= 0, cue.end > cue.start else {
                return nil
            }
            if afterLeft {
                guard cue.start >= neighborTime else { return nil }
            } else {
                guard neighborTime >= cue.end else { return nil }
            }
            return boundedUTF16Count(cue.segment.text, limit: min(AlignmentWindow.maxCueUnits, remaining))
        }

        var lower = anchorIndex
        var upper = anchorIndex + 1
        var totalUnits = anchorUnits
        var canGrowLeft = lower > 0
        var canGrowRight = upper < transcript.cues.count
        var preferRight = true
        while (upper - lower) < AlignmentWindow.maxCues && (canGrowLeft || canGrowRight) {
            if (preferRight && canGrowRight) || !canGrowLeft {
                if let units = adjacentUnits(
                    at: upper, afterLeft: true, neighborTime: transcript.cues[upper - 1].end,
                    remaining: AlignmentWindow.maxTextUnits - totalUnits)
                {
                    totalUnits += units
                    upper += 1
                    canGrowRight = upper < transcript.cues.count
                } else {
                    canGrowRight = false
                }
            } else {
                if let units = adjacentUnits(
                    at: lower - 1, afterLeft: false, neighborTime: transcript.cues[lower].start,
                    remaining: AlignmentWindow.maxTextUnits - totalUnits)
                {
                    totalUnits += units
                    lower -= 1
                    canGrowLeft = lower > 0
                } else {
                    canGrowLeft = false
                }
            }
            preferRight.toggle()
        }
        return .success(CueWindowSelection(anchorIndex: anchorIndex, cueIndices: lower..<upper))
    }

    public func isCurrent(
        transcriptModel: SessionTranscriptModel?, readerModel: ReaderContainerModel, currentReceipt: PreparedReceipt?
    ) -> Bool {
        guard !withdrawn, let transcriptModel, let currentReceipt, currentReceipt == receipt,
            readerModel.admitsDerivedContent(from: origin), transcriptModel.isCurrent(transcriptCapture),
            origin.pairingAuthority.sessionToken == pairingSessionToken,
            origin.pairingAuthority.pairing.selectionToken(for: pairingSessionToken) == confirmedSelectionToken
        else { withdraw(); return false }
        return true
    }

    public func matchedCues(
        transcriptModel: SessionTranscriptModel?, readerModel: ReaderContainerModel, currentReceipt: PreparedReceipt?
    ) -> [MatchedCue] {
        isCurrent(transcriptModel: transcriptModel, readerModel: readerModel, currentReceipt: currentReceipt)
            ? cues : []
    }

    public func verifiedTarget(
        forCueIndex cueIndex: Int, transcriptModel: SessionTranscriptModel?,
        readerModel: ReaderContainerModel, currentReceipt: PreparedReceipt?
    ) -> VerifiedTarget? {
        guard isCurrent(transcriptModel: transcriptModel, readerModel: readerModel, currentReceipt: currentReceipt),
            let alignment, let span = alignment.spans.first(where: { $0.cueIndex == cueIndex }),
            segments.indices.contains(span.startEndpoint.segmentIndex)
        else { return nil }
        return VerifiedTarget(
            receipt: receipt, segmentCFI: segments[span.startEndpoint.segmentIndex].cfi, cueIndex: cueIndex)
    }

    /// Read-only projection of this map's original genuine slot capture while all map, pair,
    /// derived-content source, receipt, and slot checks remain current. Does not confer frame,
    /// JS-grant, or audio-seek authority on its own.
    public func currentOriginalCapture(
        for target: VerifiedTarget, transcriptModel: SessionTranscriptModel?,
        readerModel: ReaderContainerModel, currentReceipt: PreparedReceipt?
    ) -> SessionTranscriptModel.CurrentSlotCapture? {
        guard
            verifiedTarget(
                forCueIndex: target.cueIndex, transcriptModel: transcriptModel,
                readerModel: readerModel, currentReceipt: currentReceipt) == target
        else { return nil }
        return transcriptCapture
    }

    public func revoke() {
        if !withdrawn { _ = origin.pairingAuthority.pairing.beginRevocation(for: confirmedSelectionToken) }
        withdraw()
    }

    public func withdraw() {
        withdrawn = true
        segments = []
        alignment = nil
        cues = []
    }

    private static func makeAlignmentSection(from segments: [PreparedSegment]) -> AlignmentSection? {
        guard !segments.isEmpty, segments.count <= AlignmentSection.maxSegments else { return nil }
        var offset = 0
        var built: [AlignmentSection.Segment] = []
        built.reserveCapacity(segments.count)
        for segment in segments {
            let count = segment.text.utf16.count
            guard count > 0, segment.start == offset, segment.end == offset + count,
                segment.cfi.hasPrefix("epubcfi(")
            else { return nil }
            offset += count
            built.append(.init(text: segment.text, anchor: segment.cfi, paragraph: segment.paragraph))
        }
        return try? AlignmentSection(segments: built)
    }

    private static func boundedUTF16Count(_ text: String, limit: Int) -> Int? {
        guard limit >= 0 else { return nil }
        var bytes = 0
        for _ in text.utf8 {
            bytes += 1
            if bytes > limit * 3 { return nil }
        }
        var units = 0
        for _ in text.utf16 {
            units += 1
            if units > limit { return nil }
        }
        return units
    }

    private static func extractPassageQuote(
        from segments: [PreparedSegment], span: ExactWindowAlignment.Span, limit: Int = maxPassageQuoteUTF16
    ) -> String? {
        let start = span.startEndpoint
        let end = span.endEndpoint
        guard limit > 0, segments.indices.contains(start.segmentIndex), segments.indices.contains(end.segmentIndex),
            start.segmentIndex <= end.segmentIndex,
            segments[start.segmentIndex].start + start.utf16Offset == span.sectionUTF16.lowerBound,
            segments[end.segmentIndex].start + end.utf16Offset == span.sectionUTF16.upperBound
        else { return nil }
        var raw = ""
        for index in start.segmentIndex...end.segmentIndex {
            let text = segments[index].text
            let utf16 = text.utf16
            let count = utf16.count
            let localStart = index == start.segmentIndex ? start.utf16Offset : 0
            let localEnd = index == end.segmentIndex ? end.utf16Offset : count
            guard localStart >= 0, localEnd <= count, localStart <= localEnd else { return nil }
            if localStart == localEnd { continue }
            let startIdx = utf16.index(utf16.startIndex, offsetBy: localStart)
            let endIdx = utf16.index(utf16.startIndex, offsetBy: localEnd)
            guard let scalarStart = String.UnicodeScalarView.Index(startIdx, within: text),
                let scalarEnd = String.UnicodeScalarView.Index(endIdx, within: text)
            else { return nil }
            raw.unicodeScalars.append(contentsOf: text.unicodeScalars[scalarStart..<scalarEnd])
        }
        guard !raw.isEmpty else { return nil }
        if raw.utf16.count <= limit { return raw }
        let contentLimit = max(limit - 1, 0)
        var bounded = ""
        var used = 0
        for character in raw {
            let units = character.utf16.count
            if used + units > contentLimit { break }
            bounded.append(character)
            used += units
        }
        bounded.append("…")
        return bounded
    }

    private static func mapRejection(_ rejection: ExactAlignmentRejection) -> Refusal {
        switch rejection {
        case .invalidWindow: .invalidWindow
        case .invalidTiming: .invalidTiming
        case .clippedTiming: .clippedTiming
        case .limitExceeded: .limitExceeded
        case .noReliableAnchor: .noReliableAnchor
        case .ambiguous: .ambiguous
        }
    }
}
