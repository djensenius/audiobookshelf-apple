import ABSCore
import CoreData
import Foundation
import SwiftData
import Testing

@testable import ABSData

/// The entity hashes of the store each shape of `SchemaV1` on main wrote, read from stores the
/// shipped source of that merge created (a scratch build of its `ABSData/Schema/`).
private enum ShippedHashes {
    static let early: [String: String] = [
        "DownloadPart": "k3rHHIBeI/Y3wUzEalEXRqqxQOGPNOTJOtfOjBYPOSs=",
        "DownloadRecord": "+ggzNPIDbq79vcHDM8BmqGVcPce5VaQm6WuHIr8iKvI=",
        "LocalFile": "P4dj/KWDUL7rxVSrfE5vbDXwfanG/bT8VEE8fn/4Vuc=",
        "LocalLibraryItem": "ygO0cYp/ZJAOwiQNJIST7FX8e/XpvAXHwHLgmEQtM6U=",
        "LocalMediaProgress": "P4+t/ejfwk8+r9momVVHXO/4gUhdLWituBGzXyPTt/c=",
        "PendingLocalSession": "dZJiI7K2zKS5nOlhtkoiNcDFcBhMg4QxwgwBB2i9yOE=",
        "PlaybackHistoryEvent": "VfNNcn1lDzDdOO2iTw+4y17YIxxeA58KzIALFwMKy6w=",
        "ServerConnectionRecord": "gPMDvGhf/YuikkbunIRYEBQf67bLFpUQ/yxFMsC+EmU=",
    ]
    /// #146.
    static let uploadFailures = early.merging(["PendingLocalSession": "UmWp6O/3vXy8K27yPWJ4C9vx7viIy21fnbuonh4Kcf8="]) {
        $1
    }
    /// #203.
    static let signedOut = uploadFailures.merging([
        "ServerConnectionRecord": "J0bNVSS3R1cU0qPN9Eecoq0cKIlGycfW2rxy2sluxfY="
    ]) { $1 }
    /// #459.
    static let sessionCloses = signedOut.merging(["PendingSessionClose": "o4GikKUpOcDvQ/s2vcCz6QnYiPzVF1psoO9W220yFYI="]
    ) {
        $1
    }
    /// #500.
    static let errorCodes = sessionCloses.merging(["DownloadPart": "Tfrk2ztgeIT8wrjpCTUCyx1O17Ye2en2XkcaoFoHAlA="]) {
        $1
    }
    /// #472.
    static let closeLookups = errorCodes.merging(["PendingSessionClose": "MseR/849AboKVvjvAIpUcfiBgSPo2YjLVhsNHX/rojs="]
    ) {
        $1
    }
    /// #573, `SchemaV1` today.
    static let libraryIDs = closeLookups.merging([
        "DownloadRecord": "vVI4U6Sv2CJOV32SDVYb9yKQRjyrzxBPJE5Xuk+6RIE=",
        "LocalLibraryItem": "+xTkQVZumbq3s/5OOzXDsrPVouT6YA1jiehgRXH0+wo=",
    ]) { $1 }

    /// `SchemaV2`, frozen (ADR 0003): a change to it needs a new version, not an edit.
    static let v2 = libraryIDs.merging([
        "DownloadPart": "tgVq1e+fPmzMJdpbPr3AsS0dJn0+3KwGWuc7zJRRCCA=",
        "DownloadRecord": "Gw+MkmKiyTi7HoRcsTRYw9I1jAeLU4k4OEdx2cSi7Rk=",
    ]) { $1 }

    /// Each planned schema, the schema its build shipped (version 1.0.0), and its hashes.
    static let cases:
        [(planned: any VersionedSchema.Type, shipped: any VersionedSchema.Type, hashes: [String: String])] =
            [
                (SchemaV1Initial.self, ShippedSchemas.Initial.self, early),
                (SchemaV1UploadFailures.self, ShippedSchemas.UploadFailures.self, uploadFailures),
                (SchemaV1SignedOut.self, ShippedSchemas.SignedOut.self, signedOut),
                (SchemaV1SessionCloses.self, ShippedSchemas.SessionCloses.self, sessionCloses),
                (SchemaV1ErrorCodes.self, ShippedSchemas.ErrorCodes.self, errorCodes),
                (SchemaV1CloseLookups.self, ShippedSchemas.CloseLookups.self, closeLookups),
                (SchemaV1.self, SchemaV1.self, libraryIDs),
            ]
}

/// Every build that shipped a shape of `SchemaV1` called it version 1.0.0, so its stores record
/// that identifier. These test-only schemas write each historical shape with it, as those builds
/// did; the plan's 0.x versions must still open them.
private enum ShippedSchemas {
    static let version = Schema.Version(1, 0, 0)

