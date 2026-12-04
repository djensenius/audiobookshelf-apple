import ABSAPI
import ABSAppModel
import ABSData
import ABSPlayback
import ABSUI
import Foundation
import SwiftUI

/// The primary button's label, icon and state for an ``ItemDetailModel/PlayButton``, kept apart
/// from the view so it can be tested.
struct ItemDetailPlayPresentation: Equatable {
    /// The `L10n` key of the label.
    let titleKey: String
    let systemImage: String
    let isEnabled: Bool

    /// The current book's live state takes precedence over delayed progress, but never over
    /// unavailable media or a pending switch.
    @MainActor
    static func button(
        _ button: ItemDetailModel.PlayButton, playback: CurrentPlayback?, serverID: UUID?, itemID: String
    ) -> ItemDetailModel.PlayButton {
        guard button != .unavailable, let playback, let serverID,
            playback.mediaKey == MediaKey(serverConnectionID: serverID, libraryItemId: itemID),
            playback.pendingPlayKey == nil
        else { return button }
        if playback.isAtEnd { return .playAgain }
        guard !playback.isPlaybackRequested else { return button }
        if playback.phase == .loaded && !playback.isStartingPlayback { return .resume }
        return button
    }

    static func startTime(for button: ItemDetailModel.PlayButton) -> TimeInterval? {
        button == .playAgain ? 0 : nil
    }

    /// - Parameters:
    ///   - button: The model's ``ItemDetailModel/playButton``.
    ///   - isMissing: The item is missing on the server, so an unavailable button says Missing,
    ///     as legacy does (`index.vue:69-72`).
    ///   - canPlay: The environment has a `playItem` action (`nil` while signed out) and no
    ///     playback request from this screen is still starting.
    init(button: ItemDetailModel.PlayButton, isMissing: Bool, canPlay: Bool, canPause: Bool = false) {
        if button != .unavailable && canPause {
            titleKey = "ButtonPause"
            systemImage = "pause.fill"
            isEnabled = true
            return
        }
        switch button {
        case .play:
            titleKey = "ButtonPlay"
            systemImage = "play.fill"
        case .resume:
            titleKey = "ButtonItemDetailResume"
            systemImage = "play.fill"
        case .playAgain:
            titleKey = "ButtonItemDetailPlayAgain"
            systemImage = "arrow.counterclockwise"
        case .unavailable:
            titleKey = isMissing ? "LabelMissing" : "ButtonPlay"
            systemImage = isMissing ? "exclamationmark.triangle" : "play.fill"
        }
        isEnabled = button != .unavailable && canPlay
    }
}

/// A pause targets the request shown, not another request or a newly bound account.
@MainActor
struct ItemDetailPauseTarget {
    private let binding: any PlayerPlaybackControlling
    private let key: MediaKey
    private let bindingGeneration: Int
    private let generation: Int
    private let sessionID: String?
    private let request: Int
    private let intent: Int

    init?(playback: CurrentPlayback?, serverID: UUID?, itemID: String) {
        guard let playback, let binding = playback.current, let serverID else { return nil }
        let key = MediaKey(serverConnectionID: serverID, libraryItemId: itemID)
        guard playback.phase == .loaded, !playback.isStartingPlayback, playback.pendingPlayKey == nil,
            playback.isPlaybackRequested, playback.mediaKey == key
        else { return nil }
        self.binding = binding
        self.key = key
        bindingGeneration = playback.bindingGeneration
        generation = playback.startGeneration
        sessionID = playback.session?.id
        request = playback.playRequestCount
        intent = playback.playbackIntentRevision
    }

    func pause(ifCurrent playback: CurrentPlayback?) {
        guard let playback, playback.current === binding,
            playback.bindingGeneration == bindingGeneration,
            playback.startGeneration == generation,
            playback.session?.id == sessionID,
            playback.playRequestCount == request,
            playback.playbackIntentRevision == intent,
            playback.phase == .loaded, !playback.isStartingPlayback, playback.pendingPlayKey == nil,
            playback.isPlaybackRequested, playback.mediaKey == key
        else { return }
        playback.pause()
    }
}

/// Resume only the loaded book that was presented, never a restored session.
/// At natural end the coordinator resumes from zero, so this also implements Play Again without
/// another start while the original play still awaits Now Playing activation.
@MainActor
struct ItemDetailResumeTarget {
    private let snapshot: ItemDetailPlaybackSnapshot

    init?(playback: CurrentPlayback?, serverID: UUID?, itemID: String) {
        guard let playback, let serverID, playback.current != nil, playback.session != nil,
            playback.mediaKey == MediaKey(serverConnectionID: serverID, libraryItemId: itemID),
            Self.canResume(playback)
        else { return nil }
        snapshot = ItemDetailPlaybackSnapshot(playback)
    }

