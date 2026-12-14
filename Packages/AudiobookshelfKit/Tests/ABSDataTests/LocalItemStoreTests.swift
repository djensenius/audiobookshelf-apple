import ABSCore
import Foundation
import SwiftData
import Synchronization
import Testing

@testable import ABSData

@Suite struct LocalItemStoreTests {
    private let now = Fixtures.date
    private let bookKey = MediaKey(serverConnectionID: Fixtures.connectionID, libraryItemId: "li_1")

    /// A store whose container already holds the fixtures' connection.
    private func makeStore() throws -> (LocalItemStore, ModelContainer) {
        let container = try DataStack(location: .inMemory).container
        let context = ModelContext(container)
        context.insert(Fixtures.connection(id: Fixtures.connectionID))
        try context.save()
        return (LocalItemStore(modelContainer: container), container)
    }

    /// A download store and the local item store sharing its executor, as the app makes them.
    private func makeSharedStores() throws -> (LocalItemStore, DownloadStore, ModelContainer) {
        let (_, container) = try makeStore()
        let downloads = DownloadStore(modelContainer: container)
        return (LocalItemStore(sharingWith: downloads), downloads, container)
    }

    private func part(
        _ kind: DownloadPartKind, _ filename: String, trackIndex: Int? = nil, episodeId: String? = nil,
        directory: String = "li_1"
    ) -> DownloadPartDTO {
        DownloadPartDTO(
            kind: kind,
            serverPath: "/api/items/li/file/1/download",
            filename: filename,
            mimeType: "application/octet-stream",
            serverIno: "ino-\(filename)",
            trackIndex: trackIndex,
            episodeId: episodeId,
            expectedBytes: 100,
            bytesWritten: 100,
            destinationRelativePath: "\(directory)/\(filename)",
            state: .completed
        )
    }

    private func bookDownload(parts: [DownloadPartDTO]) -> DownloadRecordDTO {
        DownloadRecordDTO(
            key: bookKey, mediaType: .book, title: "The Book", state: .downloading, relativeDirectory: "li_1",
            media: Fixtures.bookSnapshot, parts: parts)
    }

    /// An episode download, titled like the engine titles it: after the episode.
    private func episodeDownload(
        _ episode: LocalMediaSnapshot.Episode, directory: String = "li_2", partEpisodeId: String?? = .none
    ) -> DownloadRecordDTO {
        DownloadRecordDTO(
            key: MediaKey(serverConnectionID: Fixtures.connectionID, libraryItemId: "li_2", episodeId: episode.id),
            mediaType: .podcast, title: episode.title, relativeDirectory: directory,
            media: LocalMediaSnapshot(metadata: .init(title: "The Podcast"), episodes: [episode]),
            parts: [
                part(
                    .audio, "\(episode.id).mp3", episodeId: partEpisodeId ?? episode.id, directory: directory)
            ])
    }

    private var bookParts: [DownloadPartDTO] {
        [
            part(.audio, "part2.mp3", trackIndex: 2),
            part(.audio, "part1.mp3", trackIndex: 1),
            part(.ebook, "book.epub"),
            part(.cover, "cover.jpg"),
        ]
    }

