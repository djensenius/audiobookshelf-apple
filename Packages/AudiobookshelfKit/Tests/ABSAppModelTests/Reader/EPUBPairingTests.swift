import Foundation
import Testing

@testable import ABSAppModel

@MainActor
@Suite struct EPUBPairingTests {
    private static let account = SessionIdentity(
        connectionID: UUID(uuidString: "6F1E7C2A-3B4D-4E5F-8A9B-0C1D2E3F4A5B")!, userID: "user")
    private static let otherUser = SessionIdentity(connectionID: account.connectionID, userID: "other")
    private static let otherConnection = SessionIdentity(
        connectionID: UUID(uuidString: "0A1B2C3D-4E5F-4A6B-8C7D-9E0F1A2B3C4D")!, userID: "user")
    private static let ebookItem = EPUBPairIdentity.Item(libraryID: "ebooks", itemID: "book")!
    private static let audioItem = EPUBPairIdentity.Item(libraryID: "audio", itemID: "book")!

    private static func pair(
        account: SessionIdentity = account, ebookItem: EPUBPairIdentity.Item = ebookItem,
        ebook: String = "ebook", audioItem: EPUBPairIdentity.Item = audioItem,
        audio: [String] = ["track-1", "track-2"]
    ) -> EPUBPairIdentity {
        EPUBPairIdentity(
            account: account, ebookItem: ebookItem, ebookSourceID: ebook, audioItem: audioItem,
            audioSourceIDs: audio)!
    }

    /// Opaque synthetic assertions, not a way to verify real files.
    private static func evidence(
        ebook: String = "ebook-revision", audio: [String] = ["revision-1", "revision-2"],
        arrangement: String = "arrangement"
    ) -> EPUBPairRevisionEvidence {
        .verified(EPUBPairRevisions(ebook: ebook, audio: audio, arrangement: arrangement)!)
    }

    private static func authority(_ account: SessionIdentity = account) -> EPUBPairingSessionAuthority {
        let authority = EPUBPairingSessionAuthority()
        authority.activate(account: account, sessionID: 1)
        return authority
    }

    private static func request(
        _ policy: EPUBPairing, _ authority: EPUBPairingSessionAuthority
    ) throws -> EPUBPairing.ConfirmationRequest {
        let session = try #require(authority.sessionToken)
        let token = try #require(policy.selectionToken(for: session))
        return try #require(policy.requestConfirmation(for: token))
    }

    private static func canReuse(_ policy: EPUBPairing, _ authority: EPUBPairingSessionAuthority) -> Bool {
        guard let session = authority.sessionToken, let token = policy.selectionToken(for: session) else {
            return false
        }
        return policy.hasReusableConfirmation(for: token)
    }

    @Test func identityIncludesAccountItemsSourcesAndOrder() {
        let base = Self.pair()
        let otherLibrary = EPUBPairIdentity.Item(libraryID: "other", itemID: "book")!
        let otherItem = EPUBPairIdentity.Item(libraryID: "ebooks", itemID: "other")!
        let variants = [
            Self.pair(account: Self.otherUser),
            Self.pair(account: Self.otherConnection),
            Self.pair(ebookItem: otherLibrary),
            Self.pair(ebookItem: otherItem),
            Self.pair(ebook: "other"),
            Self.pair(audioItem: otherLibrary),
            Self.pair(audioItem: otherItem),
            Self.pair(audio: ["track-2", "track-1"]),
            Self.pair(audio: ["track-1", "other"]),
            Self.pair(audioItem: Self.ebookItem),
        ]
        #expect(variants.allSatisfy { $0 != base })
        let sameItem = Self.pair(audioItem: Self.ebookItem)
        #expect(sameItem.ebookItem == sameItem.audioItem)
        #expect(base.ebookItem != base.audioItem)
        #expect(Set(variants + [base]).count == variants.count + 1)
    }

