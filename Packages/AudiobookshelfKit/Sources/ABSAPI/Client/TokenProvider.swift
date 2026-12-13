import Foundation
import Synchronization

/// An access and refresh token pair for one server connection.
public struct AuthTokens: Sendable, Hashable {
    public var accessToken: String
    public var refreshToken: String

    public init(accessToken: String, refreshToken: String) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
    }
}

/// Credentials for a request made outside ``APIClient``. Retain the whole snapshot until the
/// request finishes and pass it to ``APIClient/externalCredential(replacing:)`` after a 401.
/// The opaque identity is local metadata, never an HTTP header or parameter. It survives provider
/// reconstruction when storage supports it; it does not assert that the token itself is durable.
/// A missing identity permits an initial request, but cannot authorize rejection recovery.
public struct ExternalCredentialSnapshot: Sendable, Hashable {
    public let accessToken: String
    public let sessionInstanceID: UUID?

    public init(accessToken: String, sessionInstanceID: UUID?) {
        self.accessToken = accessToken
        self.sessionInstanceID = sessionInstanceID
    }
}

extension ExternalCredentialSnapshot: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { "ExternalCredentialSnapshot(<redacted>)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

/// Provider-owned, process-local proof for one session lifetime. A snapshot retains this cell
/// across suspension, so a guarded server expiry remains observable even after its refresh
/// flight has finished. There is no history table: only the current session and retained
/// snapshots own cells. Contains no tokens, identifiers or timestamps and is never persisted
/// or included in external credentials or HTTP requests.
/// Client receipt and lineage cache keys omit the cell; in-flight snapshots still retain it.
public final class SessionExpiryProof: Sendable {
    private let expired = Atomic(false)

    public init() {}

    public var wasExpiredByServer: Bool { expired.load(ordering: .acquiring) }

    /// Only call inside a successful guarded server-expiry operation, before clearing the
    /// session or suspending. Sign-out, removal and replacement must not mark the old cell.
    public func recordServerExpiry() {
        expired.store(true, ordering: .releasing)
    }
}

/// A token pair bound to the saved session that supplied it. The generation and initial pair
/// are process-scoped; the optional persisted identity also survives provider reconstruction.
/// All remain unchanged across refreshes; replacement or expiry changes the session.
/// Equality and hashing use the process-scoped pair/generation key, not persistence metadata:
/// publishing a previously unavailable identity must not split an in-flight legacy refresh.
/// The expiry proof likewise does not participate in the flight key.
public struct TokenSnapshot: Sendable, Hashable {
    public let tokens: AuthTokens
    public let sessionGeneration: Int?
    public let sessionInitialTokens: AuthTokens?
    public let sessionInstanceID: UUID?
    public let expiryProof: SessionExpiryProof?
    /// Process-local request rejection authority, deliberately excluded from shared-flight keys.
    public let activationEpoch: UInt64?

    public init(
        tokens: AuthTokens, sessionGeneration: Int? = nil, sessionInitialTokens: AuthTokens? = nil,
        sessionInstanceID: UUID? = nil, expiryProof: SessionExpiryProof? = nil, activationEpoch: UInt64? = nil
    ) {
        self.tokens = tokens
        self.sessionGeneration = sessionGeneration
        self.sessionInitialTokens = sessionInitialTokens
        self.sessionInstanceID = sessionInstanceID
        self.expiryProof = expiryProof
        self.activationEpoch = activationEpoch
    }

    var accessToken: String { tokens.accessToken }
    var refreshToken: String { tokens.refreshToken }

    // Flight keys remain process-scoped. Successfully retrying an identity-migration write
    // publishes metadata, not a new session, and must not split an in-flight legacy refresh.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.tokens == rhs.tokens && lhs.sessionGeneration == rhs.sessionGeneration
            && lhs.sessionInitialTokens == rhs.sessionInitialTokens
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(tokens)
        hasher.combine(sessionGeneration)
        hasher.combine(sessionInitialTokens)
    }
}

/// Outcome of an origin-bound expiry attempt. Revocation is not server-expiry proof.
public enum SessionExpiryResult: Sendable, Equatable {
    case expired
    case notCurrent
    case revoked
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

    /// Atomically compares request authority, generation and pair at the expiry memory commit.
    /// `authority` is captured once by the request, never borrowed from a later snapshot.
    func expireSession(
        ifCurrent rejected: TokenSnapshot, authority: UInt64?, afterRefreshes: Bool
    ) async -> SessionExpiryResult
    /// Advisory retry admission only; correctness requires the atomic expiry operation above.
    nonisolated func isActivationCurrent(_ authority: UInt64?) -> Bool

    /// Reads the pair, session identity and initial pair atomically. The initial pair is the pair
    /// saved by sign-in, or first loaded in this process; it does not change on refresh. Providers
    /// that can replace a session with identical tokens must implement all snapshot operations
    /// atomically. Non-`nil` process generations strictly increase for each replacement or expiry, are
    /// scoped to this provider, and need not survive process exit.
    /// `sessionInstanceID`, when supplied, is read atomically with the pair and generation and
    /// identifies a successfully persisted session instance. It must change for every successful
    /// sign-in, even with identical tokens, and remain stable across refreshes and reconstruction.
    /// Providers without durable identity leave it `nil`; external rejection recovery fails closed.
    /// Providers supplying durable identity must also implement the generation-safe snapshot
    /// operations with non-`nil` process generations; identity alone is not an atomic guard.
    /// They supply one `expiryProof` per process session, retained across token refreshes and
    /// marked only by a successful server-expiry comparison. Replacement creates a new cell.
    /// Snapshots retain the cell for overlapping reads; providers must not retain ended cells
    /// in a history collection. Legacy providers can leave it `nil`.
    func tokenSnapshot() async -> TokenSnapshot?
    func replaceTokens(expected: TokenSnapshot, with new: AuthTokens) async -> Bool
    func expireSession(ifCurrent rejected: TokenSnapshot) async -> Bool
    func expireSessionAfterRefreshes(ifCurrent rejected: TokenSnapshot) async -> Bool
    func refreshTokens(
        _ snapshot: TokenSnapshot, using refresh: @escaping @Sendable () async throws -> Void
    ) async throws -> Bool
}

extension TokenProvider {
    public nonisolated func isActivationCurrent(_ authority: UInt64?) -> Bool { true }

    public func expireSession(
        ifCurrent rejected: TokenSnapshot, authority: UInt64?, afterRefreshes: Bool
    ) async -> SessionExpiryResult {
        let expired =
            afterRefreshes
            ? await expireSessionAfterRefreshes(ifCurrent: rejected)
            : await expireSession(ifCurrent: rejected)
        return expired ? .expired : .notCurrent
    }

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
