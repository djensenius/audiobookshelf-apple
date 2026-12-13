import ABSAPI
import ABSAppModel
import ABSCore
import ABSData
import ABSUI
import Foundation
import Observation
import Security
import Testing

@testable import Audiobookshelf

/// Records what the lifecycle asks of a session participant, and what the shell reopens.
@MainActor
private final class Recorder: SessionParticipant {
    enum Event: Equatable {
        case start(SessionIdentity)
        case flush
        case end(SessionEndReason)
    }

    var events: [Event] = []
    /// Each opened end-session URL, with the gate when it was opened.
    var opened: [(url: URL, gate: AuthGate)] = []
    /// The root's links, as `RootView` keeps them.
    var links = SceneLinks()

    /// Hands a confirmed switch's link to ``links``, as `RootView` does.
    func reopener(_ lifecycle: SessionLifecycle) -> LinkReopener {
        LinkReopener(
            beginSwitch: { self.links.beginSwitch(with: $0, epoch: lifecycle.linkEpoch) },
            finishSwitch: {
                self.links.finishSwitch($0, gate: lifecycle.gate, epoch: lifecycle.linkEpoch)
            })
    }

    /// A link reaching the root now.
    func receive(_ link: DeepLink, _ lifecycle: SessionLifecycle) {
        links.receive(link, gate: lifecycle.gate, epoch: lifecycle.linkEpoch)
    }

    /// A continued Handoff activity reaching the root now, resolved as `RootView` resolves it.
    /// - Returns: The account the root would say isn't signed in here.
    func receive(_ handoff: HandoffActivity, _ lifecycle: SessionLifecycle) async -> HandoffAccount? {
        let arrival = links.reserveArrival()
        let (gate, epoch) = (lifecycle.gate, lifecycle.linkEpoch)
        let resolution = await lifecycle.resolve(handoff)
        return links.receive(resolution, gate: gate, epoch: epoch, arrival: arrival, currentEpoch: lifecycle.linkEpoch)
    }

    /// The link the root hands the host now.
    func waitingLink(_ lifecycle: SessionLifecycle) -> DeepLink? {
        links.link(atEpoch: lifecycle.linkEpoch)
    }

    func sessionDidStart(_ context: SessionContext) async { events.append(.start(context.identity)) }
    func sessionWillEnd(_ reason: SessionEndReason) async { events.append(.end(reason)) }
    func flush() async { events.append(.flush) }
}

@MainActor
private final class ReaderHeldReconnect: SessionParticipant {
    private let events: AsyncStream<Int>
    private let eventContinuation: AsyncStream<Int>.Continuation
    private let release: AsyncStream<Void>
    private let releaseContinuation: AsyncStream<Void>.Continuation
    private(set) var started: SessionContext?
    private(set) var ends: [SessionEndReason] = []
    private var reconnects = 0
    var holdNext = false
    var checkEnd: () -> Void = {}

    init() {
        (events, eventContinuation) = AsyncStream.makeStream()
        (release, releaseContinuation) = AsyncStream.makeStream()
    }

    func sessionDidStart(_ context: SessionContext) async { started = context }
    func sessionWillEnd(_ reason: SessionEndReason) async {
        checkEnd()
        ends.append(reason)
    }

    func sessionDidReconnect(_ context: SessionContext) async {
        reconnects += 1
        eventContinuation.yield(reconnects)
        if holdNext {
            holdNext = false
            for await _ in release {}
        }
    }

    func waitForReconnect(_ count: Int) async -> Bool {
        for await event in events where event == count { return true }
        return false
    }

    func open() { releaseContinuation.finish() }
}

