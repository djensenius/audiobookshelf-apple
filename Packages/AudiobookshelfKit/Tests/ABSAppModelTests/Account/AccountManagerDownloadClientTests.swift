import ABSCore
import Foundation
import Security
import Synchronization
import Testing

@testable import ABSAPI
@testable import ABSAppModel
@testable import ABSData

/// A server on a unique stub host that issues a new token pair on each sign-in and refresh.
private final class TokenServer: Sendable {
    let host = "\(UUID().uuidString.lowercased()).download-client.test"
    let userId: String
    private let issued = Mutex(0)
    /// Answers `/auth/refresh` with 401, ending the session.
    private let rejectsRefresh = Mutex(false)

    init(userId: String) {
        self.userId = userId
        StubURLProtocol.register(host: host) { [self] request in respond(to: request) }
    }

    var address: String { "https://\(host)/abs" }

    func rejectRefreshes() { rejectsRefresh.withLock { $0 = true } }

    var refreshes: Int { StubURLProtocol.requests(host: host).filter { $0.url?.path() == "/abs/auth/refresh" }.count }

    private func respond(to request: URLRequest) -> StubResponse {
        issued.withLock { issued in
            switch request.url?.path() {
            case "/abs/status":
                return .json(
                    #"{"app":"audiobookshelf","serverVersion":"2.26.0","isInit":true,"authMethods":["local"]}"#)
            case "/abs/auth/refresh" where rejectsRefresh.withLock({ $0 }):
                return .json("{}", status: 401)
            case "/abs/login", "/abs/auth/refresh":
                issued += 1
                return .json(authJSON(tokens: issued))
            case "/abs/api/authorize":
                return .json(authJSON(tokens: nil))
            case "/abs/logout":
                return .json(#"{"redirect_url":null}"#)
            default:
                return .json("{}", status: 404)
            }
        }
    }

    private func authJSON(tokens: Int?) -> String {
        let pair = tokens.map {
            #","accessToken":"\#(userId)-access-\#($0)","refreshToken":"\#(userId)-refresh-\#($0)""#
        }
        return #"{"user":{"id":"\#(userId)","username":"david","type":"admin","token":null\#(pair ?? "")},"#
            + #""userDefaultLibraryId":"lib1","serverSettings":{"version":"2.26.0"}}"#
    }
}

@MainActor @Suite(.timeLimit(.minutes(1))) struct AccountManagerDownloadClientTests {
    let keychain = InMemoryKeychain()
    let store: ServerConnectionStore
    let manager: AccountManager

    init() throws {
        store = ServerConnectionStore(modelContainer: try DataStack(location: .inMemory).container)
        manager = AccountManager(
            store: store, keychain: keychain,
            validator: ServerValidator(sessionConfiguration: { StubURLProtocol.sessionConfiguration() }),
            sessionConfiguration: { StubURLProtocol.sessionConfiguration() })
    }

    private func signIn(to server: TokenServer, customHeaders: [String: String] = [:]) async throws -> UUID {
        let validated = try await ServerValidator(sessionConfiguration: { StubURLProtocol.sessionConfiguration() })
            .validate(address: server.address, customHeaders: customHeaders)
        try await manager.connect(local: validated, username: "david", password: "pw")
        return try #require(manager.activeConnection?.id)
    }

    @Test func activeConnectionGetsTheActiveClient() async throws {
        let id = try await signIn(to: TokenServer(userId: "usr-a"))

        let client = try #require(await manager.downloadClient(for: id))
        #expect(client === manager.client)
    }

    // MARK: - Cold restore

    /// A relaunch, as for a background download wake before the session is restored.
    private func relaunch() -> AccountManager {
        AccountManager(
            store: store, keychain: keychain,
            validator: ServerValidator(sessionConfiguration: { StubURLProtocol.sessionConfiguration() }),
            sessionConfiguration: { StubURLProtocol.sessionConfiguration() })
    }

    /// Puts a proxy's affinity cookie in `client`'s jar, as a download through it would.
    private func setBackendCookie(in client: APIClient, host: String) throws {
        let jar = try #require(client.cookieStorage)
        jar.setCookie(
            try #require(HTTPCookie(properties: [.domain: host, .path: "/", .name: "backend", .value: "download"])))
    }

    /// Whether the latest `POST /logout` to `host` sent that cookie. The active client sends it
    /// and writes the jar's cookies itself, so this shows the HTTP context the request went out
    /// with (the stub protocol doesn't see the cookies `URLSession` adds to other requests).
    private func logoutSentBackendCookie(_ host: String) -> Bool {
        StubURLProtocol.requests(host: host).filter { $0.url?.path() == "/abs/logout" }.last?
            .value(forHTTPHeaderField: "Cookie")?.contains("backend=download") == true
    }

    /// A download client made after launch, before the restore, keeps its HTTP context: the
    /// restore authorizes and stays active through it.
    @Test func coldRestoreKeepsTheBackgroundDownloadClientContext() async throws {
        let server = TokenServer(userId: "usr-a")
        let id = try await signIn(to: server)
        let relaunched = relaunch()
        let download = try #require(await relaunched.downloadClient(for: id))
        try setBackendCookie(in: download, host: server.host)
        let authorize = StubURLProtocol.hold(host: server.host, path: "/abs/api/authorize")

        let restore = Task { await relaunched.restoreSession() }
        await authorize.arrived()
        #expect(await relaunched.downloadClient(for: id) === download)
        authorize.open()
        await restore.value

        #expect(relaunched.state.user?.connectionID == id)
        #expect(relaunched.client === download)
        #expect(await relaunched.downloadClient(for: id) === download)
        await relaunched.logout()
        #expect(logoutSentBackendCookie(server.host))
    }

    /// A kept client of the restored session's generation whose custom headers aren't the saved
    /// ones, as a lookup that read the generation before a sign-in saved new headers and the
    /// headers after it would keep, isn't adopted. Such a sign-in supersedes the restore, so the
    /// entry is put in directly.
    @Test func coldRestoreDoesNotAdoptAKeptClientWithOtherHeaders() async throws {
        let server = TokenServer(userId: "usr-a")
        let id = try await signIn(to: server)
        let relaunched = relaunch()
        let download = try #require(await relaunched.downloadClient(for: id))
        let generation = try #require(relaunched.downloadClients[id]?.generation)
        let other = APIClient(
            configuration: try APIClientConfiguration(
                baseURL: try #require(URL(string: server.address)), customHeaders: ["X-Proxy": "other"]),
            tokenProvider: relaunched.credentials(for: id),
            sessionConfiguration: StubURLProtocol.sessionConfiguration())
        relaunched.downloadClients[id] = (other, generation)

        await relaunched.restoreSession()

        #expect(relaunched.state.user?.connectionID == id)
        let active = try #require(relaunched.client)
        #expect(active !== other && active !== download)
        #expect(await active.configuration.customHeaders.isEmpty)
    }

    @Test func overlappingColdRestoresKeepTheBackgroundDownloadClient() async throws {
        let server = TokenServer(userId: "usr-a")
        let id = try await signIn(to: server)
        let relaunched = relaunch()
        let download = try #require(await relaunched.downloadClient(for: id))
        let authorize = StubURLProtocol.hold(host: server.host, path: "/abs/api/authorize")

        let first = Task { await relaunched.restoreSession() }
        await authorize.arrived()
        // The second restore has begun, superseding the first, before the first's authorize returns.
        let secondBegan = StubGate()
        relaunched.restoreWillChooseConnection = { secondBegan.reach() }
        let second = Task { await relaunched.restoreSession() }
        await secondBegan.arrived()
        authorize.open()
        await first.value
        await second.value

        #expect(relaunched.state.user?.connectionID == id)
        #expect(relaunched.client === download)
        #expect(await relaunched.downloadClient(for: id) === download)
    }

    /// Each saved connection keeps its own download client: restoring one adopts only its own,
    /// and switching to the other adopts that one's.
    @Test func coldRestoreAndSwitchKeepEachConnectionsDownloadClient() async throws {
        let serverA = TokenServer(userId: "usr-a")
        let idA = try await signIn(to: serverA)
        let idB = try await signIn(to: TokenServer(userId: "usr-b"))
        let relaunched = relaunch()
        let downloadA = try #require(await relaunched.downloadClient(for: idA))
        let downloadB = try #require(await relaunched.downloadClient(for: idB))
        try setBackendCookie(in: downloadA, host: serverA.host)

        await relaunched.restoreSession()
        #expect(relaunched.state.user?.connectionID == idB)
        #expect(relaunched.client === downloadB)
        #expect(await relaunched.downloadClient(for: idA) === downloadA)

        try await relaunched.switch(to: idA)
        #expect(relaunched.client === downloadA)
        #expect(await relaunched.downloadClient(for: idB) === downloadB)
        await relaunched.logout()
        #expect(logoutSentBackendCookie(serverA.host))
    }

    /// A sign-in that supersedes the restore, with the same or new headers, gets its own client;
    /// a later restore doesn't adopt the download client of the replaced session.
    @Test(arguments: [false, true])
    func signInSupersedesColdRestoreWithoutReusingItsDownloadClient(changesHeaders: Bool) async throws {
        let server = TokenServer(userId: "usr-a")
        let id = try await signIn(to: server)
        let relaunched = relaunch()
        let download = try #require(await relaunched.downloadClient(for: id))
        let authorize = StubURLProtocol.hold(host: server.host, path: "/abs/api/authorize")
        let restore = Task { await relaunched.restoreSession() }
        await authorize.arrived()
        let headers = changesHeaders ? ["X-Proxy": "new"] : [:]
        let validated = try await ServerValidator(sessionConfiguration: { StubURLProtocol.sessionConfiguration() })
            .validate(address: server.address, customHeaders: headers)
        try await relaunched.connect(local: validated, username: "david", password: "pw")
        let replacement = try #require(relaunched.client)
        authorize.open()
        await restore.value

        #expect(relaunched.state.user?.connectionID == id)
        #expect(replacement !== download)
        #expect(relaunched.client === replacement)
        #expect(await relaunched.downloadClient(for: id) === replacement)
        #expect(await replacement.currentAccessToken() == "usr-a-access-2")

        await relaunched.restoreSession()
        #expect(relaunched.client !== download)
        #expect(await relaunched.client?.configuration.customHeaders == headers)
    }

    /// A download client kept from a session a later sign-in replaced isn't adopted by a switch.
    @Test func switchDoesNotReuseDownloadClientFromReplacedSession() async throws {
        let serverA = TokenServer(userId: "usr-a")
        let serverB = TokenServer(userId: "usr-b")
        let idA = try await signIn(to: serverA)
        _ = try await signIn(to: serverB)
        let old = try #require(await manager.downloadClient(for: idA))
        _ = try await signIn(to: serverA)
        _ = try await signIn(to: serverB)

        try await manager.switch(to: idA)

        let current = try #require(manager.client)
        #expect(current !== old)
        #expect(await current.currentAccessToken() == "usr-a-access-2")
        #expect(await manager.downloadClient(for: idA) === current)
    }

    /// A logout during the restore drops the download client; signing in again doesn't adopt it.
    @Test func logoutDuringColdRestoreDropsTheDownloadClient() async throws {
        let server = TokenServer(userId: "usr-a")
        let id = try await signIn(to: server)
        let relaunched = relaunch()
        let download = try #require(await relaunched.downloadClient(for: id))
        let authorize = StubURLProtocol.hold(host: server.host, path: "/abs/api/authorize")
        let restore = Task { await relaunched.restoreSession() }
        await authorize.arrived()
        await relaunched.logout()
        authorize.open()
        await restore.value

        #expect(relaunched.state == .signedOut)
        #expect(await relaunched.downloadClient(for: id) == nil)
        let validated = try await ServerValidator(sessionConfiguration: { StubURLProtocol.sessionConfiguration() })
            .validate(address: server.address, customHeaders: [:])
        try await relaunched.connect(local: validated, username: "david", password: "pw")
        #expect(relaunched.client !== download)
        #expect(await relaunched.downloadClient(for: id) === relaunched.client)
    }

    @Test func savedConnectionThatIsNotActiveGetsOneClientOverItsCredentials() async throws {
        let serverA = TokenServer(userId: "usr-a")
        let idA = try await signIn(to: serverA)
        let idB = try await signIn(to: TokenServer(userId: "usr-b"))
        #expect(manager.activeConnection?.id == idB)

        let client = try #require(await manager.downloadClient(for: idA))
        #expect(client !== manager.client)
        #expect(await client.configuration.baseURL.host() == serverA.host)
        #expect(await client.currentAccessToken() == "usr-a-access-1")
        #expect(await manager.downloadClient(for: idA) === client)

        // A refresh goes through the connection's credentials: it's saved for the connection.
        #expect(try await client.accessToken(replacing: "usr-a-access-1") == "usr-a-access-2")
        #expect(serverA.refreshes == 1)
        #expect(try CredentialVault(keychain: keychain).session(for: idA)?.tokens.accessToken == "usr-a-access-2")
    }

    @Test func unknownConnectionGetsNothing() async throws {
        _ = try await signIn(to: TokenServer(userId: "usr-a"))

        #expect(await manager.downloadClient(for: UUID()) == nil)
    }

    @Test func signedOutConnectionGetsNothing() async throws {
        let idA = try await signIn(to: TokenServer(userId: "usr-a"))
        let idB = try await signIn(to: TokenServer(userId: "usr-b"))
        #expect(await manager.downloadClient(for: idA) != nil)

        try await manager.switch(to: idA)
        await manager.logout()

        #expect(await manager.downloadClient(for: idA) == nil)
        #expect(await manager.downloadClient(for: idB) != nil)
    }

    /// An expiry whose delete failed saves the sign-out without a logout; a kept client isn't used.
    @Test func connectionSignedOutInTheStoreGetsNothingEvenWithAKeptClient() async throws {
        let idA = try await signIn(to: TokenServer(userId: "usr-a"))
        _ = try await signIn(to: TokenServer(userId: "usr-b"))
        #expect(await manager.downloadClient(for: idA) != nil)

        #expect(try await store.setSignedOut(id: idA, at: .now))

        #expect(await manager.downloadClient(for: idA) == nil)
    }

    /// An expiry deletes the tokens without saving a sign-out; the kept client isn't used.
    @Test func expiredConnectionGetsNothingEvenWithAKeptClient() async throws {
        let serverA = TokenServer(userId: "usr-a")
        let idA = try await signIn(to: serverA)
        let idB = try await signIn(to: TokenServer(userId: "usr-b"))
        let kept = try #require(await manager.downloadClient(for: idA))

        serverA.rejectRefreshes()
        await #expect(throws: APIError.sessionExpired) { try await kept.accessToken(replacing: "usr-a-access-1") }

        #expect(try await store.connection(id: idA)?.signedOutAt == nil)
        #expect(await manager.downloadClient(for: idA) == nil)
        #expect(await manager.downloadClient(for: idB) === manager.client)
    }

    /// A sign-out while the lookup reads the Keychain: the session it read is being deleted.
    @Test func lookupThatOverlapsASignOutGetsNothing() async throws {
        let idA = try await signIn(to: TokenServer(userId: "usr-a"))
        // A relaunch, so the lookup reads the session from the Keychain.
        let relaunched = AccountManager(
            store: store, keychain: keychain,
            validator: ServerValidator(sessionConfiguration: { StubURLProtocol.sessionConfiguration() }),
            sessionConfiguration: { StubURLProtocol.sessionConfiguration() })
        let read = keychain.holdNextRead()
        let lookup = Task { await relaunched.downloadClient(for: idA) }
        await read.arrived()

        // Restoring A, so the logout signs A out; both wait for the held read.
        let restore = Task { await relaunched.restoreSession() }
        while relaunched.state != .restoring { await Task.yield() }
        let logout = Task { await relaunched.logout() }
        while try await store.connection(id: idA)?.signedOutAt == nil { await Task.yield() }
        read.open()

        #expect(await lookup.value == nil)
        _ = await logout.value
        await restore.value
        #expect(relaunched.state == .signedOut)
        #expect(await relaunched.downloadClient(for: idA) == nil)
    }

    @Test func removedConnectionGetsNothing() async throws {
        let idA = try await signIn(to: TokenServer(userId: "usr-a"))
        let idB = try await signIn(to: TokenServer(userId: "usr-b"))
        #expect(await manager.downloadClient(for: idA) != nil)

        try await manager.remove(idA)
        #expect(await manager.downloadClient(for: idA) == nil)

        try await manager.remove(idB)
        #expect(await manager.downloadClient(for: idB) == nil)
    }

    @Test func signingInAgainGivesTheNewClient() async throws {
        let server = TokenServer(userId: "usr-a")
        let id = try await signIn(to: server)
        let first = try #require(await manager.downloadClient(for: id))

        await manager.logout()
        #expect(await manager.downloadClient(for: id) == nil)
        _ = try await signIn(to: server)

        let second = try #require(await manager.downloadClient(for: id))
        #expect(second !== first && second === manager.client)
    }

    /// A client kept from before a new sign-in to the connection (which may change its custom
    /// headers) isn't used once the connection is no longer active.
    @Test func signingInAgainReplacesAKeptClientWithTheNewHeaders() async throws {
        let serverA = TokenServer(userId: "usr-a")
        let idA = try await signIn(to: serverA)
        let serverB = TokenServer(userId: "usr-b")
        _ = try await signIn(to: serverB)
        let kept = try #require(await manager.downloadClient(for: idA))
        #expect(await kept.configuration.customHeaders.isEmpty)

        // Signed into again with new headers, then switched away without a lookup while active.
        #expect(try await signIn(to: serverA, customHeaders: ["X-Proxy": "1"]) == idA)
        _ = try await signIn(to: serverB)

        let client = try #require(await manager.downloadClient(for: idA))
        #expect(client !== kept)
        #expect(await client.configuration.customHeaders == ["X-Proxy": "1"])
        #expect(await manager.downloadClient(for: idA) === client)
    }

    /// While the active connection signs in again with new headers, its new credentials are
    /// saved before its client is replaced (here, while the session they replace is ended):
    /// the lookup makes a client with the new headers instead of the active one's.
    @Test func signingInAgainWhileActiveDoesNotHandOutTheOldClient() async throws {
        let serverA = TokenServer(userId: "usr-a")
        let idA = try await signIn(to: serverA)
        let old = try #require(manager.client)
        let logout = StubURLProtocol.hold(host: serverA.host, path: "/abs/logout")

        let again = Task { try await signIn(to: serverA, customHeaders: ["X-Proxy": "1"]) }
        await logout.arrived()
        let client = try #require(await manager.downloadClient(for: idA))
        logout.open()
        #expect(try await again.value == idA)

        #expect(client !== old)
        #expect(await client.configuration.customHeaders == ["X-Proxy": "1"])
        #expect(await manager.downloadClient(for: idA) === manager.client)
    }

    /// A sign-in to the active connection that saved new headers and tokens, then was
    /// cancelled, leaves the active client with the old headers: the lookup doesn't hand it out
    /// with the new tokens.
    @Test func cancelledSignInAgainDoesNotHandOutTheOldClient() async throws {
        let serverA = TokenServer(userId: "usr-a")
        let idA = try await signIn(to: serverA)
        let old = try #require(manager.client)
        let logout = StubURLProtocol.hold(host: serverA.host, path: "/abs/logout")

        let again = Task { try await signIn(to: serverA, customHeaders: ["X-Proxy": "1"]) }
        await logout.arrived()
        again.cancel()
        logout.open()
        _ = await again.result
        #expect(manager.client === old)

        let client = try #require(await manager.downloadClient(for: idA))
        #expect(client !== old)
        #expect(await client.configuration.customHeaders == ["X-Proxy": "1"])
        let access = try #require(try await manager.downloadAccess(for: idA) { await $0.currentAccessToken() })
        #expect(access.client === client)
        #expect(access.token == "usr-a-access-2")
    }

    /// A token read while a sign-in replaces the connection's credentials isn't handed out with
    /// the client looked up before it; the next lookup gets the new sign-in's.
    @Test func tokenReadDuringASignInIsNotUsed() async throws {
        let serverA = TokenServer(userId: "usr-a")
        let idA = try await signIn(to: serverA)
        let validated = try await ServerValidator(sessionConfiguration: { StubURLProtocol.sessionConfiguration() })
            .validate(address: serverA.address, customHeaders: ["X-Proxy": "1"])
        let manager = manager

        let access = try await manager.downloadAccess(for: idA) { @MainActor client in
            let token = await client.currentAccessToken()
            try await manager.connect(local: validated, username: "david", password: "pw")
            return token
        }

        #expect(access?.token == nil)
        let fresh = try #require(try await manager.downloadAccess(for: idA) { await $0.currentAccessToken() })
        #expect(await fresh.client.configuration.customHeaders == ["X-Proxy": "1"])
        #expect(fresh.token == "usr-a-access-2")
    }

    // MARK: - Expiry

    /// An expiry is reported, active or not, so the downloads are stopped even when no
    /// session of the connection ends (a restore, another connection).
    @Test(arguments: [false, true])
    func expiryIsReported(active: Bool) async throws {
        let serverA = TokenServer(userId: "usr-a")
        let idA = try await signIn(to: serverA)
        if !active { _ = try await signIn(to: TokenServer(userId: "usr-b")) }
        let client = try #require(await manager.downloadClient(for: idA))
        let reported = Mutex<[UUID]>([])
        manager.credentialsExpired = { id in reported.withLock { $0.append(id) } }

        serverA.rejectRefreshes()
        await #expect(throws: APIError.sessionExpired) { try await client.accessToken(replacing: "usr-a-access-1") }

        #expect(reported.withLock { $0 } == [idA])
    }

    // MARK: - Replacement

    /// A sign-in over a saved session is reported, whether the connection was the active one or
    /// another was; a first sign-in, which replaces nothing, isn't.
    @Test(arguments: [false, true])
    func replacingASavedSessionIsReported(active: Bool) async throws {
        let reported = Mutex<[UUID]>([])
        manager.credentialsReplaced = { id in reported.withLock { $0.append(id) } }
        let serverA = TokenServer(userId: "usr-a")
        let idA = try await signIn(to: serverA)
        if !active { _ = try await signIn(to: TokenServer(userId: "usr-b")) }
        #expect(reported.withLock { $0 }.isEmpty)

        #expect(try await signIn(to: serverA) == idA)

        #expect(reported.withLock { $0 } == [idA])
    }

    /// A sign-in after a sign-out deleted the session replaces nothing.
    @Test func signingInAfterASignOutReportsNoReplacement() async throws {
        let reported = Mutex(0)
        manager.credentialsReplaced = { _ in reported.withLock { $0 += 1 } }
        let serverA = TokenServer(userId: "usr-a")
        _ = try await signIn(to: serverA)
        _ = await manager.logout()

        _ = try await signIn(to: serverA)

        #expect(reported.withLock { $0 } == 0)
    }

    // MARK: - Removal

    /// The downloads are stopped once the session is deleted, but while the connection is
    /// still saved, for an inactive connection as for the active one.
    @Test(arguments: [false, true])
    func removalReportsTheDeletedCredentialsBeforeRemovingTheConnection(active: Bool) async throws {
        let idA = try await signIn(to: TokenServer(userId: "usr-a"))
        if !active { _ = try await signIn(to: TokenServer(userId: "usr-b")) }
        let reported = Mutex<[(id: UUID, sessionDeleted: Bool, connectionSaved: Bool)]>([])
        let keychain = keychain
        let store = store
        manager.credentialsRemoved = { id in
            let deleted = (try? CredentialVault(keychain: keychain).session(for: id)) == nil
            let saved = (try? await store.connection(id: id)) != nil
            reported.withLock { $0.append((id, deleted, saved)) }
        }

        try await manager.remove(idA)

        let calls = reported.withLock { $0 }
        #expect(calls.count == 1)
        #expect(calls.first?.id == idA)
        #expect(calls.first?.sessionDeleted == true)
        #expect(calls.first?.connectionSaved == true)
    }

    /// A removal whose Keychain delete fails keeps the session, so the downloads keep their
    /// progress: nothing is reported.
    @Test func failedRemovalReportsNothing() async throws {
        let idA = try await signIn(to: TokenServer(userId: "usr-a"))
        _ = try await signIn(to: TokenServer(userId: "usr-b"))
        let reported = Mutex(0)
        manager.credentialsRemoved = { _ in reported.withLock { $0 += 1 } }
        keychain.failWrites(with: errSecInteractionNotAllowed) { $0 == nil }

        await #expect(throws: KeychainError.self) { try await manager.remove(idA) }

        #expect(reported.withLock { $0 } == 0)
        #expect(try await store.connection(id: idA) != nil)
    }

    /// An expiry during a removal whose Keychain delete then fails is still reported, so the
    /// connection's downloads are cleaned up although ``AccountManager/credentialsRemoved`` isn't
    /// called.
    @Test func expiryDuringAFailedRemovalIsReported() async throws {
        let serverA = TokenServer(userId: "usr-a")
        let idA = try await signIn(to: serverA)
        _ = try await signIn(to: TokenServer(userId: "usr-b"))
        let client = try #require(await manager.downloadClient(for: idA))
        let expired = Mutex<[UUID]>([])
        let removed = Mutex(0)
        manager.credentialsExpired = { id in expired.withLock { $0.append(id) } }
        manager.credentialsRemoved = { _ in removed.withLock { $0 += 1 } }
        let keychain = keychain
        manager.willDeleteRemovedSession = {
            serverA.rejectRefreshes()
            _ = try? await client.accessToken(replacing: "usr-a-access-1")
            keychain.failWrites(with: errSecInteractionNotAllowed)
        }

        await #expect(throws: KeychainError.self) { try await manager.remove(idA) }

        #expect(expired.withLock { $0 } == [idA])
        #expect(removed.withLock { $0 } == 0)
    }
}
