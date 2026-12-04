import ABSCore
import Foundation
import Security
import Synchronization
import Testing

@testable import ABSAPI
@testable import ABSAppModel

private let externalFirst = AuthTokens(accessToken: "access-1", refreshToken: "refresh-secret-1")
private let externalRefreshed = #"{"user":{"accessToken":"access-2","refreshToken":"refresh-secret-2"}}"#

private final class ExternalExpiries: Sendable {
    private let value = Mutex(0)
    func record() { value.withLock { $0 += 1 } }
    var count: Int { value.withLock { $0 } }
}

private final class ExternalFixture: Sendable {
    let id = UUID()
    let host = "\(UUID().uuidString.lowercased()).stub.test"
    let keychain = InMemoryKeychain()
    let expiries = ExternalExpiries()
    let credentials: ConnectionCredentials
    var vault: CredentialVault { CredentialVault(keychain: keychain) }
    var requests: [URLRequest] { StubURLProtocol.requests(host: host) }

    init(response: StubResponse = .json(externalRefreshed)) {
        let expiries = expiries
        credentials = ConnectionCredentials(connectionID: id, vault: CredentialVault(keychain: keychain)) { _, _, _ in
            expiries.record()
        }
        StubURLProtocol.register(host: host) { _ in response }
    }

    func client(provider: (any TokenProvider)? = nil) throws -> APIClient {
        APIClient(
            configuration: try APIClientConfiguration(
                baseURL: #require(URL(string: "https://\(host)/abs")), customHeaders: ["X-Proxy": "proxy"]),
            tokenProvider: provider ?? credentials, sessionConfiguration: StubURLProtocol.sessionConfiguration())
    }

    func signIn(_ tokens: AuthTokens = externalFirst) async throws {
        _ = try await credentials.signIn(StoredSession(tokens: tokens, openIDSession: nil), customHeaders: [:])
    }

    func seedLegacy(_ tokens: AuthTokens = externalFirst) throws {
        let data = try JSONSerialization.data(withJSONObject: [
            "session": ["accessToken": tokens.accessToken, "refreshToken": tokens.refreshToken],
            "customHeaders": [:],
        ])
        try keychain.set(data, for: CredentialVault.item(id), accessibility: .afterFirstUnlock)
    }

    func holdRefresh() -> StubGate {
        StubURLProtocol.hold(host: host, path: "/abs/auth/refresh")
    }
}

/// Deliberately implements only the compatibility requirements, with no identity or generation.
private actor ExternalLegacyProvider: TokenProvider {
    private var current: AuthTokens? = externalFirst
    func tokens() -> AuthTokens? { current }
    func replaceTokens(expected: AuthTokens, with new: AuthTokens) -> Bool {
        guard current == expected else { return false }
        current = new
        return true
    }
    func expireSession(ifCurrent rejected: AuthTokens) -> Bool {
        guard current == rejected else { return false }
        current = nil
        return true
    }
}

@Suite(.timeLimit(.minutes(1))) struct ExternalCredentialTests {
    enum SharedRefreshEnding: CaseIterable, Sendable {
        case revoked, signedOut, replaced
    }

    private func nearExpiry() throws -> AuthTokens {
        let claims = Data(#"{"exp":2050}"#.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return AuthTokens(accessToken: "header.\(claims).signature", refreshToken: externalFirst.refreshToken)
    }

    @Test(arguments: [false, true])
    func staleIdenticalTokenCannotRefreshOrExpireReplacement(reconstructing: Bool) async throws {
        let fixture = ExternalFixture(response: .json("{}", status: 401))
        try await fixture.signIn()
        let old = try await fixture.client().externalCredential()
        try await fixture.signIn()
        let replacementID = try await fixture.credentials.loadIdentifiedSession().sessionInstanceID
        let provider =
            reconstructing
            ? ConnectionCredentials(connectionID: fixture.id, vault: fixture.vault) { _, _, _ in
                Issue.record("A stale rejection expired a reconstructed session")
            } : fixture.credentials
        let client = try fixture.client(provider: provider)

        await #expect(throws: CancellationError.self) { try await client.externalCredential(replacing: old) }
        let current = try await client.externalCredential()
        #expect(current.accessToken == old.accessToken && current.sessionInstanceID != old.sessionInstanceID)
        #expect(current.sessionInstanceID == replacementID)
        #expect(fixture.requests.isEmpty && fixture.expiries.count == 0)
        #expect(try fixture.vault.session(for: fixture.id)?.tokens == externalFirst)
    }

    @Test(arguments: [false, true])
    func currentRejectionRefreshesOrDetectsRevocation(revoked: Bool) async throws {
        let fixture = ExternalFixture(response: revoked ? .json("{}", status: 401) : .json(externalRefreshed))
        try await fixture.signIn()
        let client = try fixture.client()
        let original = try await client.externalCredential()
        if revoked {
            await #expect(throws: APIError.sessionExpired) { try await client.externalCredential(replacing: original) }
            #expect(await fixture.credentials.tokens() == nil && fixture.expiries.count == 1)
            #expect(try fixture.vault.session(for: fixture.id) == nil)
        } else {
            let refreshed = try await client.externalCredential(replacing: original)
            #expect(refreshed.accessToken == "access-2" && refreshed.sessionInstanceID == original.sessionInstanceID)
            let reconstructed = ConnectionCredentials(connectionID: fixture.id, vault: fixture.vault) { _, _, _ in }
            #expect(try await fixture.client(provider: reconstructed).externalCredential() == refreshed)
            #expect(fixture.expiries.count == 0)
        }
        let request = try #require(fixture.requests.first)
        #expect(fixture.requests.count == 1 && request.url?.path() == "/abs/auth/refresh")
        // Only the existing refresh protocol sends the refresh secret, never the external
        // snapshot or its local identity. Neither is added to the URL, body or new headers.
        #expect(request.value(forHTTPHeaderField: "x-refresh-token") == externalFirst.refreshToken)
        #expect(request.value(forHTTPHeaderField: "X-Proxy") == "proxy")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil && request.httpBody == nil)
        #expect(request.url?.query() == nil)
        let identity = try #require(original.sessionInstanceID).uuidString
        #expect(!String(describing: request.allHTTPHeaderFields).contains(identity))
        #expect(!String(reflecting: original).contains(original.accessToken))
        #expect(Mirror(reflecting: original).children.isEmpty)
    }

    @Test func snapshotSurvivesReconstructionOfTheSameSession() async throws {
        let fixture = ExternalFixture()
        try await fixture.signIn()
        let original = try await fixture.client().externalCredential()
        let reconstructed = ConnectionCredentials(connectionID: fixture.id, vault: fixture.vault) { _, _, _ in }
        let refreshed = try await fixture.client(provider: reconstructed).externalCredential(replacing: original)
        #expect(refreshed.sessionInstanceID == original.sessionInstanceID && refreshed.accessToken == "access-2")
        #expect(fixture.requests.count == 1)
    }

    @Test(arguments: [false, true])
    func refreshWithinTheSameIdentityUsesTheCurrentPair(sameAccess: Bool) async throws {
        let fixture = ExternalFixture()
        try await fixture.signIn()
        let client = try fixture.client()
        let original = try await client.externalCredential()
        let snapshot = try #require(await fixture.credentials.tokenSnapshot())
        let rotated = AuthTokens(
            accessToken: sameAccess ? externalFirst.accessToken : "access-new", refreshToken: "rotated-secret")
        #expect(await fixture.credentials.replaceTokens(expected: snapshot, with: rotated))

        let result = try await client.externalCredential(replacing: original)
        #expect(result.sessionInstanceID == original.sessionInstanceID)
        if sameAccess {
            #expect(result.accessToken == "access-2" && fixture.requests.count == 1)
            #expect(fixture.requests.first?.value(forHTTPHeaderField: "x-refresh-token") == "rotated-secret")
        } else {
            #expect(result.accessToken == rotated.accessToken && fixture.requests.isEmpty)
        }
    }

    @Test func unavailableIdentityDoesNotRefreshAndCannotGainAuthorityAfterMigration() async throws {
        let fixture = ExternalFixture()
        try fixture.seedLegacy(nearExpiry())
        fixture.keychain.failWrites(with: errSecInteractionNotAllowed)
        let client = try fixture.client()
        await client.setNow { Date(timeIntervalSince1970: 2000) }
        let unknown = try await client.externalCredential()
        #expect(unknown.sessionInstanceID == nil)
        await #expect(throws: CancellationError.self) { try await client.externalCredential(replacing: unknown) }
        #expect(fixture.requests.isEmpty && fixture.expiries.count == 0)

        fixture.keychain.failWrites(with: nil)
        let identified = try #require(await fixture.credentials.tokenSnapshot())
        #expect(identified.sessionInstanceID != nil)
        await #expect(throws: CancellationError.self) { try await client.externalCredential(replacing: unknown) }
        #expect(fixture.requests.isEmpty)
        let current = ExternalCredentialSnapshot(
            accessToken: identified.tokens.accessToken, sessionInstanceID: identified.sessionInstanceID)
        #expect(try await client.externalCredential(replacing: current).accessToken == "access-2")
    }

    @Test func legacyProviderAndTokenStringAPIKeepExplicitCompatibilityBehavior() async throws {
        let fixture = ExternalFixture(response: .json("{}", status: 401))
        let provider = ExternalLegacyProvider()
        let client = try fixture.client(provider: provider)
        let unknown = try await client.externalCredential()
        #expect(unknown.sessionInstanceID == nil)
        await #expect(throws: CancellationError.self) { try await client.externalCredential(replacing: unknown) }
        #expect(await provider.tokens() == externalFirst && fixture.requests.isEmpty)
        // Token-only callers still authorize a refresh/revocation with no originating identity.
        await #expect(throws: APIError.sessionExpired) { try await client.accessToken(replacing: unknown.accessToken) }
        #expect(await provider.tokens() == nil && fixture.requests.count == 1)
    }

    @Test(arguments: [200, 401])
    func replacementDuringRejectedRefreshWinsEvenWithIdenticalTokens(status: Int) async throws {
        let fixture = ExternalFixture(response: .json(externalRefreshed, status: status))
        try await fixture.signIn()
        let client = try fixture.client()
        let original = try await client.externalCredential()
        let gate = fixture.holdRefresh()
        let refreshing = Task { try await client.externalCredential(replacing: original) }
        await gate.arrived()
        try await fixture.signIn()
        let replacementID = try await fixture.credentials.loadIdentifiedSession().sessionInstanceID
        gate.open()
        await #expect(throws: CancellationError.self) { try await refreshing.value }
        #expect(await fixture.credentials.tokens() == externalFirst && fixture.expiries.count == 0)
        #expect(try fixture.vault.credentials(for: fixture.id).sessionInstanceID == replacementID)
        #expect(replacementID != original.sessionInstanceID && fixture.requests.count == 1)
    }

    @Test(arguments: [200, 401, 0])
    func initialEarlyRefreshDoesNotReturnAReplacementSessionsCredentials(status: Int) async throws {
        let fixture = ExternalFixture(
            response: status == 0 ? .failure(.notConnectedToInternet) : .json(externalRefreshed, status: status))
        let tokens = try nearExpiry()
        try await fixture.signIn(tokens)
        let client = try fixture.client()
        await client.setNow { Date(timeIntervalSince1970: 2000) }
        let gate = fixture.holdRefresh()
        let refreshing = Task { try await client.externalCredential() }
        await gate.arrived()
        try await fixture.signIn(tokens)
        gate.open()
        await #expect(throws: CancellationError.self) { try await refreshing.value }
        #expect(await fixture.credentials.tokens() == tokens && fixture.expiries.count == 0)
        #expect(fixture.requests.count == 1)
    }

    @Test func clientsCoalesceGuardedRejectionsThroughTheProvider() async throws {
        let fixture = ExternalFixture()
        try await fixture.signIn()
        let first = try fixture.client()
        let second = try fixture.client()
        let original = try await first.externalCredential()
        let gate = fixture.holdRefresh()
        let started = Task { try await first.externalCredential(replacing: original) }
        await gate.arrived()
        let joined = StubGate()
        await fixture.credentials.observeRefreshJoins { joined.reach() }
        let joining = Task { try await second.externalCredential(replacing: original) }
        await joined.arrived()
        gate.open()
        let result = try await started.value
        #expect(try await joining.value == result)
        #expect(result.accessToken == "access-2" && result.sessionInstanceID == original.sessionInstanceID)
        #expect(fixture.requests.count == 1 && fixture.expiries.count == 0)
    }

    @Test func publishingMigratedIdentityDoesNotSplitALegacyRefreshFlight() async throws {
        let fixture = ExternalFixture()
        try fixture.seedLegacy()
        fixture.keychain.failWrites(with: errSecInteractionNotAllowed)
        let legacy = try fixture.client()
        let guarded = try fixture.client()
        let gate = fixture.holdRefresh()
        let started = Task { try await legacy.accessToken(replacing: externalFirst.accessToken) }
        await gate.arrived()
        fixture.keychain.failWrites(with: nil)
        let original = try await guarded.externalCredential()
        #expect(original.sessionInstanceID != nil)
        let joined = StubGate()
        await fixture.credentials.observeRefreshJoins { joined.reach() }
        let joining = Task { try await guarded.externalCredential(replacing: original) }
        await joined.arrived()
        gate.open()
        #expect(try await started.value == "access-2")
        #expect(try await joining.value.accessToken == "access-2")
        #expect(fixture.requests.count == 1 && fixture.expiries.count == 0)
    }

    @Test(arguments: SharedRefreshEnding.allCases, [false, true])
    func initialExternalCallSharesRefreshProvenance(ending: SharedRefreshEnding, legacyOwner: Bool) async throws {
        let fixture = ExternalFixture(response: .json("{}", status: 401))
        let tokens = try nearExpiry()
        try await fixture.signIn(tokens)
        let owner = try fixture.client()
        let joiner = try fixture.client()
        await owner.setNow { Date(timeIntervalSince1970: 2000) }
        await joiner.setNow { Date(timeIntervalSince1970: 2000) }
        let originalID = try await fixture.credentials.loadIdentifiedSession().sessionInstanceID
        let gate = fixture.holdRefresh()
        defer { gate.open() }
        let started = Task {
            if legacyOwner { return try await owner.accessToken(replacing: nil) }
            return try await owner.externalCredential().accessToken
        }
        await gate.arrived()
        let joined = StubGate()
        await fixture.credentials.observeRefreshJoins { joined.reach() }
        let joining = Task { try await joiner.externalCredential() }
        await joined.arrived()

        switch ending {
        case .revoked: break
        case .signedOut: _ = await fixture.credentials.signOut()
        case .replaced: try await fixture.signIn(tokens)
        }
        gate.open()
        switch ending {
        case .revoked:
            await #expect(throws: APIError.sessionExpired) { try await started.value }
            await #expect(throws: APIError.sessionExpired) { try await joining.value }
            #expect(fixture.expiries.count == 1)
            #expect(try fixture.vault.session(for: fixture.id) == nil)
        case .signedOut:
            await #expect(throws: APIError.notAuthenticated) { try await started.value }
            await #expect(throws: APIError.notAuthenticated) { try await joining.value }
            #expect(fixture.expiries.count == 0)
            #expect(try fixture.vault.session(for: fixture.id) == nil)
        case .replaced:
            if legacyOwner {
                #expect(try await started.value == tokens.accessToken)
            } else {
                await #expect(throws: CancellationError.self) { try await started.value }
            }
            await #expect(throws: CancellationError.self) { try await joining.value }
            #expect(fixture.expiries.count == 0)
            let stored = try fixture.vault.credentials(for: fixture.id)
            #expect(stored.session?.tokens == tokens && stored.sessionInstanceID != originalID)
        }
        #expect(fixture.requests.count == 1)
    }

    @Test func legacyInitialJoinRetainsItsExistingErrorClassification() async throws {
        let fixture = ExternalFixture(response: .json("{}", status: 401))
        try await fixture.signIn(nearExpiry())
        let owner = try fixture.client()
        let legacy = try fixture.client()
        await owner.setNow { Date(timeIntervalSince1970: 2000) }
        await legacy.setNow { Date(timeIntervalSince1970: 2000) }
        let gate = fixture.holdRefresh()
        defer { gate.open() }
        let started = Task { try await owner.externalCredential() }
        await gate.arrived()
        let joined = StubGate()
        await fixture.credentials.observeRefreshJoins { joined.reach() }
        let joining = Task { try await legacy.accessToken(replacing: nil) }
        await joined.arrived()
        gate.open()
        await #expect(throws: APIError.sessionExpired) { try await started.value }
        // Deliberately unchanged compatibility behavior: this legacy client has no local
        // server-expiry history. Only the new API consumes shared revocation provenance.
        await #expect(throws: APIError.notAuthenticated) { try await joining.value }
        #expect(fixture.expiries.count == 1 && fixture.requests.count == 1)
    }

    @Test(arguments: [403, 0], [false, true])
    func forbiddenAndOfflineRetainExistingPolicy(status: Int, early: Bool) async throws {
        let fixture = ExternalFixture(
            response: status == 0 ? .failure(.notConnectedToInternet) : .json("{}", status: status))
        let tokens = try (early ? nearExpiry() : externalFirst)
        try await fixture.signIn(tokens)
        let client = try fixture.client()
        await client.setNow { Date(timeIntervalSince1970: 2000) }
        let identified = try #require(await fixture.credentials.tokenSnapshot())
        let original = ExternalCredentialSnapshot(
            accessToken: tokens.accessToken, sessionInstanceID: identified.sessionInstanceID)
        if early && status == 0 {
            #expect(try await client.externalCredential() == original)
        } else {
            let error: APIError = status == 403 ? .forbidden(message: "{}") : .network(.notConnectedToInternet)
            await #expect(throws: error) { try await client.externalCredential(replacing: early ? nil : original) }
        }
        #expect(await fixture.credentials.tokens() == tokens && fixture.expiries.count == 0)
        #expect(try fixture.vault.session(for: fixture.id)?.tokens == tokens)
        #expect(fixture.requests.count == 1)
    }
}
