import ABSCore
import ABSData
import ABSPlayback
import Observation

/// A ``PlaybackScope``'s coordinator as the player screens drive it (through ``CurrentPlayback``).
/// Everything forwards to the coordinator, except ``resume(rewindingBy:)``, which goes through
/// the scope: a user resume, like a user play, also asks for the system's primary Now Playing
/// session. Remote commands reach the coordinator through the bridge, not through here.
///
/// Observation works as for the coordinator: every getter reads the coordinator's own properties.
@MainActor
final class ScopePlayback: PlayerPlaybackControlling {
    let coordinator: PlaybackCoordinator
    private weak var scope: PlaybackScope?

    init(scope: PlaybackScope) {
        self.scope = scope
        coordinator = scope.coordinator
    }

    var phase: PlaybackCoordinator.Phase { coordinator.phase }
    var mediaKey: MediaKey? { coordinator.mediaKey }
    var pendingPlayKey: MediaKey? { coordinator.pendingPlayKey }
    var session: PlaybackSession? { coordinator.session }
    var restoredRecord: LastPlayedRecord? { coordinator.restoredRecord }
    var error: PlaybackCoordinatorError? { coordinator.error }
    var startGeneration: Int { coordinator.startGeneration }
    var playRequestCount: Int { coordinator.playRequestCount }
    var playbackIntentRevision: Int { coordinator.playbackIntentRevision }
    var startPlayRequest: Int? { coordinator.startPlayRequest }
    var currentTime: Double { coordinator.currentTime }
    var duration: Double { coordinator.duration }
    var rate: Double { coordinator.rate }
    var isPlaying: Bool { coordinator.isPlaying }
    var isStartingPlayback: Bool { coordinator.isStartingPlayback }
    var isAtEnd: Bool { coordinator.isAtEnd }
    var isBuffering: Bool { coordinator.isBuffering }
    var isPlaybackRequested: Bool { coordinator.isPlaybackRequested }
    var isWaitingForNetwork: Bool { coordinator.isWaitingForNetwork }
    var isRecovering: Bool { coordinator.isRecovering }
    var timeline: PlaybackTimeline? { coordinator.timeline }
    var loadedAudioSet: LocalAudioSetBinding? {
        scope != nil && !coordinator.isRetired ? coordinator.loadedAudioSet : nil
    }
    var chapterIndex: Int? { coordinator.chapterIndex }
    var chapter: Chapter? { coordinator.chapter }
    var chapterRange: TimelineRange? { coordinator.chapterRange }
    var chapterElapsed: Double? { coordinator.chapterElapsed }
    var chapterRemaining: Double? { coordinator.chapterRemaining }

    @discardableResult func linkAudioSet(_ binding: LocalAudioSetBinding) async -> Bool {
        // Retirement synchronously retires the coordinator; never act through an orphaned scope.
        guard let scope, !coordinator.isRetired else { return false }
        return await scope.coordinator.linkAudioSet(binding)
    }

    func resume(rewindingBy seconds: Double?) async {
        if let scope {
            await scope.resume(rewindingBy: seconds)
        } else {
            await coordinator.resume(rewindingBy: seconds)
        }
    }

    func pause() {
        coordinator.pause()
    }

    @discardableResult func seek(to time: Double) async -> Double? {
        await coordinator.seek(to: time)
    }

    @discardableResult func jump(by offset: Double) async -> Double? {
        await coordinator.jump(by: offset)
    }

    @discardableResult func jumpOutcome(by offset: Double) async -> JumpOutcome {
        await coordinator.jumpOutcome(by: offset)
    }

    func setRate(_ rate: Double) {
        coordinator.setRate(rate)
    }

    func stop(reason: PlaybackStopReason) {
        coordinator.stop(reason: reason)
    }

    func confirmMeteredStreaming() async {
        if let scope {
            await scope.confirmMeteredStreaming()
        } else {
            await coordinator.confirmMeteredStreaming()
        }
    }

    func declineMeteredStreaming() {
        coordinator.declineMeteredStreaming()
    }

    func streamInsteadOfDownload() async {
        if let scope {
            await scope.streamInsteadOfDownload()
        } else {
            await coordinator.streamInsteadOfDownload()
        }
    }

    func handleStreamReset(sessionID: String) {
        coordinator.handleStreamReset(sessionID: sessionID)
    }
}
