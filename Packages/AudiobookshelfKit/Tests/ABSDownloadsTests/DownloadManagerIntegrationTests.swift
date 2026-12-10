import ABSAPI
import ABSCore
import Foundation
import SwiftData
import Synchronization
import Testing

@testable import ABSData
@testable import ABSDownloads

/// ``DownloadManager`` with the real ``DownloadEngine`` over ``StubDownloadSession``.
@Suite(.timeLimit(.minutes(1))) struct DownloadManagerIntegrationTests {
    /// Each fixture file's body, sized as the server reported it.
    static let bodies: [String: Data] = [
        "101": Data(repeating: 1, count: 1_000), "102": Data(repeating: 2, count: 2_000),
        "103": Data(repeating: 3, count: 3_000), "201": Data(repeating: 4, count: 4_000),
    ]
    static let cover = Data("jpeg-bytes".utf8)

    /// Seeds the actual V1 schema, then activates the real engine over it: an earlier build's
    /// downloads, complete or not, download again (#835). Neither is handed over from its
    /// unknown state, the legacy survivor (it has no attempt) is neither adopted nor allowed to
    /// move its file, and no file is deleted: the complete one's media stays until replaced.
    @Test func migratedLegacyRecordsDownloadAgainKeepingTheirFiles() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "migration-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "downloads.store")
        let connectionID = UUID()
        let completeID = UUID()
        let incompleteID = UUID()
        let survivingPartID = UUID()
        do {
            let schema = Schema(versionedSchema: SchemaV1.self)
            let container = try ModelContainer(
                for: schema, configurations: [ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none)])
            let context = ModelContext(container)
            context.insert(
                SchemaV1.ServerConnectionRecord(
                    id: connectionID, address: "https://legacy.stub.test", userId: "reader", username: "reader",
                    authMethod: .local))
            for (recordID, itemID, partID, partState) in [
                (completeID, "legacy_complete", UUID(), DownloadPartState.completed),
                (incompleteID, "legacy_incomplete", survivingPartID, DownloadPartState.running),
            ] {
                let part = SchemaV1.DownloadPart(
                    id: partID, kind: .audio, serverPath: "/api/items/\(itemID)/file/1/download",
                    filename: "1.mp3", mimeType: "audio/mpeg", expectedBytes: 11,
                    bytesWritten: partState == .completed ? 11 : 0,
                    destinationRelativePath: "\(itemID)/1.mp3", state: partState)
                context.insert(
                    SchemaV1.DownloadRecord(
                        id: recordID, key: MediaKey(serverConnectionID: connectionID, libraryItemId: itemID).rawValue,
                        serverConnectionID: connectionID, libraryItemId: itemID, mediaType: .book,
                        title: itemID, state: .downloading, relativeDirectory: itemID,
                        media: LocalMediaSnapshot(metadata: .init(title: itemID)), parts: [part]))
            }
            try context.save()
        }

        let gate = StubGate()
        defer { gate.open() }
        let harness = try await DownloadHarness(storeLocation: .url(url)) { request in
            request.url?.path().hasSuffix("/legacy-survivor") == true
                ? .status(200, body: Data("stale-bytes".utf8)) : .status(200, gate: gate)
        }
        try harness.locations.prepare()
        try FileManager.default.createDirectory(
            at: harness.fileURL("legacy_complete"), withIntermediateDirectories: true)
        let body = Data("audio-bytes".utf8)
        try body.write(to: harness.fileURL("legacy_complete/1.mp3"))
        let base = harness.base
        let engine = harness.makeEngine(
            listing: { await harness.waitForCompletions(1) },
            prepare: { session in
                let request = URLRequest(url: URL(string: base + "/legacy-survivor")!)
                session.leaveTask(request, description: survivingPartID.uuidString)
            })

        #expect(await engine.activate())
        await engine.waitForRestart()

        #expect(
            try await harness.localItems.item(serverConnectionID: connectionID, libraryItemId: "legacy_complete") == nil
        )
        for recordID in [completeID, incompleteID] {
            let record = try #require(try await harness.store.record(id: recordID))
            #expect(!record.isLegacy)
            #expect(record.state == .downloading)
            #expect(record.parts.allSatisfy { $0.state == .running && $0.attemptID != nil && $0.bytesWritten == 0 })
            #expect(await engine.hasTransfer(record.parts[0].id))
        }
        #expect(!harness.fileExists("legacy_incomplete/1.mp3"))
        #expect(try Data(contentsOf: harness.fileURL("legacy_complete/1.mp3")) == body)
    }

    /// A wake must preserve recoverable progress work until the manager links it.
    @Test func backgroundCompletionRetainsProgressWorkAcrossRelaunch() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "completion-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let location = DataStack.Location.url(directory.appending(path: "downloads.store"))
        let harness = try await DownloadHarness(storeLocation: location) { _ in .status(200) }
        let record = try await harness.addRecord(parts: [UUID()], state: .downloading, partState: .completed)
        try harness.locations.prepare()
        try FileManager.default.createDirectory(at: harness.fileURL("li_1"), withIntermediateDirectories: true)
        try Data("audio-bytes".utf8).write(to: harness.fileURL("li_1/1.mp3"))
        let initialStack = try DataStack(location: location)
        let progress = LocalProgressStore(modelContainer: initialStack.container)
        try await progress.recordEdit(
            ProgressEdit(audio: .init(currentTime: 30, duration: 600, progress: 0.05)), for: record.key)
        #expect(try await progress.progress(for: record.key) != nil)

        let release = StubGate()
        defer { release.open() }
        let linking = AsyncStream<Void>.makeStream()
        // The first link fails after release, representing work lost with the old process.
        let interrupted = FakeProgressLinker(failing: true) { _ in
            linking.continuation.yield()
            await withCheckedContinuation { continuation in release.run { continuation.resume() } }
        }
        let engine = harness.makeEngine()
        let manager = DownloadManager(
            store: harness.store, localItems: harness.localItems, engine: engine, locations: harness.locations,
            capacity: FakeCapacity(), clock: harness.clock, progressLinking: interrupted)
        try await manager.start()
        #expect(await engine.activate())
        _ = await linking.stream.first { _ in true }
        let item = try #require(
            try await harness.localItems.item(serverConnectionID: harness.connectionID, libraryItemId: "li_1"))
        let wake = Task { await engine.handleBackgroundEvents() }
        while await engine.backgroundWaiterCount == 0 { await Task.yield() }
        try #require(harness.session).finishBackgroundEvents()
        await wake.value
        #expect(try await progress.progress(for: record.key)?.localLibraryItemID == nil)

        release.open()
        await manager.holdingItem(record.key) {}
        let reopened = try DataStack(location: location)
        let store = DownloadStore(modelContainer: reopened.container)
        let localItems = LocalItemStore(sharingWith: store)
        let reopenedProgress = LocalProgressStore(modelContainer: reopened.container)
        let relaunched = harness.makeEngine(store: store, localItems: localItems, registry: DownloadEngineRegistry())
        let relaunchedManager = DownloadManager(
            store: store, localItems: localItems, engine: relaunched, locations: harness.locations,
            capacity: FakeCapacity(), clock: harness.clock,
            progressLinking: LocalProgressStoreLinker(store: reopenedProgress))
        try await relaunchedManager.start()
        #expect(await relaunched.activate())
        await relaunchedManager.waitForStartupRepair()
        let recovered = try #require(try await reopenedProgress.progress(for: record.key))
        #expect(recovered.localLibraryItemID == item.id)
    }

    /// A record paused as its last part completed is not finalised at launch: it waits for the
    /// listener's resume, which hands it over without a request (#835).
    @Test func aPausedCompleteRecordWaitsForItsResume() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "legacy-complete-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let location = DataStack.Location.url(directory.appending(path: "downloads.store"))
        let harness = try await DownloadHarness(storeLocation: location) { _ in .status(200) }
        let record = try await harness.addRecord(parts: [UUID()], state: .paused, partState: .completed)
        try harness.locations.prepare()
        try FileManager.default.createDirectory(at: harness.fileURL("li_1"), withIntermediateDirectories: true)
        let bytes = Data("audio-bytes".utf8)
        try bytes.write(to: harness.fileURL("li_1/1.mp3"))

        let reopened = try DataStack(location: location)
        let store = DownloadStore(modelContainer: reopened.container)
        let localItems = LocalItemStore(sharingWith: store)
        let engine = harness.makeEngine(store: store, localItems: localItems, registry: DownloadEngineRegistry())
        let manager = DownloadManager(
            store: store, localItems: localItems, engine: engine, locations: harness.locations,
            capacity: FakeCapacity(), clock: harness.clock)
        try await manager.start()
        #expect(await engine.activate())
        await engine.processPendingEvents()

        #expect(try await store.record(id: record.id) != nil)
        #expect(try await localItems.item(serverConnectionID: harness.connectionID, libraryItemId: "li_1") == nil)
        #expect(try Data(contentsOf: harness.fileURL("li_1/1.mp3")) == bytes)

        #expect(try await manager.resume(recordID: record.id))
        await engine.processPendingEvents()

        #expect(try await store.record(id: record.id) == nil)
        let item = try await localItems.item(serverConnectionID: harness.connectionID, libraryItemId: "li_1")
        #expect(item?.files.map(\.size) == [11])
        #expect(harness.requests.isEmpty)
    }

    /// Simulates restart after the local-item upsert but before the completed record is removed.
    @Test func deletingACompletedItemDoesNotReplayItsOldRecord() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "completion-delete-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let location = DataStack.Location.url(directory.appending(path: "downloads.store"))
        let harness = try await DownloadHarness(storeLocation: location) { _ in .status(200) }
        let record = try await harness.addRecord(parts: [UUID()], state: .downloading, partState: .completed)
        try harness.locations.prepare()
        try FileManager.default.createDirectory(at: harness.fileURL("li_1"), withIntermediateDirectories: true)
        try Data("audio-bytes".utf8).write(to: harness.fileURL("li_1/1.mp3"))
        let local = try await harness.localItems.upsertFromDownload(record)
        let engine = harness.makeEngine()
        let manager = DownloadManager(
            store: harness.store, localItems: harness.localItems, engine: engine, locations: harness.locations,
            capacity: FakeCapacity(), clock: harness.clock)

        #expect(try await manager.deleteLocalItem(id: local.id))
        #expect(try await harness.localItems.item(id: local.id) == nil)
        let reopened = try DataStack(location: location)
        let store = DownloadStore(modelContainer: reopened.container)
        let localItems = LocalItemStore(sharingWith: store)
        let relaunched = harness.makeEngine(store: store, localItems: localItems, registry: DownloadEngineRegistry())
        #expect(await relaunched.activate())

        #expect(try await localItems.item(serverConnectionID: harness.connectionID, libraryItemId: "li_1") == nil)
    }

    @Test func aQueuedBookBecomesALocalItem() async throws {
        let harness = try await DownloadHarness { request in
            let path = request.url?.path() ?? ""
            if path.hasSuffix("/api/items/li_book/cover") {
                return .status(200, body: Self.cover, contentType: "image/jpeg")
            }
            let ino = path.split(separator: "/").dropLast().last.map(String.init) ?? ""
            guard let body = Self.bodies[ino] else { return .status(404) }
            return .status(200, body: body, contentType: ino == "201" ? "application/epub+zip" : "audio/mpeg")
        }
        let engine = harness.makeEngine()
        let manager = DownloadManager(
            store: harness.store, localItems: harness.localItems, engine: engine, locations: harness.locations,
            capacity: FakeCapacity(), clock: harness.clock)
        try await manager.start()
        let events = await manager.events()
        let item = LibraryItemFixtures.book()

        let result = try await manager.enqueue(item: item, episodeID: nil, connectionID: harness.connectionID)

        guard case .started(let recordID) = result else {
            Issue.record("Unexpected \(result)")
            return
        }
        let completed = await events.next {
            if case .completed = $0 { true } else { false }
        }
        guard case .completed(recordID, let itemID, let key) = completed else {
            Issue.record("Unexpected \(String(describing: completed))")
            return
        }
        #expect(key == MediaKey(serverConnectionID: harness.connectionID, libraryItemId: "li_book"))
        #expect(try await harness.store.record(id: recordID) == nil)
        let local = try #require(try await harness.localItems.item(id: itemID))
        #expect(local.libraryId == item.libraryId)
        let folder = "\(harness.connectionID.uuidString)/li_book"
        #expect(local.relativeDirectory == folder)
        #expect(local.files.map(\.kind) == [.audio, .audio, .audio, .ebook])
        #expect(
            local.files.map(\.relativePath) == [
                "\(folder)/01 - Part One.mp3", "\(folder)/02 - Part Two.mp3", "\(folder)/03 - Part Three.mp3",
                "\(folder)/Dune.epub",
            ])
        #expect(local.files.map(\.size) == [1_000, 2_000, 3_000, 4_000])
        #expect(local.coverRelativePath == "\(folder)/cover.jpg")
        let coverUpdatedAt = try #require(local.coverUpdatedAt)
        #expect(abs(coverUpdatedAt.timeIntervalSince1970 - 1_700_000_000.123) < 0.000_1)
        #expect(try Data(contentsOf: harness.fileURL("\(folder)/cover.jpg")) == Self.cover)
        #expect(try Data(contentsOf: harness.fileURL("\(folder)/Dune.epub")) == Self.bodies["201"])
        let coverRequest = try #require(harness.requests.first { $0.url?.path().hasSuffix("/cover") == true })
        #expect(coverRequest.url?.query() == "width=1200&format=jpeg&ts=1700000000123")
    }

    /// One part fails for good while the others download: the failure's code is stored with the
    /// part (#73). The user's retry, through the manager, clears it as the part starts again,
    /// fetches it again, and the record becomes the local item.
    @Test func aRetryAfterAPartialFailureCompletesTheBook() async throws {
        let failing = Mutex(true)
        let retry = StubGate()
        let harness = try await DownloadHarness { request in
            let path = request.url?.path() ?? ""
            if path.hasSuffix("/api/items/li_book/cover") {
                return .status(200, body: Self.cover, contentType: "image/jpeg")
            }
            let ino = path.split(separator: "/").dropLast().last.map(String.init) ?? ""
            guard let body = Self.bodies[ino] else { return .status(404) }
            if ino == "102" {
                if failing.withLock({ $0 }) { return .status(404, body: Data("Nope".utf8)) }
                return .status(200, body: body, contentType: "audio/mpeg", gate: retry)
            }
            return .status(200, body: body, contentType: ino == "201" ? "application/epub+zip" : "audio/mpeg")
        }
        let manager = DownloadManager(
            store: harness.store, localItems: harness.localItems, engine: harness.makeEngine(),
            locations: harness.locations, capacity: FakeCapacity(), clock: harness.clock)
        try await manager.start()
        let events = await manager.events()

        let result = try await manager.enqueue(
            item: LibraryItemFixtures.book(), episodeID: nil, connectionID: harness.connectionID)

        guard case .started(let recordID) = result else {
            Issue.record("Unexpected \(result)")
            return
        }
        let failure = await events.next { if case .failed = $0 { true } else { false } }
        guard case .failed(recordID, .httpStatus, _) = failure else {
            Issue.record("Unexpected \(String(describing: failure))")
            return
        }
        let failed = try #require(try await harness.store.record(id: recordID))
        let part = try #require(failed.parts.first { $0.serverIno == "102" })
        #expect(failed.state == .failed)
        #expect(part.state == .failed && part.failureCode == .httpStatus)
        #expect(failed.failureCode == .httpStatus)

        failing.withLock { $0 = false }
        let requests = harness.requests.count
        #expect(try await manager.retry(recordID: recordID))
        #expect(try await harness.store.part(id: part.id)?.lastErrorCode == nil)
        retry.open()

        let completed = await events.next { if case .completed = $0 { true } else { false } }
        guard case .completed(recordID, let itemID, _) = completed else {
            Issue.record("Unexpected \(String(describing: completed))")
            return
        }
        let local = try #require(try await harness.localItems.item(id: itemID))
        #expect(local.files.map(\.size) == [1_000, 2_000, 3_000, 4_000])
        // The failed part was fetched again (its siblings, stopped as it failed, resume as well).
        #expect(harness.requests.dropFirst(requests).contains { $0.url?.path().contains("/file/102/") == true })
    }

    /// Once a transfer starts, the record is reported downloading, before any part completes.
    @Test func aStartedTransferIsReportedDownloading() async throws {
        let gate = StubGate()
        let harness = try await DownloadHarness { _ in .status(200, gate: gate) }
        let manager = DownloadManager(
            store: harness.store, localItems: harness.localItems, engine: harness.makeEngine(),
            locations: harness.locations, capacity: FakeCapacity(), clock: harness.clock)
        try await manager.start()
        let events = await manager.events()

        let result = try await manager.enqueue(
            item: LibraryItemFixtures.book(), episodeID: nil, connectionID: harness.connectionID)

        guard case .started(let recordID) = result else {
            Issue.record("Unexpected \(result)")
            return
        }
        let started = await events.next {
            if case .recordChanged(let record) = $0 { record.state == .downloading } else { false }
        }
        guard case .recordChanged(let record) = started else {
            Issue.record("Unexpected \(String(describing: started))")
            return
        }
        #expect(record.id == recordID)
        #expect(record.parts.allSatisfy { $0.state != .completed })
        gate.open()
    }

    /// A restart for a stricter cellular policy pauses a downloading record, then resumes it. A
    /// sign-out's cleanup that begins in between (here, while the pause stops the transfer)
    /// passes over the paused record, so the resume starts nothing: no transfer runs on with
    /// the old credentials, and the record stays paused like the rest.
    @Test func restartDoesNotResumeARecordWhoseServerIsQuiescedMeanwhile() async throws {
        let never = StubGate()
        let harness = try await DownloadHarness { _ in .status(200, gate: never) }
        let record = try await harness.addRecord(parts: [UUID()])
        let (cancelStarted, cancelContinuation) = AsyncStream.makeStream(of: Void.self)
        let release = StubGate()
        let held = Mutex(false)
        let engine = harness.makeEngine(cancel: { task in
            if !held.withLock({ held in
                defer { held = true }
                return held
            }) {
                cancelContinuation.yield()
                await withCheckedContinuation { continuation in release.run { continuation.resume() } }
            }
            return await task.cancelByProducingResumeData()
        })
        let manager = DownloadManager(
            store: harness.store, localItems: harness.localItems, engine: engine, locations: harness.locations,
            capacity: FakeCapacity(), clock: harness.clock)
        try await manager.start()
        #expect(await engine.activate())
        await harness.waitForRequests(1)
        try #require(try await harness.store.record(id: record.id)?.state == .downloading)

        let restart = Task { try await manager.restartActiveTransfers() }
        for await _ in cancelStarted { break }
        // The sign-out's cleanup, as DownloadsLifecycle runs it.
        let (paused, pausedContinuation) = AsyncStream.makeStream(of: Void.self)
        let store = harness.store
        let connectionID = harness.connectionID
        let cleanup = Task {
            await engine.quiesce(connectionID: connectionID) {
                for record in (try? await store.records(serverConnectionID: connectionID)) ?? []
                where [.queued, .downloading].contains(record.state) {
                    _ = try? await manager.pause(recordID: record.id)
                }
                pausedContinuation.yield()
            }
        }
        for await _ in paused { break }
        release.open()
        _ = await cleanup.value
        try await restart.value

        #expect(try await harness.store.record(id: record.id)?.state == .paused)
        let tasks = await harness.session?.session.allTasks ?? []
        #expect(tasks.allSatisfy { $0.state != .running })
        never.open()
    }

    /// A new request's guarded resume queues its record, then fails to read it and to pause it
    /// again, with no quiesce. An activation before the manager deletes the record pauses it
    /// rather than starting a transfer that would outlive the failed request (#520), and a
    /// later request for the item starts.
    @Test func anActivationBeforeAFailedRequestIsDiscardedStartsNothing() async throws {
        let never = StubGate()
        let harness = try await DownloadHarness { _ in .status(200, gate: never) }
        let failsRead = Mutex(false)
        let engine = harness.makeEngine(readRecord: { store, id in
            if failsRead.withLock({ $0 }) {
                failsRead.withLock { $0 = false }
                // The rollback's write fails too.
                await store.failNextCommit(with: TestError())
                throw TestError()
            }
            return try await store.record(id: id)
        })
        let manager = DownloadManager(
            store: harness.store, localItems: harness.localItems, engine: ActivatingOnFailedResume(base: engine),
            locations: harness.locations, capacity: FakeCapacity(), clock: harness.clock)
        try await manager.start()
        #expect(await engine.activate())
        await engine.waitForRestart()
        let item = LibraryItemFixtures.book()

        failsRead.withLock { $0 = true }
        await #expect(throws: DownloadManagerError.storeFailure) {
            try await manager.enqueue(
                item: item, episodeID: nil, connectionID: harness.connectionID,
                unlessQuiescedSince: await manager.quiesceGeneration())
        }

        #expect(try await harness.store.allRecords().isEmpty)
        #expect(await engine.activate())
        await engine.waitForRestart()
        let tasks = await harness.session?.session.allTasks ?? []
        #expect(tasks.allSatisfy { $0.state != .running })
        #expect(harness.requests.isEmpty)

        let result = try await manager.enqueue(
            item: item, episodeID: nil, connectionID: harness.connectionID,
            unlessQuiescedSince: await manager.quiesceGeneration())
        guard case .started = result else {
            Issue.record("Unexpected \(result)")
            return
        }
        await harness.waitForRequests(1)
        never.open()
    }

    /// A sign-out's pauses wait on each other for episodes of one podcast (the manager holds the
    /// podcast's item for each), so one whose cancellation hangs would keep the other's transfer
    /// running with the old credentials: the quiesce cancels every transfer before pausing.
    @Test func quiesceStopsEveryEpisodeEvenIfAPauseWouldHang() async throws {
        let never = StubGate()
        let harness = try await DownloadHarness { _ in .status(200, gate: never) }
        var records: [DownloadRecordDTO] = []
        for episode in ["ep_1", "ep_2"] {
            let record = DownloadRecordDTO(
                key: MediaKey(serverConnectionID: harness.connectionID, libraryItemId: "li_1", episodeId: episode),
                mediaType: .podcast, title: episode, state: .queued, relativeDirectory: "li_1",
                media: LocalMediaSnapshot(metadata: .init(title: "The Podcast")),
                parts: [
                    DownloadPartDTO(
                        kind: .audio, serverPath: DownloadRequests.filePath(itemID: "li_1", ino: episode),
                        filename: "\(episode).mp3", mimeType: "audio/mpeg", episodeId: episode, expectedBytes: 11,
                        destinationRelativePath: "li_1/\(episode).mp3")
                ])
            records.append(try await harness.store.upsertRecord(record).record)
        }
        // The first cancellation that keeps resume data never returns until released.
        let (cancelStarted, cancelContinuation) = AsyncStream.makeStream(of: Void.self)
        let release = StubGate()
        let held = Mutex(false)
        let engine = harness.makeEngine(cancel: { task in
            if !held.withLock({ held in
                defer { held = true }
                return held
            }) {
                cancelContinuation.yield()
                await withCheckedContinuation { continuation in release.run { continuation.resume() } }
            }
            return await task.cancelByProducingResumeData()
        })
        let manager = DownloadManager(
            store: harness.store, localItems: harness.localItems, engine: engine, locations: harness.locations,
            capacity: FakeCapacity(), clock: harness.clock)
        try await manager.start()
        #expect(await engine.activate())
        await harness.waitForRequests(2)

        // The sign-out's cleanup, as DownloadsLifecycle runs it.
        let recordIDs = records.map(\.id)
        let quiescing = Task {
            await engine.quiesce(connectionID: harness.connectionID) {
                await withTaskGroup(of: Void.self) { group in
                    for recordID in recordIDs {
                        group.addTask { _ = try? await manager.pause(recordID: recordID) }
                    }
                }
            }
        }
        // Whichever comes first: the quiesce ends, or a pause hangs in its cancellation.
        let (outcomes, outcome) = AsyncStream.makeStream(of: Bool.self)
        Task {
            _ = await quiescing.value
            outcome.yield(true)
        }
        let watching = Task {
            for await _ in cancelStarted {
                outcome.yield(false)
                break
            }
        }
        let ended = await outcomes.first { _ in true } ?? false
        watching.cancel()

        let running = await harness.session?.session.allTasks.filter { $0.state == .running } ?? []
        #expect(running.isEmpty)
        #expect(ended)
        release.open()
        _ = await quiescing.value
        for record in records {
            #expect(try await harness.store.record(id: record.id)?.state == .paused)
        }
        never.open()
    }

    /// Deleting a podcast while its cover is fetched again (a cover-only record) cancels that
    /// transfer: its task completes cancelled, the record goes with its transfer marker and
    /// resume data, the request stays the only one, and no cover file is ever written for the
    /// deleted podcast.
    @Test func deletingAPodcastCancelsItsCoverRefetch() async throws {
        let gate = StubGate()
        let harness = try await DownloadHarness { request in
            request.url?.path().hasSuffix("/cover") == true
                ? .status(200, body: Self.cover, contentType: "image/jpeg", gate: gate) : .status(404)
        }
        let podcast = LibraryItemFixtures.podcast()
        var episode = try DownloadPlanner(locations: harness.locations).plan(
            item: podcast, episodeID: "ep_1", connectionID: harness.connectionID, existingCoverPath: nil)
        episode.parts.removeAll { $0.kind == .cover }
        for index in episode.parts.indices {
            episode.parts[index].state = .completed
            episode.parts[index].bytesWritten = episode.parts[index].expectedBytes
        }
        let local = try await harness.localItems.upsertFromDownload(episode)
        try #require(local.coverRelativePath == nil)
        let itemKey = MediaKey(serverConnectionID: harness.connectionID, libraryItemId: podcast.id)
        let partID = UUID()
        let destination = "\(local.relativeDirectory)/cover-\(partID.uuidString.lowercased()).jpg"
        let refetch = try #require(
            try await harness.store.insertRecordIfSignedIn(
                DownloadRecordDTO(
                    key: itemKey, mediaType: .podcast, title: local.title, relativeDirectory: local.relativeDirectory,
                    media: LocalMediaSnapshot(metadata: local.media.metadata),
                    parts: [
                        DownloadPartDTO(
                            id: partID, kind: .cover,
                            serverPath: DownloadRequests.coverPath(itemID: podcast.id, updatedAt: 0),
                            filename: DownloadLayout.coverFilename, mimeType: "image/jpeg", expectedBytes: 0,
                            bytesWritten: 0, destinationRelativePath: destination, state: .queued)
                    ])))
        try #require(refetch.isCoverOnly)
        let engine = harness.makeEngine()
        let manager = DownloadManager(
            store: harness.store, localItems: harness.localItems, engine: engine, locations: harness.locations,
            capacity: FakeCapacity(), clock: harness.clock)
        try await manager.start()
        let events = await manager.events()
        await engine.start(partIDs: [partID])
        await harness.waitForRequests(1)
        try #require(harness.locations.transferStart(partID: partID) != nil)

        #expect(try await manager.deleteLocalItem(id: local.id))

        // Waits for the task's completion, with the reply let through, so a transfer left
        // running would finish rather than stay pending, then for the engine to handle it.
        gate.open()
        await harness.waitForCompletions(1)
        await engine.processPendingEvents()
        #expect(harness.completionErrors.withLock { $0 } == [.cancelled])
        #expect(try await harness.store.record(id: refetch.id) == nil)
        #expect(harness.locations.transferStart(partID: partID) == nil)
        #expect(!FileManager.default.fileExists(atPath: harness.vault.fileURL(partID: partID).path()))
        #expect(await events.next { $0 == .recordRemoved(recordID: refetch.id) } != nil)
        #expect(harness.requests.count == 1)
        #expect(!harness.fileExists(destination))
        #expect(!harness.fileExists(local.relativeDirectory))
    }
}

