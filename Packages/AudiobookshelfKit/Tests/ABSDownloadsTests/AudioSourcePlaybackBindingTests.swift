import ABSAPI
import ABSCore
import ABSPlayback
import AVFoundation
import Darwin
import Foundation
import Synchronization
import Testing

@testable import ABSData
@testable import ABSDownloads

#if os(macOS)
    /// #897: the real manager, shared stores, snapshot storage, `LocalPlaybackSessionService`,
    /// `PlaybackCoordinator` and `AudioEngine` over generated multitrack WAV files (no user media,
    /// no Speech). Readiness, seeks and ticks prove the engine opened the files, not waveform or
    /// recognition content.
    @MainActor @Suite(.timeLimit(.minutes(3))) struct AudioSourcePlaybackBindingTests {
        private typealias Audio = DownloadedAudioPlaybackFixture
        private static let trackSeconds = Audio.trackSeconds
        private typealias Spy = DownloadedAudioPlaybackFixture.Spy
        private struct Capacity: StorageCapacityProviding {
            func availableCapacity() throws -> Int64 { Int64.max }
        }
        @MainActor private struct Env {
            let playback: DownloadedAudioPlaybackFixture
            let gate: LocalAudioSourceGate
            let storage: AudioSnapshotStorage
        }
        private func makeEnv(
            hooks: AudioSnapshotNamespace.Hooks = .init(), gate: LocalAudioSourceGate = .init(),
            ordinaryFileAccess: @escaping @Sendable (String) -> Void = { _ in },
            items: @escaping @MainActor (LocalItemStore) -> any LocalItemReading = { $0 },
            capacity: any StorageCapacityProviding = Capacity(),
            wrapSessions: @escaping @MainActor (any PlaybackSessionService) -> any PlaybackSessionService = { $0 }
        ) async throws -> Env {
            let fixture = try await DownloadedAudioPlaybackFixture.makeManagerFixture(snapshotLayout: true)
            try fixture.locations.prepare()
            let manager = fixture.makeManager(sourceGate: gate)
            let storage = try AudioSnapshotStorage(
                locations: fixture.locations, fixture: #require(fixture.snapshotLayout).roots,
                capacity: capacity, hooks: hooks)
            manager.audioSets.install(storage)
            let playback = try DownloadedAudioPlaybackFixture(
                fixture: fixture, manager: manager,
                serviceFactory: { fixture, progress in
                    LocalPlaybackSessionService(
                        serverConnectionID: fixture.connectionID, items: items(fixture.localItems), progress: progress,
                        fileURL: {
                            ordinaryFileAccess($0)
                            return try fixture.locations.fileURL(forRelativePath: $0)
                        },
                        audioSets: manager.audioSetProvider)
                },
                coordinatorFactory: { engine, sessions, held, policy, recoveryWait in
                    PlaybackCoordinator(
                        engine: engine, sessions: wrapSessions(sessions), progressStore: held,
                        settings: DownloadedAudioPlaybackFixture.Settings(), policy: policy,
                        lastPlayedStore: DownloadedAudioPlaybackFixture.LastPlayed(), recoveryWait: recoveryWait,
                        localAudioGate: gate)
                })
            return Env(playback: playback, gate: gate, storage: storage)
        }
        private func admit(_ env: Env, _ item: LocalLibraryItemDTO, episodeID: String? = nil) async throws
            -> OwnedAudioSnapshotSet
        {
            let set = try await env.storage.capture(
                using: env.playback.manager,
                key: MediaKey(
                    serverConnectionID: env.playback.fixture.connectionID, libraryItemId: item.libraryItemId,
                    episodeId: episodeID),
                serverAddress: "https://abs.example.com", serverUserID: "usr_1")
            try env.playback.manager.audioSets.admit(set)
            return set
        }

        /// Holds only an explicit required start; all actual bytes still come from the real
        /// fixture's local service. A substituted genuine binding tests identity, not metadata.
        /// This wrapper hides LocalPlaybackDeciding and the concrete preferring-service cast:
        /// initial selection takes the streaming-policy branch, then the inner service chooses
        /// local files. Required link routing/fallback remains explicit and is asserted below.
        private actor LinkSessions: PlaybackSessionService {
            nonisolated let serverConnectionID: UUID
            let inner: any PlaybackSessionService
            var holdRequired = false
            var replacement: LocalAudioSetBinding?
            var arrived = false
            var arrival: CheckedContinuation<Void, Never>?
            var release: CheckedContinuation<Void, Never>?
            private(set) var requiredFallbacks: [Bool] = []
            private(set) var closed: [String] = []
            var secondClose: CheckedContinuation<Void, Never>?
            func waitForSecondClose() async {
                if closed.count < 2 { await withCheckedContinuation { secondClose = $0 } }
            }
            init(_ inner: any PlaybackSessionService) {
                self.inner = inner
                serverConnectionID = inner.serverConnectionID
            }
            func arm(replacement: LocalAudioSetBinding? = nil) {
                holdRequired = true
                self.replacement = replacement
            }
            func waitUntilHeld() async {
                if !arrived { await withCheckedContinuation { arrival = $0 } }
            }
            func open() { release?.resume(); release = nil }
            func startSession(itemID: String, episodeID: String?, forceTranscode: Bool) async throws -> PlaybackSession
            {
                try await inner.startSession(itemID: itemID, episodeID: episodeID, forceTranscode: forceTranscode)
            }
            func startSession(
                itemID: String, episodeID: String?, forceTranscode: Bool, audioSet: LocalAudioSetIntent,
                allowStreamingFallback: Bool
            ) async throws -> PlaybackSession {
                var selected = audioSet
                if case .required = audioSet {
                    requiredFallbacks.append(allowStreamingFallback)
                    if holdRequired {
                        holdRequired = false
                        await withCheckedContinuation { continuation in
                            release = continuation
                            arrived = true
                            arrival?.resume(); arrival = nil
                        }
                        if let replacement { selected = .required(replacement) }
                    }
                }
                return try await inner.startSession(
                    itemID: itemID, episodeID: episodeID, forceTranscode: forceTranscode,
                    audioSet: selected, allowStreamingFallback: allowStreamingFallback)
            }
            func mediaProgress(itemID: String, episodeID: String?) async throws -> MediaProgress? {
                try await inner.mediaProgress(itemID: itemID, episodeID: episodeID)
            }
            func resolveStream(for session: PlaybackSession) async throws -> ResolvedStream {
                try await inner.resolveStream(for: session)
            }
            func closeSession(id: String, report: PlaybackSyncReport?) async throws {
                closed.append(id)
                if closed.count == 2 { secondClose?.resume(); secondClose = nil }
                try await inner.closeSession(id: id, report: report)
            }
            func refreshStreamAccess(replacing rejected: String?) async throws {
                try await inner.refreshStreamAccess(replacing: rejected)
            }
            func sessionStatus(id: String) async -> PlaybackSessionStatus { await inner.sessionStatus(id: id) }
        }

        private func issuedBinding(_ env: Env, _ set: OwnedAudioSnapshotSet) throws -> LocalAudioSetBinding {
            guard case .admitted(let binding) = env.playback.manager.audioSetProvider.admittedSet(for: set.key) else {
                throw AudioSnapshotError.busy
            }
            return binding
        }

        @Test(arguments: [false, true])
        func explicitLinkPreservesPositionAndIntentAndOrdinaryReuseKeepsExactBinding(playing: Bool) async throws {
            let env = try await makeEnv()
            let item = try await env.playback.download(Audio.wavBook())
            let (coordinator, _, _) = env.playback.coordinator(preferringLocal: true)
            defer { coordinator.stop() }
            await coordinator.play(itemID: item.libraryItemId, startTime: 4)
            coordinator.pause()
            #expect(coordinator.loadedAudioSet == nil)
            let set = try await admit(env, item)
            let binding = try issuedBinding(env, set)
            env.playback.manager.audioSets.withdraw(set.key)
            coordinator.willResume = { 2 }
            if playing { await coordinator.play(itemID: item.libraryItemId, startTime: 4) }
            let position = coordinator.currentTime
            #expect(await coordinator.linkAudioSet(binding))
            #expect(coordinator.loadedAudioSet === binding)
            #expect(abs(coordinator.currentTime - position) < 0.25)
            #expect(coordinator.isPlaybackRequested == playing)
            coordinator.pause()
            let generation = coordinator.startGeneration
            let pausedPosition = coordinator.currentTime
            #expect(await coordinator.linkAudioSet(binding))
            #expect(coordinator.startGeneration == generation)
            #expect(abs(coordinator.currentTime - pausedPosition) < 0.05)
            await coordinator.play(itemID: item.libraryItemId, startTime: 4)
            #expect(coordinator.startGeneration == generation)
            #expect(coordinator.loadedAudioSet === binding)
            coordinator.pause()
            await coordinator.resume(rewindingBy: 0)
            coordinator.pause()
            await coordinator.replaceGoneSession(try #require(coordinator.session).id)
            #expect(coordinator.loadedAudioSet === binding)
            #expect(!coordinator.isPlaybackRequested)
        }

        @Test(arguments: [false, true])
        func linkNeverReinstallsPauseFromCloseCallbackOrHeldProgress(synchronousClose: Bool) async throws {
            let env = try await makeEnv()
            let item = try await env.playback.download(Audio.wavBook())
            let (coordinator, engine, _) = env.playback.coordinator(preferringLocal: true)
            defer { coordinator.stop() }
            await coordinator.play(itemID: item.libraryItemId, startTime: 4)
            let set = try await admit(env, item)
            let binding = try issuedBinding(env, set)
            let held = StubGate()
            defer { held.open() }
            env.playback.held.sessionGate.withLock { $0 = held }
            var closingPosition: Double?
            let token = coordinator.addObserver { [weak coordinator] event in
                if case .sessionWillClose(let closing) = event { closingPosition = closing.currentTime }
                if synchronousClose, case .sessionWillClose = event { coordinator?.pause() }
            }
            defer { coordinator.removeObserver(token) }
            let linking = Task { @MainActor in await coordinator.linkAudioSet(binding) }
            var queued = held.queued.makeAsyncIterator()
            _ = await queued.next()
            #expect(env.playback.held.sessionArrived.withLock { $0 })
            if !synchronousClose { coordinator.pause() }
            held.open()
            #expect(await linking.value)
            #expect(coordinator.loadedAudioSet === binding)
            let capturedPosition = try #require(closingPosition)
            #expect(capturedPosition > 0 && abs(coordinator.currentTime - capturedPosition) < 0.05)
            #expect(!coordinator.isPlaybackRequested)
            #expect(!engine.isPlaybackRequested)
        }

        @Test func revokedLinkRefusesBeforeClosingTheLoadedSession() async throws {
            let env = try await makeEnv()
            let item = try await env.playback.download(Audio.wavBook())
            let (coordinator, _, _) = env.playback.coordinator(preferringLocal: true)
            defer { coordinator.stop() }
            await coordinator.play(itemID: item.libraryItemId, startTime: 4)
            coordinator.pause()
            await coordinator.seek(to: 4)
            let original = try #require(coordinator.session).id
            let generation = coordinator.startGeneration
            let set = try await admit(env, item)
            let binding = try issuedBinding(env, set)
            try set.revokeAndUnlink()
            var closes = 0
            let token = coordinator.addObserver { if case .sessionWillClose = $0 { closes += 1 } }
            defer { coordinator.removeObserver(token) }
            let position = coordinator.currentTime
            #expect(await coordinator.linkAudioSet(binding) == false)
            #expect(coordinator.session?.id == original)
            #expect(coordinator.startGeneration == generation)
            #expect(coordinator.phase == .loaded && abs(coordinator.currentTime - position) < 0.05)
            #expect(closes == 0)
        }

        enum LinkInterruption: CaseIterable, Sendable { case pause, stop, newPlay, lostSource, wrongBinding }

        @Test(arguments: LinkInterruption.allCases)
        func heldLinkHonorsNewIntentAndRejectsLossOrDifferentIssuedObject(action: LinkInterruption) async throws {
            let accesses = Mutex<[String]>([])
            var controlled: LinkSessions?
            let env = try await makeEnv(
                ordinaryFileAccess: { path in accesses.withLock { $0.append(path) } },
                wrapSessions: { sessions in
                    let service = LinkSessions(sessions)
                    controlled = service
                    return service
                })
            let item = try await env.playback.download(Audio.wavBook())
            let other = try await env.playback.download(Audio.wavBook(id: "li_other"))
            let (coordinator, engine, remote) = env.playback.coordinator(preferringLocal: true)
            defer { coordinator.stop() }
            await coordinator.play(itemID: item.libraryItemId, startTime: 4)
            coordinator.pause()
            await coordinator.seek(to: 4)
            let set = try await admit(env, item)
            let binding = try issuedBinding(env, set)
            let differentObject = try issuedBinding(env, set)
            try #require(binding !== differentObject && binding.key == differentObject.key)
            let service = try #require(controlled)
            await service.arm(replacement: action == .wrongBinding ? differentObject : nil)
            accesses.withLock { $0 = [] }
            if action == .pause { await coordinator.play(itemID: item.libraryItemId, startTime: 4) }
            let position = coordinator.currentTime
            let link = Task { @MainActor in await coordinator.linkAudioSet(binding) }
            await service.waitUntilHeld()
            #expect(coordinator.phase == .starting && coordinator.loadedAudioSet == nil)
            // Durable event history: engine reset cannot erase a wrongly installed session/load.
            var sessionStarts: [String] = []
            var loads = 0
            let token = coordinator.addObserver { event in
                if case .sessionStarted(let sessionID, _) = event { sessionStarts.append(sessionID) }
                if case .loaded = event { loads += 1 }
            }
            defer { coordinator.removeObserver(token) }
            var next: Task<Void, Never>?
            switch action {
            case .pause: coordinator.pause()
            case .stop: coordinator.stop()
            case .newPlay:
                var token: PlaybackObserverToken?
                await withCheckedContinuation { (started: CheckedContinuation<Void, Never>) in
                    token = coordinator.addObserver { event in
                        if case .itemChanged(let key?) = event, key.libraryItemId == other.libraryItemId {
                            started.resume()
                        }
                    }
                    next = Task { @MainActor in await coordinator.play(itemID: other.libraryItemId, startTime: 1) }
                }
                if let token { coordinator.removeObserver(token) }
            case .lostSource: try lose(set, in: env, kind: .lastClone, replacement: false)
            case .wrongBinding: break
            }
            await service.open()
            let linked = await link.value
            #expect(linked == (action == .pause))
            if action == .pause {
                #expect(coordinator.loadedAudioSet === binding)
                #expect(!engine.isPlaybackRequested && !coordinator.isPlaybackRequested)
            } else if action == .lostSource || action == .wrongBinding {
                #expect(coordinator.phase == .unloaded && coordinator.loadedAudioSet == nil)
                #expect(coordinator.error == .downloadFilesMissing(set.key))
                #expect(abs(coordinator.currentTime - position) < 0.05)
                #expect(engine.state == .idle)
                #expect(sessionStarts.isEmpty && loads == 0)
                #expect(accesses.withLock { $0.isEmpty })
                if action == .wrongBinding {
                    await service.waitForSecondClose()
                    #expect(await service.closed.count == 2)
                }
            }
            #expect(await service.requiredFallbacks == [false])
            #expect(remote.starts.withLock { $0.isEmpty })
            await next?.value
            if action == .newPlay {
                #expect(coordinator.mediaKey?.libraryItemId == other.libraryItemId)
                #expect(coordinator.loadedAudioSet == nil)
            }
        }

        @Test func recoveryCannotBeRelinked() async throws {
            let env = try await makeEnv()
            let item = try await env.playback.download(Audio.wavBook())
            let set = try await admit(env, item)
            let binding = try issuedBinding(env, set)
            let (coordinator, engine, _) = env.playback.coordinator(preferringLocal: true)
            defer { coordinator.stop() }
            await coordinator.play(itemID: item.libraryItemId, startTime: 4)
            var closes = 0
            let token = coordinator.addObserver { if case .sessionWillClose = $0 { closes += 1 } }
            defer { coordinator.removeObserver(token) }
            engine.onEvent?(networkFailure())
            #expect(coordinator.isRecovering)
            let generation = coordinator.startGeneration
            let sessionID = try #require(coordinator.session).id
            #expect(await coordinator.linkAudioSet(binding) == false)
            #expect(coordinator.startGeneration == generation && coordinator.session?.id == sessionID)
            #expect(closes == 0)
            coordinator.stop()
            #expect(coordinator.loadedAudioSet == nil)
        }

        enum CurrencyLoss: CaseIterable, Sendable {
            case caches, namespace, set, firstClone, lastClone
        }

        private func lose(_ set: OwnedAudioSnapshotSet, in env: Env, kind: CurrencyLoss, replacement: Bool) throws {
            let first = try #require(set.entries.first?.url)
            let target: URL
            switch kind {
            case .caches: target = try #require(env.playback.fixture.snapshotLayout).caches
            case .namespace: target = try #require(env.playback.fixture.snapshotLayout).namespace
            case .set: target = first.deletingLastPathComponent()
            case .firstClone: target = first
            case .lastClone: target = try #require(set.entries.last?.url)
            }
            var original = stat()
            try #require(lstat(target.path, &original) == 0)
            let displaced = try #require(env.playback.fixture.snapshotLayout).scratch.appending(
                path: "displaced-" + UUID().uuidString)
            try FileManager.default.moveItem(at: target, to: displaced)
            if replacement {
                if original.st_mode & S_IFMT == S_IFDIR {
                    try FileManager.default.createDirectory(
                        at: target, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                } else {
                    try Data(contentsOf: displaced).write(to: target)
                    try #require(chmod(target.path, original.st_mode & 0o777) == 0)
                }
                var foreign = stat()
                try #require(lstat(target.path, &foreign) == 0)
                #expect(foreign.st_ino != original.st_ino && foreign.st_mode == original.st_mode)
                if original.st_mode & S_IFMT == S_IFREG { #expect(foreign.st_size == original.st_size) }
            }
        }

        @Test(arguments: CurrencyLoss.allCases, [false, true])
        func preferringServiceCurrentAndRequiredRefuseLostAuthorityWithoutAnyFallback(
            kind: CurrencyLoss, replacement: Bool
        ) async throws {
            let accesses = Mutex<[String]>([])
            let env = try await makeEnv(ordinaryFileAccess: { path in accesses.withLock { $0.append(path) } })
            let item = try await env.playback.download(Audio.wavBook())
            let set = try await admit(env, item)
            guard case .admitted(let binding) = env.playback.manager.audioSetProvider.admittedSet(for: set.key) else {
                throw AudioSnapshotError.busy
            }
            let (_, _, remote) = env.playback.coordinator(remote: true)
            let service = PreferringLocalSessionService(local: remote.inner, remote: remote)
            try lose(set, in: env, kind: kind, replacement: replacement)
            let intents: [LocalAudioSetIntent] = [.current, .required(binding)]
            for intent in intents {
                await #expect(throws: LocalPlaybackError.audioSetUnavailable(set.key)) {
                    try await service.startSession(
                        itemID: item.libraryItemId, episodeID: nil, forceTranscode: false, audioSet: intent)
                }
            }
            #expect(binding.isRevoked)
            guard case .revoked = env.playback.manager.audioSetProvider.admittedSet(for: set.key) else {
                Issue.record("Lost admission must stay revoked, not disappear into ordinary files")
                return
            }
            #expect(accesses.withLock { $0.isEmpty })
            #expect(remote.starts.withLock { $0.isEmpty })
            #expect(remote.resolved.withLock { $0.isEmpty })
            // Ordinary originals still exist. A different explicit key remains playable.
            let other = try await env.playback.download(Audio.wavBook(id: "li_other"))
            let session = try await service.startSession(itemID: other.libraryItemId, episodeID: nil)
            let stream = try await service.resolveStream(for: session)
            let ordinary = try other.files.filter { $0.kind == .audio }.map {
                try env.playback.fixture.locations.fileURL(forRelativePath: $0.relativePath)
            }
            #expect(stream.audioSet == nil)
            #expect(Set(stream.urls) == Set(ordinary))
            #expect(!accesses.withLock { $0.isEmpty })
            #expect(remote.starts.withLock { $0.isEmpty })
            try await service.closeSession(id: session.id, report: nil)
        }

        @Test func aLossDuringFinalAdmissionVerificationRetainsARevokedProviderEntry() async throws {
            let armed = Mutex(false)
            let checks = Mutex(0)
            let env = try await makeEnv(
                hooks: .init(beforeCurrency: {
                    guard armed.withLock({ $0 }) else { return }
                    let check = checks.withLock {
                        $0 += 1; return $0
                    }
                    // Admission first protects, inserts under the provider lock, then verifies.
                    if check == 2 { throw AudioSnapshotError.system("generated final admission I/O", EIO) }
                }))
            let item = try await env.playback.download(Audio.wavBook())
            let key = env.playback.fixture.key(Audio.wavBook())
            let set = try await env.storage.capture(
                using: env.playback.manager, key: key,
                serverAddress: "https://abs.example.com", serverUserID: "usr_1")
            armed.withLock { $0 = true }
            #expect(throws: AudioSnapshotError.cacheUnavailable) { try env.playback.manager.audioSets.admit(set) }
            armed.withLock { $0 = false }
            #expect(checks.withLock { $0 } == 2)
            guard case .revoked = env.playback.manager.audioSetProvider.admittedSet(for: key) else {
                Issue.record("Failed final verification must not remove an inserted admission")
                return
            }
            let (coordinator, engine, remote) = env.playback.coordinator(preferringLocal: true)
            defer { coordinator.stop() }
            await coordinator.play(itemID: item.libraryItemId)
            #expect(coordinator.error == .downloadFilesMissing(key))
            #expect(engine.state == .idle)
            #expect(remote.starts.withLock { $0.isEmpty })
        }

        @Test(arguments: [false, true])
        func aClosureDuringFinalAdmissionVerificationDropsItsOwnerAndDoesNotBlockRecapture(
            closeAdmissions: Bool
        ) async throws {
            let armed = Mutex(false)
            let checks = Mutex(0)
            let action = Mutex<(@Sendable () -> Void)?>(nil)
            let receipt = Mutex<(LocalAudioSourceGate.Closure, AudioSnapshotNamespace.Revocation)?>(nil)
            defer {
                let dropped = action.withLock { value in
                    let old = value; value = nil; return old
                }
                withExtendedLifetime(dropped) {}
            }
            let env = try await makeEnv(
                hooks: .init(beforeCurrency: {
                    guard armed.withLock({ $0 }) else { return }
                    let check = checks.withLock {
                        $0 += 1; return $0
                    }
                    if check == 2 { action.withLock({ $0 })?() }
                }))
            _ = try await env.playback.download(Audio.wavBook())
            let key = env.playback.fixture.key(Audio.wavBook())
            var set: OwnedAudioSnapshotSet? = try await env.storage.capture(
                using: env.playback.manager, key: key,
                serverAddress: "https://abs.example.com", serverUserID: "usr_1")
            weak var releasedSet = set
            let sources = env.playback.manager.audioSets
            let gate = env.gate
            let storage = env.storage
            action.withLock { value in
                value = {
                    let closure = gate.beginClosing(key)
                    let revoked: AudioSnapshotNamespace.Revocation?
                    if closeAdmissions {
                        revoked = sources.closeAdmissions(for: closure)
                    } else {
                        // Model a closure whose provider-drop already preceded insertion: only
                        // its slot revocation is visible now, so final verification must drop it.
                        revoked = storage.revokeSlots(for: closure)
                    }
                    if let revoked { receipt.withLock { $0 = (closure, revoked) } }
                }
            }
            armed.withLock { $0 = true }
            #expect(throws: AudioSnapshotError.busy) { try sources.admit(#require(set)) }
            armed.withLock { $0 = false }
            #expect(checks.withLock { $0 } == 2)
            #expect(sources.admittedSet(for: key).isNone)
            let (closure, revoked) = try #require(receipt.withLock { $0 })
            defer { closure.finish() }
            revoked.authorizeUnlink(after: await gate.stopPlayback(for: closure))
            try await env.storage.retryCleanup()
            set = nil
            #expect(releasedSet == nil)
            try await env.storage.retryCleanup()
            closure.finish()
            let fresh = try await env.storage.capture(
                using: env.playback.manager, key: key,
                serverAddress: "https://abs.example.com", serverUserID: "usr_1")
            #expect(!fresh.isRevoked)
            #expect(sources.admittedSet(for: key).isNone)
        }

        enum RequiredReuse: CaseIterable, Sendable { case automaticRecovery, resume, sameKeyPlay }

        @Test(arguments: RequiredReuse.allCases, [false, true])
        func preferringCoordinatorRecoveryAndResumeKeepLostRequiredBinding(
            reuse: RequiredReuse, replacement: Bool
        ) async throws {
            let accesses = Mutex<[String]>([])
            let waits = Mutex<[Duration]>([])
            let env = try await makeEnv(ordinaryFileAccess: { path in accesses.withLock { $0.append(path) } })
            let item = try await env.playback.download(Audio.wavBook())
            let set = try await admit(env, item)
            let (coordinator, engine, remote) = env.playback.coordinator(
                preferringLocal: true, recoveryWait: { delay in waits.withLock { $0.append(delay) } })
            defer { coordinator.stop() }
            let held = StubGate()
            defer { held.open() }
            env.playback.held.sessionGate.withLock { $0 = held }
            let start = Task { @MainActor in await coordinator.play(itemID: item.libraryItemId, startTime: 1) }
            do {
                try #require(await env.playback.eventually { env.playback.held.sessionArrived.withLock { $0 } })
                try #require(coordinator.phase == .starting)
                coordinator.pause()
            } catch {
                coordinator.stop()
                held.open()
                await start.value
                throw error
            }
            held.open()
            await start.value
            try #require(await env.playback.untilLoaded(coordinator))
            try #require(coordinator.phase == .loaded)
            try #require(await env.playback.eventually { engine.state == .paused })
            try #require(engine.pendingSeekTarget == nil && coordinator.error == nil)
            try #require(await env.playback.eventually { abs(engine.currentTime - 1) < 0.1 })
            if reuse == .automaticRecovery {
                let session = try #require(coordinator.session)
                try #require(session.playMethod == .local)
                try #require(await remote.inner.owns(sessionID: session.id))
                try await remote.inner.closeSession(id: session.id, report: nil)
                try #require(await remote.inner.owns(sessionID: session.id) == false)
                try #require(await remote.inner.sessionStatus(id: session.id) == .unknown)
                try #require(coordinator.phase == .loaded)
                try #require(engine.state == .paused)
                try #require(engine.pendingSeekTarget == nil && coordinator.error == nil)
            }
            env.playback.manager.audioSets.withdraw(set.key)
            try lose(set, in: env, kind: .lastClone, replacement: replacement)
            if reuse == .automaticRecovery {
                engine.onEvent?(networkFailure())
                try #require(coordinator.isRecovering)
                #expect(await env.playback.eventually { coordinator.phase == .unloaded && !coordinator.isRecovering })
                #expect(waits.withLock { $0 } == [.seconds(1)])
            } else {
                engine.onEvent?(
                    .failed(
                        .playerFailed(
                            PlaybackFailure(kind: .tls, domain: "generated-fatal", code: -1, description: "fatal"))))
                #expect(coordinator.phase == .unloaded)
                if reuse == .resume {
                    await coordinator.resume()
                } else {
                    await coordinator.play(itemID: item.libraryItemId)
                }
            }
            #expect(coordinator.error == .downloadFilesMissing(set.key))  // #898 must fix cache-loss UX.
            #expect(engine.state == .idle)
            #expect(accesses.withLock { $0.isEmpty })
            #expect(remote.starts.withLock { $0.isEmpty })
            #expect(remote.resolved.withLock { $0.isEmpty })
        }

        enum LiveSessionLoss: CaseIterable, Sendable { case none, missing, replaced }

        @Test(arguments: LiveSessionLoss.allCases)
        func aLiveSessionRecoveryReseekChecksTheKeptBindingBeforeAndAfterSeeking(loss: LiveSessionLoss) async throws {
            let accesses = Mutex<[String]>([])
            let waits = Mutex<[Duration]>([])
            let env = try await makeEnv(ordinaryFileAccess: { path in accesses.withLock { $0.append(path) } })
            let item = try await env.playback.download(Audio.wavBook())
            let set = try await admit(env, item)
            let (coordinator, engine, remote) = env.playback.coordinator(
                preferringLocal: true, recoveryWait: { delay in waits.withLock { $0.append(delay) } })
            defer { coordinator.stop() }
            let held = StubGate()
            defer { held.open() }
            env.playback.held.sessionGate.withLock { $0 = held }
            let start = Task { @MainActor in await coordinator.play(itemID: item.libraryItemId, startTime: 1) }
            do {
                try #require(await env.playback.eventually { env.playback.held.sessionArrived.withLock { $0 } })
                try #require(coordinator.phase == .starting)
                coordinator.pause()
            } catch {
                coordinator.stop()
                held.open()
                await start.value
                throw error
            }
            held.open()
            await start.value
            try #require(await env.playback.untilLoaded(coordinator))
            try #require(coordinator.phase == .loaded)
            try #require(await env.playback.eventually { engine.state == .paused })
            try #require(engine.pendingSeekTarget == nil && coordinator.error == nil)
            try #require(await env.playback.eventually { abs(engine.currentTime - 1) < 0.1 })
            let session = try #require(coordinator.session)
            try #require(session.playMethod == .local)
            try #require(await remote.inner.owns(sessionID: session.id))
            try #require(await remote.inner.sessionStatus(id: session.id) == .alive)
            try #require(coordinator.phase == .loaded)
            try #require(engine.state == .paused)
            try #require(coordinator.error == nil)
            env.playback.manager.audioSets.withdraw(set.key)
            if loss != .none { try lose(set, in: env, kind: .lastClone, replacement: loss == .replaced) }
            engine.onEvent?(networkFailure())
            try #require(coordinator.isRecovering)
            if loss == .none {
                #expect(await env.playback.eventually { !coordinator.isRecovering })
                #expect(coordinator.phase == .loaded && engine.state == .paused)
                #expect(coordinator.error == nil)
                #expect(!set.isRevoked)
            } else {
                #expect(await env.playback.eventually { coordinator.phase == .unloaded && !coordinator.isRecovering })
                #expect(coordinator.error == .downloadFilesMissing(set.key))
                #expect(engine.state == .idle)
            }
            #expect(waits.withLock { $0 } == [.milliseconds(500)])
            #expect(accesses.withLock { $0.isEmpty })
            #expect(remote.starts.withLock { $0.isEmpty })
            #expect(remote.resolved.withLock { $0.isEmpty })
        }

        @Test(arguments: [false, true])
        func lossBetweenResolutionAndEngineLoadIsRejectedByCurrentUse(replacement: Bool) async throws {
            let env = try await makeEnv()
            let item = try await env.playback.download(Audio.wavBook())
            let set = try await admit(env, item)
            let held = StubGate()
            defer { held.open() }
            env.playback.held.sessionGate.withLock { $0 = held }
            let (coordinator, engine, remote) = env.playback.coordinator(preferringLocal: true)
            defer { coordinator.stop() }
            let start = Task { @MainActor in await coordinator.play(itemID: item.libraryItemId) }
            try #require(await env.playback.eventually { env.playback.held.sessionArrived.withLock { $0 } })
            try lose(set, in: env, kind: .firstClone, replacement: replacement)
            held.open()
            await start.value
            #expect(coordinator.error == .downloadFilesMissing(set.key))
            #expect(engine.state == .idle)
            #expect(coordinator.phase == .unloaded)
            #expect(remote.starts.withLock { $0.isEmpty })
        }

        @Test func currencyLossDoesNotStopAnUnrelatedOrdinaryPlayer() async throws {
            let env = try await makeEnv()
            let item = try await env.playback.download(Audio.wavBook())
            let set = try await admit(env, item)
            let other = try await env.playback.download(Audio.wavBook(id: "li_other"))
            let (coordinator, engine, remote) = env.playback.coordinator(preferringLocal: true)
            defer { coordinator.stop() }
            await coordinator.play(itemID: other.libraryItemId)
            try #require(await env.playback.untilLoaded(coordinator))
            try lose(set, in: env, kind: .firstClone, replacement: false)
            #expect(set.isRevoked)
            #expect(coordinator.phase == .loaded)
            #expect(engine.state != .idle)
            #expect(coordinator.mediaKey?.libraryItemId == other.libraryItemId)
            #expect(remote.starts.withLock { $0.isEmpty })
        }

        private struct UnavailableSnapshotCapacity: StorageCapacityProviding {
            func availableCapacity() throws -> Int64 { throw AudioSnapshotError.capacityUnavailable }
        }

        @Test func unknownSnapshotCapacityDeclinesCaptureButOrdinaryRealPlaybackIsUnaffected() async throws {
            let env = try await makeEnv(capacity: UnavailableSnapshotCapacity())
            let item = try await env.playback.download(Audio.wavBook())
            let urls = try item.files.filter { $0.kind == .audio }.map {
                try env.playback.fixture.locations.fileURL(forRelativePath: $0.relativePath)
            }
            let bytes = try urls.map { try Data(contentsOf: $0) }
            await #expect(throws: AudioSnapshotError.capacityUnavailable) { try await admit(env, item) }
            #expect(
                env.playback.manager.audioSetProvider.admittedSet(
                    for: MediaKey(
                        serverConnectionID: env.playback.fixture.connectionID, libraryItemId: item.libraryItemId)
                ).isNone)
            #expect(try urls.map { try Data(contentsOf: $0) } == bytes)
            try await env.playback.loadLocalAndStop(item)
        }

        @Test func ordinaryDownloadPlaysItsOwnFilesWhenNoSetIsAdmitted() async throws {
            let env = try await makeEnv()
            try await env.playback.ordinaryDownloadPlaysItsOwnFiles { coordinator in
                #expect(env.playback.manager.audioSets.admittedSet(for: coordinator.mediaKey!).isNone)
            }
        }

        @Test func boundSetPlaysEveryEntryThroughLazySeeksAndIsRetainedByTheEngineUntilStop() async throws {
            let env = try await makeEnv()
            let item = try await env.playback.download(Audio.wavBook())
            let key = env.playback.fixture.key(Audio.wavBook())
            weak var weakSet: OwnedAudioSnapshotSet?
            do {
                let set = try await admit(env, item)
                weakSet = set
                #expect(set.entries.map(\.sourceIndex) == [0, 1, 2])
            }
            // Only the set's private clones can play now.
            try env.playback.removeOriginals(item)
            let (coordinator, engine, spy) = env.playback.coordinator()
            await coordinator.play(itemID: item.libraryItemId)
            #expect(await env.playback.untilLoaded(coordinator))
            let session = try #require(coordinator.session)
            #expect(coordinator.timeline?.tracks.map(\.sourceIndex) == [0, 1, 2])
            // The session closing and the reader's mapping withdrawing do not stop audio or release the set.
            try await spy.inner.closeSession(id: session.id, report: nil)
            env.playback.manager.audioSets.withdraw(key)
            #expect(env.playback.manager.audioSets.admittedSet(for: key).isNone)
            #expect(weakSet != nil)
            #expect(coordinator.phase == .loaded)
            // Tracks opened lazily after that, forward, back and again forward.
            #expect(await coordinator.seek(to: 7) != nil)
            #expect(engine.currentTrackIndex == 2)
            #expect(await coordinator.seek(to: 1) != nil)
            #expect(engine.currentTrackIndex == 0)
            #expect(await coordinator.seek(to: 4) != nil)
            #expect(engine.currentTrackIndex == 1)
            coordinator.pause()
            #expect(engine.state == .paused)
            #expect(weakSet != nil)
            spy.resolved.withLock { $0 = [] }  // The spy's record is not an owner.
            coordinator.stop()
            #expect(engine.state == .idle)
            #expect(await env.playback.eventually { weakSet == nil })
        }

        @Test func deletionStopsTheRealPlayerBeforeUnlinkingAndDoesNotWaitForARetainedReader() async throws {
            let env = try await makeEnv()
            let item = try await env.playback.download(Audio.wavBook())
            let set = try await admit(env, item)
            let urls = set.entries.map(\.url)
            let (coordinator, engine, _) = env.playback.coordinator()
            let originals = try item.files.filter { $0.kind == .audio }.map {
                try env.playback.fixture.locations.fileURL(forRelativePath: $0.relativePath)
            }
            // What exists the moment the real player is stopped: BOTH the clones and the originals.
            let atStop = Mutex<[Bool]>([])
            _ = coordinator.addObserver { event in
                if case .sessionWillClose = event {
                    atStop.withLock {
                        $0.append((urls + originals).allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
                    }
                }
            }
            await coordinator.play(itemID: item.libraryItemId)
            #expect(await env.playback.untilLoaded(coordinator))
            // An uncooperative reader that never lets go of its binding.
            guard case .admitted(let reader) = env.playback.manager.audioSetProvider.admittedSet(for: set.key) else {
                throw AudioSnapshotError.busy
            }
            #expect(urls.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
            try await env.playback.manager.deleteLocalItem(id: item.id)
            #expect(atStop.withLock { $0 } == [true])
            #expect(originals.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
            #expect(engine.state == .idle)
            #expect(coordinator.phase == .unloaded)
            #expect(reader.isRevoked)
            #expect(urls.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
            #expect(env.playback.manager.audioSetProvider.admittedSet(for: set.key).isNone)
            for file in item.files where file.kind == .audio {
                let original = try env.playback.fixture.locations.fileURL(forRelativePath: file.relativePath)
                #expect(!FileManager.default.fileExists(atPath: original.path))
            }
            // The retained reader holds only its bounded slot: no second set is admitted meanwhile.
            await #expect(throws: AudioSnapshotError.busy) {
                try await env.storage.capture(
                    using: env.playback.manager, key: set.key,
                    serverAddress: "https://abs.example.com", serverUserID: "usr_1")
            }
        }

        @Test func aStartHeldBeforeItsFilesAreResolvedCannotLoadAfterTheDeletion() async throws {
            let env = try await makeEnv()
            try await env.playback.aStartHeldBeforeItsFilesAreResolvedCannotLoadAfterTheDeletion()
        }

        @Test(arguments: [false, true], [false, true])
        func aSelectedLocalRouteNeverFallsBackAfterMetadataLoss(managerDeletion: Bool, ask: Bool) async throws {
            let env = try await makeEnv()
            let item = try await env.playback.download(Audio.wavBook())
            let key = env.playback.fixture.key(Audio.wavBook())
            let (coordinator, engine, remote) = env.playback.coordinator(preferringLocal: true)
            defer { coordinator.stop() }
            env.playback.policy.decision = ask ? .askUser(.cellular) : .denied(.cellular)
            let held = StubGate()
            defer { held.open() }
            env.playback.held.gate.withLock { $0 = held }
            let start = Task { @MainActor in await coordinator.play(itemID: item.libraryItemId) }
            #expect(await env.playback.eventually { env.playback.held.arrived.withLock { $0 } })
            #expect(coordinator.phase == .starting)
            if managerDeletion {
                #expect(try await env.playback.manager.deleteLocalItem(id: item.id))
            } else {
                // No gate/stopper can mask the service's selected-local no-fallback requirement.
                _ = try await env.playback.fixture.localItems.deleteItemDiscardingCompletions(id: item.id)
            }
            held.open()
            await start.value
            #expect(remote.starts.withLock { $0.isEmpty })
            #expect(remote.resolved.withLock { $0.isEmpty })
            #expect(coordinator.error == .downloadFilesMissing(key))
            #expect(coordinator.session == nil)
            #expect(engine.state == .idle)
        }

        private final class HeldItemRead: LocalItemReading {
            let inner: LocalItemStore
            let gate: StubGate
            let onHold: @Sendable () -> Void
            init(_ inner: LocalItemStore, gate: StubGate, onHold: @escaping @Sendable () -> Void) {
                self.inner = inner
                self.gate = gate
                self.onHold = onHold
            }
            func item(serverConnectionID: UUID, libraryItemId: String) async throws -> LocalLibraryItemDTO? {
                onHold()
                await withCheckedContinuation { continuation in gate.run { continuation.resume() } }
                return try await inner.item(serverConnectionID: serverConnectionID, libraryItemId: libraryItemId)
            }
        }

        @Test(arguments: [false, true])
        func aClosureDuringTheRouteProbeInvalidatesTheOriginalAdmission(unrelatedFiles: Bool) async throws {
            let held = StubGate()
            defer { held.open() }
            let arrived = Mutex(false)
            let env = try await makeEnv(items: { inner in
                HeldItemRead(inner, gate: held, onHold: { arrived.withLock { $0 = true } })
            })
            let item = try await env.playback.download(Audio.wavBook())
            let key = env.playback.fixture.key(Audio.wavBook())
            let (coordinator, engine, remote) = env.playback.coordinator(preferringLocal: true)
            defer { coordinator.stop() }
            let start = Task { @MainActor in await coordinator.play(itemID: item.libraryItemId) }
            #expect(await env.playback.eventually { arrived.withLock { $0 } })
            // No stopper or file changes: reject deletion, not an unrelated orphan path.
            let closure = env.gate.beginClosing(
                key, paths: unrelatedFiles ? [item.relativeDirectory + "/cover-old.jpg"] : nil)
            closure.finish()
            held.open()
            await start.value
            #expect(coordinator.error == (unrelatedFiles ? nil : .downloadFilesMissing(key)))
            #expect((coordinator.session == nil) == !unrelatedFiles)
            #expect(coordinator.phase == (unrelatedFiles ? .loaded : .unloaded))
            #expect(remote.starts.withLock { $0.isEmpty })
            #expect((engine.state == .idle) == !unrelatedFiles)
        }

        @Test(arguments: [false, true])
        func onlyTheMatchingStopAuthorizesUnlinkWhileOtherCleanupRuns(issuedOther: Bool) async throws {
            let held = StubGate()
            defer { held.open() }
            let arrived = Mutex(false)
            let gate = LocalAudioSourceGate(beforeStopping: { scope in
                if scope.key.libraryItemId == "li_book" {
                    arrived.withLock { $0 = true }
                    await withCheckedContinuation { continuation in held.run { continuation.resume() } }
                }
            })
            let env = try await makeEnv(gate: gate)
            let item = try await env.playback.download(Audio.wavBook())
            let set = try await admit(env, item)
            try await env.storage.promoteCandidate(set)
            let (coordinator, engine, _) = env.playback.coordinator()
            defer { coordinator.stop() }
            await coordinator.play(itemID: item.libraryItemId)
            try #require(await env.playback.untilLoaded(coordinator))
            let urls = set.entries.map(\.url)
            let fd = open(try #require(urls.first).path, O_RDONLY | O_CLOEXEC)
            try #require(fd >= 0)
            defer { close(fd) }
            let other = try await env.playback.download(Audio.wavBook(id: "li_other"))
            let otherKey = env.playback.fixture.key(Audio.wavBook(id: "li_other"))
            var candidate: OwnedAudioSnapshotSet? = try await env.storage.capture(
                using: env.playback.manager, key: issuedOther ? otherKey : set.key,
                serverAddress: "https://abs.example.com", serverUserID: "usr_1")
            let candidateURLs = try #require(candidate).entries.map(\.url)
            if !issuedOther {
                #expect(throws: AudioSnapshotError.busy) {
                    try env.playback.manager.audioSets.admit(#require(candidate))
                }
            }
            let (otherCoordinator, otherEngine, _) = env.playback.coordinator()
            defer { otherCoordinator.stop() }
            if issuedOther {
                try env.playback.manager.audioSets.admit(#require(candidate))
                await otherCoordinator.play(itemID: other.libraryItemId)
                try #require(await env.playback.untilLoaded(otherCoordinator))
            }
            let deletion = Task { try await env.playback.manager.deleteLocalItem(id: item.id) }
            #expect(await env.playback.eventually { arrived.withLock { $0 } })
            #expect(set.isRevoked)
            let otherClosure = await env.playback.manager.closeLocalAudio(otherKey)
            otherClosure.finish()
            #expect(otherEngine.state == .idle)
            try candidate?.revokeAndUnlink()
            #expect(candidateURLs.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
            candidate = nil
            try await env.storage.retryCleanup()
            try set.revokeAndUnlink()  // Explicit revoke must not bypass the pending matching stop.
            #expect(throws: AudioSnapshotError.busy) { try env.playback.manager.audioSets.admit(set) }
            await #expect(throws: AudioSnapshotError.busy) {
                try await env.storage.capture(
                    using: env.playback.manager, key: otherKey,
                    serverAddress: "https://abs.example.com", serverUserID: "usr_1")
            }
            #expect(urls.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
            #expect(coordinator.phase == .loaded)
            #expect(engine.state != .idle)
            held.open()
            #expect(try await deletion.value)
            #expect(engine.state == .idle)
            #expect(urls.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
            var byte: UInt8 = 0
            #expect(read(fd, &byte, 1) == 1)  // Unlink did not wait for this still-open external FD.
        }

        @Test func aClosureAfterResolutionIsRejectedByThePreloadValidationAlone() async throws {
            let env = try await makeEnv()
            let item = try await env.playback.download(Audio.wavBook())
            let (coordinator, engine, _) = env.playback.coordinator()
            let gate = StubGate()
            env.playback.held.sessionGate.withLock { $0 = gate }
            let start = Task { @MainActor in await coordinator.play(itemID: item.libraryItemId) }
            #expect(await env.playback.eventually { env.playback.held.sessionArrived.withLock { $0 } })
            #expect(coordinator.session != nil)
            let key = env.playback.fixture.key(Audio.wavBook())
            // Resolution and validation 1 have finished. No stopper, generation bump, revocation
            // or unlink: only validation 2 can reject these otherwise playable files.
            let closure = env.gate.beginClosing(key)
            defer { closure.finish() }
            gate.open()
            await start.value
            #expect(engine.state == .idle)
            #expect(coordinator.phase == .unloaded)
            #expect(coordinator.error == .downloadFilesMissing(key))
        }

        @Test func episodeDeletionStopsOnlyThatEpisodeAndUnrelatedMediaKeepsPlaying() async throws {
            let env = try await makeEnv()
            let podcast = LibraryItemFixtures.podcast(
                episodes: [wavEpisode("ep_1", ino: "301"), wavEpisode("ep_2", ino: "302")])
            let first = try await env.playback.download(podcast, episodeID: "ep_1")
            let second = try await env.playback.download(podcast, episodeID: "ep_2")
            let other = try await env.playback.download(Audio.wavBook(id: "li_other"))
            let (coordinator, engine, _) = env.playback.coordinator()
            await coordinator.play(itemID: first.libraryItemId, episodeID: "ep_1")
            #expect(await env.playback.untilLoaded(coordinator))
            _ = (second, other)
            try await env.playback.manager.deleteEpisode(itemID: second.id, episodeId: "ep_2")
            try await env.playback.manager.deleteLocalItem(id: other.id)
            #expect(coordinator.phase == .loaded)
            #expect(engine.state != .idle)
            try await env.playback.manager.deleteEpisode(itemID: first.id, episodeId: "ep_1")
            #expect(engine.state == .idle)
            #expect(coordinator.phase == .unloaded)
        }

        @Test func accountSwitchRetiresItsStopperAndTheNextCoordinatorForTheSameConnectionIsTheOneStopped() async throws
        {
            let env = try await makeEnv()
            let item = try await env.playback.download(Audio.wavBook())
            let (first, firstEngine, _) = env.playback.coordinator()
            await first.play(itemID: item.libraryItemId)
            #expect(await env.playback.untilLoaded(first))
            first.stop(reason: .accountSwitch)
            #expect(first.isRetired)
            let (second, secondEngine, _) = env.playback.coordinator()
            await second.play(itemID: item.libraryItemId)
            #expect(await env.playback.untilLoaded(second))
            try await env.playback.manager.deleteLocalItem(id: item.id)
            #expect(secondEngine.state == .idle)
            #expect(second.phase == .unloaded)
            #expect(firstEngine.state == .idle)
            #expect(first.phase == .idle)
        }

        @Test func aCaptureAdmittedBeforeADeletionIsRevokedAndNeverPublished() async throws {
            let captureGate = StubGate()
            let reached = Mutex(false)
            let env = try await makeEnv(
                hooks: .init(beforeCapture: {
                    reached.withLock { $0 = true }
                    await withCheckedContinuation { continuation in captureGate.run { continuation.resume() } }
                }))
            let item = try await env.playback.download(Audio.wavBook())
            let key = MediaKey(serverConnectionID: env.playback.fixture.connectionID, libraryItemId: item.libraryItemId)
            let capture = Task {
                try await env.storage.capture(
                    using: env.playback.manager, key: key,
                    serverAddress: "https://abs.example.com", serverUserID: "usr_1")
            }
            // The hook runs inside the capture's manager hold, after its admission was taken.
            #expect(await env.playback.eventually { reached.withLock { $0 } })
            let deletion = Task { try await env.playback.manager.deleteLocalItem(id: item.id) }
            #expect(await env.playback.eventually { env.gate.openClosures == 1 })
            captureGate.open()
            await #expect(throws: (any Error).self) { try await capture.value }
            #expect(try await deletion.value)
            #expect(env.playback.manager.audioSets.admittedSet(for: key).isNone)
            try await env.storage.retryCleanup()
            let namespace = try #require(env.playback.fixture.snapshotLayout).namespace
            let remaining = try FileManager.default.contentsOfDirectory(atPath: namespace.path)
            #expect(remaining.isEmpty)
        }

        // MARK: Deletion and plays waiting on their pre-check

        @Test(arguments: [false, true])
        func deletingLoadedMediaStopsItBeforeUnlinkWhileAnotherPlayWaitsOnItsCheck(bound: Bool) async throws {
            let env = try await makeEnv()
            let item = try await env.playback.download(Audio.wavBook())
            let clones = bound ? try await admit(env, item).entries.map(\.url) : []
            let originals = try item.files.filter { $0.kind == .audio }.map {
                try env.playback.fixture.locations.fileURL(forRelativePath: $0.relativePath)
            }
            let (coordinator, engine, _) = env.playback.coordinator()
            let atStop = Mutex<[Bool]>([])
            _ = coordinator.addObserver { event in
                if case .sessionWillClose = event {
                    atStop.withLock {
                        $0.append((clones + originals).allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
                    }
                }
            }
            await coordinator.play(itemID: item.libraryItemId)
            #expect(await env.playback.untilLoaded(coordinator))
            let waiting = StubGate()
            env.playback.policy.gate = waiting
            env.playback.policy.decision = .askUser(.cellular)
            let other = "li_streamed"
            let pending = Task { @MainActor in await coordinator.play(itemID: other) }
            #expect(await env.playback.eventually { env.playback.policy.arrived })
            #expect(coordinator.pendingPlayKey?.libraryItemId == other)
            try await env.playback.manager.deleteLocalItem(id: item.id)
            #expect(atStop.withLock { $0 } == [true])
            #expect(engine.state == .idle)
            #expect((clones + originals).allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
            // The waiting play was not the media deleted: its check still ends in its own answer.
            waiting.open()
            await pending.value
            let otherKey = MediaKey(serverConnectionID: env.playback.fixture.connectionID, libraryItemId: other)
            #expect(coordinator.error == .streamingNeedsConfirmation(.cellular, key: otherKey))
        }

        @Test func deletingMediaWhoseCheckIsPendingCancelsOnlyThatCheckAndKeepsOtherMediaPlaying() async throws {
            let env = try await makeEnv()
            let playing = try await env.playback.download(Audio.wavBook(id: "li_other"))
            let target = try await env.playback.download(Audio.wavBook())
            let (coordinator, engine, _) = env.playback.coordinator()
            await coordinator.play(itemID: playing.libraryItemId)
            #expect(await env.playback.untilLoaded(coordinator))
            let waiting = StubGate()
            env.playback.policy.gate = waiting
            let pending = Task { @MainActor in await coordinator.play(itemID: target.libraryItemId) }
            #expect(await env.playback.eventually { env.playback.policy.arrived })
            try await env.playback.manager.deleteLocalItem(id: target.id)
            #expect(coordinator.pendingPlayKey == nil)
            #expect(coordinator.phase == .loaded)
            #expect(engine.state != .idle)
            waiting.open()
            await pending.value
            // The cancelled check started nothing, and the other media was never touched.
            #expect(coordinator.mediaKey?.libraryItemId == playing.libraryItemId)
            #expect(coordinator.phase == .loaded)
            #expect(engine.state != .idle)
        }

        // MARK: Recovery and restarts keep the set

        private func networkFailure() -> AudioEngineEvent {
            .failed(
                .playerFailed(PlaybackFailure(kind: .network, domain: "test", code: -1, description: "dropped")))
        }

        @Test(arguments: [false, true], [false, true])
        func aWithdrawnSetSurvivesRecoveryOrSessionReplacementWithoutSwapping(episode: Bool, replacement: Bool)
            async throws
        {
            let env = try await makeEnv()
            let episodeID: String? = episode ? "ep_1" : nil
            let media =
                episode
                ? LibraryItemFixtures.podcast(episodes: [wavEpisode("ep_1", ino: "301")]) : Audio.wavBook()
            let item = try await env.playback.download(media, episodeID: episodeID)
            let first = try await admit(env, item, episodeID: episodeID)
            try await env.storage.promoteCandidate(first)
            let (coordinator, engine, spy) = env.playback.coordinator()
            await coordinator.play(itemID: item.libraryItemId, episodeID: episodeID)
            #expect(await env.playback.untilLoaded(coordinator))
            // The session closed and the reader withdrew; then another set is admitted for the media.
            let sessionID = try #require(coordinator.session).id
            try await spy.inner.closeSession(id: sessionID, report: nil)
            env.playback.manager.audioSets.withdraw(first.key)
            #expect(throws: AudioSnapshotError.busy) { try env.playback.manager.audioSets.admit(first) }
            #expect(!first.isRevoked)
            let second = try await admit(env, item, episodeID: episodeID)
            try env.playback.removeOriginals(item)
            if replacement {
                await coordinator.replaceGoneSession(sessionID)
            } else {
                engine.onEvent?(networkFailure())
            }
            #expect(
                await env.playback.eventually {
                    spy.resolved.withLock { $0.count } == 2 && coordinator.phase == .loaded
                })
            let sets = spy.resolved.withLock { $0.map { $0.audioSet?.id } }
            #expect(sets == [first.id, first.id])
            #expect(!sets.contains(second.id))
            #expect(engine.state != .idle)
            coordinator.stop()
        }

        @Test func aRevokedAdmittedSetFailsTheStartWithoutPlayingTheOriginals() async throws {
            let env = try await makeEnv()
            let item = try await env.playback.download(Audio.wavBook())
            let set = try await admit(env, item)
            try set.revokeAndUnlink()
            let (coordinator, engine, spy) = env.playback.coordinator()
            await coordinator.play(itemID: item.libraryItemId)
            #expect(coordinator.error == .downloadFilesMissing(set.key))
            #expect(engine.state == .idle)
            #expect(spy.resolved.withLock { $0.isEmpty })
        }

        @Test func aRevokedSetKeptByRecoveryFailsTheRebuildInsteadOfFallingBack() async throws {
            let env = try await makeEnv()
            let item = try await env.playback.download(Audio.wavBook())
            let set = try await admit(env, item)
            let (coordinator, engine, spy) = env.playback.coordinator()
            await coordinator.play(itemID: item.libraryItemId)
            #expect(await env.playback.untilLoaded(coordinator))
            try await spy.inner.closeSession(id: #require(coordinator.session).id, report: nil)
            env.playback.manager.audioSets.withdraw(set.key)
            try set.revokeAndUnlink()
            engine.onEvent?(networkFailure())
            #expect(await env.playback.eventually { coordinator.phase == .unloaded })
            #expect(spy.resolved.withLock { $0.count } == 1)  // Only the first start's: never the originals.
            #expect(engine.state == .idle)
        }

        @Test(arguments: [false, true], [false, true])
        func aUserResumeAfterGiveUpKeepsTheWithdrawnSet(revoked: Bool, userPlay: Bool) async throws {
            let env = try await makeEnv()
            let item = try await env.playback.download(Audio.wavBook())
            let first = try await admit(env, item)
            try await env.storage.promoteCandidate(first)
            let (coordinator, engine, spy) = env.playback.coordinator()
            await coordinator.play(itemID: item.libraryItemId)
            #expect(await env.playback.untilLoaded(coordinator))
            env.playback.manager.audioSets.withdraw(first.key)
            engine.onEvent?(
                .failed(
                    .playerFailed(
                        PlaybackFailure(kind: .tls, domain: "test", code: -1, description: "fatal"))))
            #expect(coordinator.phase == .unloaded)
            #expect(!coordinator.isRecovering)
            let second = try await admit(env, item)
            if revoked { try first.revokeAndUnlink() }
            if userPlay {
                await coordinator.play(itemID: item.libraryItemId)
            } else {
                await coordinator.resume()
            }
            if revoked {
                #expect(coordinator.error == .downloadFilesMissing(first.key))
                #expect(engine.state == .idle)
                #expect(spy.resolved.withLock { $0.count } == 1)
            } else {
                #expect(await env.playback.untilLoaded(coordinator))
                #expect(spy.resolved.withLock { $0.map { $0.audioSet?.id } } == [first.id, first.id])
            }
            #expect(!spy.resolved.withLock { $0.contains { $0.audioSet?.id == second.id } })
            coordinator.stop()
        }

        @Test func resumingAnInitiallyRejectedBoundLoadKeepsItsSetInsteadOfANewAdmission() async throws {
            let env = try await makeEnv()
            let item = try await env.playback.download(Audio.wavBook())
            let first = try await admit(env, item)
            try await env.storage.promoteCandidate(first)
            let (coordinator, engine, spy) = env.playback.coordinator()
            let held = StubGate()
            env.playback.held.sessionGate.withLock { $0 = held }
            let start = Task { @MainActor in await coordinator.play(itemID: item.libraryItemId) }
            #expect(await env.playback.eventually { env.playback.held.sessionArrived.withLock { $0 } })
            let closure = env.gate.beginClosing(first.key)
            held.open()
            await start.value
            #expect(coordinator.error == .downloadFilesMissing(first.key))
            #expect(coordinator.phase == .unloaded)
            #expect(engine.state == .idle)
            closure.finish()
            env.playback.manager.audioSets.withdraw(first.key)
            let second = try await admit(env, item)
            await coordinator.resume()
            #expect(await env.playback.untilLoaded(coordinator))
            #expect(spy.resolved.withLock { $0.map { $0.audioSet?.id } } == [first.id, first.id])
            #expect(!spy.resolved.withLock { $0.contains { $0.audioSet?.id == second.id } })
            coordinator.stop()
        }

        @Test func deletingAfterARebuildCannotRearmAnAlreadyStalePendingPlay() async throws {
            let env = try await makeEnv()
            let item = try await env.playback.download(Audio.wavBook())
            let other = try await env.playback.download(Audio.wavBook(id: "li_waiting"))
            let (coordinator, engine, spy) = env.playback.coordinator()
            await coordinator.play(itemID: item.libraryItemId)
            #expect(await env.playback.untilLoaded(coordinator))
            let waiting = StubGate()
            env.playback.policy.gate = waiting
            let pending = Task { @MainActor in await coordinator.play(itemID: other.libraryItemId) }
            #expect(await env.playback.eventually { env.playback.policy.arrived })
            try await spy.inner.closeSession(id: #require(coordinator.session).id, report: nil)
            engine.onEvent?(networkFailure())
            #expect(
                await env.playback.eventually {
                    spy.resolved.withLock { $0.count } == 2 && coordinator.phase == .loaded && !coordinator.isRecovering
                })
            // The actual recovery rebuild advanced generation while L's policy check still waits.
            #expect(coordinator.pendingPlayKey?.libraryItemId == other.libraryItemId)
            try await env.playback.manager.deleteLocalItem(id: item.id)
            waiting.open()
            await pending.value
            #expect(coordinator.mediaKey?.libraryItemId == item.libraryItemId)
            #expect(coordinator.phase == .unloaded)
            #expect(engine.state == .idle)
            #expect(spy.starts.withLock { $0 } == [item.libraryItemId, item.libraryItemId])
        }

        @Test func deletionBetweenFailedLocalRebuildsCancelsRecoveryWhileUnloaded() async throws {
            let env = try await makeEnv()
            let item = try await env.playback.download(Audio.wavBook())
            let waiting = StubGate()
            let waits = Mutex(0)
            let departed = Mutex(false)
            let (coordinator, engine, spy) = env.playback.coordinator(recoveryWait: { _ in
                let call = waits.withLock {
                    $0 += 1; return $0
                }
                if call >= 2 {
                    await withCheckedContinuation { continuation in waiting.run { continuation.resume() } }
                    departed.withLock { $0 = true }
                }
            })
            await coordinator.play(itemID: item.libraryItemId)
            #expect(await env.playback.untilLoaded(coordinator))
            try await spy.inner.closeSession(id: #require(coordinator.session).id, report: nil)
            spy.startError.withLock { $0 = .timedOut }
            engine.onEvent?(networkFailure())
            // Wait 2 is reached only after rebuild 1 failed transiently and updated its generation.
            #expect(await env.playback.eventually { waits.withLock { $0 } == 2 })
            #expect(coordinator.phase == .unloaded)
            #expect(coordinator.isRecovering)
            #expect(engine.state == .idle)
            #expect(spy.starts.withLock { $0.count } == 2)
            try await env.playback.manager.deleteLocalItem(id: item.id)
            // This must fail if the stopper's recovery.isRecovering clause alone is removed.
            #expect(!coordinator.isRecovering)
            #expect(engine.state == .idle)
            spy.startError.withLock { $0 = nil }
            waiting.open()
            #expect(await env.playback.eventually { departed.withLock { $0 } })
            #expect(!coordinator.isRecovering)
            #expect(spy.starts.withLock { $0.count } == 2)
            #expect(spy.resolved.withLock { $0.count } == 1)
            #expect(engine.state == .idle)
        }

        @Test(arguments: [false, true])
        func anIntentionalStreamRestartSurvivesDeletionWhileStarting(metered: Bool) async throws {
            let env = try await makeEnv()
            try await env.playback.anIntentionalStreamRestartSurvivesDeletionWhileStarting(metered: metered)
        }

        @Test(arguments: [false, true])
        func anExplicitOrDeferredRemoteRequestSurvivesDeletionDuringPolicy(deferred: Bool) async throws {
            let env = try await makeEnv()
            let item = try await env.playback.download(Audio.wavBook())
            let key = env.playback.fixture.key(Audio.wavBook())
            let (coordinator, engine, remote) = env.playback.coordinator(preferringLocal: true)
            defer { coordinator.stop() }
            await coordinator.play(itemID: item.libraryItemId)
            try #require(await env.playback.untilLoaded(coordinator))
            try env.playback.removeOriginals(item)
            engine.onEvent?(
                .failed(.playerFailed(PlaybackFailure(kind: .tls, domain: "test", code: -1, description: "fatal"))))
            await coordinator.resume()
            #expect(coordinator.error == .downloadFilesMissing(key))
            if deferred {
                env.playback.policy.decision = .askUser(.cellular)
                await coordinator.streamInsteadOfDownload()
                #expect(coordinator.error == .streamingNeedsConfirmation(.cellular, key: key))
                coordinator.declineMeteredStreaming()
            }
            let held = StubGate()
            defer { held.open() }
            env.playback.policy.gate = held
            env.playback.policy.decision = .allowed
            let start = Task { @MainActor in
                if deferred { await coordinator.resume() } else { await coordinator.streamInsteadOfDownload() }
            }
            #expect(await env.playback.eventually { env.playback.policy.arrived })
            #expect(coordinator.pendingPlayKey == key)
            #expect(remote.starts.withLock { $0.isEmpty })
            #expect(coordinator.session == nil)
            #expect(try await env.playback.manager.deleteLocalItem(id: item.id))
            held.open()
            await start.value
            #expect(await env.playback.untilLoaded(coordinator))
            #expect(coordinator.session?.playMethod == .directPlay)
            #expect(remote.resolved.withLock { $0.map(\.urls) } == [[env.playback.remoteURL]])
            #expect(engine.state != .idle)
        }

        @Test(arguments: [false, true], [false, true])
        func aDeferredStreamChoiceSurvivesDeletionDuringPlainRetry(userPlay: Bool, confirm: Bool) async throws {
            let env = try await makeEnv()
            try await env.playback.aDeferredStreamChoiceSurvivesDeletionDuringPlainRetry(
                userPlay: userPlay, confirm: confirm)
        }

        @Test func aSetRevokedAfterSessionCreationFailsResolutionWithItsTypedKey() async throws {
            let env = try await makeEnv()
            let item = try await env.playback.download(Audio.wavBook())
            let set = try await admit(env, item)
            let (_, _, spy) = env.playback.coordinator()
            let session = try await spy.inner.startSession(itemID: item.libraryItemId, episodeID: nil)
            try set.revokeAndUnlink()
            await #expect(throws: LocalPlaybackError.audioSetUnavailable(set.key)) {
                try await spy.inner.resolveStream(for: session)
            }
            try await spy.inner.closeSession(id: session.id, report: nil)
        }

        @Test(arguments: [false, true])
        func aRequiredSetCannotBeRoutedToTheRemoteService(forceTranscode: Bool) async throws {
            let env = try await makeEnv()
            let item = try await env.playback.download(Audio.wavBook())
            let set = try await admit(env, item)
            guard case .admitted(let binding) = env.playback.manager.audioSetProvider.admittedSet(for: set.key) else {
                throw AudioSnapshotError.busy
            }
            let (_, _, remote) = env.playback.coordinator(remote: true)
            let service = PreferringLocalSessionService(local: remote.inner, remote: remote)
            if !forceTranscode { service.streamInstead(set.key) }
            await #expect(throws: LocalPlaybackError.audioSetUnavailable(set.key)) {
                try await service.startSession(
                    itemID: item.libraryItemId, episodeID: nil, forceTranscode: forceTranscode,
                    audioSet: .required(binding))
            }
            #expect(remote.starts.withLock { $0.isEmpty })
        }

        // MARK: Which unlinks stop playback

        @Test(arguments: [false, true])
        func cancelOrPurgeOfARedownloadOfPlayingFilesStopsNothing(purge: Bool) async throws {
            let env = try await makeEnv()
            let book = Audio.wavBook()
            let item = try await env.playback.download(book)
            let stopped = Mutex(0)
            let registration = env.gate.registerPlayer { _ in stopped.withLock { $0 += 1 } }
            let (coordinator, engine, _) = env.playback.coordinator()
            await coordinator.play(itemID: item.libraryItemId)
            #expect(await env.playback.untilLoaded(coordinator))
            let result = try await env.playback.manager.enqueue(
                item: book, episodeID: nil, connectionID: env.playback.fixture.connectionID, replacingExisting: true)
            guard case .started(let id) = result else { throw UnexpectedResult(result: result) }
            if purge {
                #expect(try await env.playback.manager.purgeRecord(id: id))
            } else {
                #expect(try await env.playback.manager.cancel(recordID: id))
            }
            // Every path the record planned is used by the playing item: nothing may be removed, so
            // nothing closes.
            #expect(stopped.withLock { $0 } == 0)
            #expect(coordinator.phase == .loaded)
            #expect(engine.state != .idle)
            withExtendedLifetime(registration) {}
        }

        @Test func sweepingACoverAndAnotherEpisodesOrphansLeavesTheEpisodePlaying() async throws {
            let env = try await makeEnv()
            let podcast = LibraryItemFixtures.podcast(episodes: [wavEpisode("ep_1", ino: "301")])
            let item = try await env.playback.download(podcast, episodeID: "ep_1")
            let stopped = Mutex(0)
            let registration = env.gate.registerPlayer { _ in stopped.withLock { $0 += 1 } }
            let (coordinator, engine, _) = env.playback.coordinator()
            await coordinator.play(itemID: item.libraryItemId, episodeID: "ep_1")
            #expect(await env.playback.untilLoaded(coordinator))
            let orphans = ["cover-old.jpg", "episodes/ep_2/ep_2.wav"].map { item.relativeDirectory + "/" + $0 }
            for orphan in orphans {
                let url = try env.playback.fixture.locations.fileURL(forRelativePath: orphan)
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("orphan".utf8).write(to: url)
            }
            let key = MediaKey(serverConnectionID: env.playback.fixture.connectionID, libraryItemId: item.libraryItemId)
            let swept = try await env.playback.manager.sweepItem(
                key, files: orphans, folders: [], protecting: [], changedBefore: .distantFuture)
            #expect(Set(swept.removedFiles) == Set(orphans))
            // The fence ran for those files and left this playback alone.
            #expect(stopped.withLock { $0 } == 1)
            #expect(coordinator.phase == .loaded)
            #expect(engine.state != .idle)
            withExtendedLifetime(registration) {}
        }

        @Test func sweepingTheActualPlayingFilesOfAnOrdinaryPlayerStopsItBeforeTheyAreUnlinked() async throws {
            let env = try await makeEnv()
            let item = try await env.playback.download(Audio.wavBook())
            let (coordinator, engine, _) = env.playback.coordinator()
            let paths = item.files.filter { $0.kind == .audio }.map(\.relativePath)
            let urls = try paths.map { try env.playback.fixture.locations.fileURL(forRelativePath: $0) }
            let atStop = Mutex<[Bool]>([])
            _ = coordinator.addObserver { event in
                if case .sessionWillClose = event {
                    atStop.withLock { $0.append(urls.allSatisfy { FileManager.default.fileExists(atPath: $0.path) }) }
                }
            }
            await coordinator.play(itemID: item.libraryItemId)
            #expect(await env.playback.untilLoaded(coordinator))
            // The item left the store while its player still reads the files (a redownload renamed
            // them): they are now orphans, and the sweep that unlinks them stops that player first.
            _ = try await env.playback.fixture.localItems.deleteItemDiscardingCompletions(id: item.id)
            let key = MediaKey(serverConnectionID: env.playback.fixture.connectionID, libraryItemId: item.libraryItemId)
            let swept = try await env.playback.manager.sweepItem(
                key, files: paths, folders: [], protecting: [], changedBefore: .distantFuture)
            #expect(Set(swept.removedFiles) == Set(paths))
            #expect(atStop.withLock { $0 } == [true])
            #expect(engine.state == .idle)
            #expect(urls.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        }

        @Test func aStreamedLoadedOrStartingPlayIsNotStoppedByDeletingTheLocalCopy() async throws {
            let env = try await makeEnv()
            try await env.playback.aStreamedLoadedOrStartingPlayIsNotStoppedByDeletingTheLocalCopy()
        }

        // MARK: Admission during an open closure

        @Test func aStartAdmittedWhileAClosureWasOpenCannotLoadAfterItFinished() async throws {
            let env = try await makeEnv()
            let item = try await env.playback.download(Audio.wavBook())
            let key = MediaKey(serverConnectionID: env.playback.fixture.connectionID, libraryItemId: item.libraryItemId)
            // A closure of the item is open and no stopper is run for it: nothing but the admission's
            // own validation can refuse the start below, and the files and item stay in place.
            let closure = env.gate.beginClosing(key)
            let (coordinator, engine, _) = env.playback.coordinator()
            let held = StubGate()
            env.playback.held.gate.withLock { $0 = held }
            let start = Task { @MainActor in await coordinator.play(itemID: item.libraryItemId) }
            #expect(await env.playback.eventually { env.playback.held.arrived.withLock { $0 } })
            closure.finish()
            #expect(env.gate.openClosures == 0)
            held.open()
            await start.value
            #expect(engine.state == .idle)
            #expect(coordinator.phase != .loaded)
            #expect(coordinator.error == .downloadFilesMissing(key))
        }

        private func wavEpisode(_ id: String, ino: String) -> PodcastEpisode {
            let base = LibraryItemFixtures.episode(id: id, ino: ino)
            let metadata = LibraryItemFixtures.fileMetadata(path: "/podcasts/The Show/\(id).wav", size: 100)
            return PodcastEpisode(
                id: id, libraryItemId: "li_pod", season: "1", episode: "2", title: "Episode \(id)",
                chapters: base.chapters,
                audioFile: AudioFile(ino: ino, metadata: metadata, duration: Self.trackSeconds, mimeType: "audio/wav"),
                audioTrack: AudioTrack(
                    index: nil, startOffset: 0, duration: Self.trackSeconds, title: "Episode \(id)",
                    contentUrl: "/api/items/li_pod/file/url-\(ino)", mimeType: "audio/wav", metadata: metadata),
                publishedAt: 1_690_000_000_000, duration: Self.trackSeconds, size: 100)
        }
    }

    extension LocalAudioSetAdmission {
        fileprivate var isNone: Bool {
            if case .none = self { return true }
            return false
        }
    }
#endif
