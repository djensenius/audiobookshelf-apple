import ABSAppModel
import ABSData
import ABSUI
import SwiftUI

/// A real session-only route. Merely presenting it never starts playback or seeks.
struct TranscriptView: View {
    let model: SessionTranscriptModel
    let key: MediaKey
    let title: String
    @Environment(\.dismiss) private var dismiss
    @State private var linked = false
    @State private var isLinkingTranscript = false
    @State private var transcriptLinkFailed = false
    @State private var followsAudio = true
    @State private var gestureActive = false
    @State private var top: SessionTranscriptModel.ParagraphID?
    @State private var selectedLocaleIdentifier = ""

    var body: some View {
        let currentParagraph = model.currentParagraph(for: key)
        NavigationStack {
            VStack(alignment: .leading, spacing: ABSSpacing.medium) {
                disclosure
                    .padding(.horizontal)
                if let transcript = model.transcript(for: key) {
                    if model.isPlaybackLinked(for: key) {
                        HStack {
                            Toggle(isOn: $linked) {
                                Text(verbatim: L10n.string("LabelTranscriptLinkedReading"))
                            }
                            Button {
                                followsAudio = true
                                follow(currentParagraph)
                            } label: {
                                Text(verbatim: L10n.string("ButtonTranscriptFollowAudio"))
                            }
                        }
                        .padding(.horizontal)
                    } else {
                        VStack(alignment: .leading, spacing: ABSSpacing.small) {
                            Text(
                                verbatim: L10n.string(
                                    model.hasRetainedSource(for: key)
                                        ? "MessageTranscriptStandaloneReady" : "MessageTranscriptSourceReleased")
                            )
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            if model.canLinkTranscriptToCurrentPlayback(for: key) {
                                Button {
                                    Task {
                                        isLinkingTranscript = true
                                        transcriptLinkFailed = false
                                        let didLink = await model.linkTranscriptToCurrentPlayback(for: key)
                                        isLinkingTranscript = false
                                        transcriptLinkFailed = !didLink
                                        // Linking the audio source does not silently opt into
                                        // transcript-driven seeking/progress; keep the existing
                                        // explicit linked-reading toggle as the separate choice.
                                        if didLink {
                                            followsAudio = true
                                            linked = false
                                        }
                                    }
                                } label: {
                                    if isLinkingTranscript {
                                        ProgressView()
                                            .accessibilityLabel(
                                                Text(verbatim: L10n.string("LabelTranscriptLinkingPlayer")))
                                    } else {
                                        Text(verbatim: L10n.string("ButtonTranscriptLinkPlayer"))
                                    }
                                }
                                .disabled(isLinkingTranscript)
                            }
                            if model.canReleaseRetainedSource(for: key) {
                                Button {
                                    _ = model.releaseRetainedSource(for: key)
                                } label: {
                                    Text(verbatim: L10n.string("ButtonTranscriptReleaseSource"))
                                }
                            }
                            if transcriptLinkFailed {
                                Text(verbatim: L10n.string("MessageTranscriptLinkFailed"))
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.horizontal)
                    }
                    if linked && model.isPlaybackLinked(for: key) {
                        Text(verbatim: L10n.string("MessageTranscriptLinkedReading"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal)
                    }
                    if model.isPlaybackLinked(for: key), currentParagraph == nil {
                        Text(verbatim: L10n.string("MessageTranscriptTimingGap"))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal)
                    }
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: ABSSpacing.medium) {
                            ForEach(model.paragraphIDs(for: key), id: \.self) { id in
                                let cue = transcript.cues[id.cueIndex]
                                let content = VStack(alignment: .leading, spacing: ABSSpacing.small) {
                                    Text(verbatim: cue.segment.text)
                                        .font(.body)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    if cue.isClipped {
                                        Text(verbatim: L10n.string("LabelTranscriptPartialTiming"))
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .padding()
                                .background(
                                    currentParagraph == id && model.isPlaybackLinked(for: key)
                                        ? Color.accentColor.opacity(0.12) : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 12))
                                if model.isPlaybackLinked(for: key) {
                                    Button {
                                        Task { await model.userRead(id, for: key) }
                                    } label: {
                                        content
                                    }
                                    .buttonStyle(.plain)
                                    .id(id)
                                } else {
                                    content
                                        .accessibilityAddTraits(.isStaticText)
                                        .id(id)
                                }
                            }
                        }
                        .scrollTargetLayout()
                        .padding(.horizontal)
                    }
                    .scrollPosition(id: $top, anchor: .top)
                    .onScrollPhaseChange { old, new in
                        gestureActive = new == .tracking || new == .interacting || new == .decelerating
                        if new == .interacting { followsAudio = false }
                        let settledTop = top
                        let wasLinked = linked && model.isPlaybackLinked(for: key)
                        Task {
                            await model.scrollSettled(
                                from: Self.phase(old), to: Self.phase(new), top: settledTop,
                                linked: wasLinked, key: key)
                        }
                    }
                    .onChange(of: currentParagraph, initial: true) { _, id in
                        if followsAudio { follow(id) }
                    }
                } else {
                    ContentUnavailableView {
                        Label(L10n.string("HeaderSessionTranscript"), systemImage: "text.alignleading")
                    } description: {
                        Text(verbatim: L10n.string("MessageTranscriptSessionEmpty"))
                    }
                }
            }
            .padding(.top)
            .navigationTitle(title)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        dismiss()
                    } label: {
                        Text(verbatim: L10n.string("ButtonDone"))
                    }
                }
            }
            .absBackground()
        }
        .task {
            await model.loadSupportedSpeechLocales()
            guard selectedLocaleIdentifier.isEmpty,
                let current = model.supportedSpeechLocales.first(where: {
                    Self.normalizedLocaleID($0.identifier) == Self.normalizedLocaleID(Locale.current.identifier)
                })
            else { return }
            selectedLocaleIdentifier = current.identifier
        }
        .task(id: selectedLocaleIdentifier) {
            model.clearStartIssue()
            guard let selectedLocale else { return }
            await model.refreshSpeechAssetStatus(for: selectedLocale)
        }
        .onChange(of: model.isInstallingSpeechAssets) { wasInstalling, isInstalling in
            guard wasInstalling, !isInstalling, let selectedLocale,
                model.assetStatus(for: selectedLocale) == nil
            else { return }
            Task { await model.refreshSpeechAssetStatus(for: selectedLocale) }
        }
        .onDisappear { model.dismiss(for: key) }
        .frame(minWidth: 300, minHeight: 400)
    }

    private var disclosure: some View {
        VStack(alignment: .leading, spacing: ABSSpacing.small) {
            Text(verbatim: L10n.string("LabelTranscriptExperimental"))
                .font(.headline)
            Text(verbatim: L10n.string("MessageTranscriptSessionOnly"))
                .font(.callout)
                .foregroundStyle(.secondary)
            speechAssetInstallProgress
            if model.transcript(for: key) == nil || !model.hasRetainedSource(for: key) {
                if model.isAvailable {
                    if model.didLoadSupportedSpeechLocales && model.supportedSpeechLocales.isEmpty {
                        Text(verbatim: L10n.string("MessageTranscriptSpeechUnsupported"))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Button(L10n.string("ButtonRetry")) {
                            Task { await model.loadSupportedSpeechLocales() }
                        }
                    } else if !model.didLoadSupportedSpeechLocales {
                        ProgressView()
                            .accessibilityLabel(
                                Text(verbatim: L10n.string("LabelTranscriptLanguagesLoading")))
                    } else {
                        Picker(selection: $selectedLocaleIdentifier) {
                            Text(verbatim: L10n.string("LabelTranscriptChooseLanguage")).tag("")
                            ForEach(model.supportedSpeechLocales, id: \.identifier) { locale in
                                Text(verbatim: Self.localeName(locale)).tag(locale.identifier)
                            }
                        } label: {
                            Text(verbatim: L10n.string("LabelTranscriptLanguage"))
                        }
                        .disabled(model.isBusy)
                        Text(verbatim: L10n.string("MessageTranscriptSpeechAssetsDownloadDisclosure"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Button {
                    guard let selectedLocale else { return }
                    model.generate(for: key, locale: selectedLocale, itemTitle: title)
                } label: {
                    if model.failed(for: key)
                        || model.notice(for: key)?.kind == .playbackChanged
                        || model.notice(for: key)?.kind == .sourceChanged
                    {
                        Text(verbatim: L10n.string("ButtonRetry"))
                    } else {
                        Text(verbatim: L10n.string("ButtonTranscriptGenerate"))
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canGenerate)
                speechAssetActions
            }
            if !model.isAvailable {
                Text(verbatim: L10n.string("MessageTranscriptUnavailable"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if model.isBusy, model.activeKey == key {
                if let progress = model.generationProgress {
                    VStack(alignment: .leading, spacing: ABSSpacing.small) {
                        if let fraction = progress.fractionCompleted {
                            ProgressView(value: fraction)
                                .accessibilityLabel(Text(verbatim: L10n.string("LabelTranscriptProgress")))
                                .accessibilityValue(Text(verbatim: Self.progressValue(fraction)))
                        } else {
                            ProgressView()
                                .accessibilityLabel(Text(verbatim: L10n.string("LabelTranscriptInProgress")))
                        }
                        Text(
                            verbatim: Self.runningMessage(
                                title: model.activeTitle ?? title,
                                progress: Self.progressMessage(progress))
                        )
                        .font(.callout)
                        if progress.phase != .cancelling {
                            Text(verbatim: L10n.string("MessageTranscriptCanBrowseWhileGenerating"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                } else {
                    ProgressView()
                        .accessibilityLabel(Text(verbatim: L10n.string("LabelTranscriptInProgress")))
                }
                if model.generationProgress?.phase != .cancelling {
                    Button {
                        model.cancelByUser()
                    } label: {
                        Text(verbatim: L10n.string("ButtonCancel"))
                    }
                }
            } else if model.isBusy {
                if let activeTitle = model.activeTitle {
                    Text(verbatim: L10n.string("MessageTranscriptAnotherItemRunning", activeTitle))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    Text(verbatim: L10n.string("MessageTranscriptPreviousSessionStopping"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            if let notice = model.notice(for: key) {
                VStack(alignment: .leading, spacing: ABSSpacing.small) {
                    Text(
                        verbatim: L10n.string(
                            "MessageTranscriptNoticeForItem", notice.title ?? title,
                            Self.noticeMessage(notice.kind, limit: model.limitationReason(for: key)))
                    )
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    Button(L10n.string("ButtonDone")) { model.clearNotice() }
                        .buttonStyle(.bordered)
                }
            } else if !model.isBusy, model.limitationReached(for: key) {
                Text(verbatim: Self.noticeMessage(.limitationReached, limit: model.limitationReason(for: key)))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else if !model.isBusy, model.failed(for: key) {
                Text(verbatim: Self.noticeMessage(.failed))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if let startIssueMessage {
                Text(verbatim: startIssueMessage)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var selectedLocale: Locale? {
        model.supportedSpeechLocales.first { $0.identifier == selectedLocaleIdentifier }
    }

    private var effectiveAssetStatus: SpeechAssetStatus? {
        guard let selectedLocale else { return nil }
        return model.assetStatus(for: selectedLocale)
    }

    private var canGenerate: Bool {
        model.isAvailable && !model.isBusy && selectedLocale != nil && effectiveAssetStatus == .installed
    }

    private var startIssueMessage: String? {
        switch model.startIssue(for: key) {
        case .unavailable, .alreadyRunning, .installingSpeechAssets, .none:
            nil
        case .noActiveSession, .sessionNotReady:
            L10n.string("MessageTranscriptSessionNotReady")
        case .differentAccount:
            L10n.string("MessageTranscriptDifferentAccount")
        case .playbackNotReady:
            L10n.string("MessageTranscriptPlaybackNotReady")
        }
    }

    private static func noticeMessage(
        _ kind: SessionTranscriptNotice.Kind, limit: SessionTranscriptLimitReason? = nil
    ) -> String {
        switch kind {
        case .cancelled:
            L10n.string("MessageTranscriptCancelled")
        case .failed:
            L10n.string("MessageTranscriptGenerationFailed")
        case .limitationReached:
            switch limit {
            case .downloadedBookBytes: L10n.string("MessageTranscriptBookTooLarge")
            case .downloadCapacity: L10n.string("MessageTranscriptCapacityLimit")
            case .singleAudioFileBytes: L10n.string("MessageTranscriptInputFileTooLarge")
            case .singleAudioFileDuration: L10n.string("MessageTranscriptDurationLimit")
            case .trackCount: L10n.string("MessageTranscriptTrackLimit")
            case .transcriptOutput: L10n.string("MessageTranscriptOutputLimit")
            case .downloadMetadata: L10n.string("MessageTranscriptMetadataLimit")
            case .none: L10n.string("MessageTranscriptLimitsReached")
            }
        case .playbackChanged:
            L10n.string("MessageTranscriptPlaybackChanged")
        case .sourceChanged:
            L10n.string("MessageTranscriptSourceChanged")
        case .downloadRequired:
            L10n.string("MessageTranscriptDownloadRequired")
        case .snapshotBusy:
            L10n.string("MessageTranscriptSnapshotBusy")
        case .snapshotUnavailable:
            L10n.string("MessageTranscriptSnapshotUnavailable")
        }
    }

    static func runningMessage(title: String, progress: String) -> String {
        L10n.string("MessageTranscriptRunningForItem", title, progress)
    }

    private static func progressMessage(_ progress: SessionTranscriptProgress) -> String {
        switch progress.phase {
        case .checkingSession:
            return L10n.string("MessageTranscriptCheckingSession")
        case .preparingAudio:
            return L10n.string("MessageTranscriptPreparingAudio")
        case .linkingAudio:
            return L10n.string("MessageTranscriptLinkingAudio")
        case .transcribing:
            guard let track = progress.currentTrack else { return L10n.string("LabelTranscriptInProgress") }
            if let fraction = progress.fractionCompleted {
                return L10n.string(
                    "MessageTranscriptTrackProgress", track.formatted(), progress.trackCount.formatted(),
                    progressValue(fraction))
            }
            return L10n.string(
                "MessageTranscriptTrackProgressIndeterminate", track.formatted(), progress.trackCount.formatted())
        case .finalizing:
            return L10n.string("MessageTranscriptFinalizing")
        case .cancelling:
            return L10n.string("MessageTranscriptCancelling")
        }
    }

    private static func progressValue(_ fraction: Double) -> String {
        fraction.formatted(.percent.precision(.fractionLength(0)))
    }

    @ViewBuilder private var speechAssetInstallProgress: some View {
        if model.isInstallingSpeechAssets, let locale = model.installingSpeechLocale {
            HStack {
                ProgressView()
                Text(verbatim: L10n.string("MessageTranscriptSpeechAssetsInstalling", Self.localeName(locale)))
                Button(L10n.string("ButtonCancel")) { model.cancelSpeechAssetInstall() }
            }
        }
    }

    @ViewBuilder private var speechAssetActions: some View {
        VStack(alignment: .leading, spacing: ABSSpacing.small) {
            if let locale = selectedLocale {
                switch effectiveAssetStatus {
                case .supported:
                    Text(verbatim: L10n.string("MessageTranscriptSpeechNotInstalled"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Button {
                        Task { await model.installSpeechAssets(for: locale) }
                    } label: {
                        Text(verbatim: L10n.string("ButtonTranscriptDownloadSpeechAssets", Self.localeName(locale)))
                    }
                    .disabled(model.isBusy || model.isInstallingSpeechAssets)
                case .none where model.isRefreshingSpeechAssetStatus(for: locale):
                    HStack {
                        ProgressView()
                        Text(verbatim: L10n.string("MessageTranscriptSpeechAssetsChecking"))
                    }
                case .downloading where !model.isInstallingSpeechAssets(for: locale):
                    Text(verbatim: L10n.string("MessageTranscriptSpeechDownloading"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Button(L10n.string("ButtonRetry")) {
                        Task { await model.refreshSpeechAssetStatus(for: locale) }
                    }
                    .disabled(model.isBusy)
                case .unknown:
                    Text(verbatim: L10n.string("MessageTranscriptSpeechUnknown"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Button(L10n.string("ButtonRetry")) {
                        Task { await model.refreshSpeechAssetStatus(for: locale) }
                    }
                    .disabled(model.isBusy)
                case .unsupported:
                    Text(verbatim: L10n.string("MessageTranscriptSpeechUnsupported"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                case .none:
                    Text(verbatim: L10n.string("MessageTranscriptSpeechUnknown"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Button(L10n.string("ButtonRetry")) {
                        Task { await model.refreshSpeechAssetStatus(for: locale) }
                    }
                    .disabled(model.isBusy)
                case .downloading, .installed:
                    EmptyView()
                }
                if model.assetInstallFailed(for: locale) {
                    Text(verbatim: L10n.string("MessageTranscriptSpeechAssetsInstallFailed"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private static func localeName(_ locale: Locale) -> String {
        Locale.current.localizedString(forIdentifier: locale.identifier) ?? locale.identifier
    }

    private static func normalizedLocaleID(_ identifier: String) -> String {
        identifier.replacingOccurrences(of: "_", with: "-").lowercased()
    }

    private func follow(_ id: SessionTranscriptModel.ParagraphID?) {
        guard !gestureActive, let id else { return }
        top = id
    }

    private static func phase(_ phase: SwiftUI.ScrollPhase) -> SessionTranscriptModel.ScrollPhase {
        switch phase {
        case .idle: .idle
        case .tracking: .tracking
        case .interacting: .interacting
        case .decelerating: .decelerating
        case .animating: .animating
        @unknown default: .animating
        }
    }
}