/// The real engine, which runs an activation (and its restart) when a new record's guarded
/// resume fails, before the manager handles the error.
private struct ActivatingOnFailedResume: DownloadEngineControlling {
    let base: DownloadEngine

    var updates: AsyncStream<DownloadUpdate> { base.updates }
    var progress: AsyncStream<DownloadProgress> { base.progress }

    func start(partIDs: [UUID]) async { await base.start(partIDs: partIDs) }
    func stop(partIDs: [UUID], keepingResumeData: Bool) async {
        await base.stop(partIDs: partIDs, keepingResumeData: keepingResumeData)
    }
    func attachSurvivingTransfers() async -> Bool { await base.attachSurvivingTransfers() }
    func pause(recordID: UUID) async throws -> Bool { try await base.pause(recordID: recordID) }
    func resume(recordID: UUID) async throws -> Bool { try await base.resume(recordID: recordID) }
    func resume(recordID: UUID, unlessQuiescedSince generation: Int) async throws -> Bool {
        try await base.resume(recordID: recordID, unlessQuiescedSince: generation)
    }
    func resumeNewRecord(recordID: UUID, unlessQuiescedSince generation: Int) async throws -> Bool {
        do {
            return try await base.resumeNewRecord(recordID: recordID, unlessQuiescedSince: generation)
        } catch {
            _ = await base.activate()
            await base.waitForRestart()
            throw error
        }
    }
    func quiesceGeneration() async -> Int { await base.quiesceGeneration() }
    func hasQuiesced(connectionID: UUID, since generation: Int) async -> Bool {
        await base.hasQuiesced(connectionID: connectionID, since: generation)
    }
}
