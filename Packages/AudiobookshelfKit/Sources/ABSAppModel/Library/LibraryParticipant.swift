import ABSAPI
import ABSCore
import ABSPlayback
import Foundation

/// Connects the shared ``LibraryStore`` to the session (S7a): the lifecycle's seeder
/// (``SessionLifecycle/register(seeder:)``), so it starts first and ends last.
///
/// - Start attaches the session's client and account, and the login's default library, then
///   refreshes the libraries in a task the participant owns, so the hook returns promptly.
/// - The seed boundary is ``ProgressCache/beginSeed()``; the seed fetches `GET /api/me`
///   (``UserEndpoints/progress()``) with the client of the seed's context and seeds the cache
///   with its full list. Nothing else ever seeds it. When rows couldn't be decoded the list is
///   incomplete, and seeding it would remove their progress, so the cache is kept as it is.
///   A transient failure (offline, timeout, 408, 429, 5xx) is retried within the seed after a
///   short backoff (2, 5 and 10 seconds), so a flaky sign-in still seeds the cache this session.
///   A seed whose session ended, reconnected or reseeded since its boundary is dropped by the
///   participant's generation and the token, not only by cancellation. An offline session or
///   one without a client doesn't seed; its reconnect does.
/// - An online attach marks the seed pending on the store (``LibraryStore/isProgressSeedPending``)
///   and the seed settles it however it ends, so a reader can wait for the seed
///   (``LibraryStore/seededProgress(libraryItemID:timeout:)``); offline nothing is pending.
/// - A reconnect attaches the new client from its context, keeping the account's data, and
///   refreshes again. Attaching online bumps ``LibraryStore/onlineRevision``, so loads that
///   failed offline retry even when the offline session kept its client.
/// - End cancels the refresh and clears the store synchronously, so the clear always runs,
///   even once the teardown's deadline passed.
/// - Local playback's progress reaches the cache through
///   ``applyPlaybackProgress(_:sessionID:)`` (#184), for the running session only.
///
/// A partial pipeline is fine: start without a boundary or seed leaves the cache unseeded, and
/// end without a start does nothing but clear.
@MainActor
public final class LibraryParticipant: SessionSeeding {
    /// Fetches the user's full progress list (`GET /api/me`) through a client.
    public typealias FetchProgress = @Sendable (APIClient) async throws -> UserProgressResponse
    /// Waits out a retry's backoff; throws when cancelled.
    public typealias Sleep = @Sendable (Duration) async throws -> Void

    /// The backoff before each retry of a transient seed failure.
    public static let defaultRetryDelays: [Duration] = [.seconds(2), .seconds(5), .seconds(10)]

    public let store: LibraryStore
    private let defaultLibraryID: @MainActor () -> String?
    private let features: @MainActor (SessionIdentity) -> ServerFeatures?
    private let service: @MainActor (APIClient) -> any LibraryService
    private let fetchProgress: FetchProgress
    private let retryDelays: [Duration]
    private let sleep: Sleep

    /// The running session, between start and end.
    private var sessionID: UInt64?
    /// Bumped by every start, boundary and end, so a seed begun before one of them is dropped.
    private var generation = 0
    private var seedToken: ProgressCache.SeedToken?
    private var refreshTask: Task<Void, Never>?

    /// - Parameters:
    ///   - defaultLibraryID: the signed-in user's default library from login
    ///     (`AuthResponse.userDefaultLibraryId`), read at start and reconnect.
    ///   - service: the library service for a session's client; the client itself in the app.
    ///   - fetchProgress: the `/api/me` request; tests replace it.
    ///   - retryDelays: the backoff before each retry of a transient seed failure; its count is
    ///     the number of retries.
    ///   - sleep: waits out a backoff; tests replace it so they don't wait.
    public init(
        store: LibraryStore, defaultLibraryID: @escaping @MainActor () -> String? = { nil },
        features: @escaping @MainActor (SessionIdentity) -> ServerFeatures? = { _ in nil },
        service: @escaping @MainActor (APIClient) -> any LibraryService = { $0 },
        fetchProgress: @escaping FetchProgress = { try await $0.send(UserEndpoints.progress()) },
        retryDelays: [Duration] = LibraryParticipant.defaultRetryDelays,
        sleep: @escaping Sleep = { try await Task.sleep(for: $0) }
    ) {
        self.store = store
        self.defaultLibraryID = defaultLibraryID
        self.features = features
        self.service = service
        self.fetchProgress = fetchProgress
        self.retryDelays = retryDelays
        self.sleep = sleep
    }

    // MARK: SessionParticipant

    public func sessionDidStart(_ context: SessionContext) async {
        generation += 1
        sessionID = context.sessionID
        seedToken = nil
        attach(context)
    }

