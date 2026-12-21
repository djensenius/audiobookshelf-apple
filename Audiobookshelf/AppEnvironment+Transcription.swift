import ABSAppModel

extension AppEnvironment {
    static func makeTranscription(playback: CurrentPlayback) -> SessionTranscriptModel {
        // Deliberately engine-free, including fixture launches. Real Generate must first acquire
        // account admission, an actual player-source binding and a protected, bounded input copy.
        SessionTranscriptModel(playback: playback)
    }
}
