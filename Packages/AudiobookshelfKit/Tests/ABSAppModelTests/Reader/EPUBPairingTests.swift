import Foundation
import Testing

@testable import ABSAppModel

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

    private static func request(_ policy: inout EPUBPairing) throws -> EPUBPairing.ConfirmationRequest {
        let request = policy.requestConfirmation()
        return try #require(request)
    }

    private static func expectConfirmation(
        _ policy: inout EPUBPairing, _ request: EPUBPairing.ConfirmationRequest, accepted: Bool = true,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let result = policy.confirm(request)
        #expect(result == accepted, sourceLocation: sourceLocation)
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
        var policy = EPUBPairing()
        let suggestion = EPUBPairSuggestion(pair: Self.pair())
        let selected = policy.select(session: Self.account, suggestion: suggestion, evidence: Self.evidence())
        #expect(selected)
        #expect(!policy.hasReusableConfirmation)
        let request = try Self.request(&policy)
        #expect(!policy.hasReusableConfirmation)
        Self.expectConfirmation(&policy, request)
        #expect(policy.hasReusableConfirmation)
        Self.expectConfirmation(&policy, request, accepted: false)
        // The policy has no alignment output: confirming a pair is not an alignment.
    }

    @Test func matchingEvidenceCanReuseConfirmation() throws {
        var policy = EPUBPairing()
        let suggestion = EPUBPairSuggestion(pair: Self.pair())
        policy.select(session: Self.account, suggestion: suggestion, evidence: Self.evidence())
        let request = try Self.request(&policy)
        Self.expectConfirmation(&policy, request)
        policy.select(session: Self.account, suggestion: suggestion, evidence: Self.evidence())
        #expect(policy.hasReusableConfirmation)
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
            var policy = EPUBPairing()
            let suggestion = EPUBPairSuggestion(pair: Self.pair())
            policy.select(session: Self.account, suggestion: suggestion, evidence: Self.evidence())
            let request = try Self.request(&policy)
            Self.expectConfirmation(&policy, request)
            policy.select(session: Self.account, suggestion: suggestion, evidence: change)
            #expect(!policy.hasReusableConfirmation)
            policy.select(session: Self.account, suggestion: suggestion, evidence: Self.evidence())
            #expect(!policy.hasReusableConfirmation)
        }
    }

    @Test func unverifiableConfirmationIsOnlyForImmediateUse() throws {
        for evidence in [EPUBPairRevisionEvidence.unverifiable, Self.evidence(audio: ["revision-1"])] {
            var policy = EPUBPairing()
            let suggestion = EPUBPairSuggestion(pair: Self.pair())
            policy.select(session: Self.account, suggestion: suggestion, evidence: evidence)
            let request = try Self.request(&policy)
            Self.expectConfirmation(&policy, request)
            #expect(!policy.hasReusableConfirmation)
            policy.select(session: Self.account, suggestion: suggestion, evidence: evidence)
            #expect(!policy.hasReusableConfirmation)
        }
    }

    @Test func changedPairOrOrderDoesNotReuseAnotherPair() throws {
        var policy = EPUBPairing()
        let original = EPUBPairSuggestion(pair: Self.pair())
        policy.select(session: Self.account, suggestion: original, evidence: Self.evidence())
        let request = try Self.request(&policy)
        Self.expectConfirmation(&policy, request)
        let reordered = EPUBPairSuggestion(pair: Self.pair(audio: ["track-2", "track-1"]))
        policy.select(session: Self.account, suggestion: reordered, evidence: Self.evidence())
        #expect(!policy.hasReusableConfirmation)
        policy.select(session: Self.account, suggestion: original, evidence: Self.evidence())
        #expect(policy.hasReusableConfirmation)
    }

    @Test func staleCallbacksAreRejectedOnEveryReplacement() throws {
        var policy = EPUBPairing()
        let first = EPUBPairSuggestion(pair: Self.pair())
        policy.select(session: Self.account, suggestion: first, evidence: Self.evidence())
        let sameSelection = try Self.request(&policy)
        policy.select(session: Self.account, suggestion: first, evidence: Self.evidence())
        Self.expectConfirmation(&policy, sameSelection, accepted: false)

        let oldPair = try Self.request(&policy)
        policy.select(
            session: Self.account, suggestion: EPUBPairSuggestion(pair: Self.pair(ebook: "other")),
            evidence: Self.evidence())
        Self.expectConfirmation(&policy, oldPair, accepted: false)

        let oldEvidence = try Self.request(&policy)
        policy.select(session: Self.account, suggestion: first, evidence: .unverifiable)
        Self.expectConfirmation(&policy, oldEvidence, accepted: false)

        let firstQuestion = try Self.request(&policy)
        let secondQuestion = try Self.request(&policy)
        Self.expectConfirmation(&policy, firstQuestion, accepted: false)
        Self.expectConfirmation(&policy, secondQuestion)
    }

    @Test func accountSwitchAndReentryRejectOldCallbacks() throws {
        var policy = EPUBPairing()
        let first = EPUBPairSuggestion(pair: Self.pair())
        policy.select(session: Self.account, suggestion: first, evidence: Self.evidence())
        let oldRequest = try Self.request(&policy)
        let selected = policy.select(session: Self.otherUser, suggestion: first, evidence: Self.evidence())
        #expect(!selected)
        let noRequest = policy.requestConfirmation()
        #expect(noRequest == nil)
        Self.expectConfirmation(&policy, oldRequest, accepted: false)
        policy.select(session: Self.account, suggestion: first, evidence: Self.evidence())
        Self.expectConfirmation(&policy, oldRequest, accepted: false)
        let request = try Self.request(&policy)
        Self.expectConfirmation(&policy, request)

        for account in [Self.otherUser, Self.otherConnection] {
            let other = EPUBPairSuggestion(pair: Self.pair(account: account))
            policy.select(session: account, suggestion: other, evidence: Self.evidence())
            #expect(!policy.hasReusableConfirmation)
        }
        policy.select(session: nil, suggestion: first, evidence: Self.evidence())
        #expect(!policy.hasReusableConfirmation)
        policy.select(session: Self.account, suggestion: first, evidence: Self.evidence())
        #expect(policy.hasReusableConfirmation)
    }

    @Test func revocationIsScopedAndWithdrawsPendingQuestion() throws {
        var policy = EPUBPairing()
        let first = EPUBPairSuggestion(pair: Self.pair())
        let other = EPUBPairSuggestion(pair: Self.pair(account: Self.otherUser))
        policy.select(session: Self.account, suggestion: first, evidence: Self.evidence())
        let firstRequest = try Self.request(&policy)
        Self.expectConfirmation(&policy, firstRequest)
        policy.select(session: Self.otherUser, suggestion: other, evidence: Self.evidence())
        let otherRequest = try Self.request(&policy)
        Self.expectConfirmation(&policy, otherRequest)
        let pending = try Self.request(&policy)
        policy.revoke()
        Self.expectConfirmation(&policy, pending, accepted: false)
        #expect(!policy.hasReusableConfirmation)
        policy.select(session: Self.account, suggestion: first, evidence: Self.evidence())
        #expect(policy.hasReusableConfirmation)
        policy.revoke()
        #expect(!policy.hasReusableConfirmation)
        policy.select(session: Self.otherUser, suggestion: other, evidence: Self.evidence())
        #expect(!policy.hasReusableConfirmation)
    }
}
