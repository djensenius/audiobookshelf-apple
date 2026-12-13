import ABSPlayback
import Observation

/// What the account screen shows about listening time this device keeps after the server answered
/// its session with an ambiguous 403 (#724), and its Retry sync action. One per account session
/// (``PlaybackSessionParticipant/quarantinedSync``); `nil` between sessions.
@MainActor
@Observable
public final class QuarantinedSyncControl {
    /// The time kept now; empty when nothing is waiting.
    public internal(set) var listening: QuarantinedListening
    /// A ``retry()`` is running; further calls wait for it.
    public private(set) var isRetrying = false
    /// The latest ``retry()`` ended with time still kept: the server still answered 403, or couldn't be reached.
    public private(set) var lastRetryLeftTimeKept = false

    /// Weak, like ``PlaybackQueueControl``: a control kept past its session retries nothing.
    @ObservationIgnored private weak var scope: (any PlaybackScopeHandle)?

    init(scope: any PlaybackScopeHandle) {
        self.scope = scope
        listening = scope.quarantinedListening
    }

    /// Resends the kept listening time through the session's own account, returning when done.
    /// Ignored while a retry runs.
    public func retry() async {
        guard !isRetrying else { return }
        isRetrying = true
        lastRetryLeftTimeKept = false
        await scope?.retryQuarantinedSync()
        lastRetryLeftTimeKept = !listening.isEmpty
        isRetrying = false
    }
}
