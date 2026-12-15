import ABSCore
import ABSData
import Foundation

extension DownloadManager {
    // MARK: - Control

    /// Pauses a download: its record becomes `paused` and the engine stops its transfers,
    /// keeping their resume data. Reported with ``DownloadManagerEvent/recordChanged(_:)``. The
    /// pause is the user's: a system pause of the record (``systemPauses``) no longer resumes it.
    ///
    /// - Returns: `false` when the record doesn't exist (it completed or was cancelled) or has failed.
    /// - Throws: ``DownloadManagerError/storeFailure`` when it couldn't be read or saved.
    @discardableResult
    public func pause(recordID: UUID) async throws(DownloadManagerError) -> Bool {
        try await control(recordID) { engine, recordID in
            self.systemPauses[recordID] = nil
            return try await engine.pause(recordID: recordID)
        }
    }

    /// Pauses a queued or downloading download for `owner`, as ``pause(recordID:)`` does, and
    /// records the pause as `owner`'s, for ``resume(recordID:owner:unlessQuiescedSince:)``. A
    /// record another system pause holds (a policy restart's) is taken over as it is; one the
    /// user paused, or that failed, isn't.
    ///
    /// - Returns: whether `owner` now holds the record's pause.
    /// - Throws: ``DownloadManagerError/storeFailure`` when it couldn't be read or saved.
    public func pause(recordID: UUID, owner: UUID) async throws(DownloadManagerError) -> Bool {
        guard let record = try await read({ try await self.store.record(id: recordID) }) else { return false }
        return try await holdingItem(record.key) { () async throws(DownloadManagerError) -> Bool in
            guard let current = try await read({ try await self.store.record(id: recordID) }) else { return false }
            switch current.state {
            case .queued, .downloading:
                guard try await read({ try await self.engine.pause(recordID: recordID) }) else { return false }
                await refresh(recordID, announce: true)
            case .paused where systemPauses[recordID] != nil:
                break
            case .paused, .failed:
                return false
            }
            systemPauses[recordID] = owner
            return true
        }
    }

    /// Resumes a download `owner` paused (``pause(recordID:owner:)``), as
    /// ``resume(recordID:unlessQuiescedSince:)`` does, unless the user paused it since. `owner`
    /// holds the pause until the record is resumed, so a later owned pause can take over one a
    /// quiesce kept paused. A failed resume that queued the record leaves it paused if a quiesce
    /// began since, as ``restartActiveTransfers()`` does: that quiesce passed over it.
    ///
    /// - Returns: `false` when `owner` no longer holds its pause, or it wasn't resumed.
    /// - Throws: ``DownloadManagerError/storeFailure`` when it couldn't be read or saved.
    @discardableResult
    public func resume(
        recordID: UUID, owner: UUID, unlessQuiescedSince generation: Int
    ) async throws(DownloadManagerError) -> Bool {
        guard let record = try await read({ try await self.store.record(id: recordID) }) else { return false }
        return try await holdingItem(record.key) { () async throws(DownloadManagerError) -> Bool in
            guard let current = try await read({ try await self.store.record(id: recordID) }),
                current.state == .paused, systemPauses[recordID] == owner
            else { return false }
            let resumed: Bool
            do throws(DownloadManagerError) {
                resumed = try await read {
                    try await self.engine.resume(recordID: recordID, unlessQuiescedSince: generation)
                }
            } catch {
                if await engine.hasQuiesced(connectionID: record.key.serverConnectionID, since: generation) {
                    _ = try? await read {
                        try await self.store.setState(.paused, forRecord: recordID, expecting: [.queued])
                    }
                }
                await refresh(recordID, announce: true)
                throw error
            }
            guard resumed else { return false }
            systemPauses[recordID] = nil
            await refresh(recordID, announce: true)
            return true
        }
    }

    /// Resumes a paused or failed download: its record is queued again and its parts that
    /// haven't completed start, continuing from their resume data. Reported with
    /// ``DownloadManagerEvent/recordChanged(_:)``.
    ///
    /// - Returns: `false` when the record doesn't exist (it completed or was cancelled), or
    ///   isn't paused or failed. A queued or downloading one is left alone: the engine would
    ///   queue it while its transfers run on, and ``restartActiveTransfers()`` would then skip
    ///   them.
    /// - Throws: ``DownloadManagerError/storeFailure`` when it couldn't be read or saved.
    @discardableResult
    public func resume(recordID: UUID) async throws(DownloadManagerError) -> Bool {
        try await control(recordID, from: [.paused, .failed]) { engine, recordID in
            self.systemPauses[recordID] = nil
            return try await engine.resume(recordID: recordID)
        }
    }

    /// Resumes a paused download, as ``resume(recordID:)`` does, unless a quiesce of its server
    /// is under way or began since `generation`, as
    /// ``DownloadEngine/resume(recordID:unlessQuiescedSince:)`` does.
    @discardableResult
    public func resume(recordID: UUID, unlessQuiescedSince generation: Int) async throws(DownloadManagerError) -> Bool {
        try await control(recordID, from: [.paused]) {
            try await $0.resume(recordID: $1, unlessQuiescedSince: generation)
        }
    }

