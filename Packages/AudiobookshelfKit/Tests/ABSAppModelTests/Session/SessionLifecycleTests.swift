import ABSAPI
import Foundation
import Testing

@testable import ABSAppModel

/// A lifecycle with the library seeder, an image-like connect participant, and two progress
/// sources, all recording into one log.
@MainActor
private struct Harness {
    let log = CallLog()
    let source: FakeAccountSource
    let library: FakeLibrary
    let images: FakeParticipant
    let playback: FakeParticipant
    let socket: FakeParticipant
    let clock = ManualClock()
    let lifecycle: SessionLifecycle
    /// Transitions the lifecycle rejected as re-entrant.
    let misuse = CallLog()

    init(restoredPhase: AccountSessionPhase = .active(identityA, isOffline: false), restoredClient: APIClient? = nil) {
        source = FakeAccountSource(log: log)
        source.restoredPhase = restoredPhase
        source.restoredClient = restoredClient
        library = FakeLibrary(log: log)
        images = FakeParticipant("images", log: log)
        playback = FakeParticipant("playback", log: log)
        socket = FakeParticipant("socket", log: log)
        lifecycle = SessionLifecycle(source: source, clock: clock)
        lifecycle.reportMisuse = { [misuse] in misuse.record($0) }
        // Registered out of pipeline order on purpose: the stages decide the order.
        lifecycle.register(playback, stage: .progressSource)
        lifecycle.register(images, stage: .connect)
        lifecycle.register(seeder: library)
        lifecycle.register(socket, stage: .progressSource)
    }

    /// Starts, waits for the seed, and clears the log.
    func started() async throws {
        await lifecycle.start()
        try #require(await eventually { log.entries.contains("library.seed(a)") })
        // The observation reads the source once more when it begins; let that settle first.
        try #require(await eventually { lifecycle.reconciledObservations > 0 })
        log.clear()
    }
}

private let allFlushes: Set<String> = [
    "socket.flush", "socket.flushed", "playback.flush", "playback.flushed", "images.flush", "images.flushed",
    "library.flush", "library.flushed",
]

private func pipeline(_ user: String) -> [String] {
    [
        "library.connect(\(user))", "images.start(\(user))", "library.beginSeed(\(user))", "playback.start(\(user))",
        "socket.start(\(user))", "library.fetchMe(\(user))", "library.seed(\(user))",
    ]
}

private func teardown(_ reason: String) -> [String] {
    ["socket.end(\(reason))", "playback.end(\(reason))", "images.end(\(reason))", "library.clear(\(reason))"]
}

@MainActor
@Suite struct SessionLifecycleTests {
    @Test(arguments: ["switch", "expired", "signOut", "reconnect"])
    func activationRevocationPrecedesParticipantTeardown(transition: String) async throws {
        let h = Harness()
        try await h.started()
        var revoked: [SessionIdentity] = []
        h.source.onEndActivation = { identity in
            revoked.append(identity)
            #expect(!h.log.entries.contains { $0.contains(".end(") || $0.contains(".clear(") })
        }
        switch transition {
        case "switch": try await h.lifecycle.switchAccount(to: identityB.connectionID)
        case "signOut": await h.lifecycle.signOut()
        case "expired":
            h.source.expire()
            try #require(await eventually { h.lifecycle.endedSessions == 1 })
        default:
            await h.source.reconnect(client: try makeClient())
            try #require(await eventually { h.log.entries.contains("socket.reconnect(a)") })
        }
        #expect(revoked == (transition == "reconnect" ? [] : [identityA]))
    }

    // MARK: Start

    @Test func startConnectsThenBeginsSeedThenStartsSourcesThenSeeds() async {
        let harness = Harness()

        await harness.lifecycle.start()
        #expect(await eventually { harness.log.entries.contains("library.seed(a)") })

        #expect(harness.log.entries == ["accounts.restore"] + pipeline("a"))
        #expect(harness.lifecycle.gate == .ready(identityA, isOffline: false))
    }

    @Test func startTwiceFromTwoScenesRunsOnce() async {
        let harness = Harness()

        async let first: Void = harness.lifecycle.start()
        async let second: Void = harness.lifecycle.start()
        async let carPlay: Void = harness.lifecycle.start()
        _ = await (first, second, carPlay)
        await harness.lifecycle.start()

        #expect(harness.source.restoreCount == 1)
        #expect(harness.log.count(of: "library.connect(a)") == 1)
        #expect(harness.log.count(of: "playback.start(a)") == 1)
        #expect(harness.lifecycle.gate == .ready(identityA, isOffline: false))
    }

    // MARK: Reconnect

