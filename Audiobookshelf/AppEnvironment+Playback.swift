import ABSAppModel
import ABSCore
import ABSData
import ABSPlayback
import Foundation
import SwiftUI

/// Playback (#183), built once by ``AppEnvironment``: the one ``PlayerViewModel`` every window and
/// CarPlay share, and the session participant that gives each signed-in account a
/// ``PlaybackScope`` of its own.
///
/// The participant re-binds ``current`` to each session's coordinator, and ``player`` reads it, so
/// the player is idle between sessions and without a store. Every scope writes progress through
/// the one ``writer``: progress tokens are bound to it, so a retired scope's late write can't
/// replace a newer position.
@MainActor
struct AppPlayback {
    let current: CurrentPlayback
    let player: PlayerViewModel
    /// The data environment's one local progress writer; `nil` without a store.
    let writer: LocalProgressStore?
    /// Registered with the lifecycle at ``SessionStage/progressSource``; `nil` without a store.
    let participant: PlaybackSessionParticipant?
    /// Shared by every scope's coordinator and the item actions (#368), like ``writer``.
    let mediaLeases: MediaLeases
    /// Records every scope's playback history; `nil` without a store.
    let history: (any PlaybackHistoryRecording)?

    /// The engine's time-update interval and the progress syncer's tick.
    static let tickInterval: TimeInterval = 0.5

    /// - Parameters:
    ///   - writer: The data environment's one ``LocalProgressStore``, which downloads link through
    ///     too (ADR 0003); without it (or without `accounts`) there is no participant, and the
    ///     player stays idle.
    ///   - deviceIdentifiers: The process-wide device ID for playback sessions (ADR 0007).
    ///   - library: Hears each session's playback progress, for its progress cache (#184).
    ///   - history: Records every scope's playback history, over the data environment's one
    ///     history store (#184).
    ///   - current: The player's binding, which the library's item actions (#368) also read; made
    ///     before the library, which playback's progress reaches.
    ///   - mediaLeases: Shared by every scope's coordinator and the library's item actions (#368).
    ///   - downloads: The download stack's items and files, which every scope plays instead of
    ///     streaming (#74); `nil` (no download stack) streams everything.
    ///   - nowPlayingCovers: Loads the artwork for Now Playing (#721); `nil` shows none.
    static func make(
        writer: LocalProgressStore?, accounts: AccountManager?, lifecycle: SessionLifecycle, settings: AppSettings,
        deviceIdentifiers: any DeviceIdentifying, library: LibraryParticipant? = nil,
        history: (any PlaybackHistoryRecording)? = nil, current: CurrentPlayback = CurrentPlayback(),
        mediaLeases: MediaLeases = MediaLeases(), downloads: LocalDownloadFiles? = nil,
        nowPlayingCovers: NowPlayingCoverProvider? = nil
    ) -> AppPlayback {
        let player = PlayerViewModel(playback: current, settings: settings)
        guard let writer, let accounts else {
            return AppPlayback(
                current: current, player: player, writer: nil, participant: nil, mediaLeases: mediaLeases,
                history: nil)
        }
        let monitor = NetworkMonitor()
        monitor.start()
        let policy = NetworkPolicy(monitor: monitor, settings: settings)
        let participant = PlaybackSessionParticipant(
            current: current, writer: writer, deviceIdentifiers: deviceIdentifiers,
            // Never made up: the active account's features, which offline are the saved ones, if any.
            features: { [weak accounts] identity in
                guard let accounts, accounts.activeConnection?.id == identity.connectionID else { return nil }
                return accounts.features
            },
            requestSignOut: { [weak lifecycle] in lifecycle?.requestSignOut(of: $0) },
            // Each session's bookmarks are unavailable while the session is offline.
            makeBookmarks: { [weak lifecycle] in
                BookmarkStore(isOffline: {
                    guard let gate = lifecycle?.gate, case .ready(_, let isOffline) = gate else { return false }
                    return isOffline
                })
            },
            progressSink: { [weak library] update, context in
                library?.applyPlaybackProgress(update, sessionID: context.sessionID)
            },
            // Ebook progress of a downloaded book is linked to the download, like its playback.
            localItems: downloads?.items,
            makeScope: {
                Self.makeScope(
                    for: $0, settings: settings, policy: policy, mediaLeases: mediaLeases, history: history,
                    downloads: downloads, nowPlayingCovers: nowPlayingCovers)
            })
        lifecycle.register(participant, stage: .progressSource)
        removesQueues(of: accounts, from: queueStore(settings: settings))
        return AppPlayback(
            current: current, player: player, writer: writer, participant: participant, mediaLeases: mediaLeases,
            history: history)
    }

