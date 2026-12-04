import ABSAPI
import ABSAppModel
import ABSCore
import ABSData
import ABSUI
import Foundation
import Observation
import SwiftUI
import Synchronization
import Testing

@testable import Audiobookshelf

@MainActor
@Suite(.timeLimit(.minutes(1))) struct ItemDetailPresentationTests {
    private let locale = Locale(identifier: "en_US")

    private func loadedModel(_ item: ABSCore.LibraryItem) async -> ItemDetailModel {
        let model = ItemDetailModel(
            itemID: item.id, service: PreviewItemDetailService(item: item, behavior: .succeed), cache: ProgressCache())
        await model.load()
        return model
    }

    // MARK: Play button

    @Test func playButtonLabels() {
        let play = ItemDetailPlayPresentation(button: .play, isMissing: false, canPlay: true)
        #expect(play == .init(button: .play, isMissing: false, canPlay: true))
        #expect(play.titleKey == "ButtonPlay")
        #expect(play.isEnabled)

        let resume = ItemDetailPlayPresentation(button: .resume, isMissing: false, canPlay: true)
        #expect(resume.titleKey == "ButtonItemDetailResume")
        #expect(resume.isEnabled)

        let again = ItemDetailPlayPresentation(button: .playAgain, isMissing: false, canPlay: true)
        #expect(again.titleKey == "ButtonItemDetailPlayAgain")
        #expect(again.systemImage == "arrow.counterclockwise")
        #expect(again.isEnabled)

        let pause = ItemDetailPlayPresentation(button: .playAgain, isMissing: false, canPlay: false, canPause: true)
        #expect(pause.titleKey == "ButtonPause")
        #expect(L10n.string(pause.titleKey, locale: locale) == "Pause")
        #expect(pause.systemImage == "pause.fill")
        #expect(pause.isEnabled)
        #expect(
            !ItemDetailPlayPresentation(button: .unavailable, isMissing: true, canPlay: true, canPause: true).isEnabled)
    }

    @Test func pauseTargetsOnlyTheCurrentRequestedBook() throws {
        let current = CurrentPlayback()
        let control = PreviewPlaybackControl(loaded: false)
        let server = UUID()
        let key = MediaKey(serverConnectionID: server, libraryItemId: "book")
        current.bind(control)
        control.phase = .loaded
        control.mediaKey = key
        control.isPlaybackRequested = true
        func target(_ id: String = "book", _ serverID: UUID? = server) -> ItemDetailPauseTarget? {
            ItemDetailPauseTarget(playback: current, serverID: serverID, itemID: id)
        }
        #expect(target() != nil)
        #expect(target("other") == nil)
        #expect(target("book", UUID()) == nil)
        control.mediaKey = MediaKey(serverConnectionID: server, libraryItemId: "book", episodeId: "episode")
        #expect(target() == nil)
        control.mediaKey = key
        control.isPlaybackRequested = false
        #expect(target() == nil)
        control.isPlaybackRequested = true
        let pause = try #require(target())
        pause.pause(ifCurrent: current)
        #expect(!control.isPlaybackRequested)
        #expect(target() == nil)
        current.bind(nil)
        #expect(target() == nil)
    }

    @Test func stalePauseAndPlayCannotCancelANewerRequestOrBinding() throws {
        let current = CurrentPlayback()
        let first = PreviewPlaybackControl(loaded: false)
        let second = PreviewPlaybackControl(loaded: false)
        let server = UUID()
        let key = MediaKey(serverConnectionID: server, libraryItemId: "book")
        let other = MediaKey(serverConnectionID: server, libraryItemId: "other")
        first.mediaKey = key
        first.phase = .loaded
        first.isPlaybackRequested = true
        current.bind(first)
        let pause = try #require(ItemDetailPauseTarget(playback: current, serverID: server, itemID: "book"))
        let snapshot = ItemDetailPlaybackSnapshot(current)
        first.pendingPlayKey = other
        first.playRequestCount += 1
        #expect(ItemDetailPauseTarget(playback: current, serverID: server, itemID: "book") == nil)
        #expect(ItemDetailPauseTarget(playback: current, serverID: server, itemID: "other") == nil)
        #expect(!snapshot.isCurrent(current))
        pause.pause(ifCurrent: current)
        #expect(first.isPlaybackRequested)
        #expect(first.pendingPlayKey == other)

        first.pendingPlayKey = nil
        let oldRequest = try #require(ItemDetailPauseTarget(playback: current, serverID: server, itemID: "book"))
        first.startGeneration += 1
        oldRequest.pause(ifCurrent: current)
        #expect(first.isPlaybackRequested)

        let rebound = try #require(ItemDetailPauseTarget(playback: current, serverID: server, itemID: "book"))
        current.bind(nil)
        current.bind(first)
        rebound.pause(ifCurrent: current)
        #expect(first.isPlaybackRequested)

        let oldBinding = try #require(ItemDetailPauseTarget(playback: current, serverID: server, itemID: "book"))
        second.mediaKey = key
        second.phase = .loaded
        second.isPlaybackRequested = true
        current.bind(second)
        oldBinding.pause(ifCurrent: current)
        #expect(second.isPlaybackRequested)
        #expect(ItemDetailPauseTarget(playback: current, serverID: server, itemID: "book") != nil)
        current.bind(nil)
        #expect(ItemDetailPauseTarget(playback: current, serverID: server, itemID: "book") == nil)
    }

    @Test func pendingFirstStartCannotBeControlled() async throws {
        let current = CurrentPlayback()
        let control = PreviewPlaybackControl(loaded: false)
        let recorder = PlayRecorder()
        let server = UUID()
        control.pendingPlayKey = MediaKey(serverConnectionID: server, libraryItemId: "book")
        control.isPlaybackRequested = true
        current.bind(control)
        #expect(ItemDetailPauseTarget(playback: current, serverID: server, itemID: "book") == nil)
        #expect(!ItemDetailPlaybackSnapshot.canStart(playback: current))
        try await ItemDetailPlaybackSnapshot(current).playIfCurrent(
            playback: current, action: recorder.action, itemID: "book", startTime: 1234)
        #expect(recorder.starts.isEmpty)
        #expect(control.isPlaybackRequested)
        #expect(control.pendingPlayKey?.libraryItemId == "book")
    }

    @Test func sameSessionPlayInvalidatesPauseAndFreshControlCanPause() throws {
        let current = CurrentPlayback()
        let control = PreviewPlaybackControl(loaded: false)
        let server = UUID()
        control.mediaKey = MediaKey(serverConnectionID: server, libraryItemId: "book")
        control.phase = .loaded
        control.session = PlaybackSession(id: "first", libraryItemId: "book", mediaType: .book)
        control.isPlaybackRequested = true
        current.bind(control)
        let target = try #require(ItemDetailPauseTarget(playback: current, serverID: server, itemID: "book"))
        let changed = Mutex(false)
        let snapshotChanged = Mutex(false)
        withObservationTracking {
            _ = ItemDetailPauseTarget(playback: current, serverID: server, itemID: "book")
        } onChange: {
            changed.withLock { $0 = true }
        }
        withObservationTracking {
            _ = ItemDetailPlaybackSnapshot(current)
        } onChange: {
            snapshotChanged.withLock { $0 = true }
        }
        control.playRequestCount += 1
        #expect(changed.withLock { $0 })
        #expect(snapshotChanged.withLock { $0 })
        target.pause(ifCurrent: current)
        #expect(control.isPlaybackRequested)
        let fresh = try #require(ItemDetailPauseTarget(playback: current, serverID: server, itemID: "book"))
        fresh.pause(ifCurrent: current)
        #expect(!control.isPlaybackRequested)

        control.isPlaybackRequested = true
        let oldSession = try #require(ItemDetailPauseTarget(playback: current, serverID: server, itemID: "book"))
        control.session = PlaybackSession(id: "second", libraryItemId: "book", mediaType: .book)
        oldSession.pause(ifCurrent: current)
        #expect(control.isPlaybackRequested)
    }

    @Test func stalePauseDoesNotCancelANewerSameBookPolicyCheck() throws {
        let current = CurrentPlayback()
        let control = PreviewPlaybackControl(loaded: false)
        let server = UUID()
        let key = MediaKey(serverConnectionID: server, libraryItemId: "book")
        control.phase = .loaded
        control.mediaKey = key
        control.session = PlaybackSession(id: "old", libraryItemId: "book", mediaType: .book)
        control.isPlaybackRequested = true
        current.bind(control)
        let stale = try #require(ItemDetailPauseTarget(playback: current, serverID: server, itemID: "book"))
        control.pendingPlayKey = key
        control.playRequestCount += 1
        stale.pause(ifCurrent: current)
        #expect(control.isPlaybackRequested)
        #expect(control.pendingPlayKey == key)
        #expect(ItemDetailPauseTarget(playback: current, serverID: server, itemID: "book") == nil)
        #expect(!ItemDetailPlaybackSnapshot.canStart(playback: current))
    }

    @Test func startingAndCatchUpAreNonInteractive() async throws {
        let current = CurrentPlayback()
        let control = PreviewPlaybackControl(loaded: false)
        let recorder = PlayRecorder()
        let server = UUID()
        let key = MediaKey(serverConnectionID: server, libraryItemId: "book")
        control.mediaKey = key
        control.phase = .starting
        control.currentTime = 1_234
        current.bind(control)
        func button(_ serverID: UUID = server, _ id: String = "book") -> ItemDetailModel.PlayButton {
            ItemDetailPlayPresentation.button(.playAgain, playback: current, serverID: serverID, itemID: id)
        }
        #expect(button() == .playAgain)
        let presentation = ItemDetailPlayPresentation(
            button: button(), isMissing: false, canPlay: ItemDetailPlaybackSnapshot.canStart(playback: current))
        #expect(!presentation.isEnabled)
        let start = ItemDetailPlayPresentation.startTime(for: button())
        try await ItemDetailPlaybackSnapshot(current).playIfCurrent(
            playback: current, action: recorder.action, itemID: "book", startTime: start)
        #expect(recorder.starts.isEmpty)
        #expect(control.currentTime == 1_234)
        #expect(button(UUID()) == .playAgain)
        #expect(button(server, "other") == .playAgain)
        control.mediaKey = MediaKey(serverConnectionID: server, libraryItemId: "book", episodeId: "ep")
        #expect(button() == .playAgain)
        control.mediaKey = key
        control.pendingPlayKey = MediaKey(serverConnectionID: server, libraryItemId: "other")
        #expect(button() == .playAgain)
        control.pendingPlayKey = nil
        control.phase = .loaded
        control.isStartingPlayback = true
        control.isPlaybackRequested = true
        #expect(!ItemDetailPlaybackSnapshot.canStart(playback: current))
        #expect(ItemDetailPauseTarget(playback: current, serverID: server, itemID: "book") == nil)
        try await ItemDetailPlaybackSnapshot(current).playIfCurrent(
            playback: current, action: recorder.action, itemID: "book", startTime: 0)
        #expect(recorder.starts.isEmpty)
        control.isStartingPlayback = false
        #expect(ItemDetailPauseTarget(playback: current, serverID: server, itemID: "book") != nil)
        #expect(
            ItemDetailPlayPresentation.button(.unavailable, playback: current, serverID: server, itemID: "book")
                == .unavailable)
    }

    @Test func staleActionsCannotUndoPauseResumeCycles() async throws {
        let current = CurrentPlayback()
        let control = PreviewPlaybackControl(loaded: false)
        let recorder = PlayRecorder()
        let server = UUID()
        control.phase = .loaded
        control.mediaKey = MediaKey(serverConnectionID: server, libraryItemId: "book")
        control.session = PlaybackSession(id: "session", libraryItemId: "book", mediaType: .book)
        control.isPlaybackRequested = true
        current.bind(control)
        let stalePause = try #require(ItemDetailPauseTarget(playback: current, serverID: server, itemID: "book"))
        let changed = Mutex(false)
        withObservationTracking {
            _ = ItemDetailPauseTarget(playback: current, serverID: server, itemID: "book")
        } onChange: {
            changed.withLock { $0 = true }
        }
        control.pause()
        await control.resume(rewindingBy: nil)
        #expect(control.playRequestCount == 0)
        #expect(changed.withLock { $0 })
        stalePause.pause(ifCurrent: current)
        #expect(control.isPlaybackRequested)
        let fresh = try #require(ItemDetailPauseTarget(playback: current, serverID: server, itemID: "book"))
        fresh.pause(ifCurrent: current)
        #expect(!control.isPlaybackRequested)

        let snapshot = ItemDetailPlaybackSnapshot(current)
        let (gate, release) = AsyncStream<Void>.makeStream()
        let queued = Task {
            for await _ in gate { break }
            try await snapshot.playIfCurrent(playback: current, action: recorder.action, itemID: "book", startTime: nil)
        }
        await control.resume(rewindingBy: nil)
        control.pause()
        release.yield(())
        release.finish()
        try await queued.value
        #expect(recorder.starts.isEmpty)
        #expect(!control.isPlaybackRequested)
        try await ItemDetailPlaybackSnapshot(current).playIfCurrent(
            playback: current, action: recorder.action, itemID: "book", startTime: nil)
        #expect(recorder.starts.count == 1)
    }

    @Test func resumeTargetsOnlyTheLoadedPausedBook() async throws {
        let current = CurrentPlayback()
        let control = PreviewPlaybackControl(loaded: false)
        let server = UUID()
        let key = MediaKey(serverConnectionID: server, libraryItemId: "book")
        control.phase = .loaded
        control.mediaKey = key
        control.session = PlaybackSession(id: "session", libraryItemId: "book", mediaType: .book)
        control.currentTime = 1234
        current.bind(control)
        func target(_ serverID: UUID = server, _ itemID: String = "book") -> ItemDetailResumeTarget? {
            ItemDetailResumeTarget(playback: current, serverID: serverID, itemID: itemID)
        }
        #expect(target(UUID()) == nil)
        #expect(target(server, "other") == nil)
        for fallback: ItemDetailModel.PlayButton in [.play, .resume, .playAgain] {
            #expect(
                ItemDetailPlayPresentation.button(fallback, playback: current, serverID: server, itemID: "book")
                    == .resume)
        }
        control.mediaKey = MediaKey(serverConnectionID: server, libraryItemId: "book", episodeId: "episode")
        #expect(target() == nil)
        control.mediaKey = key
        control.pendingPlayKey = key
        #expect(target() == nil)
        control.pendingPlayKey = nil
        control.phase = .starting
        #expect(target() == nil)
        control.phase = .loaded
        control.isStartingPlayback = true
        #expect(target() == nil)
        control.isStartingPlayback = false
        control.isAtEnd = true
        #expect(target() != nil)
        control.isAtEnd = false
        let resume = try #require(target())
        await resume.resume(ifCurrent: current, whileAvailable: { true })
        #expect(control.isPlaying)
        #expect(control.currentTime == 1234)
        #expect(control.session?.id == "session")
        #expect(control.playRequestCount == 0)
        #expect(target() == nil)
    }

    @Test(
        arguments: [
            "cycle", "requested", "session", "generation", "request", "pendingSame", "pendingOther",
            "starting", "catchUp", "ended", "item", "account", "episode", "rebind", "unbind",
        ], [false, true])
    func queuedResumeRejectsChangedPlayback(change: String, ended: Bool) async throws {
        let current = CurrentPlayback()
        let control = PreviewPlaybackControl(loaded: false)
        let server = UUID()
        let key = MediaKey(serverConnectionID: server, libraryItemId: "book")
        control.phase = .loaded
        control.isAtEnd = ended
        control.mediaKey = key
        control.session = PlaybackSession(id: "session", libraryItemId: "book", mediaType: .book)
        current.bind(control)
        let resume = try #require(ItemDetailResumeTarget(playback: current, serverID: server, itemID: "book"))
        let (gate, release) = AsyncStream<Void>.makeStream()
        let queued = Task {
            for await _ in gate { break }
            await resume.resume(ifCurrent: current, whileAvailable: { true })
        }
        switch change {
        case "cycle":
            await control.resume(rewindingBy: nil)
            control.pause()
        case "requested": await control.resume(rewindingBy: nil)
        case "session": control.session = PlaybackSession(id: "new", libraryItemId: "book", mediaType: .book)
        case "generation": control.startGeneration += 1
        case "request": control.playRequestCount += 1
        case "pendingSame": control.pendingPlayKey = key
        case "pendingOther": control.pendingPlayKey = MediaKey(serverConnectionID: server, libraryItemId: "other")
        case "starting": control.phase = .starting
        case "catchUp": control.isStartingPlayback = true
        case "ended": control.isAtEnd.toggle()
        case "item": control.mediaKey = MediaKey(serverConnectionID: server, libraryItemId: "other")
        case "account": control.mediaKey = MediaKey(serverConnectionID: UUID(), libraryItemId: "book")
        case "episode":
            control.mediaKey = MediaKey(serverConnectionID: server, libraryItemId: "book", episodeId: "episode")
        case "rebind": current.bind(control)
        case "unbind": current.bind(nil)
        default: Issue.record("Unknown playback change")
        }
        let intent = control.playbackIntentRevision
        release.yield(())
        release.finish()
        await queued.value
        #expect(control.playbackIntentRevision == intent)
    }

    @Test(arguments: [false, true], [false, true])
    func queuedResumeOrReplayRechecksAvailability(removed: Bool, ended: Bool) async throws {
        let item = ItemDetailPreviewData.book
        let service = ScriptedItemService(item: item)
        let model = ItemDetailModel(itemID: item.id, service: service, cache: ProgressCache())
        await model.load()
        let gone = ItemDetailGoneState()
        let current = CurrentPlayback()
        let control = PreviewPlaybackControl(loaded: false)
        let server = UUID()
        control.phase = .loaded
        control.mediaKey = MediaKey(serverConnectionID: server, libraryItemId: item.id)
        control.session = PlaybackSession(id: "session", libraryItemId: item.id, mediaType: .book)
        control.currentTime = 1234
        control.isAtEnd = ended
        current.bind(control)
        #expect(model.playButton != .unavailable)
        let resume = try #require(ItemDetailResumeTarget(playback: current, serverID: server, itemID: item.id))
        let (gate, release) = AsyncStream<Void>.makeStream()
        let queued = Task {
            for await _ in gate { break }
            await resume.resume(ifCurrent: current) {
                !gone.isGone(ItemDetailGoneState.Snapshot(model: model)) && model.playButton != .unavailable
            }
        }
        if removed {
            await service.fail(with: APIError.notFound)
        } else {
            await service.replaceItem(
                ABSCore.LibraryItem(
                    id: item.id, libraryId: item.libraryId, mediaType: .book,
                    media: .book(
                        Book(id: "book", metadata: BookMetadata(title: "Book"), tracks: [], numTracks: 0))))
        }
        await model.load()
        #expect(gone.isGone(ItemDetailGoneState.Snapshot(model: model)) || model.playButton == .unavailable)
        release.yield(())
        release.finish()
        await queued.value
        #expect(!control.isPlaybackRequested)
        #expect(control.playbackIntentRevision == 0)
        #expect(control.currentTime == 1234)
    }

    @Test func endedCurrentBookOverridesStaleProgressButNotUnavailableOrOtherMedia() async throws {
        let current = CurrentPlayback()
        let control = PreviewPlaybackControl(loaded: false)
        let recorder = PlayRecorder()
        let server = UUID()
        control.mediaKey = MediaKey(serverConnectionID: server, libraryItemId: "book")
        control.phase = .loaded
        control.isAtEnd = true
        current.bind(control)
        for stale in [ItemDetailModel.PlayButton.play, .resume, .playAgain] {
            let button = ItemDetailPlayPresentation.button(stale, playback: current, serverID: server, itemID: "book")
            #expect(button == .playAgain)
            #expect(ItemDetailPlayPresentation.startTime(for: button) == 0)
        }
        let button = ItemDetailPlayPresentation.button(.resume, playback: current, serverID: server, itemID: "book")
        try await ItemDetailPlaybackSnapshot(current).playIfCurrent(
            playback: current, action: recorder.action, itemID: "book",
            startTime: ItemDetailPlayPresentation.startTime(for: button))
        #expect(recorder.starts.first?.time == 0)
        #expect(
            ItemDetailPlayPresentation.button(.unavailable, playback: current, serverID: server, itemID: "book")
                == .unavailable)
        #expect(
            ItemDetailPlayPresentation.button(.resume, playback: current, serverID: UUID(), itemID: "book") == .resume)
        #expect(
            ItemDetailPlayPresentation.button(.resume, playback: current, serverID: server, itemID: "other") == .resume)
        control.mediaKey = MediaKey(serverConnectionID: server, libraryItemId: "book", episodeId: "ep")
        #expect(
            ItemDetailPlayPresentation.button(.resume, playback: current, serverID: server, itemID: "book") == .resume)
        control.mediaKey = MediaKey(serverConnectionID: server, libraryItemId: "book")
        control.pendingPlayKey = MediaKey(serverConnectionID: server, libraryItemId: "other")
        #expect(
            ItemDetailPlayPresentation.button(.resume, playback: current, serverID: server, itemID: "book") == .resume)
    }

    @Test func aDifferentPendingPlayDisablesOldBookEvenWhenAlreadyDisplayed() async throws {
        let current = CurrentPlayback()
        let control = PreviewPlaybackControl(loaded: false)
        let recorder = PlayRecorder()
        let server = UUID()
        control.mediaKey = MediaKey(serverConnectionID: server, libraryItemId: "a")
        control.session = PlaybackSession(id: "a", libraryItemId: "a", mediaType: .book)
        current.bind(control)
        for requested in [false, true] {
            control.isPlaybackRequested = requested
            let before = ItemDetailPlaybackSnapshot(current)
            control.pendingPlayKey = MediaKey(serverConnectionID: server, libraryItemId: "b")
            control.playRequestCount += 1
            #expect(!ItemDetailPlaybackSnapshot.canStart(playback: current))
            let after = ItemDetailPlaybackSnapshot(current)
            let presentation = ItemDetailPlayPresentation(
                button: .resume, isMissing: false, canPlay: ItemDetailPlaybackSnapshot.canStart(playback: current))
            #expect(!presentation.isEnabled)
            try await before.playIfCurrent(playback: current, action: recorder.action, itemID: "a", startTime: nil)
            try await after.playIfCurrent(playback: current, action: recorder.action, itemID: "a", startTime: nil)
            #expect(recorder.starts.isEmpty)
            #expect(control.pendingPlayKey?.libraryItemId == "b")
            control.pendingPlayKey = nil
        }
    }

    @Test func pausedReplayResumesButFinishedAndOtherSessionsStillPlayAgain() async throws {
        let current = CurrentPlayback()
        let control = PreviewPlaybackControl(loaded: false)
        let recorder = PlayRecorder()
        let server = UUID()
        let key = MediaKey(serverConnectionID: server, libraryItemId: "book")
        control.mediaKey = key
        control.phase = .loaded
        control.isAtEnd = true
        current.bind(control)
        func button(_ serverID: UUID = server, _ id: String = "book") -> ItemDetailModel.PlayButton {
            ItemDetailPlayPresentation.button(.playAgain, playback: current, serverID: serverID, itemID: id)
        }
        #expect(button() == .playAgain)
        #expect(ItemDetailPlayPresentation.startTime(for: button()) == 0)
        // A replay starts, then pauses while the cache still says finished.
        control.isAtEnd = false
        control.isPlaybackRequested = true
        #expect(ItemDetailPauseTarget(playback: current, serverID: server, itemID: "book") != nil)
        control.isPlaybackRequested = false
        #expect(button() == .resume)
        let start = ItemDetailPlayPresentation.startTime(for: button())
        #expect(start == nil)
        try await ItemDetailPlaybackSnapshot(current).playIfCurrent(
            playback: current, action: recorder.action, itemID: "book", startTime: start)
        #expect(recorder.starts.count == 1)
        #expect(recorder.starts.first?.time == nil)
        #expect(button(UUID()) == .playAgain)
        #expect(button(server, "other") == .playAgain)
        control.mediaKey = MediaKey(serverConnectionID: server, libraryItemId: "book", episodeId: "episode")
        #expect(button() == .playAgain)
        control.mediaKey = key
        control.pendingPlayKey = MediaKey(serverConnectionID: server, libraryItemId: "other")
        #expect(button() == .playAgain)
        control.pendingPlayKey = nil
        control.phase = .unloaded
        #expect(button() == .playAgain)
        current.bind(nil)
        #expect(button() == .playAgain)
    }

    @Test func queuedPlayRevalidatesBeforeDispatch() async throws {
        let current = CurrentPlayback()
        let control = PreviewPlaybackControl(loaded: false)
        let recorder = PlayRecorder()
        let server = UUID()
        let key = MediaKey(serverConnectionID: server, libraryItemId: "book")
        control.mediaKey = key
        control.phase = .loaded
        control.session = PlaybackSession(id: "one", libraryItemId: "book", mediaType: .book)
        current.bind(control)

        // Same key and session: the new request counter alone distinguishes a newer play.
        let same = ItemDetailPlaybackSnapshot(current)
        let task = Task {
            try await same.playIfCurrent(playback: current, action: recorder.action, itemID: "book", startTime: 0)
        }
        control.playRequestCount += 1
        try await task.value
        #expect(recorder.starts.isEmpty)

        let differentSession = ItemDetailPlaybackSnapshot(current)
        control.session = PlaybackSession(id: "two", libraryItemId: "book", mediaType: .book)
        try await differentSession.playIfCurrent(
            playback: current, action: recorder.action, itemID: "book", startTime: 0)
        #expect(recorder.starts.isEmpty)

        let differentKey = ItemDetailPlaybackSnapshot(current)
        control.pendingPlayKey = MediaKey(serverConnectionID: server, libraryItemId: "other")
        try await differentKey.playIfCurrent(playback: current, action: recorder.action, itemID: "book", startTime: 0)
        #expect(recorder.starts.isEmpty)
        control.pendingPlayKey = nil
        try await ItemDetailPlaybackSnapshot(current).playIfCurrent(
            playback: current, action: recorder.action, itemID: "book", startTime: 0)
        #expect(recorder.starts.count == 1)
        #expect(recorder.starts.first?.time == 0)
    }

    @Test func playbackChangesInvalidateTheDetailAndFinishedPlaybackReturnsPlayAgain() {
        let current = CurrentPlayback()
        let control = PreviewPlaybackControl(loaded: false)
        let server = UUID()
        control.mediaKey = MediaKey(serverConnectionID: server, libraryItemId: "book")
        control.phase = .starting
        control.isPlaybackRequested = true
        current.bind(control)
        func target() -> ItemDetailPauseTarget? {
            ItemDetailPauseTarget(playback: current, serverID: server, itemID: "book")
        }
        #expect(target() == nil)
        control.phase = .loaded
        #expect(target() != nil)
        let changed = Mutex(false)
        withObservationTracking {
            _ = target()
        } onChange: {
            changed.withLock { $0 = true }
        }
        control.isPlaybackRequested = false
        #expect(changed.withLock { $0 })
        #expect(target() == nil)
        let finished = ItemDetailPlayPresentation(button: .playAgain, isMissing: false, canPlay: true)
        #expect(finished.titleKey == "ButtonItemDetailPlayAgain")
        current.bind(nil)
        #expect(target() == nil)
    }

    @Test func playIsDisabledWithoutAudioOrPlayItem() {
        let noAudio = ItemDetailPlayPresentation(button: .unavailable, isMissing: false, canPlay: true)
        #expect(noAudio.titleKey == "ButtonPlay")
        #expect(!noAudio.isEnabled)

        let missing = ItemDetailPlayPresentation(button: .unavailable, isMissing: true, canPlay: true)
        #expect(missing.titleKey == "LabelMissing")
        #expect(!missing.isEnabled)

        for button in [ItemDetailModel.PlayButton.play, .resume, .playAgain] {
            #expect(!ItemDetailPlayPresentation(button: button, isMissing: false, canPlay: false).isEnabled)
        }
    }

    // MARK: Layout

    @Test func twoColumnsNeedRoomForTheTextColumn() {
        #expect(ItemDetailLayout.twoColumnMinimumWidth == 676)
    }

    @Test func macOSStacksWhenTheWindowIsNarrow() {
        // macOS has no size class.
        #expect(ItemDetailLayout.usesStackedLayout(width: 400, sizeClass: nil))
        #expect(ItemDetailLayout.usesStackedLayout(width: 675, sizeClass: nil))
        #expect(!ItemDetailLayout.usesStackedLayout(width: 676, sizeClass: nil))
        #expect(!ItemDetailLayout.usesStackedLayout(width: 1_200, sizeClass: nil))
        #expect(!ItemDetailLayout.usesStackedLayout(width: nil, sizeClass: nil))
    }

    @Test func iOSCompactAlwaysStacksAndRegularStacksOnlyWhenNarrow() {
        for width in [nil, 320, 1_024] as [CGFloat?] {
            #expect(ItemDetailLayout.usesStackedLayout(width: width, sizeClass: .compact))
        }
        #expect(!ItemDetailLayout.usesStackedLayout(width: nil, sizeClass: .regular))
        #expect(!ItemDetailLayout.usesStackedLayout(width: 834, sizeClass: .regular))
        #expect(ItemDetailLayout.usesStackedLayout(width: 500, sizeClass: .regular))
    }

    // MARK: Progress

    @Test func noProgressShowsNothing() {
        #expect(
            ItemDetailProgressText(fraction: 0, isFinished: false, timeRemaining: nil, finishedAt: nil, locale: locale)
                == nil)
    }

    @Test func inProgressShowsPercentAndTimeRemaining() throws {
        let text = try #require(
            ItemDetailProgressText(
                fraction: 0.424, isFinished: false, timeRemaining: 3 * 3_600 + 20 * 60, finishedAt: nil, locale: locale)
        )
        #expect(text.percent == "42%")
        #expect(text.detail == "3h 20m remaining")
    }

    /// The template comes from the supplied locale too, not the app's language (English here).
    @Test func progressTextUsesTheSuppliedLanguage() throws {
        let german = Locale(identifier: "de_DE")
        let text = try #require(
            ItemDetailProgressText(
                fraction: 0.424, isFinished: false, timeRemaining: 3 * 3_600 + 20 * 60, finishedAt: nil, locale: german)
        )
        let duration = DurationStyle.elapsed(showSeconds: false).string(3 * 3_600 + 20 * 60, locale: german)
        #expect(text.detail == "\(duration) verbleibend")
    }

    @Test func progressIsClampedToOneHundredPercent() throws {
        let over = try #require(
            ItemDetailProgressText(
                fraction: 1.7, isFinished: false, timeRemaining: nil, finishedAt: nil, locale: locale))
        #expect(over.percent == "100%")
        #expect(over.detail == nil)
        #expect(
            ItemDetailProgressText(
                fraction: -0.2, isFinished: false, timeRemaining: nil, finishedAt: nil, locale: locale)
                == nil)
    }

    @Test func finishedShowsFullAndTheDate() throws {
        // Noon local time, so the day is the same in every time zone the tests run in.
        let date = try #require(Calendar.current.date(from: DateComponents(year: 2025, month: 11, day: 1, hour: 12)))
        let text = try #require(
            ItemDetailProgressText(
                fraction: 0.3, isFinished: true, timeRemaining: nil, finishedAt: date, locale: locale))
        #expect(text.percent == "100%")
        #expect(text.detail == "Finished Nov 1, 2025")

        let undated = try #require(
            ItemDetailProgressText(fraction: 1, isFinished: true, timeRemaining: nil, finishedAt: nil, locale: locale))
        #expect(undated.detail == nil)
    }

    // MARK: Errors

    @Test func notFoundIsOnlyA404() {
        #expect(ItemDetailLoadError.isNotFound(APIError.notFound))
        #expect(!ItemDetailLoadError.isNotFound(APIError.timedOut))
        #expect(!ItemDetailLoadError.isNotFound(CancellationError()))
        #expect(!ItemDetailLoadError.isNotFound(nil))
    }

    @Test func refreshFailureBannerSaysWhenTheItemIsGone() async {
        let service = ScriptedItemService(item: ItemDetailPreviewData.book)
        let model = ItemDetailModel(itemID: ItemDetailPreviewData.book.id, service: service, cache: ProgressCache())
        var gone = ItemDetailGoneState()
        func isGone() -> Bool {
            let snapshot = ItemDetailGoneState.Snapshot(model: model)
            gone.update(snapshot)
            return gone.isGone(snapshot)
        }
        await model.load()
        #expect(ItemDetailRefreshFailure(model: model, isGone: isGone()) == nil)

        await service.fail(with: APIError.timedOut)
        await model.load()
        #expect(!isGone())
        #expect(
            ItemDetailRefreshFailure(model: model, isGone: isGone())?.messageKey == "MessageItemDetailRefreshFailed")

        await service.fail(with: APIError.notFound)
        await model.load()
        #expect(isGone())
        #expect(ItemDetailRefreshFailure(model: model, isGone: isGone())?.messageKey == "MessageItemDetailNotFound")
    }

    @Test func goneItemStaysGoneUntilAReloadSucceeds() async throws {
        let service = ScriptedItemService(item: ItemDetailPreviewData.book)
        let model = ItemDetailModel(itemID: ItemDetailPreviewData.book.id, service: service, cache: ProgressCache())
        var gone = ItemDetailGoneState()
        func isGone() -> Bool {
            let snapshot = ItemDetailGoneState.Snapshot(model: model)
            gone.update(snapshot)
            return gone.isGone(snapshot)
        }
        await model.load()
        #expect(!isGone())
        await service.fail(with: APIError.notFound)
        await model.load()
        #expect(isGone())

        // Retry, held at the server: the banner hides, but Play stays disabled.
        await service.hold()
        let retry = Task { await model.load() }
        await service.waitForHeldRequest()
        #expect(model.isLoading)
        #expect(ItemDetailRefreshFailure(model: model, isGone: isGone()) == nil)
        #expect(isGone())
        #expect(!ItemDetailPlayPresentation(button: model.playButton, isMissing: false, canPlay: !isGone()).isEnabled)

        // The retry fails another way: still gone, and the banner says so.
        await service.fail(with: APIError.timedOut)
        await service.release()
        await retry.value
        #expect(isGone())
        #expect(ItemDetailRefreshFailure(model: model, isGone: isGone())?.messageKey == "MessageItemDetailNotFound")

        // Another retry succeeds: Play is enabled again.
        await service.succeed()
        await service.hold()
        let success = Task { await model.load() }
        await service.waitForHeldRequest()
        #expect(isGone())
        await service.release()
        await success.value
        #expect(!isGone())
        #expect(ItemDetailRefreshFailure(model: model, isGone: isGone()) == nil)
        #expect(ItemDetailPlayPresentation(button: model.playButton, isMissing: false, canPlay: !isGone()).isEnabled)
    }

    @Test func playFailureIgnoresCancellation() {
        #expect(ItemDetailPlayFailure(error: CancellationError()) == nil)
        #expect(
            ItemDetailPlayFailure(error: APIError.timedOut)?.message == APIError.timedOut.localizedDescription)
    }

    // MARK: Metadata

    @Test func metadataLinksOpenTheirRoutes() async throws {
        let model = await loadedModel(ItemDetailPreviewData.book)
        let details = try #require(model.details)
        let rows = ItemDetailMetadataRow.rows(for: details, locale: locale)

        #expect(
            rows.map(\.labelKey) == [
                "LabelAuthor", "LabelSeries", "LabelDuration", "LabelNarrators", "LabelGenres", "LabelTags",
                "LabelItemDetailPublisher", "LabelPublishYear", "LabelLanguage", "LabelSize",
            ])
        let byLabel = Dictionary(uniqueKeysWithValues: rows.map { ($0.labelKey, $0.values) })
        #expect(byLabel["LabelAuthor"] == [.link("Edgar Rice Burroughs", .author(id: "aut_burroughs"))])
        #expect(byLabel["LabelSeries"] == [.link("Barsoom #1", .series(id: "ser_barsoom"))])
        #expect(
            byLabel["LabelNarrators"] == [
                .link("Grover Gardner", .libraryFilter(kind: .narrators, value: "Grover Gardner")),
                .link("Stefan Rudnicki", .libraryFilter(kind: .narrators, value: "Stefan Rudnicki")),
            ])
        #expect(
            byLabel["LabelGenres"]?.first
                == .link("Science Fiction", .libraryFilter(kind: .genres, value: "Science Fiction")))
        #expect(
            byLabel["LabelTags"]?.first == .link("Public Domain", .libraryFilter(kind: .tags, value: "Public Domain")))
        #expect(byLabel["LabelPublishYear"] == [.text("1917")])
        #expect(rows.first { $0.labelKey == "LabelNarrators" }?.spokenText == nil)
    }

    @Test func durationIsSpokenInFull() async throws {
        let model = await loadedModel(ItemDetailPreviewData.book)
        let rows = ItemDetailMetadataRow.rows(for: try #require(model.details), locale: locale)
        let duration = try #require(rows.first { $0.labelKey == "LabelDuration" })
        #expect(duration.values == [.text("9h 6m", spoken: "9 hours, 6 minutes")])
        #expect(duration.spokenText == "9 hours, 6 minutes")
    }

    @Test func singleNamesUseSingularLabels() async throws {
        let item = ItemDetailPreviewData.makeBook(
            authors: [Author(id: "aut_1", name: "One"), Author(id: "aut_2", name: "Two")], narrators: ["Solo"])
        let model = await loadedModel(item)
        let labels = ItemDetailMetadataRow.rows(for: try #require(model.details), locale: locale).map(\.labelKey)
        #expect(labels.contains("LabelAuthors"))
        #expect(!labels.contains("LabelAuthor"))
        #expect(labels.contains("LabelNarrator"))
        #expect(!labels.contains("LabelNarrators"))
    }

    @Test func duplicateNarratorsAreKept() async throws {
        let model = await loadedModel(ItemDetailPreviewData.makeBook(narrators: ["Echo", "Echo"]))
        let rows = ItemDetailMetadataRow.rows(for: try #require(model.details), locale: locale)
        let link = ItemDetailMetadataRow.Value.link("Echo", .libraryFilter(kind: .narrators, value: "Echo"))
        #expect(rows.first { $0.labelKey == "LabelNarrators" }?.values == [link, link])
    }

    /// #688: item detail shows a size through the same helper, so the same units, as Downloads.
    @Test func sizeMatchesDownloads() async throws {
        let model = await loadedModel(ItemDetailPreviewData.makeBook(size: 432_103_424))
        let rows = ItemDetailMetadataRow.rows(for: try #require(model.details), locale: locale)
        let size = ByteCountFormatting.string(fromBytes: 432_103_424, locale: locale)
        #expect(size == "432.1 MB")
        #expect(rows.first { $0.labelKey == "LabelSize" }?.values == [.text(size)])
    }

    @Test func zeroSizeIsLeftOut() async throws {
        let model = await loadedModel(ItemDetailPreviewData.makeBook(size: 0))
        let labels = ItemDetailMetadataRow.rows(for: try #require(model.details), locale: locale).map(\.labelKey)
        #expect(!labels.contains("LabelSize"))
    }

    @Test func metadataLeavesOutEmptyRows() async throws {
        let model = await loadedModel(ItemDetailPreviewData.ebookOnly)
        let details = try #require(model.details)
        #expect(ItemDetailMetadataRow.rows(for: details, locale: locale).map(\.labelKey) == ["LabelAuthor"])
    }

    // MARK: Chapters

    @Test func chapterTimestampsUnderAndOverOneHour() {
        let short = ItemDetailChapterPresentation(
            chapter: .init(id: 1, chapterID: 1, title: "Intro", start: 245.9, duration: 59), position: 1,
            bookTitle: "Book", playbackStart: 245.9, locale: locale)
        #expect(short.title == "Intro")
        #expect(short.startText == "4:05")
        #expect(short.durationText == "0:59")
        #expect(short.accessibilityLabel == "Intro, starts at 4 minutes, 5 seconds, duration 59 seconds")

        let long = ItemDetailChapterPresentation(
            chapter: .init(id: 2, chapterID: 2, title: "Late", start: 3_723, duration: 3_600), position: 2,
            bookTitle: "Book", playbackStart: 3_723, locale: locale)
        #expect(long.startText == "1:02:03")
        #expect(long.durationText == "1:00:00")
        #expect(long.accessibilityLabel == "Late, starts at 1 hour, 2 minutes, 3 seconds, duration 1 hour")
    }

    @Test func untitledChapterUsesNumber() async throws {
        let blank = ItemDetailChapterPresentation(
            chapter: .init(id: 7, chapterID: 7, title: " \n", start: 0, duration: 10), position: 5, bookTitle: "Book",
            playbackStart: 0, locale: locale)
        #expect(blank.title == "Chapter 5")
        #expect(blank.accessibilityLabel.hasPrefix("Chapter 5, "))

        // The preview book's fifth chapter has no title.
        let model = await loadedModel(ItemDetailPreviewData.book)
        let chapter = try #require(model.chapters.dropFirst(4).first)
        #expect(chapter.title.isEmpty)
        #expect(
            ItemDetailChapterPresentation(
                chapter: chapter, position: 5, bookTitle: "B", playbackStart: model.startTime(for: chapter),
                locale: locale
            ).title == "Chapter 5")
    }

    @Test func confirmMessageHasBookTitleAndStart() async throws {
        let model = await loadedModel(ItemDetailPreviewData.book)
        let details = try #require(model.details)
        let chapter = try #require(model.chapters.dropFirst(2).first)
        let presentation = ItemDetailChapterPresentation(
            chapter: chapter, position: 3, bookTitle: details.title, playbackStart: model.startTime(for: chapter),
            locale: locale)

        #expect(presentation.title == "My Advent on Mars")
        #expect(presentation.startText == "39:00")
        #expect(presentation.confirmMessage == "Start playback for \"A Princess of Mars\" at 39:00?")
        #expect(model.startTime(for: chapter) == 2_340)
    }

    @Test func confirmMessageShowsTheClampedPlaybackStart() async throws {
        // A chapter starting at 15:00 in a 10-minute book plays from just before the end.
        let model = await loadedModel(ItemDetailPreviewData.makeBook(duration: 600))
        let chapter = ItemDetailModel.ChapterRow(id: 0, chapterID: 0, title: "Late", start: 900, duration: 60)
        let playbackStart = model.startTime(for: chapter)
        #expect(playbackStart < 600)
        let presentation = ItemDetailChapterPresentation(
            chapter: chapter, position: 1, bookTitle: "Book", playbackStart: playbackStart, locale: locale)

        #expect(presentation.startText == "15:00")
        #expect(presentation.confirmMessage == "Start playback for \"Book\" at 9:59?")
    }

    @Test func theCellularQuestionNotesDownloadsOnlyWhileOpen() throws {
        let cellular = L10n.string("MessageConfirmDownloadUsingCellular")
        let foreground = ItemDownloadAlert(.meteredConfirmation, onlyWhileOpen: true)
        let message = try #require(foreground.message)
        #expect(message.hasPrefix(cellular))
        #expect(message.hasSuffix(DownloadsWhileAppOpenNotice.message))
        #expect(foreground.asks)

        #expect(ItemDownloadAlert(.meteredConfirmation, onlyWhileOpen: false).message == cellular)
        // Only the question says so; failures don't.
        #expect(ItemDownloadAlert(.startFailed, onlyWhileOpen: true).message == nil)
    }
}

@MainActor
private final class PlayRecorder {
    var starts: [(item: String, time: TimeInterval?)] = []
    var action: PlayItemAction {
        PlayItemAction { [self] item, _, time in starts.append((item, time)) }
    }
}

/// Serves the item, or fails, as the test scripts it; ``hold()`` keeps the next request
/// pending until ``release()``.
private actor ScriptedItemService: ItemDetailService {
    private var item: ABSCore.LibraryItem
    private var error: (any Error)?
    private var isHolding = false
    private var held: CheckedContinuation<Void, Never>?
    /// Callers of ``waitForHeldRequest()`` waiting for a request to be held.
    private var heldWaiters: [CheckedContinuation<Void, Never>] = []

    init(item: ABSCore.LibraryItem) {
        self.item = item
    }

    func replaceItem(_ item: ABSCore.LibraryItem) {
        self.item = item
    }

    func fail(with error: any Error) {
        self.error = error
    }

    func succeed() {
        error = nil
    }

    func hold() {
        isHolding = true
    }

    func release() {
        isHolding = false
        held?.resume()
        held = nil
    }

    /// Returns once a request is held: at once if one is, otherwise when the next one is. The
    /// suite's time limit fails a test whose request never comes.
    func waitForHeldRequest() async {
        guard held == nil else { return }
        await withCheckedContinuation { heldWaiters.append($0) }
    }

    func item(id: String) async throws -> ABSCore.LibraryItem {
        if isHolding {
            await withCheckedContinuation {
                held = $0
                let waiters = heldWaiters
                heldWaiters.removeAll()
                for waiter in waiters { waiter.resume() }
            }
        }
        if let error { throw error }
        return item
    }
}
