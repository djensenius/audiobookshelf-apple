import ABSAPI
import ABSCore
import ABSRealtime
import Foundation
import Testing

@testable import ABSAppModel

/// A pre-existing conformer need not implement the new status query.
private final class LegacyAttemptSocket: RealtimeConnecting {
    let id = UUID()
    let events = AsyncStream<RealtimeSocketEvent> { $0.finish() }
    func connect() async {}
    func disconnect(sendingFarewell: Bool) async {}
    func networkChanged() async {}
    func updateCredential(_ credential: ExternalCredentialSnapshot) async {}
    func isCurrentAttempt(_ id: UUID) -> Bool { id == self.id }
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct RealtimeBridgeTests {
    @Test func existingSocketConformersDefaultToRejectingSupersededAttempts() {
        let legacy = LegacyAttemptSocket()
        let socket: any RealtimeConnecting = legacy
        #expect(socket.attemptStatus(for: legacy.id) == .current)
        #expect(socket.attemptStatus(for: UUID()) == .superseded)
    }

    @Test func startBuildsTheSocketFromTheSessionClient() async throws {
        let harness = BridgeHarness()
        var configuration = try APIClientConfiguration(baseURL: URL(string: "https://abs.example/sub")!)
        try configuration.setCustomHeaders(["X-Proxy": "yes"])
        let client = APIClient(configuration: configuration, tokenProvider: FakeTokenProvider())

        let socket = try await harness.start(client: client)

        #expect(socket.configuration.serverAddress == URL(string: "https://abs.example/sub")!)
        #expect(socket.configuration.token == "t1")
        #expect(socket.configuration.customHeaders == ["X-Proxy": "yes"])
        #expect(harness.bridge.connectionState == .connecting)
    }

    @Test func offlineSessionOpensNoSocket() async throws {
        let harness = BridgeHarness()
        await harness.bridge.sessionDidStart(harness.context(client: try makeClient(), isOffline: true))
        await harness.bridge.sessionDidStart(harness.context(client: nil))

        // The offline paths return without starting a task, so no socket can appear later.
        #expect(harness.sockets.values.isEmpty)
        #expect(harness.bridge.connectionState == .idle)
    }

    @Test func connectionStateFollowsTheSocket() async throws {
        let harness = BridgeHarness()
        let socket = try await harness.start()
        let bridge = harness.bridge!

        await harness.send(.connected, on: socket)
        #expect(bridge.connectionState == .connecting)
        await harness.send(.initialized(RealtimeSession(userId: "a", username: "alice")), on: socket)
        #expect(bridge.connectionState == .connected)
        await harness.send(.disconnected(.transportClosed), on: socket)
        #expect(bridge.connectionState == .disconnected)
        await harness.send(.disconnected(.networkChanged), on: socket)
        #expect(bridge.connectionState == .connecting)

        await bridge.sessionWillEnd(.signOut)
        #expect(bridge.connectionState == .idle)
        #expect(socket.calls.values == ["connect", "disconnect"])
    }

    @Test func progressUpdatesOnlyApplyWhenNewer() async throws {
        let harness = BridgeHarness()
        let socket = try await harness.start()
        let cache = harness.cache
        cache.apply(MediaProgress(id: "p-book", libraryItemId: "book", currentTime: 10, lastUpdate: 100))

        await harness.send(progressUpdate("book", currentTime: 20, lastUpdate: 200), on: socket)
        #expect(cache.progress(libraryItemID: "book")?.currentTime == 20)

        // An echo of the same sync, a different value at the same time, older and undated
        // values all leave the cache alone.
        await harness.send(progressUpdate("book", currentTime: 20, lastUpdate: 200), on: socket)
        await harness.send(progressUpdate("book", currentTime: 25, lastUpdate: 200), on: socket)
        await harness.send(progressUpdate("book", currentTime: 5, lastUpdate: 150), on: socket)
        await harness.send(progressUpdate("book", currentTime: 6, lastUpdate: nil), on: socket)
        #expect(cache.progress(libraryItemID: "book")?.currentTime == 20)
        #expect(cache.progress(libraryItemID: "book")?.lastUpdate == 200)

        await harness.send(progressUpdate("show", episode: "e1", currentTime: 3, lastUpdate: 50), on: socket)
        #expect(cache.progress(libraryItemID: "show", episodeID: "e1")?.currentTime == 3)
    }

    /// A socket update still carrying an episode's earlier finish (a late echo of a replay's sync)
    /// is no new finish, so it can't confirm the replay's end to auto-advance; a later finish
    /// is (#554).
    @Test func aSocketUpdateWithTheSameFinishIsNoNewFinish() async throws {
        let harness = BridgeHarness()
        let socket = try await harness.start()
        let cache = harness.cache
        func update(currentTime: Double, finishedAt: Int, lastUpdate: Int) -> RealtimeEvent {
            .userItemProgressUpdated(
                UserItemProgressUpdate(
                    id: "p-show", sessionId: "remote", deviceDescription: nil,
                    progress: MediaProgress(
                        id: "p-show", libraryItemId: "show", episodeId: "e1", currentTime: currentTime,
                        isFinished: true, lastUpdate: lastUpdate, finishedAt: finishedAt)))
        }
        cache.apply(
            MediaProgress(
                id: "p-show", libraryItemId: "show", episodeId: "e1", currentTime: 60, isFinished: true,
                lastUpdate: 100, finishedAt: 100))
        var kinds: [ProgressChangeKind] = []
        cache.onChange = { _, _, kind in kinds.append(kind) }

        await harness.send(update(currentTime: 30, finishedAt: 100, lastUpdate: 200), on: socket)
        await harness.send(update(currentTime: 60, finishedAt: 300, lastUpdate: 300), on: socket)

        #expect(kinds == [.updated, .finished])
    }

    @Test func nothingIsAppliedAfterTheSessionEnds() async throws {
        let harness = BridgeHarness()
        let socket = try await harness.start()
        let bridge = harness.bridge!
        let users = Recorder<User>()
        bridge.onUserUpdated = { users.append($0) }

        // Queued before the end, but the reader can't run before `sessionWillEnd` starts: it
        // stops reading synchronously.
        socket.continuation.yield(progressUpdate("book", currentTime: 1, lastUpdate: 100))
        socket.continuation.yield(.userUpdated(User(id: "a", username: "alice")))
        await bridge.sessionWillEnd(.switch)

        // The reader finished before `sessionWillEnd` returned, so these are never read either.
        socket.continuation.yield(progressUpdate("book", currentTime: 2, lastUpdate: 200))
        socket.continuation.finish()

        #expect(bridge.readerTask == nil)
        #expect(harness.handled.values.isEmpty)
        #expect(users.values.isEmpty)
        #expect(harness.cache.progress(libraryItemID: "book") == nil)
        #expect(socket.calls.values == ["connect", "disconnect"])
    }

    @Test func authFailureRefreshesOncePerRejectedToken() async throws {
        let harness = BridgeHarness()
        let tokens = harness.defaultTokens
        tokens.refreshResults = [.success("t2"), .success("t2")]
        let gate = Gate()
        tokens.refreshGate = gate
        let socket = try await harness.start()
        let bridge = harness.bridge!

        // A second rejection of the same token while the refresh runs doesn't refresh again.
        await harness.send(.authFailed(message: "Token expired"), on: socket)
        await harness.send(.authFailed(message: "Token expired"), on: socket)
        #expect(bridge.connectionState == .authFailed)
        gate.open()
        await socket.calls.wait(for: "updateToken(t2)")
        #expect(tokens.refreshes.values == ["t1"])
        #expect(bridge.connectionState == .connecting)

        // Once the socket authenticated, the new token may be refreshed once too; the server
        // returns it unchanged.
        await harness.send(.initialized(RealtimeSession(userId: "a", username: "alice")), on: socket)
        await harness.send(.authFailed(message: nil), on: socket)
        await tokens.refreshes.wait(count: 2)
        await socket.calls.wait { $0.filter { $0 == "updateToken(t2)" }.count == 2 }

        // Rejected again, even after authenticating in between: no third refresh of that token.
        await harness.send(.initialized(RealtimeSession(userId: "a", username: "alice")), on: socket)
        await harness.send(.authFailed(message: nil), on: socket)
        await bridge.tokenTask?.value
        #expect(tokens.refreshes.values == ["t1", "t2"])
        #expect(socket.calls.count(of: "updateToken(t2)") == 2)
        #expect(bridge.connectionState == .authFailed)
    }

    @Test func delayedPriorAttemptFailureIsIgnoredAfterReconnect() async throws {
        let harness = BridgeHarness()
        let tokens = harness.defaultTokens
        tokens.refreshResults = [.success("t2")]
        let client = try makeClient()
        let socket = try await harness.start(client: client)
        let oldFailure = socket.continuation.capture(.authFailed(message: nil))

        await harness.bridge.sessionDidReconnect(harness.context(client: client))
        await socket.calls.wait(for: "updateToken(t1)")
        socket.continuation.yield(oldFailure)
        await harness.handled.wait(count: 1)
        #expect(tokens.refreshes.values.isEmpty)
        #expect(harness.bridge.connectionState == .connecting)

        await harness.send(.authFailed(message: nil), on: socket)
        await socket.calls.wait(for: "updateToken(t2)")
        #expect(tokens.refreshes.values == ["t1"])
        await harness.bridge.sessionWillEnd(.signOut)
    }

    @Test func failureDuringReconnectDoesNotCancelCredentialRead() async throws {
        let harness = BridgeHarness()
        let tokens = harness.defaultTokens
        tokens.refreshResults = [.success("t2")]
        let client = try makeClient()
        let socket = try await harness.start(client: client)
        let gate = Gate()
        tokens.readGate = gate
        await harness.bridge.sessionDidReconnect(harness.context(client: client))
        await tokens.reads.wait(count: 2)

        await harness.send(.authFailed(message: nil), on: socket)
        #expect(tokens.refreshes.values.isEmpty)
        gate.open()
        await socket.calls.wait(for: "updateToken(t1)")
        #expect(tokens.refreshes.values.isEmpty)
        await harness.bridge.sessionWillEnd(.signOut)
    }

    @Test func delayedDisconnectReconcilesOpeningButDropsOldProgress() async throws {
        let harness = BridgeHarness()
        let socket = try await harness.start()
        await harness.send(.initialized(RealtimeSession(userId: "a", username: "alice")), on: socket)
        let disconnected = socket.continuation.capture(.disconnected(.networkChanged))
        let progress = socket.continuation.capture(progressUpdate("book", currentTime: 2, lastUpdate: 100))
        let oldInit = socket.continuation.capture(.initialized(RealtimeSession(userId: "a", username: "alice")))

        await harness.bridge.networkChanged()
        let handled = harness.handled.values.count
        socket.continuation.yield(disconnected)
        socket.continuation.yield(progress)
        socket.continuation.yield(oldInit)
        await harness.handled.wait(count: handled + 3)
        #expect(harness.bridge.connectionState == .connecting)
        #expect(harness.cache.progress(libraryItemID: "book") == nil)
        await harness.send(progressUpdate("book", currentTime: 2, lastUpdate: 100), on: socket)
        #expect(harness.cache.progress(libraryItemID: "book")?.currentTime == 2)
        await harness.bridge.sessionWillEnd(.signOut)
    }

    @Test(arguments: [
        RealtimeDisconnectReason.transportClosed, .networkChanged, .tokenUpdated, .serverClosed, .pingTimeout,
        .connectError(message: nil),
    ])
    func staleDisconnectCannotOverrideNewInitialization(reason: RealtimeDisconnectReason) async throws {
        let harness = BridgeHarness()
        let socket = try await harness.start()
        await harness.send(.initialized(RealtimeSession(userId: "a", username: "alice")), on: socket)
        let stale = socket.continuation.capture(.disconnected(reason))
        await harness.bridge.networkChanged()
        await harness.send(.initialized(RealtimeSession(userId: "a", username: "alice")), on: socket)

        let handled = harness.handled.values.count
        socket.continuation.yield(stale)
        await harness.handled.wait(count: handled + 1)
        #expect(harness.bridge.connectionState == .connected)
        await harness.send(.disconnected(.transportClosed), on: socket)
        #expect(harness.bridge.connectionState == .disconnected)
        await harness.bridge.sessionWillEnd(.signOut)
        #expect(harness.bridge.connectionState == .idle)
    }

    @Test func staleDisconnectCannotOverrideANewerFailedAttempt() async throws {
        let harness = BridgeHarness()
        let socket = try await harness.start()
        await harness.send(.initialized(RealtimeSession(userId: "a", username: "alice")), on: socket)
        let stale = socket.continuation.capture(.disconnected(.networkChanged))
        await harness.bridge.networkChanged()
        await harness.send(.disconnected(.transportClosed), on: socket)
        #expect(harness.bridge.connectionState == .disconnected)

        let handled = harness.handled.values.count
        socket.continuation.yield(stale)
        await harness.handled.wait(count: handled + 1)
        #expect(harness.bridge.connectionState == .disconnected)
        await harness.bridge.sessionWillEnd(.signOut)
    }

    @Test func queuedOldTeardownAndReplacementFailureReconcileDisconnected() async throws {
        let harness = BridgeHarness()
        let socket = try await harness.start()
        let bridge = harness.bridge!
        await harness.send(.initialized(RealtimeSession(userId: "a", username: "alice")), on: socket)
        let old = socket.continuation.capture(.disconnected(.networkChanged))
        await bridge.networkChanged()
        let failure = socket.continuation.capture(.disconnected(.transportClosed))
        let states = Recorder<RealtimeConnectionState>()
        bridge.didHandle = { [weak bridge, handled = harness.handled] event in
            guard let bridge else { return }
            handled.append(event)
            states.append(bridge.connectionState)
        }

        // Both events wait until the replacement has failed. Only its own event can end the
        // formerly connected state; the stale teardown must not claim a replacement is opening.
        socket.continuation.yield(old)
        socket.continuation.yield(failure)
        await states.wait(count: 2)
        #expect(states.values == [.connected, .disconnected])

        await bridge.networkChanged()
        await harness.send(.initialized(RealtimeSession(userId: "a", username: "alice")), on: socket)
        socket.continuation.yield(failure)
        await states.wait(count: 4)
        #expect(bridge.connectionState == .connected)
        await bridge.sessionWillEnd(.signOut)
        #expect(bridge.connectionState == .idle)
    }

    @Test(arguments: ["connect", "transport", "timeout"])
    func realSocketQueuedDisconnectAfterFailedReplacement(kind: String) async throws {
        let transport = BridgeTransport()
        let clock = ManualClock()
        let sockets = Recorder<ForwardedSocket>()
        let handled = Recorder<RealtimeEvent>()
        let tokens = FakeTokenSource(current: "t1")
        let bridge = RealtimeBridge(
            progress: ProgressCache(),
            makeSocket: { configuration in
                let client = try SocketClient(configuration: configuration, transport: transport, clock: clock)
                let socket = ForwardedSocket(client)
                sockets.append(socket)
                return socket
            },
            makeTokenSource: { _ in tokens })
        bridge.didHandle = { handled.append($0) }
        let context = SessionContext(identity: identityA, client: try makeClient(), isOffline: false, sessionID: 1)
        var connections = transport.connections.makeAsyncIterator()
        var sleeps = clock.sleeps.makeAsyncIterator()
        await bridge.sessionDidStart(context)
        await sockets.wait(count: 1)
        let socket = try #require(sockets.values.first)
        var captured = socket.captured.makeAsyncIterator()
        let first = try #require(await connections.next())
        #expect(await sleeps.next() == .seconds(20))
        first.push(#"40{"sid":"first"}"#)
        first.push(#"42["init",{"userId":"a","username":"alice"}]"#)
        socket.requestNext()
        _ = await captured.next()
        socket.requestNext()
        _ = await captured.next()
        await handled.wait(count: 2)
        #expect(bridge.connectionState == .connected)

        if kind == "connect" { transport.failNextConnect() }
        await bridge.networkChanged()
        if kind != "connect" {
            let replacement = try #require(await connections.next())
            var closed = replacement.closed.makeAsyncIterator()
            #expect(await sleeps.next() == .seconds(20))
            if kind == "transport" {
                replacement.fail()
            } else {
                clock.advance(by: .seconds(20))
            }
            _ = await closed.next()
        }

        socket.requestNext()
        let old = try #require(await captured.next())
        #expect(old.event == .disconnected(.networkChanged))
        await handled.wait(count: 3)
        #expect(bridge.connectionState == .connected)
        socket.requestNext()
        let failure = try #require(await captured.next())
        #expect(failure.event == .disconnected(.transportClosed))
        #expect(failure.attemptID != nil && failure.attemptID != old.attemptID)
        await handled.wait(count: 4)
        #expect(bridge.connectionState == .disconnected)

        await bridge.networkChanged()
        let retry = try #require(await connections.next())
        retry.push(#"40{"sid":"retry"}"#)
        retry.push(#"42["init",{"userId":"a","username":"alice"}]"#)
        socket.requestNext()
        _ = await captured.next()
        socket.requestNext()
        _ = await captured.next()
        await handled.wait(count: 6)
        #expect(bridge.connectionState == .connected)
        socket.forward(failure)
        await handled.wait(count: 7)
        #expect(bridge.connectionState == .connected)
        await bridge.sessionWillEnd(.signOut)
        #expect(bridge.connectionState == .idle)
        socket.forward(failure)
        #expect(handled.values.count == 7)
    }

    @Test func staleAccountDataCannotReachTheCurrentAttempt() async throws {
        let harness = BridgeHarness()
        let socket = try await harness.start()
        let users = Recorder<User>()
        let changes = Recorder<LibraryChange>()
        harness.bridge.onUserUpdated = { users.append($0) }
        harness.bridge.onLibraryChange = { change, _ in changes.append(change) }
        let user = RealtimeEvent.userUpdated(User(id: "a", username: "alice"))
        let author = RealtimeEvent.authorChanged(.removed(id: "old-author", libraryID: "lib"))
        let progress = progressUpdate("book", currentTime: 2, lastUpdate: 100)
        let stale = [user, author, progress].map { socket.continuation.capture($0) }
        await harness.bridge.networkChanged()
        await harness.send(.initialized(RealtimeSession(userId: "a", username: "alice")), on: socket)

        let handled = harness.handled.values.count
        for event in stale { socket.continuation.yield(event) }
        await harness.handled.wait(count: handled + stale.count)
        #expect(users.values.isEmpty && changes.values.isEmpty)
        #expect(harness.cache.progress(libraryItemID: "book") == nil)
        #expect(harness.bridge.connectionState == .connected)

        await harness.send(user, on: socket)
        await harness.send(author, on: socket)
        await harness.send(progress, on: socket)
        #expect(users.values.count == 1 && changes.values.count == 1)
        #expect(harness.cache.progress(libraryItemID: "book")?.currentTime == 2)
        await harness.bridge.sessionWillEnd(.signOut)
    }

    @Test func eventsWithoutAttemptProvenanceCannotChangeStateOrData() async throws {
        let harness = BridgeHarness()
        let socket = try await harness.start()
        let users = Recorder<User>()
        let changes = Recorder<LibraryChange>()
        harness.bridge.onUserUpdated = { users.append($0) }
        harness.bridge.onLibraryChange = { change, _ in changes.append(change) }
        harness.defaultTokens.refreshResults = [.success("t2")]
        await harness.send(.initialized(RealtimeSession(userId: "a", username: "alice")), on: socket)
        let events: [RealtimeEvent] = [
            .connected,
            .initialized(RealtimeSession(userId: "a", username: "alice")),
            .disconnected(.transportClosed),
            .authFailed(message: nil),
            .userUpdated(User(id: "a", username: "alice")),
            .authorChanged(.removed(id: "old-author", libraryID: "lib")),
            progressUpdate("book", currentTime: 2, lastUpdate: 100),
        ]
        for event in events {
            let handled = harness.handled.values.count
            socket.continuation.yield(
                RealtimeSocketEvent(event: event, attemptID: nil, credential: socket.configuration.credential))
            await harness.handled.wait(count: handled + 1)
            #expect(harness.bridge.connectionState == .connected)
        }
        await harness.bridge.tokenTask?.value
        #expect(harness.defaultTokens.refreshes.values.isEmpty)
        #expect(users.values.isEmpty && changes.values.isEmpty)
        #expect(harness.cache.progress(libraryItemID: "book") == nil)
        await harness.bridge.sessionWillEnd(.signOut)
    }

    @Test(arguments: [false, true])
    func failureWithoutProvenIdentityNeverRefreshes(unknownSession: Bool) async throws {
        let harness = BridgeHarness()
        let socket = try await harness.start()
        let captured = socket.continuation.capture(.authFailed(message: nil))
        let credential =
            unknownSession
            ? ExternalCredentialSnapshot(accessToken: "t1", sessionInstanceID: nil) : nil
        socket.continuation.yield(
            RealtimeSocketEvent(event: captured.event, attemptID: captured.attemptID, credential: credential))
        await harness.handled.wait(count: 1)
        await harness.bridge.networkChanged()
        #expect(harness.defaultTokens.refreshes.values.isEmpty)
        #expect(socket.calls.values == ["connect", "networkChanged"])
        await harness.bridge.sessionWillEnd(.signOut)
    }

    @Test func aSocketThatRejectsEveryTokenGetsOneRefreshPerStreak() async throws {
        let harness = BridgeHarness()
        let tokens = harness.defaultTokens
        tokens.refreshResults = [.success("t2"), .success("t3"), .success("t4")]
        let socket = try await harness.start()
        let bridge = harness.bridge!

        await harness.send(.authFailed(message: nil), on: socket)
        await socket.calls.wait(for: "updateToken(t2)")
        // The refreshed token is rejected too: no refresh until something changes.
        await harness.send(.authFailed(message: nil), on: socket)
        await bridge.tokenTask?.value
        #expect(tokens.refreshes.values == ["t1"])
        #expect(socket.calls.values == ["connect", "updateToken(t2)"])
        #expect(bridge.connectionState == .authFailed)

        // A network change retries once more, then the bridge waits again.
        await bridge.networkChanged()
        await socket.calls.wait(for: "updateToken(t3)")
        await harness.send(.authFailed(message: nil), on: socket)
        await bridge.tokenTask?.value
        #expect(tokens.refreshes.values == ["t1", "t2"])
        #expect(!socket.calls.values.contains("updateToken(t4)"))
        #expect(bridge.connectionState == .authFailed)
    }

    @Test func expiredSessionStopsTheBridgeWithoutAFarewell() async throws {
        let harness = BridgeHarness()
        harness.defaultTokens.refreshResults = [.failure(APIError.sessionExpired)]
        let socket = try await harness.start()
        let bridge = harness.bridge!
        await harness.send(.connected, on: socket)
        let handledBefore = harness.handled.values.count
        // Queued just as the bridge stops, so the reader can still find it in the stream.
        bridge.willDetach = {
            socket.continuation.yield(progressUpdate("book", currentTime: 1, lastUpdate: 100))
        }

        socket.continuation.yield(.authFailed(message: "Token expired"))
        await socket.calls.wait(for: "disconnect(noFarewell)")

        // Only the auth failure was handled; the reader had finished before the disconnect.
        #expect(harness.handled.values.count == handledBefore + 1)
        #expect(harness.cache.progress(libraryItemID: "book") == nil)
        #expect(bridge.connectionState == .idle)
        #expect(bridge.readerTask == nil)
        #expect(socket.calls.values == ["connect", "disconnect(noFarewell)"])
    }

    @Test func expiredSessionEndSendsNoFarewell() async throws {
        let harness = BridgeHarness()
        let socket = try await harness.start()

        await harness.bridge.sessionWillEnd(.expired)

        #expect(socket.calls.values == ["connect", "disconnect(noFarewell)"])
    }

    @Test func networkChangeRetriesAFailedRefresh() async throws {
        let harness = BridgeHarness()
        let tokens = harness.defaultTokens
        tokens.refreshResults = [.failure(APIError.timedOut), .success("t2")]
        let socket = try await harness.start()
        let bridge = harness.bridge!

        await harness.send(.authFailed(message: nil), on: socket)
        await bridge.tokenTask?.value
        #expect(bridge.connectionState == .authFailed)
        #expect(socket.calls.values == ["connect"])
        // The socket still delivers updates.
        await harness.send(progressUpdate("book", currentTime: 1, lastUpdate: 100), on: socket)
        #expect(harness.cache.progress(libraryItemID: "book")?.currentTime == 1)

        await bridge.networkChanged()
        await socket.calls.wait(for: "updateToken(t2)")
        #expect(tokens.refreshes.values == ["t1", "t1"])
        // The refreshed token reconnects the halted socket; no network change is passed on.
        #expect(socket.calls.values == ["connect", "updateToken(t2)"])
    }

    @Test func explicitRecoveryRefreshesATokenTheServerReturnedUnchanged() async throws {
        let harness = BridgeHarness()
        let tokens = harness.defaultTokens
        tokens.refreshResults = [.success("t1")]
        let socket = try await harness.start()
        let bridge = harness.bridge!
        await harness.send(.authFailed(message: nil), on: socket)
        await socket.calls.wait(for: "updateToken(t1)")
        await harness.send(.authFailed(message: nil), on: socket)
        await bridge.tokenTask?.value
        #expect(tokens.refreshes.values == ["t1"])

        // A network change refreshes the same token again and reconnects with it.
        await bridge.networkChanged()
        await socket.calls.wait { $0.filter { $0 == "updateToken(t1)" }.count == 2 }
        #expect(tokens.refreshes.values == ["t1", "t1"])
        #expect(!socket.calls.values.contains("networkChanged"))
        // Rejected again: the automatic guard still holds.
        await harness.send(.authFailed(message: nil), on: socket)
        await bridge.tokenTask?.value
        #expect(tokens.refreshes.values == ["t1", "t1"])

        // So does a reconnect: it resends the token, and its rejection is refreshed again.
        let client = try makeClient()
        harness.tokenSources[ObjectIdentifier(client)] = tokens
        await bridge.sessionDidReconnect(harness.context(client: client))
        await socket.calls.wait { $0.filter { $0 == "updateToken(t1)" }.count == 3 }
        await harness.send(.authFailed(message: nil), on: socket)
        await socket.calls.wait { $0.filter { $0 == "updateToken(t1)" }.count == 4 }
        #expect(tokens.refreshes.values == ["t1", "t1", "t1"])
    }

    @Test func reconnectAfterAFailedRefreshRefreshesTheSameTokenAgain() async throws {
        let harness = BridgeHarness()
        let tokens = harness.defaultTokens
        tokens.refreshResults = [.failure(APIError.timedOut), .success("t2")]
        let socket = try await harness.start()
        let bridge = harness.bridge!
        await harness.send(.authFailed(message: nil), on: socket)
        await bridge.tokenTask?.value

        // The reconnect resends the same, still stored, token.
        let client = try makeClient()
        harness.tokenSources[ObjectIdentifier(client)] = tokens
        await bridge.sessionDidReconnect(harness.context(client: client))
        await socket.calls.wait(for: "updateToken(t1)")
        await harness.send(.authFailed(message: nil), on: socket)
        await socket.calls.wait(for: "updateToken(t2)")

        #expect(tokens.refreshes.values == ["t1", "t1"])
    }

    @Test func reconnectSwapsTheToken() async throws {
        let harness = BridgeHarness()
        let socket = try await harness.start()

        let newClient = try makeClient()
        harness.tokenSources[ObjectIdentifier(newClient)] = FakeTokenSource(current: "t9")
        await harness.bridge.sessionDidReconnect(harness.context(client: newClient))
        await socket.calls.wait(for: "updateToken(t9)")

        #expect(harness.sockets.values.count == 1)
        #expect(harness.bridge.connectionState == .connecting)
    }

    @Test func reconnectDoesNotEquateUnknownIdentitiesWithTheSameToken() async throws {
        let harness = BridgeHarness()
        harness.defaultTokens.sessionInstanceID = nil
        let client = try makeClient()
        let socket = try await harness.start(client: client)
        await harness.send(.initialized(RealtimeSession(userId: "a", username: "alice")), on: socket)

        await harness.bridge.sessionDidReconnect(harness.context(client: client))
        await socket.calls.wait(for: "updateToken(t1)")
        #expect(harness.bridge.connectionState == .connecting)
        await harness.bridge.sessionWillEnd(.signOut)
    }

    @Test func reconnectSupersedesARefreshInFlight() async throws {
        let harness = BridgeHarness()
        let tokens = harness.defaultTokens
        tokens.refreshResults = [.failure(APIError.sessionExpired)]
        let gate = Gate()
        tokens.refreshGate = gate
        let socket = try await harness.start()
        let bridge = harness.bridge!
        await harness.send(.authFailed(message: nil), on: socket)
        await tokens.refreshes.wait(count: 1)
        let refresh = bridge.tokenTask

        let newClient = try makeClient()
        harness.tokenSources[ObjectIdentifier(newClient)] = FakeTokenSource(current: "t5")
        await bridge.sessionDidReconnect(harness.context(client: newClient))
        await socket.calls.wait(for: "updateToken(t5)")
        // The old client's refresh then reports an expired session: it no longer counts.
        gate.open()
        await refresh?.value

        #expect(socket.calls.values == ["connect", "updateToken(t5)"])
        #expect(bridge.readerTask != nil)
        #expect(bridge.connectionState == .connecting)
    }

    @Test func reconnectWithoutAUsableTokenClosesTheSocket() async throws {
        let harness = BridgeHarness()
        let socket = try await harness.start()
        let bridge = harness.bridge!
        await harness.send(.initialized(RealtimeSession(userId: "a", username: "alice")), on: socket)
        #expect(bridge.connectionState == .connected)

        let expired = FakeTokenSource(current: "t1")
        expired.readError = APIError.sessionExpired
        let client = try makeClient()
        harness.tokenSources[ObjectIdentifier(client)] = expired
        await bridge.sessionDidReconnect(harness.context(client: client))
        let task = bridge.tokenTask
        await task?.value

        #expect(socket.calls.values == ["connect", "disconnect(noFarewell)"])
        #expect(bridge.readerTask == nil)
        #expect(bridge.connectionState == .idle)

        // A later reconnect with a token opens a new socket.
        let next = try makeClient()
        harness.tokenSources[ObjectIdentifier(next)] = FakeTokenSource(current: "t9")
        await bridge.sessionDidReconnect(harness.context(client: next))
        await harness.sockets.wait(count: 2)
        #expect(harness.sockets.values.map(\.configuration.token) == ["t1", "t9"])
    }

    @Test func aTokenThatExpiredAndCouldNotBeRefreshedOpensNoSocket() async throws {
        let harness = BridgeHarness()
        // APIClient returns a still-valid token itself after a transient failure; an error
        // means the stored token can't be used.
        harness.defaultTokens.readError = APIError.timedOut
        await harness.bridge.sessionDidStart(harness.context(client: try makeClient()))
        await harness.bridge.startTask?.value

        #expect(harness.sockets.values.isEmpty)
        #expect(harness.bridge.connectionState == .idle)
    }

    @Test func startWithoutATokenStaysIdleUntilAReconnect() async throws {
        let harness = BridgeHarness()
        harness.defaultTokens.current = nil
        await harness.bridge.sessionDidStart(harness.context(client: try makeClient()))
        await harness.bridge.startTask?.value
        #expect(harness.sockets.values.isEmpty)
        #expect(harness.bridge.connectionState == .idle)

        let client = try makeClient()
        harness.tokenSources[ObjectIdentifier(client)] = FakeTokenSource(current: "t9")
        await harness.bridge.sessionDidReconnect(harness.context(client: client))
        await harness.sockets.wait(count: 1)
        #expect(harness.sockets.values[0].configuration.token == "t9")
    }

    @Test func reconnectAfterAnOfflineStartOpensTheSocket() async throws {
        let harness = BridgeHarness()
        let client = try makeClient()
        await harness.bridge.sessionDidStart(harness.context(client: client, isOffline: true))
        #expect(harness.sockets.values.isEmpty)

        await harness.bridge.sessionDidReconnect(harness.context(client: client))
        await harness.sockets.wait(count: 1)
        await harness.sockets.values[0].calls.wait(for: "connect")
        #expect(harness.sockets.values[0].configuration.token == "t1")
    }

    @Test func reconnectWhileTheFirstStartIsOpeningUsesTheNewClient() async throws {
        let harness = BridgeHarness()
        let gate = Gate()
        harness.defaultTokens.readGate = gate
        await harness.bridge.sessionDidStart(harness.context(client: try makeClient()))
        await harness.defaultTokens.reads.wait(count: 1)
        let firstStart = harness.bridge.startTask

        let client = try makeClient()
        harness.tokenSources[ObjectIdentifier(client)] = FakeTokenSource(current: "t7")
        await harness.bridge.sessionDidReconnect(harness.context(client: client))
        await harness.sockets.wait(count: 1)
        gate.open()
        await firstStart?.value

        #expect(harness.sockets.values.map(\.configuration.token) == ["t7"])
    }

    @Test func endWhileTheStartIsHeldOpensNoSocket() async throws {
        let harness = BridgeHarness()
        let gate = Gate()
        harness.defaultTokens.readGate = gate
        await harness.bridge.sessionDidStart(harness.context(client: try makeClient()))
        await harness.defaultTokens.reads.wait(count: 1)
        let start = harness.bridge.startTask

        await harness.bridge.sessionWillEnd(.signOut)
        gate.open()
        await start?.value

        #expect(harness.sockets.values.isEmpty)
        #expect(harness.bridge.connectionState == .idle)
    }

    @Test func networkChangesPassThrough() async throws {
        let harness = BridgeHarness()
        let socket = try await harness.start()

        await harness.bridge.networkChanged()

        #expect(socket.calls.values == ["connect", "networkChanged"])
    }

    @Test func userUpdatesReachTheHookOnlyForTheSessionUser() async throws {
        let harness = BridgeHarness()
        let socket = try await harness.start()
        let users = Recorder<User>()
        harness.bridge.onUserUpdated = { users.append($0) }
        let progress = MediaProgress(id: "p-book", libraryItemId: "book", currentTime: 5, lastUpdate: 100)

        await harness.send(.userUpdated(User(id: "b", username: "bob")), on: socket)
        await harness.send(.userUpdated(User(id: "a", username: "alice", mediaProgress: [progress])), on: socket)

        #expect(users.values.map(\.username) == ["alice"])
        // `user_updated` never seeds the cache.
        #expect(harness.cache.progress(libraryItemID: "book") == nil)
    }

    @Test func authorChangesReachTheHookWithTheSessionAccount() async throws {
        let harness = BridgeHarness()
        let socket = try await harness.start()
        let changes = Recorder<LibraryChange>()
        let keys = Recorder<LibraryConnectionKey>()
        harness.bridge.onLibraryChange = {
            changes.append($0)
            keys.append($1)
        }
        let author = Author(id: "au-1", name: "Le Guin", libraryId: "lib-1")

        await harness.send(.authorChanged(.added(author, libraryID: "lib-1")), on: socket)
        await harness.send(.authorChanged(.updated(author, libraryID: "lib-1")), on: socket)
        await harness.send(.authorChanged(.removed(id: "au-1", libraryID: "lib-1")), on: socket)

        #expect(
            changes.values == [
                .author(.added(author, libraryID: "lib-1")), .author(.updated(author, libraryID: "lib-1")),
                .author(.removed(id: "au-1", libraryID: "lib-1")),
            ])
        #expect(
            keys.values
                == Array(repeating: LibraryConnectionKey(connectionID: identityA.connectionID, userID: "a"), count: 3))
    }

    @Test func groupChangesReachTheHookWithTheirOwner() async throws {
        let harness = BridgeHarness()
        let socket = try await harness.start()
        let changes = Recorder<LibraryChange>()
        harness.bridge.onLibraryChange = { change, _ in changes.append(change) }
        let collection = LibraryCollection(id: "col-1", libraryId: "lib-1", name: "Classics")
        let playlist = Playlist(id: "pl-1", libraryId: "lib-1", userId: "a", name: "Road trip")

        await harness.send(.collectionChanged(.updated(collection, libraryID: "lib-1")), on: socket)
        await harness.send(.playlistChanged(.added(playlist, libraryID: "lib-1"), userID: "a"), on: socket)
        await harness.send(.playlistChanged(.removed(id: "pl-1", libraryID: "lib-1"), userID: "z"), on: socket)

        #expect(
            changes.values == [
                .collection(.updated(collection, libraryID: "lib-1")),
                .playlist(.added(playlist, libraryID: "lib-1"), userID: "a"),
                .playlist(.removed(id: "pl-1", libraryID: "lib-1"), userID: "z"),
            ])
    }

    @Test func rssFeedChangesReachTheHookWithTheSessionAccount() async throws {
        let harness = BridgeHarness()
        let socket = try await harness.start()
        let changes = Recorder<RssFeedChange>()
        let keys = Recorder<LibraryConnectionKey>()
        harness.bridge.onRssFeedChange = {
            changes.append($0)
            keys.append($1)
        }
        let feed = RssFeed(id: "feed-1", entityType: "libraryItem", entityId: "li-1", feedUrl: "/feed/li-1")

        await harness.send(.rssFeedChanged(.opened(feed)), on: socket)
        await harness.send(.rssFeedChanged(.closed(feed)), on: socket)

        #expect(changes.values == [.opened(feed), .closed(feed)])
        #expect(
            keys.values
                == Array(repeating: LibraryConnectionKey(connectionID: identityA.connectionID, userID: "a"), count: 2))
    }

    @Test func authorChangesOfAStaleSessionNeverReachTheHook() async throws {
        let harness = BridgeHarness()
        let first = try await harness.start()
        let bridge = harness.bridge!
        let changes = Recorder<LibraryConnectionKey>()
        bridge.onLibraryChange = { changes.append($1) }
        let removal = RealtimeEvent.authorChanged(.removed(id: "au-1", libraryID: "lib-1"))

        // Queued on the first account's socket, then the session switches.
        first.continuation.yield(removal)
        await bridge.sessionDidStart(harness.context(identityB, client: try makeClient()))
        first.continuation.yield(removal)
        first.continuation.finish()
        await harness.sockets.wait(count: 2)
        let second = harness.sockets.values[1]
        await second.calls.wait(for: "connect")

        await harness.send(removal, on: second)
        #expect(changes.values == [LibraryConnectionKey(connectionID: identityB.connectionID, userID: "b")])

        second.continuation.yield(removal)
        await bridge.sessionWillEnd(.signOut)
        second.continuation.yield(removal)
        second.continuation.finish()
        #expect(changes.values.count == 1)
    }

    @Test func echoesOfThisDevicesPlaybackAreSkipped() async throws {
        let harness = BridgeHarness()
        let socket = try await harness.start()
        let bridge = harness.bridge!
        bridge.playbackSnapshot = {
            RealtimePlaybackSnapshot(
                libraryItemID: "book", playbackSessionID: "local", isPlaying: true, currentTime: 60)
        }
        // Local progress stamped with the device clock, behind the server's.
        harness.cache.apply(MediaProgress(id: "p-book", libraryItemId: "book", currentTime: 60, lastUpdate: 1_000))

        // The echo of an earlier sync carries a later server time but an older position.
        await harness.send(progressUpdate("book", currentTime: 50, lastUpdate: 5_000, sessionID: "local"), on: socket)
        #expect(harness.cache.progress(libraryItemID: "book")?.currentTime == 60)

        // The same session's progress for another item isn't an echo of the open one.
        await harness.send(progressUpdate("other", currentTime: 5, lastUpdate: 5_000, sessionID: "local"), on: socket)
        #expect(harness.cache.progress(libraryItemID: "other")?.currentTime == 5)

        // Another session's newer progress still lands.
        await harness.send(progressUpdate("book", currentTime: 70, lastUpdate: 6_000, sessionID: "web"), on: socket)
        #expect(harness.cache.progress(libraryItemID: "book")?.currentTime == 70)

        // An echo that finishes the item (the server's auto-finish) goes through.
        await harness.send(
            progressUpdate("book", currentTime: 100, isFinished: true, lastUpdate: 7_000, sessionID: "local"),
            on: socket)
        #expect(harness.cache.progress(libraryItemID: "book")?.isFinished == true)
        #expect(harness.cache.progress(libraryItemID: "book")?.currentTime == 100)
    }

    @Test func remoteProgressOffersAJumpOnlyToThePausedPlayer() async throws {
        let harness = BridgeHarness()
        let socket = try await harness.start()
        let bridge = harness.bridge!
        let offers = Recorder<UserItemProgressUpdate>()
        bridge.onRemoteProgress = { offers.append($0) }
        let player = PlayerBox(
            RealtimePlaybackSnapshot(
                libraryItemID: "book", playbackSessionID: "local", isPlaying: false, currentTime: 10))
        bridge.playbackSnapshot = { player.snapshot }

        // Another session's progress for the paused item.
        await harness.send(progressUpdate("book", currentTime: 30, lastUpdate: 100, sessionID: "remote"), on: socket)
        #expect(offers.values.map(\.progress.currentTime) == [30])
        #expect(offers.values.first?.sessionId == "remote")

        // Unlike the legacy app, progress older than the cached one offers no jump backwards.
        await harness.send(progressUpdate("book", currentTime: 20, lastUpdate: 90), on: socket)
        #expect(offers.values.map(\.progress.currentTime) == [30])
        #expect(harness.cache.progress(libraryItemID: "book")?.currentTime == 30)

        // Not for this device's own session, a position within a second of the player's (an
        // ebook or finished change), another item or episode, while playing or with no player.
        await harness.send(progressUpdate("book", currentTime: 31, lastUpdate: 101, sessionID: "local"), on: socket)
        await harness.send(progressUpdate("book", currentTime: 10.5, lastUpdate: 103), on: socket)
        await harness.send(progressUpdate("book", currentTime: 9.2, lastUpdate: 104), on: socket)
        await harness.send(progressUpdate("other", currentTime: 1, lastUpdate: 200), on: socket)
        await harness.send(progressUpdate("book", episode: "e1", currentTime: 1, lastUpdate: 200), on: socket)
        player.snapshot?.isPlaying = true
        await harness.send(progressUpdate("book", currentTime: 40, lastUpdate: 300), on: socket)
        player.snapshot = nil
        await harness.send(progressUpdate("book", currentTime: 50, lastUpdate: 400), on: socket)

        #expect(offers.values.map(\.progress.currentTime) == [30])
        #expect(harness.cache.progress(libraryItemID: "book")?.currentTime == 50)
    }

    @Test func progressAlreadyFetchedIntoTheCacheIsStillOffered() async throws {
        let harness = BridgeHarness()
        let socket = try await harness.start()
        let bridge = harness.bridge!
        let offers = Recorder<UserItemProgressUpdate>()
        bridge.onRemoteProgress = { offers.append($0) }
        bridge.playbackSnapshot = {
            RealtimePlaybackSnapshot(
                libraryItemID: "book", playbackSessionID: "local", isPlaying: false, currentTime: 10)
        }
        // A fetch brought the other device's position before its socket event arrived.
        harness.cache.apply(MediaProgress(id: "p-book", libraryItemId: "book", currentTime: 30, lastUpdate: 100))

        await harness.send(progressUpdate("book", currentTime: 30, lastUpdate: 100), on: socket)

        #expect(offers.values.map(\.progress.currentTime) == [30])
    }

    @Test func anEqualTimestampOffersOnlyTheCachedPosition() async throws {
        let harness = BridgeHarness()
        let socket = try await harness.start()
        let bridge = harness.bridge!
        let offers = Recorder<UserItemProgressUpdate>()
        bridge.onRemoteProgress = { offers.append($0) }
        bridge.playbackSnapshot = {
            RealtimePlaybackSnapshot(
                libraryItemID: "book", playbackSessionID: "local", isPlaying: false, currentTime: 10)
        }
        harness.cache.apply(MediaProgress(id: "p-book", libraryItemId: "book", currentTime: 30, lastUpdate: 100))

        // As old as the cached progress but elsewhere: stale, so no offer.
        await harness.send(progressUpdate("book", currentTime: 20, lastUpdate: 100), on: socket)
        #expect(offers.values.isEmpty)
        // As old and at the cached position (within a second): the same progress.
        await harness.send(progressUpdate("book", currentTime: 30.4, lastUpdate: 100), on: socket)

        #expect(offers.values.map(\.progress.currentTime) == [30.4])
        #expect(harness.cache.progress(libraryItemID: "book")?.currentTime == 30)
    }

    @Test func logSummariesLeaveOutServerText() {
        #expect(RealtimeBridge.logSummary(of: APIError.http(status: 502, message: "secret")) == "http(status: 502)")
        #expect(RealtimeBridge.logSummary(of: APIError.forbidden(message: "secret")) == "forbidden")
        #expect(RealtimeBridge.logSummary(of: APIError.unauthorized(message: "secret")) == "unauthorized")
        #expect(RealtimeBridge.logSummary(of: APIError.decoding("secret")) == "decoding")
        #expect(RealtimeBridge.logSummary(of: APIError.encoding("secret")) == "encoding")
        #expect(RealtimeBridge.logSummary(of: APIError.timedOut) == "timedOut")
        #expect(RealtimeBridge.logSummary(of: RealtimeError.invalidServerAddress) == "RealtimeError")
    }

    @Test func updatesWithoutASessionFollowTheLegacyComparison() async throws {
        let harness = BridgeHarness()
        let socket = try await harness.start()
        let bridge = harness.bridge!
        let offers = Recorder<UserItemProgressUpdate>()
        bridge.onRemoteProgress = { offers.append($0) }
        let player = PlayerBox(
            RealtimePlaybackSnapshot(libraryItemID: "book", playbackSessionID: nil, isPlaying: false, currentTime: 0))
        bridge.playbackSnapshot = { player.snapshot }

        // No playback session on either side: the same "session", so no offer, but it's applied.
        await harness.send(progressUpdate("book", currentTime: 5, lastUpdate: 100, sessionID: nil), on: socket)
        #expect(offers.values.isEmpty)
        #expect(harness.cache.progress(libraryItemID: "book")?.currentTime == 5)

        // With a local session, an update without one (say, a web edit) is offered.
        player.snapshot?.playbackSessionID = "local"
        await harness.send(progressUpdate("book", currentTime: 8, lastUpdate: 200, sessionID: nil), on: socket)
        #expect(offers.values.map(\.progress.currentTime) == [8])
        #expect(harness.cache.progress(libraryItemID: "book")?.currentTime == 8)
    }
}

/// What the player has open, changed by the test.
@MainActor
private final class PlayerBox {
    var snapshot: RealtimePlaybackSnapshot?

    init(_ snapshot: RealtimePlaybackSnapshot?) {
        self.snapshot = snapshot
    }
}

private struct FakeTokenProvider: TokenProvider {
    func tokens() async -> AuthTokens? { nil }
    func replaceTokens(expected: AuthTokens, with new: AuthTokens) async -> Bool { false }
    func expireSession(ifCurrent rejected: AuthTokens) async -> Bool { false }
}