    @Test func identityAndRevisionsRejectMissingParts() {
        #expect(EPUBPairIdentity.Item(libraryID: "", itemID: "book") == nil)
        #expect(EPUBPairIdentity.Item(libraryID: "library", itemID: " \n") == nil)
        #expect(
            EPUBPairIdentity(
                account: SessionIdentity(connectionID: Self.account.connectionID, userID: ""),
                ebookItem: Self.ebookItem, ebookSourceID: "ebook", audioItem: Self.audioItem,
                audioSourceIDs: ["track"]) == nil)
        #expect(
            EPUBPairIdentity(
                account: Self.account, ebookItem: Self.ebookItem, ebookSourceID: " ",
                audioItem: Self.audioItem, audioSourceIDs: ["track"]) == nil)
        #expect(
            EPUBPairIdentity(
                account: Self.account, ebookItem: Self.ebookItem, ebookSourceID: "ebook",
                audioItem: Self.audioItem, audioSourceIDs: []) == nil)
        #expect(
            EPUBPairIdentity(
                account: Self.account, ebookItem: Self.ebookItem, ebookSourceID: "ebook",
                audioItem: Self.audioItem, audioSourceIDs: ["track", ""]) == nil)
        #expect(EPUBPairRevisions(ebook: "", audio: ["revision"], arrangement: "order") == nil)
        #expect(EPUBPairRevisions(ebook: "revision", audio: [], arrangement: "order") == nil)
        #expect(EPUBPairRevisions(ebook: "revision", audio: [" "], arrangement: "order") == nil)
        #expect(EPUBPairRevisions(ebook: "revision", audio: ["revision"], arrangement: "") == nil)
    }

    @Test func suggestionRequiresExplicitConfirmation() throws {
        let authority = Self.authority()
        let policy = authority.pairing
        defer { withExtendedLifetime(authority) {} }
        let suggestion = EPUBPairSuggestion(pair: Self.pair())
        let session = try #require(authority.sessionToken)
        #expect(policy.select(session: session, suggestion: suggestion, evidence: Self.evidence()))
        #expect(!Self.canReuse(policy, authority))
        let request = try Self.request(policy, authority)
        #expect(!Self.canReuse(policy, authority))
        #expect(policy.confirm(request))
        #expect(Self.canReuse(policy, authority))
        #expect(!policy.confirm(request))
        // The policy has no alignment output: confirming a pair is not an alignment.
    }

    @Test func matchingEvidenceCanReuseConfirmation() throws {
        let authority = Self.authority()
        let policy = authority.pairing
        defer { withExtendedLifetime(authority) {} }
        let suggestion = EPUBPairSuggestion(pair: Self.pair())
        let session = try #require(authority.sessionToken)
        policy.select(session: session, suggestion: suggestion, evidence: Self.evidence())
        #expect(policy.confirm(try Self.request(policy, authority)))
        policy.select(session: session, suggestion: suggestion, evidence: Self.evidence())
        #expect(Self.canReuse(policy, authority))
    }

    @Test func changedEvidenceInvalidatesEvenIfOldEvidenceReturns() throws {
        let changes: [EPUBPairRevisionEvidence] = [
            Self.evidence(ebook: "changed"),
            Self.evidence(audio: ["changed", "revision-2"]),
            Self.evidence(audio: ["revision-2", "revision-1"]),
            Self.evidence(arrangement: "changed"),
            .unverifiable,
            Self.evidence(audio: ["revision-1"]),
        ]
        for change in changes {
            let authority = Self.authority()
            let policy = authority.pairing
            let suggestion = EPUBPairSuggestion(pair: Self.pair())
            let session = try #require(authority.sessionToken)
            policy.select(session: session, suggestion: suggestion, evidence: Self.evidence())
            #expect(policy.confirm(try Self.request(policy, authority)))
            policy.select(session: session, suggestion: suggestion, evidence: change)
            #expect(!Self.canReuse(policy, authority))
            policy.select(session: session, suggestion: suggestion, evidence: Self.evidence())
            #expect(!Self.canReuse(policy, authority))
            withExtendedLifetime(authority) {}
        }
    }

    @Test func unverifiableConfirmationIsOnlyForImmediateUse() throws {
        for evidence in [EPUBPairRevisionEvidence.unverifiable, Self.evidence(audio: ["revision-1"])] {
            let authority = Self.authority()
            let policy = authority.pairing
            let suggestion = EPUBPairSuggestion(pair: Self.pair())
            let session = try #require(authority.sessionToken)
            policy.select(session: session, suggestion: suggestion, evidence: evidence)
            #expect(policy.confirm(try Self.request(policy, authority)))
            #expect(!Self.canReuse(policy, authority))
            policy.select(session: session, suggestion: suggestion, evidence: evidence)
            #expect(!Self.canReuse(policy, authority))
            withExtendedLifetime(authority) {}
        }
    }

    @Test func changedPairOrOrderDoesNotReuseAnotherPair() throws {
        let authority = Self.authority()
        let policy = authority.pairing
        defer { withExtendedLifetime(authority) {} }
        let original = EPUBPairSuggestion(pair: Self.pair())
        let session = try #require(authority.sessionToken)
        policy.select(session: session, suggestion: original, evidence: Self.evidence())
        #expect(policy.confirm(try Self.request(policy, authority)))
        let reordered = EPUBPairSuggestion(pair: Self.pair(audio: ["track-2", "track-1"]))
        policy.select(session: session, suggestion: reordered, evidence: Self.evidence())
        #expect(!Self.canReuse(policy, authority))
        policy.select(session: session, suggestion: original, evidence: Self.evidence())
        #expect(Self.canReuse(policy, authority))
    }

    @Test func staleCallbacksAreRejectedOnEveryReplacement() throws {
        let authority = Self.authority()
        let policy = authority.pairing
        defer { withExtendedLifetime(authority) {} }
        let first = EPUBPairSuggestion(pair: Self.pair())
        let session = try #require(authority.sessionToken)
        policy.select(session: session, suggestion: first, evidence: Self.evidence())
        let sameSelection = try Self.request(policy, authority)
        policy.select(session: session, suggestion: first, evidence: Self.evidence())
        #expect(!policy.confirm(sameSelection))

        let oldPair = try Self.request(policy, authority)
        policy.select(
            session: session, suggestion: EPUBPairSuggestion(pair: Self.pair(ebook: "other")),
            evidence: Self.evidence())
        #expect(!policy.confirm(oldPair))

        let oldEvidence = try Self.request(policy, authority)
        policy.select(session: session, suggestion: first, evidence: .unverifiable)
        #expect(!policy.confirm(oldEvidence))

        let firstQuestion = try Self.request(policy, authority)
        let secondQuestion = try Self.request(policy, authority)
        #expect(!policy.confirm(firstQuestion))
        #expect(policy.confirm(secondQuestion))
    }

    @Test func delayedSelectionCannotReplaceNewerIntentOrDisturbItsQuestion() throws {
        let authority = Self.authority()
        let policy = authority.pairing
        let alias = authority.pairing
        let session = try #require(authority.sessionToken)
        let a = EPUBPairSuggestion(pair: Self.pair())
        let b = EPUBPairSuggestion(pair: Self.pair(ebook: "other"))

        // A has a reusable confirmation, so installing its late result would be observable.
        #expect(policy.select(session: session, suggestion: a, evidence: Self.evidence()))
        #expect(policy.confirm(try Self.request(policy, authority)))
        let oldQuestion = try Self.request(policy, authority)
        let delayedA = try #require(policy.beginSelection(session: session, suggestion: a))
        #expect(policy.selectionToken(for: session) == nil)
        #expect(!policy.confirm(oldQuestion))
        let newerB = try #require(alias.beginSelection(session: session, suggestion: b))
        #expect(!policy.applyEvidence(delayedA, evidence: Self.evidence()))
        #expect(policy.selectionToken(for: session) == nil)
        #expect(alias.applyEvidence(newerB, evidence: Self.evidence()))
        let bToken = try #require(alias.selectionToken(for: session))
        #expect(!alias.hasReusableConfirmation(for: bToken))
        let questionB = try Self.request(alias, authority)

        #expect(!policy.applyEvidence(delayedA, evidence: Self.evidence()))
        #expect(!policy.applyEvidence(newerB, evidence: .unverifiable))
        #expect(policy.selectionToken(for: session) == bToken)
        #expect(policy.confirm(questionB))
        #expect(!alias.hasReusableConfirmation(for: bToken))
        #expect(Self.canReuse(alias, authority))
    }

    @Test func staleEvidenceCannotInvalidateNewerEvidenceForSamePair() throws {
        let authority = Self.authority()
        let policy = authority.pairing
        let session = try #require(authority.sessionToken)
        let suggestion = EPUBPairSuggestion(pair: Self.pair())
        #expect(policy.select(session: session, suggestion: suggestion, evidence: Self.evidence()))
        #expect(policy.confirm(try Self.request(policy, authority)))
        let old = try #require(policy.beginSelection(session: session, suggestion: suggestion))
        let current = try #require(policy.beginSelection(session: session, suggestion: suggestion))
        #expect(policy.applyEvidence(current, evidence: Self.evidence()))
        let token = try #require(policy.selectionToken(for: session))
        #expect(policy.hasReusableConfirmation(for: token))
        #expect(!policy.applyEvidence(old, evidence: .unverifiable))
        #expect(policy.hasReusableConfirmation(for: token))
    }

    @Test func revokedSelectionTokenCannotRevokeOrInterruptReconfirmation() throws {
        let authority = Self.authority()
        let policy = authority.pairing
        let alias = authority.pairing
        let session = try #require(authority.sessionToken)
        let suggestion = EPUBPairSuggestion(pair: Self.pair())
        #expect(policy.select(session: session, suggestion: suggestion, evidence: Self.evidence()))
        #expect(policy.confirm(try Self.request(policy, authority)))
        let oldToken = try #require(policy.selectionToken(for: session))
        let oldQuestion = try Self.request(policy, authority)
        #expect(alias.revoke(oldToken))
        let newToken = try #require(policy.selectionToken(for: session))
        #expect(newToken != oldToken)
        #expect(!policy.confirm(oldQuestion))
        #expect(!policy.hasReusableConfirmation(for: oldToken))
        #expect(policy.requestConfirmation(for: oldToken) == nil)

        let newQuestion = try Self.request(alias, authority)
        #expect(!policy.revoke(oldToken))
        #expect(alias.confirm(newQuestion))
        let confirmedToken = try #require(policy.selectionToken(for: session))
        #expect(confirmedToken != newToken)
        #expect(alias.hasReusableConfirmation(for: confirmedToken))
        #expect(!policy.revoke(oldToken))
        #expect(!policy.revoke(newToken))
        #expect(alias.hasReusableConfirmation(for: confirmedToken))
        #expect(policy.revoke(confirmedToken))
        #expect(!Self.canReuse(alias, authority))
    }

    @Test func delayedRevocationCannotRemoveNewerConfirmationAcrossAliases() throws {
        let authority = Self.authority()
        let policy = authority.pairing
        let alias = authority.pairing
        let session = try #require(authority.sessionToken)
        let suggestion = EPUBPairSuggestion(pair: Self.pair())
        #expect(policy.select(session: session, suggestion: suggestion, evidence: Self.evidence()))
        #expect(policy.confirm(try Self.request(policy, authority)))
        let oldToken = try #require(policy.selectionToken(for: session))
        let oldQuestion = try Self.request(policy, authority)

        // The authoritative action begins now, even if its completion is delayed.
        let oldRevocation = try #require(alias.beginRevocation(for: oldToken))
        #expect(!Self.canReuse(policy, authority))
        #expect(!policy.confirm(oldQuestion))
        let revokedToken = try #require(policy.selectionToken(for: session))
        let newerQuestion = try Self.request(alias, authority)
        #expect(policy.confirm(newerQuestion))
        let confirmedToken = try #require(alias.selectionToken(for: session))
        #expect(confirmedToken != revokedToken)
        #expect(!alias.completeRevocation(oldRevocation))
        #expect(alias.beginRevocation(for: oldToken) == nil)
        #expect(alias.beginRevocation(for: revokedToken) == nil)
        #expect(alias.hasReusableConfirmation(for: confirmedToken))

        let validRevocation = try #require(policy.beginRevocation(for: confirmedToken))
        #expect(!Self.canReuse(alias, authority))
        let questionAfterRevocation = try Self.request(alias, authority)
        #expect(alias.completeRevocation(validRevocation))
        #expect(!policy.completeRevocation(validRevocation))
        #expect(policy.confirm(questionAfterRevocation))
        #expect(Self.canReuse(alias, authority))
    }

    @Test func revocationDuringEvidenceRefreshPreventsReuseButPreservesOtherPairs() throws {
        let authority = Self.authority()
        let policy = authority.pairing
        let alias = authority.pairing
        let session = try #require(authority.sessionToken)
        let a = EPUBPairSuggestion(pair: Self.pair())
        let b = EPUBPairSuggestion(pair: Self.pair(ebook: "other"))
        #expect(policy.select(session: session, suggestion: b, evidence: Self.evidence()))
        #expect(policy.confirm(try Self.request(policy, authority)))
        #expect(policy.select(session: session, suggestion: a, evidence: Self.evidence()))
        #expect(policy.confirm(try Self.request(policy, authority)))
        let oldToken = try #require(policy.selectionToken(for: session))
        let refresh = try #require(policy.beginSelection(session: session, suggestion: a))

        #expect(alias.beginRevocation(for: oldToken) == nil)
        let revocation = try #require(alias.beginRevocation(for: refresh))
        #expect(policy.selectionToken(for: session) == nil)
        #expect(policy.applyEvidence(refresh, evidence: Self.evidence()))
        #expect(!Self.canReuse(alias, authority))
        #expect(alias.beginRevocation(for: refresh) == nil)
        let question = try Self.request(policy, authority)
        #expect(!alias.completeRevocation(revocation))
        #expect(policy.confirm(question))
        #expect(!alias.completeRevocation(revocation))
        #expect(Self.canReuse(alias, authority))

        #expect(policy.select(session: session, suggestion: b, evidence: Self.evidence()))
        #expect(Self.canReuse(alias, authority))
    }

    @Test func pendingRevocationCanCompleteBeforeEvidenceWithoutRevivingConfirmation() throws {
        let authority = Self.authority()
        let policy = authority.pairing
        let alias = authority.pairing
        let session = try #require(authority.sessionToken)
        let suggestion = EPUBPairSuggestion(pair: Self.pair())
        #expect(policy.select(session: session, suggestion: suggestion, evidence: Self.evidence()))
        #expect(policy.confirm(try Self.request(policy, authority)))
        let refresh = try #require(policy.beginSelection(session: session, suggestion: suggestion))
        let revocation = try #require(policy.beginRevocation(for: refresh))
        #expect(alias.completeRevocation(revocation))
        #expect(!policy.completeRevocation(revocation))
        #expect(alias.applyEvidence(refresh, evidence: Self.evidence()))
        #expect(!Self.canReuse(policy, authority))
        #expect(policy.select(session: session, suggestion: suggestion, evidence: Self.evidence()))
        #expect(!Self.canReuse(alias, authority))
    }

    @Test func pendingRevocationRejectsStaleIntentsSessionsAndUnrelatedPairs() throws {
        let authority = Self.authority()
        let policy = authority.pairing
        let alias = authority.pairing
        let session = try #require(authority.sessionToken)
        let a = EPUBPairSuggestion(pair: Self.pair())
        let b = EPUBPairSuggestion(pair: Self.pair(ebook: "other"))
        #expect(policy.select(session: session, suggestion: a, evidence: Self.evidence()))
        #expect(policy.confirm(try Self.request(policy, authority)))
        #expect(policy.select(session: session, suggestion: b, evidence: Self.evidence()))
        #expect(policy.confirm(try Self.request(policy, authority)))
        let staleA = try #require(policy.beginSelection(session: session, suggestion: a))
        let currentB = try #require(alias.beginSelection(session: session, suggestion: b))
        #expect(policy.beginRevocation(for: staleA) == nil)
        let revocationB = try #require(alias.beginRevocation(for: currentB))
        #expect(policy.beginRevocation(for: staleA) == nil)
        #expect(policy.completeRevocation(revocationB))
        #expect(policy.applyEvidence(currentB, evidence: Self.evidence()))
        #expect(!Self.canReuse(alias, authority))
        #expect(policy.select(session: session, suggestion: a, evidence: Self.evidence()))
        #expect(Self.canReuse(alias, authority))

        let oldSessionIntent = try #require(policy.beginSelection(session: session, suggestion: a))
        authority.invalidate()
        #expect(alias.beginRevocation(for: oldSessionIntent) == nil)
        authority.activate(account: Self.account, sessionID: 1)
        #expect(alias.beginRevocation(for: oldSessionIntent) == nil)
        let reentered = try #require(authority.sessionToken)
        let current = try #require(policy.beginSelection(session: reentered, suggestion: a))
        let unrelatedAuthority = Self.authority()
        let unrelatedSession = try #require(unrelatedAuthority.sessionToken)
        let unrelated = try #require(
            unrelatedAuthority.pairing.beginSelection(session: unrelatedSession, suggestion: a))
        #expect(alias.beginRevocation(for: unrelated) == nil)
        #expect(alias.beginRevocation(for: oldSessionIntent) == nil)
        #expect(policy.applyEvidence(current, evidence: Self.evidence()))
        #expect(Self.canReuse(alias, authority))

        let beforeSwitch = try #require(policy.beginSelection(session: reentered, suggestion: a))
        let beforeSwitchRevocation = try #require(alias.beginRevocation(for: beforeSwitch))
        authority.activate(account: Self.otherUser, sessionID: 2)
        let otherSession = try #require(authority.sessionToken)
        let other = EPUBPairSuggestion(pair: Self.pair(account: Self.otherUser))
        let otherIntent = try #require(policy.beginSelection(session: otherSession, suggestion: other))
        #expect(!alias.completeRevocation(beforeSwitchRevocation))
        #expect(policy.beginRevocation(for: beforeSwitch) == nil)
        #expect(alias.applyEvidence(otherIntent, evidence: Self.evidence()))
        withExtendedLifetime(unrelatedAuthority) {}
    }

    @Test func revocationIntentsAreSupersededBySelectionRevocationAndSessionChanges() throws {
        let authority = Self.authority()
        let policy = authority.pairing
        let session = try #require(authority.sessionToken)
        let suggestion = EPUBPairSuggestion(pair: Self.pair())
        #expect(policy.select(session: session, suggestion: suggestion, evidence: Self.evidence()))
        let token = try #require(policy.selectionToken(for: session))
        let first = try #require(policy.beginRevocation(for: token))
        let secondToken = try #require(policy.selectionToken(for: session))
        let second = try #require(policy.beginRevocation(for: secondToken))
        #expect(!policy.completeRevocation(first))
        #expect(policy.completeRevocation(second))

        let thirdToken = try #require(policy.selectionToken(for: session))
        let third = try #require(policy.beginRevocation(for: thirdToken))
        let selection = try #require(policy.beginSelection(session: session, suggestion: suggestion))
        #expect(!policy.completeRevocation(third))
        #expect(policy.applyEvidence(selection, evidence: Self.evidence()))
        let pending = try Self.request(policy, authority)
        #expect(!policy.completeRevocation(third))
        #expect(policy.confirm(pending))

        let fourthToken = try #require(policy.selectionToken(for: session))
        let fourth = try #require(policy.beginRevocation(for: fourthToken))
        authority.invalidate()
        #expect(!policy.completeRevocation(fourth))
        authority.activate(account: Self.account, sessionID: 1)
        #expect(!policy.completeRevocation(fourth))
    }

    @Test func pendingIntentCannotCrossSessionOrClearNewerIntent() throws {
        let authority = Self.authority()
        let policy = authority.pairing
        let session = try #require(authority.sessionToken)
        let a = EPUBPairSuggestion(pair: Self.pair())
        let old = try #require(policy.beginSelection(session: session, suggestion: a))
        authority.invalidate()
        #expect(!policy.applyEvidence(old, evidence: Self.evidence()))
        authority.activate(account: Self.account, sessionID: 1)
        let newSession = try #require(authority.sessionToken)
        let current = try #require(policy.beginSelection(session: newSession, suggestion: a))
        #expect(!policy.applyEvidence(old, evidence: .unverifiable))
        #expect(policy.applyEvidence(current, evidence: Self.evidence()))
        #expect(!policy.applyEvidence(old, evidence: Self.evidence()))

        let previous = try #require(policy.beginSelection(session: newSession, suggestion: a))
        authority.activate(account: Self.otherUser, sessionID: 2)
        let otherSession = try #require(authority.sessionToken)
        let other = EPUBPairSuggestion(pair: Self.pair(account: Self.otherUser))
        let otherIntent = try #require(policy.beginSelection(session: otherSession, suggestion: other))
        #expect(!policy.applyEvidence(previous, evidence: Self.evidence()))
        #expect(policy.applyEvidence(otherIntent, evidence: Self.evidence()))
    }

    @Test func clearingAndIntentExhaustionFailClosed() throws {
        let authority = EPUBPairingSessionAuthority(initialIntentGeneration: UInt64.max - 2)
        authority.activate(account: Self.account, sessionID: 1)
        let policy = authority.pairing
        let session = try #require(authority.sessionToken)
        let suggestion = EPUBPairSuggestion(pair: Self.pair())
        let old = try #require(policy.beginSelection(session: session, suggestion: suggestion))
        #expect(policy.beginSelection(session: session, suggestion: nil) == nil)
        #expect(!policy.applyEvidence(old, evidence: Self.evidence()))
        #expect(policy.beginSelection(session: session, suggestion: suggestion) == nil)
        #expect(policy.selectionToken(for: session) == nil)
        authority.activate(account: Self.account, sessionID: 2)
        let reentered = try #require(authority.sessionToken)
        #expect(policy.beginSelection(session: reentered, suggestion: suggestion) == nil)
        #expect(!policy.applyEvidence(old, evidence: Self.evidence()))
    }

    @Test func authorityIsCheckedBeforeCallbacksAndOnSameAccountReentry() throws {
        let authority = Self.authority()
        let policy = authority.pairing
        let first = EPUBPairSuggestion(pair: Self.pair())
        let session = try #require(authority.sessionToken)
        policy.select(session: session, suggestion: first, evidence: Self.evidence())
        #expect(policy.confirm(try Self.request(policy, authority)))
        let pending = try Self.request(policy, authority)
        let oldSelection = try #require(policy.selectionToken(for: session))

        // The source expires before any lifecycle participant has run.
        authority.invalidate()
        #expect(!policy.hasReusableConfirmation(for: oldSelection))
        #expect(!policy.confirm(pending))
        #expect(policy.requestConfirmation(for: oldSelection) == nil)
        #expect(!policy.select(session: session, suggestion: first, evidence: Self.evidence()))

        // A rapid reentry, even with a reused session ID, cannot revive the old selection.
        authority.activate(account: Self.account, sessionID: 1)
        #expect(!policy.hasReusableConfirmation(for: oldSelection))
        #expect(!policy.confirm(pending))
        #expect(policy.requestConfirmation(for: oldSelection) == nil)
        #expect(!policy.select(session: session, suggestion: first, evidence: Self.evidence()))
        let reentered = try #require(authority.sessionToken)
        policy.select(session: reentered, suggestion: first, evidence: Self.evidence())
        #expect(policy.selectionToken(for: session) == nil)
        #expect(Self.canReuse(policy, authority))
        let currentPending = try Self.request(policy, authority)
        #expect(!policy.select(session: session, suggestion: first, evidence: .unverifiable))
        let unrelatedAuthority = Self.authority()
        let unrelatedSession = try #require(unrelatedAuthority.sessionToken)
        #expect(!policy.select(session: unrelatedSession, suggestion: first, evidence: .unverifiable))
        #expect(!policy.hasReusableConfirmation(for: oldSelection))
        #expect(policy.requestConfirmation(for: oldSelection) == nil)
        #expect(Self.canReuse(policy, authority))
        #expect(policy.confirm(currentPending))

        let rapidReturn = try Self.request(policy, authority)
        let rapidSelection = try #require(policy.selectionToken(for: reentered))
        authority.invalidate()
        authority.activate(account: Self.account, sessionID: 1)
        #expect(!policy.hasReusableConfirmation(for: rapidSelection))
        #expect(!policy.confirm(rapidReturn))
        #expect(policy.requestConfirmation(for: rapidSelection) == nil)
        let rapidSession = try #require(authority.sessionToken)
        policy.select(session: rapidSession, suggestion: first, evidence: Self.evidence())

        let stale = try Self.request(policy, authority)
        authority.activate(account: Self.account, sessionID: 2)
        #expect(!policy.confirm(stale))
        #expect(!Self.canReuse(policy, authority))
    }

    @Test func accountSwitchAndRevocationAreScopedAcrossAliases() throws {
        let authority = Self.authority()
        let policy = authority.pairing
        let alias = authority.pairing
        #expect(policy === alias)
        let first = EPUBPairSuggestion(pair: Self.pair())
        let other = EPUBPairSuggestion(pair: Self.pair(account: Self.otherUser))
        let session = try #require(authority.sessionToken)
        policy.select(session: session, suggestion: first, evidence: Self.evidence())
        #expect(policy.confirm(try Self.request(policy, authority)))
        let pending = try Self.request(alias, authority)
        let firstToken = try #require(policy.selectionToken(for: session))
        #expect(policy.revoke(firstToken))
        #expect(!Self.canReuse(alias, authority))
        #expect(!alias.confirm(pending))
        #expect(alias.confirm(try Self.request(policy, authority)))
        let replaced = try Self.request(alias, authority)
        policy.select(session: session, suggestion: first, evidence: Self.evidence())
        #expect(!alias.confirm(replaced))
        #expect(!alias.revoke(firstToken))
        #expect(Self.canReuse(alias, authority))
        let priorAccountToken = try #require(alias.selectionToken(for: session))

        authority.activate(account: Self.otherUser, sessionID: 2)
        let otherSession = try #require(authority.sessionToken)
        #expect(!Self.canReuse(alias, authority))
        #expect(!alias.select(session: otherSession, suggestion: first, evidence: Self.evidence()))
        #expect(alias.select(session: otherSession, suggestion: other, evidence: Self.evidence()))
        #expect(!Self.canReuse(alias, authority))
        #expect(alias.confirm(try Self.request(alias, authority)))
        let otherPending = try Self.request(alias, authority)
        #expect(!alias.revoke(priorAccountToken))
        #expect(!alias.hasReusableConfirmation(for: priorAccountToken))
        #expect(alias.requestConfirmation(for: priorAccountToken) == nil)
        #expect(Self.canReuse(alias, authority))
        #expect(policy.confirm(otherPending))
        #expect(alias.revoke(try #require(alias.selectionToken(for: otherSession))))
        #expect(!Self.canReuse(policy, authority))

        authority.activate(account: Self.account, sessionID: 3)
        policy.select(session: try #require(authority.sessionToken), suggestion: first, evidence: Self.evidence())
        #expect(Self.canReuse(policy, authority))
        authority.activate(account: Self.otherConnection, sessionID: 4)
        #expect(
            !policy.select(
                session: try #require(authority.sessionToken), suggestion: first, evidence: Self.evidence()))
    }

    @Test func authorityExhaustionAndDeallocationFailClosed() throws {
        let authority = EPUBPairingSessionAuthority(initialGeneration: UInt64.max - 1)
        authority.activate(account: Self.account, sessionID: 1)
        let policy = authority.pairing
        let suggestion = EPUBPairSuggestion(pair: Self.pair())
        let session = try #require(authority.sessionToken)
        #expect(policy.select(session: session, suggestion: suggestion, evidence: Self.evidence()))
        let request = try Self.request(policy, authority)
        authority.invalidate()
        authority.activate(account: Self.account, sessionID: 1)
        #expect(!policy.confirm(request))
        #expect(!policy.select(session: session, suggestion: suggestion, evidence: Self.evidence()))

        var shortLived: EPUBPairingSessionAuthority? = Self.authority()
        let orphan = try #require(shortLived?.pairing)
        let orphanSession = try #require(shortLived?.sessionToken)
        #expect(orphan.select(session: orphanSession, suggestion: suggestion, evidence: Self.evidence()))
        let orphanSelection = try #require(orphan.selectionToken(for: orphanSession))
        let orphanRequest = try Self.request(orphan, try #require(shortLived))
        shortLived = nil
        #expect(!orphan.confirm(orphanRequest))
        #expect(!orphan.hasReusableConfirmation(for: orphanSelection))
        #expect(!orphan.select(session: orphanSession, suggestion: suggestion, evidence: Self.evidence()))
    }

    @Test func canonicallyEquivalentOpaqueValuesStayDistinctIncludingHashKeys() throws {
        let composed = "\u{00e9}"
        let decomposed = "e\u{0301}"
        #expect(composed == decomposed)
        #expect(!composed.utf8.elementsEqual(decomposed.utf8))
        let composedAccount = SessionIdentity(connectionID: Self.account.connectionID, userID: composed)
        let decomposedAccount = SessionIdentity(connectionID: Self.account.connectionID, userID: decomposed)
        let composedItem = EPUBPairIdentity.Item(libraryID: composed, itemID: composed)!
        let decomposedLibrary = EPUBPairIdentity.Item(libraryID: decomposed, itemID: composed)!
        let decomposedItem = EPUBPairIdentity.Item(libraryID: composed, itemID: decomposed)!
        #expect(Set([composedItem, decomposedLibrary, decomposedItem]).count == 3)
        let base = Self.pair(account: composedAccount, ebookItem: composedItem, ebook: composed, audio: [composed])
        let same = Self.pair(account: composedAccount, ebookItem: composedItem, ebook: composed, audio: [composed])
        let variants = [
            Self.pair(account: decomposedAccount, ebookItem: composedItem, ebook: composed, audio: [composed]),
            Self.pair(account: composedAccount, ebookItem: decomposedLibrary, ebook: composed, audio: [composed]),
            Self.pair(account: composedAccount, ebookItem: composedItem, ebook: decomposed, audio: [composed]),
            Self.pair(account: composedAccount, ebookItem: composedItem, ebook: composed, audio: [decomposed]),
            Self.pair(
                account: composedAccount, ebookItem: composedItem, ebook: composed, audioItem: decomposedItem,
                audio: [composed]),
        ]
        #expect(base == same)
        #expect(base.hashValue == same.hashValue)
        #expect(Set(variants + [base, same]).count == variants.count + 1)
        var keyed = [base: "original"]
        for (index, variant) in variants.enumerated() { keyed[variant] = "\(index)" }
        #expect(keyed[same] == "original")

        let revision = EPUBPairRevisions(ebook: composed, audio: [composed], arrangement: composed)!
        let revisionSame = EPUBPairRevisions(ebook: composed, audio: [composed], arrangement: composed)!
        let revisionVariants = [
            EPUBPairRevisions(ebook: decomposed, audio: [composed], arrangement: composed)!,
            EPUBPairRevisions(ebook: composed, audio: [decomposed], arrangement: composed)!,
            EPUBPairRevisions(ebook: composed, audio: [composed], arrangement: decomposed)!,
        ]
        #expect(revision == revisionSame)
        #expect(revision.hashValue == revisionSame.hashValue)
        #expect(Set(revisionVariants + [revision, revisionSame]).count == 4)

        let authority = Self.authority(composedAccount)
        let policy = authority.pairing
        let suggestion = EPUBPairSuggestion(pair: base)
        let session = try #require(authority.sessionToken)
        for changed in revisionVariants {
            policy.select(session: session, suggestion: suggestion, evidence: .verified(revision))
            #expect(policy.confirm(try Self.request(policy, authority)))
            policy.select(session: session, suggestion: suggestion, evidence: .verified(changed))
            #expect(!Self.canReuse(policy, authority))
        }
        authority.activate(account: decomposedAccount, sessionID: 1)
        #expect(
            !policy.select(
                session: try #require(authority.sessionToken), suggestion: suggestion, evidence: .verified(revision)))
    }
}

/// Existing tests perform a fully synchronous action; production has no one-step selection API.
@MainActor
private extension EPUBPairing {
    @discardableResult
    func select(
        session: EPUBPairingSessionAuthority.SessionToken,
        suggestion: EPUBPairSuggestion?, evidence: EPUBPairRevisionEvidence
    ) -> Bool {
        guard let intent = beginSelection(session: session, suggestion: suggestion) else { return false }
        return applyEvidence(intent, evidence: evidence)
    }

    @discardableResult
    func revoke(_ token: SelectionToken) -> Bool {
        guard let intent = beginRevocation(for: token) else { return false }
        return completeRevocation(intent)
    }
}
