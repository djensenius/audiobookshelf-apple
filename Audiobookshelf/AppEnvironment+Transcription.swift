import ABSAppModel
import ABSDownloads

extension AppEnvironment {
    static func makeTranscription(
        playback: CurrentPlayback, accounts: AccountManager? = nil,
        lifecycle: SessionLifecycle? = nil, downloads: DownloadManager? = nil, enabled: Bool = true
    ) -> SessionTranscriptModel {
        guard enabled, let accounts, let lifecycle, let downloads else {
            return SessionTranscriptModel(playback: playback)
        }
        return SessionTranscriptModel(
            playback: playback, accounts: accounts, lifecycle: lifecycle, downloads: downloads)
    }
}
