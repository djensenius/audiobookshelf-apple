import ABSAPI
import ABSCore
import ABSRealtime
import Foundation
import Synchronization

@testable import ABSAppModel

/// Records values and lets a test wait, without sleeping, until they satisfy a condition. A
/// wait ends early when its task is cancelled, as by a test's time limit.
@MainActor
final class Recorder<Value> {
    private struct Waiter {
        let condition: ([Value]) -> Bool
        let continuation: CheckedContinuation<Void, Never>
    }

    private(set) var values: [Value] = []
    private var waiters: [Int: Waiter] = [:]
    private var nextWaiterID = 0

    func append(_ value: Value) {
        values.append(value)
        let ready = waiters.filter { $0.value.condition(values) }
        for (id, waiter) in ready {
            waiters[id] = nil
            waiter.continuation.resume()
        }
    }

    func wait(until condition: @escaping ([Value]) -> Bool) async {
        guard !condition(values) else { return }
        nextWaiterID += 1
        let id = nextWaiterID
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume()
                } else {
                    waiters[id] = Waiter(condition: condition, continuation: continuation)
                }
            }
        } onCancel: {
            Task { @MainActor in self.cancelWait(id) }
        }
    }

    func wait(count: Int) async {
        await wait { $0.count >= count }
    }

    private func cancelWait(_ id: Int) {
        waiters.removeValue(forKey: id)?.continuation.resume()
    }
}

extension Recorder where Value: Equatable {
    func wait(for value: Value) async {
        await wait { $0.contains(value) }
    }

    func count(of value: Value) -> Int { values.filter { $0 == value }.count }
}

/// A socket whose events the test sends, and which records its calls.
final class FakeSocketEvents: Sendable {
    struct Attempt: Sendable {
        var id: UUID
        var credential: ExternalCredentialSnapshot?
        var opening = true
    }

    let state: Mutex<Attempt?>
    let continuation: AsyncStream<RealtimeSocketEvent>.Continuation

    init(credential: ExternalCredentialSnapshot?, continuation: AsyncStream<RealtimeSocketEvent>.Continuation) {
        state = Mutex(Attempt(id: UUID(), credential: credential))
        self.continuation = continuation
    }

    func capture(_ event: RealtimeEvent) -> RealtimeSocketEvent {
        state.withLock { RealtimeSocketEvent(event: event, attemptID: $0?.id, credential: $0?.credential) }
    }

    func yield(_ event: RealtimeEvent) { yield(capture(event)) }
    func yield(_ event: RealtimeSocketEvent) {
        state.withLock { state in
            guard state?.id == event.attemptID else { return }
            switch event.event {
            case .initialized, .authFailed, .disconnected: state?.opening = false
            default: break
            }
        }
        continuation.yield(event)
    }
    func finish() { continuation.finish() }
}

@MainActor
final class FakeSocket: RealtimeConnecting {
    nonisolated let events: AsyncStream<RealtimeSocketEvent>
    nonisolated let continuation: FakeSocketEvents
    let configuration: RealtimeConfiguration
    let calls = Recorder<String>()

    init(configuration: RealtimeConfiguration) {
        self.configuration = configuration
        let (events, continuation) = AsyncStream<RealtimeSocketEvent>.makeStream(bufferingPolicy: .unbounded)
        self.events = events
        self.continuation = FakeSocketEvents(credential: configuration.credential, continuation: continuation)
    }

    func connect() async { calls.append("connect") }
    func disconnect(sendingFarewell: Bool) async {
        continuation.state.withLock { $0 = nil }
        calls.append(sendingFarewell ? "disconnect" : "disconnect(noFarewell)")
    }
    func networkChanged() async {
        continuation.state.withLock { state in
            if let attempt = state {
                state = FakeSocketEvents.Attempt(id: UUID(), credential: attempt.credential)
            }
        }
        calls.append("networkChanged")
    }
    func updateCredential(_ credential: ExternalCredentialSnapshot) async {
        continuation.state.withLock { $0 = FakeSocketEvents.Attempt(id: UUID(), credential: credential) }
        calls.append("updateToken(\(credential.accessToken))")
    }
    nonisolated func isCurrentAttempt(_ id: UUID) -> Bool {
        continuation.state.withLock { $0?.id == id }
    }
    nonisolated func attemptStatus(for id: UUID) -> RealtimeAttemptStatus {
        continuation.state.withLock {
            if $0?.id == id { return .current }
            return $0?.opening == true ? .supersededByOpening : .superseded
        }
    }
}

