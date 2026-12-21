import ABSAPI
import ABSAppModel
import ABSCore
import ABSData
import ABSDownloads
import ABSPlayback
import Foundation
import Observation

/// The app's long-lived objects. One instance is shared by every window scene and CarPlay, so
/// nothing here belongs to a view (ADR 0001 and 0004).
///
/// The shell takes what it needs from here: the root view follows ``lifecycle``'s gate, and the
/// CarPlay delegate starts ``lifecycle`` without a window. The next steps of #44 add the
/// library, playback and downloads. Each registers with ``lifecycle`` as a session
/// participant before ``SessionLifecycle/start()``, so build them here, in `init`.
@MainActor
final class AppEnvironment {
    /// Built on first use, so a process that never asks for it opens no store. A Debug build
    /// launched with `-ABSFixtures` gets ``FixtureServer``'s in-memory environment instead. The
    /// app test host (`mise run test:app`) leaves out the download stack: its store holds the
    /// app's real downloads, which it mustn't restart or sweep, and tests build their own.
    static let shared: AppEnvironment = {
        #if DEBUG
            if FixtureServer.isEnabled { return FixtureServer.environment() }
        #endif
        return AppEnvironment(downloadsRoot: isTestHost ? nil : .applicationSupportDirectory)
    }()

    /// Whether this process is the app test host (`mise run test:app`), which builds ``shared``
    /// on the real App Group store.
    static let isTestHost = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

    let settings: AppSettings
    /// The on-device store, or `nil` when it couldn't be opened. ``lifecycle`` then shows
    /// ``AuthGate/storeUnavailable(_:)``, because nothing can be restored or saved.
    let dataStack: DataStack?
    let accounts: AccountManager?
    /// The one writer of local listening progress (`LocalProgressStore` must be shared), or `nil`
    /// when the store couldn't be opened. Downloads link their progress rows in it (#74), and every
    /// playback scope writes through it (#183).
    let localProgress: LocalProgressStore?
    /// The one writer of playback history (ADR 0003), or `nil` when the store couldn't be opened.
    /// Every playback scope records through it (#184).
    let playbackHistory: PlaybackHistoryStore?
    /// Prunes ``playbackHistory`` past its retention, once per launch (#184); `nil` without it.
    let historyPruning: Task<Void, Never>?
    let lifecycle: SessionLifecycle
    /// The stable device ID for playback sessions (ADR 0007), kept in the same Keychain as the
    /// accounts. It doesn't need the store, so it exists even when ``dataStack`` is `nil`.
    let deviceIdentifiers: any DeviceIdentifying
    /// The one player every scene and CarPlay share: ``playback``'s, idle between sessions.
    let player: PlayerViewModel
    /// Each signed-in account's playback scope and the player's playback (#183).
    let playback: AppPlayback
    /// Experimental session-memory transcript UI; production generation remains unavailable.
    let transcription: SessionTranscriptModel
    /// The download stack, or `nil` when the store couldn't be opened. Its lifecycle is
    /// launched here, so a launch without a window (CarPlay, a background wake) has an engine.
    let downloads: AppDownloads?
    /// The shared library and its session participant (#181), or `nil` without ``accounts``.
    let library: LibraryParticipant?
    /// The realtime socket (#59), or `nil` without ``library`` or when left out.
    let realtime: AppRealtime?
    /// The cover image pipeline and its session participant (#182).
    let images: ImageServices
    /// Writes the Continue Listening widget's snapshot (#89).
    let widgetSnapshots: WidgetSnapshotWriter
    /// Donates recently played items to Spotlight (#87).
    let recentItems: RecentItemsDonor

