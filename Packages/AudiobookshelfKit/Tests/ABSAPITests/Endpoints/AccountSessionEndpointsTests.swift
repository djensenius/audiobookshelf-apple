import Foundation
import Testing

@testable import ABSAPI

private func client(_ server: StubServer, tokens: InMemoryTokenProvider = InMemoryTokenProvider()) throws -> APIClient {
    APIClient(
        configuration: try APIClientConfiguration(baseURL: server.baseURL),
        tokenProvider: tokens, sessionConfiguration: server.sessionConfiguration())
}

@Suite struct AccountSessionEndpointsTests {
    @Test func listSendsCredentialsAndDecodesPage() async throws {
        let server = StubServer { _ in
            .json(
                """
                {"total":2,"numPages":2,"page":1,"itemsPerPage":1,"sessions":[{
                "id":"s1","ipAddress":"127.0.0.1","userAgent":"app",
                "deviceInfo":{"browserName":"Browser","osName":"iOS","model":"Phone"},
                "createdAt":1700000000000,"updatedAt":null,"current":true}]}
                """)
        }
        let api = try client(server)
        let jar = try #require(api.cookieStorage)
        jar.setCookie(
            try #require(
                HTTPCookie(properties: [
                    .name: "refresh_token", .value: "wrong", .domain: server.host, .path: "/",
                ])))