    private static func canResume(_ playback: CurrentPlayback) -> Bool {
        playback.phase == .loaded && ItemDetailPlaybackSnapshot.canStart(playback: playback)
            && !playback.isPlaybackRequested
    }

    /// Called inside the task: validate again immediately before dispatching to the current binding.
    func resume(ifCurrent playback: CurrentPlayback?, whileAvailable isAvailable: @MainActor () -> Bool) async {
        guard isAvailable(), let playback, snapshot.isCurrent(playback), Self.canResume(playback) else { return }
        await playback.resume(rewindingBy: nil)
    }
}

/// Reject a Play tap if playback changed after the button was presented.
@MainActor
struct ItemDetailPlaybackSnapshot {
    private let binding: (any PlayerPlaybackControlling)?
    private let bindingGeneration: Int
    private let key: MediaKey?
    private let pending: MediaKey?
    private let phase: PlaybackCoordinator.Phase?
    private let atEnd: Bool
    private let sessionID: String?
    private let requested: Bool
    private let generation: Int
    private let request: Int
    private let intent: Int

    init(_ playback: CurrentPlayback?) {
        binding = playback?.current
        bindingGeneration = playback?.bindingGeneration ?? 0
        key = playback?.mediaKey
        pending = playback?.pendingPlayKey
        phase = playback?.phase
        atEnd = playback?.isAtEnd ?? false
        sessionID = playback?.session?.id
        requested = playback?.isPlaybackRequested ?? false
        generation = playback?.startGeneration ?? 0
        request = playback?.playRequestCount ?? 0
        intent = playback?.playbackIntentRevision ?? 0
    }

    func isCurrent(_ playback: CurrentPlayback?) -> Bool {
        playback?.current === binding && playback?.mediaKey == key && playback?.pendingPlayKey == pending
            && (playback?.bindingGeneration ?? 0) == bindingGeneration
            && playback?.phase == phase && (playback?.isAtEnd ?? false) == atEnd
            && playback?.session?.id == sessionID
            && (playback?.isPlaybackRequested ?? false) == requested
            && (playback?.startGeneration ?? 0) == generation && (playback?.playRequestCount ?? 0) == request
            && (playback?.playbackIntentRevision ?? 0) == intent
    }

    static func canStart(playback: CurrentPlayback?) -> Bool {
        playback?.pendingPlayKey == nil && !(playback?.isStartingPlayback ?? false)
            && playback?.phase != .starting
    }

    /// Revalidate inside the task, immediately before dispatching the play.
    func playIfCurrent(
        playback: CurrentPlayback?, action: PlayItemAction, itemID: String, startTime: TimeInterval?
    ) async throws {
        guard isCurrent(playback), Self.canStart(playback: playback) else { return }
        try await action(itemID: itemID, startTime: startTime)
    }
}

/// Whether the screen stacks everything in one column or puts the cover, actions and progress
/// beside the rest.
enum ItemDetailLayout {
    /// The side column with the cover, actions and progress.
    static let sideColumnWidth: CGFloat = 300
    /// Between the two columns.
    static let columnSpacing = ABSSpacing.xLarge
    /// Around the content, on each side.
    static let padding = ABSSpacing.large
    /// The narrowest the title, metadata and description column gets beside the side column.
    static let minimumTextColumnWidth: CGFloat = 320

    /// The narrowest content width for two columns: 300 + 24 + 2 × 16 + 320 = 676 points.
    static var twoColumnMinimumWidth: CGFloat {
        sideColumnWidth + columnSpacing + 2 * padding + minimumTextColumnWidth
    }

    /// - Parameters:
    ///   - width: The scroll view's width; `nil` until measured.
    ///   - sizeClass: The horizontal size class; `nil` on macOS.
    /// - Returns: `true` for a compact size class, as before, and for any other (or no) size
    ///   class when `width` is too narrow for two columns, such as a narrow macOS window or a
    ///   narrow iPad split. An unmeasured width keeps two columns.
    static func usesStackedLayout(width: CGFloat?, sizeClass: UserInterfaceSizeClass?) -> Bool {
        if sizeClass == .compact { return true }
        guard let width else { return false }
        return width < twoColumnMinimumWidth
    }
}

/// The progress block's text: the percentage and the line under it.
struct ItemDetailProgressText: Equatable {
    /// "42%".
    let percent: String
    /// "3h 20m remaining", "Finished Nov 11, 2026", or `nil`.
    let detail: String?

    /// `nil` when there's nothing to show: no progress and not finished (legacy shows the block
    /// only above 0%, `index.vue:73`).
    init?(fraction: Double, isFinished: Bool, timeRemaining: TimeInterval?, finishedAt: Date?, locale: Locale) {
        guard fraction > 0 || isFinished else { return nil }
        let fraction = isFinished ? 1 : min(max(fraction, 0), 1)
        percent = fraction.formatted(.percent.precision(.fractionLength(0)).locale(locale))
        if isFinished {
            detail = finishedAt.map {
                L10n.string(
                    "LabelItemDetailFinishedAt",
                    $0.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted).locale(locale)), locale: locale)
            }
        } else if let timeRemaining {
            let remaining = DurationStyle.elapsed(showSeconds: false).string(timeRemaining, locale: locale)
            detail = remaining.isEmpty ? nil : L10n.string("LabelTimeRemaining", remaining, locale: locale)
        } else {
            detail = nil
        }
    }
}