    /// Hands the playback intents (widgets, controls, Shortcuts, Siri) to ``current``, so they
    /// share the player with the app's UI and CarPlay. Once per process. Each command first awaits
    /// `lifecycle.start()`: an intent can launch the app without a scene to start it.
    /// The play-item intents and entity queries (#87) use the same handler, with `library`'s
    /// account and the participant's play action.
    ///
    /// The App Shortcuts' book and episode parameters are fetched again as each session starts or
    /// reconnects, once each session's teardown is over, and once another item the player starts has had time to sync its progress
    /// (``ShortcutParametersRefresher``).
    /// Call before `lifecycle.start()`.
    func registerIntents(settings: AppSettings, lifecycle: SessionLifecycle, library: LibraryStore?) {
        let handler = PlaybackIntentHandler(
            playback: current, settings: settings,
            sleepTimer: { [weak participant] in participant?.sleepTimer },
            ready: { [weak lifecycle] in await lifecycle?.start() },
            playItem: { [weak participant] in participant?.playItem },
            library: { [weak library] in library })
        PlaybackIntentRouter.handler = handler
        PlayableEntityRouter.handler = handler
        // The lifecycle keeps the refresher. The test host's leaves the system's shortcuts alone.
        let refresher = ShortcutParametersRefresher {
            if !AppEnvironment.isTestHost { AudiobookshelfShortcuts.updateAppShortcutParameters() }
        }
        lifecycle.register(refresher, stage: .connect)
        refresher.follow(player)
        refresher.followEndedSessions { [weak lifecycle] in lifecycle?.endedSessions ?? 0 }
    }

    /// Tells the running scope's auto-advance of each change to the library's progress (seeds,
    /// the socket, actions on other screens), so a finish elsewhere changes what plays next
    /// (#160). The cache and the participant both serve the active account.
    func follow(_ progress: ProgressCache) {
        progress.onChange = { [weak participant] in
            participant?.progressDidChange(libraryItemID: $0, episodeID: $1, kind: $2)
        }
    }

    /// One account session's scope, over an engine of its own. The connection's last-played record
    /// and queue are kept in the settings' defaults, under keys of their own.
    static func makeScope(
        for request: PlaybackScopeRequest, settings: AppSettings, policy: NetworkPolicy,
        mediaLeases: MediaLeases?,
        history: (any PlaybackHistoryRecording)?, downloads: LocalDownloadFiles? = nil,
        nowPlayingCovers: NowPlayingCoverProvider? = nil
    ) -> PlaybackScope {
        #if os(iOS)
            let engine = AudioEngine(timeObserverInterval: tickInterval)
            // The engine holds the controller, which holds the engine weakly.
            let audioSession = AudioSessionController(engine: engine)
            engine.audioSession = audioSession
            let interruptions: AudioInterruptionHandler? = audioSession.interruptionHandler
        #else
            let engine = AudioEngine(audioSession: nil, timeObserverInterval: tickInterval)
            let interruptions: AudioInterruptionHandler? = nil
        #endif
        return makeScope(
            for: request, settings: settings, policy: policy, engine: engine, interruptions: interruptions,
            mediaLeases: mediaLeases, history: history, downloads: downloads,
            nowPlayingCovers: nowPlayingCovers)
    }

