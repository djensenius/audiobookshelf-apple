import ABSAppModel
import ABSCore
import ABSData
import ABSUI
import SwiftUI

/// The loaded book: cover, title, actions, progress, metadata and description (legacy
/// `index.vue`), then the chapters, tracks and ebook files full width. Compact width, or any
/// width too narrow for two columns (``ItemDetailLayout``), stacks everything; otherwise the
/// cover, actions and progress sit beside the title, metadata and description. Across a fold
/// running down through it (iOS 27.1 and later), it splits at the fold instead
/// (``DetailArrangement``).
///
/// Play and chapters start playback through the environment's `playItem`, which is `nil` while
/// signed out (and until the shell provides it), so starts are disabled then, while a start is
/// in progress, and while the item is gone. Pause, Resume and Play Again become available once
/// playback is loaded, even if the original play task is still awaiting Now Playing activation.
/// A failed start shows an alert through `playFailure`.
struct ItemDetailContent: View {
    let model: ItemDetailModel
    let details: ItemDetailModel.Details
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.playItem) private var playItem
    @Environment(\.currentPlayback) private var playback
    @Environment(\.serverID) private var serverID
    @Environment(SessionTranscriptModel.self) private var transcription: SessionTranscriptModel?
    @State private var showsTranscript = false
    @State private var showsFullscreenCover = false
    /// Here rather than in ``ItemDetailActions``, which compact and regular width build in
    /// different places, so a size class change mid-start keeps it.
    @State private var isStarting = false
    @State private var playFailure: ItemDetailPlayFailure?
    /// The chapter whose confirmation is showing.
    @State private var pendingChapter: PendingChapter?
    @State private var goneState = ItemDetailGoneState()
    /// The scroll view's width, which doesn't depend on the layout chosen from it.
    @State private var width: CGFloat?

    var body: some View {
        let snapshot = ItemDetailGoneState.Snapshot(model: model)
        let isGone = goneState.isGone(snapshot)
        let refreshFailure = ItemDetailRefreshFailure(model: model, isGone: isGone)
        let canStart =
            playItem != nil && !isStarting && !isGone
            && ItemDetailPlaybackSnapshot.canStart(playback: playback)
        let button = ItemDetailPlayPresentation.button(
            model.playButton, playback: playback, serverID: serverID, itemID: model.itemID)
        let pauseTarget =
            !isGone && model.playButton != .unavailable
            ? ItemDetailPauseTarget(playback: playback, serverID: serverID, itemID: model.itemID) : nil
        let resumeTarget =
            !isGone && playItem != nil && model.playButton != .unavailable
            ? ItemDetailResumeTarget(playback: playback, serverID: serverID, itemID: model.itemID) : nil
        let playbackSnapshot = ItemDetailPlaybackSnapshot(playback)
        let playbackActions = ItemDetailActions(
            model: model, button: button, canPlay: canStart || resumeTarget != nil, canPause: pauseTarget != nil
        ) {
            guard !goneState.isGone(ItemDetailGoneState.Snapshot(model: model)), model.playButton != .unavailable
            else { return }
            if let pauseTarget {
                pauseTarget.pause(ifCurrent: playback)
                return
            }
            if let resumeTarget {
                Task {
                    await resumeTarget.resume(ifCurrent: playback) {
                        !goneState.isGone(ItemDetailGoneState.Snapshot(model: model))
                            && model.playButton != .unavailable
                    }
                }
                return
            }
            guard canStart, playbackSnapshot.isCurrent(playback) else { return }
            // `0` for Play again, so a finished book starts over; `nil` resumes from the server's
            // position.
            play(startTime: ItemDetailPlayPresentation.startTime(for: button), snapshot: playbackSnapshot)
        }
        let actions = VStack(alignment: .leading, spacing: ABSSpacing.medium) {
            playbackActions
            if model.mediaType == .book, model.hasAudio {
                Button {
                    showsTranscript = true
                } label: {
                    Label(L10n.string("ButtonSessionTranscript"), systemImage: "text.alignleading")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .disabled(transcription == nil || serverID == nil || isGone)
            }
        }
        ScrollView {
            VStack(alignment: .leading, spacing: ABSSpacing.large) {
                refreshBanner(refreshFailure)
                if ItemDetailLayout.usesStackedLayout(width: width, sizeClass: horizontalSizeClass) {
                    cover(maxWidth: 240)
                        .frame(maxWidth: .infinity)
                    ItemDetailHeader(details: details)
                    actions
                    ItemDetailProgress(model: model)
                    ItemDetailMetadata(details: details)
                    description
                } else {
                    HStack(alignment: .top, spacing: ItemDetailLayout.columnSpacing) {
                        VStack(alignment: .leading, spacing: ABSSpacing.large) {
                            cover(maxWidth: ItemDetailLayout.sideColumnWidth)
                            actions
                            ItemDetailProgress(model: model)
                        }
                        .frame(width: ItemDetailLayout.sideColumnWidth)
                        VStack(alignment: .leading, spacing: ABSSpacing.large) {
                            ItemDetailHeader(details: details)
                            ItemDetailMetadata(details: details)
                            description
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                tables(canPlay: canStart)
            }
            .padding(ItemDetailLayout.padding)
            .frame(maxWidth: 1_000)
            .frame(maxWidth: .infinity)
        }
        .onGeometryChange(for: CGFloat.self) {
            $0.size.width
        } action: {
            width = $0
        }
        // Across a fold running down through it (book pose), the cover, title, actions, progress and metadata on one
        // side, the description and tables on the other (#85).
        .detailSplitAtFold {
            refreshBanner(refreshFailure)
            cover(maxWidth: ItemDetailLayout.sideColumnWidth)
                .frame(maxWidth: .infinity)
            ItemDetailHeader(details: details)
            actions
            ItemDetailProgress(model: model)
            ItemDetailMetadata(details: details)
        } secondary: {
            description
            tables(canPlay: canStart)
        }
        .refreshable { await model.load() }
        .absBackground()
        .onChange(of: snapshot, initial: true) { _, snapshot in goneState.update(snapshot) }
        // Drop a confirmation the item no longer matches.
        .onChange(of: model.chapters) { pendingChapter = nil }
        .onChange(of: isGone) { _, isGone in
            if isGone { pendingChapter = nil }
        }
        .alert(
            Text(verbatim: L10n.string("MessagePlaybackStartFailed")),
            isPresented: Binding {
                playFailure != nil
            } set: {
                if !$0 { playFailure = nil }
            },
            presenting: playFailure
        ) { _ in
        } message: { failure in
            Text(verbatim: failure.message)
        }
        // A centred alert, as legacy `Dialog.confirm`; a confirmation dialog would be a popover
        // anchored to the whole scroll view on iPad.
        .alert(
            Text(verbatim: pendingChapter?.message ?? ""),
            isPresented: Binding {
                pendingChapter != nil
            } set: {
                if !$0 { pendingChapter = nil }
            },
            presenting: pendingChapter
        ) { pending in
            Button {
                // The item may have changed while the alert was up; play only the confirmed time.
                guard canStart, let startTime = model.chapterToPlay(confirming: pending.chapter),
                    startTime == pending.startTime
                else { return }
                play(startTime: startTime, snapshot: ItemDetailPlaybackSnapshot(playback))
            } label: {
                Text(verbatim: L10n.string("ButtonPlay"))
            }
            Button(role: .cancel) {
            } label: {
                Text(verbatim: L10n.string("ButtonCancel"))
            }
        }
        .sheet(isPresented: $showsTranscript) {
            if let transcription, let serverID {
                TranscriptView(
                    model: transcription,
                    key: MediaKey(serverConnectionID: serverID, libraryItemId: model.itemID), title: details.title)
            } else {
                Button {
                    showsTranscript = false
                } label: {
                    Text(verbatim: L10n.string("ButtonDone"))
                }
                .padding()
                .frame(minWidth: 300, minHeight: 200)
            }
        }
        .modifier(
            ReaderPresenter(
                libraryID: model.item?.libraryId, itemID: model.itemID, title: details.title,
                file: model.readerEbookFile)
        )
        #if os(iOS)
            .fullScreenCover(isPresented: $showsFullscreenCover) { fullscreenCover }
        #else
            .sheet(isPresented: $showsFullscreenCover) {
                fullscreenCover.frame(minWidth: 480, minHeight: 640)
            }
        #endif
    }

    /// Starts playback from `startTime`, or from the server's position when it's `nil`, and
    /// shows an alert if that fails.
    private func play(startTime: TimeInterval?, snapshot: ItemDetailPlaybackSnapshot) {
        guard let playItem, !isStarting else { return }
        let itemID = model.itemID
        isStarting = true
        Task {
            defer { isStarting = false }
            guard !goneState.isGone(ItemDetailGoneState.Snapshot(model: model)), model.playButton != .unavailable
            else { return }
            do {
                try await snapshot.playIfCurrent(
                    playback: playback, action: playItem, itemID: itemID, startTime: startTime)
            } catch {
                guard let failure = ItemDetailPlayFailure(error: error) else { return }
                Log.playback.error(
                    "Couldn't play \(itemID, privacy: .private(mask: .hash)): \(failure.message, privacy: .private)")
                playFailure = failure
            }
        }
    }

    @ViewBuilder private func refreshBanner(_ failure: ItemDetailRefreshFailure?) -> some View {
        if let failure {
            ItemDetailRefreshFailedBanner(messageKey: failure.messageKey) {
                Task { await model.load() }
            }
        }
    }

    /// The chapters, tracks and ebook files; a chapter asks before it plays.
    private func tables(canPlay: Bool) -> some View {
        ItemDetailTables(model: model, bookTitle: details.title, canPlayChapters: model.canPlayChapters && canPlay) {
            chapter, presentation in
            pendingChapter = PendingChapter(
                chapter: chapter, startTime: model.startTime(for: chapter), message: presentation.confirmMessage)
        }
    }

    private func cover(maxWidth: CGFloat) -> some View {
        Button {
            showsFullscreenCover = true
        } label: {
            ItemDetailCover(model: model, details: details, bucket: .medium, showsProgress: true)
                .frame(maxWidth: maxWidth)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: L10n.string("LabelItemDetailCover")))
        .accessibilityHint(Text(verbatim: L10n.string("LabelItemDetailCoverHint")))
    }

    private var fullscreenCover: some View {
        NavigationStack {
            ItemDetailCover(model: model, details: details, bucket: .large, showsProgress: false)
                .padding(ABSSpacing.large)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: L10n.string("LabelItemDetailCover")))
                .accessibilityValue(Text(verbatim: details.title))
                .accessibilityAddTraits(.isImage)
                .absBackground()
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button {
                            showsFullscreenCover = false
                        } label: {
                            Label {
                                Text(verbatim: L10n.string("ButtonItemDetailClose"))
                            } icon: {
                                Image(systemName: "xmark")
                            }
                        }
                    }
                }
        }
    }

    @ViewBuilder private var description: some View {
        if let description = details.description {
            VStack(alignment: .leading, spacing: ABSSpacing.small) {
                Text(verbatim: L10n.string("LabelDescription"))
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                ExpandableText(html: description)
            }
        }
    }
}