enum ItemDetailLoadError {
    /// The server answered 404: the item was deleted or never existed.
    static func isNotFound(_ error: (any Error)?) -> Bool {
        (error as? APIError) == .notFound
    }
}

/// Whether the retained item is gone from the server: a reload answered 404, and no reload has
/// succeeded since. It stays gone while a retry is pending and after a retry fails some other
/// way, both of which replace or hide the model's 404, so Play stays disabled until the item
/// loads again.
struct ItemDetailGoneState: Equatable {
    /// What the state follows from the model.
    struct Snapshot: Equatable {
        let hasLoaded: Bool
        let isLoading: Bool
        let hasError: Bool
        let isNotFound: Bool

        @MainActor init(model: ItemDetailModel) {
            hasLoaded = model.hasLoaded
            isLoading = model.isLoading
            hasError = model.error != nil
            isNotFound = ItemDetailLoadError.isNotFound(model.error)
        }
    }

    /// A 404 seen since the last successful load.
    private var sawNotFound = false

    /// Records `snapshot`; call it whenever the snapshot changes.
    mutating func update(_ snapshot: Snapshot) {
        sawNotFound = isGone(snapshot)
    }

    /// Whether the item is gone in `snapshot`, given the snapshots recorded so far. Reads the
    /// current 404 directly, so it's right before ``update(_:)`` records it.
    func isGone(_ snapshot: Snapshot) -> Bool {
        if snapshot.hasLoaded, snapshot.isNotFound { return true }
        // Only a load that finished without an error clears it.
        return sawNotFound && (snapshot.isLoading || snapshot.hasError)
    }
}

/// The banner over a retained item whose reload failed.
struct ItemDetailRefreshFailure: Equatable {
    /// The `L10n` key of the banner's message.
    let messageKey: String

    /// `nil` unless the model's last reload failed. `isGone` (``ItemDetailGoneState``) says the
    /// item isn't on the server anymore instead of that the reload failed.
    @MainActor init?(model: ItemDetailModel, isGone: Bool) {
        guard model.refreshFailed else { return nil }
        messageKey = isGone ? "MessageItemDetailNotFound" : "MessageItemDetailRefreshFailed"
    }
}

/// A Play that failed to start, for the alert.
struct ItemDetailPlayFailure: Equatable {
    /// The error's description, shown under the alert's title.
    let message: String

    /// `nil` for a cancellation, which isn't a failure to tell anyone about.
    init?(error: any Error) {
        guard !(error is CancellationError) else { return nil }
        message = error.localizedDescription
    }
}

/// A chapter row's text, and the question asked before playing it (legacy `index.vue:580-588`).
struct ItemDetailChapterPresentation: Equatable {
    /// The server's title, or "Chapter 3" when it's blank.
    let title: String
    /// `m:ss` or `h:mm:ss`, as legacy `$secondsToTimestamp`.
    let startText: String
    let durationText: String
    /// The title with the start and duration spoken in full.
    let accessibilityLabel: String
    /// "Start playback for "{book}" at {start}?", with the time playback will actually start.
    let confirmMessage: String

    /// - Parameters:
    ///   - position: The chapter's 1-based place in the list, to number an untitled chapter.
    ///   - bookTitle: For the confirmation, as legacy.
    ///   - playbackStart: Where playing the chapter starts, ``ItemDetailModel/startTime(for:)``,
    ///     which can differ from its start (past the end of the book, say). The confirmation shows
    ///     it, so the user confirms the time that plays; the row shows the chapter's own start.
    init(
        chapter: ItemDetailModel.ChapterRow, position: Int, bookTitle: String, playbackStart: TimeInterval,
        locale: Locale
    ) {
        title =
            chapter.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? L10n.string(
                "LabelItemDetailChapterUntitled", position.formatted(.number.locale(locale)), locale: locale)
            : chapter.title
        startText = DurationStyle.timestamp.string(chapter.start, locale: locale)
        durationText = DurationStyle.timestamp.string(chapter.duration, locale: locale)
        accessibilityLabel = L10n.string(
            "LabelItemDetailChapterAccessibility", title,
            DurationStyle.timestamp.accessibilityString(chapter.start, locale: locale),
            DurationStyle.timestamp.accessibilityString(chapter.duration, locale: locale), locale: locale)
        confirmMessage = L10n.string(
            "MessageConfirmPlaybackTime", bookTitle, DurationStyle.timestamp.string(playbackStart, locale: locale),
            locale: locale)
    }
}