/// A token source with a stored token and scripted refreshes.
@MainActor
final class FakeTokenSource: RealtimeTokenSource {
    var current: String?
    var sessionInstanceID: UUID? = UUID()
    /// What each refresh returns or throws, in order; the last one repeats.
    var refreshResults: [Result<String, any Error>] = []
    /// When set, a refresh waits for it after being recorded.
    var refreshGate: Gate?
    /// When set, reading the token to connect with waits for it.
    var readGate: Gate?
    /// When set, reading the token to connect with throws it, as `APIClient` does when the
    /// session ended or the stored token expired and couldn't be refreshed.
    var readError: (any Error)?
    /// The rejected token of each refresh.
    let refreshes = Recorder<String?>()
    /// How often the token to connect with was read.
    let reads = Recorder<Void>()

    init(current: String?) {
        self.current = current
    }

    func externalCredential(replacing rejected: ExternalCredentialSnapshot?) async throws
        -> ExternalCredentialSnapshot
    {
        guard let rejected else {
            reads.append(())
            await readGate?.wait()
            if let readError { throw readError }
            guard let current else { throw APIError.notAuthenticated }
            return ExternalCredentialSnapshot(accessToken: current, sessionInstanceID: sessionInstanceID)
        }
        refreshes.append(rejected.accessToken)
        await refreshGate?.wait()
        let index = min(refreshes.values.count, refreshResults.count) - 1
        return ExternalCredentialSnapshot(
            accessToken: try refreshResults[index].get(), sessionInstanceID: rejected.sessionInstanceID)
    }
}

/// A bridge with fake sockets and tokens, and helpers to drive it.
@MainActor
final class BridgeHarness {
    let cache = ProgressCache()
    let sockets = Recorder<FakeSocket>()
    let handled = Recorder<RealtimeEvent>()
    var tokenSources: [ObjectIdentifier: FakeTokenSource] = [:]
    let defaultTokens = FakeTokenSource(current: "t1")
    private(set) var bridge: RealtimeBridge!

    init() {
        bridge = RealtimeBridge(
            progress: cache,
            makeSocket: { [sockets] configuration in
                let socket = FakeSocket(configuration: configuration)
                sockets.append(socket)
                return socket
            },
            makeTokenSource: { [unowned self] client in
                tokenSources[ObjectIdentifier(client)] ?? defaultTokens
            })
        bridge.didHandle = { [handled] in handled.append($0) }
    }

    func context(_ identity: SessionIdentity = identityA, client: APIClient?, isOffline: Bool = false)
        -> SessionContext
    {
        SessionContext(identity: identity, client: client, isOffline: isOffline, sessionID: 1)
    }

    /// Starts a session and waits until its socket connects.
    @discardableResult
    func start(client: APIClient? = nil) async throws -> FakeSocket {
        let client = try client ?? makeClient()
        let count = sockets.values.count
        await bridge.sessionDidStart(context(client: client))
        await sockets.wait(count: count + 1)
        let socket = sockets.values[count]
        await socket.calls.wait(for: "connect")
        return socket
    }

    /// Sends `event` and waits until the bridge handled it.
    func send(_ event: RealtimeEvent, on socket: FakeSocket) async {
        let count = handled.values.count
        socket.continuation.yield(event)
        await handled.wait(count: count + 1)
    }
}

func progressUpdate(
    _ itemID: String, episode: String? = nil, currentTime: Double, isFinished: Bool = false, lastUpdate: Int?,
    sessionID: String? = "remote"
) -> RealtimeEvent {
    .userItemProgressUpdated(
        UserItemProgressUpdate(
            id: "p-\(itemID)", sessionId: sessionID, deviceDescription: nil,
            progress: MediaProgress(
                id: "p-\(itemID)", libraryItemId: itemID, episodeId: episode, currentTime: currentTime,
                isFinished: isFinished, lastUpdate: lastUpdate)))
}
