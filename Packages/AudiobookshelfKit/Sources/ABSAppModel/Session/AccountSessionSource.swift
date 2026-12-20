import ABSAPI
import Foundation
import Observation

/// The account state ``SessionLifecycle`` follows.
public enum AccountSessionPhase: Sendable, Hashable {
    case signedOut
    /// Restoring the saved session or switching to another connection.
    case restoring
    /// Signed in. `isOffline` is `true` when the saved session is used without the server.
    case active(SessionIdentity, isOffline: Bool)

    public var identity: SessionIdentity? {
        if case .active(let identity, _) = self { identity } else { nil }
    }
}

/// The accounts seam of ``SessionLifecycle``; `AccountManager` conforms through an adapter.
///
/// ``phase`` and ``client`` must be observable: the lifecycle watches them with `Observations`.
/// A session whose identity disappears without a ``SessionLifecycle`` transition is treated as
/// expired on the server. Sign out, switch and remove through ``SessionLifecycle``, not the
/// source, so the session is flushed and ended first; before signing in to another account
/// while signed in, run the sign-in inside ``SessionLifecycle/performAccountChange(from:_:)``.
@MainActor
public protocol AccountSessionSource: AnyObject, Observable, Sendable {
    var phase: AccountSessionPhase { get }
    /// The active connection's client, or `nil` when there's none (for example offline with an
    /// unreadable Keychain).
    var client: APIClient? { get }

    /// Synchronously revokes request rejection authority when a running lifecycle session ends.
    /// Reconnect of the same session does not call this hook.
    func endActivation(of identity: SessionIdentity)

    /// Captured synchronously at lifecycle start as an immutable source-epoch anchor. A later
    /// trusted readiness projection may acquire new proof only within that exact source epoch.
    /// Unknown credential proof denies derived work, never ordinary offline reading.
    func readerActivation(for identity: SessionIdentity) -> ReaderAccountActivation?

    /// Restores the saved session at launch.
    /// - Throws: Only when the local store can't be used; the gate then shows
    ///   ``AuthGate/storeUnavailable(_:)``. Otherwise failures leave ``phase`` signed out.
    func restore() async throws
    /// Signs out of the active connection.
    /// - Returns: An OpenID end-session URL to open, if the server returned one.
    func logout() async -> URL?
    /// Signs out of `connectionID` after it stopped being active, as when the server signed it
    /// out first, including a rejection during the flush of an explicit sign-out; does nothing if
    /// it's active again or, in `AccountManager`, a sign-in stored a session since it stopped
    /// being active. A sign-in that itself stopped being active again isn't told apart. Tokens a
    /// rejection already discarded can't end the server session, so that leaves the local
    /// sign-out only.
    /// - Returns: An OpenID end-session URL to open, as for ``logout()``.
    func logout(connectionID: UUID) async -> URL?
    /// Makes another saved connection active.
    func `switch`(to connectionID: UUID) async throws
    /// Forgets a saved connection, signing out if it's the active one.
    /// - Returns: An OpenID end-session URL to open, as for ``logout()``.
    func remove(_ connectionID: UUID) async throws -> URL?
    /// The saved connection signed in to a Handoff activity's account, for
    /// ``HandoffActivity/resolve(using:)``: one that matches it and still has a saved session to
    /// switch to. `nil` when no connection here is.
    func connectionID(for account: HandoffAccount) async -> UUID?
}

extension AccountSessionSource {
    public func endActivation(of identity: SessionIdentity) {}
    public func readerActivation(for identity: SessionIdentity) -> ReaderAccountActivation? { nil }
    /// Nothing to sign out of once the connection isn't active.
    public func logout(connectionID: UUID) async -> URL? { nil }

    /// No saved connections to match, so an activity that names an account opens nothing.
    public func connectionID(for account: HandoffAccount) async -> UUID? { nil }
}
