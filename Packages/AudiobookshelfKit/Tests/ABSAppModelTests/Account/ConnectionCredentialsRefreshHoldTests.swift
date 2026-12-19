import ABSAPI
import ABSCore
import ABSPlayback
import Foundation
import Security
import Synchronization
import Testing

@testable import ABSAppModel

/// What a test saw, in order, from any isolation.
final class HoldLog: Sendable {
    private let recorded = Mutex<[String]>([])

    func add(_ event: String) {
        recorded.withLock { $0.append(event) }
    }

    var events: [String] { recorded.withLock { $0 } }
}

/// Counts calls from a `@Sendable` closure.
final class HoldCounter: Sendable {
    private let calls = Mutex(0)

    /// The count after this call.
    @discardableResult
    func record() -> Int {
        calls.withLock {
            $0 += 1
            return $0
        }
    }

    var count: Int { calls.withLock { $0 } }
}

/// A ``BackgroundActivity`` that logs every begin and end in order. The system's refusal or expiry
/// is simulated as `SystemBackgroundActivity` handles them: a refused `begin` still returns a
/// token, an expired grant ends itself, and the caller's later `end` is benign.
@MainActor
final class RecordingRefreshActivity: BackgroundActivity {
    private let log: HoldLog
    private var held: Set<BackgroundActivityToken> = []
    /// Makes the system refuse every grant.
    var refuses = false
    /// Read at each end, for what the Keychain holds at that moment.
    var atEnd: @Sendable () -> String = { "" }

    init(log: HoldLog) {
        self.log = log
    }

    var heldCount: Int { held.count }

    func begin(name: String) -> BackgroundActivityToken {
        let token = BackgroundActivityToken()
        log.add("begin:\(name)")
        if !refuses { held.insert(token) }
        return token
    }

    func end(_ token: BackgroundActivityToken) {
        held.remove(token)
        log.add("end:\(atEnd())")
    }

    /// The system's time ran out: it ends every grant itself.
    func expireAll() {
        held.removeAll()
        log.add("expired")
    }
}

private let first = AuthTokens(accessToken: "access-1", refreshToken: "refresh-1")
private let second = AuthTokens(accessToken: "access-2", refreshToken: "refresh-2")
private let third = AuthTokens(accessToken: "access-3", refreshToken: "refresh-3")

/// A signed-in connection whose refresh holds a recording activity.
@MainActor
private struct Fixture {
    let keychain: InMemoryKeychain
    let id: UUID
    let log: HoldLog
    let activity: RecordingRefreshActivity
    let credentials: ConnectionCredentials

    init() async throws {
        let log = HoldLog()
        let keychain = InMemoryKeychain()
        let id = UUID()
        let recording = RecordingRefreshActivity(log: log)
        recording.atEnd = { Self.storedRefreshToken(in: keychain, for: id) }
        let credentials = ConnectionCredentials(
            connectionID: id, vault: CredentialVault(keychain: keychain), refreshActivity: recording
        ) { _, _, _ in }
        _ = try await credentials.signIn(StoredSession(tokens: first, openIDSession: nil), customHeaders: [:])
        self.log = log
        self.keychain = keychain
        self.id = id
        self.activity = recording
        self.credentials = credentials
    }

    nonisolated static func storedRefreshToken(in keychain: InMemoryKeychain, for id: UUID) -> String {
        (try? CredentialVault(keychain: keychain).session(for: id))?.refreshToken ?? "none"
    }

    var stored: String { Self.storedRefreshToken(in: keychain, for: id) }

    /// A refresh that, like `APIClient`'s, swaps in `second` and so attempts the Keychain save.
    func rotating() -> @Sendable () async throws -> Void {
        { [credentials = self.credentials, log = self.log] in
            log.add("refresh")
            _ = await credentials.replaceTokens(expected: first, with: second)
        }
    }

    var begin: String { "begin:\(ConnectionCredentials.refreshActivityName)" }
}