/// The cover through the environment's image pipeline; hidden from VoiceOver, since its button
/// or container speaks for it.
private struct ItemDetailCover: View {
    let model: ItemDetailModel
    let details: ItemDetailModel.Details
    let bucket: ImageWidthBucket
    let showsProgress: Bool
    @Environment(\.serverID) private var serverID
    private var libraries = LibraryCoverSettings()

    var body: some View {
        let progress = model.progressFraction
        CoverView(
            key: serverID.flatMap { model.summary?.coverKey(serverID: $0, bucket: bucket) }, title: details.title,
            author: details.authors.first?.name,
            shape: CoverShape(
                isPodcast: model.mediaType == .podcast,
                librarySettings: libraries.settings(forLibrary: model.item?.libraryId)),
            progress: showsProgress && progress > 0 ? progress : nil,
            isFinished: showsProgress && model.isFinished, accessibility: .hidden)
    }
}

/// The title with its badges, and the subtitle.
private struct ItemDetailHeader: View {
    let details: ItemDetailModel.Details

    var body: some View {
        VStack(alignment: .leading, spacing: ABSSpacing.xSmall) {
            HStack(alignment: .firstTextBaseline, spacing: ABSSpacing.xSmall) {
                Text(verbatim: details.title)
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                if details.isExplicit { ExplicitBadge() }
                if details.isAbridged { AbridgedBadge() }
            }
            .font(.title2)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("item.title")
            if let subtitle = details.subtitle {
                Text(verbatim: subtitle)
                    .font(.title3)
                    .foregroundStyle(ABSColor.mutedForeground)
            }
        }
    }
}

