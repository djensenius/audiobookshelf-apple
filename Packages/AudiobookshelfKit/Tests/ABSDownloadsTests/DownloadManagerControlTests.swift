import ABSCore
import Foundation
import SwiftData
import Synchronization
import Testing

@testable import ABSData
@testable import ABSDownloads

/// ``DownloadManager``'s pause, resume, retry, restart and cancel, against a fake engine (and
/// the real one for resume data): the shared podcast cover is handed over, and a cancel can't
/// undo a download the engine is finalising.
@Suite(.timeLimit(.minutes(1))) struct DownloadManagerControlTests {
    @Test func pauseResumeAndRetryPassThroughToTheEngine() async throws {
        let fixture = try await ManagerFixture()
        let manager = fixture.makeManager()
        let record = try await enqueue(LibraryItemFixtures.book(), fixture, manager)
        let events = await manager.events()

        #expect(try await manager.pause(recordID: record.id))
        let paused = try #require(try await fixture.store.record(id: record.id))
        #expect(paused.state == .paused)
        #expect(await events.next { _ in true } == .recordChanged(paused))
        #expect(try await manager.resume(recordID: record.id))
        let resumed = try #require(try await fixture.store.record(id: record.id))
        #expect(resumed.state == .queued)
        #expect(await events.next { _ in true } == .recordChanged(resumed))
        try await fixture.store.setState(.failed, forRecord: record.id)
        #expect(try await manager.retry(recordID: record.id))

        #expect(await fixture.engine.calls == [.pause(record.id), .resume(record.id), .resume(record.id)])
        let retried = try #require(try await fixture.store.record(id: record.id))
        #expect(retried.state == .queued)
        #expect(await events.next { _ in true } == .recordChanged(retried))
        #expect(try await manager.pause(recordID: UUID()) == false)
    }

    /// Only a paused or failed record is resumed or retried. The engine would queue a
    /// downloading one while its transfers run on, so a restart for a stricter network policy
    /// would skip them.
    @Test func resumeAndRetryLeaveARunningRecordToTheRestart() async throws {
        let fixture = try await ManagerFixture()
        let manager = fixture.makeManager()
        let queued = try await enqueue(LibraryItemFixtures.book(), fixture, manager)
        let downloading = try await enqueue(LibraryItemFixtures.podcast(), episodeID: "ep_1", fixture, manager)
        try await fixture.store.setState(.downloading, forRecord: downloading.id)

        for record in [queued, downloading] {
            #expect(try await manager.resume(recordID: record.id) == false)
            #expect(try await manager.retry(recordID: record.id) == false)
            #expect(try await manager.resume(recordID: record.id, unlessQuiescedSince: 0) == false)
        }
        try await manager.restartActiveTransfers()

        #expect(await fixture.engine.calls == [.pause(downloading.id), .resume(downloading.id)])
        #expect(try await fixture.store.record(id: queued.id)?.state == .queued)
    }

    @Test func restartActiveTransfersPausesThenResumesDownloadingRecords() async throws {
        let fixture = try await ManagerFixture()
        let manager = fixture.makeManager()
        let book = try await enqueue(LibraryItemFixtures.book(), fixture, manager)
        let episode = try await enqueue(LibraryItemFixtures.podcast(), episodeID: "ep_1", fixture, manager)
        try await fixture.store.setState(.downloading, forRecord: book.id)

        try await manager.restartActiveTransfers()

        #expect(await fixture.engine.calls == [.pause(book.id), .resume(book.id)])
        #expect(try await fixture.store.record(id: book.id)?.state == .queued)
        #expect(try await fixture.store.record(id: episode.id)?.state == .queued)
    }

    /// A downloading record whose parts have all completed is waiting for its hand-off: the
    /// restart leaves it downloading rather than pausing it, which would strand it (#835).
    @Test func restartLeavesACompleteDownloadingRecordToItsHandOff() async throws {
        let fixture = try await ManagerFixture()
        let manager = fixture.makeManager()
        let book = try await enqueue(LibraryItemFixtures.book(), fixture, manager)
        try await fixture.store.setState(.downloading, forRecord: book.id)
        for part in book.parts {
            #expect(try await fixture.store.completePart(partID: part.id, finalBytes: 11))
        }

        try await manager.restartActiveTransfers()

        #expect(await fixture.engine.calls.isEmpty)
        #expect(try await fixture.store.record(id: book.id)?.state == .downloading)
    }

    /// On a cold launch the engine has no session yet, so a pause can't stop a transfer that
    /// survived; the restart reattaches first, so the pause stops it and the resume starts anew.
    @Test func restartStopsATransferThatSurvivedARelaunch() async throws {
        let fixture = try await ManagerFixture()
        let manager = fixture.makeManager()
        let book = try await enqueue(LibraryItemFixtures.book(), fixture, manager)
        try await fixture.store.setState(.downloading, forRecord: book.id)
        await fixture.engine.survive(book.id)

        try await manager.restartActiveTransfers()

        #expect(await fixture.engine.attaches == 1)
        #expect(await fixture.engine.calls == [.pause(book.id), .resume(book.id)])
        #expect(await fixture.engine.runningSurvivors.isEmpty)
    }

    /// Without a session nothing is restarted, and the caller learns it, so it can try again.
    @Test func restartFailsWithoutASession() async throws {
        let fixture = try await ManagerFixture()
        let manager = fixture.makeManager()
        let book = try await enqueue(LibraryItemFixtures.book(), fixture, manager)
        try await fixture.store.setState(.downloading, forRecord: book.id)
        await fixture.engine.makeSessionUnavailable()

        await #expect(throws: DownloadManagerError.storeFailure) { try await manager.restartActiveTransfers() }

        #expect(await fixture.engine.calls.isEmpty)
        #expect(try await fixture.store.record(id: book.id)?.state == .downloading)
    }

    /// A resume that fails twice leaves its record queued, not paused as if by the user; the
    /// other record still restarts, and the failure is thrown at the end.
    @Test func restartQueuesARecordItCouldNotResumeAndGoesOn() async throws {
        let fixture = try await ManagerFixture()
        let manager = fixture.makeManager()
        let book = try await enqueue(LibraryItemFixtures.book(), fixture, manager)
        let episode = try await enqueue(LibraryItemFixtures.podcast(), episodeID: "ep_1", fixture, manager)
        for id in [book.id, episode.id] { try await fixture.store.setState(.downloading, forRecord: id) }
        await fixture.engine.failNextResumes(2)

        await #expect(throws: DownloadManagerError.storeFailure) { try await manager.restartActiveTransfers() }

        let calls = await fixture.engine.calls
        let order = calls.compactMap { if case .pause(let id) = $0 { id } else { nil } }
        try #require(Set(order) == [book.id, episode.id] && order.count == 2)
        #expect(calls == [.pause(order[0]), .resume(order[0]), .resume(order[0]), .pause(order[1]), .resume(order[1])])
        #expect(await fixture.engine.resumed == [order[1]])
        #expect(try await fixture.store.record(id: book.id)?.state == .queued)
        #expect(try await fixture.store.record(id: episode.id)?.state == .queued)
    }

    /// The restart resumes a record unless a sign-out's quiesce of its server began since the
    /// restart did: that quiesce passed over the record while it was paused.
    @Test func restartDoesNotResumeARecordIfItsServerWasQuiescedMeanwhile() async throws {
        let fixture = try await ManagerFixture()
        let manager = fixture.makeManager()
        let book = try await enqueue(LibraryItemFixtures.book(), fixture, manager)
        try await fixture.store.setState(.downloading, forRecord: book.id)
        await fixture.engine.quiesce(since: 0)

        try await manager.restartActiveTransfers()

        #expect(await fixture.engine.calls == [.pause(book.id), .resume(book.id)])
        #expect(await fixture.engine.resumed.isEmpty)
        #expect(try await fixture.store.record(id: book.id)?.state == .paused)
    }

    /// A sign-out's quiesce of the server that began during the restart passed over the paused
    /// record, so a resume that fails twice leaves it paused, as that quiesce leaves the rest:
    /// queued, the next activation would start it again.
    @Test func restartLeavesARecordPausedWhoseResumesFailedAfterAQuiesce() async throws {
        let fixture = try await ManagerFixture()
        let manager = fixture.makeManager()
        let book = try await enqueue(LibraryItemFixtures.book(), fixture, manager)
        try await fixture.store.setState(.downloading, forRecord: book.id)
        await fixture.engine.failNextResumes(2)
        await fixture.engine.quiesce(since: 0)

        await #expect(throws: DownloadManagerError.storeFailure) { try await manager.restartActiveTransfers() }

        #expect(await fixture.engine.calls == [.pause(book.id), .resume(book.id), .resume(book.id)])
        #expect(try await fixture.store.record(id: book.id)?.state == .paused)
    }

    /// A guarded resume that queued the record, then couldn't pause it again after a quiesce,
    /// throws: the restart pauses it, so the next activation doesn't start it with the old
    /// credentials.
    @Test func restartPausesARecordAFailedResumeQueuedAfterAQuiesce() async throws {
        let fixture = try await ManagerFixture()
        let manager = fixture.makeManager()
        let book = try await enqueue(LibraryItemFixtures.book(), fixture, manager)
        try await fixture.store.setState(.downloading, forRecord: book.id)
        await fixture.engine.failNextResumes(2, queueingFirst: true)
        await fixture.engine.quiesce(since: 0)

        await #expect(throws: DownloadManagerError.storeFailure) { try await manager.restartActiveTransfers() }

        #expect(await fixture.engine.resumed.isEmpty)
        #expect(try await fixture.store.record(id: book.id)?.state == .paused)
    }

    /// A quiesce that begins after the failed restart checked for one, but before it queued the
    /// record, may pass over the record while it is still paused: the restart checks again
    /// once it is queued, and puts it back to paused.
    @Test func restartLeavesARecordPausedWhoseServerIsQuiescedAsItIsQueued() async throws {
        let fixture = try await ManagerFixture()
        let manager = fixture.makeManager()
        let book = try await enqueue(LibraryItemFixtures.book(), fixture, manager)
        try await fixture.store.setState(.downloading, forRecord: book.id)
        await fixture.engine.failNextResumes(2)
        await fixture.engine.quiesce(afterNextCheckSince: 0)

        await #expect(throws: DownloadManagerError.storeFailure) { try await manager.restartActiveTransfers() }

        #expect(try await fixture.store.record(id: book.id)?.state == .paused)
    }

    /// A credential replacement's cleanup resumes only the records it paused itself: not one the
    /// user paused before its pause, which it leaves alone.
    @Test func anOwnedPauseLeavesAUserPauseAlone() async throws {
        let fixture = try await ManagerFixture()
        let manager = fixture.makeManager()
        let book = try await enqueue(LibraryItemFixtures.book(), fixture, manager)
        try await fixture.store.setState(.downloading, forRecord: book.id)
        let owner = UUID()

        #expect(try await manager.pause(recordID: book.id))
        #expect(try await manager.pause(recordID: book.id, owner: owner) == false)
        #expect(try await manager.resume(recordID: book.id, owner: owner, unlessQuiescedSince: 0) == false)

        #expect(await fixture.engine.calls == [.pause(book.id)])
        #expect(try await fixture.store.record(id: book.id)?.state == .paused)
    }

    /// A user pause after the cleanup's pause takes the record back: the cleanup doesn't resume it.
    @Test func aUserPauseAfterAnOwnedPauseKeepsTheRecordPaused() async throws {
        let fixture = try await ManagerFixture()
        let manager = fixture.makeManager()
        let book = try await enqueue(LibraryItemFixtures.book(), fixture, manager)
        try await fixture.store.setState(.downloading, forRecord: book.id)
        let owner = UUID()

        #expect(try await manager.pause(recordID: book.id, owner: owner))
        #expect(try await manager.pause(recordID: book.id))
        #expect(try await manager.resume(recordID: book.id, owner: owner, unlessQuiescedSince: 0) == false)

        #expect(await fixture.engine.resumed.isEmpty)
        #expect(try await fixture.store.record(id: book.id)?.state == .paused)
    }

    @Test func anOwnedPauseIsResumedByItsOwnerOnly() async throws {
        let fixture = try await ManagerFixture()
        let manager = fixture.makeManager()
        let book = try await enqueue(LibraryItemFixtures.book(), fixture, manager)
        try await fixture.store.setState(.downloading, forRecord: book.id)
        let owner = UUID()

        #expect(try await manager.pause(recordID: book.id, owner: owner))
        #expect(try await manager.resume(recordID: book.id, owner: UUID(), unlessQuiescedSince: 0) == false)
        #expect(try await manager.resume(recordID: book.id, owner: owner, unlessQuiescedSince: 0))

        #expect(await fixture.engine.resumed == [book.id])
        #expect(try await fixture.store.record(id: book.id)?.state == .queued)
    }

    /// An owned resume that queued the record, then failed, after a sign-out's quiesce passed
    /// over the paused record: it's paused again, so no automatic restart starts it.
    @Test func aFailedOwnedResumeAfterAQuiesceLeavesTheRecordPaused() async throws {
        let fixture = try await ManagerFixture()
        let manager = fixture.makeManager()
        let book = try await enqueue(LibraryItemFixtures.book(), fixture, manager)
        try await fixture.store.setState(.downloading, forRecord: book.id)
        let owner = UUID()
        #expect(try await manager.pause(recordID: book.id, owner: owner))
        await fixture.engine.failNextResumes(1, queueingFirst: true)
        await fixture.engine.quiesce(since: 0)

        await #expect(throws: DownloadManagerError.storeFailure) {
            try await manager.resume(recordID: book.id, owner: owner, unlessQuiescedSince: 0)
        }

        #expect(try await fixture.store.record(id: book.id)?.state == .paused)
    }

    /// A second replacement's quiesce refuses the first's resume: the first keeps holding the
    /// pause, so the second takes it over and resumes the record.
    @Test func aRefusedOwnedResumeLeavesThePauseForTheNextOwner() async throws {
        let fixture = try await ManagerFixture()
        let manager = fixture.makeManager()
        let book = try await enqueue(LibraryItemFixtures.book(), fixture, manager)
        try await fixture.store.setState(.downloading, forRecord: book.id)
        let first = UUID()
        let second = UUID()
        #expect(try await manager.pause(recordID: book.id, owner: first))
        await fixture.engine.quiesce(since: 0)

        #expect(try await manager.resume(recordID: book.id, owner: first, unlessQuiescedSince: 0) == false)
        #expect(try await manager.pause(recordID: book.id, owner: second))
        #expect(try await manager.resume(recordID: book.id, owner: second, unlessQuiescedSince: 1))

        #expect(await fixture.engine.resumed == [book.id])
        #expect(try await fixture.store.record(id: book.id)?.state == .queued)
    }

    /// A user pause after a refused owned resume still takes the record back.
    @Test func aUserPauseAfterARefusedOwnedResumeKeepsTheRecordPaused() async throws {
        let fixture = try await ManagerFixture()
        let manager = fixture.makeManager()
        let book = try await enqueue(LibraryItemFixtures.book(), fixture, manager)
        try await fixture.store.setState(.downloading, forRecord: book.id)
        let first = UUID()
        #expect(try await manager.pause(recordID: book.id, owner: first))
        await fixture.engine.quiesce(since: 0)

        #expect(try await manager.resume(recordID: book.id, owner: first, unlessQuiescedSince: 0) == false)
        #expect(try await manager.pause(recordID: book.id))
        #expect(try await manager.pause(recordID: book.id, owner: UUID()) == false)

        #expect(await fixture.engine.resumed.isEmpty)
        #expect(try await fixture.store.record(id: book.id)?.state == .paused)
    }

    /// A cancel after a replacement's owned pause is the user's, even when the record's deletion
    /// fails and leaves it paused: the owned resume then leaves it paused.
    @Test func aFailedCancelAfterAnOwnedPauseKeepsTheRecordPaused() async throws {
        let fixture = try await ManagerFixture()
        let manager = fixture.makeManager()
        let book = try await enqueue(LibraryItemFixtures.book(), fixture, manager)
        try await fixture.store.setState(.downloading, forRecord: book.id)
        let owner = UUID()
        #expect(try await manager.pause(recordID: book.id, owner: owner))
        let store = fixture.store
        await fixture.engine.onStop { _ in await store.failNextCommit(with: CocoaError(.fileWriteUnknown)) }

        await #expect(throws: DownloadManagerError.storeFailure) { try await manager.cancel(recordID: book.id) }
        #expect(try await manager.resume(recordID: book.id, owner: owner, unlessQuiescedSince: 0) == false)

        #expect(await fixture.engine.resumed.isEmpty)
        #expect(try await fixture.store.record(id: book.id)?.state == .paused)
    }

    /// A user resume takes the record back too: paused again later by other means, a
    /// replacement's owned pause doesn't take it over.
    @Test func aUserResumeEndsAnOwnedPause() async throws {
        let fixture = try await ManagerFixture()
        let manager = fixture.makeManager()
        let book = try await enqueue(LibraryItemFixtures.book(), fixture, manager)
        try await fixture.store.setState(.downloading, forRecord: book.id)
        #expect(try await manager.pause(recordID: book.id, owner: UUID()))

        #expect(try await manager.resume(recordID: book.id))
        try await fixture.store.setState(.paused, forRecord: book.id)

        #expect(try await manager.pause(recordID: book.id, owner: UUID()) == false)
        #expect(await fixture.engine.resumed == [book.id])
    }

    /// A credential replacement's quiesce, under way while a policy restart holds the record
    /// paused, refuses the restart's resume. The cleanup, waiting for the item meanwhile, then
    /// takes the restart's pause over, so the record resumes with the new credentials rather than
    /// staying paused.
    @Test func anOwnedPauseTakesOverARestartRefusedByAQuiesce() async throws {
        let fixture = try await ManagerFixture()
        let manager = fixture.makeManager()
        let book = try await enqueue(LibraryItemFixtures.book(), fixture, manager)
        try await fixture.store.setState(.downloading, forRecord: book.id)
        await fixture.engine.quiesce(since: 0)
        let owner = UUID()

        try await manager.restartActiveTransfers()
        #expect(try await fixture.store.record(id: book.id)?.state == .paused)
        #expect(try await manager.pause(recordID: book.id, owner: owner))
        #expect(try await manager.resume(recordID: book.id, owner: owner, unlessQuiescedSince: 1))

        #expect(await fixture.engine.calls == [.pause(book.id), .resume(book.id), .resume(book.id)])
        #expect(await fixture.engine.resumed == [book.id])
        #expect(try await fixture.store.record(id: book.id)?.state == .queued)
    }

    /// A restart waits for an enqueue of the item, and leaves a record paused meanwhile alone.
    @Test func restartSkipsARecordPausedMeanwhile() async throws {
        let fixture = try await ManagerFixture()
        let manager = fixture.makeManager()
        let item = LibraryItemFixtures.podcast()
        let connectionID = fixture.connectionID
        let first = try await enqueue(item, episodeID: "ep_1", fixture, manager)
        #expect(await fixture.nextCheckpoint() == .capacity)
        try await fixture.store.setState(.downloading, forRecord: first.id)
        fixture.capacity.hold()

        let second = Task { try await manager.enqueue(item: item, episodeID: "ep_2", connectionID: connectionID) }
        #expect(await fixture.nextCheckpoint() == .capacity)
        let restart = Task { try await manager.restartActiveTransfers() }
        let reached = await fixture.nextCheckpoint()
        try await fixture.store.setState(.paused, forRecord: first.id)
        fixture.capacity.release()

        #expect(reached == .waiting(fixture.key(item)))
        try await restart.value
        _ = try await second.value
        #expect(await fixture.engine.calls.isEmpty)
        #expect(try await fixture.store.record(id: first.id)?.state == .paused)
    }

    @Test func cancelRemovesTheRecordAndItsFiles() async throws {
        let fixture = try await ManagerFixture()
        let manager = fixture.makeManager()
        let record = try await enqueue(LibraryItemFixtures.book(), fixture, manager)
        let paths = record.parts.map(\.destinationRelativePath)
        for path in paths { try write(path, fixture) }
        let events = await manager.events()

        #expect(try await manager.cancel(recordID: record.id))

        #expect(try await fixture.store.record(id: record.id) == nil)
        #expect(await fixture.engine.stopped == [.init(partIDs: record.parts.map(\.id), keepingResumeData: false)])
        #expect(await events.next { _ in true } == .recordRemoved(recordID: record.id))
        #expect(paths.allSatisfy { !exists($0, fixture) })
        #expect(!exists(record.relativeDirectory, fixture))
        // A transfer settling during the cancel can't complete its part, so nothing comes back.
        #expect(try await fixture.store.completePart(partID: record.parts[0].id, finalBytes: 1) == false)
        #expect(try await manager.cancel(recordID: record.id) == false)
    }

    /// The last part completed while the cancel had the record paused, so its hand-off was
    /// refused. The cancel can't delete a complete record, so it resumes it, and the engine
    /// hands it over (#835).
    @Test func aCancelFinalisesARecordThatCompletedWhileItWasPaused() async throws {
        let fixture = try await ManagerFixture()
        let manager = fixture.makeManager()
        let record = try await enqueue(LibraryItemFixtures.book(), fixture, manager)
        try await fixture.store.setState(.downloading, forRecord: record.id)
        let refused = Mutex<LocalItemStore.HandOff?>(nil)
        await fixture.engine.onStop { [store = fixture.store, localItems = fixture.localItems] partIDs in
            for partID in partIDs { _ = try? await store.completePart(partID: partID, finalBytes: 1) }
            let handOff = try? await localItems.handOff(recordID: record.id)
            refused.withLock { $0 = handOff }
        }

        #expect(try await manager.cancel(recordID: record.id) == false)

        #expect(refused.withLock { $0 } == .notReady)
        #expect(try await fixture.store.record(id: record.id) == nil)
        #expect(
            try await fixture.localItems.item(
                serverConnectionID: record.key.serverConnectionID,
                libraryItemId: record.key.libraryItemId) != nil)
    }

    /// A record the listener paused stays paused when its cancel finds it complete: it waits for
    /// their resume (#835).
    @Test func aCancelKeepsAPausedCompleteRecordPaused() async throws {
        let fixture = try await ManagerFixture()
        let manager = fixture.makeManager()
        let record = try await enqueue(LibraryItemFixtures.book(), fixture, manager)
        try await fixture.store.setState(.paused, forRecord: record.id)
        for part in record.parts { try await fixture.store.completePart(partID: part.id, finalBytes: 1) }

        #expect(try await manager.cancel(recordID: record.id) == false)

        #expect(try await fixture.store.record(id: record.id)?.state == .paused)
        #expect(
            try await fixture.localItems.item(
                serverConnectionID: record.key.serverConnectionID,
                libraryItemId: record.key.libraryItemId) == nil)
        #expect(!(await fixture.engine.calls.contains(.resume(record.id))))
    }

    /// The server renamed a file in case only. On a case-insensitive volume the replacement's
    /// `chapter.mp3` is the stored `Chapter.mp3`, so cancelling the replacement keeps it (on a
    /// case-sensitive one, the replacement's own file is kept too, for the sweep).
    @Test func cancellingACaseOnlyRenamedReplacementKeepsTheStoredFile() async throws {
        let fixture = try await ManagerFixture()
        let manager = fixture.makeManager()
        var file = LibraryItemFixtures.BookFile(ino: "101", path: "/audiobooks/Dune/Chapter.mp3", size: 1_000)
        let local = try await fixture.storeDownloaded(LibraryItemFixtures.book(files: [file], ebook: nil))
        let stored = try #require(local.files.first).relativePath
        try write(stored, fixture)
        file.path = "/audiobooks/Dune/chapter.mp3"
        let result = try await manager.enqueue(
            item: LibraryItemFixtures.book(files: [file], ebook: nil), episodeID: nil,
            connectionID: fixture.connectionID, replacingExisting: true)
        guard case .started(let replacementID) = result else { throw UnexpectedResult(result: result) }
        let replacement = try #require(try await fixture.store.record(id: replacementID))
        let renamed = try #require(replacement.parts.first { $0.kind == .audio }).destinationRelativePath
        try #require(renamed != stored && renamed.lowercased() == stored.lowercased())
        try write(renamed, fixture)

        #expect(try await manager.cancel(recordID: replacementID))

        #expect(exists(stored, fixture))
        #expect(exists(renamed, fixture))
    }

    /// Every part completed before the cancel: the engine is finalising the record, so it isn't
    /// deleted; the cancel resumes it, which hands it over (#835), and the download completes.
    @Test func cancelLeavesARecordTheEngineIsFinalising() async throws {
        let fixture = try await ManagerFixture()
        let manager = fixture.makeManager()
        try await manager.start()
        let item = LibraryItemFixtures.book()
        let record = try await enqueue(item, fixture, manager)
        for part in record.parts { try await fixture.store.completePart(partID: part.id, finalBytes: 1) }
        try await fixture.engine.settle(record.id)
        let events = await manager.events()

        #expect(try await manager.cancel(recordID: record.id) == false)
        #expect(await fixture.engine.calls.contains(.resume(record.id)))
        #expect(try await fixture.store.record(id: record.id) == nil)
        // The engine's own finalise finds it handed over.
        try await fixture.engine.finishSettling()

        let next = await events.next {
            switch $0 {
            case .completed, .recordRemoved: true
            default: false
            }
        }
        guard case .completed(record.id, _, let key) = next else {
            Issue.record("Unexpected \(String(describing: next))")
            return
        }
        #expect(key == fixture.key(item))
    }

    /// A refresh that read a record before a cancel deleted it reads again: nothing about the
    /// record is reported after its removal, and it isn't tracked again.
    @Test func aRefreshOverlappingACancelReportsNothingAfterTheRemoval() async throws {
        let fixture = try await ManagerFixture()
        let manager = fixture.makeManager()
        try await manager.start()
        let record = try await enqueue(LibraryItemFixtures.book(), fixture, manager)
        let other = try await enqueue(LibraryItemFixtures.podcast(), episodeID: "ep_1", fixture, manager)
        let events = await manager.events()
        fixture.holdRecordRead()

        fixture.engine.updateContinuation.yield(.partCompleted(partID: record.parts[0].id, recordID: record.id))
        #expect(await fixture.checkpoints.first { $0 == .recordRead(record.id) } != nil)
        #expect(try await manager.cancel(recordID: record.id))
        fixture.releaseRecordRead()
        fixture.engine.updateContinuation.yield(.partCompleted(partID: other.parts[0].id, recordID: other.id))

        #expect(await events.next { _ in true } == .recordRemoved(recordID: record.id))
        #expect(await events.next { _ in true } == .recordChanged(other))
    }

    /// Episode 2 was planned without a cover because episode 1's was on its way; cancelling
    /// episode 1 gives episode 2 a cover part, and starts it.
    @Test func cancellingTheCoverHolderHandsTheCoverOver() async throws {
        let fixture = try await ManagerFixture()
        let manager = fixture.makeManager()
        let item = LibraryItemFixtures.podcast()
        let first = try await enqueue(item, episodeID: "ep_1", fixture, manager)
        let second = try await enqueue(item, episodeID: "ep_2", fixture, manager)
        let cover = try #require(first.parts.last)
        try #require(cover.kind == .cover && !second.parts.contains { $0.kind == .cover })
        try write(first.parts[0].destinationRelativePath, fixture)
        let events = await manager.events()

        #expect(try await manager.cancel(recordID: first.id))

        let updated = try #require(try await fixture.store.record(id: second.id))
        let handed = try #require(updated.parts.last)
        #expect(updated.parts.dropLast() == second.parts[...])
        #expect(handed.kind == .cover)
        #expect(handed.id != cover.id)
        #expect(handed.serverPath == cover.serverPath)
        #expect(handed.destinationRelativePath == cover.destinationRelativePath)
        #expect(handed.state == .queued)
        #expect(updated.media.coverUpdatedAt == first.media.coverUpdatedAt)
        #expect(await fixture.engine.started.last == [handed.id])
        #expect(await events.next { _ in true } == .recordRemoved(recordID: first.id))
        #expect(await events.next { _ in true } == .recordChanged(updated))
        #expect(!exists(first.parts[0].destinationRelativePath, fixture))
    }

    /// A fetched cover goes over as it is, completed, and its file stays.
    @Test func aFetchedCoverIsHandedOverCompleted() async throws {
        let fixture = try await ManagerFixture()
        let manager = fixture.makeManager()
        let item = LibraryItemFixtures.podcast()
        let first = try await enqueue(item, episodeID: "ep_1", fixture, manager)
        let second = try await enqueue(item, episodeID: "ep_2", fixture, manager)
        let cover = try #require(first.parts.last)
        try write(cover.destinationRelativePath, fixture)
        try await fixture.store.completePart(partID: cover.id, finalBytes: 5)

        #expect(try await manager.cancel(recordID: first.id))

        let handed = try #require(try await fixture.store.record(id: second.id)?.parts.last)
        #expect(handed.kind == .cover)
        #expect(handed.state == .completed)
        #expect(handed.bytesWritten == 5)
        #expect(exists(cover.destinationRelativePath, fixture))
        #expect(await fixture.engine.started.count == 2)
    }

    /// A cancelled episode's cover part isn't handed over, nor its file removed, while the
    /// local item has the cover.
    @Test func cancelKeepsACoverTheLocalItemUses() async throws {
        let fixture = try await ManagerFixture()
        let manager = fixture.makeManager()
        let item = LibraryItemFixtures.podcast()
        let first = try await enqueue(item, episodeID: "ep_1", fixture, manager)
        let local = try await fixture.storeDownloaded(item, episodeID: "ep_2")
        let coverPath = try #require(local.coverRelativePath)
        try write(coverPath, fixture)

        #expect(try await manager.cancel(recordID: first.id))

        #expect(exists(coverPath, fixture))
        #expect(try await fixture.store.allRecords().isEmpty)
    }

    /// A cancel waits for an enqueue of the same item: the episode it was planning without a
    /// cover is saved before the cancel looks for a record to hand the cover to.
    @Test func cancelWaitsForAnEnqueueOfTheSameItem() async throws {
        let fixture = try await ManagerFixture()
        let manager = fixture.makeManager()
        let item = LibraryItemFixtures.podcast()
        let connectionID = fixture.connectionID
        let first = try await enqueue(item, episodeID: "ep_1", fixture, manager)
        #expect(await fixture.nextCheckpoint() == .capacity)
        fixture.capacity.hold()

        let second = Task { try await manager.enqueue(item: item, episodeID: "ep_2", connectionID: connectionID) }
        #expect(await fixture.nextCheckpoint() == .capacity)
        let cancel = Task { try await manager.cancel(recordID: first.id) }
        let reached = await fixture.nextCheckpoint()
        fixture.capacity.release()

        #expect(reached == .waiting(fixture.key(item)))
        #expect(try await cancel.value)
        guard case .started(let secondID) = try await second.value else {
            Issue.record("Not started")
            return
        }
        let record = try #require(try await fixture.store.record(id: secondID))
        #expect(record.parts.map(\.kind) == [.audio, .cover])
    }

    /// ``DownloadManager/start()`` doesn't wait for its repair of progress links: a link held
    /// up (by a busy progress store, or an operation holding the item) mustn't hold up a launch
    /// or a background wake (#835). The repair still runs.
    @Test func startDoesNotWaitForTheProgressLinkRepair() async throws {
        let fixture = try await ManagerFixture()
        let item = LibraryItemFixtures.book()
        let itemID = try await fixture.storeDownloaded(item).id
        let (held, release) = AsyncStream.makeStream(of: Void.self)
        let linker = FakeProgressLinker(recordingRepairs: true) { call in
            if case .repair = call {
                for await _ in held {}
            }
        }
        let manager = fixture.makeManager(progressLinking: linker)

        try await manager.start()

        #expect(linker.calls.isEmpty)
        release.finish()
        await manager.waitForStartupRepair()
        #expect(linker.calls == [.repair(fixture.key(item), itemID)])
    }

    /// The repair reads the item again once it holds it: one deleted after the repair listed
    /// the downloads, and before it took its hold, isn't linked again (#835).
    @Test func theProgressLinkRepairSkipsAnItemDeletedBeforeItsHold() async throws {
        let fixture = try await ManagerFixture()
        let item = LibraryItemFixtures.book()
        let itemID = try await fixture.storeDownloaded(item).id
        let linker = FakeProgressLinker(recordingRepairs: true)
        let manager = fixture.makeManager(progressLinking: linker)
        let (held, release) = AsyncStream.makeStream(of: Void.self)
        let (holding, holdingContinuation) = AsyncStream.makeStream(of: Void.self)
        let deletion = Task {
            await manager.holdingItem(fixture.key(item)) {
                holdingContinuation.yield()
                for await _ in held {}
                _ = try? await fixture.localItems.deleteItem(id: itemID)
            }
        }
        _ = await holding.first { _ in true }

        try await manager.start()
        #expect(await fixture.checkpoints.first { $0 == .waiting(fixture.key(item)) } != nil)
        release.finish()
        await deletion.value
        await manager.waitForStartupRepair()

        #expect(linker.calls.isEmpty)
    }

    /// Only downloaded media is linked: a book with only its cover isn't, and each downloaded
    /// episode of a podcast is.
    @Test func theProgressLinkRepairLinksEachDownloadedMedia() async throws {
        let fixture = try await ManagerFixture()
        // A book left with only its cover.
        try await fixture.storeDownloaded(LibraryItemFixtures.book())
        let context = ModelContext(fixture.container)
        for file in try context.fetch(FetchDescriptor<LocalFile>()) {
            context.delete(file)
        }
        try context.save()
        let book = try #require(try await fixture.localItems.allItems().first)
        try #require(book.files.isEmpty && book.coverRelativePath != nil)
        let podcast = LibraryItemFixtures.podcast()
        try await fixture.storeDownloaded(podcast, episodeID: "ep_1")
        let podcastID = try await fixture.storeDownloaded(podcast, episodeID: "ep_2").id
        let linker = FakeProgressLinker(recordingRepairs: true)
        let manager = fixture.makeManager(progressLinking: linker)

        try await manager.start()
        await manager.waitForStartupRepair()

        #expect(
            linker.calls == [
                .repair(fixture.key(podcast, episodeID: "ep_1"), podcastID),
                .repair(fixture.key(podcast, episodeID: "ep_2"), podcastID),
            ])
    }

    /// A key is downloaded as one local item at most, so the repair replaces a link to another
    /// item (one a failed detach left) with its download's.
    @Test func theProgressLinkRepairReplacesALinkToAnotherItem() async throws {
        let fixture = try await ManagerFixture()
        let item = LibraryItemFixtures.book()
        let itemID = try await fixture.storeDownloaded(item).id
        let progress = LocalProgressStore(modelContainer: fixture.container)
        let linker = LocalProgressStoreLinker(store: progress)
        try await progress.recordEdit(
            ProgressEdit(audio: .init(currentTime: 30, duration: 600, progress: 0.05)), for: fixture.key(item))
        try await linker.link(key: fixture.key(item), itemID: UUID())
        let manager = fixture.makeManager(progressLinking: linker)

        try await manager.start()
        await manager.waitForStartupRepair()

        #expect(try await progress.progress(for: fixture.key(item))?.localLibraryItemID == itemID)
    }

    @Test func linksProgressWhenARecordCompletes() async throws {
        let fixture = try await ManagerFixture()
        let linker = FakeProgressLinker()
        let manager = fixture.makeManager(progressLinking: linker)
        try await manager.start()
        let events = await manager.events()
        let item = LibraryItemFixtures.podcast()
        let record = try await enqueue(item, episodeID: "ep_1", fixture, manager)
        let itemID = try await fixture.storeDownloaded(item, episodeID: "ep_1").id

        fixture.engine.updateContinuation.yield(.recordComplete(recordID: record.id, itemID: itemID))

        let completed = await events.next {
            if case .completed = $0 { true } else { false }
        }
        #expect(completed == .completed(recordID: record.id, itemID: itemID, key: record.key))
        #expect(linker.calls == [.link(record.key, itemID)])
    }

    /// The local item was deleted while the engine finalised the record: the completion is
    /// reported as a removal, and the deleted item isn't linked.
    @Test func aRecordCompletingIntoADeletedItemIsRemoved() async throws {
        let fixture = try await ManagerFixture()
        let linker = FakeProgressLinker()
        let manager = fixture.makeManager(progressLinking: linker)
        try await manager.start()
        let item = LibraryItemFixtures.podcast()
        let record = try await enqueue(item, episodeID: "ep_1", fixture, manager)
        let local = try await fixture.storeDownloaded(item, episodeID: "ep_1")
        try await fixture.store.deleteRecord(record.id)
        #expect(try await manager.deleteLocalItem(id: local.id))
        let events = await manager.events()

        fixture.engine.updateContinuation.yield(.recordComplete(recordID: record.id, itemID: local.id))

        #expect(await events.next { _ in true } == .recordRemoved(recordID: record.id))
        #expect(linker.calls == [.detachItem(local.id)])
    }

    /// The episode was deleted before its completion was handled, and another episode keeps
    /// the item: the completion is reported as a removal, and the episode isn't linked.
    @Test func aRecordCompletingIntoADeletedEpisodeIsRemoved() async throws {
        let fixture = try await ManagerFixture()
        let linker = FakeProgressLinker()
        let manager = fixture.makeManager(progressLinking: linker)
        try await manager.start()
        let item = LibraryItemFixtures.podcast()
        let record = try await enqueue(item, episodeID: "ep_2", fixture, manager)
        try await fixture.storeDownloaded(item, episodeID: "ep_1")
        let local = try await fixture.storeDownloaded(item, episodeID: "ep_2")
        try await fixture.store.deleteRecord(record.id)
        #expect(try await manager.deleteEpisode(itemID: local.id, episodeId: "ep_2"))
        let events = await manager.events()

        fixture.engine.updateContinuation.yield(.recordComplete(recordID: record.id, itemID: local.id))

        #expect(await events.next { _ in true } == .recordRemoved(recordID: record.id))
        #expect(linker.calls == [.detachKey(record.key)])
    }

    /// A completion waits while an enqueue, control or deletion of its item runs.
    @Test func aCompletionWaitsForItsItem() async throws {
        let fixture = try await ManagerFixture()
        let manager = fixture.makeManager()
        try await manager.start()
        #expect(await fixture.nextCheckpoint() == .trackingRecords)
        let item = LibraryItemFixtures.podcast()
        let connectionID = fixture.connectionID
        let record = try await enqueue(item, episodeID: "ep_1", fixture, manager)
        #expect(await fixture.nextCheckpoint() == .capacity)
        let local = try await fixture.storeDownloaded(item, episodeID: "ep_1")
        fixture.capacity.hold()
        let second = Task { try await manager.enqueue(item: item, episodeID: "ep_2", connectionID: connectionID) }
        #expect(await fixture.nextCheckpoint() == .capacity)
        let events = await manager.events()

        fixture.engine.updateContinuation.yield(.recordComplete(recordID: record.id, itemID: local.id))
        let reached = await fixture.nextCheckpoint()
        fixture.capacity.release()

        #expect(reached == .waiting(fixture.key(item)))
        _ = try await second.value
        let completed = await events.next { if case .completed = $0 { true } else { false } }
        #expect(completed == .completed(recordID: record.id, itemID: local.id, key: record.key))
    }

    /// With the real engine: a completed part's file and a failed part's resume data go.
    @Test func cancelDeletesFilesAndResumeData() async throws {
        let gate = StubGate()
        let harness = try await DownloadHarness { request in
            request.url?.path().contains("/file/2/") == true
                ? .failure(resumeData: Data("resume".utf8), gate: gate) : .status(200)
        }
        let partIDs = [UUID(), UUID()]
        let record = try await harness.addRecord(parts: partIDs)
        let engine = harness.makeEngine(retryPolicy: RetryPolicy(baseDelay: .zero, maxDelay: .zero, maxRetries: 0))
        await engine.start(partIDs: partIDs)
        #expect(await engine.next { if case .partCompleted(partIDs[0], _) = $0 { true } else { false } } != nil)
        gate.open()
        #expect(await engine.nextPermanentFailure() != nil)
        let blob = harness.vault.fileURL(partID: partIDs[1]).path(percentEncoded: false)
        try #require(harness.fileExists("li_1/1.mp3") && FileManager.default.fileExists(atPath: blob))
        let manager = DownloadManager(
            store: harness.store, localItems: harness.localItems, engine: engine, locations: harness.locations,
            capacity: FakeCapacity(), clock: harness.clock)

        #expect(try await manager.cancel(recordID: record.id))

        #expect(try await harness.store.record(id: record.id) == nil)
        #expect(!harness.fileExists("li_1/1.mp3"))
        #expect(!harness.fileExists("li_1"))
        #expect(!FileManager.default.fileExists(atPath: blob))
    }

    // MARK: - Helpers

    private func enqueue(
        _ item: LibraryItem, episodeID: String? = nil, _ fixture: ManagerFixture, _ manager: DownloadManager
    ) async throws -> DownloadRecordDTO {
        let result = try await manager.enqueue(item: item, episodeID: episodeID, connectionID: fixture.connectionID)
        guard case .started(let id) = result else { throw UnexpectedResult(result: result) }
        return try #require(try await fixture.store.record(id: id))
    }
}

struct UnexpectedResult: Error {
    var result: DownloadManager.EnqueueResult
}

/// Writes a small file at `relativePath` under the fixture's downloads root.
func write(_ relativePath: String, _ fixture: ManagerFixture) throws {
    let url = try fixture.locations.fileURL(forRelativePath: relativePath)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("bytes".utf8).write(to: url)
}

func exists(_ relativePath: String, _ fixture: ManagerFixture) -> Bool {
    FileManager.default.fileExists(
        atPath: fixture.locations.downloadsRoot.appending(path: relativePath).path(percentEncoded: false))
}