/// One refresh flight's grant (#907): taken once for the producer, before its request; ended once,
/// after the response was handled and the Keychain save attempted; never for a stale flight.
@MainActor @Suite(.timeLimit(.minutes(1))) struct ConnectionCredentialsRefreshHoldTests {
    @Test func theGrantHasAFixedNameThatCarriesNoIdentity() {
        #expect(ConnectionCredentials.refreshActivityName == "Session refresh")
    }

    @Test func theGrantBeginsBeforeTheRefreshAndEndsAfterTheNewPairIsSaved() async throws {
        let fixture = try await Fixture()

        let ran = try await fixture.credentials.refreshTokens(first, using: fixture.rotating())

        #expect(ran)
        #expect(fixture.log.events == [fixture.begin, "refresh", "end:refresh-2"])
        #expect(fixture.activity.heldCount == 0)
        #expect(try CredentialVault(keychain: fixture.keychain).session(for: fixture.id)?.tokens == second)
    }

    /// A failed save is attempted before the grant ends, and the pair stays in memory as before;
    /// the hold promises an attempt, not a saved pair.
    @Test func aFailedSaveIsAttemptedBeforeTheGrantEndsAndRetriedLater() async throws {
        let fixture = try await Fixture()
        let attempts = HoldCounter()
        fixture.keychain.failWrites(with: errSecInteractionNotAllowed) { _ in
            attempts.record()
            return true
        }

        let ran = try await fixture.credentials.refreshTokens(first, using: fixture.rotating())

        #expect(ran)
        #expect(fixture.log.events == [fixture.begin, "refresh", "end:refresh-1"])
        #expect(attempts.count >= 1, "The refresh's swap attempted a write")
        #expect(await fixture.credentials.tokens() == second)
        #expect(fixture.stored == "refresh-1")
        fixture.keychain.failWrites(with: nil)
        #expect(await fixture.credentials.tokens() == second)
        #expect(fixture.stored == "refresh-2")
    }

    enum Failure: CaseIterable, Sendable {
        case network, server, expired, cancelled

        var error: any Error {
            switch self {
            case .network: APIError.network(.notConnectedToInternet)
            case .server: APIError.http(status: 503, message: nil)
            case .expired: APIError.sessionExpired
            case .cancelled: CancellationError()
            }
        }

        func matches(_ thrown: any Error) -> Bool {
            switch self {
            case .network: (thrown as? APIError) == .network(.notConnectedToInternet)
            case .server: (thrown as? APIError) == .http(status: 503, message: nil)
            case .expired: (thrown as? APIError) == .sessionExpired
            case .cancelled: thrown is CancellationError
            }
        }
    }

    /// Whatever the refresh throws, the grant ends once, and the flight is gone: the next refresh runs.
    @Test(arguments: Failure.allCases)
    func theGrantEndsOnceWhenTheRefreshThrows(_ failure: Failure) async throws {
        let fixture = try await Fixture()
        let log = fixture.log
        let injected = failure.error
        var thrown: (any Error)?

        do {
            try await fixture.credentials.refreshTokens(first) {
                log.add("refresh")
                throw injected
            }
        } catch {
            thrown = error
        }

        #expect(thrown.map(failure.matches) == true)
        #expect(fixture.log.events == [fixture.begin, "refresh", "end:refresh-1"])
        let again = try await fixture.credentials.refreshTokens(first) { log.add("again") }
        #expect(again)
        #expect(fixture.log.events.suffix(3) == [fixture.begin, "again", "end:refresh-1"])
        #expect(fixture.activity.heldCount == 0)
    }

    @Test func joinersShareTheProducersGrantAndItsOneRefresh() async throws {
        let fixture = try await Fixture()
        let log = fixture.log
        let refreshing = StubGate()
        defer { refreshing.open() }
        let joined = StubGate()
        let joins = HoldCounter()
        await fixture.credentials.observeRefreshJoins { if joins.record() == 3 { joined.reach() } }
        let credentials = fixture.credentials
        let producer = Task {
            try await credentials.refreshTokens(first) {
                log.add("refresh")
                await refreshing.pass()
            }
        }
        await refreshing.arrived()
        let joiners = (0..<3).map { _ in
            Task { try await credentials.refreshTokens(first) { Issue.record("A joiner ran its own refresh") } }
        }
        await joined.arrived()
        #expect(fixture.log.events == [fixture.begin, "refresh"])

        refreshing.open()

        let producerRan = try await producer.value
        #expect(producerRan)
        for joiner in joiners {
            let joinerRan = try await joiner.value
            #expect(joinerRan)
        }
        #expect(fixture.log.events == [fixture.begin, "refresh", "end:refresh-1"])
    }

    /// Callers that arrive while the grant is still being taken join the registered flight:
    /// no second grant, no second refresh.
    @Test func joinersThatArriveWhileTheGrantIsBeingTakenJoinTheSameFlight() async throws {
        let fixture = try await Fixture()
        let log = fixture.log
        let began = StubGate()
        defer { began.open() }
        await fixture.credentials.observeRefreshHoldBegin { await began.pass() }
        let joined = StubGate()
        let joins = HoldCounter()
        await fixture.credentials.observeRefreshJoins { if joins.record() == 2 { joined.reach() } }
        let credentials = fixture.credentials
        let producer = Task { try await credentials.refreshTokens(first) { log.add("refresh") } }
        await began.arrived()
        let joiners = (0..<2).map { _ in
            Task { try await credentials.refreshTokens(first) { Issue.record("A joiner ran its own refresh") } }
        }
        await joined.arrived()
        #expect(fixture.log.events == [fixture.begin])

        began.open()

        let producerRan = try await producer.value
        #expect(producerRan)
        for joiner in joiners {
            let joinerRan = try await joiner.value
            #expect(joinerRan)
        }
        #expect(fixture.log.events == [fixture.begin, "refresh", "end:refresh-1"])
    }

    @Test func aPairAnotherSignInReplacedTakesNoGrant() async throws {
        let fixture = try await Fixture()
        _ = try await fixture.credentials.signIn(StoredSession(tokens: second, openIDSession: nil), customHeaders: [:])
        let log = fixture.log

        let ran = try await fixture.credentials.refreshTokens(first) { log.add("refresh") }

        #expect(!ran)
        #expect(fixture.log.events.isEmpty)
    }

    /// The generation is current but a refresh already replaced the stored pair.
    @Test func aPairAnotherRefreshReplacedTakesNoGrant() async throws {
        let fixture = try await Fixture()
        _ = await fixture.credentials.replaceTokens(expected: first, with: second)
        let log = fixture.log

        let ran = try await fixture.credentials.refreshTokens(first) { log.add("refresh") }

        #expect(!ran)
        #expect(fixture.log.events.isEmpty)
        #expect(fixture.activity.heldCount == 0)
    }

    enum Change: CaseIterable, Sendable {
        case signOut, signIn, removal
    }

    /// The grant's hop let the session change: the old token must not be sent, and nothing the
    /// change stored may be touched. The grant still ends once.
    @Test(arguments: Change.allCases)
    func aSessionChangeWhileTheGrantIsTakenSendsNothingAndKeepsWhatItStored(_ change: Change) async throws {
        let fixture = try await Fixture()
        let log = fixture.log
        let began = StubGate()
        defer { began.open() }
        await fixture.credentials.observeRefreshHoldBegin { await began.pass() }
        let credentials = fixture.credentials
        let flight = Task { try await credentials.refreshTokens(first) { log.add("refresh") } }
        await began.arrived()

        switch change {
        case .signOut: _ = await credentials.signOut()
        case .signIn:
            _ = try await credentials.signIn(StoredSession(tokens: third, openIDSession: nil), customHeaders: [:])
        case .removal: _ = try await credentials.removeAll()
        }
        let item = CredentialVault.item(fixture.id)
        let before = try fixture.keychain.data(for: item)
        let expectedEnd = change == .signIn ? "refresh-3" : "none"
        began.open()

        let ran = try await flight.value

        #expect(!ran)
        #expect(fixture.log.events == [fixture.begin, "end:\(expectedEnd)"])
        let after = try fixture.keychain.data(for: item)
        #expect(after == before)
        let tokens = await credentials.tokens()
        #expect(tokens == (change == .signIn ? third : nil))
        #expect(fixture.activity.heldCount == 0)
    }

    /// Cancelling the caller doesn't cancel the producer, so the grant stays until the refresh is done.
    @Test func cancellingTheCallerDoesNotEndTheGrantEarly() async throws {
        let fixture = try await Fixture()
        let log = fixture.log
        let refreshing = StubGate()
        defer { refreshing.open() }
        let credentials = fixture.credentials
        let caller = Task {
            try await credentials.refreshTokens(first) {
                log.add("refresh")
                await refreshing.pass()
            }
        }
        await refreshing.arrived()
        caller.cancel()
        for _ in 0..<20 { await Task.yield() }
        #expect(fixture.log.events == [fixture.begin, "refresh"])

        refreshing.open()

        let ran = try await caller.value
        #expect(ran)
        #expect(fixture.log.events == [fixture.begin, "refresh", "end:refresh-1"])
    }

    @Test func cancellingAJoinerLeavesTheProducersGrantAlone() async throws {
        let fixture = try await Fixture()
        let log = fixture.log
        let refreshing = StubGate()
        defer { refreshing.open() }
        let joined = StubGate()
        await fixture.credentials.observeRefreshJoins { joined.reach() }
        let credentials = fixture.credentials
        let producer = Task {
            try await credentials.refreshTokens(first) {
                log.add("refresh")
                await refreshing.pass()
            }
        }
        await refreshing.arrived()
        let joiner = Task { try await credentials.refreshTokens(first) { Issue.record("A joiner ran its own") } }
        await joined.arrived()
        joiner.cancel()
        for _ in 0..<20 { await Task.yield() }
        #expect(fixture.log.events == [fixture.begin, "refresh"])

        refreshing.open()

        let producerRan = try await producer.value
        let joinerRan = try await joiner.value
        #expect(producerRan && joinerRan)
        #expect(fixture.log.events == [fixture.begin, "refresh", "end:refresh-1"])
    }

    enum SystemResponse: CaseIterable, Sendable {
        case refuses, expiresMidFlight
    }

    /// The system may refuse the grant or end it; the refresh still runs and the caller's end is benign.
    @Test(arguments: SystemResponse.allCases)
    func theRefreshRunsWhetherTheSystemRefusesOrEndsTheGrant(_ response: SystemResponse) async throws {
        let fixture = try await Fixture()
        let credentials = fixture.credentials
        let log = fixture.log
        let activity = fixture.activity
        activity.refuses = response == .refuses
        let expires = response == .expiresMidFlight

        let ran = try await credentials.refreshTokens(first) {
            log.add("refresh")
            if expires { await activity.expireAll() }
            _ = await credentials.replaceTokens(expected: first, with: second)
        }

        #expect(ran)
        let expected =
            expires
            ? [fixture.begin, "refresh", "expired", "end:refresh-2"]
            : [fixture.begin, "refresh", "end:refresh-2"]
        #expect(fixture.log.events == expected)
        #expect(activity.heldCount == 0)
        #expect(fixture.stored == "refresh-2")
    }

    /// Without an activity, as on the Mac, a refresh takes no grant and never reaches the test hook.
    @Test func withoutAnActivityTheRefreshRunsAsBefore() async throws {
        let log = HoldLog()
        let credentials = ConnectionCredentials(
            connectionID: UUID(), vault: CredentialVault(keychain: InMemoryKeychain())
        ) { _, _, _ in }
        _ = try await credentials.signIn(StoredSession(tokens: first, openIDSession: nil), customHeaders: [:])
        await credentials.observeRefreshHoldBegin { log.add("hook") }

        let ran = try await credentials.refreshTokens(first) { log.add("refresh") }

        #expect(ran)
        #expect(log.events == ["refresh"])
    }
}