/// A chapter waiting for the user to confirm playing it.
private struct PendingChapter {
    let chapter: ItemDetailModel.ChapterRow
    /// ``ItemDetailModel/startTime(for:)`` when asked, which `message` shows.
    let startTime: TimeInterval
    /// The confirmation's question.
    let message: String
}

/// Play (or Pause, Resume, Play again, Missing), Read and Download.
///
/// Play calls `onPlay`, which ``ItemDetailContent`` provides. Read opens the ebook through
/// `openReader` (``ReaderPresenter``), and ``ItemDownloadButton`` downloads a book with audio.
private struct ItemDetailActions: View {
    let model: ItemDetailModel
    let button: ItemDetailModel.PlayButton
    @Environment(\.openReader) private var openReader
    /// There's a `playItem` action, no start in progress, and the item isn't gone from the server
    /// (``ItemDetailGoneState``).
    let canPlay: Bool
    let canPause: Bool
    let onPlay: () -> Void

    var body: some View {
        let play = ItemDetailPlayPresentation(
            button: button, isMissing: model.isMissing, canPlay: canPlay, canPause: canPause)
        HStack(spacing: ABSSpacing.small) {
            Button(action: onPlay) {
                let label = Label {
                    Text(verbatim: L10n.string(play.titleKey))
                } icon: {
                    Image(systemName: play.systemImage)
                }
                // At accessibility sizes the regular-width side column (300 points) can't fit the
                // icon beside the title and the other buttons, which broke "Play" mid-word; the
                // title alone fits. A longer localized title shrinks to 80% on one line rather than
                // breaking mid-word, and only then truncates (VoiceOver still reads it whole). #698
                ViewThatFits(in: .horizontal) {
                    label
                    label.labelStyle(.titleOnly).lineLimit(1).minimumScaleFactor(0.8)
                }
                .frame(maxWidth: .infinity)
                .onAccentForeground()
            }
            .buttonStyle(.borderedProminent)
            .disabled(!play.isEnabled)
            .accessibilityIdentifier("item.play")
            if model.hasEbook {
                Button {
                    openReader?()
                } label: {
                    Label {
                        Text(verbatim: L10n.string("ButtonRead"))
                    } icon: {
                        Image(systemName: "book")
                    }
                    .labelStyle(.iconOnly)
                }
                .buttonStyle(.bordered)
                .disabled(!model.isReadEnabled || openReader == nil)
            }
            if model.hasAudio {
                ItemDownloadButton(libraryItemID: model.itemID, item: model.item)
            }
        }
        .controlSize(.large)
    }
}

