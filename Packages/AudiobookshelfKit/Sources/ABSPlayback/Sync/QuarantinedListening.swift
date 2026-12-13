import Foundation

/// Listening time this device keeps, without retrying on its own, because the server answered
/// its session's `/sync` or `/close` with an HTTP 403 (#724).
///
/// A 403 from a session endpoint is ambiguous: Audiobookshelf 2.38 sends it for another user's
/// open session, and a proxy or access rule sends the same status. It isn't confirmed account
/// expiry and it isn't a 404, so the time is neither dropped nor carried into another session.
/// It stays under its originating session on its own connection, until the next sign-in or
/// reconnect, or the user's manual retry (``ProgressSyncer/drainPendingProgress(releasingQuarantine:)``).
public struct QuarantinedListening: Equatable, Sendable {
    /// The sessions with time kept.
    public var sessionCount: Int
    /// The listening time kept, in seconds.
    public var seconds: TimeInterval

    public static let empty = QuarantinedListening(sessionCount: 0, seconds: 0)

    public init(sessionCount: Int, seconds: TimeInterval) {
        self.sessionCount = sessionCount
        self.seconds = seconds
    }

    public var isEmpty: Bool { sessionCount == 0 }
}
