import Foundation

/// Listening time this device keeps, without retrying on its own, because the server answered
/// its session's `/sync` or `/close` with an HTTP 403 (#724).
///
/// A 403 from a session endpoint is ambiguous: Audiobookshelf 2.38 sends it for another user's
/// open session, and a proxy or access rule sends the same status. It isn't confirmed account
/// expiry and it isn't a 404, so the 403 itself neither drops the time nor carries it into another
/// session. It stays stored under its originating session and connection, and is retried when the
/// quarantine is released: the next sign-in or reconnect, or the user's manual retry
/// (``ProgressSyncer/drainPendingProgress(releasingQuarantine:)``). A released close then follows the
/// ordinary close rules (ADR 0007), including 404 and age reconciliation.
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

/// What ``ProgressSyncer`` knew of a session's quarantine when its close was captured (#724).
struct QuarantinedClose: Sendable {
    /// The session's `/sync` was answered 403.
    var isQuarantined: Bool
    /// A snapshot row of the session may be stored: settling the close deletes it.
    var hasSnapshotRow: Bool
    /// The account ends by sign-out or expiry, so the close sends nothing and the time is stored
    /// for the next sign-in; account removal still drops it.
    var retainsWhenSuppressed: Bool

    static let none = QuarantinedClose(isQuarantined: false, hasSnapshotRow: false, retainsWhenSuppressed: false)
}
