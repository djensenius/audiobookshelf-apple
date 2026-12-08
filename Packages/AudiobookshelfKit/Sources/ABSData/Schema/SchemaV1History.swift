import Foundation
import SwiftData

// `SchemaV1` changed in place on main while it was the only schema: a plan without stages let
// SwiftData infer each additive change. Once the plan has a stage, SwiftData only opens a store
// whose model matches a schema in the plan (otherwise Core Data 134504, unknown model version),
// so every shape `SchemaV1` ever had on main is listed here, frozen, and chained to `SchemaV1`
// by lightweight stages. Each store still records version 1.0.0; SwiftData matches the stored
// entity hashes, so these schemas use otherwise unused 0.x versions.
//
// The shapes, by the main merge that introduced them (entity hashes in `HistoricalSchemaTests`):
// - ``SchemaV1Initial`` (#137): the first store.
// - ``SchemaV1UploadFailures`` (#146): `PendingLocalSession.lastUploadFailureAt`,
//   `missingUploadResults`.
// - ``SchemaV1SignedOut`` (#203): `ServerConnectionRecord.signedOutAt`.
// - ``SchemaV1SessionCloses`` (#459): the `PendingSessionClose` entity.
// - ``SchemaV1ErrorCodes`` (#500): `DownloadPart.lastErrorCode`.
// - ``SchemaV1CloseLookups`` (#472): `PendingSessionClose.ackedTotal`, `inFlightTotal`,
//   `failedLookups`.
// - `SchemaV1` (#573): `LocalLibraryItem.libraryId` and `DownloadRecord.libraryId`.
// Unchanged entities reuse `SchemaV1`'s models. The models here only describe old stores: their
// placeholder initializers exist for `@Model` and test seeding, and nothing outside `ABSData/Schema/`
// uses them. Never edit them.

enum SchemaV1Initial: VersionedSchema {
    static var versionIdentifier: Schema.Version { Schema.Version(0, 1, 0) }
    static var models: [any PersistentModel.Type] {
        [
            SchemaV1History.ServerConnectionRecord.self, SchemaV1History.LocalLibraryItem.self,
            SchemaV1History.LocalFile.self, SchemaV1.LocalMediaProgress.self, SchemaV1History.DownloadRecord.self,
            SchemaV1History.DownloadPart.self, SchemaV1History.PendingLocalSession.self,
            SchemaV1.PlaybackHistoryEvent.self,
        ]
    }
}

enum SchemaV1UploadFailures: VersionedSchema {
    static var versionIdentifier: Schema.Version { Schema.Version(0, 2, 0) }
    static var models: [any PersistentModel.Type] {
        [
            SchemaV1History.ServerConnectionRecord.self, SchemaV1History.LocalLibraryItem.self,
            SchemaV1History.LocalFile.self, SchemaV1.LocalMediaProgress.self, SchemaV1History.DownloadRecord.self,
            SchemaV1History.DownloadPart.self, SchemaV1.PendingLocalSession.self, SchemaV1.PlaybackHistoryEvent.self,
        ]
    }
}

enum SchemaV1SignedOut: VersionedSchema {
    static var versionIdentifier: Schema.Version { Schema.Version(0, 3, 0) }
    static var models: [any PersistentModel.Type] {
        [
            SchemaV1.ServerConnectionRecord.self, SchemaV1History.LocalLibraryItem.self,
            SchemaV1History.LocalFile.self, SchemaV1.LocalMediaProgress.self, SchemaV1History.DownloadRecord.self,
            SchemaV1History.DownloadPart.self, SchemaV1.PendingLocalSession.self, SchemaV1.PlaybackHistoryEvent.self,
        ]
    }
}

enum SchemaV1SessionCloses: VersionedSchema {
    static var versionIdentifier: Schema.Version { Schema.Version(0, 4, 0) }
    static var models: [any PersistentModel.Type] {
        SchemaV1SignedOut.models + [SchemaV1History.PendingSessionClose.self]
    }
}

enum SchemaV1ErrorCodes: VersionedSchema {
    static var versionIdentifier: Schema.Version { Schema.Version(0, 5, 0) }
    static var models: [any PersistentModel.Type] {
        [
            SchemaV1.ServerConnectionRecord.self, SchemaV1History.LocalLibraryItem.self,
            SchemaV1History.LocalFile.self, SchemaV1.LocalMediaProgress.self,
            SchemaV1ErrorCodesModels.DownloadRecord.self, SchemaV1ErrorCodesModels.DownloadPart.self,
            SchemaV1.PendingLocalSession.self, SchemaV1.PlaybackHistoryEvent.self,
            SchemaV1History.PendingSessionClose.self,
        ]
    }
}

