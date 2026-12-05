import ABSAPI
import ABSRealtime
import Foundation

/// The socket ``RealtimeBridge`` drives: ``SocketClient``, or a fake in tests.
public protocol RealtimeConnecting: AnyObject, Sendable {
    /// Every event, for the socket's lifetime. Read by one task.
    var events: AsyncStream<RealtimeSocketEvent> { get }
    /// Connects, or reconnects at once; also resumes after `auth_failed`.
    func connect() async
    /// Closes the socket and stops reconnecting; with `sendingFarewell`, tells the server first.
    func disconnect(sendingFarewell: Bool) async
    /// Reconnects at once, unless idle or halted by `auth_failed`.
    func networkChanged() async
    /// Reconnects with the credential's token, also after `auth_failed`.
    func updateCredential(_ credential: ExternalCredentialSnapshot) async
    /// False after the event's connection was superseded or the socket stopped.
    func isCurrentAttempt(_ id: UUID) -> Bool
    /// Atomically checks an event's attempt and whether a replacement is opening.
    func attemptStatus(for id: UUID) -> RealtimeAttemptStatus
}

extension RealtimeConnecting {
    /// Existing implementations can reject stale events without reporting a replacement's state.
    public func attemptStatus(for id: UUID) -> RealtimeAttemptStatus {
        isCurrentAttempt(id) ? .current : .superseded
    }
}

extension SocketClient: RealtimeConnecting {}

/// Where ``RealtimeBridge`` gets the socket's access token: the session's `APIClient`, or a
/// fake in tests.
public protocol RealtimeTokenSource: Sendable {
    /// A credential for an attempt, or recovery of the credential that attempt rejected.
    func externalCredential(replacing rejected: ExternalCredentialSnapshot?) async throws -> ExternalCredentialSnapshot
}

extension APIClient: RealtimeTokenSource {}
