import ABSAPI
import ABSCore
import Foundation
import Security
import Synchronization
import Testing

@testable import ABSAppModel

/// Records successful storage mutations, and can hold them before or after they commit. The
/// blocking gates model Keychain IPC on ConnectionCredentials' dedicated serial executor.
private final class IdentityKeychain: TranscriptAuthorityTestKeychain {
    let backing = InMemoryKeychain()
    private let mutations = Mutex<[Data?]>([])
    private let nextWrite = Mutex<StubGate?>(nil)
    private let committedWrite = Mutex<StubGate?>(nil)
    private let nextDelete = Mutex<StubGate?>(nil)
    private let committedDelete = Mutex<StubGate?>(nil)

    var writes: [Data?] { mutations.withLock { $0 } }

    func holdNextWrite() -> StubGate {
        let gate = StubGate()
        nextWrite.withLock { $0 = gate }
        return gate
    }

    func holdNextCommittedWrite() -> StubGate {
        let gate = StubGate()
        committedWrite.withLock { $0 = gate }
        return gate
    }

    func holdNextDelete() -> StubGate {
        let gate = StubGate()
        nextDelete.withLock { $0 = gate }
        return gate
    }

    func holdNextCommittedDelete() -> StubGate {
        let gate = StubGate()
        committedDelete.withLock { $0 = gate }
        return gate
    }

    func data(for item: KeychainItem) throws(KeychainError) -> Data? {
        try backing.data(for: item)
    }

    func add(_ data: Data, for item: KeychainItem, accessibility: KeychainAccessibility) throws(KeychainError) -> Bool {
        let added = try backing.add(data, for: item, accessibility: accessibility)
        if added { mutations.withLock { $0.append(data) } }
        return added
    }

    func set(_ data: Data, for item: KeychainItem, accessibility: KeychainAccessibility) throws(KeychainError) {
        let gate = nextWrite.withLock { gate in
            defer { gate = nil }
            return gate
        }
        hold(gate)
        try backing.set(data, for: item, accessibility: accessibility)
        mutations.withLock { $0.append(data) }
        let committed = committedWrite.withLock { gate in
            defer { gate = nil }
            return gate
        }
        hold(committed)
    }

    func delete(_ item: KeychainItem) throws(KeychainError) {
        let gate = nextDelete.withLock { gate in
            defer { gate = nil }
            return gate
        }
        hold(gate)
        try backing.delete(item)
        mutations.withLock { $0.append(nil) }
        let committed = committedDelete.withLock { gate in
            defer { gate = nil }
            return gate
        }
        hold(committed)
    }

    private func hold(_ gate: StubGate?) {
        guard let gate else { return }
        let opened = DispatchSemaphore(value: 0)
        gate.hold { opened.signal() }
        if opened.wait(timeout: .now() + 20) == .timedOut {
            Issue.record("A held credential mutation wasn't released")
        }
    }
}

