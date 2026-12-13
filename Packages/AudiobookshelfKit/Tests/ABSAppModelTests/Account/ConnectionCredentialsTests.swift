import ABSAPI
import ABSCore
import Foundation
import Security
import Synchronization
import Testing

@testable import ABSAppModel

extension ConnectionCredentials {
    /// For tests that don't look at whether the delete failed.
    fileprivate init(
        connectionID: UUID, vault: CredentialVault, onExpire: @escaping @MainActor @Sendable (UUID, Int) -> Void
    ) {
        self.init(connectionID: connectionID, vault: vault) { id, generation, _ in onExpire(id, generation) }
    }
}

/// Records the generations that `onExpire` reports.
private final class ExpiryRecorder: Sendable {
    private let generations = Mutex<[Int]>([])

    func record(_ generation: Int) {
        generations.withLock { $0.append(generation) }
    }

    var recorded: [Int] { generations.withLock { $0 } }
}

/// Counts the calls a `@Sendable` closure makes.
private final class CallCounter: Sendable {
    private let calls = Mutex(0)

    func record() {
        calls.withLock { $0 += 1 }
    }

    var count: Int { calls.withLock { $0 } }
}

@Suite(.timeLimit(.minutes(1))) struct ConnectionCredentialsTests {
    private let first = AuthTokens(accessToken: "access-1", refreshToken: "refresh-1")
    private let second = AuthTokens(accessToken: "access-2", refreshToken: "refresh-2")

    @Test func readerProofLegacyMigrationIsUnknownUntilPersisted() async throws {
        let keychain = InMemoryKeychain()
        let id = UUID()
        let vault = CredentialVault(keychain: keychain)
        try vault.setCredentials(
            session: StoredSession(tokens: first, openIDSession: nil),
            customHeaders: [:], sessionInstanceID: nil, for: id)
        let credentials = ConnectionCredentials(connectionID: id, vault: vault) { _, _ in }
        #expect(!credentials.activationFence.readerActivation().isCurrent)
        keychain.failWrites(with: errSecInteractionNotAllowed)
        #expect(try await credentials.load().session?.tokens == first)
        #expect(!credentials.activationFence.readerActivation().isCurrent)
        keychain.failWrites(with: nil)
        _ = try await credentials.load()
        let activation = credentials.activationFence.readerActivation()
        #expect(activation.isCurrent)
        #expect(try vault.credentials(for: id).sessionInstanceID != nil)
        _ = try await credentials.load()
        #expect(credentials.activationFence.readerActivation() == activation)
    }

    @Test func readerProofExpiryRevokesBeforePersistenceAndHeldNotification() async throws {
        let keychain = InMemoryKeychain()
        let notifying = StubGate()
        defer { notifying.open() }
        let credentials = ConnectionCredentials(connectionID: UUID(), vault: CredentialVault(keychain: keychain)) {
            _, _, _ in await notifying.pass()
        }
        _ = try await credentials.signIn(StoredSession(tokens: first, openIDSession: nil), customHeaders: [:])
        let activation = credentials.activationFence.readerActivation()
        #expect(activation.isCurrent)
        let snapshot = try #require(await credentials.tokenSnapshot())
        keychain.failWrites(with: errSecInteractionNotAllowed) { _ in
            // Actual expiry committed, but onExpire has not even been scheduled yet.
            #expect(!activation.isCurrent)
            #expect(!credentials.activationFence.readerActivation().isCurrent)
            return true
        }
        let expiry = Task {
            await credentials.expireSession(
                ifCurrent: snapshot, authority: snapshot.activationEpoch,
                afterRefreshes: false)
        }
        await notifying.arrived()
        #expect(!activation.isCurrent)
        notifying.open()
        #expect(await expiry.value == .expired)
        keychain.failWrites(with: nil)
        _ = try await credentials.signIn(StoredSession(tokens: first, openIDSession: nil), customHeaders: [:])
        #expect(!activation.isCurrent)
        #expect(credentials.activationFence.readerActivation().isCurrent)
    }

    @Test func readerProofReplacementAndFailedMutationsFollowActualMemoryCommit() async throws {
        let keychain = InMemoryKeychain()
        let credentials = ConnectionCredentials(connectionID: UUID(), vault: CredentialVault(keychain: keychain)) {
            _, _ in
        }
        _ = try await credentials.signIn(StoredSession(tokens: first, openIDSession: nil), customHeaders: [:])
        let activation = credentials.activationFence.readerActivation()
        keychain.failWrites(with: errSecInteractionNotAllowed)
        await #expect(throws: KeychainError.self) {
            try await credentials.signIn(StoredSession(tokens: second, openIDSession: nil), customHeaders: [:])
        }
        #expect(activation.isCurrent)
        await #expect(throws: KeychainError.self) { try await credentials.removeAll() }
        #expect(activation.isCurrent)
        // Signout clears memory even if its persistence fails: old proof must not return.
        _ = await credentials.signOut()
        #expect(!activation.isCurrent)
        keychain.failWrites(with: nil)
        _ = try await credentials.signIn(StoredSession(tokens: first, openIDSession: nil), customHeaders: [:])
        let next = credentials.activationFence.readerActivation()
        #expect(!activation.isCurrent)
        #expect(next.isCurrent)
        _ = try await credentials.removeAll()
        #expect(!next.isCurrent)
    }

    @Test func revokedExpiryDoesNotWriteMarkProofOrNotify() async throws {
        let keychain = InMemoryKeychain()
        let credentials = ConnectionCredentials(connectionID: UUID(), vault: CredentialVault(keychain: keychain)) {
            _, _ in Issue.record("Revoked expiry notified the manager")
        }
        _ = try await credentials.signIn(StoredSession(tokens: first, openIDSession: nil), customHeaders: [:])
        let snapshot = try #require(await credentials.tokenSnapshot())
        let writes = CallCounter()
        keychain.failWrites(with: errSecInteractionNotAllowed) { _ in
            writes.record(); return true
        }
        let capability = try #require(await credentials.transcriptWriterCapability())
        let permit = try #require(capability.reserve())
        defer { permit.complete() }
        credentials.activationFence.revoke()
        let result = await credentials.expireSession(
            ifCurrent: snapshot, authority: snapshot.activationEpoch, afterRefreshes: false)
        #expect(result == .revoked)
        #expect(writes.count == 0)
        #expect(snapshot.expiryProof?.wasExpiredByServer == false)
        #expect(permit.isAuthorized)
        #expect(await credentials.tokens() == first)
    }

    @Test func committedExpiryKeepsFailedClearNotificationAfterRevocation() async throws {
        let keychain = InMemoryKeychain()
        let notifying = StubGate()
        defer { notifying.open() }
        let failed = Mutex<Bool?>(nil)
        let credentials = ConnectionCredentials(connectionID: UUID(), vault: CredentialVault(keychain: keychain)) {
            _, _, deleteFailed in
            failed.withLock { $0 = deleteFailed }
            await notifying.pass()
        }
        _ = try await credentials.signIn(StoredSession(tokens: first, openIDSession: nil), customHeaders: [:])
        let snapshot = try #require(await credentials.tokenSnapshot())
        let capability = try #require(await credentials.transcriptWriterCapability())
        let permit = try #require(capability.reserve())
        defer { permit.complete() }
        keychain.failWrites(with: errSecInteractionNotAllowed) { _ in
            // Persistence runs after memory cleared, but previously issued writer permits must
            // already be denied. This callback is outside the activation-fence lock.
            #expect(snapshot.expiryProof?.wasExpiredByServer == true)
            #expect(!permit.isAuthorized)
            return true
        }
        let expiry = Task {
            await credentials.expireSession(
                ifCurrent: snapshot, authority: snapshot.activationEpoch, afterRefreshes: false)
        }
        await notifying.arrived()
        credentials.activationFence.revoke()
        #expect(snapshot.expiryProof?.wasExpiredByServer == true)
        #expect(!permit.isAuthorized)
        #expect(failed.withLock { $0 } == true)
        #expect(await credentials.tokens() == nil)
        notifying.open()
        #expect(await expiry.value == .expired)
    }

    @Test func refreshedTokensStayInMemoryUntilTheKeychainTakesThem() async throws {
        let keychain = InMemoryKeychain()
        let vault = CredentialVault(keychain: keychain)
        let id = UUID()
        let credentials = ConnectionCredentials(connectionID: id, vault: vault) { _, _ in }
        _ = try await credentials.signIn(StoredSession(tokens: first, openIDSession: nil), customHeaders: [:])

        keychain.failWrites(with: errSecInteractionNotAllowed)
        #expect(await credentials.replaceTokens(expected: first, with: second))
        #expect(await !credentials.replaceTokens(expected: first, with: first))
        #expect(await credentials.tokens() == second)
        #expect(try vault.session(for: id)?.tokens == first)

        keychain.failWrites(with: nil)
        #expect(await credentials.tokens() == second)
        #expect(try vault.session(for: id)?.tokens == second)
    }

    @Test func expiryComparesAndReportsItsGeneration() async throws {
        let recorder = ExpiryRecorder()
        let vault = CredentialVault(keychain: InMemoryKeychain())
        let credentials = ConnectionCredentials(connectionID: UUID(), vault: vault) { _, generation in
            recorder.record(generation)
        }
        let session = StoredSession(tokens: first, openIDSession: nil)
        let signedIn = try await credentials.signIn(session, customHeaders: [:]).generation

        #expect(await !credentials.expireSession(ifCurrent: second))
        #expect(await credentials.expireSession(ifCurrent: first))
        #expect(await credentials.tokens() == nil)
        #expect(recorder.recorded == [signedIn + 1])
        #expect(try await credentials.signIn(session, customHeaders: [:]).generation > signedIn + 1)
    }

    @Test func expiryWithNoRefreshInFlightComparesAndExpiresAtOnce() async throws {
        let recorder = ExpiryRecorder()
        let vault = CredentialVault(keychain: InMemoryKeychain())
        let credentials = ConnectionCredentials(connectionID: UUID(), vault: vault) { _, generation in
            recorder.record(generation)
        }
        let session = StoredSession(tokens: first, openIDSession: nil)
        let signedIn = try await credentials.signIn(session, customHeaders: [:]).generation

        #expect(await !credentials.expireSessionAfterRefreshes(ifCurrent: second))
        #expect(recorder.recorded.isEmpty)
        #expect(await credentials.expireSessionAfterRefreshes(ifCurrent: first))
        #expect(await credentials.tokens() == nil && recorder.recorded == [signedIn + 1])
    }

    @Test func expiryWaitsForARefreshThatFailsAndThenExpires() async throws {
        let recorder = ExpiryRecorder()
        let vault = CredentialVault(keychain: InMemoryKeychain())
        let credentials = ConnectionCredentials(connectionID: UUID(), vault: vault) { _, generation in
            recorder.record(generation)
        }
        let session = StoredSession(tokens: first, openIDSession: nil)
        let signedIn = try await credentials.signIn(session, customHeaders: [:]).generation
        let refreshing = StubGate()
        let refresh = Task {
            try await credentials.refreshTokens(first) {
                await refreshing.pass()
                throw URLError(.networkConnectionLost)
            }
        }
        await refreshing.arrived()
        let joined = StubGate()
        await credentials.observeRefreshJoins { joined.reach() }
        let expiring = Task { await credentials.expireSessionAfterRefreshes(ifCurrent: first) }
        await joined.arrived()
        // Waiting for the refresh, which hasn't failed yet.
        #expect(recorder.recorded.isEmpty)

        refreshing.open()
        await #expect(throws: URLError.self) { try await refresh.value }
        #expect(await expiring.value)
        #expect(await credentials.tokens() == nil && recorder.recorded == [signedIn + 1])
    }

    @Test func refreshOfAPairANewerSignInReplacedIsSkipped() async throws {
        let vault = CredentialVault(keychain: InMemoryKeychain())
        let credentials = ConnectionCredentials(connectionID: UUID(), vault: vault) { _, _ in }
        _ = try await credentials.signIn(StoredSession(tokens: first, openIDSession: nil), customHeaders: [:])
        _ = try await credentials.signIn(StoredSession(tokens: second, openIDSession: nil), customHeaders: [:])
        let refreshes = CallCounter()

        // The server rotated `first` away when it issued `second`, so sending it would end that session.
        try await credentials.refreshTokens(first) { refreshes.record() }
        #expect(refreshes.count == 0)
        try await credentials.refreshTokens(second) { refreshes.record() }
        #expect(refreshes.count == 1)
    }

    /// A refresh reports that it ran, to the client that started it and to one that joined it;
    /// one skipped because a sign-in replaced the pair doesn't.
    @Test func refreshReportsWhetherOneRan() async throws {
        let vault = CredentialVault(keychain: InMemoryKeychain())
        let credentials = ConnectionCredentials(connectionID: UUID(), vault: vault) { _, _ in }
        _ = try await credentials.signIn(StoredSession(tokens: first, openIDSession: nil), customHeaders: [:])
        let refreshing = StubGate()
        let started = Task { try await credentials.refreshTokens(first) { await refreshing.pass() } }
        await refreshing.arrived()
        let joined = StubGate()
        await credentials.observeRefreshJoins { joined.reach() }
        let joining = Task {
            try await credentials.refreshTokens(first) { Issue.record("A joined refresh ran its own") }
        }
        await joined.arrived()
        refreshing.open()

        #expect(try await started.value)
        #expect(try await joining.value)

        _ = try await credentials.signIn(StoredSession(tokens: second, openIDSession: nil), customHeaders: [:])
        #expect(try await !credentials.refreshTokens(first) {})
    }

    @Test func identicalSignInKeepsItsOwnRefreshAndSurvivesWaitingExpiry() async throws {
        let recorder = ExpiryRecorder()
        let vault = CredentialVault(keychain: InMemoryKeychain())
        let credentials = ConnectionCredentials(connectionID: UUID(), vault: vault) { _, generation in
            recorder.record(generation)
        }
        let session = StoredSession(tokens: first, openIDSession: nil)
        _ = try await credentials.signIn(session, customHeaders: [:])
        let old = try #require(await credentials.tokenSnapshot())
        let oldGate = StubGate()
        let oldRefresh = Task { try await credentials.refreshTokens(old) { await oldGate.pass() } }
        await oldGate.arrived()
        let joined = StubGate()
        await credentials.observeRefreshJoins { joined.reach() }
        let expiry = Task { await credentials.expireSessionAfterRefreshes(ifCurrent: old) }
        await joined.arrived()

        _ = try await credentials.signIn(session, customHeaders: [:])
        let new = try #require(await credentials.tokenSnapshot())
        #expect(old.tokens == new.tokens && old != new)
        #expect(await !credentials.replaceTokens(expected: old, with: second))
        #expect(await !credentials.expireSession(ifCurrent: old))
        #expect(try await !credentials.refreshTokens(old) { Issue.record("Stale refresh ran") })
        let newGate = StubGate()
        let newRefresh = Task { try await credentials.refreshTokens(new) { await newGate.pass() } }
        await newGate.arrived()
        oldGate.open()
        #expect(try await oldRefresh.value)
        #expect(await !expiry.value)
        #expect(await credentials.tokens() == first && recorder.recorded.isEmpty)
        newGate.open()
        #expect(try await newRefresh.value)
        #expect(await credentials.replaceTokens(expected: new, with: second))
        let rotated = try #require(await credentials.tokenSnapshot())
        #expect(rotated.tokens == second)
        #expect(rotated.sessionGeneration == new.sessionGeneration && rotated.sessionInitialTokens == first)
    }

    @Test func signOutKeepsASessionANewerCallStored() async throws {
        let vault = CredentialVault(keychain: InMemoryKeychain())
        let id = UUID()
        _ = try await ConnectionCredentials(connectionID: id, vault: vault) { _, _ in }
            .signIn(StoredSession(tokens: first, openIDSession: nil), customHeaders: [:])
        let credentials = ConnectionCredentials(connectionID: id, vault: vault) { _, _ in }
        #expect(try await credentials.loadSession().storedBySignIn == false)
        // Read from the Keychain, so any call signs out of it.
        #expect(await credentials.signOut(savedBefore: 1)?.ended?.tokens == first)

        let session = StoredSession(tokens: second, openIDSession: nil)
        _ = try await credentials.signIn(session, customHeaders: [:], operation: 3)
        #expect(try await credentials.loadSession().storedBySignIn)
        #expect(await credentials.holdsSignIn(after: 2))
        #expect(await !credentials.holdsSignIn(after: 3))
        #expect(await credentials.signOut(savedBefore: 3) == nil)
        #expect(try await credentials.load().session == session)
        #expect(try vault.session(for: id) == session)
        let signedOut = await credentials.signOut(savedBefore: 4)
        #expect(signedOut?.ended == session && signedOut?.deleteError == nil)
        #expect(try vault.session(for: id) == nil)
        #expect(try await credentials.loadSession().storedBySignIn == false)
        #expect(await !credentials.holdsSignIn(after: 0))
    }

    @Test func corruptItemsReadAsMissing() throws {
        let keychain = InMemoryKeychain()
        let id = UUID()
        let item = CredentialVault.item(id)
        _ = try keychain.add(Data("not json".utf8), for: item, accessibility: .afterFirstUnlock)
        #expect(try CredentialVault(keychain: keychain).session(for: id) == nil)
        let description = String(describing: StoredSession(tokens: first, openIDSession: nil))
        #expect(!description.contains("access-1") && !description.contains("refresh-1"))
    }

    @Test func aFailedSignInKeepsThePreviousCredentials() async throws {
        let keychain = InMemoryKeychain()
        let vault = CredentialVault(keychain: keychain)
        let id = UUID()
        let credentials = ConnectionCredentials(connectionID: id, vault: vault) { _, _ in }
        let headers = ["X-Proxy": "old"]
        _ = try await credentials.signIn(StoredSession(tokens: first, openIDSession: nil), customHeaders: headers)

        // Only the write carrying the new session fails, so new headers written alone would land.
        keychain.failWrites(with: errSecInteractionNotAllowed) { data in
            data.map { String(decoding: $0, as: UTF8.self).contains("refresh-2") } ?? false
        }
        await #expect(throws: KeychainError.self) {
            try await credentials.signIn(
                StoredSession(tokens: second, openIDSession: nil), customHeaders: ["X-Proxy": "new"])
        }
        keychain.failWrites(with: nil)

        let loaded = try await credentials.load()
        #expect(loaded.session?.tokens == first)
        #expect(loaded.customHeaders == headers)
        #expect(try vault.session(for: id)?.tokens == first)
        #expect(try vault.customHeaders(for: id) == headers)
        let relaunched = try await ConnectionCredentials(connectionID: id, vault: vault) { _, _ in }.load()
        #expect(relaunched.session?.tokens == first)
        #expect(relaunched.customHeaders == headers)
    }

    /// Fails the first delete, or lets one through and fails the next.
    @Test(arguments: [0, 1])
    func aFailedRemovalLeavesMemoryAndTheKeychainAgreeing(deletesAllowed: Int) async throws {
        let keychain = InMemoryKeychain()
        let vault = CredentialVault(keychain: keychain)
        let id = UUID()
        let credentials = ConnectionCredentials(connectionID: id, vault: vault) { _, _ in }
        let headers = ["X-Proxy": "secret"]
        _ = try await credentials.signIn(StoredSession(tokens: first, openIDSession: nil), customHeaders: headers)

        keychain.failWrites(with: errSecInteractionNotAllowed, allowing: deletesAllowed) { $0 == nil }
        let removed = (try? await credentials.removeAll()) != nil
        keychain.failWrites(with: nil)

        let inMemory = try await credentials.load()
        let relaunched = try await ConnectionCredentials(connectionID: id, vault: vault) { _, _ in }.load()
        #expect(inMemory.session?.tokens == (removed ? nil : first))
        #expect(inMemory.customHeaders == (removed ? [:] : headers))
        #expect(try vault.session(for: id) == inMemory.session)
        #expect(try vault.customHeaders(for: id) == inMemory.customHeaders)
        #expect(relaunched.session == inMemory.session)
        #expect(relaunched.customHeaders == inMemory.customHeaders)

        // Retrying finishes the removal.
        _ = try await credentials.removeAll()
        #expect(keychain.isEmpty)
    }
}
