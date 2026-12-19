import Foundation
import Testing

@testable import ABSAPI

/// The category logged for a rejected `POST /auth/refresh` (#907), and that it never changes what
/// the client does with the rejection.
@Suite(.timeLimit(.minutes(1))) struct RefreshRejectionTests {
    struct Body: Sendable, CustomTestStringConvertible {
        let name: String
        let data: Data
        let expected: RefreshRejection

        init(_ name: String, _ text: String, _ expected: RefreshRejection) {
            self.init(name, Data(text.utf8), expected)
        }

        init(_ name: String, _ data: Data, _ expected: RefreshRejection) {
            self.name = name
            self.data = data
            self.expected = expected
        }

        var testDescription: String { name }
    }

    /// A valid JSON object of exactly `count` bytes: the message, then JSON whitespace.
    private static func padded(_ message: String, to count: Int) -> Data {
        let object = Data(#"{"error":"\#(message)"}"#.utf8)
        return object + Data(repeating: UInt8(ascii: " "), count: count - object.count)
    }

    /// Every string the v2.39.0 refresh route sends (`server/Auth.js` L343-353 and
    /// `server/auth/TokenManager.js` L358-452), then what isn't one of them.
    static let bodies: [Body] = [
        Body("expired", #"{"error":"Refresh token expired"}"#, .expired),
        Body("invalid", #"{"error":"Invalid refresh token"}"#, .invalid),
        Body("invalid with other keys", #"{"ok":false,"error":"Invalid refresh token","n":1}"#, .invalid),
        Body("invalid token type", #"{"error":"Invalid token type"}"#, .otherJSON),
        Body("no refresh token", #"{"error":"No refresh token provided"}"#, .otherJSON),
        Body("user inactive", #"{"error":"User not found or inactive"}"#, .otherJSON),
        Body("unknown message", #"{"error":"Something else"}"#, .otherJSON),
        Body("different case", #"{"error":"invalid refresh token"}"#, .otherJSON),
        Body("message key", #"{"message":"Invalid refresh token"}"#, .otherJSON),
        Body("empty object", "{}", .otherJSON),
        Body("null error", #"{"error":null}"#, .otherJSON),
        Body("integer error", #"{"error":401}"#, .otherJSON),
        Body("fractional error", #"{"error":-1.5}"#, .otherJSON),
        Body("boolean error", #"{"error":true}"#, .otherJSON),
        Body("object error", #"{"error":{"message":"Invalid refresh token"}}"#, .otherJSON),
        Body("array error", #"{"error":["Invalid refresh token"]}"#, .otherJSON),
        Body("empty", Data(), .empty),
        Body("html", "<html><body>401 Authorization Required</body></html>", .nonJSON),
        Body("plain text", "Unauthorized", .nonJSON),
        Body("the old text body", "Invalid refresh token", .nonJSON),
        Body("array", #"["Invalid refresh token"]"#, .nonJSON),
        Body("string", #""Invalid refresh token""#, .nonJSON),
        Body("number", "401", .nonJSON),
        Body("null", "null", .nonJSON),
        Body("truncated", #"{"error":"Invalid refresh"#, .nonJSON),
        Body("binary", Data([0xFF, 0xFE, 0x00, 0x01]), .nonJSON),
        Body("longest decoded", padded("Refresh token expired", to: 1024), .expired),
        Body("one byte too long", padded("Refresh token expired", to: 1025), .oversized),
        Body("hostile payload", Data(repeating: UInt8(ascii: "["), count: 100_000), .oversized),
    ]

    @Test(arguments: RefreshRejectionTests.bodies)
    func classifiesTheBody(_ body: Body) {
        let category = RefreshRejection(body: body.data)
        #expect(category == body.expected)
    }

    /// Only the case name is logged, so it can't carry the response.
    @Test func categoriesAreFixedCaseNames() {
        let names = [
            RefreshRejection.empty, .oversized, .nonJSON, .otherJSON, .expired, .invalid,
        ].map(\.rawValue)
        #expect(names == ["empty", "oversized", "nonJSON", "otherJSON", "expired", "invalid"])
    }

    /// Answers 401 to the access token and `refresh` to `/auth/refresh`.
    private func makeServer(refresh: StubResponse) -> StubServer {
        StubServer { request in
            request.url?.path() == "/abs/auth/refresh" ? refresh : .text("Unauthorized", status: 401)
        }
    }

    private func makeClient(_ server: StubServer, tokens: InMemoryTokenProvider) throws -> APIClient {
        APIClient(
            configuration: try APIClientConfiguration(baseURL: server.baseURL),
            tokenProvider: tokens, sessionConfiguration: server.sessionConfiguration())
    }

    /// Whatever the category, a 401 from the refresh endpoint ends the session as it always did.
    @Test(arguments: RefreshRejectionTests.bodies)
    func everyCategoryOf401StillExpiresTheSession(_ body: Body) async throws {
        let server = makeServer(refresh: StubResponse(status: 401, body: body.data))
        let tokens = InMemoryTokenProvider()
        let client = try makeClient(server, tokens: tokens)

        await #expect(throws: APIError.sessionExpired) { try await client.send(Endpoint<Data>(.get, "/api/me")) }

        let expired = tokens.expiredCount
        let remaining = tokens.current
        #expect(expired == 1)
        #expect(remaining == nil)
        #expect(server.requests(path: "/abs/auth/refresh").count == 1)
    }

    /// An Audiobookshelf-shaped body on an answer that isn't a 401 doesn't end the session either.
    @Test(arguments: [403, 408, 429, 500, 503])
    func aRecognisedBodyWithAnotherStatusKeepsTheSession(status: Int) async throws {
        let server = makeServer(refresh: .json(#"{"error":"Invalid refresh token"}"#, status: status))
        let tokens = InMemoryTokenProvider()
        let client = try makeClient(server, tokens: tokens)

        await #expect(throws: APIError.self) { try await client.send(Endpoint<Data>(.get, "/api/me")) }

        let expired = tokens.expiredCount
        let remaining = tokens.current?.refreshToken
        #expect(expired == 0)
        #expect(remaining == "refresh-1")
    }

    @Test func aRefreshThatNeverReachesTheServerKeepsTheSession() async throws {
        let server = makeServer(refresh: .failure(.notConnectedToInternet))
        let tokens = InMemoryTokenProvider()
        let client = try makeClient(server, tokens: tokens)

        await #expect(throws: APIError.network(.notConnectedToInternet)) {
            try await client.send(Endpoint<Data>(.get, "/api/me"))
        }

        let expired = tokens.expiredCount
        let remaining = tokens.current?.refreshToken
        #expect(expired == 0)
        #expect(remaining == "refresh-1")
    }
}