        let page = try await api.send(AccountSessionEndpoints.list(page: 1, itemsPerPage: 1, refreshToken: "refresh-1"))
        #expect(page.total == 2 && page.numPages == 2 && page.page == 1 && page.itemsPerPage == 1)
        let session = try #require(page.sessions.first)
        #expect(session.id == "s1" && session.ipAddress == "127.0.0.1" && session.userAgent == "app")
        #expect(session.deviceInfo?.browserName == "Browser" && session.deviceInfo?.osName == "iOS")
        #expect(session.deviceInfo?.model == "Phone" && session.deviceInfo?.vendor == nil)
        #expect(session.createdAt == 1_700_000_000_000 && session.updatedAt == nil && session.current)
        let request = try #require(server.requests.first)
        #expect(request.httpMethod == "GET" && request.url?.path() == "/abs/api/me/sessions")
        #expect(
            URLComponents(url: try #require(request.url), resolvingAgainstBaseURL: false)?.queryItems == [
                URLQueryItem(name: "page", value: "1"), URLQueryItem(name: "itemsPerPage", value: "1"),
            ])
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer access-1")
        #expect(request.value(forHTTPHeaderField: "x-refresh-token") == "refresh-1")
        #expect(request.value(forHTTPHeaderField: "Cookie")?.contains("refresh_token=") != true)
        #expect(AccountSessionEndpoints.list().staysOnOrigin)
    }

    @Test func nullAndEmptySessionFieldsDecode() throws {
        let json = """
            {"total":1,"numPages":1,"page":0,"itemsPerPage":10,"sessions":[{
            "id":"s1","ipAddress":null,"userAgent":null,"deviceInfo":null,
            "createdAt":null,"updatedAt":null,"current":false}]}
            """
        let page = try JSONDecoder().decode(AccountSessionsResponse.self, from: Data(json.utf8))
        #expect(page.sessions.first?.deviceInfo == nil && page.sessions.first?.current == false)
        let guest = #"{"sessions":[],"total":0,"numPages":0,"page":0,"itemsPerPage":10}"#
        #expect(try JSONDecoder().decode(AccountSessionsResponse.self, from: Data(guest.utf8)).sessions.isEmpty)
    }

    @Test func missingCurrentFlagDoesNotDecodeAsFalse() {
        let json = #"{"total":1,"numPages":1,"page":0,"itemsPerPage":10,"sessions":[{"id":"s1"}]}"#
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(AccountSessionsResponse.self, from: Data(json.utf8))
        }
    }

    @Test func malformedResponseThrows() async throws {
        let server = StubServer { _ in
            .json(#"{"sessions":"invalid","total":0,"numPages":0,"page":0,"itemsPerPage":10}"#)
        }
        do {
            _ = try await client(server).send(AccountSessionEndpoints.list())
            Issue.record("Expected decoding error")
        } catch let error as APIError {
            guard case .decoding = error else {
                Issue.record("Expected decoding error, got \(error)")
                return
            }
        }
    }

    @Test func revokeSendsAuthenticatedDeleteAndEncodesID() async throws {
        let server = StubServer { _ in .text("OK", status: 200) }
        _ = try await client(server).send(AccountSessionEndpoints.revoke(id: "a/b"))
        let request = try #require(server.requests.first)
        #expect(request.httpMethod == "DELETE")
        #expect(request.url?.absoluteString == "\(server.baseURL.absoluteString)/api/me/sessions/a%2Fb")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer access-1")
        #expect(AccountSessionEndpoints.revoke(id: "s1").staysOnOrigin)
    }

    @Test(arguments: [
        (400, APIError.http(status: 400, message: "Bad Request")),
        (403, APIError.forbidden(message: "Bad Request")), (404, APIError.notFound),
    ])
    func revokeErrors(status: Int, expected: APIError) async throws {
        let server = StubServer { _ in .text("Bad Request", status: status) }
        await #expect(throws: expected) {
            try await client(server).send(AccountSessionEndpoints.revoke(id: "s1"))
        }
    }

    @Test func authenticatedEndpointsRequireTokens() async throws {
        let server = StubServer { _ in .text("OK", status: 200) }
        let api = try client(server, tokens: InMemoryTokenProvider(nil))
        await #expect(throws: APIError.notAuthenticated) { try await api.send(AccountSessionEndpoints.list()) }
        await #expect(throws: APIError.notAuthenticated) {
            try await api.send(AccountSessionEndpoints.revoke(id: "s1"))
        }
        #expect(server.requests.isEmpty)
    }

    @Test func logoutAllUsesRefreshTokenAndNotBearer() async throws {
        let server = StubServer { _ in .json(#"{"redirect_url":null}"#) }
        let api = try client(server)
        let jar = try #require(api.cookieStorage)
        jar.setCookie(
            try #require(
                HTTPCookie(properties: [
                    .name: "refresh_token", .value: "wrong", .domain: server.host, .path: "/",
                ])))
        let endpoint = AuthEndpoints.logoutAllDevices(refreshToken: "refresh-1")
        #expect(!endpoint.requiresAuthentication && endpoint.staysOnOrigin)
        #expect(try await api.send(endpoint) == LogoutResponse())
        let request = try #require(server.requests.first)
        #expect(request.httpMethod == "POST" && request.url?.path() == "/abs/logout")
        #expect(request.url?.query() == "allDevices=1")
        #expect(request.value(forHTTPHeaderField: "x-refresh-token") == "refresh-1")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(request.value(forHTTPHeaderField: "Cookie")?.contains("refresh_token=") != true)
    }

    @Test func logoutAllPropagatesServerError() async throws {
        let server = StubServer { _ in .text("Server Error", status: 500) }
        await #expect(throws: APIError.http(status: 500, message: "Server Error")) {
            try await client(server).send(AuthEndpoints.logoutAllDevices(refreshToken: "refresh-1"))
        }
    }

    @Test(arguments: [300, 307, 308])
    func logoutAllRefusesRedirectsDroppingOrChangingQuery(status: Int) async throws {
        for query in ["", "?allDevices=0", "?allDevices=1&allDevices=0", "?other=1"] {
            let server = StubServer { request in
                guard request.url?.path() == "/abs/logout" else { return .json(#"{"redirect_url":null}"#) }
                var redirect = StubResponse.redirect(
                    to: "https://\(request.url?.host() ?? "")/abs/v2/logout\(query)", status: status)
                // Even a decodable body on the 3xx must not be reported as success.
                redirect.body = Data(#"{"redirect_url":null}"#.utf8)
                return redirect
            }
            await #expect(throws: APIError.redirectRefused(status: status)) {
                try await client(server).send(AuthEndpoints.logoutAllDevices(refreshToken: "refresh-1"))
            }
            #expect(server.requests.count == 1)
            #expect(server.requests(path: "/abs/v2/logout").isEmpty)
        }
    }

    @Test(arguments: ["allDevices=%31", "all%44evices=1", "%61llDevices=1"])
    func logoutAllRefusesEquivalentReencodedQueries(query: String) async throws {
        let url = try #require(URL(string: "https://example.com/logout?\(query)"))
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        #expect(components.percentEncodedQuery == query)
        #expect(components.queryItems == [URLQueryItem(name: "allDevices", value: "1")])

        for status in [307, 308] {
            let server = StubServer { request in
                request.url?.path() == "/abs/logout"
                    ? .redirect(to: "https://\(request.url?.host() ?? "")/abs/v2/logout?\(query)", status: status)
                    : .json(#"{"redirect_url":null}"#)
            }
            await #expect(throws: APIError.redirectRefused(status: status)) {
                try await client(server).send(AuthEndpoints.logoutAllDevices(refreshToken: "refresh-1"))
            }
            #expect(server.requests.count == 1)
            #expect(server.requests(path: "/abs/v2/logout").isEmpty)
        }
    }

    @Test(arguments: [307, 308])
    func logoutAllFollowsSameOriginRedirectWithOriginalQuery(status: Int) async throws {
        let server = StubServer { request in
            request.url?.path() == "/abs/logout"
                ? .redirect(to: "https://\(request.url?.host() ?? "")/abs/v2/logout?allDevices=1", status: status)
                : .json(#"{"redirect_url":null}"#)
        }
        let api = try client(server)
        let jar = try #require(api.cookieStorage)
        for (name, value) in [("lb", "1"), ("refresh_token", "wrong")] {
            jar.setCookie(
                try #require(
                    HTTPCookie(properties: [.name: name, .value: value, .domain: server.host, .path: "/"])))
        }

        #expect(try await api.send(AuthEndpoints.logoutAllDevices(refreshToken: "refresh-1")) == LogoutResponse())
        let followed = try #require(server.requests(path: "/abs/v2/logout").first)
        #expect(followed.httpMethod == "POST" && followed.url?.query() == "allDevices=1")
        #expect(followed.value(forHTTPHeaderField: "x-refresh-token") == "refresh-1")
        #expect(followed.value(forHTTPHeaderField: "Cookie") == "lb=1")
    }

    @Test(arguments: [301, 302, 303])
    func logoutAllRefusesMethodChangingRedirectsEvenWithQuery(status: Int) async throws {
        let server = StubServer { request in
            .redirect(to: "https://\(request.url?.host() ?? "")/abs/v2/logout?allDevices=1", status: status)
        }
        await #expect(throws: APIError.redirectRefused(status: status)) {
            try await client(server).send(AuthEndpoints.logoutAllDevices(refreshToken: "refresh-1"))
        }
        #expect(server.requests.count == 1)
    }

    @Test func logoutAllRefusesCrossOriginRedirectEvenWithQuery() async throws {
        let other = StubServer { _ in .json(#"{"redirect_url":null}"#) }
        let server = StubServer { _ in
            .redirect(to: "https://\(other.host)/logout?allDevices=1", status: 307)
        }
        await #expect(throws: APIError.redirectRefused(status: 307)) {
            try await client(server).send(AuthEndpoints.logoutAllDevices(refreshToken: "refresh-1"))
        }
        #expect(server.requests.count == 1 && other.requests.isEmpty)
    }

    @Test func logoutAllChecksEveryRedirectHop() async throws {
        let server = StubServer { request in
            switch request.url?.path() {
            case "/abs/logout":
                .redirect(to: "https://\(request.url?.host() ?? "")/abs/v2/logout?allDevices=1", status: 307)
            case "/abs/v2/logout":
                .redirect(to: "https://\(request.url?.host() ?? "")/abs/v3/logout", status: 308)
            default:
                .json(#"{"redirect_url":null}"#)
            }
        }
        await #expect(throws: APIError.redirectRefused(status: 308)) {
            try await client(server).send(AuthEndpoints.logoutAllDevices(refreshToken: "refresh-1"))
        }
        #expect(server.requests.count == 2)
        #expect(server.requests(path: "/abs/v3/logout").isEmpty)
    }
}
