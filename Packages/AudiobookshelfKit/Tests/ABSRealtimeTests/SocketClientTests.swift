import ABSAPI
import ABSRealtime
import Foundation
import Testing

private let openPacket =
    #"0{"sid":"eio-1","upgrades":[],"pingInterval":25000,"pingTimeout":20000,"maxPayload":1000000}"#
private let initPacket = #"42["init",{"userId":"usr-1","username":"david"}]"#

/// Drives a ``SocketClient`` through a fake transport and a manual clock.
private struct Harness {
    let clock = ManualClock()
    let transport: FakeTransport
    let client: SocketClient
    private var connections: AsyncStream<FakeConnection>.Iterator
    private var events: AsyncStream<RealtimeSocketEvent>.Iterator

    init(
        token: String? = "tok", credential: ExternalCredentialSnapshot? = nil, headers: [String: String] = [:],
        deliversAfterClose: Bool = false
    ) throws {
        transport = FakeTransport(deliversAfterClose: deliversAfterClose)
        let address = try #require(URL(string: "https://abs.example.com/abs"))
        let configuration =
            credential.map { RealtimeConfiguration(serverAddress: address, credential: $0, customHeaders: headers) }
            ?? RealtimeConfiguration(serverAddress: address, token: token, customHeaders: headers)
        client = try SocketClient(configuration: configuration, transport: transport, clock: clock) { 0.5 }
        connections = transport.connections.makeAsyncIterator()
        events = client.events.makeAsyncIterator()
    }

    mutating func nextConnection() async throws -> FakeConnection {
        try #require(await connections.next())
    }

    mutating func nextEvent() async -> RealtimeEvent? {
        await events.next()?.event
    }

    mutating func nextCapturedEvent() async -> RealtimeSocketEvent? {
        await events.next()
    }

    /// Plays the server side of the open, connect and auth exchange. Returns the client's frames.
    mutating func handshake(
        _ connection: FakeConnection, expectedToken: String = "tok"
    ) async -> AsyncStream<String>.Iterator {
        var sent = connection.sent.makeAsyncIterator()
        connection.push(openPacket)
        #expect(await sent.next() == "40")
        connection.push(#"40{"sid":"sio-1"}"#)
        #expect(await nextEvent() == .connected)
        #expect(await sent.next() == #"42["auth","\#(expectedToken)"]"#)
        connection.push(initPacket)
        #expect(await nextEvent() == .initialized(RealtimeSession(userId: "usr-1", username: "david")))
        return sent
    }
}

@Suite(.timeLimit(.minutes(1)))
struct SocketClientTests {
    @Test func connectsWithFilteredHeadersAndAuthenticates() async throws {
        var harness = try Harness(headers: ["Authorization": "Bearer x", "cookie": "a=b", "CF-Access-Client-Id": "id"])
        await harness.client.connect()
        let connection = try await harness.nextConnection()

        let request = try #require(harness.transport.requests.first)
        #expect(request.url.absoluteString == "wss://abs.example.com/abs/socket.io/?EIO=4&transport=websocket")
        #expect(request.headers == ["CF-Access-Client-Id": "id"])

        _ = await harness.handshake(connection)
        #expect(!connection.isClosed)
    }

    @Test func answersPingsWithPongs() async throws {
        var harness = try Harness()
        await harness.client.connect()
        let connection = try await harness.nextConnection()
        var sent = await harness.handshake(connection)

        connection.push("2")
        #expect(await sent.next() == "3")
        connection.push("2")
        #expect(await sent.next() == "3")
    }