    /// Retries a download that failed for good (or is paused), as ``resume(recordID:)`` does:
    /// its parts that haven't completed start again with a fresh retry budget.
    ///
    /// - Returns: `false` when the record doesn't exist (it completed or was cancelled), or
    ///   isn't paused or failed, as for ``resume(recordID:)``.
    /// - Throws: ``DownloadManagerError/storeFailure`` when it couldn't be read or saved.
    @discardableResult
    public func retry(recordID: UUID) async throws(DownloadManagerError) -> Bool {
        try await control(recordID, from: [.paused, .failed]) { engine, recordID in
            self.systemPauses[recordID] = nil
            return try await engine.resume(recordID: recordID)
        }
    }

    /// Pauses, then resumes, every `downloading` record, for a network policy that just got
    /// stricter: a transfer under way keeps the network access it started with, and resume data
    /// made under another access isn't used, so each transfer starts again under the new policy.
    /// Records that are queued, paused or failed are left alone, as is one paused or cancelled
    /// meanwhile, or one whose parts have all completed (left to be handed over); each restart is reported with ``DownloadManagerEvent/recordChanged(_:)``.
    ///
    /// The engine first reattaches to the transfers that survived a relaunch
    /// (``DownloadEngineControlling/attachSurvivingTransfers()``), so the pauses stop them too.
    ///
    /// A resume that fails is tried once more. If that fails too, the record is queued again,
    /// so it doesn't look paused by the user, and the engine starts it at its next activation.
    ///
    /// - Throws: ``DownloadManagerError/storeFailure`` at once when the engine has no session
    ///   (nothing is paused); otherwise the first one once every record was tried: the records
    ///   couldn't be read, or one couldn't be paused or resumed.
    public func restartActiveTransfers() async throws(DownloadManagerError) {
        guard await engine.attachSurvivingTransfers() else {
            Log.downloads.error("Couldn't restart downloads: the download session isn't available")
            throw .storeFailure
        }
        var firstError: DownloadManagerError?
        for record in try await read({ try await self.store.records(state: .downloading) }) {
            do throws(DownloadManagerError) {
                try await holdingItem(record.key) { () async throws(DownloadManagerError) in
                    try await restart(record.id)
                }
            } catch {
                firstError = firstError ?? error
            }
        }
        if let firstError { throw firstError }
    }

    /// Pauses, then resumes, a record that is still `downloading`, for
    /// ``restartActiveTransfers()``; its caller holds the item. A sign-out's quiesce of its
    /// server that begins meanwhile passes over it while it is paused, so then it stays paused.
    private func restart(_ recordID: UUID) async throws(DownloadManagerError) {
        let generation = await engine.quiesceGeneration()
        // Paused or cancelled by the user meanwhile: not restarted. One whose parts have all
        // completed has no transfer to restart: it is left downloading for the engine's
        // hand-off, since a pause would strand it until a resume (#835). (The engine's pause
        // refuses it too, checked in its write.)
        guard let record = try await read({ try await self.store.record(id: recordID) }),
            record.state == .downloading, !record.isComplete,
            try await read({ try await self.engine.pause(recordID: recordID) })
        else { return }
        let owner = UUID()
        systemPauses[recordID] = owner
        var failure: DownloadManagerError?
        for _ in 0..<2 {
            do throws(DownloadManagerError) {
                _ = try await read {
                    try await self.engine.resume(recordID: recordID, unlessQuiescedSince: generation)
                }
                failure = nil
                break
            } catch {
                failure = error
            }
        }
        let connectionID = record.key.serverConnectionID
        if failure != nil, await engine.hasQuiesced(connectionID: connectionID, since: generation) {
            // A guarded resume that queued the record but couldn't pause it again: paused, as
            // the quiesce leaves its other records.
            _ = try? await read {
                try await self.store.setState(.paused, forRecord: recordID, expecting: [.queued])
            }
        } else if failure != nil {
            // Not left paused, as if by the user.
            let queued = try? await read {
                try await self.store.setState(.queued, forRecord: recordID, expecting: [.paused])
            }
            // Checked again once queued, as the engine's resume does: a quiesce that began
            // before the write may have passed over the paused record.
            if queued == true, await engine.hasQuiesced(connectionID: connectionID, since: generation) {
                _ = try? await read {
                    try await self.store.setState(.paused, forRecord: recordID, expecting: [.queued])
                }
            }
        }
        // A quiesce that passed over the paused record leaves it paused for the system, so a
        // credential replacement's cleanup under way can take it over and resume it.
        if systemPauses[recordID] == owner, await !engine.hasQuiesced(connectionID: connectionID, since: generation) {
            systemPauses[recordID] = nil
        }
        await refresh(recordID, announce: true)
        if let failure { throw failure }
    }

