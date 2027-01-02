import ABSCore
import Foundation
import SwiftData

/// The only writer of `LocalLibraryItem` and `LocalFile` (ADR 0003).
///
/// Because every write goes through this actor, ``updates(serverConnectionID:)`` sees every change:
/// after each write (or failed, rolled-back write) the store sends a fresh snapshot to every open
/// stream. Share one instance between its writers (the download engine and manager) and readers.
@ModelActor public actor LocalItemStore: StoreActor {
    public enum StoreError: Error, Equatable {
        /// The download's server connection doesn't exist, so the item's server address and
        /// user are unknown.
        case connectionNotFound(UUID)
        /// Some of the download's parts haven't completed.
        case incompleteDownload
        /// A cover-only download's local item doesn't exist (it was deleted meanwhile).
        case itemNotFound
        /// The store wasn't made with ``init(sharingWith:)``, so it can't hand a download over,
        /// or delete an episode with its downloads, atomically with the `DownloadStore`'s writes.
        case downloadsNotShared
        case audioCaptureAccountMismatch
        case audioReplacementPending
        case audioCaptureLimitExceeded
        case audioCaptureTrackLimitExceeded
        case audioCaptureInvalidMetadata
    }

    /// Whether this store runs on its `DownloadStore`'s executor and context
    /// (``init(sharingWith:)``).
    private var sharesDownloads = false

    /// A store on `downloads`' executor and context, so its writes and the download store's run
    /// one at a time, in one context: a hand-off (``handOff(recordID:now:)``) reads and deletes a
    /// record with no download-store write in between, and a deletion of an item and of its
    /// records is one transaction. The downloads' one writer of local items needs it; readers
    /// may use ``init(modelContainer:)``.
    public init(sharingWith downloads: DownloadStore) {
        modelExecutor = downloads.modelExecutor
        modelContainer = downloads.modelContainer
        sharesDownloads = true
    }

    /// What ``deleteEpisode(itemID:episodeId:deletingEmptyItem:now:)`` removed.
    public struct EpisodeDeletion: Sendable, Equatable {
        /// The deleted files, to remove from disk (empty when the episode had none).
        public var removedFiles: [LocalFileDTO]
        /// Whether the item has no files left, so the caller can delete it.
        public var itemIsEmpty: Bool
        /// The item as it was deleted, with no files, when `deletingEmptyItem` deleted it too.
        public var deletedItem: LocalLibraryItemDTO?
        /// The downloads of the episode the same transaction deleted (a replacement under way,
        /// complete or not), whose transfers the caller stops (#826).
        public var discardedRecords: [DownloadRecordDTO] = []
    }

    /// Sets ``willSave`` (tests only).
    func setWillSave(_ hook: (() throws -> Void)?) {
        willSave = hook
    }

    /// What ``handOff(recordID:now:)`` did.
    public enum HandOff: Sendable, Equatable {
        /// The record became the item and was deleted.
        case completed(LocalLibraryItemDTO, record: DownloadRecordDTO)
        /// A cover-only record whose item is gone was deleted.
        case discarded(DownloadRecordDTO)
        /// Nothing changed: the record is gone, paused, incomplete or an earlier build's.
        case notReady
    }

    /// What ``deleteItemDiscardingCompletions(id:)`` removed.
    public struct ItemDeletion: Sendable, Equatable {
        public var item: LocalLibraryItemDTO
        /// The downloads of the item's media the same transaction deleted (a replacement under
        /// way, complete or not), whose transfers the caller stops (#826).
        public var discardedRecords: [DownloadRecordDTO]
    }

    var pendingCommitFailure: (any Error)?
    /// A test seam: runs inside ``handOff(recordID:now:)``,
    /// ``deleteEpisode(itemID:episodeId:deletingEmptyItem:now:)`` and
    /// ``deleteItemDiscardingCompletions(id:)`` once their changes are made, before they save, so
    /// a test can look at the store from another context, or commit a competing write, in
    /// between; throwing fails the transaction.
    var willSave: (() throws -> Void)?
    private var observers: [UUID: Observer] = [:]

    private struct Observer {
        let serverConnectionID: UUID
        let continuation: AsyncStream<[LocalLibraryItemDTO]>.Continuation
    }

    /// Turns a completed download into a local item, idempotently, in one transaction.
    ///
    /// The item is looked up by `[serverConnectionID, libraryItemId]` and updated in place
    /// (keeping its `id` and `addedAt`), or inserted. Audio and ebook parts become files; a file
    /// with the same relative path keeps its `id`, and files of the same download (the whole book,
    /// or the same podcast episode) that the download no longer has are deleted. For podcasts the
    /// downloaded episode is merged into the item's snapshot, so other episodes stay; the item's
    /// title is the podcast's (`media.metadata.title`, not the episode download's `title`) and its
    /// `relativeDirectory` is set when it is created and never moved. A cover part sets
    /// `coverRelativePath`.
    ///
    /// A cover-only download (`DownloadRecordDTO.isCoverOnly`) only sets the existing item's
    /// cover and its time, and only while it has no cover; its media, files and title stay as
    /// they are. A file it fetched that the item doesn't use is left for the janitor's sweep.
    ///
    /// - Throws: ``StoreError/incompleteDownload`` unless every part completed,
    ///   ``StoreError/connectionNotFound(_:)`` when the connection doesn't exist, and
    ///   ``StoreError/itemNotFound`` for a cover-only download without its item.
    /// - Parameter coverUpdatedAt: The server's cover timestamp; `nil` falls back to the
    ///   snapshot's `coverUpdatedAt`, and when both are `nil` the stored one is kept. A re-download
    ///   whose snapshot has no timestamp (saved before snapshot version 2) keeps the old value.
    @discardableResult
    public func upsertFromDownload(
        _ download: DownloadRecordDTO,
        coverUpdatedAt: Date? = nil,
        now: Date = .now
    ) throws -> LocalLibraryItemDTO {
        guard download.isComplete else { throw StoreError.incompleteDownload }
        defer { notifyObservers() }
        return try commit { LocalLibraryItemDTO(try apply(download, coverUpdatedAt: coverUpdatedAt, now: now)) }
    }

    /// Hands a complete download over to its local item: in one transaction, the record is read
    /// again, made the item (as ``upsertFromDownload(_:coverUpdatedAt:now:)`` does) and deleted.
    /// A crash leaves either the record or the item, never both, and a stale read can't create
    /// an item: a record deleted, replaced, paused or still incomplete since it was read is
    /// ``HandOff/notReady``, as is one an earlier build wrote (whose state is unknown until
    /// `DownloadStore.resetLegacyRecords(now:)` resets it). A paused
    /// record is the listener's to resume, so it isn't handed over until it is. A cover-only
    /// record whose item is gone is deleted and returned as ``HandOff/discarded(_:)``.
    ///
    /// - Throws: ``StoreError/connectionNotFound(_:)`` when the connection doesn't exist; the
    ///   record stays.
    public func handOff(recordID: UUID, now: Date = .now) throws -> HandOff {
        guard sharesDownloads else { throw StoreError.downloadsNotShared }
        defer { notifyObservers() }
        return try commit {
            var descriptor = FetchDescriptor<DownloadRecord>(predicate: #Predicate { $0.id == recordID })
            descriptor.fetchLimit = 1
            guard let model = try modelContext.fetch(descriptor).first, model.storeVersion != nil,
                model.state != DownloadState.paused.rawValue
            else { return .notReady }
            let record = DownloadRecordDTO(model)
            guard record.isComplete else { return .notReady }
            let key = record.key
            if record.isCoverOnly,
                try fetchItem(serverConnectionID: key.serverConnectionID, libraryItemId: key.libraryItemId) == nil
            {
                modelContext.delete(model)
                return .discarded(record)
            }
            let item = LocalLibraryItemDTO(try apply(record, coverUpdatedAt: nil, now: now))
            modelContext.delete(model)
            try willSave?()
            return .completed(item, record: record)
        }
    }

    /// The changes of ``upsertFromDownload(_:coverUpdatedAt:now:)``, unsaved.
    private func apply(_ download: DownloadRecordDTO, coverUpdatedAt: Date?, now: Date) throws -> LocalLibraryItem {
        let key = download.key
        let isEpisode = key.episodeId != nil
        let title = isEpisode ? download.media.metadata.title : download.title
        let coverPath = download.parts.last { $0.kind == .cover }?.destinationRelativePath
        let files = download.parts.compactMap { Self.file(from: $0, episodeId: key.episodeId) }
        if download.isCoverOnly {
            guard
                let item = try fetchItem(serverConnectionID: key.serverConnectionID, libraryItemId: key.libraryItemId)
            else { throw StoreError.itemNotFound }
            // A cover the item got meanwhile (an episode carried one) is kept.
            Self.setCoverIfMissing(
                item, relativePath: coverPath, updatedAt: coverUpdatedAt ?? download.media.coverUpdatedAt, now: now)
            return item
        }
        do {
            guard let connection = try fetchConnection(id: key.serverConnectionID) else {
                throw StoreError.connectionNotFound(key.serverConnectionID)
            }
            let item: LocalLibraryItem
            if let existing = try fetchItem(
                serverConnectionID: key.serverConnectionID, libraryItemId: key.libraryItemId)
            {
                item = existing
                item.media = Self.merging(download.media, into: existing.media, episodeId: key.episodeId)
                reconcileFiles(of: item, with: files, episodeId: key.episodeId)
                if !isEpisode { item.relativeDirectory = download.relativeDirectory }
            } else {
                item = LocalLibraryItem(
                    serverConnectionID: key.serverConnectionID,
                    serverAddress: connection.address,
                    serverUserId: connection.userId,
                    libraryItemId: key.libraryItemId,
                    mediaType: download.mediaType,
                    title: title,
                    relativeDirectory: download.relativeDirectory,
                    addedAt: now,
                    media: download.media
                )
                modelContext.insert(item)
                item.files = files.map(Self.makeModel)
            }
            item.serverAddress = connection.address
            item.serverUserId = connection.userId
            // A record saved before the library was stored keeps the item's.
            if let libraryId = download.libraryId { item.libraryId = libraryId }
            item.mediaType = download.mediaType.rawValue
            item.title = title
            let authors = download.media.metadata.authors
            item.authorName = authors.isEmpty ? nil : authors.joined(separator: ", ")
            if let coverPath { item.coverRelativePath = coverPath }
            if let coverUpdatedAt = coverUpdatedAt ?? download.media.coverUpdatedAt {
                item.coverUpdatedAt = coverUpdatedAt
            }
            item.updatedAt = now
            return item
        }
    }

    public func item(id: UUID) throws -> LocalLibraryItemDTO? {
        try fetchItem(id: id).map(LocalLibraryItemDTO.init)
    }

    public func item(serverConnectionID: UUID, libraryItemId: String) throws -> LocalLibraryItemDTO? {
        try fetchItem(serverConnectionID: serverConnectionID, libraryItemId: libraryItemId)
            .map(LocalLibraryItemDTO.init)
    }

    package static let maximumAudioCaptureMetadataBytes = 1024 * 1024
    package static let maximumAudioCaptureFiles = 4096
    /// The existing snapshot clone limit, checked here before the caller's file work too.
    package static let maximumAudioCaptureTracks = 128

    /// A non-suspending capture turn shared with ALL download publication and hand-off writes.
    /// The manager must hold physical item cleanup exclusion around this call. `perform` must
    /// only do bounded metadata/open/clone work, never call an actor, decode media or publish a
    /// consumer. A fresh capture owns current bytes, NOT a historically complete server edition.
    package func captureLocalAudio<T: Sendable>(
        key: MediaKey, serverAddress: String, serverUserID: String,
        perform: @Sendable (LocalLibraryItemDTO) throws -> T
    ) throws -> T {
        guard sharesDownloads else { throw StoreError.downloadsNotShared }
        guard
            let model = try fetchItem(
                serverConnectionID: key.serverConnectionID, libraryItemId: key.libraryItemId)
        else { throw StoreError.itemNotFound }
        guard model.libraryItemId.utf8.elementsEqual(key.libraryItemId.utf8),
            model.serverAddress.utf8.elementsEqual(serverAddress.utf8),
            model.serverUserId.utf8.elementsEqual(serverUserID.utf8),
            let connection = try fetchConnection(id: key.serverConnectionID),
            connection.address.utf8.elementsEqual(serverAddress.utf8),
            connection.userId.utf8.elementsEqual(serverUserID.utf8)
        else { throw StoreError.audioCaptureAccountMismatch }
        let connectionID = key.serverConnectionID
        let itemID = key.libraryItemId
        let episodeID = key.episodeId
        let audioKind = DownloadPartKind.audio.rawValue
        var pending = FetchDescriptor<DownloadPart>(
            predicate: #Predicate {
                $0.kind == audioKind && $0.record?.serverConnectionID == connectionID
                    && $0.record?.libraryItemId == itemID && $0.record?.episodeId == episodeID
            })
        pending.fetchLimit = 1
        guard try modelContext.fetch(pending).isEmpty else { throw StoreError.audioReplacementPending }
        let localID = model.id
        var fileQuery = FetchDescriptor<LocalFile>(predicate: #Predicate { $0.item?.id == localID })
        fileQuery.fetchLimit = Self.maximumAudioCaptureFiles + 1
        let files = try modelContext.fetch(fileQuery)
        guard files.count <= Self.maximumAudioCaptureFiles else { throw StoreError.audioCaptureLimitExceeded }
        guard files.allSatisfy({ $0.kindValue != nil }) else { throw StoreError.audioCaptureInvalidMetadata }
        try AudioCaptureMetadata.validateScalarStrings(model, files: files)
        // SwiftData exposes .codable only AFTER decoding. This cannot bound its initial decode
        // allocation/latency. Bound our subsequent traversal/encoding before any cloning.
        let media = model.media
        // A selected podcast episode has one source, not the podcast's entire episode array.
        if key.episodeId == nil, model.mediaTypeValue == .book,
            media.audioTracks.count > Self.maximumAudioCaptureTracks
        {
            throw StoreError.audioCaptureTrackLimitExceeded
        }
        try AudioCaptureMetadata.validate(media)
        let item = LocalLibraryItemDTO(
            id: model.id, serverConnectionID: model.serverConnectionID, serverAddress: model.serverAddress,
            serverUserId: model.serverUserId, libraryItemId: model.libraryItemId, libraryId: model.libraryId,
            mediaType: model.mediaTypeValue, title: model.title, authorName: model.authorName,
            relativeDirectory: model.relativeDirectory, coverRelativePath: model.coverRelativePath,
            coverUpdatedAt: model.coverUpdatedAt, addedAt: model.addedAt, updatedAt: model.updatedAt,
            media: media,
            files: files.map(LocalFileDTO.init).sorted {
                ($0.trackIndex ?? .max) != ($1.trackIndex ?? .max)
                    ? ($0.trackIndex ?? .max) < ($1.trackIndex ?? .max) : $0.relativePath < $1.relativePath
            })
        return try perform(item)
    }

    /// Every local item, most recently added first.
    public func allItems() throws -> [LocalLibraryItemDTO] {
        try fetchItems(FetchDescriptor<LocalLibraryItem>())
    }

    public func items(serverConnectionID: UUID) throws -> [LocalLibraryItemDTO] {
        try fetchItems(FetchDescriptor(predicate: #Predicate { $0.serverConnectionID == serverConnectionID }))
    }

    /// The connection's items, most recently added first: the current ones right away, then a new
    /// snapshot after every write to the store. Only the newest unread snapshot is buffered. The
    /// stream ends when the caller stops iterating it.
    public func updates(serverConnectionID: UUID) throws -> AsyncStream<[LocalLibraryItemDTO]> {
        let initial = try items(serverConnectionID: serverConnectionID)
        let (stream, continuation) = AsyncStream.makeStream(
            of: [LocalLibraryItemDTO].self, bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        observers[id] = Observer(serverConnectionID: serverConnectionID, continuation: continuation)
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeObserver(id) }
        }
        continuation.yield(initial)
        return stream
    }

    /// The number of open ``updates(serverConnectionID:)`` streams (tests only).
    var observerCount: Int { observers.count }

    /// Records a refreshed cover (ADR 0005). Returns `false` when the item doesn't exist.
    @discardableResult
    public func updateCover(
        itemID: UUID,
        relativePath: String?,
        updatedAt: Date?,
        now: Date = .now
    ) throws -> Bool {
        defer { notifyObservers() }
        return try commit {
            guard let item = try fetchItem(id: itemID) else { return false }
            item.coverRelativePath = relativePath
            item.coverUpdatedAt = updatedAt
            item.updatedAt = now
            return true
        }
    }

    /// Makes `relativePath` the item's cover, with `updatedAt` when known, unless the item has
    /// a cover: checked and set in one transaction, so a cover a finalised download gave it
    /// meanwhile is kept. Returns `false` when it has one or the item doesn't exist.
    @discardableResult
    public func setCoverIfMissing(
        itemID: UUID, relativePath: String, updatedAt: Date?, now: Date = .now
    ) throws -> Bool {
        defer { notifyObservers() }
        return try commit {
            guard let item = try fetchItem(id: itemID) else { return false }
            return Self.setCoverIfMissing(item, relativePath: relativePath, updatedAt: updatedAt, now: now)
        }
    }

    @discardableResult
    private static func setCoverIfMissing(
        _ item: LocalLibraryItem, relativePath: String?, updatedAt: Date?, now: Date
    ) -> Bool {
        guard item.coverRelativePath == nil else { return false }
        item.coverRelativePath = relativePath
        if let updatedAt { item.coverUpdatedAt = updatedAt }
        item.updatedAt = now
        return true
    }

    /// Removes one downloaded podcast episode, its files and its snapshot entry, in one
    /// transaction. Returns the deleted files, so the caller can remove them from disk, and
    /// whether the item is now empty, so the caller can delete it; `nil` when the item doesn't
    /// exist. With `deletingEmptyItem`, an item left without files is deleted in the same
    /// transaction, and returned: an episode saved into it meanwhile (a download finalised by
    /// ``upsertFromDownload(_:coverUpdatedAt:now:)``) either keeps it or comes after, as a new item.
    /// The episode's downloads go in the same transaction (``EpisodeDeletion/discardedRecords``),
    /// as ``deleteItemDiscardingCompletions(id:)`` explains.
    @discardableResult
    public func deleteEpisode(
        itemID: UUID, episodeId: String, deletingEmptyItem: Bool = false, now: Date = .now
    ) throws -> EpisodeDeletion? {
        guard sharesDownloads else { throw StoreError.downloadsNotShared }
        defer { notifyObservers() }
        return try commit {
            guard let item = try fetchItem(id: itemID) else { return nil }
            let removed = item.files.filter { $0.episodeId == episodeId }
            let deleted = removed.map(LocalFileDTO.init)
            for file in removed {
                modelContext.delete(file)
            }
            item.files.removeAll { $0.episodeId == episodeId }
            item.media.episodes.removeAll { $0.id == episodeId }
            item.updatedAt = now
            let connectionID = item.serverConnectionID
            let libraryItemId = item.libraryItemId
            var deletion = EpisodeDeletion(removedFiles: deleted, itemIsEmpty: item.files.isEmpty)
            if !removed.isEmpty {
                let key = MediaKey(
                    serverConnectionID: connectionID, libraryItemId: libraryItemId, episodeId: episodeId)
                deletion.discardedRecords = try discardRecords(
                    connectionID: connectionID, libraryItemId: libraryItemId
                ) { $0.key == key }
            }
            if deletingEmptyItem, deletion.itemIsEmpty {
                deletion.deletedItem = LocalLibraryItemDTO(item)
                modelContext.delete(item)
            }
            try willSave?()
            return deletion
        }
    }

    /// Deletes the item and, by cascade, its files. Returns what was deleted so the caller can
    /// remove the files from disk and detach progress (`LocalProgressStore`), or `nil` when it
    /// doesn't exist. Throws ``StoreError/downloadsNotShared`` without the shared executor, as
    /// ``deleteItemDiscardingCompletions(id:)`` does.
    @discardableResult
    public func deleteItem(id: UUID) throws -> LocalLibraryItemDTO? {
        try deleteItemDiscardingCompletions(id: id)?.item
    }

    /// ``deleteItem(id:)``, which in the same transaction deletes the downloads of the media the
    /// item holds (its book, or each of its episodes), complete or not (#826): a replacement
    /// under way is cancelled, so its late transfers can't bring the media back, and a
    /// complete record that wasn't handed over can't make the item again. Downloads are matched
    /// by what they are, not by when they were created; the caller stops their transfers (see
    /// `DownloadManager.deleteLocalItem(id:)`). A download of other media (an episode the item
    /// doesn't hold) or a cover-only one stays, as does a download requested after this
    /// transaction, since it is a new record. Without the shared executor a download saved by
    /// another context between this read and its save would be lost, so a store made without
    /// it throws ``StoreError/downloadsNotShared``.
    public func deleteItemDiscardingCompletions(id: UUID) throws -> ItemDeletion? {
        guard sharesDownloads else { throw StoreError.downloadsNotShared }
        defer { notifyObservers() }
        return try commit {
            guard let item = try fetchItem(id: id) else { return nil }
            let deleted = LocalLibraryItemDTO(item)
            let discarded = try discardRecords(
                connectionID: item.serverConnectionID, libraryItemId: item.libraryItemId
            ) { !$0.isCoverOnly && Self.holds(deleted, mediaOf: $0.key) }
            modelContext.delete(item)
            try willSave?()
            return ItemDeletion(item: deleted, discardedRecords: discarded)
        }
    }

    /// Deletes, in the caller's transaction, the item's download records that `matching` picks.
    private func discardRecords(
        connectionID: UUID, libraryItemId: String, matching: (DownloadRecordDTO) -> Bool
    ) throws -> [DownloadRecordDTO] {
        let models = try modelContext.fetch(
            FetchDescriptor<DownloadRecord>(
                predicate: #Predicate { $0.serverConnectionID == connectionID && $0.libraryItemId == libraryItemId }))
        var discarded: [DownloadRecordDTO] = []
        for model in models {
            let record = DownloadRecordDTO(model)
            guard matching(record) else { continue }
            discarded.append(record)
            modelContext.delete(model)
        }
        return discarded.sorted { $0.id.uuidString < $1.id.uuidString }
    }

    // MARK: - Private

    /// Whether `item` has the downloaded media of `key`: its episode's files, or a book's.
    private static func holds(_ item: LocalLibraryItemDTO, mediaOf key: MediaKey) -> Bool {
        if let episodeId = key.episodeId { return item.files.contains { $0.episodeId == episodeId } }
        return item.files.contains { $0.kind == .audio || $0.kind == .ebook }
    }

    private func notifyObservers() {
        guard !observers.isEmpty else { return }
        var snapshots: [UUID: [LocalLibraryItemDTO]] = [:]
        for observer in observers.values {
            let connectionID = observer.serverConnectionID
            if snapshots[connectionID] == nil {
                do {
                    snapshots[connectionID] = try items(serverConnectionID: connectionID)
                } catch {
                    Log.data.error(
                        "Couldn't read downloaded items: \(Log.redact(error.localizedDescription), privacy: .public)")
                    continue
                }
            }
            if let snapshot = snapshots[connectionID] { observer.continuation.yield(snapshot) }
        }
    }

    private func removeObserver(_ id: UUID) {
        observers[id] = nil
    }

    /// The file for an audio or ebook part. An episode download's files always carry its
    /// episode id, even when the part doesn't. Its size is the completed part's `bytesWritten`,
    /// the final size `DownloadStore.completePart(partID:finalBytes:now:)` recorded.
    private static func file(from part: DownloadPartDTO, episodeId: String?) -> LocalFileDTO? {
        let kind: LocalFileKind
        switch part.kind {
        case .audio: kind = .audio
        case .ebook: kind = .ebook
        case .cover: return nil
        }
        return LocalFileDTO(
            kind: kind,
            relativePath: part.destinationRelativePath,
            filename: part.filename,
            mimeType: part.mimeType,
            size: part.bytesWritten,
            serverIno: part.serverIno,
            trackIndex: part.trackIndex,
            episodeId: part.episodeId ?? episodeId
        )
    }

    private static func makeModel(_ file: LocalFileDTO) -> LocalFile {
        LocalFile(
            id: file.id,
            kind: file.kind,
            relativePath: file.relativePath,
            filename: file.filename,
            mimeType: file.mimeType,
            size: file.size,
            serverIno: file.serverIno,
            trackIndex: file.trackIndex,
            episodeId: file.episodeId
        )
    }

    /// A book download replaces the snapshot; a podcast episode download replaces the metadata and
    /// adds (or replaces) its episodes, keeping the episodes downloaded earlier.
    private static func merging(
        _ downloaded: LocalMediaSnapshot,
        into existing: LocalMediaSnapshot,
        episodeId: String?
    ) -> LocalMediaSnapshot {
        guard episodeId != nil else { return downloaded }
        var merged = downloaded
        merged.coverUpdatedAt = downloaded.coverUpdatedAt ?? existing.coverUpdatedAt
        let newIDs = Set(downloaded.episodes.map(\.id))
        merged.episodes = existing.episodes.filter { !newIDs.contains($0.id) } + downloaded.episodes
        return merged
    }

    /// Updates files with the same relative path in place, inserts new ones, and deletes the
    /// download's old files (same `episodeId`) that it no longer has. Runs inside the caller's
    /// ``commit(_:)`` transaction.
    private func reconcileFiles(of item: LocalLibraryItem, with files: [LocalFileDTO], episodeId: String?) {
        let wantedPaths = Set(files.map(\.relativePath))
        var kept: [LocalFile] = []
        var byPath: [String: LocalFile] = [:]
        for file in item.files {
            if wantedPaths.contains(file.relativePath), byPath[file.relativePath] == nil {
                byPath[file.relativePath] = file
            } else if file.episodeId == episodeId || wantedPaths.contains(file.relativePath) {
                modelContext.delete(file)
            } else {
                kept.append(file)
            }
        }
        for file in files {
            if let existing = byPath[file.relativePath] {
                existing.kind = file.kind.rawValue
                existing.filename = file.filename
                existing.mimeType = file.mimeType
                existing.size = file.size
                existing.serverIno = file.serverIno
                existing.trackIndex = file.trackIndex
                existing.episodeId = file.episodeId
                kept.append(existing)
            } else {
                kept.append(Self.makeModel(file))
            }
        }
        item.files = kept
    }

    private func fetchItems(_ descriptor: FetchDescriptor<LocalLibraryItem>) throws -> [LocalLibraryItemDTO] {
        var descriptor = descriptor
        descriptor.sortBy = [SortDescriptor(\.addedAt, order: .reverse), SortDescriptor(\.libraryItemId)]
        descriptor.relationshipKeyPathsForPrefetching = [\.files]
        return try modelContext.fetch(descriptor).map(LocalLibraryItemDTO.init)
    }

    private func fetchItem(id: UUID) throws -> LocalLibraryItem? {
        var descriptor = FetchDescriptor<LocalLibraryItem>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try modelContext.fetch(descriptor).first
    }

    private func fetchItem(serverConnectionID: UUID, libraryItemId: String) throws -> LocalLibraryItem? {
        var descriptor = FetchDescriptor<LocalLibraryItem>(
            predicate: #Predicate { $0.serverConnectionID == serverConnectionID && $0.libraryItemId == libraryItemId }
        )
        descriptor.fetchLimit = 1
        return try modelContext.fetch(descriptor).first
    }

    /// Reads (never writes) the connection, owned by `ServerConnectionStore`.
    private func fetchConnection(id: UUID) throws -> ServerConnectionRecord? {
        var descriptor = FetchDescriptor<ServerConnectionRecord>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try modelContext.fetch(descriptor).first
    }
}

/// A bounded preflight of already-decoded metadata, NOT a bound on SwiftData's decoding.
/// Structural charges are lower bounds on their JSON representation, so subsequent encoding
/// has bounded input counts/strings; only the actual encoder decides the accepted byte size.
private struct AudioCaptureMetadata {
    var remaining = LocalItemStore.maximumAudioCaptureMetadataBytes

    static func validate(_ media: LocalMediaSnapshot) throws {
        var budget = Self()
        try budget.strings([
            media.metadata.title, media.metadata.subtitle, media.metadata.description, media.metadata.publishedYear,
        ])
        try budget.elements(media.metadata.authors.count, minimumBytes: 2)
        for author in media.metadata.authors { try budget.string(author) }
        try budget.elements(media.metadata.narrators.count, minimumBytes: 2)
        for narrator in media.metadata.narrators { try budget.string(narrator) }
        try budget.elements(media.metadata.series.count, minimumBytes: 8)
        for series in media.metadata.series { try budget.strings([series.name, series.sequence]) }
        try budget.chapters(media.chapters)
        try budget.elements(media.audioTracks.count, minimumBytes: 16)
        for track in media.audioTracks { try budget.track(track) }
        if let ebook = media.ebookFile { try budget.strings([ebook.ino, ebook.filename, ebook.format]) }
        try budget.elements(media.episodes.count, minimumBytes: 16)
        for episode in media.episodes {
            try budget.strings([episode.id, episode.title, episode.season, episode.episode])
            try budget.chapters(episode.chapters)
            if let track = episode.track { try budget.track(track) }
        }
        let encoded: Data
        do { encoded = try JSONEncoder().encode(media) } catch {
            throw LocalItemStore.StoreError.audioCaptureInvalidMetadata
        }
        guard encoded.count <= LocalItemStore.maximumAudioCaptureMetadataBytes else {
            throw LocalItemStore.StoreError.audioCaptureLimitExceeded
        }
    }

    static func validateScalarStrings(_ item: LocalLibraryItem, files: [LocalFile]) throws {
        var budget = Self()
        try budget.strings([
            item.serverAddress, item.serverUserId, item.libraryItemId, item.libraryId,
            item.title, item.authorName, item.relativeDirectory, item.coverRelativePath,
        ])
        for file in files {
            try budget.strings([file.relativePath, file.filename, file.mimeType, file.serverIno, file.episodeId])
        }
    }

    private mutating func elements(_ count: Int, minimumBytes: Int) throws {
        guard count <= remaining / minimumBytes else { throw LocalItemStore.StoreError.audioCaptureLimitExceeded }
        remaining -= count * minimumBytes
    }

    private mutating func string(_ value: String) throws {
        for _ in value.utf8 {
            guard remaining > 0 else { throw LocalItemStore.StoreError.audioCaptureLimitExceeded }
            remaining -= 1
        }
    }

    private mutating func strings(_ values: [String?]) throws {
        for value in values { if let value { try string(value) } }
    }

    private mutating func chapters(_ chapters: [LocalMediaSnapshot.Chapter]) throws {
        try elements(chapters.count, minimumBytes: 16)
        for chapter in chapters { try string(chapter.title) }
    }

    private mutating func track(_ track: LocalMediaSnapshot.AudioTrack) throws {
        try strings([track.title, track.mimeType, track.ino])
    }
}