    public func sessionDidReconnect(_ context: SessionContext) async {
        guard sessionID == context.sessionID else { return }
        attach(context)
    }

    public func sessionWillEnd(_ reason: SessionEndReason) async {
        // All synchronous: it must run even when the lifecycle cancels the rest of the teardown.
        generation += 1
        sessionID = nil
        seedToken = nil
        refreshTask?.cancel()
        refreshTask = nil
        store.clear()
    }

    // MARK: SessionSeeding

    public func beginSeed(_ context: SessionContext) async {
        guard sessionID == context.sessionID else { return }
        generation += 1
        seedToken = store.progress.beginSeed()
    }

    public func seed(_ context: SessionContext) async {
        guard sessionID == context.sessionID, let token = seedToken else { return }
        // However the seed ends, readers waiting for it go on, unless a newer session, reconnect
        // or boundary owns the seed now.
        defer { if sessionID == context.sessionID, seedToken == token { store.progressSeedSettled() } }
        guard let client = context.client, !context.isOffline else { return }
        let generation = generation
        var retries = retryDelays[...]
        while true {
            do {
                let response = try await fetchProgress(client)
                // The session ended, reconnected or reseeded while the request ran.
                guard isCurrent(generation, context, token) else { return }
                guard response.skippedRows == 0 else {
                    // An incomplete list would remove the skipped rows' progress as if the
                    // server had deleted it.
                    Log.api.error(
                        "Skipped \(response.skippedRows, privacy: .public) malformed progress rows; keeping the cache"
                    )
                    return
                }
                store.progress.seed(response.mediaProgress, token: token)
                return
            } catch let error as APIError where error.isTransient && !retries.isEmpty {
                // `APIError` can carry response bodies: only the status is public.
                Log.api.info(
                    "Retrying the progress seed after: \(RealtimeBridge.logSummary(of: error), privacy: .public) \(String(describing: error), privacy: .private)"
                )
                do { try await sleep(retries.removeFirst()) } catch { return }
                guard isCurrent(generation, context, token) else { return }
            } catch {
                if !(error is CancellationError) {
                    Log.api.error(
                        "Couldn't load the progress to seed: \(RealtimeBridge.logSummary(of: error), privacy: .public) \(String(describing: error), privacy: .private)"
                    )
                }
                return
            }
        }
    }

    // MARK: Playback progress

    /// Puts where local playback has reached into the progress cache (#184), so the library's
    /// progress follows the player between seeds; the playback participant's progress sink. Only
    /// for the running session: nothing after its end, which cleared the cache, or for an older
    /// session's playback. Keeps the cached row's other fields, `isFinished` among them; a cached
    /// row newer than `update` wins (``ProgressCache/apply(_:isLocalPlayback:)``). A kept finished
    /// flag isn't the server confirming this play's end, so it reports as an update (#554).
    /// Returns whether it was stored.
    @discardableResult
    public func applyPlaybackProgress(_ update: PlaybackProgressUpdate, sessionID: UInt64) -> Bool {
        guard self.sessionID == sessionID else { return false }
        let key = update.key
        var progress =
            store.progress.progress(libraryItemID: key.libraryItemId, episodeID: key.episodeId)
            ?? MediaProgress(
                id: MediaProgress.key(libraryItemID: key.libraryItemId, episodeID: key.episodeId),
                libraryItemId: key.libraryItemId, episodeId: key.episodeId)
        progress.currentTime = update.currentTime
        if update.duration > 0 { progress.duration = update.duration }
        if progress.duration > 0 { progress.progress = min(max(progress.currentTime / progress.duration, 0), 1) }
        progress.lastUpdate = Int((update.date.timeIntervalSince1970 * 1000).rounded())
        return store.progress.apply(progress, isLocalPlayback: true)
    }

    // MARK: Private

    /// Whether a seed begun at `generation` with `token` still belongs to the running session:
    /// not cancelled, and no end, reconnect or new boundary since.
    private func isCurrent(_ generation: Int, _ context: SessionContext, _ token: ProgressCache.SeedToken) -> Bool {
        !Task.isCancelled && generation == self.generation && sessionID == context.sessionID && seedToken == token
    }

    private func attach(_ context: SessionContext) {
        let key = LibraryConnectionKey(connectionID: context.identity.connectionID, userID: context.identity.userID)
        store.attach(
            client: context.client.map(service), connectionKey: key, defaultLibraryID: defaultLibraryID(),
            isOffline: context.isOffline, features: features(context.identity))
        refreshTask?.cancel()
        refreshTask = nil
        guard context.client != nil, !context.isOffline else {
            store.progressSeedSettled()
            return
        }
        // Before anything suspends: a reader opening now waits for this session's seed.
        store.progressSeedBegan()
        let store = store
        refreshTask = Task { await store.refresh() }
    }
}
