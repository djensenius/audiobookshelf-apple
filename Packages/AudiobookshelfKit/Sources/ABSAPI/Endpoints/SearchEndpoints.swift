import ABSCore

public enum SearchEndpoints {
    /// `GET /api/search/providers` on servers 2.31.0 and later. Callers must check
    /// `ServerFeatures.supportsSearchProviders` first, treating an unknown version as unsupported.
    public static func providers() -> Endpoint<SearchProvidersResponse> {
        Endpoint(.get, "/api/search/providers")
    }
}
