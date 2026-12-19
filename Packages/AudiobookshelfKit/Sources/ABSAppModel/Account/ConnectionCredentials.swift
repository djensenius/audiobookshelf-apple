import ABSAPI
import ABSCore
import ABSPlayback
import Foundation
import Security

/// A connection's session as stored in the Keychain: the token pair and, after an OpenID
/// sign-in, the cookies `POST /logout` needs.
struct StoredSession: Sendable, Hashable, Codable {
    var accessToken: String
    var refreshToken: String
    var openIDSession: OpenIDSessionCookies?

    init(tokens: AuthTokens, openIDSession: OpenIDSessionCookies?) {
        accessToken = tokens.accessToken
        refreshToken = tokens.refreshToken
        self.openIDSession = openIDSession
    }

    var tokens: AuthTokens { AuthTokens(accessToken: accessToken, refreshToken: refreshToken) }
}

extension StoredSession: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var description: String { "StoredSession(<redacted>)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

/// One connection's credentials, in one Keychain item under account `connectionID.uuidString`
/// (ADR 0003): the session, its opaque instance identity, and the custom headers (names and
/// values, since values may be proxy credentials). One item makes each change a single Keychain
/// call that succeeds or changes nothing, so a failed sign-in can't leave its headers next to the
/// previous session, and a failed removal can't leave half. The item is JSON and
/// `AfterFirstUnlock`, so refreshes work while the device is locked; one that doesn't decode
/// reads as missing.
struct CredentialVault: Sendable {
    static let service = "org.davidjensenius.Audiobookshelf.credentials"

    private struct Stored: Codable {
        var session: StoredSession?
        var customHeaders: [String: String]
        var sessionInstanceID: UUID?

        init(session: StoredSession?, customHeaders: [String: String], sessionInstanceID: UUID?) {
            self.session = session
            self.customHeaders = customHeaders
            self.sessionInstanceID = session == nil ? nil : sessionInstanceID
        }

        private enum CodingKeys: String, CodingKey {
            case session, customHeaders, sessionInstanceID
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            session = try container.decodeIfPresent(StoredSession.self, forKey: .session)
            customHeaders = try container.decode([String: String].self, forKey: .customHeaders)
            // Identity metadata is additive: a missing or malformed field must not hide valid
            // credentials. Such a session needs a new, persisted identity before it exposes one.
            sessionInstanceID = session == nil ? nil : try? container.decode(UUID.self, forKey: .sessionInstanceID)
        }
    }

    let keychain: any KeychainStoring

    func credentials(for id: UUID) throws(KeychainError)
        -> (session: StoredSession?, customHeaders: [String: String], sessionInstanceID: UUID?)
    {
        let item = Self.item(id)
        guard let data = try keychain.data(for: item) else { return (nil, [:], nil) }
        guard let stored = try? JSONDecoder().decode(Stored.self, from: data) else {
            Log.auth.error("Ignoring an unreadable Keychain item in \(item.service, privacy: .public)")
            return (nil, [:], nil)
        }
        return (stored.session, stored.customHeaders, stored.sessionInstanceID)
    }

    func session(for id: UUID) throws(KeychainError) -> StoredSession? {
        try credentials(for: id).session
    }

    func customHeaders(for id: UUID) throws(KeychainError) -> [String: String] {
        try credentials(for: id).customHeaders
    }

    /// Stores the session, headers and identity in one write, or deletes an empty item.
    func setCredentials(
        session: StoredSession?, customHeaders: [String: String], sessionInstanceID: UUID?, for id: UUID
    ) throws(KeychainError) {
        guard session != nil || !customHeaders.isEmpty else { return try removeAll(for: id) }
        // Encoding strings and dictionaries of strings can't fail.
        guard
            let data = try? JSONEncoder().encode(
                Stored(session: session, customHeaders: customHeaders, sessionInstanceID: sessionInstanceID))
        else {
            throw KeychainError(status: errSecParam)
        }
        try keychain.set(data, for: Self.item(id), accessibility: .afterFirstUnlock)
    }

