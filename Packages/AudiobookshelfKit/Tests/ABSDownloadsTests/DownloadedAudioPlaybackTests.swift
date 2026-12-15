import ABSCore
import ABSPlayback
import Foundation
import Synchronization
import Testing

@testable import ABSDownloads

#if os(macOS)
    @MainActor @Suite(.timeLimit(.minutes(3))) struct DownloadedAudioPlaybackTests {
        @Test func ordinaryDownloadPlaysItsOwnFilesWhenNoSetIsAdmitted() async throws {
            try await DownloadedAudioPlaybackFixture.make().ordinaryDownloadPlaysItsOwnFiles()
        }

        @Test func aStartHeldBeforeItsFilesAreResolvedCannotLoadAfterTheDeletion() async throws {
            try await DownloadedAudioPlaybackFixture.make()
                .aStartHeldBeforeItsFilesAreResolvedCannotLoadAfterTheDeletion()
        }

        @Test(arguments: [false, true])
        func anIntentionalStreamRestartSurvivesDeletionWhileStarting(metered: Bool) async throws {
            try await DownloadedAudioPlaybackFixture.make().anIntentionalStreamRestartSurvivesDeletionWhileStarting(
                metered: metered)
        }

        @Test(arguments: [false, true], [false, true])
        func aDeferredStreamChoiceSurvivesDeletionDuringPlainRetry(userPlay: Bool, confirm: Bool) async throws {
            try await DownloadedAudioPlaybackFixture.make().aDeferredStreamChoiceSurvivesDeletionDuringPlainRetry(
                userPlay: userPlay, confirm: confirm)
        }

        @Test func aStreamedLoadedOrStartingPlayIsNotStoppedByDeletingTheLocalCopy() async throws {
            try await DownloadedAudioPlaybackFixture.make()
                .aStreamedLoadedOrStartingPlayIsNotStoppedByDeletingTheLocalCopy()
        }
    }

    /// These assertions also accept explicitly composed services/coordinators through the fixture;
    /// they characterize ordinary routes, not a manager's ability to fence a playing local engine.
    extension DownloadedAudioPlaybackFixture {
        func ordinaryDownloadPlaysItsOwnFiles(whileLoaded: ((PlaybackCoordinator) -> Void)? = nil) async throws {
            let item = try await download(Self.wavBook())
            let (coordinator, engine, _) = self.coordinator()
            defer { coordinator.stop() }
            await coordinator.play(itemID: item.libraryItemId)
            #expect(await untilLoaded(coordinator))
            #expect(coordinator.timeline?.tracks.map(\.sourceIndex) == [0, 1, 2])
            #expect(engine.state != .idle)
            whileLoaded?(coordinator)
            coordinator.stop()
        }

        func aStartHeldBeforeItsFilesAreResolvedCannotLoadAfterTheDeletion() async throws {
            let item = try await download(Self.wavBook())
            let (coordinator, engine, _) = self.coordinator()
            defer { coordinator.stop() }
            let gate = StubGate()
            defer { gate.open() }
            held.gate.withLock { $0 = gate }
            let start = Task { @MainActor in await coordinator.play(itemID: item.libraryItemId) }
            #expect(await eventually { held.arrived.withLock { $0 } })
            #expect(coordinator.phase == .starting)
            try await manager.deleteLocalItem(id: item.id)
            gate.open()
            await start.value
            #expect(engine.state == .idle)
            #expect(coordinator.phase != .loaded)
            #expect(coordinator.session == nil)
        }

        func anIntentionalStreamRestartSurvivesDeletionWhileStarting(metered: Bool) async throws {
            let item = try await download(Self.wavBook())
            let (coordinator, engine, remote) = self.coordinator(preferringLocal: true)
            defer { coordinator.stop() }
            await coordinator.play(itemID: item.libraryItemId)
            #expect(await untilLoaded(coordinator))
            #expect(coordinator.session?.playMethod == .local)
            try removeOriginals(item)
            engine.onEvent?(
                .failed(
                    .playerFailed(
                        PlaybackFailure(kind: .tls, domain: "test", code: -1, description: "fatal"))))
            await coordinator.resume()
            #expect(coordinator.error == .downloadFilesMissing(fixture.key(Self.wavBook())))
            if metered { policy.decision = .askUser(.cellular) }
            let held = StubGate()
            defer { held.open() }
            self.held.gate.withLock { $0 = held }
            let start = Task { @MainActor in
                await coordinator.streamInsteadOfDownload()
                if metered { await coordinator.confirmMeteredStreaming() }
            }
            #expect(await eventually { self.held.arrived.withLock { $0 } })
            #expect(coordinator.phase == .starting)
            try await manager.deleteLocalItem(id: item.id)
            #expect(coordinator.phase == .starting)
            held.open()
            await start.value
            #expect(await untilLoaded(coordinator))
            #expect(coordinator.session?.playMethod == .directPlay)
            #expect(remote.resolved.withLock { $0.map(\.urls) } == [[remoteURL]])
            #expect(engine.state != .idle)
            coordinator.stop()
        }

        func aDeferredStreamChoiceSurvivesDeletionDuringPlainRetry(userPlay: Bool, confirm: Bool) async throws {
            let item = try await download(Self.wavBook())
            let key = fixture.key(Self.wavBook())
            let (coordinator, engine, remote) = self.coordinator(preferringLocal: true)
            defer { coordinator.stop() }
            await coordinator.play(itemID: item.libraryItemId)
            #expect(await untilLoaded(coordinator))
            try removeOriginals(item)
            engine.onEvent?(
                .failed(
                    .playerFailed(
                        PlaybackFailure(kind: .tls, domain: "test", code: -1, description: "fatal"))))
            await coordinator.resume()
            #expect(coordinator.error == .downloadFilesMissing(key))
            policy.decision = .askUser(.cellular)
            await coordinator.streamInsteadOfDownload()
            #expect(coordinator.error == .streamingNeedsConfirmation(.cellular, key: key))
            #expect(coordinator.phase == .unloaded)
            #expect(remote.starts.withLock { $0.isEmpty })
            // Declining forgets the coordinator's route-change reason, not the service's choice.
            coordinator.declineMeteredStreaming()
            if !confirm { policy.decision = .allowed }
            let stopped = Mutex(false)
            _ = coordinator.addObserver { event in
                if case .sessionWillClose(let closing) = event, closing.reason == .stopped {
                    stopped.withLock { $0 = true }
                }
            }
            let held = StubGate()
            defer { held.open() }
            self.held.gate.withLock { $0 = held }
            let start = Task { @MainActor in
                if userPlay {
                    await coordinator.play(itemID: item.libraryItemId)
                } else {
                    await coordinator.resume()
                }
                if confirm { await coordinator.confirmMeteredStreaming() }
            }
            #expect(await eventually { self.held.arrived.withLock { $0 } })
            #expect(coordinator.phase == .starting)
            try await manager.deleteLocalItem(id: item.id)
            #expect(coordinator.phase == .starting)
            held.open()
            await start.value
            #expect(await untilLoaded(coordinator))
            #expect(coordinator.session?.playMethod == .directPlay)
            #expect(remote.resolved.withLock { $0.map(\.urls) } == [[remoteURL]])
            #expect(engine.state != .idle)
            #expect(!stopped.withLock { $0 })
            coordinator.stop()
        }

        func aStreamedLoadedOrStartingPlayIsNotStoppedByDeletingTheLocalCopy() async throws {
            let item = try await download(Self.wavBook())
            let (coordinator, engine, _) = self.coordinator(remote: true)
            defer { coordinator.stop() }
            await coordinator.play(itemID: item.libraryItemId)
            #expect(await untilLoaded(coordinator))
            try await manager.deleteLocalItem(id: item.id)
            #expect(coordinator.phase == .loaded)
            #expect(engine.state != .idle)
            // A start still before its session, with no local route, is not stopped.
            let second = try await download(Self.wavBook(id: "li_next"))
            let (starting, startingEngine, _) = self.coordinator(remote: true)
            defer { starting.stop() }
            let held = StubGate()
            defer { held.open() }
            self.held.gate.withLock { $0 = held }
            let start = Task { @MainActor in await starting.play(itemID: second.libraryItemId) }
            #expect(await eventually { self.held.arrived.withLock { $0 } })
            #expect(starting.phase == .starting)
            try await manager.deleteLocalItem(id: second.id)
            #expect(starting.phase == .starting)
            #expect(startingEngine.state == .idle)
            held.open()
            await start.value
            #expect(await untilLoaded(starting))
            #expect(starting.session?.playMethod == .directPlay)
            #expect(startingEngine.state != .idle)
            coordinator.stop()
            starting.stop()
        }
    }
#endif