    /// Cancels a download, while no enqueue, control or deletion of its item runs:
    ///
    /// 1. its record becomes `paused`, so no part starts again, and the engine stops its
    ///    transfers, deleting their resume data;
    /// 2. the record and its parts are deleted, unless every part has completed meanwhile
    ///    (``DownloadStore/deleteUnfinishedRecord(_:)``): then the result is `false`. A queued
    ///    or downloading record is resumed, so the engine hands it over (a hand-off while it
    ///    was paused here was refused) and ``DownloadManagerEvent/completed(recordID:itemID:key:)``
    ///    follows, and the user can delete the new local item instead; a paused one, or one
    ///    the resume can't take, gets its state back. It is reported with
    ///    ``DownloadManagerEvent/recordChanged(_:)``;
    /// 3. ``DownloadManagerEvent/recordRemoved(recordID:)`` is reported;
    /// 4. if its cover part was the item's only cover stored or on its way, another record of
    ///    the item gets one, or else the item's local item gets it back (see
    ///    ``handOffCover(_:of:)``), unless the record only fetched that cover;
    /// 5. its files that no local item or other record uses are removed, with folders left
    ///    empty, so a shared podcast `cover.jpg` stays while anything uses it.
    ///
    /// A part that is settling (its file being moved into place, or it failing for good) isn't
    /// stopped. Once the record is deleted, its completion finds no part and does nothing, so
    /// the download can't come back; but its file can land after step 5, and a part failing for
    /// good can seal its resume data after step 1. The `DownloadJanitor` (#192) sweeps both:
    /// files no local item or record references, and blobs whose part is gone.
    ///
    /// - Returns: whether the record was deleted.
    /// - Throws: ``DownloadManagerError/storeFailure`` when it couldn't be read or deleted. When
    ///   the deletion itself fails, the record is left `paused` with its resume data deleted:
    ///   resumed, its transfers start over. Once it is deleted, the hand-off and file removal
    ///   are best effort: failures are logged and leave files for the sweep.
    @discardableResult
    public func cancel(recordID: UUID) async throws(DownloadManagerError) -> Bool {
        guard let first = try await read({ try await self.store.record(id: recordID) }) else { return false }
        // Only the files nothing else uses can leave the disk; playback of those is closed first.
        let removable = await removablePaths(
            of: first.key, among: first.parts.map(\.destinationRelativePath), excludingRecord: recordID)
        let closure = removable.isEmpty ? nil : await closeLocalAudio(first.key, paths: removable)
        defer { closure?.finish() }
        return try await holdingItem(first.key) { () async throws(DownloadManagerError) -> Bool in
            // The user's: a system pause of it no longer resumes it, even if the deletion fails.
            systemPauses[recordID] = nil
            // Read again: a hand-off from another cancel may have added a cover part.
            guard let record = try await read({ try await self.store.record(id: recordID) }),
                try await read({ try await self.store.setState(.paused, forRecord: recordID) })
            else { return false }
            await engine.stop(partIDs: record.parts.map(\.id), keepingResumeData: false)
            let deletion = try await read { try await self.store.deleteUnfinishedRecord(recordID) }
            guard case .deleted(let deleted) = deletion else {
                if case .complete = deletion {
                    // A hand-off while the record was paused here was refused, so a runnable
                    // record is resumed: the engine hands a complete one over (#835). One the
                    // listener had paused stays paused for their resume.
                    var resumed = false
                    if record.state == .queued || record.state == .downloading {
                        resumed = (try? await engine.resume(recordID: recordID)) == true
                    }
                    if !resumed {
                        _ = try? await read {
                            try await self.store.setState(record.state, forRecord: recordID, expecting: [.paused])
                        }
                    }
                    await refresh(recordID, announce: true)
                }
                return false
            }
            reportRemoved(recordID)
            for part in deleted.parts { locations.clearTransferMarker(partID: part.id) }
            let cover = deleted.parts.first { $0.kind == .cover }.map {
                CoverSource(
                    serverPath: $0.serverPath, relativePath: $0.destinationRelativePath,
                    isStored: $0.state == .completed, updatedAt: deleted.media.coverUpdatedAt,
                    restoresLocalItem: !deleted.isCoverOnly)
            }
            await cleanUp(
                after: deleted.key, removing: deleted.parts.map(\.destinationRelativePath), folder: nil, cover: cover,
                fenced: removable)
            return true
        }
    }

    /// Runs an engine call on a record while its item is held, then reports the record. With
    /// `states`, only if the record is in one of them once the item is held.
    private func control(
        _ recordID: UUID, from states: [DownloadState]? = nil,
        _ call: (any DownloadEngineControlling, UUID) async throws -> Bool
    ) async throws(DownloadManagerError) -> Bool {
        guard let record = try await read({ try await self.store.record(id: recordID) }) else { return false }
        return try await holdingItem(record.key) { () async throws(DownloadManagerError) -> Bool in
            if let states {
                // Read again: another control may have changed its state.
                let current = try await read { try await self.store.record(id: recordID) }
                guard let current, states.contains(current.state) else { return false }
            }
            // A record gone meanwhile keeps its tracked key for its `recordComplete`.
            guard try await read({ try await call(self.engine, recordID) }) else { return false }
            await refresh(recordID, announce: true)
            return true
        }
    }
}
