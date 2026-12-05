/// Available metadata search providers, including server-configured custom providers.
public struct SearchProvidersResponse: Decodable, Sendable, Hashable {
    public let providers: Providers

    public struct Providers: Decodable, Sendable, Hashable {
        public let books: [Provider]
        public let booksCovers: [Provider]
        public let podcasts: [Provider]
    }

    /// `value` is the server's provider identifier; `text` is its display name.
    public struct Provider: Decodable, Sendable, Hashable {
        public let value: String
        public let text: String
    }
}