    @Test func reconnectsWhenNoPacketArrivesWithinPingIntervalPlusTimeout() async throws {
        var harness = try Harness()
        let clock = harness.clock
        await harness.client.connect()
        let connection = try await harness.nextConnection()
        var sent = await harness.handshake(connection)
        await clock.waitUntilPending([.seconds(45)])

        // A ping restarts the liveness timer.
        clock.advance(by: .seconds(30))
        connection.push("2")
        #expect(await sent.next() == "3")
        await clock.waitUntilPending([.seconds(45)])
        clock.advance(by: .seconds(44))
        #expect(clock.pendingDelays == [.seconds(1)])

        clock.advance(by: .seconds(1))
        #expect(await harness.nextEvent() == .disconnected(.pingTimeout))
        #expect(connection.isClosed)

        await clock.waitUntilPending([.seconds(1)])
        clock.advance(by: .seconds(1))
        let reconnected = try await harness.nextConnection()
        _ = await harness.handshake(reconnected)
    }

    @Test func reconnectsWhenTheOpenPacketNeverArrives() async throws {
        var harness = try Harness()
        let clock = harness.clock
        await harness.client.connect()
        let connection = try await harness.nextConnection()

        await clock.waitUntilPending([.seconds(20)])
        clock.advance(by: .seconds(20))
        await clock.waitUntilPending([.seconds(1)])
        #expect(await harness.nextEvent() == .disconnected(.transportClosed))
        #expect(connection.isClosed)
        clock.advance(by: .seconds(1))
        _ = try await harness.nextConnection()
    }

    @Test func backsOffAfterTransportFailuresAndResetsOnConnect() async throws {
        var harness = try Harness()
        let clock = harness.clock
        await harness.client.connect()
        let first = try await harness.nextConnection()
        _ = await harness.handshake(first)

        first.fail()
        #expect(await harness.nextEvent() == .disconnected(.transportClosed))
        await clock.waitUntilPending([.seconds(1)])
        clock.advance(by: .seconds(1))

        let second = try await harness.nextConnection()
        second.fail()
        #expect(await harness.nextEvent() == .disconnected(.transportClosed))
        await clock.waitUntilPending([.seconds(2)])
        clock.advance(by: .seconds(2))

        let third = try await harness.nextConnection()
        _ = await harness.handshake(third)
        third.fail()
        #expect(await harness.nextEvent() == .disconnected(.transportClosed))
        await clock.waitUntilPending([.seconds(1)])
    }

