import Foundation
import Testing

@testable import ABSAPI

@Suite struct SearchEndpointsTests {
    @Test func providersSendsAuthenticatedGetAndDecodesAllGroups() async throws {
        let stub = StubServer { _ in
            .json(
                """
                {"providers":{
                  "books":[{"value":"google","text":"Google"},{"value":"custom-book","text":"Custom Books"}],
                  "booksCovers":[{"value":"custom-book","text":"Custom Books"}],
                  "podcasts":[{"value":"custom-podcast","text":"Custom Podcasts"}]
                }}
                """)
        }
        let client = APIClient(
            configuration: try APIClientConfiguration(baseURL: stub.baseURL.appendingPathComponent("proxy")),
            tokenProvider: InMemoryTokenProvider(), sessionConfiguration: stub.sessionConfiguration())
        let endpoint = SearchEndpoints.providers()
        #expect(endpoint.requiresAuthentication)
        let response = try await client.send(endpoint)

        let request = try #require(stub.requests.first)
        #expect(stub.requests.count == 1)
        #expect(request.httpMethod == "GET")
        #expect(request.url?.path() == stub.baseURL.appendingPathComponent("proxy").path() + "/api/search/providers")
        #expect(request.url?.query() == nil)
        #expect(request.httpBody == nil)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer access-1")
        #expect(response.providers.books.map(\.value) == ["google", "custom-book"])
        #expect(response.providers.books.map(\.text) == ["Google", "Custom Books"])
        #expect(response.providers.booksCovers.map(\.value) == ["custom-book"])
        #expect(response.providers.booksCovers.map(\.text) == ["Custom Books"])
        #expect(response.providers.podcasts.map(\.value) == ["custom-podcast"])
        #expect(response.providers.podcasts.map(\.text) == ["Custom Podcasts"])
    }

    @Test func providersDecodesEmptyGroups() throws {
        let json = #"{"providers":{"books":[],"booksCovers":[],"podcasts":[]}}"#
        let response = try JSONDecoder().decode(SearchProvidersResponse.self, from: Data(json.utf8))
        #expect(response.providers.books.isEmpty)
        #expect(response.providers.booksCovers.isEmpty)
        #expect(response.providers.podcasts.isEmpty)
    }
}
