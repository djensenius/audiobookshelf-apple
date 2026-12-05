/// Version gates for a connected server (ADR 0007). All version checks go through this type.
public struct ServerFeatures: Sendable, Hashable {
    /// The oldest server the app can sign in to.
    public static let minimumSupported = ServerVersion(2, 26, 0)

    /// From this version the public session track route accepts index `0` for podcast
    /// episode tracks whose `index` is `null` (episodes created before 2.21.0).
    public static let nullIndexEpisodeTrackRoute = ServerVersion(2, 26, 3)

    /// The scanner broadcasts author book count changes from this version.
    public static let authorCountEvents = ServerVersion(2, 36, 0)

    /// The metadata search providers endpoint was added in this version.
    public static let searchProviders = ServerVersion(2, 31, 0)

    /// Account session management routes and logout-all were added in 2.36.0.
    public static let accountSessions = ServerVersion(2, 36, 0)

    public let version: ServerVersion

    public init(version: ServerVersion) {
        self.version = version
    }

    /// Returns `nil` when `serverVersion` can't be parsed; callers treat that as unsupported.
    public init?(serverVersion: String) {
        guard let version = ServerVersion(serverVersion) else { return nil }
        self.init(version: version)
    }

    /// Whether the app can sign in to and use this server.
    public var isSupported: Bool { version >= Self.minimumSupported }

    /// Whether a podcast episode track with a `null` index can be played via the public
    /// session track route.
    public var supportsNullIndexEpisodeTracks: Bool { version >= Self.nullIndexEpisodeTrackRoute }

    /// Progress sorting was exposed by the upstream client in 2.27; its date sorts in 2.29.
    public var supportsProgressSort: Bool { version >= ServerVersion(2, 27, 0) }
    public var supportsProgressDateSorts: Bool { version >= ServerVersion(2, 29, 0) }

    public var supportsAuthorCountEvents: Bool { version >= Self.authorCountEvents }

    public var supportsSearchProviders: Bool { version >= Self.searchProviders }

    public var supportsAccountSessions: Bool { version >= Self.accountSessions }

    /// Whether a podcast episode track with this `index` must use the `?token=` file URL
    /// fallback instead of the public session track route. Remove when `minimumSupported`
    /// reaches 2.26.3.
    public func requiresTokenFallback(forEpisodeTrackIndex index: Int?) -> Bool {
        index == nil && !supportsNullIndexEpisodeTracks
    }
}