    @Test func reportsAConnectErrorAndReconnects() async throws {
        var harness = try Harness()
        let clock = harness.clock
        await harness.client.connect()
        let connection = try await harness.nextConnection()
        var sent = connection.sent.makeAsyncIterator()
        connection.push(openPacket)
        #expect(await sent.next() == "40")

        connection.push(#"44{"message":"Not authorized"}"#)
        #expect(await harness.nextEvent() == .disconnected(.connectError(message: "Not authorized")))
        #expect(connection.isClosed)
        await clock.waitUntilPending([.seconds(1)])
        clock.advance(by: .seconds(1))
        _ = await harness.handshake(try await harness.nextConnection())
    }

    @Test func otherPacketsDoNotResetTheLivenessTimer() async throws {
        var harness = try Harness()
        let clock = harness.clock
        await harness.client.connect()
        let connection = try await harness.nextConnection()
        _ = await harness.handshake(connection)
        await clock.waitUntilPending([.seconds(45)])

        clock.advance(by: .seconds(30))
        connection.push(#"42["playlist_added",\#(RealtimeFixtures.playlist)]"#)
        guard case .playlistChanged(.added, _) = await harness.nextEvent() else {
            Issue.record("Expected a playlist addition")
            return
        }
        #expect(clock.pendingDelays == [.seconds(15)])
        clock.advance(by: .seconds(15))
        #expect(await harness.nextEvent() == .disconnected(.pingTimeout))
    }

    @Test func pingsDoNotKeepASocketWithoutNamespaceAckAlive() async throws {
        var harness = try Harness()
        let clock = harness.clock
        await harness.client.connect()
        let connection = try await harness.nextConnection()
        var sent = connection.sent.makeAsyncIterator()
        connection.push(openPacket)
        #expect(await sent.next() == "40")
        await clock.waitUntilPending([.seconds(20), .seconds(45)])

        clock.advance(by: .seconds(10))
        connection.push("2")
        #expect(await sent.next() == "3")
        await clock.waitUntilPending([.seconds(10), .seconds(45)])
        clock.advance(by: .seconds(10))
        await clock.waitUntilPending([.seconds(1)])
        #expect(await harness.nextEvent() == .disconnected(.transportClosed))
        #expect(connection.isClosed)
        clock.advance(by: .seconds(1))
        _ = await harness.handshake(try await harness.nextConnection())
    }

    @Test(arguments: ["1", "41"])
    func serverCloseReconnectsWithBackoff(packet: String) async throws {
        var harness = try Harness()
        let clock = harness.clock
        await harness.client.connect()
        let connection = try await harness.nextConnection()
        _ = await harness.handshake(connection)

        connection.push(packet)
        #expect(await harness.nextEvent() == .disconnected(.serverClosed))
        #expect(connection.isClosed)
        await clock.waitUntilPending([.seconds(1)])
        clock.advance(by: .seconds(1))
        _ = await harness.handshake(try await harness.nextConnection())
    }

    @Test func dropsBinaryFramesAndPackets() async throws {
        var harness = try Harness()
        let clock = harness.clock
        await harness.client.connect()
        let connection = try await harness.nextConnection()
        _ = await harness.handshake(connection)
        await clock.waitUntilPending([.seconds(45)])
        clock.advance(by: .seconds(10))

        connection.push(Data([0x01, 0x02, 0x03]))
        connection.push(#"451-["baz",{"_placeholder":true,"num":0}]"#)
        connection.push(#"42["playlist_added",\#(RealtimeFixtures.playlist)]"#)
        guard case .playlistChanged(.added, _) = await harness.nextEvent() else {
            Issue.record("Expected a playlist addition")
            return
        }
        #expect(!connection.isClosed)
        #expect(clock.pendingDelays == [.seconds(35)])
    }

    @Test func backsOffWhenTheTransportCannotConnect() async throws {
        var harness = try Harness()
        let clock = harness.clock
        harness.transport.failNextConnects(2)
        await harness.client.connect()

        await clock.waitUntilPending([.seconds(1)])
        #expect(harness.transport.requests.count == 1)
        #expect(await harness.nextEvent() == .disconnected(.transportClosed))
        clock.advance(by: .seconds(1))
        await clock.waitUntilPending([.seconds(2)])
        #expect(harness.transport.requests.count == 2)
        #expect(await harness.nextEvent() == .disconnected(.transportClosed))
        clock.advance(by: .seconds(2))
        _ = await harness.handshake(try await harness.nextConnection())
    }

    @Test func ignoresFramesFromAReplacedConnection() async throws {
        var harness = try Harness(deliversAfterClose: true)
        let clock = harness.clock
        await harness.client.connect()
        let first = try await harness.nextConnection()
        _ = await harness.handshake(first)

        await harness.client.networkChanged()
        #expect(await harness.nextEvent() == .disconnected(.networkChanged))
        let second = try await harness.nextConnection()
        first.push(#"42["user_updated",\#(RealtimeFixtures.user)]"#)
        first.push("1")
        _ = await harness.handshake(second)
        second.push(#"42["playlist_added",\#(RealtimeFixtures.playlist)]"#)
        guard case .playlistChanged(.added, _) = await harness.nextEvent() else {
            Issue.record("Expected a playlist addition")
            return
        }
        #expect(!second.isClosed)
        #expect(clock.pendingDelays == [.seconds(45)])
    }

    @Test func connectWithoutATokenWaitsForOne() async throws {
        var harness = try Harness(token: nil)
        await harness.client.connect()
        await harness.client.networkChanged()
        #expect(harness.transport.requests.isEmpty)
        #expect(harness.clock.pendingDelays.isEmpty)

        await harness.client.updateToken("late")
        _ = await harness.handshake(try await harness.nextConnection(), expectedToken: "late")
    }

    @Test func connectDuringTheFarewellKeepsTheNewConnection() async throws {
        var harness = try Harness()
        let client = harness.client
        await client.connect()
        let first = try await harness.nextConnection()
        var sent = await harness.handshake(first)

        first.holdSends()
        let disconnecting = Task { await client.disconnect() }
        #expect(await sent.next() == "41")
        await client.connect()
        first.releaseSends()
        await disconnecting.value
        await first.waitUntilClosed()

        #expect(await harness.nextEvent() == .disconnected(.clientRequested))
        let second = try await harness.nextConnection()
        _ = await harness.handshake(second)
        #expect(!second.isClosed)
        await harness.clock.waitUntilPending([.seconds(45)])
    }

    @Test func authFailedStopsReconnectingUntilTheTokenIsUpdated() async throws {
        var harness = try Harness()
        let clock = harness.clock
        await harness.client.connect()
        let connection = try await harness.nextConnection()
        var sent = connection.sent.makeAsyncIterator()
        connection.push(openPacket)
        #expect(await sent.next() == "40")
        connection.push(#"40{"sid":"sio-1"}"#)
        #expect(await harness.nextEvent() == .connected)
        #expect(await sent.next() == #"42["auth","tok"]"#)

        connection.push(#"42["auth_failed",{"message":"Token expired"}]"#)
        #expect(await harness.nextEvent() == .authFailed(message: "Token expired"))
        #expect(await harness.nextEvent() == .disconnected(.authFailed))
        #expect(connection.isClosed)

        await harness.client.networkChanged()
        clock.advance(by: .seconds(60))
        #expect(clock.pendingDelays.isEmpty)
        #expect(harness.transport.requests.count == 1)

        await harness.client.updateToken("fresh")
        let reconnected = try await harness.nextConnection()
        _ = await harness.handshake(reconnected, expectedToken: "fresh")
    }

    @Test(arguments: [false, true])
    func queuedAuthFailureSurvivesIdenticalTokenReconnectOrStop(stop: Bool) async throws {
        var harness = try Harness(deliversAfterClose: true)
        await harness.client.connect()
        let first = try await harness.nextConnection()
        _ = await harness.handshake(first)

        first.push(#"42["auth_failed"]"#)
        await first.waitUntilClosed()
        await harness.client.updateToken("tok")
        let second = try await harness.nextConnection()
        if stop { await harness.client.disconnect(sendingFarewell: false) }

        // The failure was already enqueued by the old connection, before updateToken.
        #expect(await harness.nextEvent() == .authFailed(message: nil))
        #expect(await harness.nextEvent() == .disconnected(.authFailed))
        if !stop { _ = await harness.handshake(second) }
        await harness.client.disconnect(sendingFarewell: false)
    }

    @Test func queuedFailureRetainsItsActualAttemptAndCredential() async throws {
        let old = ExternalCredentialSnapshot(accessToken: "tok", sessionInstanceID: UUID())
        let replacement = ExternalCredentialSnapshot(accessToken: "tok", sessionInstanceID: UUID())
        var harness = try Harness(credential: old, deliversAfterClose: true)
        await harness.client.connect()
        let first = try await harness.nextConnection()
        _ = await harness.handshake(first)

        first.push(#"42["auth_failed"]"#)
        await first.waitUntilClosed()
        await harness.client.updateCredential(replacement)
        let second = try await harness.nextConnection()
        let failure = try #require(await harness.nextCapturedEvent())
        let oldID = try #require(failure.attemptID)
        #expect(failure.event == .authFailed(message: nil))
        #expect(failure.credential == old)
        #expect(!harness.client.isCurrentAttempt(oldID))
        #expect(await harness.nextEvent() == .disconnected(.authFailed))

        _ = await harness.handshake(second)
        second.push(#"42["auth_failed"]"#)
        let current = try #require(await harness.nextCapturedEvent())
        let currentID = try #require(current.attemptID)
        #expect(currentID != oldID)
        #expect(current.credential == replacement)
        #expect(harness.client.isCurrentAttempt(currentID))
        await harness.client.disconnect(sendingFarewell: false)
        #expect(!harness.client.isCurrentAttempt(currentID))
    }

    @Test func failureBeforeAuthenticationHasNoCredential() async throws {
        let credential = ExternalCredentialSnapshot(accessToken: "tok", sessionInstanceID: UUID())
        var harness = try Harness(credential: credential)
        await harness.client.connect()
        let connection = try await harness.nextConnection()
        connection.push(#"42["auth_failed"]"#)
        let failure = try #require(await harness.nextCapturedEvent())
        #expect(failure.event == .authFailed(message: nil))
        #expect(failure.attemptID != nil)
        #expect(failure.credential == nil)
        await harness.client.disconnect(sendingFarewell: false)
    }

    @Test func automaticReconnectUsesANewAttemptIdentity() async throws {
        let credential = ExternalCredentialSnapshot(accessToken: "tok", sessionInstanceID: UUID())
        var harness = try Harness(credential: credential, deliversAfterClose: true)
        await harness.client.connect()
        let first = try await harness.nextConnection()
        var firstSent = first.sent.makeAsyncIterator()
        first.push(openPacket)
        #expect(await firstSent.next() == "40")
        first.push(#"40{"sid":"sio-1"}"#)
        let connected = try #require(await harness.nextCapturedEvent())
        let firstID = try #require(connected.attemptID)
        #expect(await firstSent.next() == #"42["auth","tok"]"#)
        first.fail()
        let disconnected = try #require(await harness.nextCapturedEvent())
        #expect(disconnected.event == .disconnected(.transportClosed))
        #expect(disconnected.attemptID == firstID)
        #expect(harness.client.attemptStatus(for: firstID) == .current)

        await harness.clock.waitUntilPending([.seconds(1)])
        harness.clock.advance(by: .seconds(1))
        let second = try await harness.nextConnection()
        #expect(harness.client.attemptStatus(for: firstID) == .supersededByOpening)
        var secondSent = second.sent.makeAsyncIterator()
        second.push(openPacket)
        #expect(await secondSent.next() == "40")
        second.push(#"40{"sid":"sio-2"}"#)
        let reconnected = try #require(await harness.nextCapturedEvent())
        #expect(reconnected.attemptID != firstID)
        #expect(!harness.client.isCurrentAttempt(firstID))
        #expect(await secondSent.next() == #"42["auth","tok"]"#)
        second.push(initPacket)
        #expect(await harness.nextEvent() == .initialized(RealtimeSession(userId: "usr-1", username: "david")))
        #expect(harness.client.attemptStatus(for: firstID) == .superseded)
        await harness.client.disconnect(sendingFarewell: false)
        #expect(harness.client.attemptStatus(for: firstID) == .superseded)
    }

    @Test func failedOpeningDoesNotReportAReplacementStillOpening() async throws {
        var harness = try Harness()
        let earlier = UUID()
        await harness.client.connect()
        let connection = try await harness.nextConnection()
        #expect(harness.client.attemptStatus(for: earlier) == .supersededByOpening)
        connection.push(#"44{"message":"Not authorized"}"#)
        #expect(await harness.nextEvent() == .disconnected(.connectError(message: "Not authorized")))
        #expect(harness.client.attemptStatus(for: earlier) == .superseded)
        await harness.client.disconnect(sendingFarewell: false)
    }

    @Test(arguments: [
        "connect", "transport", "engineClose", "namespaceClose", "send", "timeout", "liveness", "connectError",
    ])
    func failedReplacementReportsItsOwnTerminalEvent(kind: String) async throws {
        var harness = try Harness()
        await harness.client.connect()
        let first = try await harness.nextConnection()
        _ = await harness.handshake(first)

        if kind == "connect" { harness.transport.failNextConnects(1) }
        await harness.client.networkChanged()
        if kind != "connect" {
            let replacement = try await harness.nextConnection()
            switch kind {
            case "transport": replacement.fail()
            case "engineClose": replacement.push("1")
            case "namespaceClose": replacement.push("41")
            case "send":
                replacement.failSends(startingWith: "40")
                replacement.push(openPacket)
            case "timeout":
                await harness.clock.waitUntilPending([.seconds(20)])
                harness.clock.advance(by: .seconds(20))
            case "liveness":
                replacement.push(#"0{"sid":"eio","upgrades":[],"pingInterval":500,"pingTimeout":500}"#)
                await harness.clock.waitUntilPending([.seconds(1), .seconds(20)])
                harness.clock.advance(by: .seconds(1))
            case "connectError": replacement.push(#"44{"message":"no"}"#)
            default: Issue.record("Unexpected failure kind")
            }
        }
        await harness.clock.waitUntilPending([.seconds(1)])

        // The connected attempt's teardown was queued until the replacement had already failed.
        let old = try #require(await harness.nextCapturedEvent())
        let oldID = try #require(old.attemptID)
        #expect(old.event == .disconnected(.networkChanged))
        #expect(harness.client.attemptStatus(for: oldID) == .superseded)

        // A connected event on the retry is a deterministic stream marker: it lets this test
        // observe whether the replacement emitted a terminal event without waiting for one.
        harness.clock.advance(by: .seconds(1))
        let retry = try await harness.nextConnection()
        retry.push(#"40{"sid":"retry"}"#)
        var events: [RealtimeSocketEvent] = []
        while let event = await harness.nextCapturedEvent() {
            if event.event == .connected { break }
            events.append(event)
        }
        let reason: RealtimeDisconnectReason
        switch kind {
        case "connectError": reason = .connectError(message: "no")
        case "engineClose", "namespaceClose": reason = .serverClosed
        case "liveness": reason = .pingTimeout
        default: reason = .transportClosed
        }
        #expect(events.count == 1)
        if let terminal = events.first {
            #expect(terminal.event == .disconnected(reason))
            #expect(terminal.attemptID != nil && terminal.attemptID != oldID)
            #expect(terminal.credential == nil)
            #expect(harness.client.attemptStatus(for: try #require(terminal.attemptID)) == .supersededByOpening)
        }
        await harness.client.disconnect(sendingFarewell: false)
    }

    @Test(arguments: [false, true])
    func lateConnectThrowCannotFailANewerAttemptOrRestartAfterStop(stop: Bool) async throws {
        let clock = ManualClock()
        let transport = HeldFailureTransport()
        let configuration = RealtimeConfiguration(
            serverAddress: try #require(URL(string: "https://abs.example")), token: "tok")
        let client = try SocketClient(configuration: configuration, transport: transport, clock: clock) { 0.5 }
        var entered = transport.entered.makeAsyncIterator()
        var connections = transport.connections.makeAsyncIterator()
        var events = client.events.makeAsyncIterator()
        let first = Task { await client.connect() }
        _ = await entered.next()

        if stop {
            await client.disconnect(sendingFarewell: false)
        } else {
            await client.networkChanged()
        }
        transport.release()
        await first.value
        if stop { await client.connect() }
        let replacement = try #require(await connections.next())
        await clock.waitUntilPending([.seconds(20)])
        #expect(client.attemptStatus(for: UUID()) == .supersededByOpening)
        replacement.push(#"40{"sid":"replacement"}"#)
        let connected = try #require(await events.next())
        #expect(connected.event == .connected)
        #expect(connected.attemptID != nil)
        #expect(!replacement.isClosed)
        await client.disconnect(sendingFarewell: false)
    }

    @Test func explicitReconnectTeardownReportsTheReplacementOpening() async throws {
        var harness = try Harness()
        await harness.client.connect()
        let first = try await harness.nextConnection()
        var sent = first.sent.makeAsyncIterator()
        first.push(openPacket)
        #expect(await sent.next() == "40")
        first.push(#"40{"sid":"sio-1"}"#)
        let connected = try #require(await harness.nextCapturedEvent())
        let firstID = try #require(connected.attemptID)
        #expect(await sent.next() == #"42["auth","tok"]"#)
        first.push(initPacket)
        #expect(await harness.nextEvent() == .initialized(RealtimeSession(userId: "usr-1", username: "david")))

        await harness.client.networkChanged()
        let teardown = try #require(await harness.nextCapturedEvent())
        #expect(teardown.event == .disconnected(.networkChanged))
        #expect(teardown.attemptID == firstID)
        #expect(harness.client.attemptStatus(for: firstID) == .supersededByOpening)
        _ = await harness.handshake(try await harness.nextConnection())
        #expect(harness.client.attemptStatus(for: firstID) == .superseded)
        await harness.client.disconnect(sendingFarewell: false)
    }

    @Test func connectResumesAfterAuthFailed() async throws {
        var harness = try Harness()
        await harness.client.connect()
        let connection = try await harness.nextConnection()
        _ = await harness.handshake(connection)
        connection.push(#"42["auth_failed",{"message":"Invalid user"}]"#)
        #expect(await harness.nextEvent() == .authFailed(message: "Invalid user"))
        #expect(await harness.nextEvent() == .disconnected(.authFailed))

        await harness.client.connect()
        _ = await harness.handshake(try await harness.nextConnection())
    }

    @Test func networkChangeReconnectsImmediatelyAndResetsBackoff() async throws {
        var harness = try Harness()
        let clock = harness.clock
        await harness.client.connect()
        let first = try await harness.nextConnection()
        _ = await harness.handshake(first)

        first.fail()
        await clock.waitUntilPending([.seconds(1)])
        clock.advance(by: .seconds(1))
        let second = try await harness.nextConnection()
        second.fail()
        await clock.waitUntilPending([.seconds(2)])

        await harness.client.networkChanged()
        let third = try await harness.nextConnection()
        await clock.waitUntilPending([.seconds(20)])
        third.fail()
        await clock.waitUntilPending([.seconds(1)])
    }

    @Test func networkChangeWhileConnectedReplacesTheConnection() async throws {
        var harness = try Harness()
        await harness.client.connect()
        let first = try await harness.nextConnection()
        _ = await harness.handshake(first)

        await harness.client.networkChanged()
        #expect(await harness.nextEvent() == .disconnected(.networkChanged))
        #expect(first.isClosed)
        _ = await harness.handshake(try await harness.nextConnection())
    }

    @Test func updateTokenReconnectsWithTheNewToken() async throws {
        var harness = try Harness()
        await harness.client.connect()
        let first = try await harness.nextConnection()
        _ = await harness.handshake(first)

        await harness.client.updateToken("rotated")
        #expect(await harness.nextEvent() == .disconnected(.tokenUpdated))
        #expect(first.isClosed)
        _ = await harness.handshake(try await harness.nextConnection(), expectedToken: "rotated")
    }

    @Test func updateTokenWhileIdleOnlyStoresTheToken() async throws {
        var harness = try Harness()
        await harness.client.updateToken("later")
        await harness.client.networkChanged()
        #expect(harness.transport.requests.isEmpty)

        await harness.client.connect()
        _ = await harness.handshake(try await harness.nextConnection(), expectedToken: "later")
    }

    @Test func decodesEventsAndDropsMalformedOnes() async throws {
        var harness = try Harness()
        await harness.client.connect()
        let connection = try await harness.nextConnection()
        _ = await harness.handshake(connection)

        connection.push("x")
        connection.push(#"42["user_updated",{"id":"usr-1"}]"#)
        connection.push(#"42["author_added",{"id":"au-1","name":"No library"}]"#)
        connection.push(#"42["stream_reset",{"startTime":1206}]"#)
        connection.push(#"42["item_updated",{"id":"li-1"}]"#)
        connection.push(#"42["user_updated",\#(RealtimeFixtures.user)]"#)
        connection.push(#"42["user_item_progress_updated",\#(RealtimeFixtures.progressUpdate)]"#)
        connection.push(#"42["playlist_added",\#(RealtimeFixtures.playlist)]"#)
        connection.push(#"42["stream_reset",{"startTime":1206,"streamId":"ses-1"}]"#)

        guard case .userUpdated(let user) = await harness.nextEvent() else {
            Issue.record("Expected userUpdated")
            return
        }
        #expect(user.username == "david")
        guard case .userItemProgressUpdated(let update) = await harness.nextEvent() else {
            Issue.record("Expected userItemProgressUpdated")
            return
        }
        #expect(update.progress.id == "mp-1")
        guard case .playlistChanged(.added(let playlist, _), _) = await harness.nextEvent() else {
            Issue.record("Expected a playlist addition")
            return
        }
        #expect(playlist.name == "Road trip")
        // The stream reset missing its ID was dropped; the whole one arrives.
        let reset = await harness.nextEvent()
        #expect(reset == .streamReset(StreamReset(streamId: "ses-1", startTime: 1206)))
        #expect(!connection.isClosed)
    }

    @Test func disconnectSendsDisconnectPacketAndStopsReconnecting() async throws {
        var harness = try Harness()
        let clock = harness.clock
        await harness.client.connect()
        let connection = try await harness.nextConnection()
        var sent = await harness.handshake(connection)

        await harness.client.disconnect()
        #expect(await sent.next() == "41")
        #expect(await harness.nextEvent() == .disconnected(.clientRequested))
        await connection.waitUntilClosed()

        await harness.client.networkChanged()
        await clock.waitUntilPending([])
        #expect(harness.transport.requests.count == 1)
    }

    @Test func disconnectWithoutFarewellSendsNothing() async throws {
        var harness = try Harness()
        await harness.client.connect()
        let connection = try await harness.nextConnection()
        var sent = await harness.handshake(connection)

        await harness.client.disconnect(sendingFarewell: false)
        #expect(await harness.nextEvent() == .disconnected(.clientRequested))
        // Closing finishes the sent frames, so a `41` would show up before the end.
        #expect(await sent.next() == nil)
        #expect(connection.isClosed)
    }

    @Test func aStalledFarewellStillClosesTheSocket() async throws {
        var harness = try Harness()
        let clock = harness.clock
        await harness.client.connect()
        let connection = try await harness.nextConnection()
        var sent = await harness.handshake(connection)

        connection.holdSends()
        await harness.client.disconnect()
        #expect(await sent.next() == "41")
        await clock.waitUntilPending([.seconds(1)])
        #expect(!connection.isClosed)
        clock.advance(by: .seconds(1))
        await connection.waitUntilClosed()
        await clock.waitUntilPending([])
    }

    @Test func aFailedAuthSendReconnects() async throws {
        var harness = try Harness()
        let clock = harness.clock
        await harness.client.connect()
        let connection = try await harness.nextConnection()
        connection.failSends(startingWith: "42")
        var sent = connection.sent.makeAsyncIterator()
        connection.push(openPacket)
        #expect(await sent.next() == "40")
        connection.push(#"40{"sid":"sio-1"}"#)
        #expect(await harness.nextEvent() == .connected)
        #expect(await sent.next() == #"42["auth","tok"]"#)

        #expect(await harness.nextEvent() == .disconnected(.transportClosed))
        #expect(connection.isClosed)
        await clock.waitUntilPending([.seconds(1)])
        clock.advance(by: .seconds(1))
        _ = await harness.handshake(try await harness.nextConnection())
    }

    @Test func ignoresMalformedControlPackets() async throws {
        var harness = try Harness()
        let clock = harness.clock
        await harness.client.connect()
        let connection = try await harness.nextConnection()
        var sent = connection.sent.makeAsyncIterator()
        connection.push(#"0{"sid":"eio-1","pingInterval":5000000000000000000,"pingTimeout":5000000000000000000}"#)
        connection.push(#"0{"sid":"eio-1","pingInterval":-1,"pingTimeout":20000}"#)
        connection.push(openPacket)
        #expect(await sent.next() == "40")

        connection.push("40{")
        connection.push("40[1]")
        connection.push(#"41{"x":1}"#)
        connection.push(#"44"oops""#)
        connection.push(#"44{"#)
        connection.push(#"40{"sid":"sio-1"}"#)
        #expect(await harness.nextEvent() == .connected)
        #expect(await sent.next() == #"42["auth","tok"]"#)
        #expect(!connection.isClosed)
        await clock.waitUntilPending([.seconds(45)])
    }
}
