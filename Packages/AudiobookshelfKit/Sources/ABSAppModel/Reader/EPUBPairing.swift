import Foundation

/// The selected sources, not a claim that they contain the same work or narration.
public struct EPUBPairIdentity: Sendable, Hashable {
    public struct Item: Sendable, Hashable {
        public let libraryID: String
        public let itemID: String

        public init?(libraryID: String, itemID: String) {
            guard !libraryID.isBlank, !itemID.isBlank else { return nil }
            self.libraryID = libraryID
            self.itemID = itemID
        }
    }

    public let account: SessionIdentity
    public let ebookItem: Item
    public let ebookSourceID: String
    public let audioItem: Item
    /// Exact source IDs in playback order, not titles or track durations.
    public let audioSourceIDs: [String]

    public init?(
        account: SessionIdentity, ebookItem: Item, ebookSourceID: String,
        audioItem: Item, audioSourceIDs: [String]
    ) {
        guard !account.userID.isBlank, !ebookSourceID.isBlank, !audioSourceIDs.isEmpty,
            audioSourceIDs.allSatisfy({ !$0.isBlank })
        else { return nil }
        self.account = account
        self.ebookItem = ebookItem
        self.ebookSourceID = ebookSourceID
        self.audioItem = audioItem
        self.audioSourceIDs = audioSourceIDs
    }
}

/// A candidate, including one suggested by metadata. Constructing it never confirms a pairing.
public struct EPUBPairSuggestion: Sendable, Hashable {
    public let pair: EPUBPairIdentity

    public init(pair: EPUBPairIdentity) {
        self.pair = pair
    }
}

/// Caller-supplied evidence for the exact selected sources and their playback arrangement.
///
/// The caller must establish that each opaque revision identifies the actual bytes being used
/// and that `arrangement` identifies the relevant playback arrangement. File IDs, metadata,
/// sizes, timestamps, durations and cache keys are not such evidence. No producer of trustworthy
/// evidence exists in the app yet. This type does not verify its caller's assertion.
public struct EPUBPairRevisions: Sendable, Hashable {
    public let ebook: String
    /// One revision per audio source, in the pair's order.
    public let audio: [String]
    public let arrangement: String

    public init?(ebook: String, audio: [String], arrangement: String) {
        guard !ebook.isBlank, !audio.isEmpty, audio.allSatisfy({ !$0.isBlank }), !arrangement.isBlank else {
            return nil
        }
        self.ebook = ebook
        self.audio = audio
        self.arrangement = arrangement
    }
}

public enum EPUBPairRevisionEvidence: Sendable, Hashable {
    /// Missing, unavailable, or not reliably identified. Never reusable.
    case unverifiable
    /// An assertion by the caller, not verification by this policy.
    case verified(EPUBPairRevisions)

    fileprivate func revisions(for pair: EPUBPairIdentity) -> EPUBPairRevisions? {
        guard case .verified(let revisions) = self, revisions.audio.count == pair.audioSourceIDs.count else {
            return nil
        }
        return revisions
    }
}

/// In-memory confirmation policy. It neither persists pairings nor computes alignment evidence.
///
/// One owner must call `select` whenever its session, selection, or observed evidence changes,
/// including a replacement by the same value. A callback is accepted only for the latest request.
/// The caller must bind evidence to the actual sources used and report changes before use.
public struct EPUBPairing: Sendable {
    public struct ConfirmationRequest: Sendable, Hashable {
        fileprivate let id: UUID
    }

    private struct Selection: Sendable {
        let pair: EPUBPairIdentity
        let evidence: EPUBPairRevisionEvidence
    }

    private var selection: Selection?
    private var pending: ConfirmationRequest?
    private var confirmations: [EPUBPairIdentity: EPUBPairRevisions] = [:]

    public init() {}

    /// Replaces the active selection and invalidates outstanding callbacks, even for equal values.
    /// A mismatch or missing session clears the selection. Observed changed or unverifiable
    /// evidence also discards that pair's old confirmation, even if its old revisions later return.
    @discardableResult
    public mutating func select(
        session: SessionIdentity?, suggestion: EPUBPairSuggestion?, evidence: EPUBPairRevisionEvidence
    ) -> Bool {
        pending = nil
        selection = nil
        guard let session, let pair = suggestion?.pair, pair.account == session else { return false }
        selection = Selection(pair: pair, evidence: evidence)
        if let previous = confirmations[pair], evidence.revisions(for: pair) != previous {
            confirmations.removeValue(forKey: pair)
        }
        return true
    }

    /// A prior explicit confirmation is reusable only for this account, pair and verified evidence.
    public var hasReusableConfirmation: Bool {
        guard let selection, let revisions = selection.evidence.revisions(for: selection.pair) else { return false }
        return confirmations[selection.pair] == revisions
    }

    /// Starts a new explicit question, superseding any earlier question.
    public mutating func requestConfirmation() -> ConfirmationRequest? {
        guard selection != nil else { return nil }
        let request = ConfirmationRequest(id: UUID())
        pending = request
        return request
    }

    /// Accepts an explicit listener confirmation once. Unverifiable evidence authorizes only the
    /// immediate action represented by `true`; it is never saved as reusable confirmation.
    @discardableResult
    public mutating func confirm(_ request: ConfirmationRequest) -> Bool {
        guard pending == request, let selection else { return false }
        pending = nil
        if let revisions = selection.evidence.revisions(for: selection.pair) {
            confirmations[selection.pair] = revisions
        } else {
            confirmations.removeValue(forKey: selection.pair)
        }
        return true
    }

    /// Revokes only the active account's selected pair and withdraws its outstanding question.
    public mutating func revoke() {
        pending = nil
        if let selection { confirmations.removeValue(forKey: selection.pair) }
    }
}

extension String {
    fileprivate var isBlank: Bool { trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}
