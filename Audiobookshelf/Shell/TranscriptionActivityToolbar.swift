import ABSAppModel
import ABSUI
import SwiftUI

/// Keeps a running, app-owned transcription visible after the transcript sheet is dismissed.
/// This is an in-app status affordance; it does not promise execution while iOS suspends or kills
/// the process.
struct TranscriptionActivityToolbar: ToolbarContent {
    @Environment(SessionTranscriptModel.self) private var transcription: SessionTranscriptModel?

    var body: some ToolbarContent {
        if let transcription, transcription.isBusy || transcription.notice != nil {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    if transcription.isBusy {
                        if let progress = transcription.generationProgress {
                            Text(verbatim: Self.status(progress, title: transcription.activeTitle))
                            if progress.phase != .cancelling {
                                Button(role: .destructive) {
                                    transcription.cancelByUser()
                                } label: {
                                    Text(verbatim: L10n.string("ButtonCancel"))
                                }
                            }
                        } else {
                            Text(verbatim: L10n.string("LabelTranscriptInProgress"))
                        }
                    }
                    if let notice = transcription.notice {
                        Text(
                            verbatim: Self.noticeMessage(
                                notice, limit: transcription.limitationReason(for: notice.key)))
                        Button(L10n.string("ButtonDone")) { transcription.clearNotice() }
                    }
                } label: {
                    Label {
                        Text(
                            verbatim: L10n.string(
                                transcription.isBusy ? "LabelTranscriptInProgress" : "LabelTranscriptNotice"))
                    } icon: {
                        Image(systemName: transcription.isBusy ? "waveform" : "exclamationmark.bubble")
                    }
                }
                .accessibilityLabel(
                    Text(
                        verbatim: L10n.string(
                            transcription.isBusy ? "LabelTranscriptInProgress" : "LabelTranscriptNotice"))
                )
                .accessibilityValue(Text(verbatim: Self.accessibilityValue(transcription)))
                .help(
                    Text(
                        verbatim: L10n.string(
                            transcription.isBusy ? "LabelTranscriptInProgress" : "LabelTranscriptNotice"))
                )
                .accessibilityIdentifier("transcription.activity")
            }
            .visibilityPriority(.high)
        }
    }

    private static func status(_ progress: SessionTranscriptProgress, title: String?) -> String {
        let detail: String
        switch progress.phase {
        case .checkingSession:
            detail = L10n.string("MessageTranscriptCheckingSession")
        case .preparingAudio:
            detail = L10n.string("MessageTranscriptPreparingAudio")
        case .linkingAudio:
            detail = L10n.string("MessageTranscriptLinkingAudio")
        case .transcribing:
            guard let track = progress.currentTrack else { return L10n.string("LabelTranscriptInProgress") }
            if let fraction = progress.fractionCompleted {
                detail = L10n.string(
                    "MessageTranscriptTrackProgress", track.formatted(), progress.trackCount.formatted(),
                    fraction.formatted(.percent.precision(.fractionLength(0))))
            } else {
                detail = L10n.string(
                    "MessageTranscriptTrackProgressIndeterminate", track.formatted(), progress.trackCount.formatted())
            }
        case .finalizing:
            detail = L10n.string("MessageTranscriptFinalizing")
        case .cancelling:
            detail = L10n.string("MessageTranscriptCancelling")
        }
        guard let title else { return detail }
        return L10n.string("MessageTranscriptRunningForItem", title, detail)
    }

    private static func noticeMessage(
        _ notice: SessionTranscriptNotice, limit: SessionTranscriptLimitReason? = nil
    ) -> String {
        let detail: String
        switch notice.kind {
        case .cancelled:
            detail = L10n.string("MessageTranscriptCancelled")
        case .failed:
            detail = L10n.string("MessageTranscriptGenerationFailed")
        case .limitationReached:
            switch limit {
            case .downloadedBookBytes: detail = L10n.string("MessageTranscriptBookTooLarge")
            case .downloadCapacity: detail = L10n.string("MessageTranscriptCapacityLimit")
            case .singleAudioFileBytes: detail = L10n.string("MessageTranscriptInputFileTooLarge")
            case .singleAudioFileDuration: detail = L10n.string("MessageTranscriptDurationLimit")
            case .trackCount: detail = L10n.string("MessageTranscriptTrackLimit")
            case .transcriptOutput: detail = L10n.string("MessageTranscriptOutputLimit")
            case .downloadMetadata: detail = L10n.string("MessageTranscriptMetadataLimit")
            case .none: detail = L10n.string("MessageTranscriptLimitsReached")
            }
        case .playbackChanged:
            detail = L10n.string("MessageTranscriptPlaybackChanged")
        case .sourceChanged:
            detail = L10n.string("MessageTranscriptSourceChanged")
        case .downloadRequired:
            detail = L10n.string("MessageTranscriptDownloadRequired")
        case .snapshotBusy:
            detail = L10n.string("MessageTranscriptSnapshotBusy")
        case .snapshotUnavailable:
            detail = L10n.string("MessageTranscriptSnapshotUnavailable")
        }
        guard let title = notice.title else { return detail }
        return L10n.string("MessageTranscriptNoticeForItem", title, detail)
    }

    private static func accessibilityValue(_ transcription: SessionTranscriptModel) -> String {
        if transcription.isBusy, let progress = transcription.generationProgress {
            return status(progress, title: transcription.activeTitle)
        }
        if let notice = transcription.notice {
            return noticeMessage(notice, limit: transcription.limitationReason(for: notice.key))
        }
        return L10n.string("LabelTranscriptInProgress")
    }
}