    /// - Parameters:
    ///   - settings: The settings every scene shares.
    ///   - storeLocation: Where the store lives; tests and previews pass `.inMemory`.
    ///   - downloadsRoot: Where downloads live (``AppDownloads/make(dataStack:accounts:settings:root:makeSession:progress:)``);
    ///     tests pass a temporary directory, and `nil` leaves out the download stack.
    ///   - makeDownloadSession: The download engine's session; tests pass a non-background one.
    ///   - makeForegroundDownloadSession: The engine's session for connections with custom headers.
    ///   - downloadPreflight: Checks each download's redirects before its task is made.
    ///   - covers: Where the cover pipeline fetches and caches covers.
    ///   - realtime: Whether sessions open the realtime socket; a fixture launch has no server for it.
    ///   - enableTranscription: Disable real Generate in fixture launches, even with account/download services.
    ///   - refreshActivity: The best-effort system background grant each account's token refresh
    ///     holds (#907); the system's on iOS, `nil` on the Mac. Tests pass a fake.
    init(
        settings: AppSettings = AppSettings(), storeLocation: DataStack.Location = .appGroup,
        keychain: any KeychainStoring = KeychainStore(),
        sessionConfiguration: @escaping @Sendable () -> URLSessionConfiguration = { .absConnection() },
        downloadsRoot: URL? = .applicationSupportDirectory,
        makeDownloadSession: @escaping DownloadSessionFactory = DownloadEngine.backgroundSession(),
        makeForegroundDownloadSession: DownloadSessionFactory? = DownloadEngine.foregroundSession(),
        downloadPreflight: any DownloadRedirectPreflighting = DownloadRedirectPreflight(),
        covers: CoverSource = .app, realtime: Bool = true, enableTranscription: Bool = true,
        refreshActivity: (any BackgroundActivity)? = AppPlayback.makeRefreshActivity()
    ) {
        let dataStack: DataStack?
        let accounts: AccountManager?
        let localProgress: LocalProgressStore?
        let playbackHistory: PlaybackHistoryStore?
        let lifecycle: SessionLifecycle
        var downloads: AppDownloads?
        do {
            let stack = try DataStack(location: storeLocation)
            let manager = AccountManager(
                store: ServerConnectionStore(modelContainer: stack.container), keychain: keychain,
                validator: ServerValidator(sessionConfiguration: sessionConfiguration),
                openID: OIDCLoginService(sessionConfiguration: sessionConfiguration),
                sessionConfiguration: sessionConfiguration, refreshActivity: refreshActivity, settings: settings)
            let progress = LocalProgressStore(modelContainer: stack.container)
            downloads = downloadsRoot.map {
                AppDownloads.make(
                    dataStack: stack, accounts: manager, settings: settings, root: $0, makeSession: makeDownloadSession,
                    makeForegroundSession: makeForegroundDownloadSession, preflight: downloadPreflight,
                    progress: progress)
            }
            dataStack = stack
            accounts = manager
            localProgress = progress
            playbackHistory = PlaybackHistoryStore(modelContainer: stack.container)
            lifecycle = SessionLifecycle(source: AccountSessionAdapter(accounts: manager))
            if let downloads {
                lifecycle.register(downloads.lifecycle, stage: .connect)
                lifecycle.register(downloads.sessions, stage: .connect)
                // A removal stops the downloads once the credentials are deleted, active or not.
                manager.credentialsRemoved = { [weak downloadsLifecycle = downloads.lifecycle] in
                    await downloadsLifecycle?.connectionRemoved($0)
                }
                // So does every expiry, whether or not a session of it is ending.
                manager.credentialsExpired = { [weak downloadsLifecycle = downloads.lifecycle] in
                    downloadsLifecycle?.connectionExpired($0)
                }
                // A sign-in over a saved session stops the downloads using the old one, then resumes them.
                manager.credentialsReplaced = { [weak downloadsLifecycle = downloads.lifecycle] in
                    downloadsLifecycle?.credentialsReplaced($0)
                }
            }
        } catch {
            let reason = Log.redact(String(describing: error))
            Log.data.fault("The on-device store couldn't be opened: \(reason, privacy: .public)")
            dataStack = nil
            accounts = nil
            localProgress = nil
            playbackHistory = nil
            lifecycle = SessionLifecycle(storeUnavailable: error)
        }
        self.settings = settings
        self.dataStack = dataStack
        self.accounts = accounts
        self.localProgress = localProgress
        self.playbackHistory = playbackHistory
        historyPruning = playbackHistory.map(Self.pruneHistory)
        self.lifecycle = lifecycle
        let deviceIdentifiers = DeviceIdentifierStore(keychain: keychain)
        self.deviceIdentifiers = deviceIdentifiers
        // Before playback, whose progress reaches the library's cache. The library's item actions
        // share playback's writer, binding and media leases (#368), so those are made first.
        let current = CurrentPlayback()
        let transcription = Self.makeTranscription(
            playback: current, accounts: accounts, lifecycle: lifecycle, downloads: downloads?.manager,
            enabled: enableTranscription)
        self.transcription = transcription
        lifecycle.register(transcription, stage: .progressSource)
        let mediaLeases = MediaLeases()
        let library = accounts.map {
            Self.makeLibrary(
                settings: settings, accounts: $0, lifecycle: lifecycle, writer: localProgress, current: current,
                mediaLeases: mediaLeases)
        }
        self.library = library
        let images = Self.makeImageServices(
            accounts: accounts, storeLocation: storeLocation,
            sweepsRemovedConnections: dataStack?.resolvedLocation == .appGroup, covers: covers,
            downloadedCovers: downloads?.covers)
        let playback = AppPlayback.make(
            writer: localProgress, accounts: accounts, lifecycle: lifecycle, settings: settings,
            deviceIdentifiers: deviceIdentifiers, library: library,
            history: playbackHistory.map { PlaybackHistoryRecorder(store: $0) }, current: current,
            mediaLeases: mediaLeases, downloads: downloads?.playbackFiles,
            nowPlayingCovers: NowPlayingCoverLoader(pipeline: images.pipeline).provider)
        self.playback = playback
        self.player = playback.player
        self.downloads = downloads
        downloads?.lifecycle.launch()
        if let library { playback.follow(library.store.progress) }

        // Realtime (#59), after playback: the socket stops before the playback scope retires.
        if realtime, let accounts, let library {
            self.realtime = AppRealtime.make(
                library: library, accounts: accounts, playback: playback, localProgress: localProgress,
                lifecycle: lifecycle)
        } else {
            self.realtime = nil
        }

        // Images (#182), registered here; made before playback, whose Now Playing artwork loads from them.
        lifecycle.register(images.participant, stage: .connect)
        self.images = images

        // Widgets (#89).
        let widgetSnapshots = Self.makeWidgetSnapshotWriter(
            accounts: accounts, lifecycle: lifecycle, storeLocation: storeLocation, pipeline: images.pipeline)
        lifecycle.register(widgetSnapshots, stage: .connect)
        // The app's one player, across every account's session: its item and play state.
        widgetSnapshots.follow(playback.player)
        self.widgetSnapshots = widgetSnapshots

        // Spotlight (#87).
        recentItems = Self.makeRecentItemsDonor(
            accounts: accounts, lifecycle: lifecycle, player: playback.player, settings: settings,
            storeLocation: storeLocation)
    }

    /// Deletes the history events past ``PlaybackHistoryStore/retention`` (ADR 0003), off the main
    /// actor; history is best effort, so a failure is only logged.
    static func pruneHistory(_ store: PlaybackHistoryStore) -> Task<Void, Never> {
        Task.detached(priority: .utility) {
            do {
                let pruned = try await store.pruneExpired()
                Log.data.info("Pruned \(pruned, privacy: .public) expired playback history events")
            } catch {
                Log.data.error(
                    "Couldn't prune playback history: \(Log.redact(error.localizedDescription), privacy: .public)")
            }
        }
    }
}

private struct NoSuchConnection: Error {}

/// A preview account source with nobody signed in, so the gate settles on ``AuthGate/connect``.
@MainActor @Observable
final class SignedOutAccountSource: AccountSessionSource {
    let phase = AccountSessionPhase.signedOut
    let client: APIClient? = nil

    func restore() async throws {}
    func logout() async -> URL? { nil }
    func `switch`(to connectionID: UUID) async throws { throw NoSuchConnection() }
    func remove(_ connectionID: UUID) async throws -> URL? { throw NoSuchConnection() }
}