    @Test func comingOnlineWithAClientReseedsAroundTheSources() async throws {
        let harness = Harness(restoredPhase: .active(identityA, isOffline: true))
        try await harness.started()

        await harness.source.reconnect(client: try makeClient())
        #expect(await eventually { harness.log.entries.contains("library.seed(a)") })

        #expect(
            harness.log.entries == [
                "library.beginSeed(a)", "library.reconnect(a)", "images.reconnect(a)", "playback.reconnect(a)",
                "socket.reconnect(a)", "library.fetchMe(a)", "library.seed(a)",
            ])
        #expect(harness.lifecycle.gate == .ready(identityA, isOffline: false))
    }

    @Test func aNewClientForTheSameIdentityReseeds() async throws {
        let harness = Harness(restoredClient: try makeClient())
        try await harness.started()

        await harness.source.reconnect(client: try makeClient())
        #expect(await eventually { harness.log.entries.contains("library.seed(a)") })

        #expect(harness.log.entries.first == "library.beginSeed(a)")
        #expect(harness.log.count(of: "library.beginSeed(a)") == 1)
        #expect(!harness.log.entries.contains { $0.contains(".end(") || $0.contains(".start(") })
    }

    @Test func progressAppliedWhileAReconnectHookIsSuspendedSurvivesTheSeed() async throws {
        let harness = Harness(restoredPhase: .active(identityA, isOffline: true))
        try await harness.started()
        let reconnectGate = Gate()
        harness.images.reconnectGate = reconnectGate

        await harness.source.reconnect(client: try makeClient())
        #expect(await eventually { harness.log.entries.contains("images.reconnect(a)") })
        // Playback keeps running through the reconnect.
        harness.library.apply("item")
        reconnectGate.open()
        #expect(await eventually { harness.log.entries.contains("library.seed(a)") })

        #expect(harness.library.progress == ["item"])
    }

    @Test func goingOfflineOnlyChangesTheGate() async throws {
        let harness = Harness()
        try await harness.started()

        harness.source.phase = .active(identityA, isOffline: true)
        #expect(await eventually { harness.lifecycle.gate == .ready(identityA, isOffline: true) })

        #expect(harness.log.entries.isEmpty)
    }

    /// A reconnect after coming back online runs in turn with a sign-out: one that started first
    /// holds the sign-out's flush until it's done; one queued during a sign-out's flush doesn't
    /// run, as the session it was for has ended.
    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func aReconnectRunsInTurnWithASignOut(reconnectFirst: Bool) async throws {
        let harness = Harness(restoredPhase: .active(identityA, isOffline: true))
        try await harness.started()
        let origin = try #require(harness.lifecycle.readySession)
        let bodyGate = Gate()
        let flushGate = Gate()
        defer {
            bodyGate.open()
            flushGate.open()
        }
        let reconnect = { [log = harness.log, lifecycle = harness.lifecycle] in
            Task {
                await lifecycle.reconnect(origin) {
                    log.record("reconnect")
                    await bodyGate.wait()
                    log.record("reconnected")
                }
            }
        }

        if reconnectFirst {
            let reconnecting = reconnect()
            try #require(await eventually { harness.log.entries.contains("reconnect") })
            let signingOut = Task { await harness.lifecycle.signOut() }
            for _ in 0..<100 { await Task.yield() }
            #expect(harness.log.flushes.isEmpty)
            bodyGate.open()
            #expect(await reconnecting.value)
            _ = await signingOut.value
            let reconnected = try #require(harness.log.entries.firstIndex(of: "reconnected"))
            let firstFlush = try #require(harness.log.entries.firstIndex { $0.contains(".flush") })
            #expect(reconnected < firstFlush)
        } else {
            bodyGate.open()
            harness.playback.flushGate = flushGate
            let signingOut = Task { await harness.lifecycle.signOut() }
            try #require(await eventually { harness.log.entries.contains("playback.flush") })
            let reconnecting = reconnect()
            flushGate.open()
            _ = await signingOut.value
            #expect(await !reconnecting.value)
            #expect(!harness.log.entries.contains("reconnect"))
        }
        #expect(harness.log.count(of: "accounts.logout") == 1)
        #expect(harness.lifecycle.gate == .connect)
    }

    /// What a reconnect ahead of a queued sign-out leaves the source in.
    enum ReconnectOutcome: CaseIterable {
        /// Signed out by itself, as for an unsupported version, which keeps the tokens.
        case signedOut
        /// Signed in to another account meanwhile.
        case otherAccount
        /// Back online.
        case online
    }

    /// A sign-out queued behind a reconnect that signed the source out by itself still signs out
    /// of the session's connection, with or without the session it was chosen from; never once
    /// another account is active (control), or when the sign-out ran normally (control).
    @Test(.timeLimit(.minutes(1)), arguments: ReconnectOutcome.allCases, [true, false])
    func aSignOutQueuedBehindAReconnectSignsOutOfItsConnection(outcome: ReconnectOutcome, chosen: Bool) async throws {
        let harness = Harness(restoredPhase: .active(identityA, isOffline: true))
        try await harness.started()
        let origin = try #require(harness.lifecycle.readySession)
        let bodyGate = Gate()
        defer { bodyGate.open() }
        let reconnecting = Task { [log = harness.log, source = harness.source, lifecycle = harness.lifecycle] in
            await lifecycle.reconnect(origin) {
                log.record("reconnect")
                await bodyGate.wait()
                switch outcome {
                case .signedOut: source.phase = .signedOut
                case .otherAccount: source.phase = .active(identityB, isOffline: false)
                case .online: source.phase = .active(identityA, isOffline: false)
                }
            }
        }
        try #require(await eventually { harness.log.entries.contains("reconnect") })
        let signingOut = Task { await harness.lifecycle.signOut(of: chosen ? origin : nil) }
        for _ in 0..<20 { await Task.yield() }
        bodyGate.open()
        #expect(await reconnecting.value)
        let url = await signingOut.value

        switch outcome {
        case .signedOut:
            #expect(harness.log.count(of: "accounts.logout(a)") == 1)
            #expect(url == URL(string: "https://idp.example/logout/a"))
            #expect(harness.lifecycle.gate == .connect)
        case .otherAccount:
            #expect(!harness.log.entries.contains("accounts.logout(a)"))
            // Chosen from the ended session, it does nothing; otherwise it signs out of the
            // running one, as before.
            #expect(harness.log.count(of: "accounts.logout") == (chosen ? 0 : 1))
        case .online:
            // The ordinary sign-out, through `logout()`.
            #expect(harness.log.count(of: "accounts.logout") == 1)
            #expect(!harness.log.entries.contains("accounts.logout(a)"))
        }
    }

    /// Which session a sign-out is chosen from.
    enum SignOutOrigin: CaseIterable {
        case unscoped
        /// Chosen before the reconnect, queued behind it.
        case beforeReconnect
        /// Chosen once the reconnect finished, before the lifecycle reconciled its new client.
        case afterReconnect
    }

    /// A reconnect that gave the same account a new client, ahead of a sign-out, is a legitimate
    /// client change, not a replacement: the sign-out still signs out (#829), whether the session
    /// started with a client or without one.
    @Test(.timeLimit(.minutes(1)), arguments: [false, true], SignOutOrigin.allCases)
    func aSignOutAfterAReconnectThatChangedTheClientStillSignsOut(
        startsWithClient: Bool, origin: SignOutOrigin
    ) async throws {
        var startingClient: APIClient?
        if startsWithClient { startingClient = try makeClient() }
        let harness = Harness(restoredPhase: .active(identityA, isOffline: true), restoredClient: startingClient)
        try await harness.started()
        let oldOrigin = try #require(harness.lifecycle.readySession)
        let newClient = try makeClient()
        let bodyGate = Gate()
        defer { bodyGate.open() }
        let reconnecting = Task { [log = harness.log, source = harness.source, lifecycle = harness.lifecycle] in
            await lifecycle.reconnect(oldOrigin) {
                log.record("reconnect")
                await bodyGate.wait()
                source.client = newClient
                source.phase = .active(identityA, isOffline: false)
            }
        }
        try #require(await eventually { harness.log.entries.contains("reconnect") })
        var signingOut: Task<URL?, Never>?
        if origin != .afterReconnect {
            signingOut = Task { await harness.lifecycle.signOut(of: origin == .beforeReconnect ? oldOrigin : nil) }
            for _ in 0..<20 { await Task.yield() }
        }
        bodyGate.open()
        #expect(await reconnecting.value)
        if origin == .afterReconnect {
            let newOrigin = try #require(harness.lifecycle.readySession)
            signingOut = Task { await harness.lifecycle.signOut(of: newOrigin) }
        }
        let url = await signingOut?.value

        #expect(harness.log.count(of: "accounts.logout") == 1)
        #expect(!harness.log.entries.contains("accounts.logout(a)"))
        #expect(url == URL(string: "https://idp.example/logout"))
        #expect(harness.lifecycle.gate == .connect)
    }

    // MARK: Sign out

    @Test func signOutFlushesThenEndsInReverseThenClearsThenLogsOut() async throws {
        let harness = Harness()
        try await harness.started()

        let url = await harness.lifecycle.signOut()

        #expect(harness.log.flushes == allFlushes)
        #expect(harness.log.withoutFlushes == teardown("signOut") + ["accounts.logout"])
        let lastFlush = try #require(harness.log.entries.lastIndex { $0.contains(".flush") })
        #expect(lastFlush < harness.log.entries.firstIndex(of: "socket.end(signOut)") ?? 0)
        #expect(url == URL(string: "https://idp.example/logout"))
        #expect(harness.lifecycle.gate == .connect)
    }

    @Test func secondSignOutDoesNothing() async throws {
        let harness = Harness()
        try await harness.started()

        async let first = harness.lifecycle.signOut()
        async let second = harness.lifecycle.signOut()
        _ = await (first, second)

        #expect(harness.log.count(of: "accounts.logout") == 1)
        #expect(harness.log.count(of: "library.clear(signOut)") == 1)
        #expect(harness.lifecycle.gate == .connect)
    }

    @Test func signOutBeforeStartFinishesRunsAfterTheRestore() async {
        let harness = Harness()
        let restoreGate = Gate()
        harness.source.restoreGate = restoreGate

        let start = Task { await harness.lifecycle.start() }
        #expect(await eventually { harness.source.restoreCount == 1 })
        let signOut = Task { await harness.lifecycle.signOut() }
        restoreGate.open()
        await start.value
        _ = await signOut.value

        let entries = harness.log.withoutFlushes.filter {
            !$0.hasPrefix("library.fetchMe") && !$0.hasPrefix("library.seed")
        }
        #expect(entries == ["accounts.restore"] + pipeline("a").prefix(5) + teardown("signOut") + ["accounts.logout"])
        #expect(harness.lifecycle.gate == .connect)
    }

    @Test func signOutRequestedFromInsideTheStartRunsAfterIt() async {
        let harness = Harness()
        let lifecycle = harness.lifecycle
        let playback = harness.playback
        harness.playback.onStart = { if let context = playback.context { lifecycle.requestSignOut(of: context) } }

        await harness.lifecycle.start()
        #expect(await eventually { harness.log.entries.contains("accounts.logout") })

        let entries = harness.log.withoutFlushes.filter {
            !$0.hasPrefix("library.fetchMe") && !$0.hasPrefix("library.seed")
        }
        #expect(entries == ["accounts.restore"] + pipeline("a").prefix(5) + teardown("signOut") + ["accounts.logout"])
        #expect(harness.lifecycle.gate == .connect)
    }

    @Test func signOutFromATaskAParticipantStartedRunsOnceTheStartEnded() async throws {
        let harness = Harness()
        let lifecycle = harness.lifecycle
        let rejected = Gate()
        var signOut: Task<URL?, Never>?
        harness.playback.onStart = {
            signOut = Task {
                await rejected.wait()
                return await lifecycle.signOut()
            }
        }
        try await harness.started()

        rejected.open()
        let url = await signOut?.value

        #expect(url == URL(string: "https://idp.example/logout"))
        #expect(harness.log.withoutFlushes == teardown("signOut") + ["accounts.logout"])
        #expect(harness.lifecycle.gate == .connect)
    }

    @Test func signOutRequestedByTheOldSessionDuringASwitchLeavesTheNewOneSignedIn() async throws {
        let harness = Harness()
        try await harness.started()
        let lifecycle = harness.lifecycle
        let contextA = try #require(harness.socket.context)
        harness.socket.onEnd = { lifecycle.requestSignOut(of: contextA) }

        try await lifecycle.switchAccount(to: identityB.connectionID)
        // A transition queued after the request, to wait for it.
        try await lifecycle.switchAccount(to: identityB.connectionID)
        #expect(await eventually { harness.log.entries.contains("library.seed(b)") })

        #expect(!harness.log.entries.contains("accounts.logout"))
        #expect(harness.lifecycle.gate == .ready(identityB, isOffline: false))
    }

    @Test(arguments: [false, true])
    func signOutRequestedByAStaleTaskIsIgnoredWhenTheAccountIsBack(signsOutFirst: Bool) async throws {
        let harness = Harness()
        let lifecycle = harness.lifecycle
        let playback = harness.playback
        let rejected = Gate()
        var request: Task<Void, Never>?
        harness.playback.onStart = {
            guard let context = playback.context else { return }
            request = Task {
                await rejected.wait()
                lifecycle.requestSignOut(of: context)
            }
        }
        try await harness.started()
        if signsOutFirst {
            await lifecycle.signOut()
            harness.source.phase = .active(identityA, isOffline: false)
        } else {
            try await lifecycle.switchAccount(to: identityB.connectionID)
            try await lifecycle.switchAccount(to: identityA.connectionID)
        }
        #expect(await eventually { harness.log.entries.contains("library.seed(a)") })

        rejected.open()
        await request?.value
        // A no-op transition queued after the request, to wait for it.
        try await lifecycle.switchAccount(to: identityA.connectionID)

        #expect(harness.log.count(of: "accounts.logout") == (signsOutFirst ? 1 : 0))
        #expect(harness.lifecycle.gate == .ready(identityA, isOffline: false))
    }

    @Test func signOutRequestedBeforeTheSourceMovedOnLeavesTheNewAccountSignedIn() async throws {
        let harness = Harness()
        try await harness.started()
        let contextA = try #require(harness.playback.context)

        // Queued before the observation's reconcile, so it runs while the session is still A.
        harness.lifecycle.requestSignOut(of: contextA)
        harness.source.phase = .active(identityB, isOffline: false)
        #expect(await eventually { harness.log.entries.contains("library.seed(b)") })
        try await harness.lifecycle.switchAccount(to: identityB.connectionID)

        #expect(!harness.log.entries.contains("accounts.logout"))
        #expect(harness.lifecycle.gate == .ready(identityB, isOffline: false))
    }

    @Test func scopedSignOutDoesNotLogOutAnAccountPublishedDuringFlush() async throws {
        let harness = Harness()
        try await harness.started()
        let flushGate = Gate()
        harness.playback.flushGate = flushGate
        defer { flushGate.open() }

        harness.lifecycle.requestSignOut(of: try #require(harness.playback.context))
        #expect(
            await eventually {
                harness.log.entries.contains("playback.flush") && harness.clock.sleeperCount == 1
            })
        harness.source.publishUnobserved(.active(identityB, isOffline: false))
        flushGate.open()
        try await harness.lifecycle.switchAccount(to: identityB.connectionID)
        #expect(await eventually { harness.log.entries.contains("library.seed(b)") })

        #expect(!harness.log.entries.contains("accounts.logout"))
        #expect(harness.source.phase == .active(identityB, isOffline: false))
        #expect(harness.lifecycle.gate == .ready(identityB, isOffline: false))
    }

    /// A screen's sign-out checks after the flush that the source still shows the account.
    @Test(arguments: [false, true])
    func signOutDoesNotLogOutAnAccountPublishedDuringFlush(scoped: Bool) async throws {
        let harness = Harness()
        try await harness.started()
        let origin = try #require(harness.lifecycle.readySession)
        let flushGate = Gate()
        harness.playback.flushGate = flushGate
        defer { flushGate.open() }

        let signingOut = Task { await harness.lifecycle.signOut(of: scoped ? origin : nil) }
        #expect(
            await eventually {
                harness.log.entries.contains("playback.flush") && harness.clock.sleeperCount == 1
            })
        harness.source.publishUnobserved(.active(identityB, isOffline: false))
        flushGate.open()
        #expect(await signingOut.value == nil)
        try await harness.lifecycle.switchAccount(to: identityB.connectionID)
        #expect(await eventually { harness.log.entries.contains("library.seed(b)") })

        #expect(!harness.log.entries.contains("accounts.logout"))
        #expect(harness.source.phase == .active(identityB, isOffline: false))
        #expect(harness.lifecycle.gate == .ready(identityB, isOffline: false))
    }

    /// What the source does while an explicit sign-out's flush is held (#829).
    enum SourceDuringSignOutFlush: CaseIterable {
        case nothing
        /// The server rejects the session.
        case expires
        case expiresThenShowsAnotherAccount
        /// The same account signs in again, as if with identical tokens, after the expiry.
        case expiresThenSignsInAgain
        /// The same account signs in again without the lifecycle having seen an expiry.
        case signsInAgain
    }

    /// An explicit sign-out chosen from a running session keeps its intent through an expiry during
    /// the held flush, and signs out of nothing else: not another account, and not the same
    /// account signed in again. Participants still get `.signOut`.
    @Test(.timeLimit(.minutes(1)), arguments: SourceDuringSignOutFlush.allCases, [true, false])
    func explicitSignOutSurvivesSourceChangesDuringFlush(change: SourceDuringSignOutFlush, chosen: Bool) async throws {
        let harness = Harness()
        try await harness.started()
        let origin = try #require(harness.lifecycle.readySession)
        let flushGate = Gate()
        harness.playback.flushGate = flushGate
        defer { flushGate.open() }

        let signingOut = Task { await harness.lifecycle.signOut(of: chosen ? origin : nil) }
        try #require(
            await eventually { harness.log.entries.contains("playback.flush") && harness.clock.sleeperCount == 1 })
        let replacement = try makeClient()
        switch change {
        case .nothing: break
        case .expires: harness.source.expire()
        case .expiresThenShowsAnotherAccount:
            harness.source.expire()
            harness.source.phase = .active(identityB, isOffline: false)
        case .expiresThenSignsInAgain:
            harness.source.expire()
            harness.source.client = replacement
            harness.source.phase = .active(identityA, isOffline: false)
        case .signsInAgain:
            harness.source.client = replacement
            harness.source.phase = .active(identityA, isOffline: false)
        }
        flushGate.open()
        let url = await signingOut.value

        switch change {
        case .nothing:
            #expect(url == URL(string: "https://idp.example/logout"))
            #expect(harness.log.withoutFlushes == teardown("signOut") + ["accounts.logout"])
            #expect(harness.lifecycle.gate == .connect)
        case .expires:
            #expect(url == URL(string: "https://idp.example/logout/a"))
            #expect(harness.log.withoutFlushes == teardown("signOut") + ["accounts.logout(a)"])
            #expect(harness.lifecycle.gate == .connect)
        case .expiresThenShowsAnotherAccount:
            #expect(url == nil)
            try #require(await eventually { harness.log.entries.contains("library.seed(b)") })
            #expect(harness.log.withoutFlushes == teardown("signOut") + pipeline("b"))
            #expect(harness.lifecycle.gate == .ready(identityB, isOffline: false))
        case .expiresThenSignsInAgain, .signsInAgain:
            #expect(url == nil)
            try #require(await eventually { harness.log.entries.contains("library.seed(a)") })
            #expect(harness.log.withoutFlushes == teardown("signOut") + pipeline("a"))
            #expect(harness.lifecycle.gate == .ready(identityA, isOffline: false))
        }
        #expect(harness.misuse.entries.isEmpty)
    }

    /// A participant's request isn't an explicit sign-out chosen from a screen: an expiry during its
    /// flush ends the session without signing out of the connection, as before.
    @Test func requestedSignOutDoesNotSignOutAConnectionThatExpiredDuringItsFlush() async throws {
        let harness = Harness()
        try await harness.started()
        let flushGate = Gate()
        harness.playback.flushGate = flushGate
        defer { flushGate.open() }

        harness.lifecycle.requestSignOut(of: try #require(harness.playback.context))
        try #require(
            await eventually { harness.log.entries.contains("playback.flush") && harness.clock.sleeperCount == 1 })
        harness.source.expire()
        flushGate.open()
        // Signed out, so this only waits for the queue.
        await harness.lifecycle.signOut()

        #expect(harness.log.withoutFlushes == teardown("signOut"))
        #expect(harness.lifecycle.gate == .connect)
    }

    /// The tightening applies to a participant's request too: a replacement of the same account
    /// during its flush isn't signed out.
    @Test func requestedSignOutDoesNotSignOutAReplacementOfTheSameAccountDuringItsFlush() async throws {
        let harness = Harness()
        try await harness.started()
        let flushGate = Gate()
        harness.playback.flushGate = flushGate
        defer { flushGate.open() }

        harness.lifecycle.requestSignOut(of: try #require(harness.playback.context))
        try #require(
            await eventually { harness.log.entries.contains("playback.flush") && harness.clock.sleeperCount == 1 })
        harness.source.client = try makeClient()
        harness.source.phase = .active(identityA, isOffline: false)
        flushGate.open()
        try #require(await eventually { harness.log.entries.contains("library.seed(a)") })

        #expect(!harness.log.entries.contains { $0.hasPrefix("accounts.logout") })
        #expect(harness.lifecycle.gate == .ready(identityA, isOffline: false))
    }

    @Test func scopedSignOutProceedsWhileSourceIsRestoring() async throws {
        let harness = Harness()
        try await harness.started()
        let flushGate = Gate()
        harness.playback.flushGate = flushGate
        defer { flushGate.open() }

        harness.lifecycle.requestSignOut(of: try #require(harness.playback.context))
        #expect(
            await eventually {
                harness.log.entries.contains("playback.flush") && harness.clock.sleeperCount == 1
            })
        harness.source.publishUnobserved(.restoring)
        #expect(harness.source.phase == .restoring)
        flushGate.open()
        // Queue a transition after the request so its logout and teardown have completed.
        await harness.lifecycle.performAccountChange {}

        #expect(harness.log.count(of: "accounts.logout") == 1)
        #expect(harness.source.phase == .signedOut)
        #expect(harness.lifecycle.gate == .connect)
    }

    @Test func signOutRequestedAfterAnExpiryEndsTheSessionAsExpired() async throws {
        let harness = Harness()
        try await harness.started()

        harness.source.expireUnobserved()
        harness.lifecycle.requestSignOut(of: try #require(harness.playback.context))
        #expect(await eventually { harness.lifecycle.gate == .connect })
        // Signed out, so this only waits for the queue.
        await harness.lifecycle.signOut()

        #expect(harness.log.entries == teardown("expired"))
    }

    @Test func signOutRequestedDuringAnAccountChangeLeavesTheSignInAlone() async throws {
        let harness = Harness()
        try await harness.started()
        let lifecycle = harness.lifecycle
        let contextA = try #require(harness.playback.context)

        await lifecycle.performAccountChange {
            lifecycle.requestSignOut(of: contextA)
            // A nested change with no body waits for the queue, so the request runs first.
            await lifecycle.performAccountChange {}
            harness.source.phase = .active(identityB, isOffline: false)
        }
        #expect(await eventually { harness.log.entries.contains("library.seed(b)") })

        #expect(harness.log.withoutFlushes == teardown("switch") + pipeline("b"))
        #expect(harness.lifecycle.gate == .ready(identityB, isOffline: false))
    }

    @Test(arguments: ["switchAccount(to:)", "removeAccount(_:)", "performAccountChange(_:)"])
    func transitionFromInsideATransitionIsRejected(operation: String) async throws {
        let harness = Harness()
        let lifecycle = harness.lifecycle
        harness.playback.onStart = {
            switch operation {
            case "switchAccount(to:)": try? await lifecycle.switchAccount(to: identityB.connectionID)
            case "removeAccount(_:)": _ = try? await lifecycle.removeAccount(identityA.connectionID)
            default: await lifecycle.performAccountChange {}
            }
        }

        try await harness.started()
        try await lifecycle.switchAccount(to: identityA.connectionID)

        #expect(harness.misuse.entries == ["\(operation) was called from inside a session transition"])
        #expect(harness.log.entries.isEmpty)
        #expect(harness.lifecycle.gate == .ready(identityA, isOffline: false))
    }

    @Test func signOutKeepsAStoreUnavailableGate() async {
        let harness = Harness()
        harness.source.restoreError = StoreFailure()
        await harness.lifecycle.start()

        await harness.lifecycle.signOut()

        #expect(harness.lifecycle.gate == .storeUnavailable(SessionStoreError(StoreFailure())))
    }

    @Test func accountChangeDoesNotRecoverAfterRestoreFails() async {
        let harness = Harness()
        harness.source.restoreError = StoreFailure()
        await harness.lifecycle.start()

        await harness.lifecycle.performAccountChange {
            harness.source.phase = .active(identityB, isOffline: false)
        }

        #expect(harness.log.entries == ["accounts.restore"])
        #expect(harness.lifecycle.gate == .storeUnavailable(SessionStoreError(StoreFailure())))
    }

    // MARK: Switch

    @Test func switchEndsAccountACompletelyBeforeBConnects() async throws {
        let harness = Harness()
        try await harness.started()
        var gateDuringSwitch: AuthGate?
        harness.source.onSwitch = { gateDuringSwitch = harness.lifecycle.gate }

        try await harness.lifecycle.switchAccount(to: identityB.connectionID)
        #expect(await eventually { harness.log.entries.contains("library.seed(b)") })

        #expect(harness.log.flushes == allFlushes)
        #expect(harness.log.withoutFlushes == teardown("switch") + ["accounts.switch(b)"] + pipeline("b"))
        #expect(gateDuringSwitch == .switching(from: identityA))
        #expect(harness.lifecycle.gate == .ready(identityB, isOffline: false))
    }

    @Test func aTeardownCountsOnceEveryParticipantEndedBeforeTheNextSessionStarts() async throws {
        let harness = Harness()
        try await harness.started()
        var endedAsImagesEnd: Int?
        harness.images.onEnd = { endedAsImagesEnd = harness.lifecycle.endedSessions }
        var endedAtNextStart: Int?
        harness.images.onStart = { endedAtNextStart = harness.lifecycle.endedSessions }

        try await harness.lifecycle.switchAccount(to: identityB.connectionID)
        #expect(await eventually { harness.log.entries.contains("library.seed(b)") })

        // The images end before the library clears: not counted yet. The count comes before B starts.
        #expect(endedAsImagesEnd == 0)
        #expect(endedAtNextStart == 1)
        #expect(harness.lifecycle.endedSessions == 1)
    }

    @Test func accountChangesChosenFromAnAccountThatHasGoneDoNothing() async throws {
        let harness = Harness()
        try await harness.started()
        let fromA = try #require(harness.lifecycle.readySession)
        // A sign-out and a second switch chosen from A before the switch to B ended it.
        try await harness.lifecycle.switchAccount(to: identityB.connectionID, from: fromA)
        let url = await harness.lifecycle.signOut(of: fromA)
        try await harness.lifecycle.switchAccount(to: identityA.connectionID, from: fromA)
        #expect(await eventually { harness.log.entries.contains("library.seed(b)") })

        #expect(url == nil)
        #expect(harness.log.count(of: "accounts.switch(b)") == 1)
        #expect(harness.log.count(of: "accounts.switch(a)") == 0)
        #expect(harness.log.count(of: "accounts.logout") == 0)
        #expect(harness.lifecycle.gate == .ready(identityB, isOffline: false))
    }

    @Test func aSignInChosenFromAnAccountThatHasGoneDoesNothing() async throws {
        let harness = Harness()
        try await harness.started()
        let fromA = try #require(harness.lifecycle.readySession)
        // One window switches to B while another's add-server sheet signs in, both chosen from A.
        try await harness.lifecycle.switchAccount(to: identityB.connectionID, from: fromA)
        let ran = await harness.lifecycle.performAccountChange(from: fromA) { harness.log.record("sign-in") }
        #expect(await eventually { harness.log.entries.contains("library.seed(b)") })

        #expect(!ran)
        #expect(harness.log.count(of: "sign-in") == 0)
        #expect(harness.lifecycle.gate == .ready(identityB, isOffline: false))
        let fromB = try #require(harness.lifecycle.readySession)
        #expect(await harness.lifecycle.performAccountChange(from: fromB) { harness.log.record("sign-in") })
        #expect(harness.log.count(of: "sign-in") == 1)
    }

    /// The sign-in is queued, while the gate was still ready, behind a switch already running.
    @Test func aSignInQueuedBehindASwitchFromTheSameAccountDoesNothing() async throws {
        let harness = Harness()
        try await harness.started()
        let fromA = try #require(harness.lifecycle.readySession)
        let lifecycle = harness.lifecycle
        // Holds the switch while B's session starts, inside its transition.
        let held = Gate()
        harness.library.connectGate = held
        let switching = Task { try await lifecycle.switchAccount(to: identityB.connectionID, from: fromA) }
        #expect(await eventually { harness.log.entries.contains("library.connect(b)") })
        var submitted = false
        let change = Task {
            submitted = true
            // Queued before this task suspends.
            return await lifecycle.performAccountChange(from: fromA) { harness.log.record("sign-in") }
        }
        #expect(await eventually { submitted })

        held.open()
        try await switching.value
        #expect(await !change.value)
        #expect(await eventually { harness.log.entries.contains("library.seed(b)") })

        #expect(harness.log.count(of: "sign-in") == 0)
        #expect(harness.lifecycle.gate == .ready(identityB, isOffline: false))
    }

    /// A switch chosen from A doesn't take a sheet's sign-in ending A for an expiry.
    @Test func aSwitchQueuedDuringASignInFromTheSameAccountDoesNothing() async throws {
        let harness = Harness()
        try await harness.started()
        let fromA = try #require(harness.lifecycle.readySession)
        let lifecycle = harness.lifecycle
        let held = Gate()
        var signingIn = false
        var signedIn = false
        let change = Task {
            await lifecycle.performAccountChange(from: fromA) {
                signingIn = true
                await held.wait()
                harness.source.phase = .active(identityB, isOffline: false)
                signedIn = true
            }
        }
        #expect(await eventually { signingIn })

        try await lifecycle.switchAccount(to: identityB.connectionID, from: fromA)

        #expect(!signedIn)
        #expect(harness.log.count(of: "accounts.switch(b)") == 0)
        #expect(harness.lifecycle.gate == .switching(from: identityA))
        held.open()
        #expect(await change.value)
        #expect(await eventually { harness.log.entries.contains("library.seed(b)") })
        #expect(harness.log.withoutFlushes == teardown("switch") + pipeline("b"))
        #expect(harness.lifecycle.gate == .ready(identityB, isOffline: false))
    }

    @Test func aSwitchThatEndsSignedOutIsCounted() async throws {
        let harness = Harness()
        try await harness.started()
        let fromA = try #require(harness.lifecycle.readySession)
        try await harness.lifecycle.switchAccount(to: identityB.connectionID)
        #expect(await eventually { harness.log.entries.contains("library.seed(b)") })
        #expect(harness.lifecycle.signedOutSwitches == 0)

        #expect(harness.lifecycle.signedOutSwitchConnectionID == nil)

        harness.source.switchSignsOut = true
        try await harness.lifecycle.switchAccount(to: identityA.connectionID)

        #expect(harness.lifecycle.gate == .connect)
        #expect(harness.lifecycle.signedOutSwitches == 1)
        #expect(harness.lifecycle.signedOutSwitchConnectionID == identityA.connectionID)
    }

    /// Two switches chosen from A; the first ends A, then fails as B rejects its session.
    @Test func aSwitchChosenFromAnAccountAFailedSwitchEndedDoesNothing() async throws {
        let harness = Harness()
        try await harness.started()
        let fromA = try #require(harness.lifecycle.readySession)
        harness.source.switchSignsOut = true
        let other = UUID()

        try await harness.lifecycle.switchAccount(to: identityB.connectionID, from: fromA)
        #expect(harness.lifecycle.gate == .connect)
        try await harness.lifecycle.switchAccount(to: other, from: fromA)

        #expect(harness.log.count(of: "accounts.switch(b)") == 1)
        #expect(harness.log.count(of: "accounts.switch(?)") == 0)
        #expect(harness.lifecycle.gate == .connect)
        #expect(harness.lifecycle.signedOutSwitches == 1)
    }

    @Test func aSwitchChosenFromAnAccountThatExpiredStillRuns() async throws {
        let harness = Harness()
        try await harness.started()
        let fromA = try #require(harness.lifecycle.readySession)
        // A expires while the switch it was chosen from waits for its turn.
        harness.source.phase = .signedOut

        try await harness.lifecycle.switchAccount(to: identityB.connectionID, from: fromA)
        #expect(await eventually { harness.log.entries.contains("library.seed(b)") })

        #expect(harness.log.count(of: "accounts.switch(b)") == 1)
        #expect(harness.lifecycle.gate == .ready(identityB, isOffline: false))
    }

    /// After A expires, only the first switch from it runs, and the root learns why it failed.
    @Test func onlyTheFirstSwitchFromAnExpiredAccountRunsEvenIfItFails() async throws {
        let harness = Harness()
        try await harness.started()
        let fromA = try #require(harness.lifecycle.readySession)
        harness.source.phase = .signedOut
        harness.source.switchError = StoreFailure()

        await #expect(throws: StoreFailure.self) {
            try await harness.lifecycle.switchAccount(to: identityB.connectionID, from: fromA)
        }
        harness.source.switchError = nil
        try await harness.lifecycle.switchAccount(to: UUID(), from: fromA)

        #expect(harness.log.count(of: "accounts.switch(b)") == 1)
        #expect(harness.log.count(of: "accounts.switch(?)") == 0)
        #expect(harness.lifecycle.gate == .connect)
        #expect(harness.lifecycle.signedOutSwitches == 1)
        #expect(harness.lifecycle.signedOutSwitchError is StoreFailure)
    }

    /// A failed switch ends A and starts it again; A then expiring is still an expiry.
    @Test func aSwitchFromAnAccountThatRestartedThenExpiredStillRuns() async throws {
        let harness = Harness()
        try await harness.started()
        let fromA = try #require(harness.lifecycle.readySession)
        harness.source.switchError = StoreFailure()
        await #expect(throws: StoreFailure.self) {
            try await harness.lifecycle.switchAccount(to: identityB.connectionID, from: fromA)
        }
        #expect(await eventually { harness.log.entries.contains("library.seed(a)") })
        let fromRestartedA = try #require(harness.lifecycle.readySession)
        harness.source.switchError = nil
        harness.source.phase = .signedOut

        try await harness.lifecycle.switchAccount(to: identityB.connectionID, from: fromRestartedA)
        #expect(await eventually { harness.log.entries.contains("library.seed(b)") })

        #expect(harness.log.count(of: "accounts.switch(b)") == 2)
        #expect(harness.lifecycle.gate == .ready(identityB, isOffline: false))
    }

    /// A failed switch restarts A; changes chosen from A's first session do nothing.
    @Test func changesChosenFromAnAccountsEarlierSessionDoNothing() async throws {
        let harness = Harness()
        try await harness.started()
        let fromA = try #require(harness.lifecycle.readySession)
        harness.source.switchError = StoreFailure()
        await #expect(throws: StoreFailure.self) {
            try await harness.lifecycle.switchAccount(to: identityB.connectionID, from: fromA)
        }
        #expect(await eventually { harness.log.entries.contains("library.seed(a)") })
        harness.source.switchError = nil
        let restarted = try #require(harness.lifecycle.readySession)
        #expect(restarted.identity == fromA.identity && restarted != fromA)

        let url = await harness.lifecycle.signOut(of: fromA)
        try await harness.lifecycle.switchAccount(to: identityB.connectionID, from: fromA)
        let ran = await harness.lifecycle.performAccountChange(from: fromA) { harness.log.record("sign-in") }

        #expect(url == nil && !ran)
        #expect(harness.log.count(of: "accounts.logout") == 0)
        #expect(harness.log.count(of: "accounts.switch(b)") == 1)
        #expect(harness.log.count(of: "sign-in") == 0)
        #expect(harness.lifecycle.gate == .ready(identityA, isOffline: false))
        #expect(harness.lifecycle.readySession == restarted)
    }

    @Test func switchToTheActiveConnectionDoesNothing() async throws {
        let harness = Harness()
        try await harness.started()

        try await harness.lifecycle.switchAccount(to: identityA.connectionID)

        #expect(harness.log.entries.isEmpty)
        #expect(harness.lifecycle.gate == .ready(identityA, isOffline: false))
    }

    @Test func failedSwitchRestartsTheOldSession() async throws {
        let harness = Harness()
        try await harness.started()
        harness.source.switchError = StoreFailure()

        await #expect(throws: StoreFailure.self) {
            try await harness.lifecycle.switchAccount(to: identityB.connectionID)
        }
        #expect(await eventually { harness.log.entries.contains("library.seed(a)") })

        #expect(harness.log.withoutFlushes == teardown("switch") + ["accounts.switch(b)"] + pipeline("a"))
        #expect(harness.lifecycle.gate == .ready(identityA, isOffline: false))
    }

    @Test func switchThatSignsOutWithoutThrowingShowsConnect() async throws {
        let harness = Harness()
        try await harness.started()
        harness.source.switchSignsOut = true

        try await harness.lifecycle.switchAccount(to: identityB.connectionID)

        #expect(harness.log.withoutFlushes == teardown("switch") + ["accounts.switch(b)"])
        #expect(harness.lifecycle.gate == .connect)
    }

    @Test func identityChangedByTheSourceEndsTheOldSessionFirst() async throws {
        let harness = Harness()
        try await harness.started()

        harness.source.phase = .active(identityB, isOffline: false)
        #expect(await eventually { harness.log.entries.contains("library.seed(b)") })

        #expect(harness.log.entries == teardown("switch") + pipeline("b"))
        #expect(harness.lifecycle.gate == .ready(identityB, isOffline: false))
    }

    @Test(arguments: [true, false])
    func seedThatFinishesAfterTheSwitchIsDropped(newSeedFirst: Bool) async throws {
        let harness = Harness()
        let oldGate = Gate()
        let newGate = Gate()
        defer {
            oldGate.open()
            newGate.open()
        }
        harness.library.seedGate = oldGate
        await harness.lifecycle.start()
        try #require(await eventually { harness.log.entries.contains("library.fetchMe(a)") })

        // A captured oldGate before suspending; B must capture its own gate.
        harness.library.seedGate = newGate
        try await harness.lifecycle.switchAccount(to: identityB.connectionID)
        try #require(await eventually { harness.log.entries.contains("library.fetchMe(b)") })

        if newSeedFirst {
            newGate.open()
            try #require(await eventually { harness.log.entries.contains("library.seed(b)") })
            oldGate.open()
        } else {
            oldGate.open()
            try #require(await eventually { harness.log.entries.contains("library.seedDropped(a)") })
            newGate.open()
        }
        // Opening a gate only resumes its waiter; the other seed finishing is not a completion signal.
        try #require(await eventually { harness.log.entries.contains("library.seedDropped(a)") })
        try #require(await eventually { harness.log.entries.contains("library.seed(b)") })

        #expect(harness.log.entries.contains("library.seedDropped(a)"))
        #expect(!harness.log.entries.contains("library.seed(a)"))
    }

    // MARK: Account changes

    @Test func removingTheActiveAccountEndsItWithRemoved() async throws {
        let harness = Harness()
        try await harness.started()

        let url = try await harness.lifecycle.removeAccount(identityA.connectionID)

        #expect(harness.log.flushes == allFlushes)
        #expect(harness.log.withoutFlushes == teardown("removed") + ["accounts.remove(a)"])
        #expect(url == URL(string: "https://idp.example/logout"))
        #expect(harness.lifecycle.gate == .connect)
    }

    @Test func removingAnotherAccountLeavesTheSession() async throws {
        let harness = Harness()
        try await harness.started()

        try await harness.lifecycle.removeAccount(identityB.connectionID)

        #expect(harness.log.entries == ["accounts.remove(b)"])
        #expect(harness.lifecycle.gate == .ready(identityA, isOffline: false))
    }

    @Test func removingAnInactiveAccountLeavesTheSession() async throws {
        let harness = Harness()
        try await harness.started()
        let fromA = try #require(harness.lifecycle.readySession)

        try await harness.lifecycle.removeInactiveAccount(identityB.connectionID, from: fromA)

        #expect(harness.log.entries == ["accounts.remove(b)"])
        #expect(harness.lifecycle.gate == .ready(identityA, isOffline: false))
    }

    /// The removal is queued, while the gate was still ready, behind another window's switch to
    /// the same account; with or without the session it was chosen from.
    @Test(arguments: [false, true])
    func anInactiveRemovalQueuedBehindASwitchToItsAccountIsRefused(fromOrigin: Bool) async throws {
        let harness = Harness()
        try await harness.started()
        let fromA = try #require(harness.lifecycle.readySession)
        let lifecycle = harness.lifecycle
        // Holds the switch while B's session starts, inside its transition.
        let held = Gate()
        harness.library.connectGate = held
        let switching = Task { try await lifecycle.switchAccount(to: identityB.connectionID, from: fromA) }
        #expect(await eventually { harness.log.entries.contains("library.connect(b)") })
        var submitted = false
        let removal = Task { () -> (any Error)? in
            submitted = true
            do {
                // Queued before this task suspends.
                try await lifecycle.removeInactiveAccount(identityB.connectionID, from: fromOrigin ? fromA : nil)
                return nil
            } catch {
                return error
            }
        }
        #expect(await eventually { submitted })

        held.open()
        try await switching.value
        let error = await removal.value
        #expect(await eventually { harness.log.entries.contains("library.seed(b)") })

        let expected: AccountRemovalError = fromOrigin ? .originEnded : .active
        #expect(error as? AccountRemovalError == expected)
        #expect(harness.log.count(of: "accounts.remove(b)") == 0)
        #expect(harness.log.count(of: "accounts.logout") == 0)
        #expect(!harness.log.entries.contains("library.clear(removed)"))
        #expect(harness.source.phase == .active(identityB, isOffline: false))
        #expect(harness.lifecycle.gate == .ready(identityB, isOffline: false))
    }

    @Test func anInactiveRemovalChosenFromAnAccountThatHasGoneIsRefused() async throws {
        let harness = Harness()
        try await harness.started()
        let fromA = try #require(harness.lifecycle.readySession)
        try await harness.lifecycle.switchAccount(to: identityB.connectionID)
        #expect(await eventually { harness.log.entries.contains("library.seed(b)") })

        await #expect(throws: AccountRemovalError.originEnded) {
            try await harness.lifecycle.removeInactiveAccount(identityA.connectionID, from: fromA)
        }

        #expect(harness.log.count(of: "accounts.remove(a)") == 0)
        #expect(harness.lifecycle.gate == .ready(identityB, isOffline: false))
    }

    @Test func accountChangeEndsTheSessionThenStartsTheAccountThatSignedIn() async throws {
        let harness = Harness()
        try await harness.started()
        var gateDuringChange: AuthGate?

        await harness.lifecycle.performAccountChange {
            gateDuringChange = harness.lifecycle.gate
            harness.source.phase = .active(identityB, isOffline: false)
        }
        #expect(await eventually { harness.log.entries.contains("library.seed(b)") })

        #expect(harness.log.flushes == allFlushes)
        #expect(harness.log.withoutFlushes == teardown("switch") + pipeline("b"))
        #expect(gateDuringChange == .switching(from: identityA))
        #expect(harness.lifecycle.gate == .ready(identityB, isOffline: false))
    }

    @Test func accountChangeToTheSameIdentityWithANewClientRestartsIt() async throws {
        let harness = Harness(restoredClient: try makeClient())
        try await harness.started()
        let client = try makeClient()

        await harness.lifecycle.performAccountChange { await harness.source.reconnect(client: client) }
        #expect(await eventually { harness.log.entries.contains("library.seed(a)") })

        #expect(harness.log.withoutFlushes == teardown("switch") + pipeline("a"))
        #expect(harness.lifecycle.gate == .ready(identityA, isOffline: false))
    }

    @Test(arguments: [false, true])
    func accountChangeThatFailsRestartsTheSession(cancelled: Bool) async throws {
        let harness = Harness()
        try await harness.started()

        do {
            try await harness.lifecycle.performAccountChange {
                if cancelled { throw CancellationError() } else { throw StoreFailure() }
            }
            Issue.record("performAccountChange didn't rethrow")
        } catch {
            #expect(cancelled ? error is CancellationError : error is StoreFailure)
        }
        #expect(await eventually { harness.log.entries.contains("library.seed(a)") })

        #expect(harness.log.withoutFlushes == teardown("switch") + pipeline("a"))
        #expect(harness.lifecycle.gate == .ready(identityA, isOffline: false))
    }

    @Test func noSessionStartsUntilTheLastOverlappingAccountChangeFinishes() async throws {
        let harness = Harness()
        try await harness.started()
        let lifecycle = harness.lifecycle
        let firstGate = Gate()
        let secondGate = Gate()
        var secondEntered = false

        let first = Task {
            await lifecycle.performAccountChange {
                await firstGate.wait()
                harness.source.phase = .active(identityB, isOffline: false)
            }
        }
        #expect(await eventually { harness.lifecycle.gate == .switching(from: identityA) })
        let second = Task {
            await lifecycle.performAccountChange {
                secondEntered = true
                await secondGate.wait()
            }
        }
        #expect(await eventually { secondEntered })
        firstGate.open()
        await first.value
        for _ in 0..<50 { await Task.yield() }
        #expect(!harness.log.entries.contains("library.connect(b)"))
        #expect(harness.lifecycle.gate == .switching(from: identityA))

        secondGate.open()
        await second.value
        #expect(await eventually { harness.log.entries.contains("library.seed(b)") })

        #expect(harness.log.withoutFlushes == teardown("switch") + pipeline("b"))
        #expect(harness.lifecycle.gate == .ready(identityB, isOffline: false))
    }

    @Test func overlappingAccountChangesFollowTheAccountOnceBothFinish() async throws {
        let harness = Harness()
        try await harness.started()
        let lifecycle = harness.lifecycle
        let firstGate = Gate()
        let secondGate = Gate()
        var secondEntered = false

        let first = Task { await lifecycle.performAccountChange { await firstGate.wait() } }
        #expect(await eventually { harness.lifecycle.gate == .switching(from: identityA) })
        let second = Task {
            await lifecycle.performAccountChange {
                secondEntered = true
                await secondGate.wait()
                harness.source.phase = .active(identityB, isOffline: false)
            }
        }
        #expect(await eventually { secondEntered })
        firstGate.open()
        await first.value
        for _ in 0..<50 { await Task.yield() }
        #expect(!harness.log.entries.contains("library.connect(a)"))
        #expect(harness.lifecycle.gate == .switching(from: identityA))

        secondGate.open()
        await second.value
        #expect(await eventually { harness.log.entries.contains("library.seed(b)") })

        #expect(harness.log.withoutFlushes == teardown("switch") + pipeline("b"))
        #expect(harness.lifecycle.gate == .ready(identityB, isOffline: false))
    }

    // MARK: Expiry

    @Test func expiryTearsDownWithoutFlushingOrLoggingOut() async throws {
        let harness = Harness()
        try await harness.started()

        harness.source.expire()
        #expect(await eventually { harness.lifecycle.gate == .connect })

        #expect(harness.log.entries == teardown("expired"))
    }

    @Test func expiryWhileTheSessionStartsEndsItAsExpired() async {
        let harness = Harness()
        let connectGate = Gate()
        harness.library.connectGate = connectGate
        let start = Task { await harness.lifecycle.start() }
        #expect(await eventually { harness.log.entries.contains("library.connect(a)") })

        harness.source.expire()
        connectGate.open()
        await start.value
        #expect(await eventually { harness.lifecycle.gate == .connect })

        // Nothing after the library starts once the source left: only what started ends.
        #expect(harness.log.entries == ["accounts.restore", "library.connect(a)", "library.clear(expired)"])
    }

    @Test func expiryDuringASwitchFlushEndsTheOldSessionOnce() async throws {
        let harness = Harness()
        try await harness.started()
        let flushGate = Gate()
        harness.playback.flushGate = flushGate

        let switching = Task { try await harness.lifecycle.switchAccount(to: identityB.connectionID) }
        #expect(await eventually { harness.log.entries.contains("playback.flush") && harness.clock.sleeperCount == 1 })
        harness.source.expire()
        harness.clock.advance(by: .seconds(3))
        try await switching.value
        #expect(await eventually { harness.log.entries.contains("library.seed(b)") })

        #expect(harness.log.withoutFlushes == teardown("switch") + ["accounts.switch(b)"] + pipeline("b"))
        #expect(harness.lifecycle.gate == .ready(identityB, isOffline: false))
    }

    @Test(arguments: ["signOut", "switch", "remove", "removeOther"])
    func transitionAfterAnUnreconciledExpiryEndsAsExpiredWithoutFlushing(operation: String) async throws {
        let harness = Harness()
        try await harness.started()

        harness.source.expireUnobserved()
        let expected: [String]
        switch operation {
        case "signOut":
            await harness.lifecycle.signOut()
            // The source decides whether the connection the expiry ended has anything to sign out.
            expected = ["accounts.logout(a)"]
        case "switch":
            try await harness.lifecycle.switchAccount(to: identityB.connectionID)
            #expect(await eventually { harness.log.entries.contains("library.seed(b)") })
            expected = ["accounts.switch(b)"] + pipeline("b")
        case "remove":
            try await harness.lifecycle.removeAccount(identityA.connectionID)
            expected = ["accounts.remove(a)"]
        default:
            try await harness.lifecycle.removeAccount(identityB.connectionID)
            expected = ["accounts.remove(b)"]
        }

        #expect(harness.log.entries == teardown("expired") + expected)
        #expect(harness.lifecycle.gate == (operation == "switch" ? .ready(identityB, isOffline: false) : .connect))
    }

    @Test(arguments: ["signOut", "accountChange"])
    func transitionAfterTheSourceShowsAnotherAccountEndsTheOldSessionWithoutFlushing(operation: String) async throws {
        let harness = Harness()
        try await harness.started()

        harness.source.publishUnobserved(.active(identityB, isOffline: false))
        let expected: [String]
        if operation == "signOut" {
            await harness.lifecycle.signOut()
            expected = ["accounts.logout"]
        } else {
            await harness.lifecycle.performAccountChange {}
            #expect(await eventually { harness.log.entries.contains("library.seed(b)") })
            expected = pipeline("b")
        }

        #expect(harness.log.entries == teardown("switch") + expected)
    }

    @Test(arguments: [false, true])
    func selectingTheCachedAccountAfterTheSourceMovedOnSwitchesBack(expired: Bool) async throws {
        let harness = Harness()
        try await harness.started()

        if expired {
            harness.source.expireUnobserved()
        } else {
            harness.source.publishUnobserved(.active(identityB, isOffline: false))
        }
        try await harness.lifecycle.switchAccount(to: identityA.connectionID)
        #expect(await eventually { harness.log.entries.contains("library.seed(a)") })

        #expect(
            harness.log.entries == teardown(expired ? "expired" : "switch") + ["accounts.switch(a)"] + pipeline("a"))
        #expect(harness.source.phase == .active(identityA, isOffline: false))
        #expect(harness.lifecycle.gate == .ready(identityA, isOffline: false))
    }

    @Test(arguments: [false, true])
    func backgroundAfterTheSourceLeftTheSessionDoesNotFlush(expired: Bool) async throws {
        let harness = Harness()
        try await harness.started()

        if expired {
            harness.source.expireUnobserved()
        } else {
            harness.source.publishUnobserved(.active(identityB, isOffline: false))
        }
        await harness.lifecycle.handle(scenePhase: .background)
        // A transition queued after the background's reconcile, to wait for it.
        try await harness.lifecycle.removeAccount(UUID())
        #expect(await eventually { expired || harness.log.entries.contains("library.seed(b)") })

        #expect(harness.log.flushes.isEmpty)
        #expect(
            harness.log.entries.filter { $0 != "accounts.remove(?)" }
                == teardown(expired ? "expired" : "switch") + (expired ? [] : pipeline("b")))
        #expect(harness.lifecycle.gate == (expired ? .connect : .ready(identityB, isOffline: false)))
    }

    @Test func sourceThatExpiresDuringASwitchTeardownStartsNothing() async throws {
        let harness = Harness()
        try await harness.started()
        let endGate = Gate()
        harness.socket.endGate = endGate
        defer { endGate.open() }

        harness.source.phase = .active(identityB, isOffline: false)
        #expect(await eventually { harness.log.entries.contains("socket.end(switch)") })
        harness.source.expire()
        endGate.open()
        #expect(await eventually { harness.lifecycle.gate == .connect })
        // Signed out, so this only waits for the queue.
        await harness.lifecycle.signOut()

        #expect(harness.log.entries == ["socket.end(switch)", "socket.ended"] + teardown("switch").dropFirst())
        #expect(harness.lifecycle.gate == .connect)
    }

    @Test func expiryDuringAReconnectHookReconnectsNothingMore() async throws {
        let harness = Harness(restoredPhase: .active(identityA, isOffline: true))
        try await harness.started()
        let reconnectGate = Gate()
        harness.images.reconnectGate = reconnectGate

        let reconnect = Task { await harness.source.reconnect(client: try makeClient()) }
        #expect(await eventually { harness.log.entries.contains("images.reconnect(a)") })
        harness.source.expire()
        reconnectGate.open()
        try await reconnect.value
        #expect(await eventually { harness.lifecycle.gate == .connect })
        await harness.lifecycle.signOut()

        #expect(
            harness.log.entries == ["library.beginSeed(a)", "library.reconnect(a)", "images.reconnect(a)"]
                + teardown("expired"))
    }

    @Test(arguments: [false, true])
    func sourceDrivenTeardownMovesTheGateOffReadyBeforeItSuspends(expired: Bool) async throws {
        let harness = Harness()
        try await harness.started()
        let endGate = Gate()
        harness.socket.endGate = endGate
        defer { endGate.open() }

        if expired {
            harness.source.expire()
        } else {
            harness.source.phase = .active(identityB, isOffline: false)
        }
        #expect(await eventually { harness.log.entries.contains("socket.end(\(expired ? "expired" : "switch"))") })
        #expect(harness.lifecycle.gate == (expired ? .signingOut(from: identityA) : .switching(from: identityA)))

        endGate.open()
        let settled: AuthGate = expired ? .connect : .ready(identityB, isOffline: false)
        #expect(await eventually { harness.lifecycle.gate == settled })
    }

    @Test(arguments: [false, true])
    func switchingShowsUntilTheNextSessionHasStarted(explicit: Bool) async throws {
        let harness = Harness()
        try await harness.started()
        let connectGate = Gate()
        harness.library.connectGate = connectGate
        defer { connectGate.open() }

        let switching = Task {
            if explicit {
                try await harness.lifecycle.switchAccount(to: identityB.connectionID)
            } else {
                harness.source.phase = .active(identityB, isOffline: false)
            }
        }
        #expect(await eventually { harness.log.entries.contains("library.connect(b)") })
        #expect(harness.lifecycle.gate == .switching(from: identityA))

        connectGate.open()
        try await switching.value
        #expect(await eventually { harness.lifecycle.gate == .ready(identityB, isOffline: false) })
    }

    // MARK: Flush

    @Test func flushIsBoundedAndASlowParticipantDoesNotStarveTheOthers() async throws {
        let harness = Harness()
        try await harness.started()
        let flushGate = Gate()
        harness.playback.flushGate = flushGate
        defer { flushGate.open() }

        let signOut = Task { await harness.lifecycle.signOut() }
        #expect(
            await eventually {
                ["socket.flushed", "images.flushed", "library.flushed", "playback.flush"]
                    .allSatisfy(harness.log.entries.contains) && harness.clock.sleeperCount == 1
            })
        #expect(harness.lifecycle.gate == .signingOut(from: identityA))

        harness.clock.advance(by: .seconds(2))
        for _ in 0..<50 { await Task.yield() }
        #expect(harness.clock.sleeperCount == 1)
        #expect(!harness.log.entries.contains("playback.flushed"))
        #expect(!harness.log.entries.contains("playback.flushCancelled"))
        #expect(!harness.log.entries.contains("socket.end(signOut)"))

        harness.clock.advance(by: .seconds(1))
        _ = await signOut.value
        #expect(await eventually { harness.log.entries.contains("playback.flushCancelled") })

        #expect(!harness.log.entries.contains("playback.flushed"))
        #expect(harness.log.withoutFlushes == teardown("signOut") + ["accounts.logout"])
    }

    @Test func teardownSharesOneBudgetAndAHangingEndDoesNotBlockTheNextSession() async throws {
        let harness = Harness()
        try await harness.started()
        let socketGate = Gate()
        let playbackGate = Gate()
        harness.socket.endGate = socketGate
        harness.playback.endGate = playbackGate
        defer {
            socketGate.open()
            playbackGate.open()
        }

        let switching = Task { try await harness.lifecycle.switchAccount(to: identityB.connectionID) }
        #expect(
            await eventually { harness.log.entries.contains("socket.end(switch)") && harness.clock.sleeperCount == 1 })
        #expect(!harness.log.entries.contains("playback.end(switch)"))

        harness.clock.advance(by: .seconds(3))
        try await switching.value
        #expect(await eventually { harness.log.entries.contains("library.seed(b)") })
        #expect(await eventually { harness.log.entries.contains("playback.endCancelled") })

        let cancelled: Set = ["socket.endCancelled", "playback.endCancelled"]
        #expect(harness.log.entries.contains("socket.endCancelled"))
        #expect(
            harness.log.withoutFlushes.filter { !cancelled.contains($0) }
                == teardown("switch") + ["accounts.switch(b)"] + pipeline("b"))
        #expect(harness.clock.sleeperCount == 0)
    }

    @Test func backgroundFlushDuringASignOutFlushesBeforeEachEnd() async throws {
        let harness = Harness()
        try await harness.started()
        let flushGate = Gate()
        harness.playback.flushGate = flushGate

        let background = Task { await harness.lifecycle.handle(scenePhase: .background) }
        #expect(await eventually { harness.log.count(of: "playback.flush") == 1 })
        let signOut = Task { await harness.lifecycle.signOut() }
        #expect(await eventually { harness.log.count(of: "playback.flush") == 2 })
        flushGate.open()
        await background.value
        _ = await signOut.value
        await harness.lifecycle.handle(scenePhase: .background)

        let entries = harness.log.entries
        for name in ["socket", "playback", "images"] {
            let end = try #require(entries.firstIndex(of: "\(name).end(signOut)"))
            #expect(!entries[end...].contains { $0.hasPrefix("\(name).flush") })
        }
        #expect(harness.log.count(of: "playback.flushed") == 2)
        #expect(harness.log.withoutFlushes == teardown("signOut") + ["accounts.logout"])
    }

    @Test func backgroundFlushesTheSessionAndActiveDoesNot() async throws {
        let harness = Harness()
        try await harness.started()

        await harness.lifecycle.handle(scenePhase: .active)
        await harness.lifecycle.handle(scenePhase: .inactive)
        #expect(harness.log.entries.isEmpty)

        await harness.lifecycle.handle(scenePhase: .background)
        #expect(harness.log.flushes == allFlushes)
        #expect(harness.log.withoutFlushes.isEmpty)
        #expect(harness.lifecycle.gate == .ready(identityA, isOffline: false))
    }

    @Test func expiryCancelsABackgroundFlushBeforeEndHooksContinue() async throws {
        let harness = Harness()
        try await harness.started()
        let flushGate = Gate()
        let endGate = Gate()
        harness.playback.flushGate = flushGate
        harness.socket.endGate = endGate
        defer {
            flushGate.open()
            endGate.open()
        }

        let background = Task { await harness.lifecycle.handle(scenePhase: .background) }
        #expect(
            await eventually {
                harness.log.entries.contains("playback.flush") && harness.clock.sleeperCount == 1
            })
        harness.source.expire()
        #expect(
            await eventually {
                harness.log.entries.contains("socket.end(expired)")
                    && harness.log.entries.contains("playback.flushCancelled")
            })
        endGate.open()
        await background.value
        #expect(await eventually { harness.lifecycle.gate == .connect })

        #expect(harness.log.entries.contains("playback.flushCancelled"))
        #expect(harness.log.entries.contains("socket.end(expired)"))
    }

    @Test func backgroundWithoutASessionDoesNothing() async {
        let harness = Harness(restoredPhase: .signedOut)
        await harness.lifecycle.start()

        await harness.lifecycle.handle(scenePhase: .background)

        #expect(harness.log.entries == ["accounts.restore"])
    }

    // MARK: Gate

    @Test func gateIsLaunchingBeforeStart() {
        let harness = Harness()
        #expect(harness.lifecycle.gate == .launching)
    }

    @Test func gateGoesFromLaunchingToConnectWhenNothingIsRestored() async {
        let harness = Harness(restoredPhase: .signedOut)

        await harness.lifecycle.start()

        #expect(harness.lifecycle.gate == .connect)
        #expect(harness.log.entries == ["accounts.restore"])
    }

    @Test func gateGoesFromLaunchingToReadyOffline() async {
        let harness = Harness(restoredPhase: .active(identityA, isOffline: true))

        await harness.lifecycle.start()

        #expect(harness.lifecycle.gate == .ready(identityA, isOffline: true))
        #expect(harness.lifecycle.gate.identity?.snapshotKey == "nav.snapshot.AAAAAAAA-0000-0000-0000-000000000000.a")
    }

    @Test func gateGoesFromConnectToReadyWhenTheUserSignsIn() async {
        let harness = Harness(restoredPhase: .signedOut)
        await harness.lifecycle.start()

        harness.source.phase = .active(identityB, isOffline: false)
        #expect(await eventually { harness.log.entries.contains("library.seed(b)") })

        #expect(harness.lifecycle.gate == .ready(identityB, isOffline: false))
    }

    @Test func gateShowsStoreUnavailableWhenRestoreThrows() async {
        let harness = Harness()
        harness.source.restoreError = StoreFailure()

        await harness.lifecycle.start()

        #expect(harness.lifecycle.gate == .storeUnavailable(SessionStoreError(StoreFailure())))
        #expect(!harness.log.entries.contains { $0.hasPrefix("library") })
    }

    @Test func storeUnavailableLifecycleShowsTheError() async {
        let lifecycle = SessionLifecycle(storeUnavailable: StoreFailure())
        #expect(lifecycle.gate == .launching)

        await lifecycle.start()

        #expect(lifecycle.gate == .storeUnavailable(SessionStoreError(StoreFailure())))
    }

    @Test func storeErrorsOfDifferentTypesDiffer() {
        struct Other: Error, CustomStringConvertible {
            var description: String { "The store couldn't be opened." }
        }
        #expect(SessionStoreError(StoreFailure()) != SessionStoreError(Other()))
    }
}
