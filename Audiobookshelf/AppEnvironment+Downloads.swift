import ABSAppModel
import ABSCore
import ABSData
import ABSDownloads
import ABSPlayback
import Foundation

/// The download stack (#73), built once by ``AppEnvironment``.
///
/// ``access`` is what screens queue downloads with (`\.downloadAccess`).
///
/// ``engine`` is kept here because ``DownloadEngineRegistry`` holds it weakly, for the
/// `.backgroundTask(.urlSession(...))` handler. ``lifecycle`` is registered as a session
/// participant, and the app passes it every scene phase.
@MainActor
struct AppDownloads {
    let engine: DownloadEngine
    let manager: DownloadManager
    /// The downloaded items' only writer, shared by the engine and the manager, so its update
    /// streams see every change.
    let localItems: LocalItemStore
    let janitor: DownloadJanitor
    let controller: DownloadsController
    let lifecycle: DownloadsLifecycle
    /// Registered after ``lifecycle``; see ``DownloadRequestSessions``.
    let sessions: DownloadRequestSessions
    let access: DownloadAccess
    /// The downloaded items' cover files, which the image pipeline reads before the network
    /// (ADR 0005, "Offline covers").
    let covers: LocalDownloadedCovers
    /// The downloaded items and their files, which every playback scope plays instead of
    /// streaming (#74). Reads go through ``localItems``, the only writer, so they see every
    /// completed download.
    let playbackFiles: LocalDownloadFiles
    private let locations: DownloadLocations

    /// Explicit read-only prerequisite probe. Failure neither replaces this stack nor stops tasks.
    /// This is not source admission; no snapshot namespace/capture is created at app launch.
    func qualifyAudioSourceRoot() throws -> AudioSourceRoot {
        try AudioSourceRoot.qualify(locations: locations)
    }

    /// - Parameters:
    ///   - root: the directory that holds `Downloads/` and `ResumeData/` (``DownloadLocations``);
    ///     the app's Application Support, never the App Group (ADR 0003). Tests pass a temporary
    ///     directory.
    ///   - makeSession: ``DownloadEngine/backgroundSession()`` in the app; tests pass a
    ///     non-background session.
    ///   - makeForegroundSession: ``DownloadEngine/foregroundSession()`` in the app, for
    ///     connections with custom headers.
    ///   - preflight: checks each request's redirects before its task is made.
    ///   - progress: the app's one local progress store (``AppEnvironment/localProgress``),
    ///     which downloads link their progress rows in.
    static func make(
        dataStack: DataStack, accounts: AccountManager, settings: AppSettings, root: URL,
        makeSession: @escaping DownloadSessionFactory,
        makeForegroundSession: DownloadSessionFactory? = DownloadEngine.foregroundSession(),
        preflight: any DownloadRedirectPreflighting = DownloadRedirectPreflight(), progress: LocalProgressStore
    ) -> AppDownloads {
        let locations = DownloadLocations(root: root)
        let store = DownloadStore(modelContainer: dataStack.container)
        let localItems = LocalItemStore(sharingWith: store)
        // One instance for the engine and the controller, so the controller knows when metered
        // access was handed out.
        let networkAccess = DownloadNetworkAccess(defaults: settings.defaults)
        // The engine's credentials also tell screens which connections download only while the
        // app is open, by the engine's own test (``DownloadCredentials/usesForegroundSession``).
        let credentials = AccountDownloadCredentials { try await accounts.downloadAccess(for: $0, read: $1) }
        let engine = DownloadEngine(
            store: store, localItems: localItems,
            credentials: credentials,
            vault: ResumeDataVault(directory: locations.resumeDataRoot),
            sweepsOrphanedResumeData: dataStack.resolvedLocation == .appGroup,
            downloadsAwaitDecision: { try dataStack.downloadsAwaitDecision() }, locations: locations,
            networkAccess: networkAccess.provider, makeSession: makeSession,
            makeForegroundSession: makeForegroundSession, preflight: preflight)
        // The one gate: the manager closes it before deleting downloaded audio, and every playback
        // scope stops and refuses matching starts through it (#897).
        let sourceGate = LocalAudioSourceGate()
        let manager = DownloadManager(
            store: store, localItems: localItems, engine: engine, locations: locations,
            capacity: VolumeStorageCapacity(locations: locations),
            progressLinking: LocalProgressStoreLinker(store: progress), sourceGate: sourceGate)
        // Takes the stack, so only the App Group store is swept (ADR 0003).
        let janitor = DownloadJanitor(
            manager: manager, connections: ServerConnectionStore(modelContainer: dataStack.container),
            dataStack: dataStack)
        let monitor = NetworkMonitor()
        let sessions = DownloadRequestSessions(accounts: accounts)
        let controller = DownloadsController(
            manager: manager, monitor: monitor, settings: settings, networkAccess: networkAccess,
            storedRecords: { try await store.allRecords() }, sessions: { sessions.session(for: $0) })
        let lifecycle = DownloadsLifecycle(
            engine: engine, manager: manager,
            records: { try await store.records(serverConnectionID: $0) },
            startController: {
                monitor.start()
                await controller.start()
            },
            sweep: {
                if case .aborted(let step) = await janitor.sweep().outcome {
                    Log.downloads.error(
                        "The download clean-up stopped at \(String(describing: step), privacy: .public)")
                }
            })
        return AppDownloads(
            engine: engine, manager: manager, localItems: localItems, janitor: janitor, controller: controller,
            lifecycle: lifecycle, sessions: sessions,
            access: DownloadAccess(
                requester: controller, status: StoredDownloadStatus(localItems: localItems, records: store),
                onlyWhileOpen: { await credentials.usesForegroundSession(for: $0) }),
            covers: LocalDownloadedCovers(store: localItems, locations: locations),
            playbackFiles: LocalDownloadFiles(
                items: localItems, fileURL: { try locations.fileURL(forRelativePath: $0) }, gate: sourceGate,
                audioSets: manager.audioSetProvider), locations: locations)
    }
}