    enum Initial: VersionedSchema {
        static var versionIdentifier: Schema.Version { version }
        static var models: [any PersistentModel.Type] { SchemaV1Initial.models }
    }
    enum UploadFailures: VersionedSchema {
        static var versionIdentifier: Schema.Version { version }
        static var models: [any PersistentModel.Type] { SchemaV1UploadFailures.models }
    }
    enum SignedOut: VersionedSchema {
        static var versionIdentifier: Schema.Version { version }
        static var models: [any PersistentModel.Type] { SchemaV1SignedOut.models }
    }
    enum SessionCloses: VersionedSchema {
        static var versionIdentifier: Schema.Version { version }
        static var models: [any PersistentModel.Type] { SchemaV1SessionCloses.models }
    }
    enum ErrorCodes: VersionedSchema {
        static var versionIdentifier: Schema.Version { version }
        static var models: [any PersistentModel.Type] { SchemaV1ErrorCodes.models }
    }
    enum CloseLookups: VersionedSchema {
        static var versionIdentifier: Schema.Version { version }
        static var models: [any PersistentModel.Type] { SchemaV1CloseLookups.models }
    }
}

/// The production plan with its V1 → V2 stage failing, as a process ending inside it would.
private enum InterruptedV2Plan: SchemaMigrationPlan {
    struct Interrupted: Error {}

    static var schemas: [any VersionedSchema.Type] { ABSMigrationPlan.schemas }
    static var stages: [MigrationStage] {
        ABSMigrationPlan.stages.dropLast() + [
            .custom(
                fromVersion: SchemaV1.self, toVersion: SchemaV2.self, willMigrate: { _ in throw Interrupted() },
                didMigrate: nil)
        ]
    }
}

// Seeding only: the historical models have only placeholder initializers.
extension SchemaV1History.ServerConnectionRecord {
    fileprivate convenience init(id: UUID) {
        self.init()
        self.id = id
        address = "https://abs.example.com"
        userId = "usr_1"
        username = "reader"
        authMethod = ServerAuthMethod.local.rawValue
        createdAt = Fixtures.date
        isDisconnected = false
    }
}

extension SchemaV1History.LocalLibraryItem {
    fileprivate convenience init(libraryItemId: String) {
        self.init()
        id = UUID()
        serverConnectionID = Fixtures.connectionID
        serverAddress = "https://abs.example.com"
        serverUserId = "usr_1"
        self.libraryItemId = libraryItemId
        mediaType = MediaType.book.rawValue
        title = "The Book"
        relativeDirectory = libraryItemId
        addedAt = Fixtures.date
        updatedAt = Fixtures.date
        media = Fixtures.bookSnapshot
        files = []
    }
}

extension SchemaV1History.LocalFile {
    fileprivate convenience init(relativePath: String) {
        self.init()
        id = UUID()
        kind = LocalFileKind.audio.rawValue
        self.relativePath = relativePath
        filename = (relativePath as NSString).lastPathComponent
        mimeType = "audio/mpeg"
        size = 100
        trackIndex = 1
    }
}

extension SchemaV1History.DownloadRecord {
    fileprivate convenience init(key: MediaKey, state: DownloadState) {
        self.init()
        id = UUID()
        self.key = key.rawValue
        serverConnectionID = key.serverConnectionID
        libraryItemId = key.libraryItemId
        mediaType = MediaType.book.rawValue
        title = "Downloading"
        self.state = state.rawValue
        relativeDirectory = key.libraryItemId
        createdAt = Fixtures.date
        updatedAt = Fixtures.date
        media = Fixtures.bookSnapshot
        parts = []
    }
}

extension SchemaV1History.DownloadPart {
    fileprivate convenience init(destinationRelativePath: String) {
        self.init()
        id = UUID()
        kind = DownloadPartKind.audio.rawValue
        serverPath = "/api/items/li_2/file/1/download"
        filename = (destinationRelativePath as NSString).lastPathComponent
        mimeType = "audio/mpeg"
        trackIndex = 1
        expectedBytes = 100
        bytesWritten = 40
        self.destinationRelativePath = destinationRelativePath
        state = DownloadPartState.running.rawValue
        hasResumeData = false
        retryCount = 0
    }
}

extension SchemaV1History.PendingLocalSession {
    fileprivate convenience init(id: String) {
        self.init()
        self.id = id
        serverConnectionID = Fixtures.connectionID
        userId = "usr_1"
        libraryItemId = "li_1"
        mediaType = MediaType.book.rawValue
        displayTitle = "The Book"
        duration = 100
        playMethod = 3
        startTime = 0
        startedAt = Fixtures.date
        updatedAt = Fixtures.date
        timeListening = 5
        currentTime = 5
        isActive = false
        uploadAttempts = 0
    }
}

