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
/// ordinary 404 and age reconciliation rules (ADR 0007); a failed non-permanent attempt
/// keeps the time visible and waits for the next release request.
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

    /// Whether the notice has a duration that rounds to at least one whole second. Smaller
    /// values are still retained; hiding their notice avoids an empty elapsed-duration label.
    public var hasDisplayableDuration: Bool { !isEmpty && seconds.isFinite && seconds >= 0.5 }
}

/// What ``ProgressSyncer`` knew of a session's quarantine when its close was captured (#724).
struct QuarantinedClose: Sendable {
    /// The session's `/sync` was answered 403.
    var isQuarantined: Bool
    /// A snapshot row of the session may be stored: settling the close deletes it.
    var hasSnapshotRow: Bool
    /// The session's unsent time must be stored for the next sign-in when a sign-out or expiry
    /// suppresses its close (account removal still drops it).
    var keepsTime: Bool

    static let none = QuarantinedClose(isQuarantined: false, hasSnapshotRow: false, keepsTime: false)
}
