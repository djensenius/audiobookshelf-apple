import Foundation

/// Account authentication sessions, not playback sessions. Call only on servers with
/// `ServerFeatures.supportsAccountSessions`; an unknown version is unsupported.
public enum AccountSessionEndpoints {
    /// The optional refresh token lets the server mark the current session. Without a matching
    /// token every `current` flag is false; concurrent token rotations can also make it stale.
    /// A cookie must not override the supplied token.
    public static func list(
        page: Int = 0, itemsPerPage: Int = 10, refreshToken: String? = nil
    ) -> Endpoint<AccountSessionsResponse> {
        var headers: [String: String] = [:]
        if let refreshToken { headers["x-refresh-token"] = refreshToken }
        return Endpoint(
            .get, "/api/me/sessions",
            query: [
                URLQueryItem(name: "page", value: String(page)),
                URLQueryItem(name: "itemsPerPage", value: String(itemsPerPage)),
            ],
            headers: headers, staysOnOrigin: true, withheldCookies: ["refresh_token"])
    }

    /// Deletes the named session of the authenticated user, including the caller's own session.
    /// Its existing access token can remain valid (until expiry, if it expires); this does not
    /// sign out locally.
    public static func revoke(id: String) -> Endpoint<EmptyResponse> {
        Endpoint(.delete, "/api/me/sessions/\(pathSegment(id))", staysOnOrigin: true)
    }
}
