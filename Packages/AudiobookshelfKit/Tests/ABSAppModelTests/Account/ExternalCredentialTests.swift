import ABSCore
import ABSRealtime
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

private final class CredentialSocketConnection: WebSocketConnection {
    let messages: AsyncThrowingStream<WebSocketMessage, any Error>
    let incoming: AsyncThrowingStream<WebSocketMessage, any Error>.Continuation
    let sent: AsyncStream<String>
    let outgoing: AsyncStream<String>.Continuation

    init() {
        (messages, incoming) = AsyncThrowingStream.makeStream()
        (sent, outgoing) = AsyncStream.makeStream()
    }

    func send(_ text: String) async throws { outgoing.yield(text) }
    func close() { incoming.finish() }
}

private final class CredentialSocketTransport: WebSocketTransport {
    let connections: AsyncStream<CredentialSocketConnection>
    let continuation: AsyncStream<CredentialSocketConnection>.Continuation

    init() { (connections, continuation) = AsyncStream.makeStream() }

    func connect(url: URL, headers: [String: String]) async throws -> any WebSocketConnection {
        let connection = CredentialSocketConnection()
        continuation.yield(connection)
        return connection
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

/// Captures exactly one real provider snapshot, then delays its delivery until the test has
/// completed a different client's operation. All comparisons still run in the real provider.
private actor DelayedExternalSnapshotProvider: TokenProvider {
    let base: ConnectionCredentials
    private var gate: StubGate?

    init(base: ConnectionCredentials, gate: StubGate) {
        self.base = base
        self.gate = gate
    }

    func tokenSnapshot() async -> TokenSnapshot? {
        let held = gate
        gate = nil
        let snapshot = await base.tokenSnapshot()
        if let held { await held.pass() }
        return snapshot
    }

    func tokens() async -> AuthTokens? { await base.tokens() }
    func replaceTokens(expected: AuthTokens, with new: AuthTokens) async -> Bool {
        await base.replaceTokens(expected: expected, with: new)
    }
    func replaceTokens(expected: TokenSnapshot, with new: AuthTokens) async -> Bool {
        await base.replaceTokens(expected: expected, with: new)
    }
    func expireSession(ifCurrent rejected: AuthTokens) async -> Bool {
        await base.expireSession(ifCurrent: rejected)
    }
    func expireSession(ifCurrent rejected: TokenSnapshot) async -> Bool {
        await base.expireSession(ifCurrent: rejected)
    }
    func expireSessionAfterRefreshes(ifCurrent rejected: AuthTokens) async -> Bool {
        await base.expireSessionAfterRefreshes(ifCurrent: rejected)
    }
    func expireSessionAfterRefreshes(ifCurrent rejected: TokenSnapshot) async -> Bool {
        await base.expireSessionAfterRefreshes(ifCurrent: rejected)
    }
    func refreshTokens(
        _ tokens: AuthTokens, using refresh: @escaping @Sendable () async throws -> Void
    ) async throws -> Bool {
        try await base.refreshTokens(tokens, using: refresh)
    }
    func refreshTokens(
        _ snapshot: TokenSnapshot, using refresh: @escaping @Sendable () async throws -> Void
    ) async throws -> Bool {
        try await base.refreshTokens(snapshot, using: refresh)
    }
}

@Suite(.timeLimit(.minutes(1))) struct ExternalCredentialTests {
    enum SharedRefreshEnding: CaseIterable, Sendable {
        case revoked, signedOut, replaced
    }

    @MainActor
    @Test(arguments: [false, true])
    func realtimeOldIdenticalTokenCannotExpireReplacement(reconnect: Bool) async throws {
        let fixture = ExternalFixture(response: .json("{}", status: 401))
        try await fixture.signIn()
        let client = try fixture.client()
        let sockets = Recorder<FakeSocket>()
        let handled = Recorder<RealtimeEvent>()
        let bridge = RealtimeBridge(
            progress: ProgressCache(),
            makeSocket: { configuration in
                let socket = FakeSocket(configuration: configuration)
                sockets.append(socket)
                return socket
            })
        bridge.didHandle = { handled.append($0) }
        await bridge.sessionDidStart(
            SessionContext(identity: identityA, client: client, isOffline: false, sessionID: 1))
        await sockets.wait(count: 1)
        let socket = try #require(sockets.values.first)
        await socket.calls.wait(for: "connect")
        let queuedFailure = socket.continuation.capture(.authFailed(message: nil))

        try await fixture.signIn()
        if reconnect {
            await bridge.sessionDidReconnect(
                SessionContext(identity: identityA, client: client, isOffline: false, sessionID: 1))
            await bridge.tokenTask?.value
        }
        // Represents the old connection's failure held in the event queue.
        socket.continuation.yield(queuedFailure)
        await handled.wait(count: 1)
        await bridge.tokenTask?.value

        #expect(fixture.requests.isEmpty)
        #expect(fixture.expiries.count == 0)
        #expect(await fixture.credentials.tokens() == externalFirst)
        await bridge.sessionWillEnd(.signOut)
    }

    @MainActor
    @Test func realtimeActualSocketUsesTheAttemptCredentialAfterReplacement() async throws {
        let fixture = ExternalFixture(response: .json("{}", status: 401))
        try await fixture.signIn()
        let client = try fixture.client()
        let transport = CredentialSocketTransport()
        var connections = transport.connections.makeAsyncIterator()
        let handled = Recorder<RealtimeEvent>()
        let bridge = RealtimeBridge(
            progress: ProgressCache(),
            makeSocket: { try SocketClient(configuration: $0, transport: transport) })
        bridge.didHandle = { handled.append($0) }
        await bridge.sessionDidStart(
            SessionContext(identity: identityA, client: client, isOffline: false, sessionID: 1))
        let connection = try #require(await connections.next())
        var sent = connection.sent.makeAsyncIterator()
        connection.incoming.yield(.text(#"0{"sid":"1","upgrades":[],"pingInterval":25000,"pingTimeout":20000}"#))
        #expect(await sent.next() == "40")
        connection.incoming.yield(.text(#"40{"sid":"1"}"#))
        #expect(await sent.next() == #"42["auth","access-1"]"#)

        try await fixture.signIn()
        connection.incoming.yield(.text(#"42["auth_failed"]"#))
        await handled.wait(for: .authFailed(message: nil))
        await bridge.tokenTask?.value
        #expect(fixture.requests.isEmpty && fixture.expiries.count == 0)
        #expect(await fixture.credentials.tokens() == externalFirst)
        await bridge.sessionWillEnd(.signOut)
    }

    @MainActor
    @Test(arguments: [false, true])
    func realtimeCurrentRejectionRefreshesOrReusesRotatedCredential(rotated: Bool) async throws {
        let fixture = ExternalFixture()
        try await fixture.signIn()
        let client = try fixture.client()
        let sockets = Recorder<FakeSocket>()
        let bridge = RealtimeBridge(
            progress: ProgressCache(),
            makeSocket: { configuration in
                let socket = FakeSocket(configuration: configuration)
                sockets.append(socket)
                return socket
            })
        await bridge.sessionDidStart(
            SessionContext(identity: identityA, client: client, isOffline: false, sessionID: 1))
        await sockets.wait(count: 1)
        let socket = try #require(sockets.values.first)
        await socket.calls.wait(for: "connect")
        if rotated {
            let snapshot = try #require(await fixture.credentials.tokenSnapshot())
            #expect(
                await fixture.credentials.replaceTokens(
                    expected: snapshot, with: AuthTokens(accessToken: "access-new", refreshToken: "rotated")))
        }

        socket.continuation.yield(.authFailed(message: nil))
        await socket.calls.wait(for: rotated ? "updateToken(access-new)" : "updateToken(access-2)")
        #expect(fixture.requests.count == (rotated ? 0 : 1))
        #expect(fixture.expiries.count == 0)
        await bridge.sessionWillEnd(.signOut)
    }

    @MainActor
    @Test func realtimeQueuedFailureIsDroppedOnStop() async throws {
        let fixture = ExternalFixture(response: .json("{}", status: 401))
        try await fixture.signIn()
        let client = try fixture.client()
        let sockets = Recorder<FakeSocket>()
        let bridge = RealtimeBridge(
            progress: ProgressCache(),
            makeSocket: { configuration in
                let socket = FakeSocket(configuration: configuration)
                sockets.append(socket)
                return socket
            })
        await bridge.sessionDidStart(
            SessionContext(identity: identityA, client: client, isOffline: false, sessionID: 1))
        await sockets.wait(count: 1)
        let socket = try #require(sockets.values.first)
        await socket.calls.wait(for: "connect")
        socket.continuation.yield(.authFailed(message: nil))
        await bridge.sessionWillEnd(.signOut)
        #expect(fixture.requests.isEmpty && fixture.expiries.count == 0)
        #expect(await fixture.credentials.tokens() == externalFirst)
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

    @Test(arguments: SharedRefreshEnding.allCases, [false, true])
    func completedExpiryBeforeTheNextReadRetainsSessionSpecificProvenance(
        ending: SharedRefreshEnding, legacyReader: Bool
    ) async throws {
        let fixture = ExternalFixture(response: .json("{}", status: 401))
        let tokens = try nearExpiry()
        try await fixture.signIn(tokens)
        let originalID = try await fixture.credentials.loadIdentifiedSession().sessionInstanceID
        let read = StubGate()
        defer { read.open() }
        let delayed = DelayedExternalSnapshotProvider(base: fixture.credentials, gate: read)
        let reader = try fixture.client(provider: delayed)
        let owner = try fixture.client()
        await reader.setNow { Date(timeIntervalSince1970: 2000) }
        await owner.setNow { Date(timeIntervalSince1970: 2000) }
        await fixture.credentials.observeRefreshJoins { Issue.record("The delayed read must not join a flight") }
        let reading = Task {
            if legacyReader { return try await reader.accessToken(replacing: nil) }
            return try await reader.externalCredential().accessToken
        }
        await read.arrived()
        switch ending {
        case .revoked:
            // The refresh, guarded expiry, callback and flight cleanup all finish before the
            // reader receives its old snapshot. There is no flight left to convey an error.
            await #expect(throws: APIError.sessionExpired) { try await owner.externalCredential() }
        case .signedOut: _ = await fixture.credentials.signOut()
        case .replaced: try await fixture.signIn(tokens)
        }
        read.open()
        switch ending {
        case .revoked:
            let expected: APIError = legacyReader ? .notAuthenticated : .sessionExpired
            await #expect(throws: expected) { try await reading.value }
            #expect(fixture.expiries.count == 1 && fixture.requests.count == 1)
            #expect(try fixture.vault.session(for: fixture.id) == nil)
        case .signedOut:
            await #expect(throws: APIError.notAuthenticated) { try await reading.value }
            #expect(fixture.expiries.count == 0 && fixture.requests.isEmpty)
            #expect(try fixture.vault.session(for: fixture.id) == nil)
        case .replaced:
            if legacyReader {
                #expect(try await reading.value == tokens.accessToken)
            } else {
                await #expect(throws: CancellationError.self) { try await reading.value }
            }
            let stored = try fixture.vault.credentials(for: fixture.id)
            #expect(stored.session?.tokens == tokens && stored.sessionInstanceID != originalID)
            #expect(fixture.expiries.count == 0 && fixture.requests.isEmpty)
        }
    }

    @Test(arguments: [false, true])
    func endedProofsAreReleasedWhenTheirLastSnapshotIsReleased(revoked: Bool) async throws {
        let fixture = ExternalFixture()
        let client = try fixture.client()
        for _ in 0..<16 {
            try await fixture.signIn()
            let external = try await client.externalCredential()
            var snapshot = await fixture.credentials.tokenSnapshot()
            weak let proof = snapshot?.expiryProof
            #expect(proof != nil && proof?.wasExpiredByServer == false)
            if revoked {
                let expired = await fixture.credentials.expireSession(ifCurrent: try #require(snapshot))
                #expect(expired)
            } else {
                _ = await fixture.credentials.signOut()
            }
            #expect(proof?.wasExpiredByServer == revoked)
            snapshot = nil
            // Neither the provider nor a retained external credential keeps ended proof.
            #expect(proof == nil && external.accessToken == externalFirst.accessToken)
        }
    }

    @Test(arguments: [false, true])
    func successfulRefreshDoesNotPinEndedProofInALivingClient(replacing: Bool) async throws {
        let fixture = ExternalFixture()
        let client = try fixture.client()
        for cycle in 0..<16 {
            try await fixture.signIn()
            let initial = try await client.externalCredential()
            var snapshot = await fixture.credentials.tokenSnapshot()
            weak let proof = snapshot?.expiryProof
            let refreshed = try await client.externalCredential(replacing: initial)
            let rotated = try #require(try fixture.vault.session(for: fixture.id)?.tokens)
            #expect(refreshed.accessToken == "access-2" && rotated.accessToken == refreshed.accessToken)
            #expect(rotated.refreshToken == "refresh-secret-2")
            #expect(refreshed.sessionInstanceID == initial.sessionInstanceID)
            #expect(fixture.requests.count == cycle + 1)
            snapshot = nil
            #expect(proof != nil && proof?.wasExpiredByServer == false)

            if replacing {
                // Reuse the successfully refreshed tokens, but create a new sign-in identity.
                try await fixture.signIn(rotated)
                #expect(try fixture.vault.session(for: fixture.id)?.tokens == rotated)
            } else {
                let ended = await fixture.credentials.signOut()
                #expect(ended?.ended?.tokens == rotated)
                #expect(try fixture.vault.session(for: fixture.id) == nil)
            }
            // Check before any new read through the client can prune its old receipt cache.
            // The client and both external credentials remain alive throughout this check.
            #expect(proof == nil)
            if replacing {
                let replacement = try await client.externalCredential()
                #expect(replacement.accessToken == refreshed.accessToken)
                #expect(replacement.sessionInstanceID != refreshed.sessionInstanceID)
                await #expect(throws: CancellationError.self) {
                    try await client.externalCredential(replacing: refreshed)
                }
            } else {
                await #expect(throws: APIError.notAuthenticated) { try await client.externalCredential() }
            }
            #expect(fixture.requests.count == cycle + 1 && fixture.expiries.count == 0)
        }
    }

    @Test(arguments: [false, true])
    func inFlightRefreshRetainsProofUntilItsGuardedResultFinishes(replacing: Bool) async throws {
        let fixture = ExternalFixture()
        try await fixture.signIn()
        let client = try fixture.client()
        let initial = try await client.externalCredential()
        var snapshot = await fixture.credentials.tokenSnapshot()
        weak let proof = snapshot?.expiryProof
        snapshot = nil
        let gate = fixture.holdRefresh()
        defer { gate.open() }
        let refreshing = Task { try await client.externalCredential(replacing: initial) }
        await gate.arrived()
        if replacing {
            try await fixture.signIn()
        } else {
            _ = await fixture.credentials.signOut()
        }
        // The provider no longer owns this proof; the held request still needs its snapshot.
        #expect(proof != nil && proof?.wasExpiredByServer == false)
        gate.open()
        await #expect(throws: CancellationError.self) { try await refreshing.value }
        #expect(proof == nil)
        let stored = try fixture.vault.session(for: fixture.id)?.tokens
        #expect(stored == (replacing ? externalFirst : nil))
        #expect(fixture.requests.count == 1 && fixture.expiries.count == 0)
    }

    @Test func aPendingOldReadDoesNotAccumulateProofsFromLaterSuccessfulRefreshes() async throws {
        let fixture = ExternalFixture()
        try await fixture.signIn(nearExpiry())
        var original = await fixture.credentials.tokenSnapshot()
        weak let oldProof = original?.expiryProof
        original = nil
        let read = StubGate()
        defer { read.open() }
        let delayed = DelayedExternalSnapshotProvider(base: fixture.credentials, gate: read)
        let client = try fixture.client(provider: delayed)
        await client.setNow { Date(timeIntervalSince1970: 2000) }
        let reading = Task { try await client.externalCredential() }
        await read.arrived()
        for cycle in 0..<16 {
            try await fixture.signIn()
            let initial = try await client.externalCredential()
            var current = await fixture.credentials.tokenSnapshot()
            weak let proof = current?.expiryProof
            let refreshed = try await client.externalCredential(replacing: initial)
            #expect(refreshed.accessToken == "access-2" && refreshed.sessionInstanceID == initial.sessionInstanceID)
            current = nil
            _ = await fixture.credentials.signOut()
            // The first read remains pending throughout, preventing normal cache pruning.
            // It may retain its own cell, but must not pin any later session's proof.
            #expect(oldProof != nil && proof == nil)
            #expect(try fixture.vault.session(for: fixture.id) == nil)
            #expect(fixture.requests.count == cycle + 1 && fixture.expiries.count == 0)
        }
        read.open()
        await #expect(throws: APIError.notAuthenticated) { try await reading.value }
        #expect(oldProof == nil)
    }

    @Test func expiryProofIsStableAcrossRefreshButNeverFollowsReplacement() async throws {
        let fixture = ExternalFixture()
        try await fixture.signIn()
        let old = try #require(await fixture.credentials.tokenSnapshot())
        let oldProof = try #require(old.expiryProof)
        let rotated = AuthTokens(accessToken: "access-2", refreshToken: "refresh-secret-2")
        #expect(await fixture.credentials.replaceTokens(expected: old, with: rotated))
        let refreshed = try #require(await fixture.credentials.tokenSnapshot())
        #expect(refreshed.expiryProof === oldProof)
        try await fixture.signIn(rotated)
        let replacement = try #require(await fixture.credentials.tokenSnapshot())
        let replacementProof = try #require(replacement.expiryProof)
        #expect(replacementProof !== oldProof)
        #expect(await !fixture.credentials.expireSession(ifCurrent: refreshed))
        #expect(!oldProof.wasExpiredByServer && !replacementProof.wasExpiredByServer)
        #expect(await fixture.credentials.expireSession(ifCurrent: replacement))
        #expect(!oldProof.wasExpiredByServer && replacementProof.wasExpiredByServer)
        try await fixture.signIn(rotated)
        let newest = try #require(await fixture.credentials.tokenSnapshot())
        #expect(newest.expiryProof !== replacementProof && newest.expiryProof?.wasExpiredByServer == false)
        #expect(await !fixture.credentials.expireSessionAfterRefreshes(ifCurrent: replacement))
        #expect(newest.expiryProof?.wasExpiredByServer == false && fixture.expiries.count == 1)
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