    func removeAll(for id: UUID) throws(KeychainError) {
        try keychain.delete(Self.item(id))
    }

    static func item(_ id: UUID) -> KeychainItem {
        KeychainItem(service: service, account: id.uuidString)
    }
}

/// Marker for fake Keychain implementations used by isolated authority tests.
protocol TranscriptAuthorityTestKeychain: KeychainStoring {}

/// The ``TokenProvider`` for one connection's ``APIClient``, backed by the Keychain.
///
/// ``AccountManager`` keeps one instance per connection for the life of the process, so the
/// compare-and-swap also covers refreshes still in flight from a client it has replaced. Memory
/// is the source of truth once loaded: a refreshed pair or a sign-out that couldn't be written is
/// kept, and the write is retried whenever the session is next loaded or read.
///
/// A sign-out while a refresh is in flight ends the session it holds, so `POST /logout` sends
/// the refresh token from before the refresh. The refreshed pair is then rejected by
/// ``replaceTokens(expected:with:)`` and never stored; if the server had already rotated the
/// token, its session for the new token stays until it expires there.
///
/// Every client of the connection, including one kept after a restore made another, refreshes
/// through ``refreshTokens(_:using:)``, so they never refresh the same pair twice. With a
/// `refreshActivity`, that one producer holds one best-effort system background grant from before
/// its request until the response was handled and the Keychain save attempted (#907).
///
/// Keychain calls block their thread on IPC, so each instance runs on its own serial queue
/// rather than on the shared cooperative pool, where blocked threads would hold up unrelated
/// tasks.
actor ConnectionCredentials: TokenProvider {
    nonisolated let connectionID: UUID
    nonisolated let activationFence = ActivationFence()
    private let queue = DispatchSerialQueue(label: "org.davidjensenius.Audiobookshelf.credentials")
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
    private let vault: CredentialVault
    private let transcriptWriterAuthority: TranscriptWriterRegistry.Registration
    /// Runs after a rejected refresh token ended the session, before ``APIClient`` throws
    /// `sessionExpired`, with the ``generation`` that ended it, and whether the Keychain delete
    /// failed, which leaves the rejected tokens stored.
    private let onExpire: @MainActor @Sendable (UUID, Int, Bool) async -> Void
    /// Held around each refresh request on iOS; `nil` takes no grant and never hops to the main
    /// actor, as on the Mac, which doesn't suspend the app.
    private let refreshActivity: (any BackgroundActivity)?
    private var session: StoredSession?
    /// The pair that began this process's session, unchanged by refreshes.
    private var sessionInitialTokens: AuthTokens?
    /// A fresh opaque identity for every successful sign-in, retained across token refreshes.
    /// Legacy sessions get a candidate on load, but it is not exposed until a write succeeds.
    private var sessionInstanceID: UUID?
    private var persistedSessionInstanceID: UUID?
    /// Shared only with snapshots of this process session; no ended-session history is kept.
    private var expiryProof: SessionExpiryProof?
    private var customHeaders: [String: String] = [:]
    private var isLoaded = false
    /// The session or its identity hasn't been written to the Keychain yet.
    private var needsWrite = false
    /// Bumped by every sign-in, sign-out, expiry and removal, so ``AccountManager`` can ignore an
    /// expiry, or skip a delete, that a newer sign-in has already replaced.
    private var generation = 0
    /// The ``AccountManager`` call whose sign-in stored `session`, or 0 if it was read from the
    /// Keychain, so a sign-out can keep a session that a newer call stored.
    private var sessionOperation = 0
    /// The refresh running for each pair and session, from whichever client started it.
    private var refreshes: [TokenSnapshot: (id: Int, task: Task<Bool, any Error>)] = [:]
    private var nextRefreshID = 0
    /// Test hook: called whenever a refresh waits for one another client started, and whenever an
    /// expiry waits for a refresh of the rejected pair.
    private var refreshJoinObserver: (@Sendable () -> Void)?
    /// Test-only hook: runs after the grant began and before the refresh is checked again, so a
    /// test can change the session or join the flight in that window. Never called without a
    /// `refreshActivity`.
    private var refreshHoldDidBegin: (@Sendable () async -> Void)?

    /// The name of the system grant. Fixed: it is logged publicly when the system's time runs out.
    static let refreshActivityName = "Session refresh"

    init(
        connectionID: UUID, vault: CredentialVault, refreshActivity: (any BackgroundActivity)? = nil,
        onExpire: @escaping @MainActor @Sendable (UUID, Int, Bool) async -> Void
    ) {
        self.connectionID = connectionID
        self.vault = vault
        self.transcriptWriterAuthority = TranscriptWriterRegistry.shared.register(connectionID)
        self.refreshActivity = refreshActivity
        self.onExpire = onExpire
    }

    /// Only for fake-Keychain tests; actors sharing a fake vault must share this registry.
    init(
        connectionID: UUID, testingKeychain: any TranscriptAuthorityTestKeychain,
        testingTranscriptRegistry: TranscriptWriterRegistry, refreshActivity: (any BackgroundActivity)? = nil,
        onExpire: @escaping @MainActor @Sendable (UUID, Int, Bool) async -> Void
    ) {
        self.connectionID = connectionID
        self.vault = CredentialVault(keychain: testingKeychain)
        self.transcriptWriterAuthority = testingTranscriptRegistry.register(connectionID)
        self.refreshActivity = refreshActivity
        self.onExpire = onExpire
    }

    /// Test hook: production-created credentials must use the process-wide registry.
    func usesSharedTranscriptRegistry() -> Bool { transcriptWriterAuthority.usesSharedRegistry }

    /// The stored session and custom headers, read from the Keychain the first time. Retries a
    /// pending write.
    func load() throws(KeychainError) -> (session: StoredSession?, customHeaders: [String: String]) {
        try readIfNeeded()
        writeIfNeeded()
        return (session, customHeaders)
    }

    /// Reads the session and its persisted identity together, retrying pending writes.
    /// A failed identity migration leaves usable credentials but returns no identity. Only the
    /// identity is known to be durable: refreshed tokens may still have a pending write.
    /// Existing token-only external requests do not carry this metadata.
    func loadIdentifiedSession() throws(KeychainError) -> (session: StoredSession?, sessionInstanceID: UUID?) {
        let loaded = try load()
        return (loaded.session, persistedSessionInstanceID)
    }

    /// Fail closed if the identity could not be read or its migration could not be persisted.
    func transcriptWriterCapability() -> TranscriptWriterRegistry.Capability? {
        guard let identified = try? loadIdentifiedSession(), identified.session != nil,
            identified.sessionInstanceID != nil
        else { return nil }
        return transcriptWriterAuthority.capability()
    }

    /// The stored session, as ``load()`` returns it, its ``generation``, for a delete with
    /// ``signOut(ifGeneration:savedBefore:)`` that mustn't end a session stored after this read,
    /// and whether a sign-in in this process stored it.
    func loadSession() throws(KeychainError) -> (session: StoredSession?, generation: Int, storedBySignIn: Bool) {
        (try load().session, generation, sessionOperation != 0)
    }

    /// ``load()`` and the ``generation`` that stored it, read together, so a client made for that
    /// generation can be matched with the session and headers read here.
    func loadWithGeneration() throws(KeychainError) -> (
        session: StoredSession?, customHeaders: [String: String], generation: Int
    ) {
        let loaded = try load()
        return (loaded.session, loaded.customHeaders, generation)
    }

    /// The custom headers and the ``generation`` that stored them, read together, so a token
    /// read meanwhile can be matched with the headers it was saved with.
    func loadConfiguration() throws(KeychainError) -> (customHeaders: [String: String], generation: Int) {
        (try load().customHeaders, generation)
    }

    /// Stores a new sign-in. Returns its generation and the session it replaced, for the server
    /// sign-out. Throws, keeping the previous session and custom headers in memory and in the
    /// Keychain, if the Keychain can't be written.
    /// - Parameter operation: The ``AccountManager`` call signing in, from 1.
    func signIn(
        _ new: StoredSession, customHeaders headers: [String: String], operation: Int = 1
    ) throws(KeychainError) -> (generation: Int, replaced: StoredSession?) {
        let replaced = try? load().session
        let identity = UUID()
        transcriptWriterAuthority.beginMutation()
        defer { transcriptWriterAuthority.endMutation() }
        try vault.setCredentials(
            session: new, customHeaders: headers, sessionInstanceID: identity, for: connectionID)
        transcriptWriterAuthority.didSignIn()
        activationFence.setReaderIdentity(identity)
        session = new
        sessionInitialTokens = new.tokens
        sessionInstanceID = identity
        persistedSessionInstanceID = identity
        expiryProof = SessionExpiryProof()
        customHeaders = headers
        isLoaded = true
        needsWrite = false
        generation += 1
        sessionOperation = operation
        return (generation, replaced)
    }

    /// Ends the session, keeping the custom headers. Returns the session that ended, for the
    /// server sign-out, and the error if the Keychain item couldn't be deleted yet, or `nil`,
    /// changing nothing, if the session isn't one of these.
    /// - Parameters:
    ///   - expected: Only sign out if the session is still the one this generation stored.
    ///   - operation: Only sign out if the session was read from the Keychain or stored by a
    ///     sign-in that started before this ``AccountManager`` call, whatever order the two
    ///     reach this actor in.
    func signOut(
        ifGeneration expected: Int? = nil, savedBefore operation: Int = .max
    ) -> (ended: StoredSession?, deleteError: KeychainError?)? {
        guard expected == nil || expected == generation, sessionOperation < operation else { return nil }
        let ended = try? load().session
        return (ended, clearSession())
    }

    /// Whether a sign-in that started after the ``AccountManager`` call `operation` stored the
    /// session.
    func holdsSignIn(after operation: Int) -> Bool {
        sessionOperation > operation
    }

    /// Deletes the Keychain item. Returns what it held, for the server sign-out. Throws, changing
    /// nothing in memory or in the Keychain, if the delete fails.
    func removeAll() throws(KeychainError) -> (session: StoredSession?, customHeaders: [String: String]) {
        let loaded = (try? load()) ?? (session, customHeaders)
        transcriptWriterAuthority.beginMutation()
        defer { transcriptWriterAuthority.endMutation() }
        try vault.removeAll(for: connectionID)
        transcriptWriterAuthority.retire()
        transcriptWriterAuthority.didWrite()
        activationFence.setReaderIdentity(nil)
        session = nil
        sessionInitialTokens = nil
        sessionInstanceID = nil
        persistedSessionInstanceID = nil
        expiryProof = nil
        customHeaders = [:]
        isLoaded = true
        needsWrite = false
        generation += 1
        sessionOperation = 0
        return loaded
    }

    /// Deletes the Keychain item as ``removeAll()`` does, only if the session is still the one
    /// stored at generation `expected`; otherwise returns `nil`, changing nothing.
    func removeAll(
        ifGeneration expected: Int
    ) throws(KeychainError) -> (session: StoredSession?, customHeaders: [String: String])? {
        guard expected == generation else { return nil }
        return try removeAll()
    }

    /// Lets tests wait until a refresh, or an expiry, is waiting for another client's refresh.
    func observeRefreshJoins(_ observer: @escaping @Sendable () -> Void) {
        refreshJoinObserver = observer
    }

    /// Lets tests act after a refresh's grant began; see ``refreshHoldDidBegin``.
    func observeRefreshHoldBegin(_ hook: @escaping @Sendable () async -> Void) {
        refreshHoldDidBegin = hook
    }

    // MARK: - TokenProvider

    func tokens() -> AuthTokens? {
        do {
            _ = try load()
        } catch {
            Log.auth.error("Couldn't read a connection's session: \(Log.redact(error.description), privacy: .public)")
            return nil
        }
        return session?.tokens
    }

    func tokenSnapshot() async -> TokenSnapshot? {
        tokens().map {
            TokenSnapshot(
                tokens: $0, sessionGeneration: generation, sessionInitialTokens: sessionInitialTokens,
                sessionInstanceID: persistedSessionInstanceID, expiryProof: expiryProof,
                activationEpoch: activationFence.current)
        }
    }

    func replaceTokens(expected: AuthTokens, with new: AuthTokens) -> Bool {
        guard let current = session, current.tokens == expected else { return false }
        session = StoredSession(tokens: new, openIDSession: current.openIDSession)
        needsWrite = true
        writeIfNeeded()
        return true
    }

    func replaceTokens(expected: TokenSnapshot, with new: AuthTokens) async -> Bool {
        guard expected.sessionGeneration == generation else { return false }
        return replaceTokens(expected: expected.tokens, with: new)
    }

    nonisolated func isActivationCurrent(_ authority: UInt64?) -> Bool {
        authority == nil || authority == activationFence.current
    }

    func expireSession(ifCurrent rejected: AuthTokens) async -> Bool {
        await expireSession(ifCurrent: legacySnapshot(rejected), authority: nil, afterRefreshes: false) == .expired
    }

    func expireSession(ifCurrent rejected: TokenSnapshot) async -> Bool {
        await expireSession(ifCurrent: rejected, authority: nil, afterRefreshes: false) == .expired
    }

    func expireSessionAfterRefreshes(ifCurrent rejected: AuthTokens) async -> Bool {
        await expireSession(ifCurrent: legacySnapshot(rejected), authority: nil, afterRefreshes: true) == .expired
    }

    func expireSessionAfterRefreshes(ifCurrent rejected: TokenSnapshot) async -> Bool {
        await expireSession(ifCurrent: rejected, authority: nil, afterRefreshes: true) == .expired
    }

    private func legacySnapshot(_ tokens: AuthTokens) -> TokenSnapshot {
        TokenSnapshot(
            tokens: tokens, sessionGeneration: generation, sessionInitialTokens: sessionInitialTokens,
            sessionInstanceID: persistedSessionInstanceID, expiryProof: expiryProof)
    }

    func expireSession(
        ifCurrent rejected: TokenSnapshot, authority: UInt64?, afterRefreshes: Bool
    ) async -> SessionExpiryResult {
        if afterRefreshes {
            while let running = refreshes[rejected] {
                refreshJoinObserver?()
                _ = try? await running.task.value
            }
        }
        // Deny existing transcript permits before memory clears. Registry and fence locks
        // never nest; temporary denial is restored if the expiry does not commit.
        transcriptWriterAuthority.beginMutation()
        let committed: Int?? = activationFence.commitExpiry(authority) {
            guard rejected.sessionGeneration == generation, session?.tokens == rejected.tokens else { return nil }
            expiryProof?.recordServerExpiry()  // Atomic flag, not another mutex.
            clearSessionMemory()
            return generation
        }
        guard let result = committed else {
            transcriptWriterAuthority.endMutation()
            return .revoked
        }
        guard let expiredGeneration = result else {
            transcriptWriterAuthority.endMutation()
            return .notCurrent
        }
        // Same actor step, with no suspension since the commit. Persist outside the fence.
        let deleteFailed = persistClear() != nil
        transcriptWriterAuthority.endMutation()
        // Once committed, retain generation-bound UI handling and failed-clear compensation.
        await onExpire(connectionID, expiredGeneration, deleteFailed)
        return .expired
    }

    @discardableResult
    func refreshTokens(_ tokens: AuthTokens, using refresh: @escaping @Sendable () async throws -> Void) async throws
        -> Bool
    {
        try await refreshTokens(
            TokenSnapshot(
                tokens: tokens, sessionGeneration: generation, sessionInitialTokens: sessionInitialTokens,
                sessionInstanceID: persistedSessionInstanceID, expiryProof: expiryProof),
            using: refresh)
    }

    @discardableResult
    func refreshTokens(
        _ snapshot: TokenSnapshot, using refresh: @escaping @Sendable () async throws -> Void
    ) async throws -> Bool {
        guard snapshot.sessionGeneration == generation else { return false }
        if let running = refreshes[snapshot] {
            refreshJoinObserver?()
            return try await running.task.value
        }
        nextRefreshID += 1
        let id = nextRefreshID
        let task = Task {
            // Unregistered before it finishes, as in `APIClient`, so nothing joins it once done.
            // Every grant has ended by then, so a caller that joins during the grant's awaits
            // shares this flight's outcome and never starts a second refresh.
            defer { if refreshes[snapshot]?.id == id { refreshes[snapshot] = nil } }
            // Another sign-in or refresh replaced the pair while this waited for the actor: its
            // refresh token may have rotated, so don't send it. The caller reads the stored pair.
            guard isRefreshable(snapshot) else { return false }
            guard let activity = refreshActivity else {
                try await refresh()
                return true
            }
            // Best effort: the system may refuse the grant, end it after about 30 seconds, or
            // end the process. `refresh()` returns once the server answered and the Keychain
            // save was attempted; a failed save keeps the pair in memory, as before.
            let grant = await activity.begin(name: Self.refreshActivityName)
            if let didBegin = refreshHoldDidBegin { await didBegin() }
            // The hop above let a sign-in, sign-out or removal run: don't send a stale token.
            guard isRefreshable(snapshot) else {
                await activity.end(grant)
                return false
            }
            do {
                try await refresh()
            } catch {
                await activity.end(grant)
                throw error
            }
            await activity.end(grant)
            return true
        }
        refreshes[snapshot] = (id, task)
        return try await task.value
    }

    /// Whether `snapshot`'s pair may still be sent: no sign-in, sign-out or refresh has replaced
    /// it. Both checks of a flight use this, so they can't differ. An unreadable Keychain doesn't
    /// block it, as before.
    private func isRefreshable(_ snapshot: TokenSnapshot) -> Bool {
        guard snapshot.sessionGeneration == generation else { return false }
        if let stored = try? load().session, stored.tokens != snapshot.tokens { return false }
        return true
    }

    // MARK: - Private

    @discardableResult
    private func clearSession() -> KeychainError? {
        activationFence.setReaderIdentity(nil)
        transcriptWriterAuthority.retire()
        clearSessionMemory()
        return persistClear()
    }

    /// Only actor memory and scalar state: safe inside the activation fence.
    private func clearSessionMemory() {
        session = nil
        sessionInitialTokens = nil
        sessionInstanceID = nil
        persistedSessionInstanceID = nil
        expiryProof = nil
        generation += 1
        sessionOperation = 0
        needsWrite = true
    }

    private func persistClear() -> KeychainError? {
        transcriptWriterAuthority.retire()
        let error = writeIfNeeded()
        if error != nil { transcriptWriterAuthority.failedClear() }
        return error
    }

    private func readIfNeeded() throws(KeychainError) {
        guard !isLoaded else { return }
        let stored = try vault.credentials(for: connectionID)
        // A sign-out whose delete failed is still pending; the Keychain copy is stale.
        if !needsWrite {
            session = stored.session
            sessionInitialTokens = session?.tokens
            expiryProof = session == nil ? nil : SessionExpiryProof()
            persistedSessionInstanceID = stored.sessionInstanceID
            sessionInstanceID = session == nil ? nil : stored.sessionInstanceID ?? UUID()
            needsWrite = sessionInstanceID != persistedSessionInstanceID
        }
        customHeaders = stored.customHeaders
        activationFence.setReaderIdentity(session == nil ? nil : persistedSessionInstanceID)
        isLoaded = true
    }

    @discardableResult
    private func writeIfNeeded() -> KeychainError? {
        guard needsWrite else { return nil }
        do {
            // The custom headers are written with the session, so they must be read first.
            try readIfNeeded()
            try vault.setCredentials(
                session: session, customHeaders: customHeaders, sessionInstanceID: sessionInstanceID, for: connectionID)
            transcriptWriterAuthority.didWrite()
            persistedSessionInstanceID = sessionInstanceID
            activationFence.setReaderIdentity(session == nil ? nil : persistedSessionInstanceID)
            needsWrite = false
            return nil
        } catch {
            Log.auth.error("Couldn't save a connection's session: \(Log.redact(error.description), privacy: .public)")
            return error
        }
    }
}