/// The Account tab, server list and link switch, against an in-memory `AppEnvironment`.
@MainActor @Suite(.timeLimit(.minutes(1))) struct AccountShellTests {
    @Test func readerSourceDeniesCoalescedRoundTripThroughProductionAdapter() async throws {
        let environment = try makeEnvironment()
        let accounts = try #require(environment.accounts)
        let lifecycle = SessionLifecycle(source: AccountSessionAdapter(accounts: accounts))
        let participant = ReaderHeldReconnect()
        lifecycle.register(participant, stage: .connect)
        await lifecycle.start()
        let hosts = [Self.host(), Self.host()]
        defer {
            participant.open()
            cleanUp(hosts)
        }
        let a = try await signIn(accounts, to: hosts[0])
        await waitFor(.ready(a, isOffline: false), in: lifecycle)
        let b = try await signIn(accounts, to: hosts[1])
        await waitFor(.ready(b, isOffline: false), in: lifecycle)
        let original = try #require(lifecycle.readySession)
        let context = try #require(participant.started)
        #expect(context.identity == b)

        let request = EbookFileRequest(
            connectionID: b.connectionID, itemID: "generated-book", fileIno: nil,
            fileExtension: "epub", version: "generated-v1")
        let source = try #require(accounts.makeReaderContentSource(request: request, ready: original))
        let authority = source.pairingAuthority
        #expect(authority.sessionToken != nil)

        participant.holdNext = true
        try await accounts.switch(to: b.connectionID)
        try #require(await participant.waitForReconnect(1))
        try await accounts.switch(to: a.connectionID)
        #expect(accounts.activeConnection?.id == a.connectionID)
        #expect(authority.sessionToken == nil)
        try await accounts.switch(to: b.connectionID)
        #expect(accounts.activeConnection?.id == b.connectionID)
        #expect(authority.sessionToken == nil)
        #expect(accounts.makeReaderContentSource(request: request, ready: original) == nil)

        participant.open()
        // A future lifecycle fix may end/restart instead of reconnecting. Only old-origin
        // denial is required here, not preservation of stale ReadySession or reconnect counts.
        #expect(authority.sessionToken == nil)
        #expect(accounts.makeReaderContentSource(request: request, ready: original) == nil)
    }

    @Test func readerDerivedReadinessProjectsSameAccountReauthThroughProductionAdapter() async throws {
        let environment = try makeEnvironment()
        let accounts = try #require(environment.accounts)
        let host = Self.host()
        defer { cleanUp([host]) }
        let lifecycle = SessionLifecycle(source: AccountSessionAdapter(accounts: accounts))
        await lifecycle.start()
        let identity = try await signIn(accounts, to: host)
        await waitFor(.ready(identity, isOffline: false), in: lifecycle)
        let before = try #require(lifecycle.readerContentReadiness)
        let request = EbookFileRequest(
            connectionID: identity.connectionID, itemID: "generated-book", fileIno: nil,
            fileExtension: "epub", version: "generated-v1")
        let source = try #require(accounts.makeReaderContentSource(request: request, ready: before.session))
        let authority = source.pairingAuthority
        #expect(authority.sessionToken != nil)
        #expect(try await signIn(accounts, to: host) == identity)
        let after = try #require(lifecycle.readerContentReadiness)
        #expect(after != before)
        #expect(before.session == after.session)
        #expect(Set([before.session, after.session]).count == 1)
        #expect(authority.sessionToken == nil)
        #expect(accounts.makeReaderContentSource(request: request, ready: before.session) == nil)
        let next = try #require(accounts.makeReaderContentSource(request: request, ready: after.session))
        #expect(next.pairingAuthority.sessionToken != nil)
    }

    @Test func readerSourceProductionAdapterExpiryReentryAndRoutedLogout() async throws {
        let environment = try makeEnvironment()
        let host = Self.host()
        defer { cleanUp([host]) }
        let accounts = try #require(environment.accounts)
        let lifecycle = SessionLifecycle(source: AccountSessionAdapter(accounts: accounts))
        let participant = ReaderHeldReconnect()
        lifecycle.register(participant, stage: .connect)
        await lifecycle.start()
        let identity = try await signIn(accounts, to: host)
        await waitFor(.ready(identity, isOffline: false), in: lifecycle)
        let old = try #require(lifecycle.readySession)
        let request = EbookFileRequest(
            connectionID: identity.connectionID, itemID: "generated-book",
            fileIno: nil, fileExtension: "epub", version: "generated-v1")
        let source = try #require(accounts.makeReaderContentSource(request: request, ready: old))
        let authority = source.pairingAuthority
        #expect(authority.sessionToken != nil)
        var sawExpiry = false
        let previousExpiry = accounts.credentialsExpired
        accounts.credentialsExpired = { id in
            previousExpiry?(id)
            sawExpiry = true
            #expect(accounts.state.user?.connectionID == identity.connectionID)
            #expect(authority.sessionToken == nil)
            #expect(accounts.makeReaderContentSource(request: request, ready: old) == nil)
        }
        ConnectTestProtocol.revoke(host)
        let client = try #require(accounts.client)
        await #expect(throws: APIError.sessionExpired) { try await client.send(AuthEndpoints.authorize()) }
        #expect(sawExpiry)
        await waitFor(.connect, in: lifecycle)
        ConnectTestProtocol.forget(host)
        let reentered = try await signIn(accounts, to: host)
        #expect(reentered == identity)
        await waitFor(.ready(identity, isOffline: false), in: lifecycle)
        let ready = try #require(lifecycle.readySession)
        let next = try #require(accounts.makeReaderContentSource(request: request, ready: ready))
        #expect(authority.sessionToken == nil)
        #expect(accounts.makeReaderContentSource(request: request, ready: old) == nil)
        let nextAuthority = next.pairingAuthority
        #expect(nextAuthority.sessionToken != nil)
        var sawEnd = false
        participant.checkEnd = {
            sawEnd = true
            #expect(accounts.state.user?.connectionID == identity.connectionID)
            #expect(nextAuthority.sessionToken == nil)
        }
        _ = await lifecycle.signOut()
        #expect(sawEnd)
        #expect(nextAuthority.sessionToken == nil)
    }

    @Test func productionAdapterRevokesRefreshBeforeFailedSwitchRestart() async throws {
        let environment = try makeEnvironment()
        let host = Self.host("hold-refresh-")
        defer { ConnectTestProtocol.release(host); cleanUp([host]) }
        let accounts = try #require(environment.accounts)
        await environment.lifecycle.start()
        let identity = try await signIn(accounts, to: host)
        await waitFor(.ready(identity, isOffline: false), in: environment.lifecycle)
        let origin = try #require(environment.lifecycle.readySession)
        let readerRequest = EbookFileRequest(
            connectionID: identity.connectionID, itemID: "generated-book",
            fileIno: "fixture-ino", fileExtension: "epub", version: "generated-v1")
        let reader = try #require(accounts.makeReaderContentSource(request: readerRequest, ready: origin))
        let pairing = reader.pairingAuthority
        #expect(pairing.sessionToken != nil)
        let oldClient = try #require(accounts.client)
        let arrival = ConnectTestProtocol.nextRefresh(host)
        ConnectTestProtocol.revoke(host)
        let request = Task { try await oldClient.send(AuthEndpoints.authorize()) }
        for await _ in arrival { break }
        do {
            try await environment.lifecycle.switchAccount(to: UUID(), from: origin)
            Issue.record("Switch to a missing connection unexpectedly succeeded")
        } catch {
            #expect(error is AccountError)
        }
        let restarted = try #require(environment.lifecycle.readySession)
        #expect(restarted != origin)
        #expect(pairing.sessionToken == nil)
        #expect(accounts.makeReaderContentSource(request: readerRequest, ready: origin) == nil)
        #expect(accounts.makeReaderContentSource(request: readerRequest, ready: restarted) != nil)
        ConnectTestProtocol.release(host)
        await #expect(throws: CancellationError.self) { try await request.value }
        #expect(accounts.state.user?.connectionID == identity.connectionID)
        #expect(environment.lifecycle.gate == .ready(identity, isOffline: false))
        #expect(await oldClient.currentAccessToken() == "test-access")
    }

    private let keychain = ConnectTestKeychain()
    private let suiteName = "AccountShellTests.\(UUID().uuidString)"
    private let downloads = TestDownloads()

    private func makeEnvironment() throws -> AppEnvironment {
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        return AppEnvironment(
            settings: AppSettings(defaults: defaults), storeLocation: .inMemory, keychain: keychain,
            sessionConfiguration: ConnectTestProtocol.configuration, downloadsRoot: downloads.root,
            makeDownloadSession: downloads.makeSession)
    }

    private func cleanUp(_ hosts: [String]) {
        UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        downloads.cleanUp()
        hosts.forEach(ConnectTestProtocol.forget)
    }

    private static func host(_ prefix: String = "") -> String {
        "\(prefix)\(UUID().uuidString.lowercased()).connect-ui.test"
    }

    /// Signs in to `host` in the connect flow; with a `lifecycle`, as the add-server sheet does.
    private func signIn(
        _ accounts: AccountManager, to host: String, openID: Bool = false, lifecycle: SessionLifecycle? = nil
    ) async throws -> SessionIdentity {
        let model = connectModel(accounts, lifecycle: lifecycle)
        model.addServer()
        model.address = "https://\(host)"
        await model.submitAddress()
        if openID {
            await model.signInWithOpenID(
                using: WebAuthenticationSessionAuthenticator { _, _ in
                    URL(string: "audiobookshelf://oauth?code=test-code&state=test-state")!
                })
        } else {
            model.username = "reader"
            await model.signIn()
        }
        try #require(model.phase == .done)
        let saved = try #require(accounts.activeConnection)
        return SessionIdentity(connectionID: saved.id, userID: saved.userId)
    }

    /// Starts an OpenID sign-in in `model` whose browser stays open until it's cancelled.
    private func heldOpenID(_ model: ConnectViewModel) async -> Task<Void, Never> {
        let (opened, browser) = AsyncStream<Void>.makeStream()
        let task = Task {
            await model.signInWithOpenID(
                using: WebAuthenticationSessionAuthenticator { _, _ in
                    browser.finish()
                    try await Task.sleep(for: .seconds(600))  // Until cancelled.
                    throw CancellationError()
                })
        }
        for await _ in opened {}
        return task
    }

    private func connectModel(_ accounts: AccountManager, lifecycle: SessionLifecycle? = nil) -> ConnectViewModel {
        ConnectViewModel(
            accounts: accounts, validator: ServerValidator(sessionConfiguration: ConnectTestProtocol.configuration),
            localNetwork: PreviewLocalNetworkAccess(), lifecycle: lifecycle)
    }

    /// A relaunch: new accounts over the same store and Keychain.
    private func relaunchedAccounts(_ environment: AppEnvironment) throws -> AccountManager {
        let stack = try #require(environment.dataStack)
        return AccountManager(
            store: ServerConnectionStore(modelContainer: stack.container), keychain: keychain,
            validator: ServerValidator(sessionConfiguration: ConnectTestProtocol.configuration),
            sessionConfiguration: ConnectTestProtocol.configuration)
    }

    private func waitFor(_ gate: AuthGate, in lifecycle: SessionLifecycle) async {
        for await current in Observations({ @MainActor in lifecycle.gate }) where current == gate { return }
    }

    /// Signed in to two servers, A then B; the lifecycle is ready for B.
    private func twoServers(
        _ environment: AppEnvironment, recorder: Recorder, hostA: String = host()
    ) async throws -> (a: SessionIdentity, b: SessionIdentity, hosts: [String]) {
        let accounts = try #require(environment.accounts)
        environment.lifecycle.register(recorder, stage: .connect)
        await environment.lifecycle.start()
        let hosts = [hostA, Self.host()]
        let a = try await signIn(accounts, to: hosts[0])
        await waitFor(.ready(a, isOffline: false), in: environment.lifecycle)
        let b = try await signIn(accounts, to: hosts[1])
        await waitFor(.ready(b, isOffline: false), in: environment.lifecycle)
        return (a, b, hosts)
    }

    /// Shows the router's pending link in `prompt`, as the dialog does, and returns its request.
    private func present(
        _ router: Router, _ confirmation: ServerSwitchConfirmation, in prompt: inout ServerSwitchPrompt
    ) async throws -> ServerSwitchRequest {
        let target = try #require(await confirmation.review(router))
        prompt.present(target.link, for: target.connection)
        return try #require(prompt.shown)
    }

    // MARK: Server ID

    @Test func theShownShellsConnectionIsTheServerID() {
        let identity = SessionIdentity(connectionID: UUID(), userID: "user")
        #expect(SceneContent(.ready(identity, isOffline: false)).serverID == identity.connectionID)
        #expect(SceneContent(.ready(identity, isOffline: true)).serverID == identity.connectionID)
        // The outgoing shell stays up during a switch, still showing its own server's covers.
        #expect(SceneContent(.switching(from: identity)).serverID == identity.connectionID)
        for gate: AuthGate in [.launching, .connect, .signingOut(from: identity)] {
            #expect(SceneContent(gate).serverID == nil, "\(gate)")
        }
    }

    // MARK: Stats service

    @Test func theSignedInShellGetsTheActiveAccountsStatsService() async throws {
        let environment = try makeEnvironment()
        let accounts = try #require(environment.accounts)
        let (a, b, hosts) = try await twoServers(environment, recorder: Recorder())
        defer { cleanUp(hosts) }
        let client = try #require(accounts.client)
        #expect(RootView.statsService(accounts, for: b) as? APIClient === client)
        // The outgoing shell of a switch, still up for A after accounts moved to B, gets none.
        #expect(RootView.statsService(accounts, for: a) == nil)
        #expect(RootView.statsService(nil, for: b) == nil)

        let switched = try await #require(
            AccountActions(lifecycle: environment.lifecycle).switchAccount(to: a.connectionID)
        ).value
        #expect(switched.succeeded)
        let switchedClient = try #require(accounts.client)
        #expect(RootView.statsService(accounts, for: a) as? APIClient === switchedClient)
        #expect(RootView.statsService(accounts, for: b) == nil)

        await environment.lifecycle.signOut()
        #expect(RootView.statsService(accounts, for: a) == nil)
    }

    // MARK: History source

    private func historyEvent(_ key: MediaKey, title: String) -> PlaybackHistoryEventDTO {
        PlaybackHistoryEventDTO(
            serverConnectionID: key.serverConnectionID, mediaKey: key, mediaDisplayTitle: title, name: .play,
            type: .playback, currentTime: 60, timestamp: .now)
    }

    /// The first snapshot `source` sends for `key`.
    private func firstSnapshot(
        _ source: PlaybackHistoryModel.EventSource, for key: MediaKey
    ) async throws -> [PlaybackHistoryEventDTO] {
        for await snapshot in try await source(key) { return snapshot }
        Issue.record("The history source ended without a snapshot")
        return []
    }

    @Test func theShownShellReadsOnlyItsConnectionsHistory() async throws {
        let store = PlaybackHistoryStore(modelContainer: try DataStack(location: .inMemory).container)
        let (a, b) = (UUID(), UUID())
        // The same item, played on two accounts' connections.
        let mine = MediaKey(serverConnectionID: a, libraryItemId: "li_1")
        let theirs = MediaKey(serverConnectionID: b, libraryItemId: "li_1")
        try await store.record(historyEvent(mine, title: "Mine"))
        try await store.record(historyEvent(theirs, title: "Theirs"))

        let source = try #require(RootView.playbackHistorySource(store, serverID: a))
        #expect(try await firstSnapshot(source, for: mine).map(\.mediaDisplayTitle) == ["Mine"])
        // Control: the other account's events are in the store, but A's shell never reads them.
        #expect(try await store.events(for: theirs).map(\.mediaDisplayTitle) == ["Theirs"])
        #expect(try await firstSnapshot(source, for: theirs).isEmpty)
        // B's shell reads its own.
        let other = try #require(RootView.playbackHistorySource(store, serverID: b))
        #expect(try await firstSnapshot(other, for: theirs).map(\.mediaDisplayTitle) == ["Theirs"])
        // No shown shell, or no store: no source, and the screen shows no history.
        #expect(RootView.playbackHistorySource(store, serverID: nil) == nil)
        #expect(RootView.playbackHistorySource(nil, serverID: a) == nil)
    }

    // MARK: Handoff

    @Test func handoffNamesOnlyTheShownShellsActiveAccount() async throws {
        let environment = try makeEnvironment()
        let accounts = try #require(environment.accounts)
        let (a, b, hosts) = try await twoServers(environment, recorder: Recorder())
        defer { cleanUp(hosts) }
        let active = try #require(accounts.activeConnection)
        let account = try #require(HandoffAccount(connection: active))
        #expect(HandoffPublishing.account(active: active, shown: .shell(b, opensLinks: true)) == account)
        // The outgoing shell of a switch, still up for A after accounts moved to B, publishes nothing.
        #expect(HandoffPublishing.account(active: active, shown: .shell(a, opensLinks: false)) == nil)
        #expect(HandoffPublishing.account(active: active, shown: .shell(a, opensLinks: true)) == nil)
        // Same connection, another user.
        let otherUser = SessionIdentity(connectionID: b.connectionID, userID: "usr_someone_else")
        #expect(HandoffPublishing.account(active: active, shown: .shell(otherUser, opensLinks: true)) == nil)
        #expect(HandoffPublishing.account(active: nil, shown: .shell(b, opensLinks: true)) == nil)
        for shown: SceneContent in [.loading, .signingOut, .connect, .storeUnavailable] {
            #expect(HandoffPublishing.account(active: active, shown: shown) == nil, "\(shown)")
        }
    }

    @Test func handoffPublishesOnlyTheSelectedTabsTopScreen() {
        let router = Router()
        let shown = { (itemID: String, episodeID: String?, owner: AppTab?) in
            HandoffPublishing.isFrontmost(itemID: itemID, episodeID: episodeID, in: router, owner: owner)
        }
        router[path: .home] = [.item(id: "li_1")]
        #expect(shown("li_1", nil, .home))
        #expect(!shown("li_2", nil, .home))
        // The same item kept appeared in a hidden tab (macOS), or that tab selected away from.
        #expect(!shown("li_1", nil, .series))
        router.selectedTab = .series
        #expect(!shown("li_1", nil, .home))
        // Covered by a screen pushed on top of it.
        router.selectedTab = .home
        router[path: .home].append(.episode(itemID: "li_1", episodeID: "ep_1"))
        #expect(!shown("li_1", nil, .home))
        #expect(shown("li_1", "ep_1", .home))
        #expect(!shown("li_1", "ep_2", .home))
        // Under the full player's cover (iOS), which publishes the playing item instead.
        router.isFullPlayerPresented = true
        #expect(!shown("li_1", "ep_1", .home))
        router.isFullPlayerPresented = false
        #expect(shown("li_1", "ep_1", .home))
        // Previews have no router.
        #expect(HandoffPublishing.isFrontmost(itemID: "li_1", episodeID: nil, in: nil, owner: nil))
    }

    // MARK: Account session adapter

    @Test func adapterReportsRestoringUntilTheServerAnswers() async throws {
        let environment = try makeEnvironment()
        let host = Self.host("hold-")
        // Released here too, so a failed expectation can't leave the restore waiting.
        defer {
            ConnectTestProtocol.release(host)
            cleanUp([host])
        }
        let identity = try await signIn(try #require(environment.accounts), to: host)
        let restored = try relaunchedAccounts(environment)
        let adapter = AccountSessionAdapter(accounts: restored)
        #expect(adapter.phase == .signedOut)

        let restore = Task { await restored.restoreSession() }
        for await phase in Observations({ @MainActor in adapter.phase }) where phase == .restoring { break }
        // The server hasn't answered `/api/authorize` yet, so it can't have moved on.
        #expect(adapter.phase == .restoring)

        ConnectTestProtocol.release(host)
        await restore.value
        #expect(adapter.phase == .active(identity, isOffline: false))
    }

    @Test func adapterReportsAnUnreachableServerAsOffline() async throws {
        let environment = try makeEnvironment()
        let host = Self.host("offline-")
        defer { cleanUp([host]) }
        let identity = try await signIn(try #require(environment.accounts), to: host)
        let restored = try relaunchedAccounts(environment)
        let adapter = AccountSessionAdapter(accounts: restored)

        await restored.restoreSession()

        #expect(adapter.phase == .active(identity, isOffline: true))
        #expect(adapter.client != nil && adapter.client === restored.client)
    }

    @Test func adapterResolvesAHandoffAccountToItsConnection() async throws {
        let environment = try makeEnvironment()
        let accounts = try #require(environment.accounts)
        let host = Self.host("handoff-")
        defer { cleanUp([host]) }
        let identity = try await signIn(accounts, to: host)
        let adapter = AccountSessionAdapter(accounts: accounts)
        let active = try #require(accounts.activeConnection)

        let account = try #require(HandoffAccount(connection: active))
        #expect(await adapter.connectionID(for: account) == identity.connectionID)
        let stranger = try #require(HandoffAccount(serverAddress: active.address, userID: "usr_someone_else"))
        #expect(await adapter.connectionID(for: stranger) == nil)
    }

    /// A continued activity opens on the connection signed in to its account; one whose account
    /// isn't signed in here opens nothing, rather than opening on the active account.
    @Test func aContinuedActivityOpensOnlyOnItsAccount() async throws {
        let environment = try makeEnvironment()
        let lifecycle = environment.lifecycle
        let accounts = try #require(environment.accounts)
        let recorder = Recorder()
        lifecycle.register(recorder, stage: .connect)
        await lifecycle.start()
        let host = Self.host("handoff-")
        defer { cleanUp([host]) }
        let identity = try await signIn(accounts, to: host)
        await waitFor(.ready(identity, isOffline: false), in: lifecycle)
        let active = try #require(accounts.activeConnection)
        func activity(_ userID: String) throws -> HandoffActivity {
            let account = try #require(HandoffAccount(serverAddress: active.address, userID: userID))
            var userInfo: [AnyHashable: Any] = ["item": "li_1"]
            userInfo.merge(account.userInfo) { $1 }
            return try #require(HandoffActivity(userInfo: userInfo))
        }

        let stranger = try activity("usr_someone_else")
        #expect(await recorder.receive(stranger, lifecycle) == stranger.account)
        #expect(recorder.waitingLink(lifecycle) == nil)

        #expect(await recorder.receive(try activity(identity.userID), lifecycle) == nil)
        #expect(
            recorder.waitingLink(lifecycle)
                == DeepLink(.item(id: "li_1", episodeID: nil), serverID: identity.connectionID.uuidString))
    }

    /// A link received while a Handoff activity resolves is newer, so the activity's link is
    /// dropped; one resolved with nothing newer waits as usual.
    @Test(arguments: [false, true])
    func aHandoffLinkDoesNotReplaceANewerLink(newerArrived: Bool) {
        let identity = SessionIdentity(connectionID: UUID(), userID: "a")
        let gate = AuthGate.ready(identity, isOffline: false)
        let handoff = DeepLink(.item(id: "li_1", episodeID: nil), serverID: identity.connectionID.uuidString)
        let newer = DeepLink(.downloads, serverID: nil)
        var links = SceneLinks()

        let arrival = links.reserveArrival()
        if newerArrived { links.receive(newer, gate: gate, epoch: 1) }
        let missing = links.receive(.open(handoff), gate: gate, epoch: 1, arrival: arrival, currentEpoch: 1)

        #expect(missing == nil)
        #expect(links.link(atEpoch: 1) == (newerArrived ? newer : handoff))
    }

    /// An activity that a newer link or activity replaced while it resolved doesn't say its
    /// account is missing either, over the newer one's navigation.
    @Test(arguments: [false, true])
    func aReplacedHandoffReportsNoMissingAccount(newerIsHandoff: Bool) throws {
        let identity = SessionIdentity(connectionID: UUID(), userID: "a")
        let gate = AuthGate.ready(identity, isOffline: false)
        let stranger = try #require(HandoffAccount(serverAddress: "https://abs.example.com", userID: "usr_2"))
        let newer = DeepLink(.downloads, serverID: nil)
        var links = SceneLinks()

        let arrival = links.reserveArrival()
        if newerIsHandoff { _ = links.reserveArrival() } else { links.receive(newer, gate: gate, epoch: 1) }
        let missing = links.receive(
            .accountNotSignedIn(stranger), gate: gate, epoch: 1, arrival: arrival, currentEpoch: 1)

        #expect(missing == nil)
        #expect(links.link(atEpoch: 1) == (newerIsHandoff ? nil : newer))
    }

    /// An activity whose lookup returns after the session changed is stale: a confirmed switch
    /// doesn't take its link to the next account, and a missing account isn't reported.
    @Test func aHandoffResolvedAfterTheSessionChangedDoesNothing() throws {
        let identity = SessionIdentity(connectionID: UUID(), userID: "a")
        let gate = AuthGate.ready(identity, isOffline: false)
        let handoff = DeepLink(.item(id: "li_1", episodeID: nil), serverID: identity.connectionID.uuidString)
        let confirmed = DeepLink(.downloads, serverID: UUID().uuidString)
        let stranger = try #require(HandoffAccount(serverAddress: "https://abs.example.com", userID: "usr_2"))
        var links = SceneLinks()

        let opening = links.reserveArrival()
        let began = links.beginSwitch(with: confirmed, epoch: 1)
        // The switch's gate moved the epoch on before the lookup returned.
        let missing = links.receive(.open(handoff), gate: gate, epoch: 1, arrival: opening, currentEpoch: 2)
        links.finishSwitch(.switched(epoch: 2), gate: .ready(identity, isOffline: false), epoch: 2)
        #expect(began && missing == nil)
        #expect(links.link(atEpoch: 2) == confirmed)

        let reporting = links.reserveArrival()
        #expect(
            links.receive(.accountNotSignedIn(stranger), gate: gate, epoch: 2, arrival: reporting, currentEpoch: 3)
                == nil)
    }

    /// An activity is the newest link when it arrives, whatever it resolves to: the waiting link,
    /// a confirmed switch's link, and the switch the dialog or router asks about go at once, so
    /// none of them opens or switches once its account turns out not to be signed in here.
    @Test(arguments: [false, true])
    func aHandoffReplacesOlderLinksWhenItArrives(duringSwitch: Bool) throws {
        let identity = SessionIdentity(connectionID: UUID(), userID: "a")
        let gate = AuthGate.ready(identity, isOffline: false)
        let other = ServerConnectionDTO(
            id: UUID(), address: "https://books.example.org", userId: "usr_1", username: "reader",
            authMethod: .local, createdAt: Date(timeIntervalSinceReferenceDate: 0))
        let older = DeepLink(.downloads, serverID: other.id.uuidString)
        let stranger = try #require(HandoffAccount(serverAddress: "https://abs.example.com", userID: "usr_2"))
        let router = Router(identity: identity)
        var links = SceneLinks()
        var prompt = ServerSwitchPrompt()
        if duringSwitch {
            _ = links.beginSwitch(with: older, epoch: 1)
        } else {
            links.receive(older, gate: gate, epoch: 1)
        }
        router.open(older)
        prompt.present(older, for: other)
        let request = try #require(prompt.shown)

        let arrival = links.reserveArrival()
        // What the host does when the root's `handoffArrivals` changes.
        prompt.supersede(in: router)
        let missing = links.receive(
            .accountNotSignedIn(stranger), gate: gate, epoch: 1, arrival: arrival, currentEpoch: 1)
        if duringSwitch { links.finishSwitch(.switched(epoch: 2), gate: gate, epoch: 2) }

        #expect(missing == stranger)
        #expect(links.handoffArrivals == 1)
        #expect(links.link(atEpoch: duringSwitch ? 2 : 1) == nil)
        #expect(router.pendingServerSwitch == nil && prompt.shown == nil)
        let taken = prompt.take(request)
        #expect(!taken)
    }

    /// On a cold launch the activity can arrive before the saved accounts have loaded: it
    /// resolves once they have, and opens on its account.
    @Test func aHandoffAtLaunchWaitsForTheSavedAccounts() async throws {
        let environment = try makeEnvironment()
        let accounts = try #require(environment.accounts)
        let host = Self.host("handoff-")
        defer { cleanUp([host]) }
        let identity = try await signIn(accounts, to: host)
        let connection = try #require(accounts.activeConnection)
        let account = try #require(HandoffAccount(connection: connection))
        var userInfo: [AnyHashable: Any] = ["item": "li_1"]
        userInfo.merge(account.userInfo) { $1 }
        let activity = try #require(HandoffActivity(userInfo: userInfo))
        let relaunched = try relaunchedAccounts(environment)
        let lifecycle = SessionLifecycle(source: AccountSessionAdapter(accounts: relaunched))
        let recorder = Recorder()
        #expect(relaunched.connections.isEmpty)

        // The scene's task starts the lifecycle; the activity comes before its restore ran.
        let launch = Task { await lifecycle.start() }
        #expect(await recorder.receive(activity, lifecycle) == nil)
        await launch.value

        #expect(lifecycle.gate == .ready(identity, isOffline: false))
        #expect(
            recorder.waitingLink(lifecycle)
                == DeepLink(.item(id: "li_1", episodeID: nil), serverID: identity.connectionID.uuidString))
    }

    // MARK: Account tab and server list

    @Test func signingOutEndsTheSessionThroughTheLifecycle() async throws {
        let environment = try makeEnvironment()
        let accounts = try #require(environment.accounts)
        let recorder = Recorder()
        environment.lifecycle.register(recorder, stage: .connect)
        await environment.lifecycle.start()
        let host = Self.host()
        defer { cleanUp([host]) }
        let identity = try await signIn(accounts, to: host)
        await waitFor(.ready(identity, isOffline: false), in: environment.lifecycle)
        #expect(recorder.events == [.start(identity)])

        let lifecycle = environment.lifecycle
        try await #require(
            AccountActions(lifecycle: lifecycle).signOut { recorder.opened.append(($0, lifecycle.gate)) }
        )
        .value

        #expect(environment.lifecycle.gate == .connect)
        #expect(recorder.events == [.start(identity), .flush, .end(.signOut)])
        #expect(accounts.state == .signedOut)
        // A password session has no end-session page to open.
        #expect(recorder.opened.isEmpty)
    }

    @Test func signingOutOfOpenIDOpensTheEndSessionPageOnceSignedOut() async throws {
        let environment = try makeEnvironment()
        let lifecycle = environment.lifecycle
        let recorder = Recorder()
        await lifecycle.start()
        let host = Self.host("oidc-")
        defer { cleanUp([host]) }
        let identity = try await signIn(try #require(environment.accounts), to: host, openID: true)
        await waitFor(.ready(identity, isOffline: false), in: lifecycle)

        try await #require(
            AccountActions(lifecycle: lifecycle).signOut { recorder.opened.append(($0, lifecycle.gate)) }
        )
        .value

        #expect(recorder.opened.map(\.url) == [ConnectTestProtocol.endSessionURL])
        #expect(recorder.opened.map(\.gate) == [.connect])
    }

    /// A sign-in begun after the sign-out keeps its end-session page closed.
    @Test func aSignInAfterSigningOutKeepsTheEndSessionPageClosed() async throws {
        let environment = try makeEnvironment()
        let lifecycle = environment.lifecycle
        let accounts = try #require(environment.accounts)
        await lifecycle.start()
        let host = Self.host("oidc-")
        defer { cleanUp([host]) }
        let identity = try await signIn(accounts, to: host, openID: true)
        await waitFor(.ready(identity, isOffline: false), in: lifecycle)
        let endSession = try #require(await lifecycle.signOut())
        let actions = AccountActions(lifecycle: lifecycle, accounts: accounts)
        var opened: [URL] = []
        actions.open(endSession) { opened.append($0) }

        let model = connectModel(accounts)
        model.addServer()
        model.address = "https://\(host)"
        await model.submitAddress()
        let signingIn = await heldOpenID(model)
        actions.open(endSession) { opened.append($0) }
        model.cancel()
        await signingIn.value
        #expect(opened == [endSession])
    }

    /// While a switch runs, nothing in the old shell, in any window, may start another change.
    @Test func accountChangesAreRefusedWhileSwitching() async throws {
        let environment = try makeEnvironment()
        let lifecycle = environment.lifecycle
        let recorder = Recorder()
        let held = Self.host("hold-")
        let (a, b, hosts) = try await twoServers(environment, recorder: recorder, hostA: held)
        let added = Self.host()
        defer {
            ConnectTestProtocol.release(held)
            cleanUp(hosts + [added])
        }
        let accounts = try #require(environment.accounts)
        let confirmation = ServerSwitchConfirmation(lifecycle: lifecycle, accounts: accounts)
        let router = Router(identity: b)
        let link = DeepLink(.downloads, serverID: a.connectionID.uuidString)
        router.open(link)
        var prompt = ServerSwitchPrompt()
        let request = try await present(router, confirmation, in: &prompt)
        // The add-server sheet, open in another window, has its server checked.
        let sheet = connectModel(accounts, lifecycle: lifecycle)
        sheet.startAddingServer()
        sheet.address = "https://\(added)"
        await sheet.submitAddress()
        sheet.username = "reader"
        // A's authorization is held, so the switch stays in progress.
        let switching = Task { try await lifecycle.switchAccount(to: a.connectionID) }
        await waitFor(.switching(from: b), in: lifecycle)
        let actions = AccountActions(lifecycle: lifecycle)

        #expect(actions.signOut { recorder.opened.append(($0, lifecycle.gate)) } == nil)
        #expect(actions.switchAccount(to: b.connectionID) == nil)
        #expect(confirmation.confirm(request, prompt: &prompt, reopen: recorder.reopener(lifecycle)) == nil)
        #expect(prompt.shown != nil)
        await sheet.signIn()
        #expect(sheet.phase == .login)
        #expect(accounts.connections.count == 2)

        ConnectTestProtocol.release(held)
        try await switching.value
        #expect(lifecycle.gate == .ready(a, isOffline: false))
        #expect(recorder.events.suffix(3) == [.flush, .end(.switch), .start(a)])
        #expect(recorder.opened.isEmpty && !recorder.links.isSwitching)
    }

    @Test func choosingAnotherServerSwitchesThroughTheLifecycle() async throws {
        let environment = try makeEnvironment()
        let recorder = Recorder()
        let (a, b, hosts) = try await twoServers(environment, recorder: recorder)
        defer { cleanUp(hosts) }
        #expect(recorder.events.last == .start(b))
        let before = recorder.events.count

        let switched = try await #require(
            AccountActions(lifecycle: environment.lifecycle).switchAccount(to: a.connectionID)
        ).value

        #expect(switched.succeeded)
        #expect(environment.lifecycle.gate == .ready(a, isOffline: false))
        #expect(Array(recorder.events.dropFirst(before)) == [.flush, .end(.switch), .start(a)])
    }

    /// A switch can throw on a locked Keychain (``AccountManager/hasSession(_:)`` lets it run).
    @Test func aSwitchThatCantReadTheKeychainSaysSo() throws {
        let locked = KeychainError(status: errSecInteractionNotAllowed)
        let accounts = try #require(try makeEnvironment().accounts)
        defer { cleanUp([]) }

        #expect(SwitchFailure(locked) == .keychainUnavailable)
        #expect(SwitchFailure(AccountError.keychain(locked)) == .keychainUnavailable)
        #expect(SwitchFailure(KeychainError(status: errSecItemNotFound)) == .other)
        #expect(SwitchFailure(AccountError.notSignedIn) == .other)
        #expect(SwitchFailure.keychainUnavailable.message == ConnectFailure.keychainUnavailable.message)
        #expect(SwitchFailure.other.message == L10n.string("MessageSwitchServerFailed"))
        // The root's, when the session expired first, so the switch's shell is gone.
        #expect(accounts.signedOutSwitchMessage(after: locked) == ConnectFailure.keychainUnavailable.message)
        #expect(
            accounts.signedOutSwitchMessage(after: AccountError.notSignedIn)
                == L10n.string("MessageSwitchServerSignedOut"))
    }

    /// Two windows can both take the ready gate; changes after the first, chosen from the account
    /// it left, do nothing at their turn in the queue, so running them in order is equivalent.
    @Test func changesChosenTogetherRunOnlyTheFirst() async throws {
        let environment = try makeEnvironment()
        let lifecycle = environment.lifecycle
        let recorder = Recorder()
        let (a, b, hosts) = try await twoServers(environment, recorder: recorder)
        defer { cleanUp(hosts) }
        let before = recorder.events.count
        let actions = AccountActions(lifecycle: lifecycle)
        // What every window read from the gate when the user chose.
        let chosenFrom = try #require(lifecycle.readySession)

        #expect(await actions.switchAccount(to: a.connectionID, from: chosenFrom).succeeded)
        await actions.signOut(from: chosenFrom) { recorder.opened.append(($0, lifecycle.gate)) }
        #expect(await !actions.switchAccount(to: b.connectionID, from: chosenFrom).succeeded)

        #expect(lifecycle.gate == .ready(a, isOffline: false))
        #expect(Array(recorder.events.dropFirst(before)) == [.flush, .end(.switch), .start(a)])
        #expect(environment.accounts?.state.user != nil)
        #expect(recorder.opened.isEmpty)
    }

    /// A server can reject the saved session or its version on a switch, signing out silently.
    @Test func aSwitchThatEndsSignedOutFailsAndTheRootSaysSo() async throws {
        let environment = try makeEnvironment()
        let lifecycle = environment.lifecycle
        let recorder = Recorder()
        let (a, b, hosts) = try await twoServers(environment, recorder: recorder, hostA: Self.host("old-"))
        defer { cleanUp(hosts) }
        let accounts = try #require(environment.accounts)
        let confirmation = ServerSwitchConfirmation(lifecycle: lifecycle, accounts: accounts)
        let router = Router(identity: b)
        let link = DeepLink(.downloads, serverID: a.connectionID.uuidString)
        router.open(link)
        var prompt = ServerSwitchPrompt()
        let request = try await present(router, confirmation, in: &prompt)
        // Signing in again can't fix this, so the root says so rather than "signed out".
        #expect(accounts.signedOutSwitchMessage() == L10n.string("MessageSwitchServerSignedOut"))

        let task = try #require(confirmation.confirm(request, prompt: &prompt, reopen: recorder.reopener(lifecycle)))

        #expect(await !task.value.succeeded)
        #expect(lifecycle.gate == .connect)
        #expect(recorder.events.suffix(2) == [.flush, .end(.switch)])
        #expect(recorder.waitingLink(lifecycle) == nil && !recorder.links.isSwitching)
        // The old shell is gone; the root shows the message for this count.
        #expect(lifecycle.signedOutSwitches == 1)
        #expect(accounts.signedOutSwitchMessage() == ConnectFailure.unsupportedVersion("1.0.0").message)
        #expect(accounts.signedOutSwitchMessage() != L10n.string("MessageSwitchServerSignedOut"))
    }

    /// Adding a server is an account change; the account signed in before keeps its session.
    @Test func addingAServerWhileSignedInKeepsTheOtherAccount() async throws {
        let environment = try makeEnvironment()
        let lifecycle = environment.lifecycle
        let accounts = try #require(environment.accounts)
        let recorder = Recorder()
        lifecycle.register(recorder, stage: .connect)
        await lifecycle.start()
        let hosts = [Self.host(), Self.host()]
        defer { cleanUp(hosts) }
        let a = try await signIn(accounts, to: hosts[0])
        await waitFor(.ready(a, isOffline: false), in: lifecycle)

        let b = try await signIn(accounts, to: hosts[1], lifecycle: lifecycle)

        #expect(lifecycle.gate == .ready(b, isOffline: false))
        #expect(recorder.events == [.start(a), .flush, .end(.switch), .start(b)])
        #expect(accounts.connections.first { $0.id == a.connectionID }?.signedOutAt == nil)
        #expect(
            try await #require(AccountActions(lifecycle: lifecycle).switchAccount(to: a.connectionID)).value.succeeded)
        #expect(lifecycle.gate == .ready(a, isOffline: false))
    }

    /// In the sheet, the active server and a signed-out one (login step) end nothing.
    @Test func resumingTheActiveOrASignedOutServerInTheSheetKeepsTheSession() async throws {
        let environment = try makeEnvironment()
        let lifecycle = environment.lifecycle
        let accounts = try #require(environment.accounts)
        let recorder = Recorder()
        lifecycle.register(recorder, stage: .connect)
        await lifecycle.start()
        let hosts = [Self.host(), Self.host()]
        defer { cleanUp(hosts) }
        let a = try await signIn(accounts, to: hosts[0])
        await waitFor(.ready(a, isOffline: false), in: lifecycle)
        await lifecycle.signOut()
        let b = try await signIn(accounts, to: hosts[1])
        await waitFor(.ready(b, isOffline: false), in: lifecycle)
        let before = recorder.events.count
        let active = try #require(accounts.connections.first { $0.id == b.connectionID })
        let signedOut = try #require(accounts.connections.first { $0.id == a.connectionID })

        let resuming = connectModel(accounts, lifecycle: lifecycle)
        await resuming.select(active)
        #expect(resuming.phase == .done)
        let signingIn = connectModel(accounts, lifecycle: lifecycle)
        await signingIn.select(signedOut)
        #expect(signingIn.phase == .login)

        #expect(recorder.events.count == before)
        #expect(lifecycle.gate == .ready(b, isOffline: false))
    }

    /// The server checks the password before the account change, so a wrong one ends nothing.
    @Test func aWrongPasswordInTheSheetKeepsTheSession() async throws {
        let environment = try makeEnvironment()
        let lifecycle = environment.lifecycle
        let accounts = try #require(environment.accounts)
        let recorder = Recorder()
        lifecycle.register(recorder, stage: .connect)
        await lifecycle.start()
        let hosts = [Self.host(), Self.host("bad-")]
        defer { cleanUp(hosts) }
        let a = try await signIn(accounts, to: hosts[0])
        await waitFor(.ready(a, isOffline: false), in: lifecycle)
        let before = recorder.events.count

        let model = connectModel(accounts, lifecycle: lifecycle)
        model.startAddingServer()
        model.address = "https://\(hosts[1])"
        await model.submitAddress()
        model.username = "reader"
        await model.signIn()

        #expect(model.phase == .login && model.failure != nil)
        #expect(recorder.events.count == before)
        #expect(lifecycle.gate == .ready(a, isOffline: false))
        #expect(accounts.activeConnection?.id == a.connectionID && accounts.connections.count == 1)
        #expect(!model.isStale)
        await model.signIn()
        #expect(model.phase == .login && model.failure != nil)
        #expect(recorder.events.count == before)
    }

    /// Cancelling the sheet's OpenID sign-in, before the server accepted it, keeps the sheet open
    /// and ends nothing.
    @Test func cancellingTheSheetsSignInKeepsItOpen() async throws {
        let environment = try makeEnvironment()
        let lifecycle = environment.lifecycle
        let accounts = try #require(environment.accounts)
        let recorder = Recorder()
        lifecycle.register(recorder, stage: .connect)
        await lifecycle.start()
        let hosts = [Self.host(), Self.host()]
        defer { cleanUp(hosts) }
        let a = try await signIn(accounts, to: hosts[0])
        await waitFor(.ready(a, isOffline: false), in: lifecycle)
        let before = recorder.events.count
        let model = connectModel(accounts, lifecycle: lifecycle)
        model.startAddingServer()
        model.address = "https://\(hosts[1])"
        await model.submitAddress()
        let signingIn = await heldOpenID(model)
        // The browser is open, outside the account change.
        #expect(lifecycle.gate == .ready(a, isOffline: false))

        model.cancel()
        #expect(model.phase == .login && !model.isStale)
        await signingIn.value
        #expect(recorder.events.count == before)
        #expect(lifecycle.gate == .ready(a, isOffline: false) && !model.isStale)
        #expect(accounts.activeConnection?.id == a.connectionID && accounts.connections.count == 1)
    }

    /// Another window's failed switch restarts B; the sheet opened before it closes.
    @Test func aSheetWhoseSessionRestartedCloses() async throws {
        let environment = try makeEnvironment()
        let (_, b, hosts) = try await twoServers(environment, recorder: Recorder())
        defer { cleanUp(hosts) }
        let sheet = connectModel(try #require(environment.accounts), lifecycle: environment.lifecycle)
        #expect(!sheet.isStale)
        await #expect(throws: (any Error).self) { try await environment.lifecycle.switchAccount(to: UUID()) }
        #expect(environment.lifecycle.gate == .ready(b, isOffline: false) && sheet.isStale)
    }

    /// A Log Out confirmation opened from B, confirmed after another window's failed switch
    /// restarted B, doesn't sign out the new session (the Account page names its origin).
    @Test func aLogoutConfirmedAfterARestartDoesNothing() async throws {
        let environment = try makeEnvironment()
        let lifecycle = environment.lifecycle
        let recorder = Recorder()
        let (_, b, hosts) = try await twoServers(environment, recorder: recorder)
        defer { cleanUp(hosts) }
        let actions = AccountActions(lifecycle: lifecycle)
        let confirmedFrom = try #require(lifecycle.readySession)
        await #expect(throws: (any Error).self) { try await lifecycle.switchAccount(to: UUID()) }
        #expect(lifecycle.gate == .ready(b, isOffline: false) && lifecycle.readySession != confirmedFrom)
        let before = recorder.events.count

        await actions.signOut(from: confirmedFrom) { recorder.opened.append(($0, lifecycle.gate)) }

        #expect(lifecycle.gate == .ready(b, isOffline: false))
        #expect(recorder.events.count == before && recorder.opened.isEmpty)
        #expect(environment.accounts?.state.user != nil)
    }

    /// A sheet opened from B and submitted after another window switched to A does nothing.
    @Test func aSheetOpenedBeforeASwitchDoesNotChangeAccounts() async throws {
        let environment = try makeEnvironment()
        let lifecycle = environment.lifecycle
        let recorder = Recorder()
        let (a, _, hosts) = try await twoServers(environment, recorder: recorder)
        let added = Self.host()
        defer { cleanUp(hosts + [added]) }
        let accounts = try #require(environment.accounts)
        let sheet = connectModel(accounts, lifecycle: lifecycle)
        sheet.startAddingServer()
        sheet.address = "https://\(added)"
        await sheet.submitAddress()
        sheet.username = "reader"
        try await lifecycle.switchAccount(to: a.connectionID)
        let before = recorder.events.count

        await sheet.signIn()
        #expect(sheet.phase == .login && accounts.connections.count == 2)
        #expect(recorder.events.count == before && lifecycle.gate == .ready(a, isOffline: false))
    }

    @Test func removingAnotherServerInTheSheetKeepsTheSession() async throws {
        let environment = try makeEnvironment()
        let lifecycle = environment.lifecycle
        let recorder = Recorder()
        let (a, b, hosts) = try await twoServers(environment, recorder: recorder)
        defer { cleanUp(hosts) }
        let accounts = try #require(environment.accounts)
        let before = recorder.events.count

        await connectModel(accounts, lifecycle: lifecycle)
            .remove(try #require(accounts.connections.first { $0.id == a.connectionID }))

        #expect(!accounts.connections.contains { $0.id == a.connectionID })
        #expect(recorder.events.count == before)
        #expect(lifecycle.gate == .ready(b, isOffline: false))
    }

    // MARK: Removing a saved server from the list

    @Test func removingAnotherServerFromTheListKeepsTheSession() async throws {
        let environment = try makeEnvironment()
        let lifecycle = environment.lifecycle
        let recorder = Recorder()
        let (a, b, hosts) = try await twoServers(environment, recorder: recorder)
        defer { cleanUp(hosts) }
        let accounts = try #require(environment.accounts)
        #expect(await accounts.hasSession(a.connectionID))
        let before = recorder.events.count

        let removed = try await #require(
            AccountActions(lifecycle: lifecycle, accounts: accounts).removeServer(a.connectionID)
        ).value

        #expect(removed)
        #expect(accounts.connections.map(\.id) == [b.connectionID])
        #expect(await !accounts.hasSession(a.connectionID))
        #expect(await accounts.hasSession(b.connectionID))
        #expect(recorder.events.count == before)
        #expect(lifecycle.gate == .ready(b, isOffline: false))
    }

    @Test func theRunningServerHasNoRemoval() async throws {
        let environment = try makeEnvironment()
        let lifecycle = environment.lifecycle
        let (a, b, hosts) = try await twoServers(environment, recorder: Recorder())
        defer { cleanUp(hosts) }
        let accounts = try #require(environment.accounts)
        let actions = AccountActions(lifecycle: lifecycle, accounts: accounts)

        #expect(actions.canRemove(a.connectionID))
        #expect(!actions.canRemove(b.connectionID))
        #expect(actions.removeServer(b.connectionID) == nil)
        // Without the saved accounts there's nothing to check the row against.
        #expect(!AccountActions(lifecycle: lifecycle).canRemove(a.connectionID))
        #expect(accounts.connections.count == 2)
        #expect(lifecycle.gate == .ready(b, isOffline: false))
    }

    /// The Edit control follows the list's structure, not a switch or removal in flight, so it
    /// can't vanish mid-edit; once nothing is removable, edit mode ends.
    @Test func editIsOfferedWhileAnotherServerIsSaved() {
        let (active, other) = (UUID(), UUID())
        #expect(AccountActions.offersRemoval(among: [active, other], activeID: active))
        #expect(AccountActions.offersRemoval(among: [other, active], activeID: active))
        // Removing the last other server leaves nothing to edit.
        #expect(!AccountActions.offersRemoval(among: [active], activeID: active))
        #expect(!AccountActions.offersRemoval(among: [], activeID: active))
    }

    @Test func removalIsRefusedWhileSwitching() async throws {
        let environment = try makeEnvironment()
        let lifecycle = environment.lifecycle
        let held = Self.host("hold-")
        let (a, b, hosts) = try await twoServers(environment, recorder: Recorder(), hostA: held)
        defer {
            ConnectTestProtocol.release(held)
            cleanUp(hosts)
        }
        let accounts = try #require(environment.accounts)
        let actions = AccountActions(lifecycle: lifecycle, accounts: accounts)
        // Another window's switch to A, held at A's server.
        let switching = Task { try await lifecycle.switchAccount(to: a.connectionID) }
        await waitFor(.switching(from: b), in: lifecycle)

        #expect(!actions.canRemove(a.connectionID) && !actions.canRemove(b.connectionID))
        #expect(actions.removeServer(a.connectionID) == nil)
        #expect(actions.removeServer(b.connectionID) == nil)

        ConnectTestProtocol.release(held)
        try await switching.value
        #expect(lifecycle.gate == .ready(a, isOffline: false))
        #expect(accounts.connections.count == 2)
        // Ready again, on A: now B can go.
        #expect(actions.canRemove(b.connectionID) && !actions.canRemove(a.connectionID))
    }

    /// Another window's switch to A is queued before the removal, while the session is still
    /// ready, so the removal passes ``AccountActions/canRemove(_:)`` but is refused at its turn.
    @Test func aRemovalQueuedBehindASwitchToItsServerFails() async throws {
        let environment = try makeEnvironment()
        let lifecycle = environment.lifecycle
        let held = Self.host("hold-")
        let (a, b, hosts) = try await twoServers(environment, recorder: Recorder(), hostA: held)
        defer {
            ConnectTestProtocol.release(held)
            cleanUp(hosts)
        }
        let accounts = try #require(environment.accounts)
        let actions = AccountActions(lifecycle: lifecycle, accounts: accounts)
        let switching = Task { try await lifecycle.switchAccount(to: a.connectionID) }
        // The switch's task runs first, so the removal queues behind it.
        let removal = try #require(actions.removeServer(a.connectionID))
        await waitFor(.switching(from: b), in: lifecycle)

        ConnectTestProtocol.release(held)
        try await switching.value
        let removed = await removal.value

        #expect(!removed)
        #expect(lifecycle.gate == .ready(a, isOffline: false))
        #expect(accounts.connections.count == 2)
        #expect(await accounts.hasSession(a.connectionID))
    }

    /// An expiry deletes the session but not `signedOutAt`: no switch, so nothing ends.
    @Test func aServerWhoseSessionWasDeletedIsntSwitchedTo() async throws {
        let environment = try makeEnvironment()
        let (a, b, hosts) = try await twoServers(environment, recorder: Recorder())
        defer { cleanUp(hosts) }
        // A relaunch after A's session was deleted.
        keychain.deleteItems(of: a.connectionID)
        let accounts = try relaunchedAccounts(environment)
        let lifecycle = SessionLifecycle(source: AccountSessionAdapter(accounts: accounts))
        let recorder = Recorder()
        lifecycle.register(recorder, stage: .connect)
        await lifecycle.start()
        await waitFor(.ready(b, isOffline: false), in: lifecycle)
        #expect(accounts.connections.first { $0.id == a.connectionID }?.signedOutAt == nil)
        #expect(await !accounts.hasSession(a.connectionID))
        #expect(await accounts.hasSession(b.connectionID))

        let switched = try await #require(
            AccountActions(lifecycle: lifecycle, accounts: accounts).switchAccount(to: a.connectionID)
        ).value
        let router = Router(identity: b)
        router.open(DeepLink(.downloads, serverID: a.connectionID.uuidString))
        let target = await ServerSwitchConfirmation(lifecycle: lifecycle, accounts: accounts).review(router)

        #expect(switched == .failed(.other))
        #expect(target == nil && router.pendingServerSwitch == nil)
        #expect(recorder.events == [.start(b)])
        #expect(lifecycle.gate == .ready(b, isOffline: false))
    }

    // MARK: Playback

    @Test func theSignedInShellGetsTheActiveAccountsPlayback() async throws {
        let environment = try makeEnvironment()
        let accounts = try #require(environment.accounts)
        let participant = try #require(environment.playback.participant)
        let (a, b, hosts) = try await twoServers(environment, recorder: Recorder())
        defer { cleanUp(hosts) }
        #expect(RootView.playback(participant, accounts: accounts, for: b) === participant)
        #expect(participant.playItem != nil && participant.bookmarks != nil)
        // The outgoing shell of a switch, still up for A after accounts moved to B, gets none.
        #expect(RootView.playback(participant, accounts: accounts, for: a) == nil)
        #expect(RootView.playback(participant, accounts: nil, for: b) == nil)

        _ = await environment.lifecycle.signOut()
        #expect(RootView.playback(participant, accounts: accounts, for: b) == nil)
        #expect(participant.playItem == nil && participant.bookmarks == nil)
    }

    /// The Playback menu reads the current session's bookmarks, so Create Bookmark (⌘B) can enable
    /// once they load, and follows a switch and sign-out.
    @Test func thePlaybackMenuFollowsTheSessionsBookmarks() async throws {
        let environment = try makeEnvironment()
        let participant = try #require(environment.playback.participant)
        let (a, _, hosts) = try await twoServers(environment, recorder: Recorder())
        defer { cleanUp(hosts) }
        let commands = PlaybackCommands(player: environment.player, participant: participant)
        let storeB = try #require(participant.bookmarks)
        #expect(commands.model.bookmarks === storeB)

        let switched = try await #require(
            AccountActions(lifecycle: environment.lifecycle).switchAccount(to: a.connectionID)
        ).value
        #expect(switched.succeeded)
        let storeA = try #require(participant.bookmarks)
        #expect(storeA !== storeB)
        #expect(commands.model.bookmarks === storeA)

        _ = await environment.lifecycle.signOut()
        #expect(commands.model.bookmarks == nil)
    }

    #if os(macOS)
        /// The Now Playing window rebuilds its player for each session, so a switch discards a
        /// pending bookmark edit even if the window never saw the session end.
        @Test func theNowPlayingWindowsKeyChangesWithEachSession() async throws {
            let environment = try makeEnvironment()
            let participant = try #require(environment.playback.participant)
            let (a, _, hosts) = try await twoServers(environment, recorder: Recorder())
            defer { cleanUp(hosts) }
            // Held, as the window's view graph holds the store it rendered.
            let storeB = try #require(participant.bookmarks)

            let switched = try await #require(
                AccountActions(lifecycle: environment.lifecycle).switchAccount(to: a.connectionID)
            ).value
            #expect(switched.succeeded)
            let keyA = try #require(NowPlayingWindow.sessionKey(participant.bookmarks))
            #expect(keyA != NowPlayingWindow.sessionKey(storeB))

            _ = await environment.lifecycle.signOut()
            #expect(NowPlayingWindow.sessionKey(participant.bookmarks) == nil)
        }
    #endif

    // MARK: Server switch for a link

    @Test func aLinkForAnotherServerSwitchesOnlyOnceConfirmed() async throws {
        let environment = try makeEnvironment()
        let recorder = Recorder()
        let (a, b, hosts) = try await twoServers(environment, recorder: recorder)
        defer { cleanUp(hosts) }
        let lifecycle = environment.lifecycle
        let confirmation = ServerSwitchConfirmation(lifecycle: lifecycle, accounts: environment.accounts)
        let router = Router(identity: b)
        let link = DeepLink(.item(id: "li_1", episodeID: nil), serverID: a.connectionID.uuidString)
        var prompt = ServerSwitchPrompt()

        router.open(link)
        let request = try await present(router, confirmation, in: &prompt)
        #expect(router.pendingServerSwitch == nil)
        #expect(request.link == link && request.connection.id == a.connectionID)

        prompt.dismiss(request)
        #expect(prompt.shown == nil)
        #expect(lifecycle.gate == .ready(b, isOffline: false))

        // SwiftUI may dismiss the dialog, which cancels, before it runs the confirm action.
        let epochBefore = lifecycle.linkEpoch
        let task = try #require(confirmation.confirm(request, prompt: &prompt, reopen: recorder.reopener(lifecycle)))
        #expect(await task.value.succeeded)

        #expect(lifecycle.gate == .ready(a, isOffline: false))
        #expect(recorder.events.suffix(3) == [.flush, .end(.switch), .start(a)])
        // Opened after the switch, so it waits for the new account's host, not the old one's.
        #expect(lifecycle.linkEpoch > epochBefore)
        let waiting = try #require(recorder.waitingLink(lifecycle))
        #expect(waiting == link)
        let next = Router(identity: a)
        next.open(waiting)
        #expect(next.pendingServerSwitch == nil)
        #expect(next[path: .library] == [.item(id: "li_1")])
        // Confirmed once only.
        #expect(confirmation.confirm(request, prompt: &prompt, reopen: recorder.reopener(lifecycle)) == nil)
    }

    /// A newer link replaces the dialog's; actions SwiftUI still runs for the old one do nothing.
    @Test func theDialogsActionsForAReplacedLinkDoNothing() async throws {
        let environment = try makeEnvironment()
        let lifecycle = environment.lifecycle
        let recorder = Recorder()
        let (a, b, hosts) = try await twoServers(environment, recorder: recorder)
        defer { cleanUp(hosts) }
        let confirmation = ServerSwitchConfirmation(lifecycle: lifecycle, accounts: environment.accounts)
        let router = Router(identity: b)
        let older = DeepLink(.downloads, serverID: a.connectionID.uuidString)
        let newer = DeepLink(.item(id: "li_2", episodeID: nil), serverID: a.connectionID.uuidString)
        var prompt = ServerSwitchPrompt()
        router.open(older)
        let replaced = try await present(router, confirmation, in: &prompt)
        router.open(newer)
        let request = try await present(router, confirmation, in: &prompt)
        let before = recorder.events.count

        prompt.dismiss(replaced)
        #expect(confirmation.confirm(replaced, prompt: &prompt, reopen: recorder.reopener(lifecycle)) == nil)

        #expect(prompt.shown?.link == newer)
        #expect(recorder.events.count == before && !recorder.links.isSwitching)
        #expect(lifecycle.gate == .ready(b, isOffline: false))
        let task = try #require(confirmation.confirm(request, prompt: &prompt, reopen: recorder.reopener(lifecycle)))
        #expect(await task.value.succeeded)
        #expect(recorder.waitingLink(lifecycle) == newer)
    }

    /// A link arriving after confirming, before the gate changes, opens after the switch instead.
    @Test func aLinkThatArrivesBeforeTheSwitchStartsOpensAfterIt() async throws {
        let environment = try makeEnvironment()
        let lifecycle = environment.lifecycle
        let recorder = Recorder()
        let (a, b, hosts) = try await twoServers(environment, recorder: recorder)
        defer { cleanUp(hosts) }
        let confirmation = ServerSwitchConfirmation(lifecycle: lifecycle, accounts: environment.accounts)
        let router = Router(identity: b)
        let newer = DeepLink(.item(id: "li_3", episodeID: nil), serverID: a.connectionID.uuidString)
        router.open(DeepLink(.downloads, serverID: a.connectionID.uuidString))
        var prompt = ServerSwitchPrompt()
        let request = try await present(router, confirmation, in: &prompt)

        let task = try #require(confirmation.confirm(request, prompt: &prompt, reopen: recorder.reopener(lifecycle)))
        #expect(lifecycle.gate == .ready(b, isOffline: false))
        recorder.receive(newer, lifecycle)

        #expect(await task.value.succeeded)
        #expect(lifecycle.gate == .ready(a, isOffline: false))
        #expect(recorder.waitingLink(lifecycle) == newer)
    }

    /// A link the root holds but the scene hasn't opened is newer: confirming does nothing.
    @Test func confirmingWhileANewerLinkWaitsDoesNothing() async throws {
        let environment = try makeEnvironment()
        let lifecycle = environment.lifecycle
        let recorder = Recorder()
        let (a, b, hosts) = try await twoServers(environment, recorder: recorder)
        defer { cleanUp(hosts) }
        let confirmation = ServerSwitchConfirmation(lifecycle: lifecycle, accounts: environment.accounts)
        let router = Router(identity: b)
        let newer = DeepLink(.item(id: "li_7", episodeID: nil), serverID: nil)
        router.open(DeepLink(.downloads, serverID: a.connectionID.uuidString))
        var prompt = ServerSwitchPrompt()
        let request = try await present(router, confirmation, in: &prompt)
        recorder.receive(newer, lifecycle)
        let before = recorder.events.count

        #expect(confirmation.confirm(request, prompt: &prompt, reopen: recorder.reopener(lifecycle)) == nil)

        #expect(recorder.events.count == before && !recorder.links.isSwitching)
        #expect(lifecycle.gate == .ready(b, isOffline: false))
        #expect(recorder.waitingLink(lifecycle) == newer)
    }

    @Test func aLinkThatArrivesDuringTheSwitchWinsOverTheConfirmedOne() async throws {
        let environment = try makeEnvironment()
        let lifecycle = environment.lifecycle
        let recorder = Recorder()
        let held = Self.host("hold-")
        let (a, b, hosts) = try await twoServers(environment, recorder: recorder, hostA: held)
        defer {
            ConnectTestProtocol.release(held)
            cleanUp(hosts)
        }
        let confirmation = ServerSwitchConfirmation(lifecycle: lifecycle, accounts: environment.accounts)
        let router = Router(identity: b)
        let newer = DeepLink(.item(id: "li_4", episodeID: nil), serverID: nil)
        router.open(DeepLink(.downloads, serverID: a.connectionID.uuidString))
        var prompt = ServerSwitchPrompt()
        let request = try await present(router, confirmation, in: &prompt)

        let task = try #require(confirmation.confirm(request, prompt: &prompt, reopen: recorder.reopener(lifecycle)))
        await waitFor(.switching(from: b), in: lifecycle)
        // A's authorization is held, so a newer link reaches the root while the switch runs.
        recorder.receive(newer, lifecycle)
        ConnectTestProtocol.release(held)

        #expect(await task.value.succeeded)
        #expect(lifecycle.gate == .ready(a, isOffline: false))
        #expect(recorder.waitingLink(lifecycle) == newer)
    }

    /// A failed switch drops its confirmed link; a newer one waits as if it had just arrived.
    @Test(arguments: [false, true])
    func aFailedSwitchKeepsOnlyANewerLink(replaced: Bool) {
        let identity = SessionIdentity(connectionID: UUID(), userID: "b")
        let confirmed = DeepLink(.downloads, serverID: UUID().uuidString)
        let newer = DeepLink(.item(id: "li_5", episodeID: nil), serverID: nil)
        var links = SceneLinks()

        let began = links.beginSwitch(with: confirmed, epoch: 1)
        #expect(began)
        if replaced { links.receive(newer, gate: .switching(from: identity), epoch: 1) }
        links.finishSwitch(.failed(.other), gate: .ready(identity, isOffline: false), epoch: 2)

        #expect(!links.isSwitching)
        #expect(links.link(atEpoch: 2) == (replaced ? newer : nil))
    }

    /// Another change after the switch, before its link is handed over, moves the epoch on.
    @Test func aSwitchsLinkWaitsForTheSwitchsEpoch() {
        let identity = SessionIdentity(connectionID: UUID(), userID: "c")
        var links = SceneLinks()
        let began = links.beginSwitch(with: DeepLink(.downloads, serverID: nil), epoch: 1)
        links.finishSwitch(.switched(epoch: 2), gate: .ready(identity, isOffline: false), epoch: 3)
        #expect(began && links.link(atEpoch: 3) == nil && links.link(atEpoch: 2) != nil)
    }

    /// Every newer link replaces the dialog's: this server's, an unknown or a signed-out one's.
    @Test(arguments: ["current", "unknown", "signedOut"])
    func aNewerLinkOfAnyKindReplacesTheDialogsLink(kind: String) async throws {
        let environment = try makeEnvironment()
        let lifecycle = environment.lifecycle
        let accounts = try #require(environment.accounts)
        let recorder = Recorder()
        lifecycle.register(recorder, stage: .connect)
        await lifecycle.start()
        let hosts = [Self.host(), Self.host(), Self.host()]
        defer { cleanUp(hosts) }
        let signedOut = try await signIn(accounts, to: hosts[2])
        await waitFor(.ready(signedOut, isOffline: false), in: lifecycle)
        await lifecycle.signOut()
        let a = try await signIn(accounts, to: hosts[0])
        await waitFor(.ready(a, isOffline: false), in: lifecycle)
        let b = try await signIn(accounts, to: hosts[1])
        await waitFor(.ready(b, isOffline: false), in: lifecycle)
        let confirmation = ServerSwitchConfirmation(lifecycle: lifecycle, accounts: accounts)
        let router = Router(identity: b)
        var prompt = ServerSwitchPrompt()
        #expect(
            prompt.open(DeepLink(.downloads, serverID: a.connectionID.uuidString)) {
                router.open($0)
                return true
            })
        let request = try await present(router, confirmation, in: &prompt)
        let before = recorder.events.count
        let server =
            switch kind {
            case "current": b.connectionID.uuidString
            case "unknown": UUID().uuidString
            default: signedOut.connectionID.uuidString
            }

        #expect(
            prompt.open(DeepLink(.item(id: "li_6", episodeID: nil), serverID: server)) {
                router.open($0)
                return true
            })
        #expect(await confirmation.review(router) == nil)

        #expect(prompt.shown == nil)
        #expect(confirmation.confirm(request, prompt: &prompt, reopen: recorder.reopener(lifecycle)) == nil)
        #expect(recorder.events.count == before && !recorder.links.isSwitching)
        #expect(lifecycle.gate == .ready(b, isOffline: false))
        #expect(router[path: .library] == (kind == "current" ? [.item(id: "li_6")] : []))
    }

    @Test func aLinkForASignedOutServerIsDropped() async throws {
        let environment = try makeEnvironment()
        let accounts = try #require(environment.accounts)
        let lifecycle = environment.lifecycle
        await lifecycle.start()
        let hosts = [Self.host(), Self.host()]
        defer { cleanUp(hosts) }
        let a = try await signIn(accounts, to: hosts[0])
        await waitFor(.ready(a, isOffline: false), in: lifecycle)
        await lifecycle.signOut()
        let b = try await signIn(accounts, to: hosts[1])
        await waitFor(.ready(b, isOffline: false), in: lifecycle)
        #expect(accounts.connections.first { $0.id == a.connectionID }?.signedOutAt != nil)
        let confirmation = ServerSwitchConfirmation(lifecycle: lifecycle, accounts: accounts)
        let router = Router(identity: b)
        let link = DeepLink(.downloads, serverID: a.connectionID.uuidString)
        router.open(link)
        #expect(router.pendingServerSwitch == link)

        let target = await confirmation.review(router)

        #expect(target == nil && router.pendingServerSwitch == nil)
        #expect(lifecycle.gate == .ready(b, isOffline: false))
    }

    @Test(arguments: [UUID().uuidString, "not-a-connection"])
    func aLinkForAServerThatIsntSavedIsDropped(serverID: String) async throws {
        let environment = try makeEnvironment()
        let accounts = try #require(environment.accounts)
        await environment.lifecycle.start()
        let host = Self.host()
        defer { cleanUp([host]) }
        let identity = try await signIn(accounts, to: host)
        await waitFor(.ready(identity, isOffline: false), in: environment.lifecycle)
        let confirmation = ServerSwitchConfirmation(lifecycle: environment.lifecycle, accounts: accounts)
        let router = Router(identity: identity)
        let link = DeepLink(.downloads, serverID: serverID)
        router.open(link)
        #expect(router.pendingServerSwitch == link)

        let target = await confirmation.review(router)

        #expect(target == nil && router.pendingServerSwitch == nil)
        #expect(environment.lifecycle.gate == .ready(identity, isOffline: false))
    }
}