@Suite(.timeLimit(.minutes(1))) struct ConnectionCredentialIdentityTests {
    enum Mutation: Sendable, Equatable {
        case replace, remove
    }

    private struct Envelope: Decodable {
        let session: StoredSession?
        let customHeaders: [String: String]
        let sessionInstanceID: UUID?
    }

    private let first = AuthTokens(accessToken: "access-1", refreshToken: "refresh-1")
    private let second = AuthTokens(accessToken: "access-2", refreshToken: "refresh-2")
    private let headers = ["X-Proxy": "old"]
    private let registry = TranscriptWriterRegistry()

    private func provider(_ keychain: IdentityKeychain, _ id: UUID) -> ConnectionCredentials {
        ConnectionCredentials(
            connectionID: id, testingKeychain: keychain, testingTranscriptRegistry: registry
        ) { _, _, _ in
            Issue.record("Storage identity must not expire a session")
        }
    }

    private func authorityProvider(_ keychain: IdentityKeychain, _ id: UUID) -> ConnectionCredentials {
        ConnectionCredentials(connectionID: id, testingKeychain: keychain, testingTranscriptRegistry: registry) {
            _, _, _ in
        }
    }

    private func stored(_ keychain: IdentityKeychain, _ id: UUID) throws -> Envelope {
        let data = try #require(try keychain.backing.data(for: CredentialVault.item(id)))
        return try JSONDecoder().decode(Envelope.self, from: data)
    }

    /// Old envelopes, including ones whose optional identity field is not usable.
    private func seed(_ keychain: IdentityKeychain, _ id: UUID, identityJSON: String?) throws {
        let identity = identityJSON.map { #","sessionInstanceID":\#($0)"# } ?? ""
        let json =
            #"{"session":{"accessToken":"access-1","refreshToken":"refresh-1"},"customHeaders":{"X-Proxy":"old"}\#(identity)}"#
        try keychain.backing.set(
            Data(json.utf8), for: CredentialVault.item(id), accessibility: .afterFirstUnlock)
    }

    @Test func identicalSignInsHaveDistinctPersistedIdentities() async throws {
        let keychain = IdentityKeychain()
        let id = UUID()
        let credentials = provider(keychain, id)
        let cookies = try #require(OpenIDSessionCookies(authMethod: "openid-mobile", idToken: "id-token"))
        let session = StoredSession(tokens: first, openIDSession: cookies)
        _ = try await credentials.signIn(session, customHeaders: headers)
        let original = try #require(try await credentials.loadIdentifiedSession().sessionInstanceID)
        _ = try await credentials.signIn(session, customHeaders: headers)
        let replacement = try #require(try await credentials.loadIdentifiedSession().sessionInstanceID)

        #expect(original != replacement)
        #expect(keychain.writes.count == 2)
        for (data, identity) in zip(keychain.writes, [original, replacement]) {
            let envelope = try JSONDecoder().decode(Envelope.self, from: #require(data))
            #expect(envelope.session == session && envelope.customHeaders == headers)
            #expect(envelope.sessionInstanceID == identity)
        }
        let relaunched = try await provider(keychain, id).loadIdentifiedSession()
        #expect(relaunched.session == session && relaunched.sessionInstanceID == replacement)
        #expect(keychain.writes.count == 2)
        #expect(keychain.backing.accessibility(of: CredentialVault.item(id)) == .afterFirstUnlock)
    }

    @Test(arguments: [nil, "null", #""not-a-uuid""#, "42", "{}", "[]", "true"] as [String?])
    func legacyOrMalformedIdentityMigratesWithoutLosingCredentials(identityJSON: String?) async throws {
        let keychain = IdentityKeychain()
        let id = UUID()
        try seed(keychain, id, identityJSON: identityJSON)
        let credentials = provider(keychain, id)
        let loaded = try await credentials.loadIdentifiedSession()
        let identity = try #require(loaded.sessionInstanceID)

        #expect(loaded.session?.tokens == first)
        #expect(try await credentials.load().customHeaders == headers)
        #expect(try await credentials.loadSession().generation == 0)
        #expect(try await !credentials.loadSession().storedBySignIn)
        #expect(keychain.writes.count == 1)
        let envelope = try stored(keychain, id)
        #expect(envelope.session == loaded.session && envelope.customHeaders == headers)
        #expect(envelope.sessionInstanceID == identity)
        #expect(try await provider(keychain, id).loadIdentifiedSession().sessionInstanceID == identity)
        #expect(keychain.writes.count == 1)
    }

    @Test func legacyOpenIDCookiesSurviveMigrationAndReconstruction() async throws {
        let keychain = IdentityKeychain()
        let id = UUID()
        let legacy = #"""
            {
                "session": {
                    "accessToken": "access-1",
                    "refreshToken": "refresh-1",
                    "openIDSession": {"authMethod": "openid-mobile", "idToken": "legacy-id-token"}
                },
                "customHeaders": {"X-Proxy": "old"}
            }
            """#
        try keychain.backing.set(
            Data(legacy.utf8), for: CredentialVault.item(id), accessibility: .afterFirstUnlock)
        #expect(try stored(keychain, id).sessionInstanceID == nil)
        let cookies = try #require(OpenIDSessionCookies(authMethod: "openid-mobile", idToken: "legacy-id-token"))
        let expected = StoredSession(tokens: first, openIDSession: cookies)

        let migrated = try await provider(keychain, id).loadIdentifiedSession()
        let identity = try #require(migrated.sessionInstanceID)
        #expect(migrated.session == expected)
        let envelope = try stored(keychain, id)
        #expect(envelope.session == expected && envelope.customHeaders == headers)
        #expect(envelope.sessionInstanceID == identity)
        let reconstructed = try await provider(keychain, id).loadIdentifiedSession()
        #expect(reconstructed.session == expected && reconstructed.sessionInstanceID == identity)
        #expect(keychain.writes.count == 1)
    }

    @Test func failedMigrationKeepsCredentialsAndRetriesWithoutPublishingIdentity() async throws {
        let keychain = IdentityKeychain()
        let id = UUID()
        try seed(keychain, id, identityJSON: nil)
        let originalData = try keychain.backing.data(for: CredentialVault.item(id))
        keychain.backing.failWrites(with: errSecInteractionNotAllowed)
        let credentials = provider(keychain, id)
        let loaded = try await credentials.loadIdentifiedSession()

        #expect(loaded.session?.tokens == first && loaded.sessionInstanceID == nil)
        #expect(await credentials.tokens() == first)
        #expect(try await credentials.load().customHeaders == headers)
        #expect(try keychain.backing.data(for: CredentialVault.item(id)) == originalData)
        #expect(keychain.writes.isEmpty)
        let failedRelaunch = try await provider(keychain, id).loadIdentifiedSession()
        #expect(failedRelaunch.session?.tokens == first && failedRelaunch.sessionInstanceID == nil)

        keychain.backing.failWrites(with: nil)
        let identity = try #require(try await credentials.loadIdentifiedSession().sessionInstanceID)
        #expect(try stored(keychain, id).sessionInstanceID == identity)
        #expect(try await provider(keychain, id).loadIdentifiedSession().sessionInstanceID == identity)
        #expect(keychain.writes.count == 1)
    }

    @Test func refreshCanPersistAPendingMigrationTogetherWithRotatedTokens() async throws {
        let keychain = IdentityKeychain()
        let id = UUID()
        try seed(keychain, id, identityJSON: nil)
        keychain.backing.failWrites(with: errSecInteractionNotAllowed)
        let credentials = provider(keychain, id)
        _ = try await credentials.load()
        #expect(await credentials.replaceTokens(expected: first, with: second))
        let pending = try await credentials.loadIdentifiedSession()
        #expect(pending.session?.tokens == second && pending.sessionInstanceID == nil)
        #expect(try stored(keychain, id).session?.tokens == first)

        keychain.backing.failWrites(with: nil)
        let saved = try await credentials.loadIdentifiedSession()
        let identity = try #require(saved.sessionInstanceID)
        let envelope = try stored(keychain, id)
        #expect(envelope.session?.tokens == second && envelope.sessionInstanceID == identity)
        #expect(envelope.customHeaders == headers && keychain.writes.count == 1)
        let relaunched = try await provider(keychain, id).loadIdentifiedSession()
        #expect(relaunched.session == saved.session && relaunched.sessionInstanceID == identity)
    }

    @Test func failedSignInPreservesTheEntirePreviousEnvelope() async throws {
        let keychain = IdentityKeychain()
        let id = UUID()
        let credentials = provider(keychain, id)
        _ = try await credentials.signIn(StoredSession(tokens: first, openIDSession: nil), customHeaders: headers)
        let before = try await credentials.loadIdentifiedSession()
        let originalData = try keychain.backing.data(for: CredentialVault.item(id))
        keychain.backing.failWrites(with: errSecInteractionNotAllowed)

        await #expect(throws: KeychainError.self) {
            try await credentials.signIn(
                StoredSession(tokens: second, openIDSession: nil), customHeaders: ["New": "yes"])
        }
        let after = try await credentials.loadIdentifiedSession()
        #expect(after.session == before.session && after.sessionInstanceID == before.sessionInstanceID)
        #expect(try keychain.backing.data(for: CredentialVault.item(id)) == originalData)
        #expect(keychain.writes.count == 1)
        #expect(try await provider(keychain, id).loadIdentifiedSession().sessionInstanceID == before.sessionInstanceID)
    }

    @Test func failedRefreshWriteKeepsIdentityAndRetriesTheRotatedPair() async throws {
        let keychain = IdentityKeychain()
        let id = UUID()
        let credentials = provider(keychain, id)
        _ = try await credentials.signIn(StoredSession(tokens: first, openIDSession: nil), customHeaders: headers)
        let identity = try #require(try await credentials.loadIdentifiedSession().sessionInstanceID)
        keychain.backing.failWrites(with: errSecInteractionNotAllowed)
        #expect(await credentials.replaceTokens(expected: first, with: second))
        let pending = try await credentials.loadIdentifiedSession()
        #expect(pending.session?.tokens == second && pending.sessionInstanceID == identity)
        let old = try stored(keychain, id)
        #expect(old.session?.tokens == first && old.sessionInstanceID == identity)
        #expect(keychain.writes.count == 1)

        keychain.backing.failWrites(with: nil)
        _ = try await credentials.load()
        let relaunched = try await provider(keychain, id).loadIdentifiedSession()
        #expect(relaunched.session?.tokens == second && relaunched.sessionInstanceID == identity)
        #expect(keychain.writes.count == 2)
    }

    @Test(arguments: [false, true])
    func legacyMigrationKeepsRefreshAndExpiryBoundToTheirSession(migrationWriteFails: Bool) async throws {
        let keychain = IdentityKeychain()
        let id = UUID()
        try seed(keychain, id, identityJSON: nil)
        let expiries = Mutex(0)
        let credentials = ConnectionCredentials(
            connectionID: id, testingKeychain: keychain, testingTranscriptRegistry: registry
        ) {
            _, _, deleteFailed in
            #expect(!deleteFailed)
            expiries.withLock { $0 += 1 }
        }
        if migrationWriteFails { keychain.backing.failWrites(with: errSecInteractionNotAllowed) }
        let old = try #require(await credentials.tokenSnapshot())
        let original = try await credentials.loadIdentifiedSession()
        #expect(old.tokens == first && old.sessionInitialTokens == first)
        #expect((original.sessionInstanceID == nil) == migrationWriteFails)

        // A failed identical-token sign-in must leave the old snapshot usable, even when its
        // identity migration is also pending. Neither headers nor credentials may be replaced.
        let beforeFailedSignIn = try keychain.backing.data(for: CredentialVault.item(id))
        keychain.backing.failWrites(with: errSecInteractionNotAllowed)
        await #expect(throws: KeychainError.self) {
            try await credentials.signIn(
                StoredSession(tokens: first, openIDSession: nil), customHeaders: ["X-Proxy": "new"])
        }
        #expect(await credentials.tokenSnapshot() == old)
        #expect(try await credentials.loadIdentifiedSession().sessionInstanceID == original.sessionInstanceID)
        #expect(try keychain.backing.data(for: CredentialVault.item(id)) == beforeFailedSignIn)

        let refreshGate = StubGate()
        defer { refreshGate.open() }
        let refreshing = Task {
            try await credentials.refreshTokens(old) {
                await refreshGate.pass()
                #expect(await !credentials.replaceTokens(expected: old, with: second))
            }
        }
        await refreshGate.arrived()
        let expiryJoined = StubGate()
        await credentials.observeRefreshJoins { expiryJoined.reach() }
        let expiring = Task { await credentials.expireSessionAfterRefreshes(ifCurrent: old) }
        await expiryJoined.arrived()

        keychain.backing.failWrites(with: nil)
        let migrated = try await credentials.loadIdentifiedSession()
        let migratedIdentity = try #require(migrated.sessionInstanceID)
        #expect(migrated.session?.tokens == first)
        #expect(await credentials.tokenSnapshot() == old)
        #expect(try stored(keychain, id).sessionInstanceID == migratedIdentity)
        // Publishing a successfully migrated identity must not split an existing refresh.
        let refreshJoined = StubGate()
        await credentials.observeRefreshJoins { refreshJoined.reach() }
        let joining = Task {
            let snapshot = try #require(await credentials.tokenSnapshot())
            return try await credentials.refreshTokens(snapshot) { Issue.record("Migration split a refresh") }
        }
        await refreshJoined.arrived()

        _ = try await credentials.signIn(
            StoredSession(tokens: first, openIDSession: nil), customHeaders: ["X-Proxy": "new"])
        let replacement = try #require(await credentials.tokenSnapshot())
        let replacementIdentity = try #require(try await credentials.loadIdentifiedSession().sessionInstanceID)
        #expect(replacement.tokens == old.tokens && replacement != old)
        #expect(replacementIdentity != migratedIdentity)
        #expect(await !credentials.replaceTokens(expected: old, with: second))
        #expect(await !credentials.expireSession(ifCurrent: old))
        #expect(try await !credentials.refreshTokens(old) { Issue.record("Stale refresh ran") })
        refreshGate.open()
        #expect(try await refreshing.value)
        #expect(try await joining.value)
        #expect(await !expiring.value)
        #expect(expiries.withLock { $0 } == 0)
        let kept = try stored(keychain, id)
        #expect(kept.session?.tokens == first && kept.sessionInstanceID == replacementIdentity)
        #expect(kept.customHeaders == ["X-Proxy": "new"])

        // A rotated pair whose write fails remains usable with the replacement's snapshot
        // generation and durable identity. Retrying persistence must not create another session.
        keychain.backing.failWrites(with: errSecInteractionNotAllowed)
        #expect(await credentials.replaceTokens(expected: replacement, with: second))
        let pending = try #require(await credentials.tokenSnapshot())
        #expect(pending.tokens == second && pending.sessionInitialTokens == first)
        #expect(pending.sessionGeneration == replacement.sessionGeneration)
        #expect(try await credentials.loadIdentifiedSession().sessionInstanceID == replacementIdentity)
        #expect(try stored(keychain, id).session?.tokens == first)
        #expect(await !credentials.expireSession(ifCurrent: replacement))
        keychain.backing.failWrites(with: nil)
        let saved = try await credentials.loadIdentifiedSession()
        #expect(saved.session?.tokens == second && saved.sessionInstanceID == replacementIdentity)
        #expect(await credentials.tokenSnapshot() == pending)
        let reconstructed = try await provider(keychain, id).loadIdentifiedSession()
        #expect(reconstructed.session == saved.session && reconstructed.sessionInstanceID == replacementIdentity)

        // Stale rejection was harmless, but a rejection of the actual current pair still ends
        // the session and removes its durable identity.
        #expect(await credentials.expireSessionAfterRefreshes(ifCurrent: pending))
        #expect(expiries.withLock { $0 } == 1)
        #expect(await credentials.tokenSnapshot() == nil)
        let ended = try await credentials.loadIdentifiedSession()
        #expect(ended.session == nil && ended.sessionInstanceID == nil)
        let cleared = try stored(keychain, id)
        #expect(cleared.session == nil && cleared.sessionInstanceID == nil)
        #expect(cleared.customHeaders == ["X-Proxy": "new"])
    }

    @Test(arguments: [false, true])
    func storageBeforeCommitAndSessionReadsAfterCommitStayConsistent(signingIn: Bool) async throws {
        let keychain = IdentityKeychain()
        let id = UUID()
        let credentials = provider(keychain, id)
        _ = try await credentials.signIn(StoredSession(tokens: first, openIDSession: nil), customHeaders: headers)
        let original = try await credentials.loadIdentifiedSession()
        let gate = keychain.holdNextWrite()
        defer { gate.open() }
        let writing = Task {
            if signingIn {
                _ = try await credentials.signIn(
                    StoredSession(tokens: second, openIDSession: nil), customHeaders: ["X-Proxy": "new"])
            } else {
                #expect(await credentials.replaceTokens(expected: first, with: second))
            }
        }
        await gate.arrived()
        let during = try stored(keychain, id)
        #expect(during.session == original.session && during.sessionInstanceID == original.sessionInstanceID)
        #expect(during.customHeaders == headers && keychain.writes.count == 1)
        gate.open()
        // Awaiting the writer establishes the read's ordering. A signal before an actor call
        // would not prove the call was queued, so this test makes no mailbox-ordering claim.
        try await writing.value
        let observed = try await credentials.loadIdentifiedSession()
        let committed = try stored(keychain, id)
        #expect(observed.session?.tokens == second && observed.session == committed.session)
        #expect(observed.sessionInstanceID != nil && observed.sessionInstanceID == committed.sessionInstanceID)
        #expect((observed.sessionInstanceID != original.sessionInstanceID) == signingIn)
        #expect(committed.customHeaders == (signingIn ? ["X-Proxy": "new"] : headers))
        #expect(keychain.writes.count == 2)
    }

    @Test func signInAfterMigrationReplacesItsIdentityAndCredentials() async throws {
        let keychain = IdentityKeychain()
        let id = UUID()
        try seed(keychain, id, identityJSON: nil)
        let credentials = provider(keychain, id)
        let gate = keychain.holdNextWrite()
        defer { gate.open() }
        let migrating = Task { try await credentials.loadIdentifiedSession() }
        await gate.arrived()
        #expect(try stored(keychain, id).sessionInstanceID == nil)
        gate.open()
        let migrated = try await migrating.value
        // Complete migration before submitting sign-in; do not infer actor submission order
        // from work a different task performs before its actor call.
        _ = try await credentials.signIn(
            StoredSession(tokens: second, openIDSession: nil), customHeaders: ["X-Proxy": "new"])
        let current = try await credentials.loadIdentifiedSession()
        let committed = try stored(keychain, id)
        #expect(migrated.session?.tokens == first && migrated.sessionInstanceID != nil)
        #expect(current.session?.tokens == second && current.sessionInstanceID != nil)
        #expect(current.sessionInstanceID != migrated.sessionInstanceID)
        #expect(committed.session == current.session && committed.sessionInstanceID == current.sessionInstanceID)
        #expect(committed.customHeaders == ["X-Proxy": "new"] && keychain.writes.count == 2)
        let migrationWrite = try JSONDecoder().decode(Envelope.self, from: #require(keychain.writes.first ?? nil))
        #expect(
            migrationWrite.session == migrated.session && migrationWrite.sessionInstanceID == migrated.sessionInstanceID
        )
    }

    @Test(arguments: [false, true]) @MainActor
    func readOrSignInStartsWhileMigrationWriteIsHeld(signingIn: Bool) async throws {
        let keychain = IdentityKeychain()
        let id = UUID()
        try seed(keychain, id, identityJSON: nil)
        let credentials = provider(keychain, id)
        let gate = keychain.holdNextWrite()
        defer { gate.open() }
        let migrating = Task { try await credentials.loadIdentifiedSession() }
        await gate.arrived()

        let started = Mutex(false)
        // Both this test and the closure run on MainActor, so immediate runs synchronously
        // until its first suspension: the sign-in or read's hop to the blocked credential
        // actor. The flag only checks that the closure entered: a completion flag here could
        // not independently prove noncompletion, since the continuation also needs MainActor.
        // Check held raw storage and eventual credential results, not mailbox submission order.
        let overlapping = Task.immediate { @MainActor in
            started.withLock { $0 = true }
            if signingIn {
                _ = try await credentials.signIn(
                    StoredSession(tokens: second, openIDSession: nil), customHeaders: ["X-Proxy": "new"])
            }
            let loaded = try await credentials.loadIdentifiedSession()
            return loaded
        }
        #expect(started.withLock { $0 })
        let held = try stored(keychain, id)
        #expect(held.session?.tokens == first && held.sessionInstanceID == nil)
        #expect(keychain.writes.isEmpty)

        gate.open()
        let migrated = try await migrating.value
        let observed = try await overlapping.value
        let identity = try #require(migrated.sessionInstanceID)
        #expect(migrated.session?.tokens == first)
        #expect(observed.session?.tokens == (signingIn ? second : first))
        #expect(observed.sessionInstanceID != nil)
        #expect((observed.sessionInstanceID != identity) == signingIn)
        let committed = try stored(keychain, id)
        #expect(committed.session == observed.session && committed.sessionInstanceID == observed.sessionInstanceID)
        #expect(committed.customHeaders == (signingIn ? ["X-Proxy": "new"] : headers))
        #expect(keychain.writes.count == (signingIn ? 2 : 1))
    }

    @Test(arguments: [false, true])
    func expiryAndRemovalClearThePersistedIdentity(removing: Bool) async throws {
        let keychain = IdentityKeychain()
        let id = UUID()
        let credentials = ConnectionCredentials(
            connectionID: id, testingKeychain: keychain, testingTranscriptRegistry: registry
        ) {
            _, _, _ in
        }
        _ = try await credentials.signIn(StoredSession(tokens: first, openIDSession: nil), customHeaders: headers)
        if removing {
            _ = try await credentials.removeAll()
            #expect(try keychain.backing.data(for: CredentialVault.item(id)) == nil)
        } else {
            #expect(await credentials.expireSession(ifCurrent: first))
            let cleared = try stored(keychain, id)
            #expect(cleared.session == nil && cleared.sessionInstanceID == nil && cleared.customHeaders == headers)
        }
        let ended = try await credentials.loadIdentifiedSession()
        #expect(ended.session == nil && ended.sessionInstanceID == nil)
        #expect(try await provider(keychain, id).loadIdentifiedSession().sessionInstanceID == nil)
        #expect(keychain.writes.count == 2)
    }

    @Test func signOutDoesNotExposeIdentityEvenWhenItsWriteFails() async throws {
        let keychain = IdentityKeychain()
        let id = UUID()
        let credentials = provider(keychain, id)
        _ = try await credentials.signIn(StoredSession(tokens: first, openIDSession: nil), customHeaders: headers)
        keychain.backing.failWrites(with: errSecInteractionNotAllowed)
        #expect(await credentials.signOut()?.deleteError != nil)
        let ended = try await credentials.loadIdentifiedSession()
        #expect(ended.session == nil && ended.sessionInstanceID == nil)
        #expect(try stored(keychain, id).sessionInstanceID != nil)
        keychain.backing.failWrites(with: nil)
        _ = try await credentials.load()
        let cleared = try stored(keychain, id)
        #expect(cleared.session == nil && cleared.sessionInstanceID == nil && cleared.customHeaders == headers)
        #expect(try await provider(keychain, id).loadIdentifiedSession().sessionInstanceID == nil)
    }

    @Test func writerAuthorityFollowsAcceptedMutations() async throws {
        let keychain = IdentityKeychain()
        let credentials = provider(keychain, UUID())
        let session = StoredSession(tokens: first, openIDSession: nil)
        let generation = try await credentials.signIn(session, customHeaders: headers, operation: 2).generation
        let old = try #require(await credentials.transcriptWriterCapability())
        let writer = try #require(old.reserve())

        keychain.backing.failWrites(with: errSecInteractionNotAllowed)
        await #expect(throws: KeychainError.self) {
            try await credentials.signIn(session, customHeaders: headers)
        }
        await #expect(throws: KeychainError.self) { try await credentials.removeAll() }
        #expect(writer.isAuthorized)
        #expect(await credentials.signOut(ifGeneration: generation - 1) == nil)
        #expect(await credentials.signOut(savedBefore: 2) == nil)
        #expect(try await credentials.removeAll(ifGeneration: generation - 1) == nil)
        #expect(writer.isAuthorized)

        keychain.backing.failWrites(with: nil)
        let gate = keychain.holdNextWrite()
        defer { gate.open(); writer.complete() }
        let replacement = Task { try await credentials.signIn(session, customHeaders: headers) }
        await gate.arrived()
        let during = old.reserve()
        #expect(!writer.isAuthorized)
        #expect(during == nil)
        during?.complete()
        gate.open()
        _ = try await replacement.value
        #expect(!writer.isAuthorized && old.reserve() == nil)
        let current = try #require(await credentials.transcriptWriterCapability())
        let currentWriter = try #require(current.reserve())
        #expect(currentWriter.isAuthorized)
        #expect(try await credentials.removeAll(ifGeneration: generation) == nil)
        #expect(currentWriter.isAuthorized)
        _ = try await credentials.removeAll()
        #expect(!currentWriter.isAuthorized && current.reserve() == nil)
        currentWriter.complete()
        #expect(await current.waitForRetiredDrain())
        #expect(await credentials.transcriptWriterCapability() == nil)
    }

    @Test(arguments: [Mutation.replace, .remove])
    func committedMutationDeniesOldWriterBeforeKeychainReturns(mutation: Mutation) async throws {
        let keychain = IdentityKeychain()
        let id = UUID()
        let credentials = provider(keychain, id)
        _ = try await credentials.signIn(StoredSession(tokens: first, openIDSession: nil), customHeaders: headers)
        let old = try #require(await credentials.transcriptWriterCapability())
        let writer = try #require(old.reserve())
        let gate =
            mutation == .replace ? keychain.holdNextCommittedWrite() : keychain.holdNextCommittedDelete()
        defer { gate.open(); writer.complete() }

        let operation = Task {
            switch mutation {
            case .replace:
                _ = try await credentials.signIn(StoredSession(tokens: second, openIDSession: nil), customHeaders: [:])
            case .remove:
                _ = try await credentials.removeAll()
            }
        }
        await gate.arrived()
        switch mutation {
        case .replace:
            #expect(try stored(keychain, id).session?.tokens == second)
        case .remove:
            #expect(try keychain.backing.data(for: CredentialVault.item(id)) == nil)
        }
        let during = old.reserve()
        #expect(!writer.isAuthorized)
        #expect(during == nil)
        during?.complete()

        gate.open()
        try await operation.value
        #expect(!writer.isAuthorized && old.reserve() == nil)
        writer.complete()
        #expect(await old.waitForRetiredDrain())
        if mutation == .replace {
            let current = try #require(await credentials.transcriptWriterCapability())
            let replacement = try #require(current.reserve())
            #expect(replacement.isAuthorized)
            replacement.complete()
        } else {
            #expect(await credentials.transcriptWriterCapability() == nil)
        }
    }

    @Test(arguments: [Mutation.replace, .remove])
    func failedMutationRestoresOldWriterAfterTemporaryDenial(mutation: Mutation) async throws {
        let keychain = IdentityKeychain()
        let credentials = provider(keychain, UUID())
        let session = StoredSession(tokens: first, openIDSession: nil)
        _ = try await credentials.signIn(session, customHeaders: headers)
        let old = try #require(await credentials.transcriptWriterCapability())
        let writer = try #require(old.reserve())
        keychain.backing.failWrites(with: errSecInteractionNotAllowed)
        let gate = mutation == .replace ? keychain.holdNextWrite() : keychain.holdNextDelete()
        defer { gate.open(); writer.complete() }

        let operation = Task {
            switch mutation {
            case .replace:
                _ = try await credentials.signIn(session, customHeaders: headers)
            case .remove:
                _ = try await credentials.removeAll()
            }
        }
        await gate.arrived()
        let during = old.reserve()
        #expect(!writer.isAuthorized)
        #expect(during == nil)
        during?.complete()
        let drainReturned = StubGate()
        let observedDrain = Mutex<Bool?>(nil)
        let drain = Task {
            let result = await old.waitForRetiredDrain()
            observedDrain.withLock { $0 = result }
            drainReturned.reach()
        }
        await drainReturned.arrived()
        #expect(observedDrain.withLock { $0 } == false)
        drain.cancel()
        await drain.value
        gate.open()
        await #expect(throws: KeychainError.self) { try await operation.value }
        #expect(writer.isAuthorized)
        let another = try #require(old.reserve())
        #expect(another.isAuthorized)
        another.complete()
    }

    @Test func sameInstanceRefreshKeepsWriterAuthorizedDuringKeychainWrite() async throws {
        let keychain = IdentityKeychain()
        let credentials = provider(keychain, UUID())
        _ = try await credentials.signIn(StoredSession(tokens: first, openIDSession: nil), customHeaders: headers)
        let capability = try #require(await credentials.transcriptWriterCapability())
        let writer = try #require(capability.reserve())
        let gate = keychain.holdNextWrite()
        defer { gate.open(); writer.complete() }

        let refresh = Task { await credentials.replaceTokens(expected: first, with: second) }
        await gate.arrived()
        #expect(writer.isAuthorized)
        let another = try #require(capability.reserve())
        #expect(another.isAuthorized)
        another.complete()
        gate.open()
        #expect(await refresh.value)
        #expect(writer.isAuthorized)
    }

    @Test func mutationDoesNotSuspendAnotherConnection() async throws {
        let keychain = IdentityKeychain()
        let changing = provider(keychain, UUID())
        let other = provider(keychain, UUID())
        let session = StoredSession(tokens: first, openIDSession: nil)
        _ = try await changing.signIn(session, customHeaders: headers)
        _ = try await other.signIn(session, customHeaders: headers)
        let current = try #require(await changing.transcriptWriterCapability())
        let otherCapability = try #require(await other.transcriptWriterCapability())
        let writer = try #require(current.reserve())
        let otherWriter = try #require(otherCapability.reserve())
        let gate = keychain.holdNextWrite()
        defer { gate.open(); writer.complete(); otherWriter.complete() }

        let replacement = Task { try await changing.signIn(session, customHeaders: headers) }
        await gate.arrived()
        #expect(!writer.isAuthorized)
        #expect(otherWriter.isAuthorized)
        let another = try #require(otherCapability.reserve())
        #expect(another.isAuthorized)
        another.complete()
        gate.open()
        _ = try await replacement.value
        #expect(otherWriter.isAuthorized)
    }

    @Test func isolatedFakeCredentialsSurviveUnrelatedRegistryOverflow() async throws {
        let unrelated = TranscriptWriterRegistry(ownerLimit: 1)
        let firstOwner = unrelated.register(UUID())
        let secondOwner = unrelated.register(UUID())
        #expect(firstOwner.capability() == nil && secondOwner.capability() == nil)

        let credentials = provider(IdentityKeychain(), UUID())
        #expect(await !credentials.usesSharedTranscriptRegistry())
        _ = try await credentials.signIn(StoredSession(tokens: first, openIDSession: nil), customHeaders: headers)
        let capability = try #require(await credentials.transcriptWriterCapability())
        let writer = try #require(capability.reserve())
        #expect(writer.isAuthorized)
        writer.complete()
    }

    @Test func failedSignOutRetiresEvenWhenKeychainStillContainsSession() async throws {
        let keychain = IdentityKeychain()
        let credentials = provider(keychain, UUID())
        _ = try await credentials.signIn(StoredSession(tokens: first, openIDSession: nil), customHeaders: headers)
        let capability = try #require(await credentials.transcriptWriterCapability())
        let writer = try #require(capability.reserve())
        keychain.backing.failWrites(with: errSecInteractionNotAllowed)
        #expect(await credentials.signOut()?.deleteError != nil)
        #expect(!writer.isAuthorized && capability.reserve() == nil)
        #expect(await credentials.transcriptWriterCapability() == nil)
        writer.complete()
        #expect(await capability.waitForRetiredDrain())
    }

    @Test func repeatedReentryCannotExceedTheReservationLimit() async throws {
        let credentials = provider(IdentityKeychain(), UUID())
        let session = StoredSession(tokens: first, openIDSession: nil)
        _ = try await credentials.signIn(session, customHeaders: headers)
        let old = try #require(await credentials.transcriptWriterCapability())
        var held = [try #require(old.reserve())]
        defer { for writer in held { writer.complete() } }
        for index in 0..<12 {
            #expect(await credentials.signOut() != nil)
            _ = try await credentials.signIn(session, customHeaders: headers)
            let current = try #require(await credentials.transcriptWriterCapability())
            if index < 3 {
                held.append(try #require(current.reserve()))
            } else {
                #expect(current.reserve() == nil)
            }
        }
        #expect(held.allSatisfy { !$0.isAuthorized })
        held[0].complete()
        let current = try #require(await credentials.transcriptWriterCapability())
        let writer = try #require(current.reserve())
        #expect(writer.isAuthorized && current.reserve() == nil)
        writer.complete()
        for writer in held { writer.complete() }
        #expect(await old.waitForRetiredDrain())
    }

    @Test func migrationAndRefreshDoNotChangeAuthenticationOrRevokeAuthority() async throws {
        let keychain = IdentityKeychain()
        let id = UUID()
        try seed(keychain, id, identityJSON: nil)
        keychain.backing.failWrites(with: errSecInteractionNotAllowed)
        let credentials = provider(keychain, id)
        #expect(await credentials.transcriptWriterCapability() == nil)
        #expect(await credentials.tokens() == first)
        keychain.backing.failWrites(with: nil)
        let capability = try #require(await credentials.transcriptWriterCapability())
        let writer = try #require(capability.reserve())
        keychain.backing.failWrites(with: errSecInteractionNotAllowed)
        #expect(await credentials.replaceTokens(expected: first, with: second))
        #expect(await credentials.tokens() == second)
        #expect(writer.isAuthorized)
        let another = try #require(capability.reserve())
        another.complete()
        writer.complete()

        let locked = IdentityKeychain()
        locked.backing.failReads(with: errSecInteractionNotAllowed)
        #expect(await provider(locked, UUID()).transcriptWriterCapability() == nil)
    }

    @Test func expiryRetiresBeforeCallbackAndOldCallbackCannotRetireReentry() async throws {
        let keychain = IdentityKeychain()
        let callback = StubGate()
        defer { callback.open() }
        let credentials = ConnectionCredentials(
            connectionID: UUID(), testingKeychain: keychain, testingTranscriptRegistry: registry
        ) {
            _, _, _ in await callback.pass()
        }
        let session = StoredSession(tokens: first, openIDSession: nil)
        _ = try await credentials.signIn(session, customHeaders: headers)
        let snapshot = try #require(await credentials.tokenSnapshot())
        let old = try #require(await credentials.transcriptWriterCapability())
        let writer = try #require(old.reserve())
        let expiry = Task { await credentials.expireSession(ifCurrent: snapshot) }
        await callback.arrived()
        #expect(!writer.isAuthorized && old.reserve() == nil)
        #expect(await credentials.transcriptWriterCapability() == nil)
        _ = try await credentials.signIn(session, customHeaders: headers)
        let current = try #require(await credentials.transcriptWriterCapability())
        let currentWriter = try #require(current.reserve())
        #expect(await !credentials.expireSession(ifCurrent: snapshot))
        callback.open()
        #expect(await expiry.value)
        #expect(currentWriter.isAuthorized)
        currentWriter.complete()
        writer.complete()
        #expect(await old.waitForRetiredDrain())
    }

    @Test(arguments: [false, true])
    func secondCredentialOwnerDeniesOldPermitAndStaleReissuance(expiry: Bool) async throws {
        let keychain = IdentityKeychain()
        let id = UUID()
        let a = authorityProvider(keychain, id)
        #expect(await !a.usesSharedTranscriptRegistry())
        _ = try await a.signIn(StoredSession(tokens: first, openIDSession: nil), customHeaders: headers)
        let capability = try #require(await a.transcriptWriterCapability())
        let writer = try #require(capability.reserve())

        var b: ConnectionCredentials? = authorityProvider(keychain, id)
        #expect(await b?.usesSharedTranscriptRegistry() == false)
        weak let weakB = b
        // Creating a concurrent owner is enough to fail closed, before either actor mutates.
        #expect(!writer.isAuthorized && capability.reserve() == nil)
        if expiry {
            let snapshot = try #require(await b?.tokenSnapshot())
            #expect(await b?.expireSession(ifCurrent: snapshot) == true)
        } else {
            #expect(await b?.signOut()?.ended?.tokens == first)
        }
        #expect(await a.tokens() == first)  // Its existing auth cache is deliberately unchanged.
        #expect(await a.transcriptWriterCapability() == nil)
        #expect(await b?.transcriptWriterCapability() == nil)
        b = nil
        let deadline = ContinuousClock.now + .seconds(10)
        while weakB != nil && ContinuousClock.now < deadline { await Task.yield() }
        #expect(weakB == nil)
        // Even when the competing actor is gone, A's cache may still be stale.
        #expect(await a.transcriptWriterCapability() == nil)
        writer.complete()
        #expect(await capability.waitForRetiredDrain())
    }

    @Test func secondOwnerReplacementAndFailureCannotReviveStaleAuthority() async throws {
        let keychain = IdentityKeychain()
        let id = UUID()
        let a = provider(keychain, id)
        _ = try await a.signIn(StoredSession(tokens: first, openIDSession: nil), customHeaders: headers)
        let capability = try #require(await a.transcriptWriterCapability())
        let writer = try #require(capability.reserve())
        #expect(await a.replaceTokens(expected: first, with: second))
        #expect(writer.isAuthorized)

        let b = provider(keychain, id)
        #expect(!writer.isAuthorized)
        keychain.backing.failWrites(with: errSecInteractionNotAllowed)
        await #expect(throws: KeychainError.self) {
            try await b.signIn(StoredSession(tokens: second, openIDSession: nil), customHeaders: headers)
        }
        #expect(await a.tokens() == second)
        #expect(await b.tokens() == second)
        #expect(await a.transcriptWriterCapability() == nil)
        #expect(await b.transcriptWriterCapability() == nil)
        keychain.backing.failWrites(with: nil)
        let snapshot = try #require(await b.tokenSnapshot())
        #expect(await b.replaceTokens(expected: snapshot, with: first))
        #expect(await b.tokenSnapshot()?.sessionInstanceID == snapshot.sessionInstanceID)
        #expect(await a.transcriptWriterCapability() == nil)
        #expect(await b.transcriptWriterCapability() == nil)
        _ = try await b.signIn(StoredSession(tokens: second, openIDSession: nil), customHeaders: headers)
        #expect(!writer.isAuthorized && capability.reserve() == nil)
        #expect(await a.transcriptWriterCapability() == nil)
        #expect(await b.transcriptWriterCapability() == nil)
        writer.complete()
        #expect(await capability.waitForRetiredDrain())
    }

    @Test func failedSignOutMustNotReissueRetiredIdentityAfterOwnersDisappear() async throws {
        let keychain = IdentityKeychain()
        let id = UUID()
        var a: ConnectionCredentials? = authorityProvider(keychain, id)
        _ = try await a?.signIn(StoredSession(tokens: first, openIDSession: nil), customHeaders: headers)
        let old = try #require(await a?.transcriptWriterCapability())
        let writer = try #require(old.reserve())
        var b: ConnectionCredentials? = authorityProvider(keychain, id)
        weak let weakA = a
        weak let weakB = b
        keychain.backing.failWrites(with: errSecInteractionNotAllowed)
        #expect(await b?.signOut()?.deleteError != nil)
        #expect(!writer.isAuthorized)
        a = nil
        b = nil
        let deadline = ContinuousClock.now + .seconds(10)
        while (weakA != nil || weakB != nil) && ContinuousClock.now < deadline { await Task.yield() }
        try #require(weakA == nil && weakB == nil)
        keychain.backing.failWrites(with: nil)

        // The failed delete left the same retired identity in the shared Keychain.
        let c = authorityProvider(keychain, id)
        #expect(await c.tokens() == first)
        #expect(await c.transcriptWriterCapability() == nil)
        _ = try await c.signIn(StoredSession(tokens: second, openIDSession: nil), customHeaders: headers)
        let fresh = try #require(await c.transcriptWriterCapability())
        let freshWriter = try #require(fresh.reserve())
        #expect(freshWriter.isAuthorized)
        freshWriter.complete()
        writer.complete()
    }

    @Test(arguments: [false, true])
    func staleRefreshAfterConcurrentRetirementRemainsDenied(replacement: Bool) async throws {
        let keychain = IdentityKeychain()
        let id = UUID()
        var a: ConnectionCredentials? = authorityProvider(keychain, id)
        _ = try await a?.signIn(StoredSession(tokens: first, openIDSession: nil), customHeaders: headers)
        let identity = try #require(try await a?.loadIdentifiedSession().sessionInstanceID)
        let old = try #require(await a?.transcriptWriterCapability())
        let writer = try #require(old.reserve())
        var b: ConnectionCredentials? = authorityProvider(keychain, id)
        #expect(await b?.tokens() == first)
        if replacement {
            _ = try await b?.signIn(StoredSession(tokens: second, openIDSession: nil), customHeaders: headers)
        } else {
            #expect(await b?.signOut()?.deleteError == nil)
        }
        #expect(!writer.isAuthorized)
        // A's cached session can still rewrite its old identity; auth behavior is unchanged.
        #expect(await a?.replaceTokens(expected: first, with: second) == true)
        #expect(try stored(keychain, id).sessionInstanceID == identity)
        weak let weakA = a
        weak let weakB = b
        a = nil
        b = nil
        let deadline = ContinuousClock.now + .seconds(10)
        while (weakA != nil || weakB != nil) && ContinuousClock.now < deadline { await Task.yield() }
        try #require(weakA == nil && weakB == nil)
        let c = authorityProvider(keychain, id)
        #expect(await c.tokens() == second)
        #expect(await c.transcriptWriterCapability() == nil)
        _ = try await c.signIn(StoredSession(tokens: first, openIDSession: nil), customHeaders: headers)
        let fresh = try #require(await c.transcriptWriterCapability())
        let freshWriter = try #require(fresh.reserve())
        freshWriter.complete()
        writer.complete()
    }

    @Test func failedClearWithUnreadableIdentityStaysDeniedAfterReconstruction() async throws {
        let keychain = IdentityKeychain()
        let id = UUID()
        var initial: ConnectionCredentials? = authorityProvider(keychain, id)
        _ = try await initial?.signIn(StoredSession(tokens: first, openIDSession: nil), customHeaders: headers)
        weak let weakInitial = initial
        initial = nil
        let deadline = ContinuousClock.now + .seconds(10)
        while weakInitial != nil && ContinuousClock.now < deadline { await Task.yield() }
        try #require(weakInitial == nil)

        keychain.backing.failReads(with: errSecInteractionNotAllowed)
        var clearing: ConnectionCredentials? = authorityProvider(keychain, id)
        #expect(await clearing?.signOut()?.deleteError != nil)
        weak let weakClearing = clearing
        clearing = nil
        let clearDeadline = ContinuousClock.now + .seconds(10)
        while weakClearing != nil && ContinuousClock.now < clearDeadline { await Task.yield() }
        try #require(weakClearing == nil)
        keychain.backing.failReads(with: nil)

        let reconstructed = authorityProvider(keychain, id)
        #expect(await reconstructed.tokens() == first)
        #expect(await reconstructed.transcriptWriterCapability() == nil)
        _ = try await reconstructed.signIn(StoredSession(tokens: second, openIDSession: nil), customHeaders: headers)
        let fresh = try #require(await reconstructed.transcriptWriterCapability())
        let writer = try #require(fresh.reserve())
        writer.complete()
    }

    @Test func ownerJoiningDuringHeldSignInPreventsClearingUncertainty() async throws {
        let keychain = IdentityKeychain()
        let id = UUID()
        var a: ConnectionCredentials? = authorityProvider(keychain, id)
        _ = try await a?.signIn(StoredSession(tokens: first, openIDSession: nil), customHeaders: headers)
        let old = try #require(await a?.transcriptWriterCapability())
        let writer = try #require(old.reserve())
        keychain.backing.failWrites(with: errSecInteractionNotAllowed)
        #expect(await a?.signOut()?.deleteError != nil)
        #expect(!writer.isAuthorized)
        keychain.backing.failWrites(with: nil)
        #expect(await a?.tokens() == nil)  // Retry the clear before holding the fresh sign-in.
        let gate = keychain.holdNextWrite()
        defer { gate.open(); writer.complete() }
        let signIn = Task { [credentials = try #require(a)] in
            try await credentials.signIn(StoredSession(tokens: second, openIDSession: nil), customHeaders: headers)
        }
        await gate.arrived()
        var b: ConnectionCredentials? = authorityProvider(keychain, id)
        weak let weakB = b
        #expect(!writer.isAuthorized)
        b = nil
        let deadline = ContinuousClock.now + .seconds(10)
        while weakB != nil && ContinuousClock.now < deadline { await Task.yield() }
        try #require(weakB == nil)
        gate.open()
        _ = try await signIn.value
        #expect(await a?.transcriptWriterCapability() == nil)
        weak let weakA = a
        a = nil
        let aDeadline = ContinuousClock.now + .seconds(10)
        while weakA != nil && ContinuousClock.now < aDeadline { await Task.yield() }
        try #require(weakA == nil)
        let c = authorityProvider(keychain, id)
        #expect(await c.tokens() == second)
        #expect(await c.transcriptWriterCapability() == nil)
        _ = try await c.signIn(StoredSession(tokens: first, openIDSession: nil), customHeaders: headers)
        let fresh = try #require(await c.transcriptWriterCapability())
        let freshWriter = try #require(fresh.reserve())
        freshWriter.complete()
    }
}