    @Test func audioCaptureRequiresSharedStoreAndExactAccount() async throws {
        let (unshared, _) = try makeStore()
        await #expect(throws: LocalItemStore.StoreError.downloadsNotShared) {
            try await unshared.captureLocalAudio(
                key: bookKey, serverAddress: "https://abs.example.com", serverUserID: "usr_1"
            ) { _ in
                Issue.record("Unshared callback ran")
            }
        }
        let (store, _, _) = try makeSharedStores()
        let expected = try await store.upsertFromDownload(bookDownload(parts: bookParts))
        let captured = try await store.captureLocalAudio(
            key: bookKey, serverAddress: "https://abs.example.com", serverUserID: "usr_1"
        ) { $0 }
        #expect(captured == expected)
        for (address, user) in [("https://abs.example.com", "other"), ("https://other.invalid", "usr_1")] {
            await #expect(throws: LocalItemStore.StoreError.audioCaptureAccountMismatch) {
                try await store.captureLocalAudio(key: bookKey, serverAddress: address, serverUserID: user) { _ in
                    Issue.record("Wrong account callback ran")
                }
            }
        }
    }

    @Test(arguments: [false, true])
    func audioCaptureRejectsMissingOrChangedConnection(missing: Bool) async throws {
        let (store, _, _) = try makeSharedStores()
        try await store.upsertFromDownload(bookDownload(parts: bookParts))
        try await store.changeConnectionForAudioCaptureTest(userID: missing ? nil : "changed-user")
        await #expect(throws: LocalItemStore.StoreError.audioCaptureAccountMismatch) {
            try await store.captureLocalAudio(
                key: bookKey, serverAddress: "https://abs.example.com", serverUserID: "usr_1"
            ) { _ in
                Issue.record("Mismatched persisted connection callback ran")
            }
        }
    }

    @Test func audioCaptureMetadataByteBoundaryAndFileQueryLimit() async throws {
        let (store, _, _) = try makeSharedStores()
        var download = bookDownload(parts: bookParts)
        download.media.metadata.description = ""
        let base = try JSONEncoder().encode(download.media).count
        download.media.metadata.description = String(
            repeating: "x", count: LocalItemStore.maximumAudioCaptureMetadataBytes - base)
        #expect(try JSONEncoder().encode(download.media).count == LocalItemStore.maximumAudioCaptureMetadataBytes)
        try await store.upsertFromDownload(download)
        #expect(
            try await store.captureLocalAudio(
                key: bookKey, serverAddress: "https://abs.example.com", serverUserID: "usr_1"
            ) { _ in true })
        download.media.metadata.description?.append("x")
        try await store.upsertFromDownload(download)
        await #expect(throws: LocalItemStore.StoreError.audioCaptureLimitExceeded) {
            try await store.captureLocalAudio(
                key: bookKey, serverAddress: "https://abs.example.com", serverUserID: "usr_1"
            ) { _ in
                Issue.record("Oversize metadata callback ran")
            }
        }
        download.media = Fixtures.bookSnapshot
        download.parts = (0...LocalItemStore.maximumAudioCaptureFiles).map { part(.audio, "\($0).mp3", trackIndex: $0) }
        try await store.upsertFromDownload(download)
        await #expect(throws: LocalItemStore.StoreError.audioCaptureLimitExceeded) {
            try await store.captureLocalAudio(
                key: bookKey, serverAddress: "https://abs.example.com", serverUserID: "usr_1"
            ) { _ in
                Issue.record("Oversize relationship callback ran")
            }
        }
    }

    @Test func upsertFromDownloadCreatesItem() async throws {
        let (store, _) = try makeStore()
        let item = try await store.upsertFromDownload(bookDownload(parts: bookParts), coverUpdatedAt: now, now: now)

        #expect(item.serverConnectionID == Fixtures.connectionID)
        #expect(item.serverAddress == "https://abs.example.com")
        #expect(item.serverUserId == "usr_1")
        #expect(item.libraryItemId == "li_1")
        #expect(item.mediaType == .book)
        #expect(item.authorName == "Author One, Author Two")
        #expect(item.coverRelativePath == "li_1/cover.jpg")
        #expect(item.coverUpdatedAt == now)
        #expect(item.addedAt == now)
        #expect(item.media == Fixtures.bookSnapshot)
        #expect(item.files.map(\.relativePath) == ["li_1/part1.mp3", "li_1/part2.mp3", "li_1/book.epub"])
        #expect(item.files.map(\.kind) == [.audio, .audio, .ebook])
        #expect(try await store.item(id: item.id) == item)
        #expect(try await store.item(serverConnectionID: Fixtures.connectionID, libraryItemId: "li_1") == item)
    }

    /// A download's library becomes the local item's and survives reopening the store (#571); a
    /// re-download from a record saved before the library was stored keeps it.
    @Test func theDownloadsLibraryIsStoredAndSurvivesReopeningTheStore() async throws {
        let directory = Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "Audiobookshelf.store")
        var download = bookDownload(parts: bookParts)
        download.libraryId = "lib_1"

        do {
            let container = try DataStack(location: .url(url)).container
            let context = ModelContext(container)
            context.insert(Fixtures.connection(id: Fixtures.connectionID))
            try context.save()
            let store = LocalItemStore(modelContainer: container)
            #expect(try await store.upsertFromDownload(download, now: now).libraryId == "lib_1")
            download.libraryId = nil
            #expect(try await store.upsertFromDownload(download, now: now).libraryId == "lib_1")
        }

        let reopened = LocalItemStore(modelContainer: try DataStack(location: .url(url)).container)
        let item = try await reopened.item(serverConnectionID: Fixtures.connectionID, libraryItemId: "li_1")
        #expect(item?.libraryId == "lib_1")
    }

    @Test func upsertFromDownloadRequiresConnection() async throws {
        let store = LocalItemStore(modelContainer: try DataStack(location: .inMemory).container)
        await #expect(throws: LocalItemStore.StoreError.connectionNotFound(Fixtures.connectionID)) {
            try await store.upsertFromDownload(bookDownload(parts: bookParts))
        }
    }

    @Test func repeatedUpsertKeepsIDsAndReplacesBookFiles() async throws {
        let (store, container) = try makeStore()
        let first = try await store.upsertFromDownload(bookDownload(parts: bookParts), coverUpdatedAt: now, now: now)
        let later = now.addingTimeInterval(60)
        let second = try await store.upsertFromDownload(
            bookDownload(parts: [part(.audio, "part1.mp3", trackIndex: 1)]), now: later)

        #expect(second.id == first.id)
        #expect(second.addedAt == now)
        #expect(second.updatedAt == later)
        // No cover part and no cover time: the stored cover is kept.
        #expect(second.coverRelativePath == "li_1/cover.jpg")
        #expect(second.coverUpdatedAt == now)
        #expect(second.files.map(\.id) == [first.files[0].id])
        #expect(try await store.allItems().count == 1)
        #expect(try ModelContext(container).fetchCount(FetchDescriptor<LocalFile>()) == 1)
    }

    @Test func upsertFallsBackToTheSnapshotCoverTime() async throws {
        let (store, _) = try makeStore()
        var download = bookDownload(parts: bookParts)
        download.media.coverUpdatedAt = now
        let item = try await store.upsertFromDownload(download, now: now)

        #expect(item.coverUpdatedAt == now)
    }

    @Test func explicitCoverTimeWinsOverTheSnapshot() async throws {
        let (store, _) = try makeStore()
        var download = bookDownload(parts: bookParts)
        download.media.coverUpdatedAt = now
        let explicit = now.addingTimeInterval(60)
        let item = try await store.upsertFromDownload(download, coverUpdatedAt: explicit, now: now)

        #expect(item.coverUpdatedAt == explicit)
    }

    @Test func noCoverTimeKeepsTheStoredOne() async throws {
        let (store, _) = try makeStore()
        var download = bookDownload(parts: bookParts)
        download.media.coverUpdatedAt = now
        try await store.upsertFromDownload(download, now: now)
        download.media.coverUpdatedAt = nil
        let item = try await store.upsertFromDownload(download, now: now)

        #expect(item.coverUpdatedAt == now)
    }

    @Test func episodeWithoutCoverTimeKeepsTheItemsCoverTime() async throws {
        let (store, _) = try makeStore()
        let episode1 = Fixtures.podcastSnapshot.episodes[0]
        var episode2 = episode1
        episode2.id = "ep_2"
        var first = episodeDownload(episode1)
        first.media.coverUpdatedAt = now
        try await store.upsertFromDownload(first, now: now)
        let second = try await store.upsertFromDownload(episodeDownload(episode2), now: now)

        #expect(second.coverUpdatedAt == now)
        #expect(second.media.coverUpdatedAt == now)
    }

    @Test func concurrentUpsertsOfTheSameItemCreateOneRow() async throws {
        let (store, container) = try makeStore()
        let download = bookDownload(parts: bookParts)
        let ids = try await withThrowingTaskGroup(of: UUID.self) { group in
            for _ in 0..<8 {
                group.addTask { try await store.upsertFromDownload(download).id }
            }
            return try await group.reduce(into: Set<UUID>()) { $0.insert($1) }
        }
        #expect(ids.count == 1)
        let context = ModelContext(container)
        #expect(try context.fetchCount(FetchDescriptor<LocalLibraryItem>()) == 1)
        #expect(try context.fetchCount(FetchDescriptor<LocalFile>()) == 3)
    }

    @Test func podcastEpisodesMergeIntoOneItem() async throws {
        let (store, _, _) = try makeSharedStores()
        let episode1 = Fixtures.podcastSnapshot.episodes[0]
        var episode2 = episode1
        episode2.id = "ep_2"
        episode2.title = "Episode 2"

        let first = try await store.upsertFromDownload(episodeDownload(episode1), now: now)
        let second = try await store.upsertFromDownload(episodeDownload(episode2), now: now)
        #expect(second.id == first.id)
        #expect(second.media.episodes.map(\.id) == ["ep_1", "ep_2"])
        #expect(Set(second.files.map(\.episodeId)) == ["ep_1", "ep_2"])

        // Downloading an episode again keeps the other episode and the file's id.
        let again = try await store.upsertFromDownload(episodeDownload(episode1), now: now)
        #expect(again.files.count == 2)
        #expect(again.files.first { $0.episodeId == "ep_1" }?.id == first.files[0].id)
        #expect(Set(again.media.episodes.map(\.id)) == ["ep_1", "ep_2"])

        let deleted = try #require(try await store.deleteEpisode(itemID: first.id, episodeId: "ep_1"))
        #expect(deleted.removedFiles.map(\.relativePath) == ["li_2/ep_1.mp3"])
        #expect(deleted.itemIsEmpty == false)
        let remaining = try #require(try await store.item(id: first.id))
        #expect(remaining.files.map(\.episodeId) == ["ep_2"])
        #expect(remaining.media.episodes.map(\.id) == ["ep_2"])

        // A missing episode removes nothing; the last one leaves the item empty.
        let missing = try await store.deleteEpisode(itemID: first.id, episodeId: "ep_9")
        #expect(missing == LocalItemStore.EpisodeDeletion(removedFiles: [], itemIsEmpty: false))
        let last = try #require(try await store.deleteEpisode(itemID: first.id, episodeId: "ep_2"))
        #expect(last.removedFiles.map(\.episodeId) == ["ep_2"])
        #expect(last.itemIsEmpty)
        #expect(try await store.item(id: first.id)?.files.isEmpty == true)
        #expect(try await store.deleteEpisode(itemID: UUID(), episodeId: "ep_2") == nil)
    }

    /// With `deletingEmptyItem`, the last episode takes the item with it, in one transaction.
    @Test func deletingTheLastEpisodeCanDeleteTheItem() async throws {
        let (store, _, _) = try makeSharedStores()
        let episode1 = Fixtures.podcastSnapshot.episodes[0]
        var episode2 = episode1
        episode2.id = "ep_2"
        let item = try await store.upsertFromDownload(episodeDownload(episode1))
        try await store.upsertFromDownload(episodeDownload(episode2))

        let first = try #require(
            try await store.deleteEpisode(itemID: item.id, episodeId: "ep_1", deletingEmptyItem: true))
        #expect(first.deletedItem == nil)
        #expect(try await store.item(id: item.id)?.files.map(\.episodeId) == ["ep_2"])
        let last = try #require(
            try await store.deleteEpisode(itemID: item.id, episodeId: "ep_2", deletingEmptyItem: true))
        #expect(last.itemIsEmpty)
        #expect(last.removedFiles.map(\.episodeId) == ["ep_2"])
        #expect(last.deletedItem?.id == item.id)
        #expect(last.deletedItem?.files.isEmpty == true)
        #expect(try await store.item(id: item.id) == nil)
    }

    @Test func podcastItemKeepsPodcastTitleAndDirectory() async throws {
        let (store, _) = try makeStore()
        let episode1 = Fixtures.podcastSnapshot.episodes[0]
        var episode2 = episode1
        episode2.id = "ep_2"
        episode2.title = "Episode 2"

        let first = try await store.upsertFromDownload(episodeDownload(episode1), now: now)
        #expect(first.title == "The Podcast")
        #expect(first.relativeDirectory == "li_2")
        // A later episode download with another directory doesn't move the item, and a part
        // without an episode id still files under the download's episode.
        let second = try await store.upsertFromDownload(
            episodeDownload(episode2, directory: "elsewhere", partEpisodeId: .some(nil)), now: now)
        #expect(second.title == "The Podcast")
        #expect(second.relativeDirectory == "li_2")
        #expect(second.files.first { $0.relativePath == "elsewhere/ep_2.mp3" }?.episodeId == "ep_2")
    }

    @Test func upsertFromDownloadRequiresEveryPartCompleted() async throws {
        let (store, _) = try makeStore()
        var parts = bookParts
        parts[1].state = .running
        await #expect(throws: LocalItemStore.StoreError.incompleteDownload) {
            try await store.upsertFromDownload(bookDownload(parts: parts))
        }
        await #expect(throws: LocalItemStore.StoreError.incompleteDownload) {
            try await store.upsertFromDownload(bookDownload(parts: []))
        }
        #expect(try await store.allItems().isEmpty)
    }

    @Test func failedSaveIsRolledBackAndNotCommittedLater() async throws {
        let (store, _, container) = try makeSharedStores()
        let item = try await store.upsertFromDownload(bookDownload(parts: bookParts), now: now)

        await store.failNextCommit(with: CocoaError(.fileWriteNoPermission))
        await #expect(throws: CocoaError.self) { try await store.deleteItem(id: item.id) }
        #expect(await store.hasUncommittedChanges == false)
        // A failed multi-object write leaves nothing behind either.
        var other = bookDownload(parts: bookParts)
        other.key = MediaKey(serverConnectionID: Fixtures.connectionID, libraryItemId: "li_5")
        await store.failNextCommit(with: CocoaError(.fileWriteNoPermission))
        await #expect(throws: CocoaError.self) { try await store.upsertFromDownload(other) }
        #expect(await store.hasUncommittedChanges == false)

        // A later, unrelated save doesn't commit the failed changes.
        #expect(try await store.updateCover(itemID: item.id, relativePath: nil, updatedAt: nil))
        let context = ModelContext(container)
        #expect(try context.fetchCount(FetchDescriptor<LocalLibraryItem>()) == 1)
        #expect(try context.fetchCount(FetchDescriptor<LocalFile>()) == 3)
        #expect(try await store.item(id: item.id)?.coverRelativePath == nil)
    }

    @Test func listsAndUpdatesCover() async throws {
        let (store, container) = try makeStore()
        let other = Fixtures.connection(id: UUID(), userId: "usr_2")
        let context = ModelContext(container)
        context.insert(other)
        try context.save()

        let book = try await store.upsertFromDownload(bookDownload(parts: bookParts), now: now)
        var otherDownload = bookDownload(parts: bookParts)
        otherDownload.key = MediaKey(serverConnectionID: other.id, libraryItemId: "li_1")
        let otherBook = try await store.upsertFromDownload(otherDownload, now: now.addingTimeInterval(1))

        #expect(try await store.allItems().map(\.id) == [otherBook.id, book.id])
        #expect(try await store.items(serverConnectionID: other.id).map(\.id) == [otherBook.id])
        #expect(otherBook.serverUserId == "usr_2")

        let coverTime = now.addingTimeInterval(100)
        #expect(try await store.updateCover(itemID: book.id, relativePath: "li_1/cover.png", updatedAt: coverTime))
        let updated = try #require(try await store.item(id: book.id))
        #expect(updated.coverRelativePath == "li_1/cover.png")
        #expect(updated.coverUpdatedAt == coverTime)
        #expect(try await store.updateCover(itemID: UUID(), relativePath: nil, updatedAt: nil) == false)
    }

    @Test func deleteItemCascadesToFilesOnly() async throws {
        let (store, _, container) = try makeSharedStores()
        let item = try await store.upsertFromDownload(bookDownload(parts: bookParts), now: now)
        let context = ModelContext(container)
        let progress = Fixtures.progress()
        progress.localLibraryItemID = item.id
        context.insert(progress)
        try context.save()

        #expect(try await store.deleteItem(id: item.id) == item)
        #expect(try await store.item(id: item.id) == nil)
        #expect(try await store.deleteItem(id: item.id) == nil)
        #expect(try context.fetchCount(FetchDescriptor<LocalFile>()) == 0)
        // Progress is owned by `LocalProgressStore`; deleting the item doesn't touch it.
        #expect(try context.fetchCount(FetchDescriptor<LocalMediaProgress>()) == 1)
        #expect(try context.fetchCount(FetchDescriptor<ServerConnectionRecord>()) == 1)
    }

    /// A hand-off makes the item and deletes the record in one transaction; a record that is
    /// gone, paused, incomplete or an earlier build's is left alone.
    @Test func handOffMakesTheItemAndDeletesTheRecordTogether() async throws {
        let (store, downloads, container) = try makeSharedStores()
        let saved = try await downloads.upsertRecord(bookDownload(parts: bookParts)).record

        guard case .completed(let item, let record) = try await store.handOff(recordID: saved.id, now: now) else {
            Issue.record("Not handed over")
            return
        }
        #expect(record.id == saved.id)
        #expect(try await store.item(id: item.id)?.files.count == 3)
        #expect(try await downloads.record(id: saved.id) == nil)
        #expect(try await store.handOff(recordID: saved.id, now: now) == .notReady)

        var incomplete = bookDownload(parts: bookParts)
        incomplete.parts[0].state = .queued
        let waiting = try await downloads.upsertRecord(incomplete).record
        #expect(try await store.handOff(recordID: waiting.id, now: now) == .notReady)
        _ = try await downloads.deleteRecord(waiting.id)
        let paused = try await downloads.upsertRecord(bookDownload(parts: bookParts)).record
        try await downloads.setState(.paused, forRecord: paused.id)
        #expect(try await store.handOff(recordID: paused.id, now: now) == .notReady)
        let context = ModelContext(container)
        let model = try #require(try context.fetch(FetchDescriptor<DownloadRecord>()).first)
        model.storeVersion = nil
        model.state = DownloadState.downloading.rawValue
        try context.save()
        #expect(try await store.handOff(recordID: paused.id, now: now) == .notReady)
        #expect(try await downloads.allRecords().count == 1)
    }

    /// A pause or deletion (a replacement deletes the old record) the download store begins
    /// while a hand-off runs waits for it, since both stores share one executor: it finds the
    /// record gone, rather than being lost under an item made from a stale read.
    @Test(arguments: [false, true])
    func aDownloadStoreWriteDuringTheHandOffRunsAfterIt(deleting: Bool) async throws {
        let (store, downloads, _) = try makeSharedStores()
        let saved = try await downloads.upsertRecord(bookDownload(parts: bookParts)).record
        let competing = Mutex<Task<Bool, any Error>?>(nil)
        await store.setWillSave {
            competing.withLock {
                $0 = Task {
                    deleting
                        ? try await downloads.deleteRecord(saved.id) != nil
                        : try await downloads.setState(.paused, forRecord: saved.id)
                }
            }
        }

        let result = try await store.handOff(recordID: saved.id, now: now)

        guard case .completed = result else {
            Issue.record("Not handed over")
            return
        }
        let wrote = try await #require(competing.withLock { $0 }).value
        #expect(!wrote)
        #expect(try await store.allItems().count == 1)
        #expect(try await downloads.record(id: saved.id) == nil)
    }

    /// Without the shared executor, a write another context saves between the hand-off's read
    /// and its save would be lost (reproduced before ``LocalItemStore/init(sharingWith:)``), so
    /// a store made without it refuses to hand over, or to delete an item or an episode with
    /// their downloads.
    @Test func aStoreNotSharingTheDownloadsCannotHandOver() async throws {
        let (store, container) = try makeStore()
        let saved = try await DownloadStore(modelContainer: container).upsertRecord(bookDownload(parts: bookParts))
            .record

        await #expect(throws: LocalItemStore.StoreError.downloadsNotShared) {
            try await store.handOff(recordID: saved.id, now: now)
        }
        #expect(try await store.allItems().isEmpty)
        let item = try await store.upsertFromDownload(episodeDownload(.init(id: "ep_1", title: "Episode 1")), now: now)
        await #expect(throws: LocalItemStore.StoreError.downloadsNotShared) {
            try await store.deleteEpisode(itemID: item.id, episodeId: "ep_1")
        }
        await #expect(throws: LocalItemStore.StoreError.downloadsNotShared) { try await store.deleteItem(id: item.id) }
        await #expect(throws: LocalItemStore.StoreError.downloadsNotShared) {
            try await store.deleteItemDiscardingCompletions(id: item.id)
        }
        #expect(try await store.item(id: item.id)?.files.count == 1)
    }

    /// The other order: a pause or deletion after the hand-off saved finds the record gone.
    @Test func aWriteAfterTheHandOffFindsTheRecordGone() async throws {
        let (store, downloads, container) = try makeSharedStores()
        let saved = try await downloads.upsertRecord(bookDownload(parts: bookParts)).record

        guard case .completed = try await store.handOff(recordID: saved.id, now: now) else {
            Issue.record("Not handed over")
            return
        }

        #expect(try await downloads.setState(.paused, forRecord: saved.id) == false)
        #expect(try await downloads.deleteRecord(saved.id) == nil)
        #expect(try await store.allItems().count == 1)
    }

    /// What another context sees saved: local items, their files and download records.
    private struct Saved: Equatable, Sendable {
        var items: Int
        var files: Int
        var records: Int
    }

    private static func saved(in container: ModelContainer) throws -> Saved {
        let context = ModelContext(container)
        return Saved(
            items: try context.fetchCount(FetchDescriptor<LocalLibraryItem>()),
            files: try context.fetchCount(FetchDescriptor<LocalFile>()),
            records: try context.fetchCount(FetchDescriptor<DownloadRecord>()))
    }

    /// How a probed transaction ends.
    enum Outcome: CaseIterable, Sendable {
        case saves
        /// Thrown by the probe, once the changes are made.
        case changesThrow
        case saveFails
    }

    /// Runs `transaction` with a probe just before its save, which another context can't see
    /// any of its changes at, and ends it as `outcome` says. Returns what the probe saw.
    private func probe(
        _ store: LocalItemStore, _ container: ModelContainer, _ outcome: Outcome,
        _ transaction: () async throws -> Void
    ) async throws -> Saved {
        let seen = Mutex<Saved?>(nil)
        await store.setWillSave {
            let saved = try Self.saved(in: container)
            seen.withLock { $0 = saved }
            if outcome == .changesThrow { throw CocoaError(.fileWriteNoPermission) }
        }
        if outcome == .saveFails { await store.failNextCommit(with: CocoaError(.fileWriteNoPermission)) }
        if outcome == .saves {
            try await transaction()
        } else {
            await #expect(throws: CocoaError.self) { try await transaction() }
        }
        await store.setWillSave(nil)
        #expect(await !store.hasUncommittedChanges)
        return try #require(seen.withLock { $0 })
    }

    /// A hand-off saves the item and the record's deletion together: nothing of it is saved
    /// before its one save, and a failure in its changes or its save leaves the record as it was
    /// and no item.
    @Test(arguments: Outcome.allCases)
    func aHandOffIsOneSave(outcome: Outcome) async throws {
        let (store, downloads, container) = try makeSharedStores()
        let saved = try await downloads.upsertRecord(bookDownload(parts: bookParts)).record

        let seen = try await probe(store, container, outcome) {
            _ = try await store.handOff(recordID: saved.id, now: now)
        }

        #expect(seen == Saved(items: 0, files: 0, records: 1))
        if outcome == .saves {
            #expect(try Self.saved(in: container) == Saved(items: 1, files: 3, records: 0))
        } else {
            #expect(try Self.saved(in: container) == seen)
            #expect(try await downloads.record(id: saved.id) == saved)
            #expect(try await store.allItems().isEmpty)
            #expect(await !downloads.hasUncommittedChanges)
        }
    }

    /// Deleting an item deletes it, its files and its media's downloads in one save (#826).
    @Test(arguments: Outcome.allCases)
    func deletingAnItemIsOneSave(outcome: Outcome) async throws {
        let (store, downloads, container) = try makeSharedStores()
        let item = try await store.upsertFromDownload(bookDownload(parts: bookParts), now: now)
        let replacement = try await downloads.upsertRecord(bookDownload(parts: bookParts)).record

        let seen = try await probe(store, container, outcome) {
            _ = try await store.deleteItemDiscardingCompletions(id: item.id)
        }

        #expect(seen == Saved(items: 1, files: 3, records: 1))
        if outcome == .saves {
            #expect(try Self.saved(in: container) == Saved(items: 0, files: 0, records: 0))
        } else {
            #expect(try Self.saved(in: container) == seen)
            #expect(try await store.item(id: item.id) == item)
            #expect(try await downloads.record(id: replacement.id) == replacement)
        }
    }

    /// Deleting an episode deletes its files, its entry and its downloads in one save (#826).
    @Test(arguments: Outcome.allCases)
    func deletingAnEpisodeIsOneSave(outcome: Outcome) async throws {
        let (store, downloads, container) = try makeSharedStores()
        let first = episodeDownload(.init(id: "ep_1", title: "Episode 1"))
        _ = try await store.upsertFromDownload(first, now: now)
        let item = try await store.upsertFromDownload(episodeDownload(.init(id: "ep_2", title: "Episode 2")), now: now)
        let replacing = try await downloads.upsertRecord(first).record

        let seen = try await probe(store, container, outcome) {
            _ = try await store.deleteEpisode(itemID: item.id, episodeId: "ep_1", deletingEmptyItem: true)
        }

        #expect(seen == Saved(items: 1, files: 2, records: 1))
        if outcome == .saves {
            #expect(try Self.saved(in: container) == Saved(items: 1, files: 1, records: 0))
        } else {
            #expect(try Self.saved(in: container) == seen)
            #expect(try await store.item(id: item.id) == item)
            #expect(try await downloads.record(id: replacing.id) == replacing)
        }
    }

    /// A cover-only record whose item is gone is deleted by its hand-off, which makes no item.
    @Test func handOffDiscardsACoverWithoutItsItem() async throws {
        let (store, downloads, container) = try makeSharedStores()
        let orphan = try await downloads.upsertRecord(
            DownloadRecordDTO(
                key: MediaKey(serverConnectionID: Fixtures.connectionID, libraryItemId: "li_9"), mediaType: .podcast,
                title: "Gone", relativeDirectory: "li_9", media: LocalMediaSnapshot(metadata: .init(title: "Gone")),
                parts: [part(.cover, "cover.jpg", directory: "li_9")])
        ).record

        #expect(try await store.handOff(recordID: orphan.id, now: now) == .discarded(orphan))
        #expect(try await downloads.record(id: orphan.id) == nil)
        #expect(try await store.allItems().isEmpty)
    }

    /// Deleting an item deletes, in the same transaction, the downloads of the media it holds,
    /// complete or not, whenever they were created (#826): a record left complete, and a
    /// replacement under way. Another episode's download and a cover-only one stay.
    @Test(arguments: [DownloadPartState.queued, .completed])
    func deletingAnItemDiscardsTheDownloadsOfItsMedia(state: DownloadPartState) async throws {
        let (store, downloads, _) = try makeSharedStores()
        let first = episodeDownload(.init(id: "ep_1", title: "Episode 1"))
        let item = try await store.upsertFromDownload(first, now: now)
        var replacement = first
        replacement.id = UUID()
        replacement.parts = first.parts.map {
            var part = $0
            part.id = UUID()
            part.state = state
            part.bytesWritten = state == .completed ? 100 : 0
            return part
        }
        let replacing = try await downloads.upsertRecord(replacement, now: now.addingTimeInterval(10)).record
        let other = try await downloads.upsertRecord(
            episodeDownload(.init(id: "ep_2", title: "Episode 2")), now: now.addingTimeInterval(10)
        ).record
        let cover = try await downloads.upsertRecord(
            DownloadRecordDTO(
                key: MediaKey(serverConnectionID: Fixtures.connectionID, libraryItemId: "li_2"), mediaType: .podcast,
                title: "The Podcast", relativeDirectory: "li_2",
                media: LocalMediaSnapshot(metadata: .init(title: "The Podcast")),
                parts: [part(.cover, "cover.jpg", directory: "li_2")]),
            now: now.addingTimeInterval(10)
        ).record

        let deletion = try #require(try await store.deleteItemDiscardingCompletions(id: item.id))

        #expect(deletion.item.id == item.id)
        #expect(deletion.discardedRecords.map(\.id) == [replacing.id])
        #expect(try await store.item(id: item.id) == nil)
        #expect(Set(try await downloads.allRecords().map(\.id)) == [other.id, cover.id])
    }

    /// A book's replacement created after the item (here complete, as one whose hand-off the
    /// deletion beat) goes with it: its time doesn't make it a later download (#826). So does
    /// one an earlier build wrote, which a reset would otherwise download again.
    @Test(arguments: [false, true])
    func deletingABookDiscardsItsReplacement(legacy: Bool) async throws {
        let (store, downloads, container) = try makeSharedStores()
        let item = try await store.upsertFromDownload(bookDownload(parts: bookParts), now: now)
        let replacement = try await downloads.upsertRecord(
            bookDownload(parts: bookParts), now: now.addingTimeInterval(10)
        ).record
        if legacy {
            let context = ModelContext(container)
            try #require(try context.fetch(FetchDescriptor<DownloadRecord>()).first).storeVersion = nil
            try context.save()
            #expect(try await downloads.record(id: replacement.id)?.isLegacy == true)
        }

        let deletion = try #require(try await store.deleteItemDiscardingCompletions(id: item.id))

        #expect(deletion.discardedRecords.map(\.id) == [replacement.id])
        #expect(try await downloads.record(id: replacement.id) == nil)
    }

    /// Deleting an episode deletes its downloads in the same transaction (#826); the other
    /// episode's stays, as does the item with its other episode.
    @Test func deletingAnEpisodeDiscardsItsDownloads() async throws {
        let (store, downloads, _) = try makeSharedStores()
        let first = episodeDownload(.init(id: "ep_1", title: "Episode 1"))
        _ = try await store.upsertFromDownload(first, now: now)
        let item = try await store.upsertFromDownload(episodeDownload(.init(id: "ep_2", title: "Episode 2")), now: now)
        let replacing = try await downloads.upsertRecord(first).record
        let other = try await downloads.upsertRecord(episodeDownload(.init(id: "ep_3", title: "Episode 3"))).record

        let deletion = try #require(
            try await store.deleteEpisode(itemID: item.id, episodeId: "ep_1", deletingEmptyItem: true))

        #expect(deletion.discardedRecords.map(\.id) == [replacing.id])
        #expect(deletion.deletedItem == nil)
        #expect(try await downloads.allRecords().map(\.id) == [other.id])
    }

    /// A cover-only download sets the item's cover and leaves its episodes and files alone;
    /// without the item, it makes none.
    @Test func coverOnlyDownloadOnlySetsTheCover() async throws {
        let (store, _) = try makeStore()
        let episode = LocalMediaSnapshot.Episode(id: "ep_1", title: "Episode 1")
        let item = try await store.upsertFromDownload(episodeDownload(episode), now: now)
        try #require(item.coverRelativePath == nil)
        let coverDate = now.addingTimeInterval(-60)
        let later = now.addingTimeInterval(5)
        let itemKey = MediaKey(serverConnectionID: Fixtures.connectionID, libraryItemId: "li_2")
        let cover = DownloadRecordDTO(
            key: itemKey, mediaType: .podcast, title: "The Podcast", relativeDirectory: "li_2",
            media: LocalMediaSnapshot(metadata: .init(title: "Renamed"), coverUpdatedAt: coverDate),
            parts: [part(.cover, "cover.jpg", directory: "li_2")])

        let updated = try await store.upsertFromDownload(cover, now: later)

        #expect(updated.id == item.id)
        #expect(updated.coverRelativePath == "li_2/cover.jpg")
        #expect(updated.coverUpdatedAt == coverDate)
        #expect(updated.updatedAt == later)
        #expect(updated.title == item.title)
        #expect(updated.media == item.media)
        #expect(updated.files == item.files)
        // A cover the item has by then is kept.
        var other = cover
        other.parts = [part(.cover, "other.jpg", directory: "li_2")]
        other.media.coverUpdatedAt = later
        let kept = try await store.upsertFromDownload(other, now: later.addingTimeInterval(5))
        #expect(kept.coverRelativePath == "li_2/cover.jpg")
        #expect(kept.coverUpdatedAt == coverDate)
        let orphan = DownloadRecordDTO(
            key: MediaKey(serverConnectionID: Fixtures.connectionID, libraryItemId: "li_9"), mediaType: .podcast,
            title: "Gone", relativeDirectory: "li_9", media: LocalMediaSnapshot(metadata: .init(title: "Gone")),
            parts: [part(.cover, "cover.jpg", directory: "li_9")])
        await #expect(throws: LocalItemStore.StoreError.itemNotFound) {
            try await store.upsertFromDownload(orphan)
        }
        #expect(try await store.allItems().map(\.id) == [item.id])
    }

    /// A cover set only while the item has none: one a finalised download gave it meanwhile
    /// is kept, with its date.
    @Test func setCoverIfMissingKeepsAnExistingCover() async throws {
        let (store, _) = try makeStore()
        let episode = LocalMediaSnapshot.Episode(id: "ep_1", title: "Episode 1")
        let item = try await store.upsertFromDownload(episodeDownload(episode), now: now)
        let coverDate = now.addingTimeInterval(-60)
        let later = now.addingTimeInterval(5)

        #expect(
            try await store.setCoverIfMissing(
                itemID: item.id, relativePath: "li_2/cover.jpg", updatedAt: coverDate, now: later))
        #expect(
            try await store.setCoverIfMissing(
                itemID: item.id, relativePath: "li_2/other.jpg", updatedAt: later, now: later.addingTimeInterval(5))
                == false)

        let kept = try #require(try await store.item(id: item.id))
        #expect(kept.coverRelativePath == "li_2/cover.jpg")
        #expect(kept.coverUpdatedAt == coverDate)
        #expect(kept.updatedAt == later)
        #expect(try await store.setCoverIfMissing(itemID: UUID(), relativePath: "x.jpg", updatedAt: nil) == false)
    }

    /// Every write sends the observed connection's items again, most recently added first.
    @Test(.timeLimit(.minutes(1))) func updatesSendTheCurrentItemsThenEveryChange() async throws {
        let (store, _, _) = try makeSharedStores()
        let book = try await store.upsertFromDownload(bookDownload(parts: bookParts), now: now)
        var updates = try await store.updates(serverConnectionID: Fixtures.connectionID).makeAsyncIterator()
        #expect(await updates.next()?.map(\.id) == [book.id])

        let episode = LocalMediaSnapshot.Episode(id: "ep_1", title: "Episode 1")
        let podcast = try await store.upsertFromDownload(episodeDownload(episode), now: now.addingTimeInterval(5))
        #expect(await updates.next()?.map(\.id) == [podcast.id, book.id])

        try await store.updateCover(itemID: book.id, relativePath: nil, updatedAt: nil, now: now)
        #expect(await updates.next()?.last?.coverRelativePath == nil)

        try await store.deleteEpisode(itemID: podcast.id, episodeId: "ep_1", deletingEmptyItem: true)
        #expect(await updates.next()?.map(\.id) == [book.id])

        try await store.deleteItem(id: book.id)
        #expect(await updates.next() == [])
    }

    /// Another connection's stream never carries this connection's items.
    @Test func updatesListOnlyTheirConnection() async throws {
        let (store, container) = try makeStore()
        let otherID = UUID()
        let context = ModelContext(container)
        context.insert(Fixtures.connection(id: otherID, address: "https://other.example.com"))
        try context.save()
        var other = try await store.updates(serverConnectionID: otherID).makeAsyncIterator()
        #expect(await other.next() == [])

        try await store.upsertFromDownload(bookDownload(parts: bookParts), now: now)
        #expect(await other.next() == [])
    }

    @Test(.timeLimit(.minutes(1))) func updatesStopWhenTheConsumerGoesAway() async throws {
        let (store, _) = try makeStore()
        let task = Task {
            for await _ in try await store.updates(serverConnectionID: Fixtures.connectionID) {}
        }
        while await store.observerCount == 0 {
            await Task.yield()
        }
        task.cancel()
        _ = await task.result
        while await store.observerCount > 0 {
            await Task.yield()
        }
        #expect(await store.observerCount == 0)
    }
}

private extension LocalItemStore {
    func changeConnectionForAudioCaptureTest(userID: String?) throws {
        let rows = try modelContext.fetch(FetchDescriptor<ServerConnectionRecord>())
        for row in rows {
            if let userID { row.userId = userID } else { modelContext.delete(row) }
        }
        try modelContext.save()
    }
}
