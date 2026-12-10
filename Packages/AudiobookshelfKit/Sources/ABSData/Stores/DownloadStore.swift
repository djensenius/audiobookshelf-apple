import ABSCore
import Foundation
import SwiftData

/// The writer of `DownloadRecord` and `DownloadPart` (ADR 0003), apart from the transactions a
/// `LocalItemStore` made with `init(sharingWith:)` runs in this store's context, on its
/// executor (#835): a hand-off (`handOff(recordID:now:)`) makes a completed download's item and
/// deletes its record, and a deletion of an item or episode deletes its downloads (#826).
///
/// It never writes `LocalLibraryItem` or `LocalFile`.
@ModelActor public actor DownloadStore: StoreActor {
    public enum StoreError: Error, Equatable {
        /// The record's server connection doesn't exist (it was removed).
        case connectionNotFound(UUID)
        /// The record's `id` already belongs to the record for another key.
        case recordIDConflict(UUID)
        /// A part's `id` already belongs to another record's part, or appears twice.
        case partIDConflict(UUID)
        /// `.completed` was passed to `setPartState`; a completion must carry the file's final
        /// size, so it goes through ``DownloadStore/completePart(partID:finalBytes:now:)``.
        case completionNeedsFinalBytes
    }

    /// What ``upsertRecord(_:now:)`` saved and removed.
    public struct UpsertResult: Sendable, Equatable {
        public var record: DownloadRecordDTO
        /// Existing parts the new record no longer has, now deleted; the caller removes the
        /// resume-data blobs of those with `hasResumeData`.
        public var removedParts: [DownloadPartDTO]
    }

    /// What ``deleteUnfinishedRecord(_:)`` did.
    public enum UnfinishedRecordDeletion: Sendable, Equatable {
        /// The record and its parts were deleted.
        case deleted(DownloadRecordDTO)
        /// Every part has completed, so the record was kept: the engine is finalising it.
        case complete
        case notFound
    }

    /// What ``startPart(partID:expecting:attempt:now:)`` did.
    public enum PartStart: Sendable, Equatable {
        /// The part wasn't started (see ``DownloadStore/beginRunning(partID:expecting:attempt:now:)``).
        case refused
        /// The part is running; its record was already `.downloading`.
        case started
        /// The part is running, and its record `recordID` moved from `.queued` to `.downloading`.
        case startedRecord(UUID)
    }

    /// The transfer a start is for (`DownloadPart.attemptID`).
    public enum PartAttempt: Sendable, Equatable {
        /// A new transfer: the part records its ID.
        case begin(UUID)
        /// A transfer that survived a relaunch: refused unless the part records its ID, so a
        /// stale or legacy transfer can't take over the part.
        case adopt(UUID)
    }

    var pendingCommitFailure: (any Error)?
    /// A test seam: when set, the next ``part(id:)`` fails with this error.
    var pendingPartReadFailure: (any Error)?

    /// Creates the record for `record.key`, or reconciles the existing one in place, keeping its
    /// `id` and `createdAt`, in one transaction. Parts are matched by `id`: existing ones are
    /// overwritten from the DTO, new ones inserted and missing ones deleted. This whole-DTO write
    /// is only for creating and reconciling a download; the engine's updates go through
    /// ``beginRunning(partID:expecting:attempt:now:)``,
    /// ``updateProgress(partID:bytesWritten:expectedBytes:now:)``,
    /// ``setPartState(_:partID:taskIdentifier:error:hasResumeData:retryCount:requeue:now:)`` and
    /// ``completePart(partID:finalBytes:now:)``. A part passed here as `.completed` must carry its
    /// final size in `bytesWritten`.
    ///
    /// - Throws: ``StoreError/connectionNotFound(_:)`` when the connection doesn't exist, which
    ///   resolves a download racing the connection's removal (see
    ///   `ServerConnectionStore.remove(id:now:)`); ``StoreError/recordIDConflict(_:)`` or
    ///   ``StoreError/partIDConflict(_:)`` instead of letting `#Unique` merge another record's
    ///   rows.
    @discardableResult
    public func upsertRecord(_ record: DownloadRecordDTO, now: Date = .now) throws -> UpsertResult {
        try commit {
            let connectionID = record.key.serverConnectionID
            var connection = FetchDescriptor<ServerConnectionRecord>(predicate: #Predicate { $0.id == connectionID })
            connection.fetchLimit = 1
            guard try modelContext.fetchCount(connection) > 0 else {
                throw StoreError.connectionNotFound(connectionID)
            }
            let existing = try fetchRecord(key: record.key)
            if existing == nil, try fetchRecord(id: record.id) != nil {
                throw StoreError.recordIDConflict(record.id)
            }
            try checkPartIDs(record.parts.map(\.id), owner: existing?.id)

            let model: DownloadRecord
            var removed: [DownloadPartDTO] = []
            if let existing {
                model = existing
                model.libraryId = record.libraryId
                model.mediaType = record.mediaType.rawValue
                model.title = record.title
                model.state = record.state.rawValue
                model.relativeDirectory = record.relativeDirectory
                model.media = record.media
                let wanted = Set(record.parts.map(\.id))
                for part in model.parts where !wanted.contains(part.id) {
                    removed.append(DownloadPartDTO(part))
                    modelContext.delete(part)
                }
                let existingParts = Dictionary(
                    model.parts.filter { wanted.contains($0.id) }.map { ($0.id, $0) },
                    uniquingKeysWith: { first, _ in first }
                )
                model.parts = record.parts.map { part in
                    guard let existingPart = existingParts[part.id] else { return part.makeModel() }
                    part.apply(to: existingPart)
                    return existingPart
                }
            } else {
                model = insertModel(record, now: now)
            }
            model.updatedAt = now
            return UpsertResult(
                record: DownloadRecordDTO(model), removedParts: removed.sorted(by: DownloadPartDTO.precedes))
        }
    }

    /// Saves a new record unless its connection is signed out or disconnected, or a record with
    /// its key or `id` exists. For downloads nobody asked for (a cover fetched again), which
    /// mustn't replace a record or start after a sign-out. The checks and the insert are one
    /// transaction of this context only: a sign-out or connection removal saved from another
    /// context at the same time can still miss it (best effort); the `DownloadJanitor` purges
    /// such an orphan with the connection's other records.
    ///
    /// - Returns: the saved record, or `nil` without writing.
    /// - Throws: ``StoreError/connectionNotFound(_:)`` when the connection doesn't exist, or
    ///   ``StoreError/partIDConflict(_:)`` when a part's `id` is taken.
    public func insertRecordIfSignedIn(_ record: DownloadRecordDTO, now: Date = .now) throws -> DownloadRecordDTO? {
        try commit {
            guard try fetchIsSignedIn(record.key.serverConnectionID),
                try fetchRecord(key: record.key) == nil, try fetchRecord(id: record.id) == nil
            else { return nil }
            try checkPartIDs(record.parts.map(\.id), owner: nil)
            let model = insertModel(record, now: now)
            model.updatedAt = now
            return DownloadRecordDTO(model)
        }
    }

    /// Whether the connection is neither signed out nor disconnected.
    /// - Throws: ``StoreError/connectionNotFound(_:)`` when the connection doesn't exist.
    public func isSignedIn(serverConnectionID: UUID) throws -> Bool {
        try fetchIsSignedIn(serverConnectionID)
    }

    private func fetchIsSignedIn(_ connectionID: UUID) throws -> Bool {
        var descriptor = FetchDescriptor<ServerConnectionRecord>(predicate: #Predicate { $0.id == connectionID })
        descriptor.fetchLimit = 1
        guard let connection = try modelContext.fetch(descriptor).first else {
            throw StoreError.connectionNotFound(connectionID)
        }
        return !connection.isDisconnected && connection.signedOutAt == nil
    }

    public func record(id: UUID) throws -> DownloadRecordDTO? {
        try fetchRecord(id: id).map(DownloadRecordDTO.init)
    }

    public func record(key: MediaKey) throws -> DownloadRecordDTO? {
        try fetchRecord(key: key).map(DownloadRecordDTO.init)
    }

    /// Every record, oldest first (the download queue order).
    public func allRecords() throws -> [DownloadRecordDTO] {
        try fetchRecords(FetchDescriptor<DownloadRecord>())
    }

    public func records(state: DownloadState) throws -> [DownloadRecordDTO] {
        let raw = state.rawValue
        return try fetchRecords(FetchDescriptor(predicate: #Predicate { $0.state == raw }))
    }

    public func records(serverConnectionID: UUID) throws -> [DownloadRecordDTO] {
        try fetchRecords(FetchDescriptor(predicate: #Predicate { $0.serverConnectionID == serverConnectionID }))
    }

    /// Records whose parts have all completed. At launch these are handed over
    /// (`LocalItemStore.handOff(recordID:now:)`), as their completion would have been.
    public func completedRecords() throws -> [DownloadRecordDTO] {
        let completed = DownloadPartState.completed.rawValue
        return try fetchRecords(
            FetchDescriptor(
                predicate: #Predicate { record in
                    !record.parts.isEmpty && !record.parts.contains { $0.state != completed }
                }
            )
        ).filter { !$0.isLegacy }
    }

    /// Resets every record an earlier build wrote (`DownloadRecord.storeVersion` is `nil`) to
    /// download again, in one write (#835): that build kept no record of which transfer moved a
    /// file, so its state is unknown. Each part is queued without progress, retries, error,
    /// resume data, task or attempt, so no surviving transfer is adopted for it and its files
    /// are replaced in place, never deleted. A downloading record is queued; a queued, paused or
    /// failed one keeps its state, so one the listener stopped waits to be resumed or retried.
    /// The record then counts as current. Repeating it changes nothing.
    ///
    /// - Returns: the IDs of the records reset.
    @discardableResult
    public func resetLegacyRecords(now: Date = .now) throws -> [UUID] {
        // Read in the same actor turn as the write; with nothing to reset there is no write.
        let models = try modelContext.fetch(
            FetchDescriptor<DownloadRecord>(predicate: #Predicate { $0.storeVersion == nil }))
        guard !models.isEmpty else { return [] }
        return try commit {
            for model in models {
                for part in model.parts {
                    part.state = DownloadPartState.queued.rawValue
                    part.bytesWritten = 0
                    part.retryCount = 0
                    part.lastError = nil
                    part.lastErrorCode = nil
                    part.hasResumeData = false
                    part.taskIdentifier = nil
                    part.attemptID = nil
                }
                switch model.stateValue {
                case .queued, .paused, .failed: break
                case .downloading, nil: model.state = DownloadState.queued.rawValue
                }
                model.storeVersion = 2
                model.updatedAt = now
            }
            return models.map(\.id).sorted { $0.uuidString < $1.uuidString }
        }
    }

    public func part(id: UUID) throws -> DownloadPartDTO? {
        if let failure = pendingPartReadFailure {
            pendingPartReadFailure = nil
            throw failure
        }
        return try fetchPart(id: id).map(DownloadPartDTO.init)
    }

    /// Makes the next ``part(id:)`` fail with `error` (tests only).
    func failNextPartRead(with error: any Error) {
        pendingPartReadFailure = error
    }

    /// The part whose task has `taskIdentifier`; a lookup cache only, the task's
    /// `taskDescription` (the part's `id`) is authoritative.
    ///
    /// ``setPartState(_:partID:taskIdentifier:error:hasResumeData:retryCount:requeue:now:)`` keeps the
    /// identifier unique, but a reconciling ``upsertRecord(_:now:)`` can repeat a stale one; then
    /// the part whose record was updated most recently wins.
    public func part(taskIdentifier: Int) throws -> DownloadPartDTO? {
        try fetchParts(taskIdentifier: taskIdentifier)
            .max { ($0.record?.updatedAt ?? .distantPast) < ($1.record?.updatedAt ?? .distantPast) }
            .map(DownloadPartDTO.init)
    }

    /// Records a part's progress; never changes its state. Returns `false` without writing when
    /// the part doesn't exist or is `.completed`: a late, throttled write must not lower the
    /// byte counts of a finished file, which `LocalItemStore` uses for its size. With an
    /// `attemptID`, it also refuses unless that is still the part's current transfer
    /// (`DownloadPart.attemptID`), so a superseded transfer can't overwrite the current one's
    /// progress (#835).
    @discardableResult
    public func updateProgress(
        partID: UUID, attemptID: UUID? = nil, bytesWritten: Int64, expectedBytes: Int64, now: Date = .now
    ) throws -> Bool {
        try commit {
            guard let part = try fetchPart(id: partID), part.record?.storeVersion != nil,
                part.stateValue != .completed, attemptID == nil || part.attemptID == attemptID
            else { return false }
            part.bytesWritten = bytesWritten
            part.expectedBytes = expectedBytes
            part.record?.updatedAt = now
            return true
        }
    }

    /// Moves a part to `state` with its task and error, keeping its progress.
    ///
    /// `.completed` is final: leaving it needs `requeue` (an explicit re-download), so a late
    /// update from a stale task can't undo a completion. Entering it goes through
    /// ``completePart(partID:finalBytes:now:)``, which records the final size. Moving to
    /// `.failed` counts a retry unless `retryCount` is supplied, in which case that count is
    /// saved with the state.
    /// `taskIdentifier` is set as given (`nil` clears it) and cleared from any other part that
    /// still has it, as task identifiers restart with each session. `error` becomes `lastError`
    /// (`nil` clears it), and `errorCode` (a `DownloadFailureCode` raw value) becomes
    /// `lastErrorCode` in the same write (`nil` clears it), so a stored failure never lacks the
    /// code it was saved with. `hasResumeData` is kept when `nil`.
    ///
    /// - Returns: `false` when the part doesn't exist or the change was refused.
    /// - Throws: ``StoreError/completionNeedsFinalBytes`` when `state` is `.completed`.
    @discardableResult
    public func setPartState(
        _ state: DownloadPartState,
        partID: UUID,
        taskIdentifier: Int?,
        error: String? = nil,
        errorCode: String? = nil,
        hasResumeData: Bool? = nil,
        retryCount: Int? = nil,
        requeue: Bool = false,
        now: Date = .now
    ) throws -> Bool {
        guard state != .completed else { throw StoreError.completionNeedsFinalBytes }
        return try commit {
            guard let part = try fetchPart(id: partID), part.record?.storeVersion != nil else { return false }
            if part.stateValue == .completed, !requeue { return false }
            if let taskIdentifier {
                for other in try fetchParts(taskIdentifier: taskIdentifier) where other.id != partID {
                    other.taskIdentifier = nil
                }
            }
            if let retryCount {
                part.retryCount = retryCount
            } else if state == .failed, part.stateValue != .failed {
                part.retryCount += 1
            }
            part.state = state.rawValue
            part.taskIdentifier = taskIdentifier
            part.lastError = error
            part.lastErrorCode = errorCode
            if let hasResumeData { part.hasResumeData = hasResumeData }
            part.record?.updatedAt = now
            return true
        }
    }

    /// Starts a part, in one write: moves it from one of `expecting` to `.running`, and its
    /// record from `.queued` to `.downloading`. The engine creates a transfer only when this
    /// returns `true`, so a launch from a stale read can't restart a part that has since
    /// completed, been stopped, failed for good or been deleted. The compare-and-set only holds
    /// when the engine and the app share one `DownloadStore` actor.
    ///
    /// `expecting` is the states the caller may start the part from: `.queued`, and `.failed`
    /// for a retry. The change is refused when the part or its record doesn't exist, the part
    /// is in another state or `.completed` (even if `expecting` has it), or the record is
    /// `.paused` (stopped) or `.failed` (failed for good). The task identifier and error are
    /// cleared; the caller records the new task's identifier with
    /// ``setPartState(_:partID:taskIdentifier:error:hasResumeData:retryCount:requeue:now:)``. Progress, the
    /// retry count and the resume-data flag are kept.
    ///
    /// - Returns: whether the part was started.
    public func beginRunning(
        partID: UUID, expecting: Set<DownloadPartState>, attempt: PartAttempt? = nil, now: Date = .now
    ) throws -> Bool {
        try startPart(partID: partID, expecting: expecting, attempt: attempt, now: now) != .refused
    }

    /// ``beginRunning(partID:expecting:attempt:now:)``, telling whether it moved the record from
    /// `.queued` to `.downloading`, so the engine can report that change once. With `attempt`,
    /// the same write records a new transfer's ID, or refuses a surviving transfer of another
    /// attempt (``PartAttempt``); without it, the attempt isn't checked or changed.
    public func startPart(
        partID: UUID, expecting: Set<DownloadPartState>, attempt: PartAttempt? = nil, now: Date = .now
    ) throws -> PartStart {
        try commit {
            guard let part = try fetchPart(id: partID), let record = part.record, record.storeVersion != nil,
                let state = part.stateValue,
                state != .completed, expecting.contains(state)
            else { return .refused }
            if case .adopt(let attemptID) = attempt, part.attemptID != attemptID { return .refused }
            let start: PartStart
            switch record.stateValue {
            case .queued:
                record.state = DownloadState.downloading.rawValue
                start = .startedRecord(record.id)
            case .downloading: start = .started
            case .paused, .failed, nil: return .refused
            }
            part.state = DownloadPartState.running.rawValue
            part.taskIdentifier = nil
            part.lastError = nil
            part.lastErrorCode = nil
            if case .begin(let attemptID) = attempt { part.attemptID = attemptID }
            record.updatedAt = now
            return start
        }
    }

    /// Queues a part again, in one write, only while it is in one of `expecting`: the engine
    /// queues a part it read as `.running` without a transfer, and must not overwrite a state
    /// written since (a part that failed for good, say). The change is refused when the part
    /// doesn't exist, is in another state, or is `.completed` (even if `expecting` has it; see
    /// ``setPartState(_:partID:taskIdentifier:error:hasResumeData:retryCount:requeue:now:)``). The task
    /// identifier and error are cleared; progress, the retry count and the resume-data flag
    /// are kept.
    ///
    /// - Returns: whether the part was queued.
    @discardableResult
    public func queuePart(partID: UUID, expecting: Set<DownloadPartState>, now: Date = .now) throws -> Bool {
        try commit {
            guard let part = try fetchPart(id: partID), part.record?.storeVersion != nil,
                let state = part.stateValue, state != .completed,
                expecting.contains(state)
            else { return false }
            part.state = DownloadPartState.queued.rawValue
            part.taskIdentifier = nil
            part.lastError = nil
            part.lastErrorCode = nil
            part.record?.updatedAt = now
            return true
        }
    }

    /// Changes a part's resume-data flag and retry count, each when given, in one write. Its
    /// state, task identifier, error and progress are left as they are, so a change made from an
    /// older read can't undo a transition written since (a part that failed meanwhile, say).
    ///
    /// - Returns: `false` when the part doesn't exist or is `.completed`.
    @discardableResult
    public func updatePart(
        partID: UUID, hasResumeData: Bool? = nil, retryCount: Int? = nil, now: Date = .now
    ) throws -> Bool {
        try commit {
            guard let part = try fetchPart(id: partID), part.record?.storeVersion != nil,
                part.stateValue != .completed
            else { return false }
            if let hasResumeData { part.hasResumeData = hasResumeData }
            if let retryCount { part.retryCount = retryCount }
            part.record?.updatedAt = now
            return true
        }
    }

    /// Marks a part `.completed` with its final size, in one write: `bytesWritten` becomes
    /// `finalBytes`, and so does `expectedBytes` when it was unknown (≤ 0, as
    /// `NSURLSessionTransferSizeUnknown`). `finalBytes` is authoritative, even below the last
    /// progress (a throttled write may not have landed), and
    /// ``updateProgress(partID:bytesWritten:expectedBytes:now:)`` can't change it afterwards.
    /// The engine takes it from the file it moved in `didFinishDownloadingTo` (its size, or the
    /// task's `countOfBytesReceived`).
    ///
    /// The task identifier, error and resume-data flag are cleared; the caller deletes the part's
    /// resume-data blob, if any. Completing an already completed part records the new size.
    ///
    /// - Returns: `false` when the part doesn't exist.
    @discardableResult
    public func completePart(partID: UUID, finalBytes: Int64, now: Date = .now) throws -> Bool {
        try commit {
            guard let part = try fetchPart(id: partID), part.record?.storeVersion != nil else { return false }
            Self.markCompleted(part, finalBytes: finalBytes, now: now)
            return true
        }
    }

    /// ``completePart(partID:finalBytes:now:)`` for a file of transfer `attemptID`, which
    /// `publishing` moves into place in the completion's write, before its save (#835): only
    /// while the part, of a record a current build wrote, hasn't completed and `attemptID` is
    /// still its current transfer (`DownloadPart.attemptID`). A stale or legacy transfer's file,
    /// or one whose part was deleted or replaced meanwhile (by the shared executor's deletions
    /// of `LocalItemStore`), is never published. The move and the save aren't one atomic step:
    /// a failed save rolls back the store but not the move, so publishing again after it must be
    /// harmless, and a file moved before a crash is found by the caller's next activation. An
    /// error `publishing` throws rolls the write back and is rethrown. `publishing` runs on this
    /// store's executor, which `LocalItemStore(sharingWith:)` shares, so it should be brief.
    /// `finalBytes` also becomes the part's expected size: a file of another length is the
    /// length the server declared (it changed since the download was planned). A refused
    /// transfer changes nothing, so it can't overwrite the current transfer's progress.
    ///
    /// - Returns: `false`, without publishing, when it is refused.
    @discardableResult
    public func completePart(
        partID: UUID, attemptID: UUID, finalBytes: Int64, now: Date = .now,
        publishing: @Sendable () throws -> Void
    ) throws -> Bool {
        try commit {
            guard let part = try fetchPart(id: partID), part.record?.storeVersion != nil,
                part.attemptID == attemptID, part.state != DownloadPartState.completed.rawValue
            else { return false }
            try publishing()
            part.expectedBytes = finalBytes
            Self.markCompleted(part, finalBytes: finalBytes, now: now)
            return true
        }
    }

    private static func markCompleted(_ part: DownloadPart, finalBytes: Int64, now: Date) {
        part.state = DownloadPartState.completed.rawValue
        part.bytesWritten = finalBytes
        if part.expectedBytes <= 0 { part.expectedBytes = finalBytes }
        part.taskIdentifier = nil
        part.lastError = nil
        part.lastErrorCode = nil
        part.hasResumeData = false
        part.record?.updatedAt = now
    }

    /// Sets the whole download's state. Every transition is allowed: the engine drives it
    /// (queued, downloading, paused, failed and back), and completion is not a record state but
    /// derived from the parts (``DownloadRecordDTO/isComplete``). Returns `false` when the record
    /// doesn't exist.
    @discardableResult
    public func setState(_ state: DownloadState, forRecord id: UUID, now: Date = .now) throws -> Bool {
        try commit {
            guard let model = try fetchRecord(id: id) else { return false }
            model.state = state.rawValue
            model.updatedAt = now
            return true
        }
    }

    /// Changes a record's state only while it is in one of `expecting`, so a failure cannot
    /// overwrite a concurrent pause or resume.
    @discardableResult
    public func setState(
        _ state: DownloadState, forRecord id: UUID, expecting: Set<DownloadState>, now: Date = .now
    ) throws -> Bool {
        try commit {
            guard let model = try fetchRecord(id: id),
                let current = model.stateValue, expecting.contains(current)
            else { return false }
            model.state = state.rawValue
            model.updatedAt = now
            return true
        }
    }

    /// Pauses a record in one of `expecting`, unless every part has completed and it isn't
    /// paused already: a record whose last part completed after the caller read it is left for
    /// its hand-off, which a pause would strand (#835). Completeness is checked in the same
    /// transaction as the write. Returns whether the record is now paused.
    @discardableResult
    public func pauseUnlessComplete(
        recordID id: UUID, expecting: Set<DownloadState>, now: Date = .now
    ) throws -> Bool {
        try commit {
            guard let model = try fetchRecord(id: id),
                let current = model.stateValue, expecting.contains(current),
                current == .paused || !DownloadRecordDTO(model).isComplete
            else { return false }
            model.state = DownloadState.paused.rawValue
            model.updatedAt = now
            return true
        }
    }

    /// Deletes the record and, by cascade, its parts. Returns what was deleted, so the caller can
    /// remove resume-data blobs for its parts, or `nil` when it doesn't exist.
    @discardableResult
    public func deleteRecord(_ id: UUID) throws -> DownloadRecordDTO? {
        try commit {
            guard let model = try fetchRecord(id: id) else { return nil }
            let deleted = DownloadRecordDTO(model)
            modelContext.delete(model)
            return deleted
        }
    }

    /// Deletes the record and, by cascade, its parts, in one write, unless every part has
    /// completed. Parts only ever become `.completed`, so once this deletes a record nothing can
    /// read it as complete, and one the engine already read as complete (to hand it over to a
    /// local item) is left for it to finish.
    public func deleteUnfinishedRecord(_ id: UUID) throws -> UnfinishedRecordDeletion {
        try commit {
            guard let model = try fetchRecord(id: id) else { return .notFound }
            let record = DownloadRecordDTO(model)
            if record.isComplete { return .complete }
            modelContext.delete(model)
            return .deleted(record)
        }
    }

    /// Adds a cover part to a record that has none, in one write, leaving its other parts as
    /// they are (``upsertRecord(_:now:)`` would overwrite them from the caller's read). A given
    /// `coverUpdatedAt` becomes the snapshot's ``LocalMediaSnapshot/coverUpdatedAt``, which the
    /// local item records for the cover.
    ///
    /// - Returns: `false` without writing when the record doesn't exist, already has a cover
    ///   part, or has only completed parts: the engine may be finalising it from a read without
    ///   the new part.
    /// - Throws: ``StoreError/partIDConflict(_:)`` when the part's `id` is taken.
    @discardableResult
    public func addCoverPart(
        _ part: DownloadPartDTO, coverUpdatedAt: Date?, toRecord id: UUID, now: Date = .now
    ) throws -> Bool {
        try commit {
            guard let model = try fetchRecord(id: id) else { return false }
            let record = DownloadRecordDTO(model)
            guard !record.isComplete, !record.parts.contains(where: { $0.kind == .cover }) else { return false }
            try checkPartIDs([part.id], owner: nil)
            model.parts.append(part.makeModel())
            if let coverUpdatedAt {
                var media = model.media
                media.coverUpdatedAt = coverUpdatedAt
                model.media = media
            }
            model.updatedAt = now
            return true
        }
    }

    // MARK: - Private

    /// Inserts `record` as a new model with its parts, inside the caller's ``commit(_:)``.
    private func insertModel(_ record: DownloadRecordDTO, now: Date) -> DownloadRecord {
        let model = DownloadRecord(
            id: record.id,
            key: record.key.rawValue,
            serverConnectionID: record.key.serverConnectionID,
            libraryItemId: record.key.libraryItemId,
            episodeId: record.key.episodeId,
            libraryId: record.libraryId,
            mediaType: record.mediaType,
            title: record.title,
            state: record.state,
            relativeDirectory: record.relativeDirectory,
            createdAt: now,
            media: record.media
        )
        modelContext.insert(model)
        model.parts = record.parts.map { $0.makeModel() }
        return model
    }

    private func fetchRecords(_ descriptor: FetchDescriptor<DownloadRecord>) throws -> [DownloadRecordDTO] {
        var descriptor = descriptor
        descriptor.sortBy = [SortDescriptor(\.createdAt), SortDescriptor(\.key)]
        descriptor.relationshipKeyPathsForPrefetching = [\.parts]
        return try modelContext.fetch(descriptor).map(DownloadRecordDTO.init)
    }

    private func fetchRecord(id: UUID) throws -> DownloadRecord? {
        var descriptor = FetchDescriptor<DownloadRecord>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try modelContext.fetch(descriptor).first
    }

    private func fetchRecord(key: MediaKey) throws -> DownloadRecord? {
        let raw = key.rawValue
        var descriptor = FetchDescriptor<DownloadRecord>(predicate: #Predicate { $0.key == raw })
        descriptor.fetchLimit = 1
        return try modelContext.fetch(descriptor).first
    }

    private func fetchParts(taskIdentifier: Int) throws -> [DownloadPart] {
        let value: Int? = taskIdentifier
        return try modelContext.fetch(
            FetchDescriptor<DownloadPart>(predicate: #Predicate { $0.taskIdentifier == value }))
    }

    /// Throws when a part id repeats or belongs to a part of a record other than `owner`.
    private func checkPartIDs(_ ids: [UUID], owner: UUID?) throws {
        var seen: Set<UUID> = []
        for id in ids {
            guard seen.insert(id).inserted else { throw StoreError.partIDConflict(id) }
            if let part = try fetchPart(id: id), part.record?.id != owner || owner == nil {
                throw StoreError.partIDConflict(id)
            }
        }
    }

    private func fetchPart(id: UUID) throws -> DownloadPart? {
        var descriptor = FetchDescriptor<DownloadPart>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try modelContext.fetch(descriptor).first
    }
}