/// Every store `SchemaV1` wrote on main opens through ``ABSMigrationPlan`` (#835), which
/// otherwise fails with Core Data 134504 once the plan has a stage.
@Suite struct HistoricalSchemaTests {
    /// Writes a store with the schema a build shipped (`ShippedHashes.cases[index].shipped`).
    private func makeStore(_ index: Int, at url: URL, _ seed: (ModelContext) -> Void) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let schema = Schema(versionedSchema: ShippedHashes.cases[index].shipped)
        // As each build wrote it: a plan with no stages never changed a matching store.
        let container = try ModelContainer(
            for: schema, configurations: [ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none)])
        let context = ModelContext(container)
        seed(context)
        try context.save()
    }

    private func brokenDirectoryExists(_ directory: URL) -> Bool {
        FileManager.default.fileExists(atPath: directory.appending(path: "Broken").path(percentEncoded: false))
    }

    @Test(arguments: 0..<ShippedHashes.cases.count)
    func eachHistoricalSchemaMatchesTheStoreItsBuildWrote(index: Int) throws {
        let expected = ShippedHashes.cases[index].hashes
        let directory = Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "Audiobookshelf.store")
        try makeStore(index, at: url) { _ in }
        let metadata = try NSPersistentStoreCoordinator.metadataForPersistentStore(
            ofType: NSSQLiteStoreType, at: url, options: [NSReadOnlyPersistentStoreOption: true])
        let hashes = try #require(metadata[NSStoreModelVersionHashesKey] as? [String: Data])
        #expect(hashes.mapValues { $0.base64EncodedString() } == expected)
        #expect((metadata[NSStoreModelVersionIdentifiersKey] as? [String]) == ["1.0.0"])
    }

    /// Pins `SchemaV2`, so a later layer can't change it in place (#835).
    @Test func schemaV2MatchesItsFrozenHashes() throws {
        let directory = Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: "Audiobookshelf.store")
        let stack = try DataStack(location: .url(url))
        let metadata = try withExtendedLifetime(stack) {
            try NSPersistentStoreCoordinator.metadataForPersistentStore(
                ofType: NSSQLiteStoreType, at: url, options: [NSReadOnlyPersistentStoreOption: true])
        }
        let hashes = try #require(metadata[NSStoreModelVersionHashesKey] as? [String: Data])
        #expect(hashes.mapValues { $0.base64EncodedString() } == ShippedHashes.v2)
        #expect((metadata[NSStoreModelVersionIdentifiersKey] as? [String]) == ["2.0.0"])
    }

    @Test func thePlanChainsEveryHistoricalSchemaToV2() {
        let planned: [Schema.Version] = ABSMigrationPlan.schemas.map { $0.versionIdentifier }
        var expected: [Schema.Version] = ShippedHashes.cases.map { $0.planned.versionIdentifier }
        expected.append(SchemaV2.versionIdentifier)
        #expect(planned == expected)
        #expect(ABSMigrationPlan.stages.count == ShippedHashes.cases.count)
    }

    @Test(arguments: 0..<ShippedHashes.cases.count)
    func eachHistoricalStoreOpensInPlace(index: Int) async throws {
        let directory = Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "Audiobookshelf.store")
        let event = UUID()
        try makeStore(index, at: url) {
            $0.insert(
                SchemaV1.PlaybackHistoryEvent(
                    id: event, serverConnectionID: Fixtures.connectionID, mediaKey: Fixtures.mediaKey("li_1"),
                    libraryItemId: "li_1", mediaDisplayTitle: "The Book", name: .play, type: .playback,
                    timestamp: Fixtures.date))
        }

        let stack = try DataStack(location: .url(url))
        let events = try ModelContext(stack.container).fetch(FetchDescriptor<PlaybackHistoryEvent>())
        #expect(events.map(\.id) == [event])
        #expect(!brokenDirectoryExists(directory))
        #expect(try !stack.downloadsAwaitDecision())  // Migrated, not replaced: downloads are known.
        let metadata = try NSPersistentStoreCoordinator.metadataForPersistentStore(
            ofType: NSSQLiteStoreType, at: url, options: [NSReadOnlyPersistentStoreOption: true])
        #expect((metadata[NSStoreModelVersionIdentifiersKey] as? [String]) == ["2.0.0"])
    }

    /// The first store migrates in place; its download is an earlier build's, so it keeps its
    /// state until the engine's reset queues it to download again, without its progress.
    @Test func theFirstStoreKeepsItsDataAndMarksItsDownloadsLegacy() async throws {
        let directory = Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "Audiobookshelf.store")
        let key = MediaKey(serverConnectionID: Fixtures.connectionID, libraryItemId: "li_2")
        try makeStore(0, at: url) { context in
            context.insert(SchemaV1History.ServerConnectionRecord(id: Fixtures.connectionID))
            let item = SchemaV1History.LocalLibraryItem(libraryItemId: "li_1")
            context.insert(item)
            item.files = [SchemaV1History.LocalFile(relativePath: "li_1/part1.mp3")]
            let record = SchemaV1History.DownloadRecord(key: key, state: .downloading)
            context.insert(record)
            record.parts = [SchemaV1History.DownloadPart(destinationRelativePath: "li_2/part1.mp3")]
            context.insert(SchemaV1History.PendingLocalSession(id: "ses_1"))
        }

        let stack = try DataStack(location: .url(url))
        #expect(!brokenDirectoryExists(directory))
        let context = ModelContext(stack.container)
        let connection = try #require(context.fetch(FetchDescriptor<ServerConnectionRecord>()).first)
        #expect(connection.id == Fixtures.connectionID)
        #expect(connection.signedOutAt == nil)
        let session = try #require(context.fetch(FetchDescriptor<PendingLocalSession>()).first)
        #expect(session.id == "ses_1")
        #expect(session.missingUploadResults == 0)
        #expect(session.lastUploadFailureAt == nil)
        #expect(try context.fetch(FetchDescriptor<PendingSessionClose>()).isEmpty)

        let item = try #require(
            try await LocalItemStore(modelContainer: stack.container).item(
                serverConnectionID: Fixtures.connectionID, libraryItemId: "li_1"))
        #expect(item.libraryId == nil)
        #expect(item.media == Fixtures.bookSnapshot)
        #expect(item.files.map(\.relativePath) == ["li_1/part1.mp3"])

        let downloads = DownloadStore(modelContainer: stack.container)
        let record = try #require(try await downloads.record(key: key))
        #expect(record.isLegacy)
        #expect(record.state == .downloading)
        #expect(record.libraryId == nil)
        #expect(record.parts.map(\.destinationRelativePath) == ["li_2/part1.mp3"])
        #expect(record.parts.map(\.bytesWritten) == [40])
        #expect(record.parts.map(\.attemptID) == [nil])
        let stored = try #require(context.fetch(FetchDescriptor<DownloadRecord>()).first)
        #expect(stored.storeVersion == nil)
        #expect(stored.parts.map(\.lastErrorCode) == [nil])

        #expect(try await downloads.resetLegacyRecords() == [record.id])
        let reset = try #require(try await downloads.record(key: key))
        #expect(!reset.isLegacy)
        #expect(reset.state == .queued)
        #expect(reset.parts.map(\.state) == [.queued])
        #expect(reset.parts.map(\.bytesWritten) == [0])
        #expect(reset.parts.map(\.destinationRelativePath) == ["li_2/part1.mp3"])
        #expect(try await downloads.resetLegacyRecords().isEmpty)
    }

    /// A V1 → V2 stage that fails is a generic migration failure (134110): the store is kept,
    /// not moved aside, and the next open migrates it with its download still an earlier build's.
    @Test func aFailedV2StageKeepsTheStoreForTheNextOpen() async throws {
        let directory = Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "Audiobookshelf.store")
        let key = MediaKey(serverConnectionID: Fixtures.connectionID, libraryItemId: "li_2")
        try makeStore(0, at: url) { context in
            let record = SchemaV1History.DownloadRecord(key: key, state: .downloading)
            context.insert(record)
            record.parts = [SchemaV1History.DownloadPart(destinationRelativePath: "li_2/part1.mp3")]
        }

        #expect(throws: (any Error).self) {
            _ = try DataStack(
                location: .url(url), allowsSave: true, groupContainerURL: { nil }, fallbackDirectory: directory,
                makeContainer: { schema, configuration in
                    try ModelContainer(
                        for: schema, migrationPlan: InterruptedV2Plan.self, configurations: [configuration])
                })
        }
        #expect(!brokenDirectoryExists(directory))

        let stack = try DataStack(location: .url(url))
        let record = try #require(try await DownloadStore(modelContainer: stack.container).record(key: key))
        #expect(record.isLegacy)
        #expect(record.state == .downloading)
        #expect(record.parts.map(\.destinationRelativePath) == ["li_2/part1.mp3"])
        #expect(try !stack.downloadsAwaitDecision())
    }
}
