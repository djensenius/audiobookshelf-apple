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

        public static func == (lhs: Self, rhs: Self) -> Bool {
            equalBytes(lhs.libraryID, rhs.libraryID) && equalBytes(lhs.itemID, rhs.itemID)
        }

        public func hash(into hasher: inout Hasher) {
            hashBytes(libraryID, into: &hasher)
            hashBytes(itemID, into: &hasher)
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

    public static func == (lhs: Self, rhs: Self) -> Bool {
        sameAccount(lhs.account, rhs.account) && lhs.ebookItem == rhs.ebookItem
            && equalBytes(lhs.ebookSourceID, rhs.ebookSourceID) && lhs.audioItem == rhs.audioItem
            && equalBytes(lhs.audioSourceIDs, rhs.audioSourceIDs)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(account.connectionID)
        hashBytes(account.userID, into: &hasher)
        hasher.combine(ebookItem)
        hashBytes(ebookSourceID, into: &hasher)
        hasher.combine(audioItem)
        hashBytes(audioSourceIDs, into: &hasher)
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

    public static func == (lhs: Self, rhs: Self) -> Bool {
        equalBytes(lhs.ebook, rhs.ebook) && equalBytes(lhs.audio, rhs.audio)
            && equalBytes(lhs.arrangement, rhs.arrangement)
    }

    public func hash(into hasher: inout Hasher) {
        hashBytes(ebook, into: &hasher)
        hashBytes(audio, into: &hasher)
        hashBytes(arrangement, into: &hasher)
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

/// Synchronous pairing admission for one opened book. The production producer is
/// `AccountManager.makeReaderContentSource`: its source checks credential identity and activation
/// at every admission, independently of delayed lifecycle/UI reconciliation. A successful action
/// is historical admission, not a capability for later presentation or source use.
@MainActor
public final class EPUBPairingSessionAuthority {
    public struct SessionToken: Sendable, Hashable {
        fileprivate let authorityID: UUID
        fileprivate let sessionID: UInt64
        fileprivate let generation: UInt64
    }

    fileprivate struct Session {
        let account: SessionIdentity
        let token: SessionToken
    }

    /// There is exactly one pairing store per authority; all references share its state.
    public private(set) lazy var pairing = EPUBPairing(
        authority: self, initialIntentGeneration: initialIntentGeneration)
    private var storedCurrent: Session?
    private weak var source: ReaderContentSource?
    private let requiresSource: Bool
    fileprivate var current: Session? {
        guard !requiresSource || source?.isCurrent == true else { return nil }
        return storedCurrent
    }
    fileprivate func accepts(_ pair: EPUBPairIdentity) -> Bool {
        guard requiresSource else { return true }
        guard let source else { return false }
        // Opaque ebookSourceID/revisions are still caller assertions, not resolved file identity.
        return pair.ebookItem.itemID.utf8.elementsEqual(source.request.itemID.utf8)
    }

    /// Captured by the operation's origin, never obtained again by a stale callback.
    public var sessionToken: SessionToken? { current?.token }
    private let id = UUID()
    private let initialIntentGeneration: UInt64
    private var generation: UInt64
    private var exhausted = false

    /// The nonzero starting values are test seams for overflow.
    init(initialGeneration: UInt64 = 0, initialIntentGeneration: UInt64 = 0, source: ReaderContentSource? = nil) {
        self.source = source
        requiresSource = source != nil
        generation = initialGeneration
        self.initialIntentGeneration = initialIntentGeneration
    }

    /// Each activation is a new authority instance,
    /// even if the lifecycle session ID and account happen to be equal to the previous ones.
    func activate(account: SessionIdentity, sessionID: UInt64) {
        guard advance(), !account.userID.isBlank else { return }
        storedCurrent = Session(
            account: account, token: SessionToken(authorityID: id, sessionID: sessionID, generation: generation))
    }

    /// Invalidates the current instance before a source transition or expiry.
    func invalidate() {
        _ = advance()
    }

    /// Never wrap: exhaustion permanently leaves this authority unavailable.
    private func advance() -> Bool {
        storedCurrent = nil
        guard !exhausted, generation < UInt64.max else {
            exhausted = true
            return false
        }
        generation += 1
        return true
    }
}

/// In-memory confirmation policy. It neither persists pairings nor computes alignment evidence.
///
/// The authoritative action owner must begin each selection, evidence change or revocation
/// synchronously, before any asynchronous work. A delayed completion must use its original intent,
/// never begin another one. Every operation checks the session authority synchronously; an old
/// selection cannot survive a session departure and reentry. The caller must bind evidence to the
/// actual sources used and report changes before use.
@MainActor
public final class EPUBPairing {
    public struct SelectionIntent: Sendable, Hashable {
        fileprivate let ownerID: UUID
        fileprivate let generation: UInt64
    }

    public struct SelectionToken: Sendable, Hashable {
        fileprivate let id: UUID
    }

    public struct ConfirmationRequest: Sendable, Hashable {
        fileprivate let id: UUID
    }

    public struct RevocationIntent: Sendable, Hashable {
        fileprivate let id: UUID
    }

    private struct Selection {
        let pair: EPUBPairIdentity
        let evidence: EPUBPairRevisionEvidence
        let session: EPUBPairingSessionAuthority.Session
        let token: SelectionToken
    }

    private struct PendingSelection {
        let intent: SelectionIntent
        let pair: EPUBPairIdentity
        let session: EPUBPairingSessionAuthority.Session
    }

    private enum RevocationTarget {
        case selection(SelectionToken)
        case pendingSelection(SelectionIntent)
    }

    private struct PendingRevocation {
        let intent: RevocationIntent
        let target: RevocationTarget
    }

    private weak var authority: EPUBPairingSessionAuthority?
    private let ownerID = UUID()
    private var intentGeneration: UInt64
    private var pendingSelection: PendingSelection?
    private var selection: Selection?
    private var pending: ConfirmationRequest?
    private var pendingRevocation: PendingRevocation?
    private var confirmations: [EPUBPairIdentity: EPUBPairRevisions] = [:]

    fileprivate init(authority: EPUBPairingSessionAuthority, initialIntentGeneration: UInt64) {
        self.authority = authority
        intentGeneration = initialIntentGeneration
    }

    private var currentSelection: Selection? {
        guard let selection, let current = authority?.current,
            current.token == selection.session.token,
            sameAccount(current.account, selection.session.account),
            sameAccount(current.account, selection.pair.account)
        else { return nil }
        return selection
    }

    private var currentPendingSelection: PendingSelection? {
        guard let pendingSelection, let current = authority?.current,
            current.token == pendingSelection.session.token,
            sameAccount(current.account, pendingSelection.session.account),
            sameAccount(current.account, pendingSelection.pair.account)
        else { return nil }
        return pendingSelection
    }

    /// Begins the action's selection synchronously, before fetching or computing evidence. It
    /// immediately withdraws the previous selection and question. A missing or mismatched
    /// suggestion clears them without an intent. A stale session does nothing.
    ///
    /// The caller must invoke this at the authoritative action, never from a delayed completion.
    /// The intent captures the pair, so an evidence result cannot silently change its target.
    @discardableResult
    public func beginSelection(
        session: EPUBPairingSessionAuthority.SessionToken,
        suggestion: EPUBPairSuggestion?
    ) -> SelectionIntent? {
        guard let current = authority?.current, current.token == session else { return nil }
        pendingSelection = nil
        pendingRevocation = nil
        pending = nil
        selection = nil
        // Never wrap and allow an old intent to become current again.
        guard intentGeneration < UInt64.max else { return nil }
        intentGeneration += 1
        guard let pair = suggestion?.pair, sameAccount(pair.account, current.account),
            authority?.accepts(pair) == true
        else { return nil }
        let intent = SelectionIntent(ownerID: ownerID, generation: intentGeneration)
        pendingSelection = PendingSelection(intent: intent, pair: pair, session: current)
        return intent
    }

    /// Applies evidence once, only for the latest intent and its still-current session. A stale
    /// result changes nothing, including another intent, selection, confirmation or question.
    @discardableResult
    public func applyEvidence(_ intent: SelectionIntent, evidence: EPUBPairRevisionEvidence) -> Bool {
        guard let pendingSelection = currentPendingSelection, pendingSelection.intent == intent
        else { return false }
        self.pendingSelection = nil
        pendingRevocation = nil
        let pair = pendingSelection.pair
        selection = Selection(
            pair: pair, evidence: evidence, session: pendingSelection.session, token: SelectionToken(id: UUID()))
        if let previous = confirmations[pair], evidence.revisions(for: pair) != previous {
            confirmations.removeValue(forKey: pair)
        }
        return true
    }

    /// A prior confirmation is reusable only for the captured current selection and its evidence.
    public func hasReusableConfirmation(for token: SelectionToken) -> Bool {
        guard let selection = currentSelection, selection.token == token,
            let revisions = selection.evidence.revisions(for: selection.pair)
        else { return false }
        return confirmations[selection.pair] == revisions
    }

    /// Captures this session's selection for an action; never returns another session's token.
    public func selectionToken(for session: EPUBPairingSessionAuthority.SessionToken) -> SelectionToken? {
        guard let selection = currentSelection, selection.session.token == session else { return nil }
        return selection.token
    }

    /// Starts a new explicit question, superseding any earlier question.
    public func requestConfirmation(for token: SelectionToken) -> ConfirmationRequest? {
        guard let selection = currentSelection, selection.token == token else { return nil }
        let request = ConfirmationRequest(id: UUID())
        pending = request
        return request
    }

    /// Accepts an explicit listener confirmation once. Unverifiable evidence authorizes only the
    /// immediate action represented by `true`; it is never saved as reusable confirmation.
    /// Success rotates the selection token; later actions must capture the new token at origin.
    @discardableResult
    public func confirm(_ request: ConfirmationRequest) -> Bool {
        guard let selection = currentSelection else {
            pending = nil
            return false
        }
        guard pending == request else { return false }
        pending = nil
        pendingRevocation = nil
        if let revisions = selection.evidence.revisions(for: selection.pair) {
            confirmations[selection.pair] = revisions
        } else {
            confirmations.removeValue(forKey: selection.pair)
        }
        self.selection = Selection(
            pair: selection.pair, evidence: selection.evidence, session: selection.session,
            token: SelectionToken(id: UUID()))
        return true
    }

    /// Begin synchronously at the authoritative revoke action, never from a delayed callback.
    /// Revocation takes effect immediately: reuse and the previous question are withdrawn, and
    /// the selection token rotates. The intent may only be used to acknowledge this revocation.
    @discardableResult
    public func beginRevocation(for token: SelectionToken) -> RevocationIntent? {
        guard let selection = currentSelection, selection.token == token else { return nil }
        pending = nil
        confirmations.removeValue(forKey: selection.pair)
        let newToken = SelectionToken(id: UUID())
        self.selection = Selection(
            pair: selection.pair, evidence: selection.evidence, session: selection.session,
            token: newToken)
        let intent = RevocationIntent(id: UUID())
        pendingRevocation = PendingRevocation(intent: intent, target: .selection(newToken))
        return intent
    }

    /// Begin synchronously at the authoritative revoke action for the pair captured by a
    /// still-current pending selection. Revocation is immediate; evidence may still arrive, but
    /// cannot reuse the revoked confirmation. A stale selection intent changes nothing.
    @discardableResult
    public func beginRevocation(for selectionIntent: SelectionIntent) -> RevocationIntent? {
        guard let pendingSelection = currentPendingSelection, pendingSelection.intent == selectionIntent
        else { return nil }
        confirmations.removeValue(forKey: pendingSelection.pair)
        let intent = RevocationIntent(id: UUID())
        pendingRevocation = PendingRevocation(intent: intent, target: .pendingSelection(selectionIntent))
        return intent
    }

    /// Acknowledges an unsuperseded revocation once. It performs no persistence or other I/O.
    /// Evidence arrival or a newer confirmation, revocation, selection or session makes a
    /// delayed completion a no-op.
    @discardableResult
    public func completeRevocation(_ intent: RevocationIntent) -> Bool {
        guard let pendingRevocation, pendingRevocation.intent == intent else { return false }
        switch pendingRevocation.target {
        case .selection(let token):
            guard currentSelection?.token == token else { return false }
        case .pendingSelection(let selectionIntent):
            guard currentPendingSelection?.intent == selectionIntent else { return false }
        }
        self.pendingRevocation = nil
        return true
    }
}

private func sameAccount(_ lhs: SessionIdentity, _ rhs: SessionIdentity) -> Bool {
    lhs.connectionID == rhs.connectionID && equalBytes(lhs.userID, rhs.userID)
}

private func equalBytes(_ lhs: String, _ rhs: String) -> Bool {
    lhs.utf8.elementsEqual(rhs.utf8)
}

private func equalBytes(_ lhs: [String], _ rhs: [String]) -> Bool {
    lhs.count == rhs.count && zip(lhs, rhs).allSatisfy { equalBytes($0, $1) }
}

private func hashBytes(_ value: String, into hasher: inout Hasher) {
    hasher.combine(Data(value.utf8))
}

private func hashBytes(_ values: [String], into hasher: inout Hasher) {
    hasher.combine(values.count)
    for value in values { hashBytes(value, into: &hasher) }
}

extension String {
    fileprivate var isBlank: Bool { trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}