/// The user's progress: a bar with the percentage, and the time left or when they finished.
private struct ItemDetailProgress: View {
    let model: ItemDetailModel
    @Environment(\.locale) private var locale

    var body: some View {
        let fraction = model.progressFraction
        if let text = ItemDetailProgressText(
            fraction: fraction, isFinished: model.isFinished, timeRemaining: model.timeRemaining,
            finishedAt: model.finishedAt, locale: locale)
        {
            VStack(alignment: .leading, spacing: ABSSpacing.xSmall) {
                HStack {
                    Text(verbatim: L10n.string("LabelYourProgress"))
                    Spacer(minLength: ABSSpacing.small)
                    Text(verbatim: text.percent)
                        .monospacedDigit()
                }
                .font(.subheadline.weight(.semibold))
                ProgressView(value: model.isFinished ? 1 : min(max(fraction, 0), 1))
                    .tint(model.isFinished ? ABSColor.success : ABSColor.progress)
                    .accessibilityHidden(true)
                if let detail = text.detail {
                    Text(verbatim: detail)
                        .font(.footnote)
                        .foregroundStyle(ABSColor.mutedForeground)
                }
            }
            .padding(ABSSpacing.medium)
            .background(ABSColor.secondarySurface, in: .rect(cornerRadius: ABSRadius.medium))
            .accessibilityElement(children: .combine)
        }
    }
}

/// Shown above the retained item when a reload fails or finds the item gone; the podcast screen
/// shows it too.
struct ItemDetailRefreshFailedBanner: View {
    /// `MessageItemDetailRefreshFailed`, or `MessageItemDetailNotFound` when the item is gone.
    let messageKey: String
    let retry: () -> Void

    var body: some View {
        HStack(spacing: ABSSpacing.medium) {
            Label {
                Text(verbatim: L10n.string(messageKey))
            } icon: {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(ABSColor.mutedForeground)
                    .accessibilityHidden(true)
            }
            Spacer(minLength: ABSSpacing.small)
            Button(action: retry) {
                Text(verbatim: L10n.string("ButtonRetry"))
            }
            .buttonStyle(.borderless)
        }
        .font(.footnote)
        .padding(ABSSpacing.medium)
        .background(ABSColor.secondarySurface, in: .rect(cornerRadius: ABSRadius.medium))
    }
}
