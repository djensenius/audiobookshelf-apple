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
    @State private var followsAudio = true
    @State private var gestureActive = false
    @State private var top: SessionTranscriptModel.ParagraphID?

    var body: some View {
        let currentParagraph = model.currentParagraph(for: key)
        NavigationStack {
            VStack(alignment: .leading, spacing: ABSSpacing.medium) {
                disclosure
                    .padding(.horizontal)
                if let transcript = model.transcript(for: key) {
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
                    if linked {
                        Text(verbatim: L10n.string("MessageTranscriptLinkedReading"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal)
                    }
                    if currentParagraph == nil {
                        Text(verbatim: L10n.string("MessageTranscriptTimingGap"))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal)
                    }
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: ABSSpacing.medium) {
                            ForEach(model.paragraphIDs(for: key), id: \.self) { id in
                                let cue = transcript.cues[id.cueIndex]
                                Button {
                                    Task { await model.userRead(id, for: key) }
                                } label: {
                                    VStack(alignment: .leading, spacing: ABSSpacing.small) {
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
                                        currentParagraph == id
                                            ? Color.accentColor.opacity(0.12) : Color.clear,
                                        in: RoundedRectangle(cornerRadius: 12))
                                }
                                .buttonStyle(.plain)
                                .id(id)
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
                        let wasLinked = linked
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
            if model.transcript(for: key) == nil {
                Button {
                    model.generate(for: key)
                } label: {
                    Text(verbatim: L10n.string("ButtonTranscriptGenerate"))
                }
                .buttonStyle(.borderedProminent)
                .disabled(!model.isAvailable || model.isBusy)
            }
            if !model.isAvailable {
                Text(verbatim: L10n.string("MessageTranscriptUnavailable"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if model.isBusy {
                ProgressView()
                Button {
                    model.cancel()
                } label: {
                    Text(verbatim: L10n.string("ButtonCancel"))
                }
            }
            if let status = model.unavailable {
                Text(verbatim: L10n.string(Self.unavailableKey(status)))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if model.limitationReached {
                Text(verbatim: L10n.string("MessageTranscriptLimitsReached"))
                    .foregroundStyle(.secondary)
            }
            if model.failed {
                Text(verbatim: L10n.string("MessageTranscriptGenerationFailed"))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private static func unavailableKey(_ status: SpeechAssetStatus) -> String {
        switch status {
        case .unsupported: "MessageTranscriptSpeechUnsupported"
        case .supported: "MessageTranscriptSpeechNotInstalled"
        case .downloading: "MessageTranscriptSpeechDownloading"
        case .unknown: "MessageTranscriptSpeechUnknown"
        }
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
