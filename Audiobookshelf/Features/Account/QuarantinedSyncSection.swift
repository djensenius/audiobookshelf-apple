import ABSAppModel
import ABSUI
import SwiftUI

extension EnvironmentValues {
    /// The running account session's listening time kept after an ambiguous 403 (#724), with its
    /// Retry sync action; `nil` between sessions (``PlaybackEnvironment``).
    @Entry var quarantinedSync: QuarantinedSyncControl?
}

/// The Account screen's notice that this device is keeping listening time the server refused with
/// an ambiguous 403 (#724), and its Retry Sync button. Shows nothing while no time is kept.
struct QuarantinedSyncSection: View {
    @Environment(\.quarantinedSync) private var control
    @Environment(\.locale) private var locale

    var body: some View {
        if let control, control.listening.hasDisplayableDuration {
            Section {
                VStack(alignment: .leading, spacing: ABSSpacing.small) {
                    Text(verbatim: message(seconds: control.listening.seconds))
                    if control.lastRetryLeftTimeKept {
                        Text(verbatim: L10n.string("MessageListeningTimeStillNotSynced"))
                            .font(.footnote)
                            .foregroundStyle(ABSColor.mutedForeground)
                    }
                }
                .accessibilityElement(children: .combine)
                Button {
                    Task { await control.retry() }
                } label: {
                    Label {
                        Text(verbatim: L10n.string("ButtonRetrySync"))
                    } icon: {
                        if control.isRetrying {
                            ProgressView()
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath")
                        }
                    }
                }
                .disabled(control.isRetrying)
                .accessibilityIdentifier("account.retrySync")
            } header: {
                Text(verbatim: L10n.string("HeaderListeningTimeNotSynced"))
            }
            .onChange(of: control.lastRetryLeftTimeKept) { _, stillKept in
                if stillKept {
                    AccessibilityNotification.Announcement(L10n.string("MessageListeningTimeStillNotSynced")).post()
                }
            }
        }
    }

    /// The wide form ("1 hour, 2 minutes"), which a screen reader also speaks as it is.
    private func message(seconds: TimeInterval) -> String {
        L10n.string(
            "MessageListeningTimeNotSynced", DurationStyle.elapsed().accessibilityString(seconds, locale: locale))
    }
}
