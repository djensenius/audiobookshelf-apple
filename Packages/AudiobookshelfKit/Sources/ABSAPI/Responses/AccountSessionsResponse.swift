/// A page of the user's unexpired authentication sessions.
public struct AccountSessionsResponse: Decodable, Sendable, Equatable {
    public let total: Int
    public let numPages: Int
    public let page: Int
    public let itemsPerPage: Int
    public let sessions: [AccountSession]
}

public struct AccountSession: Decodable, Sendable, Equatable {
    public let id: String
    public let ipAddress: String?
    public let userAgent: String?
    public let deviceInfo: DeviceInfo?
    /// Milliseconds since the Unix epoch.
    public let createdAt: Int64?
    /// Milliseconds since the Unix epoch.
    public let updatedAt: Int64?
    public let current: Bool

    public struct DeviceInfo: Decodable, Sendable, Equatable {
        public let browserName: String?
        public let browserVersion: String?
        public let osName: String?
        public let osVersion: String?
        public let deviceType: String?
        public let model: String?
        public let vendor: String?
    }
}
