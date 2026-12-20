import Foundation

/// A fixed category of the body a server answered a rejected `POST /auth/refresh` with, for the
/// log only (#907). It tells an Audiobookshelf rejection apart from one a proxy or another
/// service produced. It never decides anything: every 401 still ends the session as before.
///
/// Only the case name is ever logged. The body, the matched text and anything else about the
/// response are not.
enum RefreshRejection: String, Equatable, Sendable {
    /// No body.
    case empty
    /// Longer than ``maximumBodyLength``; not decoded.
    case oversized
    /// Not a JSON object: HTML, text, an array, a number or malformed JSON.
    case nonJSON
    /// A JSON object without one of the two recognised `error` strings: another Audiobookshelf
    /// answer, a missing or non-string `error`, or another service's JSON.
    case otherJSON
    /// `{"error": "Refresh token expired"}`.
    case expired
    /// `{"error": "Invalid refresh token"}`.
    case invalid

    /// A refresh rejection from Audiobookshelf is a short object; anything longer isn't decoded.
    static let maximumBodyLength = 1024

    /// The strings v2.39.0 answers with: `server/auth/TokenManager.js` (`handleRefreshToken`:
    /// 'Invalid token type' L358, 'Invalid refresh token' L371, L384, L447, L452, 'Refresh token
    /// expired' L394, L442, 'User not found or inactive' L403) and `server/Auth.js` L343-353
    /// ('No refresh token provided'; every error is sent as HTTP 401). Only the two that say a
    /// token is dead are told apart; the others are `.otherJSON`.
    private static let expiredMessage = "Refresh token expired"
    private static let invalidMessage = "Invalid refresh token"

    init(body: Data) {
        if body.isEmpty {
            self = .empty
        } else if body.count > Self.maximumBodyLength {
            self = .oversized
        } else if let decoded = try? JSONDecoder().decode(Body.self, from: body) {
            if decoded.error == Self.expiredMessage {
                self = .expired
            } else if decoded.error == Self.invalidMessage {
                self = .invalid
            } else {
                self = .otherJSON
            }
        } else {
            self = .nonJSON
        }
    }

    /// Succeeds only for a JSON object. A missing, `null`, numeric or other non-string `error` is
    /// `nil`, never a failure, so an unknown type of value is still a JSON answer.
    private struct Body: Decodable {
        let error: String?

        private enum CodingKeys: String, CodingKey {
            case error
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            error = try? container.decode(String.self, forKey: .error)
        }
    }
}