enum SchemaV1CloseLookups: VersionedSchema {
    static var versionIdentifier: Schema.Version { Schema.Version(0, 6, 0) }
    static var models: [any PersistentModel.Type] {
        [
            SchemaV1.ServerConnectionRecord.self, SchemaV1History.LocalLibraryItem.self,
            SchemaV1History.LocalFile.self, SchemaV1.LocalMediaProgress.self,
            SchemaV1ErrorCodesModels.DownloadRecord.self, SchemaV1ErrorCodesModels.DownloadPart.self,
            SchemaV1.PendingLocalSession.self, SchemaV1.PlaybackHistoryEvent.self, SchemaV1.PendingSessionClose.self,
        ]
    }
}

/// The historical schemas, oldest first, each followed in ``ABSMigrationPlan`` by a lightweight
/// stage to the next (the last to `SchemaV1`).
enum SchemaV1History {
    static let schemas: [any VersionedSchema.Type] = [
        SchemaV1Initial.self, SchemaV1UploadFailures.self, SchemaV1SignedOut.self, SchemaV1SessionCloses.self,
        SchemaV1ErrorCodes.self, SchemaV1CloseLookups.self,
    ]

    /// Before `signedOutAt`.
    @Model final class ServerConnectionRecord {
        #Unique<ServerConnectionRecord>([\.id], [\.address, \.userId])
        #Index<ServerConnectionRecord>([\.lastUsedAt])

        var id: UUID
        var address: String
        var userId: String
        var username: String
        var authMethod: String
        var serverVersion: String?
        var createdAt: Date
        var lastUsedAt: Date?
        var isDisconnected: Bool
        var disconnectedAt: Date?

        init() {
            id = UUID()
            address = ""
            userId = ""
            username = ""
            authMethod = ""
            serverVersion = nil
            createdAt = .distantPast
            lastUsedAt = nil
            isDisconnected = false
            disconnectedAt = nil
        }
    }

    /// Before `libraryId`.
    @Model final class LocalLibraryItem {
        #Unique<LocalLibraryItem>([\.id], [\.serverConnectionID, \.libraryItemId])
        #Index<LocalLibraryItem>([\.libraryItemId], [\.serverConnectionID])

        var id: UUID
        var serverConnectionID: UUID
        var serverAddress: String
        var serverUserId: String
        var libraryItemId: String
        var mediaType: String
        var title: String
        var authorName: String?
        var relativeDirectory: String
        var coverRelativePath: String?
        var coverUpdatedAt: Date?
        var addedAt: Date
        var updatedAt: Date
        @Attribute(.codable) var media: LocalMediaSnapshot
        @Relationship(deleteRule: .cascade, inverse: \LocalFile.item) var files: [LocalFile]

        init() {
            id = UUID()
            serverConnectionID = UUID()
            serverAddress = ""
            serverUserId = ""
            libraryItemId = ""
            mediaType = ""
            title = ""
            authorName = nil
            relativeDirectory = ""
            coverRelativePath = nil
            coverUpdatedAt = nil
            addedAt = .distantPast
            updatedAt = .distantPast
            media = LocalMediaSnapshot(metadata: .init(title: ""))
            files = []
        }
    }

    /// Unchanged, but related to the item before `libraryId`.
    @Model final class LocalFile {
        #Unique<LocalFile>([\.id])

        var id: UUID
        var item: LocalLibraryItem?
        var kind: String
        var relativePath: String
        var filename: String
        var mimeType: String
        var size: Int64
        var serverIno: String?
        var trackIndex: Int?
        var episodeId: String?

        init() {
            id = UUID()
            item = nil
            kind = ""
            relativePath = ""
            filename = ""
            mimeType = ""
            size = 0
            serverIno = nil
            trackIndex = nil
            episodeId = nil
        }
    }

    /// Before `libraryId`.
    @Model final class DownloadRecord {
        #Unique<DownloadRecord>([\.id], [\.key])
        #Index<DownloadRecord>([\.state])

        var id: UUID
        var key: String
        var serverConnectionID: UUID
        var libraryItemId: String
        var episodeId: String?
        var mediaType: String
        var title: String
        var state: String
        var relativeDirectory: String
        var createdAt: Date
        var updatedAt: Date
        @Attribute(.codable) var media: LocalMediaSnapshot
        @Relationship(deleteRule: .cascade, inverse: \DownloadPart.record) var parts: [DownloadPart]

        init() {
            id = UUID()
            key = ""
            serverConnectionID = UUID()
            libraryItemId = ""
            episodeId = nil
            mediaType = ""
            title = ""
            state = ""
            relativeDirectory = ""
            createdAt = .distantPast
            updatedAt = .distantPast
            media = LocalMediaSnapshot(metadata: .init(title: ""))
            parts = []
        }
    }

    /// Before `lastErrorCode`.
    @Model final class DownloadPart {
        #Unique<DownloadPart>([\.id])
        #Index<DownloadPart>([\.taskIdentifier], [\.state])

        var id: UUID
        var record: DownloadRecord?
        var kind: String
        var serverPath: String
        var filename: String
        var mimeType: String
        var serverIno: String?
        var trackIndex: Int?
        var episodeId: String?
        var expectedBytes: Int64
        var bytesWritten: Int64
        var destinationRelativePath: String
        var state: String
        var taskIdentifier: Int?
        var hasResumeData: Bool
        var retryCount: Int
        var lastError: String?

