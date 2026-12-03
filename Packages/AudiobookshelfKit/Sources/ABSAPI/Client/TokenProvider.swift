/// An access and refresh token pair for one server connection.
public struct AuthTokens: Sendable, Hashable {
    public var accessToken: String
    public var refreshToken: String

    public init(accessToken: String, refreshToken: String) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
    }
}

/// A token pair bound to the saved session that supplied it. The identity and initial pair
/// remain unchanged across refreshes; a replacement or expiry changes the identity.
public struct TokenSnapshot: Sendable, Hashable {
    public let tokens: AuthTokens
    public let sessionGeneration: Int?
    public let sessionInitialTokens: AuthTokens?

    public init(
        tokens: AuthTokens, sessionGeneration: Int? = nil, sessionInitialTokens: AuthTokens? = nil
    ) {
        self.tokens = tokens
        self.sessionGeneration = sessionGeneration
        self.sessionInitialTokens = sessionInitialTokens
    }

    var accessToken: String { tokens.accessToken }
    var refreshToken: String { tokens.refreshToken }
}

/// Supplies and persists the tokens ``APIClient`` uses for one server connection.
///
/// The app implements this over the Keychain; tests use an in-memory fake. Providers implementing
/// the snapshot operations compare the stored pair and session identity atomically, so a new
/// sign-in reusing the pair isn't overwritten or cleared by an older request. The default snapshot
/// operations use the legacy pair-only operations and cannot distinguish identical sessions.
public protocol TokenProvider: Sendable {
    /// The current tokens, or `nil` when signed out.
    func tokens() async -> AuthTokens?

    /// Atomically replaces `expected` with `new` (tokens returned by `POST /auth/refresh`) and
    /// returns `true`; returns `false` without changing anything if the stored pair is no
    /// longer `expected` (the user signed out or signed in with different tokens).
    ///
    /// The server has already rotated the refresh token, so a successful swap must not be lost:
    /// if persisting fails, keep the pair in memory and keep returning it from ``tokens()``.
    /// The Keychain implementation must use an after-first-unlock accessibility class so
    /// refreshes work in the background while the device is locked (for example during
    /// playback).
    func replaceTokens(expected: AuthTokens, with new: AuthTokens) async -> Bool

    /// Atomically clears the stored tokens and returns the user to the signed-out state if
    /// they still equal `rejected` (the server rejected its refresh token), returning `true`.
    /// Returns `false` without changing anything if the stored pair is different.
    func expireSession(ifCurrent rejected: AuthTokens) async -> Bool

    /// Runs `refresh`, a client's `POST /auth/refresh` of `tokens`. A provider that several
    /// clients share should run one refresh of a pair at a time, and have the others wait for it
    /// and share its outcome: the server rotates the refresh token, so it would reject a second
    /// refresh of the pair, which would end the session the first one renewed. The default runs
    /// `refresh`.
    ///
    /// Returns whether a refresh of `tokens` completed: this `refresh`, or another client's that
    /// this call waited for. `false` when none ran, for example because a sign-in had already
    /// replaced the pair. The default returns `true` once `refresh` returns.
    @discardableResult
    func refreshTokens(_ tokens: AuthTokens, using refresh: @escaping @Sendable () async throws -> Void) async throws
        -> Bool

    /// ``expireSession(ifCurrent:)`` for a 401 to a request that used `rejected` after a refresh
    /// produced it (not for the refresh endpoint itself rejecting its refresh token, which runs
    /// inside a refresh and mustn't wait for it). A provider that shares refreshes between clients
    /// should first wait for any in progress of `rejected`, which another client may be about to
    /// replace with a newer pair, and compare only then. The default doesn't wait.
    func expireSessionAfterRefreshes(ifCurrent rejected: AuthTokens) async -> Bool

    /// Reads the pair, session identity and initial pair atomically. The initial pair is the pair
    /// saved by sign-in, or first loaded in this process; it does not change on refresh. Providers
    /// that can replace a session with identical tokens must implement all snapshot operations
    /// atomically. Non-`nil` identities strictly increase for each replacement or expiry, are
    /// scoped to this provider, and need not survive process exit.
    func tokenSnapshot() async -> TokenSnapshot?
    func replaceTokens(expected: TokenSnapshot, with new: AuthTokens) async -> Bool
    func expireSession(ifCurrent rejected: TokenSnapshot) async -> Bool
    func expireSessionAfterRefreshes(ifCurrent rejected: TokenSnapshot) async -> Bool
    func refreshTokens(
        _ snapshot: TokenSnapshot, using refresh: @escaping @Sendable () async throws -> Void
    ) async throws -> Bool
}

extension TokenProvider {
    /// Legacy providers retain pair-based behavior; providers with replaceable sessions should
    /// implement these requirements with an identity and atomic comparisons.
    public func tokenSnapshot() async -> TokenSnapshot? {
        await tokens().map { TokenSnapshot(tokens: $0) }
    }

    public func replaceTokens(expected: TokenSnapshot, with new: AuthTokens) async -> Bool {
        await replaceTokens(expected: expected.tokens, with: new)
    }

    public func expireSession(ifCurrent rejected: TokenSnapshot) async -> Bool {
        await expireSession(ifCurrent: rejected.tokens)
    }

    public func expireSessionAfterRefreshes(ifCurrent rejected: TokenSnapshot) async -> Bool {
        await expireSessionAfterRefreshes(ifCurrent: rejected.tokens)
    }

    public func refreshTokens(
        _ snapshot: TokenSnapshot, using refresh: @escaping @Sendable () async throws -> Void
    ) async throws -> Bool {
        try await refreshTokens(snapshot.tokens, using: refresh)
    }

    public func expireSessionAfterRefreshes(ifCurrent rejected: AuthTokens) async -> Bool {
        await expireSession(ifCurrent: rejected)
    }

    @discardableResult
    public func refreshTokens(
        _ tokens: AuthTokens, using refresh: @escaping @Sendable () async throws -> Void
    ) async throws -> Bool {
        try await refresh()
        return true
    }
}