    /// The scope over `engine`. An interruption also cancels a play the coordinator holds outside
    /// the engine (recovery's restart, the initial load, a pending streaming-policy check), so
    /// `interruptions` (the audio session's, on iOS) gets the coordinator; it holds it weakly, and
    /// the scope owns it.
    static func makeScope(
        for request: PlaybackScopeRequest, settings: AppSettings, policy: NetworkPolicy,
        engine: any AudioEngineProtocol, interruptions: AudioInterruptionHandler?, mediaLeases: MediaLeases?,
        history: (any PlaybackHistoryRecording)? = nil, downloads: LocalDownloadFiles? = nil,
        nowPlayingCovers: NowPlayingCoverProvider? = nil
    ) -> PlaybackScope {
        let scopeConfiguration = Self.configuration(
            for: request, settings: settings, policy: policy, engine: engine, mediaLeases: mediaLeases,
            history: history, downloads: downloads)
        let scope = PlaybackScope.make(scopeConfiguration) {
            coordinator in
            // The item's App Intents entity links Now Playing to Siri and Shortcuts (#87); its artwork
            // loads from the image pipeline (#721), or is absent without one.
            NowPlayingBridge(
                coordinator: coordinator, settings: settings, coverProvider: nowPlayingCovers ?? { _ in nil },
                entityIdentifiers: NowPlayingEntities.identifiers(for:))
        }
        interruptions?.heldPlayIntent = scope.coordinator
        return scope
    }

    /// The scope's configuration. Recovery waits on the system's network path; without one it
    /// would treat the device as always online. Its coordinator shares `mediaLeases` with the
    /// item actions (`nil` holds nothing, so every caller passes it explicitly). The same path
    /// tells the auto-advance to prepare the next item again, which it starts under
    /// `backgroundActivity` (#160). The syncer records `history`. `downloads` play from their
    /// files instead of streaming (#74). Each scope gets its own sleep timer (#185, #600), with the
    /// platform's chime and haptics and, on iOS, shake to reset; it follows `settings` as they
    /// change, and the scope cancels it when it retires.
    static func configuration(
        for request: PlaybackScopeRequest, settings: AppSettings, policy: NetworkPolicy,
        engine: any AudioEngineProtocol, mediaLeases: MediaLeases?,
        history: (any PlaybackHistoryRecording)? = nil,
        backgroundActivity: any BackgroundActivity = makeBackgroundActivity(),
        downloads: LocalDownloadFiles? = nil
    ) -> PlaybackScope.Configuration {
        var configuration = PlaybackScope.Configuration(
            connectionID: request.connectionID, client: request.client, features: request.features,
            deviceIdentifiers: request.deviceIdentifiers, writer: request.writer, settings: settings,
            policy: policy, engine: engine, tickInterval: tickInterval, backgroundActivity: backgroundActivity,
            lastPlayed: { PlaybackScope.lastPlayedStore(for: $0, defaults: settings.defaults) },
            queueStore: queueStore(settings: settings))
        configuration.networkPaths = SystemNetworkPathSource()
        configuration.mediaLeases = mediaLeases
        configuration.history = history
        configuration.trackURLOverride = fixtureTrackURL
        configuration.downloads = downloads
        configuration.makeSleepTimer = { SleepTimerAttachment(coordinator: $0, settings: settings) }
        return configuration
    }
}

/// Sets `\.playItem`, `\.bookmarkStore`, `\.sleepTimer`, `\.playbackQueue` and `\.quarantinedSync` from the
/// running account session's playback, each `nil` between sessions. Each session's sleep timer is its scope's own (#600), so
/// it never outlives the account. A view modifier, so it follows the participant as each session
/// starts and ends. The signed-in shell passes the participant only while it serves the shell's
/// account (``RootView/playback(_:accounts:for:)``).
struct PlaybackEnvironment: ViewModifier {
    let participant: PlaybackSessionParticipant?

    func body(content: Content) -> some View {
        content
            .environment(\.playItem, participant?.playItem)
            .environment(\.bookmarkStore, participant?.bookmarks)
            .environment(\.sleepTimer, participant?.sleepTimer)
            .environment(\.playbackQueue, participant?.queue)
            .environment(\.quarantinedSync, participant?.quarantinedSync)
    }
}