        init() {
            id = UUID()
            record = nil
            kind = ""
            serverPath = ""
            filename = ""
            mimeType = ""
            serverIno = nil
            trackIndex = nil
            episodeId = nil
            expectedBytes = 0
            bytesWritten = 0
            destinationRelativePath = ""
            state = ""
            taskIdentifier = nil
            hasResumeData = false
            retryCount = 0
            lastError = nil
        }
    }

    /// Before `lastUploadFailureAt` and `missingUploadResults`.
    @Model final class PendingLocalSession {
        #Unique<PendingLocalSession>([\.id])
        #Index<PendingLocalSession>([\.serverConnectionID, \.isActive])

        var id: String
        var serverConnectionID: UUID
        var userId: String
        var libraryItemId: String
        var episodeId: String?
        var mediaType: String
        var displayTitle: String
        var displayAuthor: String?
        var duration: Double
        var playMethod: Int
        var startTime: Double
        var startedAt: Date
        var updatedAt: Date
        var timeListening: Double
        var currentTime: Double
        var isActive: Bool
        var uploadAttempts: Int
        var lastUploadError: String?

        init() {
            id = ""
            serverConnectionID = UUID()
            userId = ""
            libraryItemId = ""
            episodeId = nil
            mediaType = ""
            displayTitle = ""
            displayAuthor = nil
            duration = 0
            playMethod = 0
            startTime = 0
            startedAt = .distantPast
            updatedAt = .distantPast
            timeListening = 0
            currentTime = 0
            isActive = false
            uploadAttempts = 0
            lastUploadError = nil
        }
    }

    /// Before `ackedTotal`, `inFlightTotal` and `failedLookups`.
    @Model final class PendingSessionClose {
        #Unique<PendingSessionClose>([\.serverConnectionID, \.sessionID])
        #Index<PendingSessionClose>([\.serverConnectionID, \.capturedAt])

        var serverConnectionID: UUID
        var sessionID: String
        var libraryItemId: String
        var episodeId: String?
        var currentTime: Double
        var timeListened: Double
        var duration: Double
        var positionEditedAt: Date?
        var capturedAt: Date
        var lastAttemptAt: Date?
        var attempts: Int

        init() {
            serverConnectionID = UUID()
            sessionID = ""
            libraryItemId = ""
            episodeId = nil
            currentTime = 0
            timeListened = 0
            duration = 0
            positionEditedAt = nil
            capturedAt = .distantPast
            lastAttemptAt = nil
            attempts = 0
        }
    }
}

/// The download models from `lastErrorCode` until `libraryId`.
enum SchemaV1ErrorCodesModels {
    /// Before `libraryId`.
    @Model final class DownloadRecord {
        #Unique<DownloadRecord>([\.id], [\.key])
        #Index<DownloadRecord>([\.state])

        var id: UUID
        var key: String
        var serverConnectionID: UUID
        var libraryItemId: String
        var episodeId: String?
        var mediaType: String
        var title: String
        var state: String
        var relativeDirectory: String
        var createdAt: Date
        var updatedAt: Date
        @Attribute(.codable) var media: LocalMediaSnapshot
        @Relationship(deleteRule: .cascade, inverse: \DownloadPart.record) var parts: [DownloadPart]

        init() {
            id = UUID()
            key = ""
            serverConnectionID = UUID()
            libraryItemId = ""
            episodeId = nil
            mediaType = ""
            title = ""
            state = ""
            relativeDirectory = ""
            createdAt = .distantPast
            updatedAt = .distantPast
            media = LocalMediaSnapshot(metadata: .init(title: ""))
            parts = []
        }
    }

    /// With `lastErrorCode`.
    @Model final class DownloadPart {
        #Unique<DownloadPart>([\.id])
        #Index<DownloadPart>([\.taskIdentifier], [\.state])

        var id: UUID
        var record: DownloadRecord?
        var kind: String
        var serverPath: String
        var filename: String
        var mimeType: String
        var serverIno: String?
        var trackIndex: Int?
        var episodeId: String?
        var expectedBytes: Int64
        var bytesWritten: Int64
        var destinationRelativePath: String
        var state: String
        var taskIdentifier: Int?
        var hasResumeData: Bool
        var retryCount: Int
        var lastError: String?
        var lastErrorCode: String?

        init() {
            id = UUID()
            record = nil
            kind = ""
            serverPath = ""
            filename = ""
            mimeType = ""
            serverIno = nil
            trackIndex = nil
            episodeId = nil
            expectedBytes = 0
            bytesWritten = 0
            destinationRelativePath = ""
            state = ""
            taskIdentifier = nil
            hasResumeData = false
            retryCount = 0
            lastError = nil
            lastErrorCode = nil
        }
    }
}
