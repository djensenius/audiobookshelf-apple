import ABSAPI
import ABSRealtime
import Foundation

/// The socket ``RealtimeBridge`` drives: ``SocketClient``, or a fake in tests.
///
/// Each event retains the identity of the connection attempt that captured it when known; the
/// bridge drops events without it. A failure's credential, when known, must be the snapshot
/// sent by that attempt, not a lookup of the current token.
/// When driven by the bridge, ``SessionLifecycle`` serializes session transitions on the main
/// actor, and the bridge classifies and handles each event synchronously on that actor. The
/// socket's own lifecycle can still advance independently.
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
    /// True until the attempt is superseded or stopped, including after its connection closed.
    /// It does not prove that the connection is still open.
    func isCurrentAttempt(_ id: UUID) -> Bool
    /// An atomic delivery-time classification of an event's attempt and whether a replacement
    /// is opening. The result is a snapshot, not an ownership lease: the socket may advance as
    /// soon as the call returns. Do not rely on it across suspension.
    func attemptStatus(for id: UUID) -> RealtimeAttemptStatus
}

extension RealtimeConnecting {
    /// The default distinguishes current from superseded but cannot report an opening replacement.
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
