#if os(macOS)
    import ABSCore
    import ABSPlayback
    import AVFoundation
    import Darwin
    import Foundation
    import Observation
    import Synchronization
    import Testing

    @testable import ABSAPI
    @testable import ABSAppModel
    @testable import ABSData
    @testable import ABSDownloads

    // Sample synchronously on the caller's thread without hopping executors.
    private func generateTestIsOnMainThread() -> Bool { Thread.isMainThread }

    private actor GenerateGate {
        nonisolated let entered = AsyncStream<Void>.makeStream()
        private var release: CheckedContinuation<Void, Never>?
        func wait() async {
            await withCheckedContinuation {
                release = $0
                entered.continuation.yield(())
            }
        }
        func open() { release?.resume(); release = nil }
    }

    @MainActor @Observable
    final class GenerateAccounts: AccountSessionSource {
        let accounts: AccountManager
        let store: ServerConnectionStore
        let keychain = InMemoryKeychain()
        let host = UUID().uuidString.lowercased() + ".generate.test"

        init() throws {
            store = ServerConnectionStore(modelContainer: try DataStack(location: .inMemory).container)
            accounts = AccountManager(
                store: store, keychain: keychain,
                validator: ServerValidator(sessionConfiguration: { StubURLProtocol.sessionConfiguration() }),
                sessionConfiguration: { StubURLProtocol.sessionConfiguration() })
            StubURLProtocol.register(host: host) { request in
                switch request.url?.path {
                case "/status":
                    .json(#"{"app":"audiobookshelf","serverVersion":"2.26.0","isInit":true,"authMethods":["local"]}"#)
                case "/login", "/api/authorize":
                    .json(
                        #"{"user":{"id":"reader","username":"reader","type":"admin","accessToken":"access","refreshToken":"refresh"},"serverSettings":{"version":"2.26.0"}}"#
                    )
                default: .json("{}", status: 404)
                }
            }
        }

        func signIn() async throws {
            let validated = try await ServerValidator(sessionConfiguration: { StubURLProtocol.sessionConfiguration() })
                .validate(address: "https://" + host)
            try await accounts.connect(local: validated, username: "reader", password: "fixture")
        }
        var phase: AccountSessionPhase {
            guard let user = accounts.state.user else { return .signedOut }
            return .active(SessionIdentity(connectionID: user.connectionID, userID: user.userId), isOffline: false)
        }
        var client: APIClient? { accounts.client }
        func readerActivation(for identity: SessionIdentity) -> ReaderAccountActivation? {
            accounts.readerActivation(for: identity)
        }
        func endActivation(of identity: SessionIdentity) { accounts.endActivation(of: identity.connectionID) }
        func restore() async throws {}
        func logout() async -> URL? { await accounts.logout() }
        func `switch`(to id: UUID) async throws { try await accounts.switch(to: id) }
        func remove(_ id: UUID) async throws -> URL? { try await accounts.remove(id) }
    }

    /// Real generated audio, shared-store provenance and protected issuer. No fabricated binding.
    final class GenerateInput: Sendable {
        private struct Engine: DownloadEngineControlling {
            var updates: AsyncStream<DownloadUpdate> { AsyncStream { $0.finish() } }
            var progress: AsyncStream<DownloadProgress> { AsyncStream { $0.finish() } }
            func start(partIDs: [UUID]) async {}
            func stop(partIDs: [UUID], keepingResumeData: Bool) async {}
            func attachSurvivingTransfers() async -> Bool { false }
            func pause(recordID: UUID) async throws -> Bool { false }
            func resume(recordID: UUID) async throws -> Bool { false }
            func resume(recordID: UUID, unlessQuiescedSince generation: Int) async throws -> Bool { false }
            func quiesceGeneration() async -> Int { 0 }
            func hasQuiesced(connectionID: UUID, since generation: Int) async -> Bool { false }
        }
        private struct Capacity: StorageCapacityProviding {
            func availableCapacity() async throws -> Int64 { .max }
        }
        let root: URL
        let manager: DownloadManager
        let storage: AudioSnapshotStorage
        let key: MediaKey
        let address: String

        init(
            connections: ServerConnectionStore, connection: ServerConnectionDTO,
            hooks: AudioSnapshotNamespace.Hooks = .init()
        ) async throws {
            let canonical = try #require(realpath(FileManager.default.temporaryDirectory.path, nil))
            defer { free(canonical) }
            let root = URL(filePath: String(cString: canonical), directoryHint: .isDirectory)
                .appending(path: "generate-input-" + UUID().uuidString)
            var installed = false
            defer { if !installed { try? FileManager.default.removeItem(at: root) } }
            let data = root.appending(path: "Data")
            let library = data.appending(path: "Library")
            let support = library.appending(path: "Application Support")
            for directory in [root, data, library, support, library.appending(path: "Caches")] {
                try FileManager.default.createDirectory(
                    at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            }
            let locations = DownloadLocations(root: support)
            try locations.prepare()
            let audio = root.appending(path: "generated.caf")
            let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1))
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000))
            buffer.frameLength = 16_000
            let samples = try #require(buffer.floatChannelData)[0]
            samples.update(repeating: 0, count: 16_000)
            do {
                let file = try AVAudioFile(forWriting: audio, settings: format.settings)
                try file.write(from: buffer)
            }
            let metadata = FileMetadata(
                filename: "generated.caf", ext: ".caf", path: "/generated.caf", size: try Data(contentsOf: audio).count)
            let book = LibraryItem(
                id: "generated", libraryId: "library", mediaType: .book,
                media: .book(
                    Book(
                        id: "book", libraryItemId: "generated", metadata: BookMetadata(title: "Generated"),
                        audioFiles: [
                            AudioFile(index: 1, ino: "one", metadata: metadata, duration: 2, mimeType: "audio/x-caf")
                        ],
                        tracks: [
                            AudioTrack(
                                index: 1, startOffset: 7, duration: 2, contentUrl: "/generated.caf",
                                mimeType: "audio/x-caf", metadata: metadata)
                        ])))
            let downloads = DownloadStore(modelContainer: connections.modelContainer)
            let items = LocalItemStore(sharingWith: downloads)
            var record = try DownloadPlanner(locations: locations).plan(
                item: book, episodeID: nil, connectionID: connection.id, existingCoverPath: nil)
            for index in record.parts.indices {
                record.parts[index].state = .completed
                record.parts[index].bytesWritten = record.parts[index].expectedBytes
            }
            let item = try await items.upsertFromDownload(record)
            let destination = try locations.fileURL(
                forRelativePath: #require(item.files.first { $0.kind == .audio }).relativePath)
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: audio, to: destination)
            let manager = DownloadManager(
                store: downloads, localItems: items, engine: Engine(), locations: locations, capacity: Capacity())
            let storage = try AudioSnapshotStorage(
                locations: locations, fixture: .structuralFixture(dataDirectory: data), capacity: Capacity(),
                hooks: hooks)
            manager.audioSets.install(storage)
            self.manager = manager
            self.storage = storage
            self.root = root
            key = MediaKey(serverConnectionID: connection.id, libraryItemId: book.id)
            address = connection.address
            installed = true
        }
        func issue() async throws -> TranscriptionInputOwner {
            try await manager.issueTranscriptionInput(key: key, serverAddress: address, serverUserID: "reader")
        }
        deinit { try? FileManager.default.removeItem(at: root) }
    }

    @MainActor @Suite(.timeLimit(.minutes(1)))
    struct SessionTranscriptGenerationTests {
        private struct Harness {
            let source: GenerateAccounts
            let lifecycle: SessionLifecycle
            let input: GenerateInput
            let control: FakePlaybackControl
            let current: CurrentPlayback
            let model: SessionTranscriptModel
        }

        private func setup(
            hooks: AudioSnapshotNamespace.Hooks = .init(), beforeCredentialRead: (@Sendable () async -> Void)? = nil,
            didCancel: (@Sendable () -> Void)? = nil, speech: SessionSpeechTranscriber.Stream? = nil,
            speechLocales: @escaping @Sendable () async -> [Locale] = { [Locale(identifier: "en-US")] },
            assetStatus: @escaping @Sendable (Locale) async -> SpeechAssetStatus = { _ in .installed },
            installAssets: @escaping @Sendable (Locale) async throws -> SpeechAssetStatus = { _ in .installed }
        ) async throws -> Harness {
            let source = try GenerateAccounts()
            try await source.signIn()
            let input = try await GenerateInput(
                connections: source.store, connection: #require(source.accounts.activeConnection), hooks: hooks)
            let lifecycle = SessionLifecycle(source: source)
            let current = CurrentPlayback()
            let control = FakePlaybackControl()
            control.load(FakePlaybackControl.bookSession(), at: 7.5, playing: false)
            control.mediaKey = input.key
            control.timeline = PlaybackTimeline(tracks: [AudioTrack(startOffset: 7, duration: 2)], chapters: [])
            control.linksIssuedAudio = true
            current.bind(control)
            let originalStartGeneration = control.startGeneration
            let originalMediaKey = control.mediaKey
            let originalTime = control.currentTime
            let originalPlayIntent = control.isPlaybackRequested
            let defaultSpeech: SessionSpeechTranscriber.Stream = { url, _, limits, _, sink in
                #expect(!generateTestIsOnMainThread())
                #expect(limits.maxFrames == 16_588_800_000 && limits.maxDuration == 86_400)
                #expect(limits.maxFileBytes == AudioSnapshotStorage.maximumLogicalBytes)
                await MainActor.run {
                    #expect(control.linkCount == 0)
                    #expect(control.startGeneration == originalStartGeneration)
                    #expect(control.mediaKey == originalMediaKey)
                    #expect(control.currentTime == originalTime)
                    #expect(control.isPlaybackRequested == originalPlayIntent)
                    #expect(control.loadedAudioSet == nil)
                    #expect(FileManager.default.fileExists(atPath: url.path))
                }
                let file = try AVAudioFile(forReading: url)
                _ = try SpeechFileTranscriber.inputDuration(
                    frames: file.length, rate: file.processingFormat.sampleRate, limits: limits)
                try await sink(.init(text: "Genuine captured audio", start: 0, end: 1))
            }
            let production = SessionTranscriptGeneration(
                accounts: source.accounts, lifecycle: lifecycle, downloads: input.manager,
                testingBeforeCredentialRead: beforeCredentialRead, testingSpeech: speech ?? defaultSpeech,
                testingSpeechLocales: speechLocales, testingSpeechAssetStatus: assetStatus,
                testingInstallSpeechAssets: installAssets)
            let model = SessionTranscriptModel(
                playback: current, production: production, testingDidCancelAttempt: didCancel)
            lifecycle.register(model, stage: .progressSource)
            await lifecycle.start()
            return Harness(
                source: source, lifecycle: lifecycle, input: input, control: control, current: current, model: model)
        }

        @Test func downloadedBookCanBeTranscribedWhileAnotherBookKeepsPlaying() async throws {
            let calls = Mutex(0)
            let harness = try await setup(speech: { _, _, _, _, sink in
                calls.withLock { $0 += 1 }
                try await sink(.init(text: "Standalone transcript", start: 0, end: 1))
            })
            harness.control.load(FakePlaybackControl.bookSession(item: "currently-playing"), at: 123, playing: true)
            let playingKey = try #require(harness.control.mediaKey)

            #expect(harness.model.generate(for: harness.input.key, itemTitle: "Generated book"))
            await harness.model.waitForAttempt()

            #expect(calls.withLock { $0 } == 1)
            #expect(harness.control.linkCount == 0)
            #expect(harness.control.mediaKey == playingKey)
            #expect(harness.control.currentTime == 123)
            #expect(harness.control.isPlaybackRequested)
            #expect(!harness.model.isPlaybackLinked(for: harness.input.key))
            #expect(harness.model.currentParagraph(for: harness.input.key) == nil)
            #expect(
                harness.model.transcript(for: harness.input.key)?.cues.map(\.segment.text) == ["Standalone transcript"])

            // A subsequent capture may be blocked while the standalone snapshot is retained for
            // later linking. Preserve the prior completed transcript and explain that constraint.
            #expect(harness.model.generate(for: harness.input.key, itemTitle: "Generated book"))
            await harness.model.waitForAttempt()
            #expect(harness.model.notice(for: harness.input.key)?.kind == .snapshotBusy)
            #expect(calls.withLock { $0 } == 1)
            #expect(
                harness.model.transcript(for: harness.input.key)?.cues.map(\.segment.text) == ["Standalone transcript"])
            #expect(harness.model.paragraphIDs(for: harness.input.key).count == 1)
            #expect(harness.model.canReleaseRetainedSource(for: harness.input.key))
            #expect(harness.model.releaseRetainedSource(for: harness.input.key))
            #expect(!harness.model.hasRetainedSource(for: harness.input.key))
            #expect(harness.model.transcript(for: harness.input.key) != nil)
            #expect(harness.model.generate(for: harness.input.key, itemTitle: "Generated book"))
            await harness.model.waitForAttempt()
            #expect(calls.withLock { $0 } == 2)
            #expect(
                harness.model.transcript(for: harness.input.key)?.cues.map(\.segment.text) == ["Standalone transcript"])

            harness.control.load(
                FakePlaybackControl.bookSession(item: harness.input.key.libraryItemId), at: 11, playing: true)
            harness.control.mediaKey = harness.input.key
            #expect(harness.model.canLinkTranscriptToCurrentPlayback(for: harness.input.key))
            #expect(await harness.model.linkTranscriptToCurrentPlayback(for: harness.input.key))
            #expect(harness.model.isPlaybackLinked(for: harness.input.key))
        }

        @Test func standaloneTranscriptLinksOnlyAfterExplicitLoadAndThenSeeksSameSnapshot() async throws {
            let harness = try await setup(speech: { _, _, _, _, sink in
                try await sink(.init(text: "Standalone transcript", start: 0, end: 1))
            })
            harness.control.load(FakePlaybackControl.bookSession(item: "currently-playing"), at: 123, playing: true)
            let unrelatedKey = try #require(harness.control.mediaKey)

            #expect(harness.model.generate(for: harness.input.key, itemTitle: "Generated book"))
            await harness.model.waitForAttempt()
            #expect(harness.control.linkCount == 0)
            #expect(harness.control.mediaKey == unrelatedKey && harness.control.currentTime == 123)
            #expect(harness.control.isPlaybackRequested)
            #expect(!harness.model.canLinkTranscriptToCurrentPlayback(for: harness.input.key))

            harness.control.load(
                FakePlaybackControl.bookSession(item: harness.input.key.libraryItemId), at: 11, playing: true)
            harness.control.mediaKey = harness.input.key
            #expect(harness.model.canLinkTranscriptToCurrentPlayback(for: harness.input.key))
            #expect(await harness.model.linkTranscriptToCurrentPlayback(for: harness.input.key))
            #expect(harness.model.isPlaybackLinked(for: harness.input.key))
            #expect(harness.control.linkCount == 1)
            #expect(harness.control.loadedAudioSet != nil)
            #expect(harness.control.linkAttemptedURLs == harness.control.loadedAudioSet?.entries.map(\.url))
            #expect(harness.control.currentTime == 11 && harness.control.isPlaybackRequested)
            #expect(harness.control.calls.isEmpty)

            let paragraph = try #require(harness.model.paragraphID(at: 0, for: harness.input.key))
            await harness.model.userRead(paragraph, for: harness.input.key)
            #expect(harness.control.calls == [.seek(7)])
            #expect(harness.control.isPlaybackRequested)

            harness.control.clearCalls()
            harness.control.load(FakePlaybackControl.bookSession(item: "currently-playing"), at: 22, playing: true)
            harness.control.loadedAudioSet = nil
            #expect(harness.model.transcript(for: harness.input.key) != nil)
            #expect(!harness.model.isPlaybackLinked(for: harness.input.key))
            #expect(!harness.model.canLinkTranscriptToCurrentPlayback(for: harness.input.key))

            harness.control.load(
                FakePlaybackControl.bookSession(item: harness.input.key.libraryItemId), at: 33, playing: false)
            harness.control.mediaKey = harness.input.key
            #expect(harness.model.canLinkTranscriptToCurrentPlayback(for: harness.input.key))
            #expect(await harness.model.linkTranscriptToCurrentPlayback(for: harness.input.key))
            #expect(harness.model.isPlaybackLinked(for: harness.input.key))
            #expect(harness.control.currentTime == 33 && !harness.control.isPlaybackRequested)

            harness.control.load(FakePlaybackControl.bookSession(item: "currently-playing"), at: 44, playing: true)
            harness.control.loadedAudioSet = nil
            #expect(harness.model.transcript(for: harness.input.key) != nil)
            #expect(harness.model.canReleaseRetainedSource(for: harness.input.key))
            #expect(harness.model.releaseRetainedSource(for: harness.input.key))
            #expect(!harness.model.hasRetainedSource(for: harness.input.key))
            #expect(harness.model.transcript(for: harness.input.key) != nil)
        }

        @Test func revokedCompletedSourceIsReleasedBeforeRetryingGeneration() async throws {
            let calls = Mutex(0)
            let harness = try await setup(speech: { _, _, _, _, sink in
                calls.withLock { $0 += 1 }
                try await sink(.init(text: "Transcript", start: 0, end: 1))
            })
            #expect(harness.model.generate(for: harness.input.key))
            await harness.model.waitForAttempt()
            #expect(harness.model.transcript(for: harness.input.key) != nil)

            let closure = harness.input.manager.sourceGate.beginClosing(harness.input.key)
            _ = harness.input.storage.revokeSlots(for: closure)
            closure.finish()
            #expect(harness.model.transcript(for: harness.input.key) == nil)
            #expect(harness.model.generate(for: harness.input.key))
            await harness.model.waitForAttempt()

            #expect(calls.withLock { $0 } == 2)
            #expect(harness.model.notice(for: harness.input.key) == nil)
            #expect(harness.model.transcript(for: harness.input.key)?.cues.map(\.segment.text) == ["Transcript"])
        }

        @Test func sourceGateClosureDuringCaptureShowsSourceChangedBeforeSpeech() async throws {
            let managerAndKey = Mutex<(DownloadManager, MediaKey)?>(nil)
            let armed = Mutex(false)
            let hooks = AudioSnapshotNamespace.Hooks(beforeCapture: {
                let shouldClose = armed.withLock { value in
                    guard value else { return false }
                    value = false
                    return true
                }
                guard shouldClose, let (manager, key) = managerAndKey.withLock({ $0 }) else { return }
                let closure = manager.sourceGate.beginClosing(key)
                closure.finish()
            })
            let speechCalls = Mutex(0)
            let harness = try await setup(
                hooks: hooks,
                speech: { _, _, _, _, _ in
                    speechCalls.withLock { $0 += 1 }
                })
            managerAndKey.withLock { $0 = (harness.input.manager, harness.input.key) }
            armed.withLock { $0 = true }

            #expect(harness.model.generate(for: harness.input.key, itemTitle: "Generated book"))
            await harness.model.waitForAttempt()

            #expect(harness.model.notice(for: harness.input.key)?.kind == .sourceChanged)
            #expect(speechCalls.withLock { $0 } == 0)
            #expect(!harness.model.isBusy)
        }

        @Test func gateClosureDuringVerifyIssuedBusyRaceReportsSourceChanged() async throws {
            let captured = Mutex<(DownloadManager, AudioSnapshotStorage, MediaKey)?>(nil)
            let armed = Mutex(false)
            let hooks = AudioSnapshotNamespace.Hooks(beforeCurrency: {
                let shouldClose = armed.withLock { value in
                    guard value else { return false }
                    value = false
                    return true
                }
                guard shouldClose, let (manager, storage, key) = captured.withLock({ $0 }) else { return }
                let closure = manager.sourceGate.beginClosing(key)
                _ = storage.revokeSlots(for: closure)
                closure.finish()
            })
            let speechCalls = Mutex(0)
            let harness = try await setup(
                hooks: hooks,
                speech: { _, _, _, _, _ in
                    speechCalls.withLock { $0 += 1 }
                })
            captured.withLock { $0 = (harness.input.manager, harness.input.storage, harness.input.key) }
            armed.withLock { $0 = true }

            #expect(harness.model.generate(for: harness.input.key, itemTitle: "Generated book"))
            await harness.model.waitForAttempt()

            #expect(harness.model.notice(for: harness.input.key)?.kind == .sourceChanged)
            #expect(speechCalls.withLock { $0 } == 0)
        }

        @Test func cacheUnavailableAfterJoinedSpeechExplainsRecovery() async throws {
            let gate = GenerateGate()
            let failCurrencyCheck = Mutex(false)
            let hooks = AudioSnapshotNamespace.Hooks(beforeCurrency: {
                if failCurrencyCheck.withLock({ $0 }) { throw AudioSnapshotError.unsafeSource }
            })
            let harness = try await setup(
                hooks: hooks,
                speech: { _, _, _, _, sink in
                    try await sink(.init(text: "Cache check", start: 0, end: 1))
                    await gate.wait()
                })
            #expect(harness.model.generate(for: harness.input.key, itemTitle: "Generated book"))
            var entered = gate.entered.stream.makeAsyncIterator()
            _ = await entered.next()
            failCurrencyCheck.withLock { $0 = true }
            await gate.open()
            await harness.model.waitForAttempt()

            #expect(harness.model.notice(for: harness.input.key)?.kind == .snapshotUnavailable)
            #expect(!harness.model.failed(for: harness.input.key))
            #expect(harness.model.transcript(for: harness.input.key) == nil)
        }

        @Test func revokingStandaloneAudioDuringSpeechShowsSourceChangedNotice() async throws {
            let gate = GenerateGate()
            let harness = try await setup(speech: { _, _, _, _, _ in await gate.wait() })
            harness.control.load(FakePlaybackControl.bookSession(item: "currently-playing"), at: 42, playing: true)
            let unrelatedKey = try #require(harness.control.mediaKey)
            #expect(harness.model.generate(for: harness.input.key, itemTitle: "Generated book"))
            var entered = gate.entered.stream.makeAsyncIterator()
            _ = await entered.next()

            let closure = harness.input.manager.sourceGate.beginClosing(harness.input.key)
            _ = harness.input.storage.revokeSlots(for: closure)
            closure.finish()
            await gate.open()
            await harness.model.waitForAttempt()

            #expect(harness.model.notice(for: harness.input.key)?.kind == .sourceChanged)
            #expect(harness.model.transcript(for: harness.input.key) == nil)
            #expect(harness.control.mediaKey == unrelatedKey && harness.control.currentTime == 42)
            #expect(harness.control.isPlaybackRequested)
            #expect(!harness.model.isBusy)
            try await harness.input.storage.retryCleanup()
        }

        @Test func revocationDuringPlayerLinkReportsSourceChangedBeforeSpeech() async throws {
            let gate = GenerateGate()
            let speechCalls = Mutex(0)
            let harness = try await setup(speech: { _, _, _, _, sink in
                speechCalls.withLock { $0 += 1 }
                try await sink(.init(text: "Standalone transcript", start: 0, end: 1))
            })
            #expect(harness.model.generate(for: harness.input.key))
            await harness.model.waitForAttempt()
            #expect(speechCalls.withLock { $0 } == 1)
            #expect(harness.model.canLinkTranscriptToCurrentPlayback(for: harness.input.key))

            harness.control.linkHold = {
                await gate.wait()
                harness.control.linkRefusesWithoutChange = true
            }
            let link = Task { await harness.model.linkTranscriptToCurrentPlayback(for: harness.input.key) }
            var entered = gate.entered.stream.makeAsyncIterator()
            _ = await entered.next()
            let closure = harness.input.manager.sourceGate.beginClosing(harness.input.key)
            _ = harness.input.storage.revokeSlots(for: closure)
            closure.finish()
            await gate.open()

            let linked = await link.value
            #expect(!linked)
            #expect(harness.model.notice(for: harness.input.key)?.kind == .sourceChanged)
            #expect(speechCalls.withLock { $0 } == 1)
            #expect(harness.model.transcript(for: harness.input.key) == nil)
            #expect(!harness.model.isPlaybackLinked(for: harness.input.key))
        }

        @Test func generateFromLoadedItemDoesNotRelinkUntilUserExplicitlyLinks() async throws {
            let harness = try await setup()
            let requests = StubURLProtocol.requests(host: harness.source.host).count
            let start = harness.current.startGeneration
            #expect(harness.control.linkCount == 0)
            #expect(harness.model.transcript(for: harness.input.key) == nil)
            #expect(harness.control.calls.isEmpty)
            #expect(harness.model.generate(for: harness.input.key))
            #expect(harness.model.isBusy)
            #expect(!harness.model.generate(for: harness.input.key))
            #expect(harness.model.startIssue(for: harness.input.key) == .alreadyRunning)
            await harness.model.waitForAttempt()
            #expect(harness.current.startGeneration == start)
            #expect(harness.control.linkCount == 0)
            #expect(harness.current.loadedAudioSet == nil)
            #expect(
                harness.model.transcript(for: harness.input.key)?.cues.map(\.segment.text) == ["Genuine captured audio"]
            )
            #expect(harness.model.transcript(for: harness.input.key)?.cues.first?.start == 7)
            #expect(harness.control.currentTime == 7.5 && !harness.control.isPlaybackRequested)
            #expect(harness.control.calls.isEmpty)
            #expect(harness.model.canLinkTranscriptToCurrentPlayback(for: harness.input.key))

            #expect(await harness.model.linkTranscriptToCurrentPlayback(for: harness.input.key))
            #expect(harness.current.startGeneration == start + 1)
            #expect(harness.control.linkCount == 1 && harness.current.loadedAudioSet != nil)
            #expect(harness.control.currentTime == 7.5 && !harness.control.isPlaybackRequested)
            let id = try #require(harness.model.paragraphID(at: 0, for: harness.input.key))
            await harness.model.userRead(id, for: harness.input.key)
            #expect(harness.control.calls == [.seek(7)])
            #expect(!harness.control.isPlaybackRequested)
            #expect(StubURLProtocol.requests(host: harness.source.host).count == requests)
        }

        @Test func streamedSpeechReportsApproximateAudioCoverageWithoutAnETA() async throws {
            let gate = GenerateGate()
            let harness = try await setup(speech: { _, _, _, _, sink in
                try await sink(.init(text: "Progress sample", start: 0, end: 1))
                await gate.wait()
            })
            #expect(harness.model.generate(for: harness.input.key))
            var entered = gate.entered.stream.makeAsyncIterator()
            _ = await entered.next()

            let progress = try #require(harness.model.generationProgress)
            #expect(progress.phase == .transcribing)
            #expect(progress.currentTrack == 1 && progress.trackCount == 1)
            #expect(abs(try #require(progress.fractionCompleted) - 0.5) < 0.001)

            await gate.open()
            await harness.model.waitForAttempt()
            #expect(!harness.model.isBusy && harness.model.generationProgress == nil)
            #expect(harness.model.transcript(for: harness.input.key) != nil)
        }

        @Test func missingDownloadedAudioGetsSpecificActionableNotice() async throws {
            let harness = try await setup(speech: { _, _, _, _, _ in
                Issue.record("Speech must not start for an item without a local download")
            })
            let missingKey = MediaKey(
                serverConnectionID: harness.input.key.serverConnectionID, libraryItemId: "not-downloaded")

            #expect(harness.model.generate(for: missingKey, itemTitle: "Missing book"))
            await harness.model.waitForAttempt()

            #expect(harness.model.notice(for: missingKey)?.kind == .downloadRequired)
            #expect(!harness.model.isBusy)
            #expect(harness.control.linkCount == 0)
            #expect(harness.control.calls.isEmpty)
            #expect(harness.model.transcript(for: missingKey) == nil)
        }

        @Test func occupiedSnapshotSlotExplainsWhyDownloadedGenerationCouldNotStart() async throws {
            let speechCalls = Mutex(0)
            let harness = try await setup(speech: { _, _, _, _, _ in
                speechCalls.withLock { $0 += 1 }
            })
            let retained = try await harness.input.issue()

            #expect(harness.model.generate(for: harness.input.key, itemTitle: "Generated book"))
            await harness.model.waitForAttempt()

            #expect(harness.model.notice(for: harness.input.key)?.kind == .snapshotBusy)
            #expect(speechCalls.withLock { $0 } == 0)
            #expect(!harness.model.isBusy)
            await retained.abandonBeforeStart()
        }

        @Test func unexpectedSpeechCancellationShowsFailureInsteadOfSilentIdle() async throws {
            let harness = try await setup(speech: { _, _, _, _, _ in throw CancellationError() })
            #expect(harness.model.generate(for: harness.input.key, itemTitle: "Generated book"))
            await harness.model.waitForAttempt()

            #expect(harness.model.failed(for: harness.input.key))
            #expect(harness.model.notice(for: harness.input.key)?.kind == .failed)
            #expect(harness.model.transcript(for: harness.input.key) == nil)
        }

        @Test func unavailableSessionAdmissionIsExplainedBeforeAudioCapture() async throws {
            let harness = try await setup()
            let key = harness.input.key
            harness.source.accounts.endActivation(of: key.serverConnectionID)

            #expect(!harness.model.generate(for: key))
            #expect(harness.model.startIssue(for: key) == .sessionNotReady)
            #expect(harness.control.linkCount == 0)
            #expect(harness.model.transcript(for: key) == nil)
        }

        @Test func playbackChangesDuringCredentialCheckDoNotAffectStandaloneGeneration() async throws {
            let gate = GenerateGate()
            let calls = Mutex(0)
            let harness = try await setup(
                beforeCredentialRead: { await gate.wait() },
                speech: { _, _, _, _, sink in
                    calls.withLock { $0 += 1 }
                    try await sink(.init(text: "Standalone transcript", start: 0, end: 1))
                })
            let key = harness.input.key
            #expect(harness.model.generate(for: key))
            var entered = gate.entered.stream.makeAsyncIterator()
            _ = await entered.next()

            harness.control.load(FakePlaybackControl.bookSession(item: "changed-during-check"), at: 321, playing: true)
            let changedKey = try #require(harness.control.mediaKey)
            await gate.open()
            await harness.model.waitForAttempt()

            #expect(harness.model.notice(for: key) == nil)
            #expect(calls.withLock { $0 } == 1)
            #expect(harness.model.transcript(for: key)?.cues.map(\.segment.text) == ["Standalone transcript"])
            #expect(harness.control.mediaKey == changedKey && harness.control.currentTime == 321)
            #expect(harness.control.isPlaybackRequested && harness.control.linkCount == 0)
        }

        @Test func credentialAwaitRetainsOriginalActivationEvenWhenLifecycleStillLooksReady() async throws {
            let gate = GenerateGate()
            let harness = try await setup(beforeCredentialRead: { await gate.wait() })
            let ready = try #require(harness.lifecycle.readerContentReadiness?.session)
            let activation = try #require(ready.readerActivation)
            #expect(harness.model.generate(for: harness.input.key))
            var entered = gate.entered.stream.makeAsyncIterator()
            _ = await entered.next()
            // Real account epoch revocation, before a coalesced lifecycle transition reconciles.
            harness.source.accounts.endActivation(of: harness.input.key.serverConnectionID)
            #expect(harness.lifecycle.isReady(identity: ready.identity, sessionID: ready.sessionID))
            #expect(!activation.isCurrent)
            #expect(harness.source.accounts.readerActivation(for: ready.identity) != activation)
            await gate.open()
            await harness.model.waitForAttempt()
            #expect(!harness.model.isBusy && !harness.model.failed)
            #expect(harness.control.linkCount == 0 && harness.control.calls.isEmpty)
            #expect(harness.model.transcript(for: harness.input.key) == nil)
            // No input owner/hold was acquired by stale account admission.
            let input = try await harness.input.issue()
            await input.abandonBeforeStart()
        }

        @Test func credentialAwaitCannotUpgradeToARealSameAccountReauthentication() async throws {
            let gate = GenerateGate()
            let harness = try await setup(beforeCredentialRead: { await gate.wait() })
            let ready = try #require(harness.lifecycle.readerContentReadiness?.session)
            let original = try #require(ready.readerActivation)
            #expect(harness.model.generate(for: harness.input.key))
            var entered = gate.entered.stream.makeAsyncIterator()
            _ = await entered.next()
            // Actual AccountManager sign-in replaces the credential instance under the held read.
            // The stub even reuses token strings, so token equality cannot be our authority.
            try await harness.source.signIn()
            #expect(harness.source.accounts.activeConnection?.id == ready.identity.connectionID)
            #expect(!original.isCurrent)
            await gate.open()
            await harness.model.waitForAttempt()
            #expect(!harness.model.isBusy && harness.control.linkCount == 0)
            #expect(harness.model.transcript(for: harness.input.key) == nil && harness.control.calls.isEmpty)
        }

        @Test func credentialReadUsesOnlyExistingTokenWithoutNetworkOrVaultMutation() async throws {
            let gate = GenerateGate()
            let harness = try await setup(beforeCredentialRead: { await gate.wait() })
            let vault = CredentialVault(keychain: harness.source.keychain)
            let before = try vault.credentials(for: harness.input.key.serverConnectionID)
            let requests = StubURLProtocol.requests(host: harness.source.host).count
            #expect(harness.model.generate(for: harness.input.key))
            var entered = gate.entered.stream.makeAsyncIterator()
            _ = await entered.next()
            #expect(harness.control.linkCount == 0 && harness.model.isBusy)
            await gate.open()
            await harness.model.waitForAttempt()
            let after = try vault.credentials(for: harness.input.key.serverConnectionID)
            #expect(before.session == after.session && before.sessionInstanceID == after.sessionInstanceID)
            #expect(before.customHeaders == after.customHeaders)
            #expect(StubURLProtocol.requests(host: harness.source.host).count == requests)
            #expect(harness.model.transcript(for: harness.input.key) != nil)
        }

        @Test func cancellationDuringRealIssueJoinsBeforeNextAttemptAndNeverLinks() async throws {
            let gate = GenerateGate()
            let calls = Mutex(0)
            var hooks = AudioSnapshotNamespace.Hooks()
            hooks.beforeCapture = { await gate.wait() }
            let harness = try await setup(hooks: hooks, speech: { _, _, _, _, _ in calls.withLock { $0 += 1 } })
            #expect(harness.model.generate(for: harness.input.key))
            var entered = gate.entered.stream.makeAsyncIterator()
            _ = await entered.next()
            harness.model.cancel()
            #expect(harness.model.isBusy)
            #expect(!harness.model.generate(for: harness.input.key))
            #expect(harness.model.transcript(for: harness.input.key) == nil)
            await gate.open()
            await harness.model.waitForAttempt()
            #expect(!harness.model.isBusy && harness.control.linkCount == 0)
            #expect(calls.withLock { $0 } == 0 && harness.control.calls.isEmpty)
            // Second actual capture is possible only after the first creator/cleanup joined.
            #expect(harness.model.generate(for: harness.input.key))
            _ = await entered.next()
            harness.model.cancel()
            await gate.open()
            await harness.model.waitForAttempt()
            #expect(!harness.model.isBusy)
        }

        @Test func changingPlayerAudioDoesNotCancelStandaloneGeneration() async throws {
            let gate = GenerateGate()
            let calls = Mutex(0)
            let harness = try await setup(speech: { _, _, _, _, sink in
                calls.withLock { $0 += 1 }
                try await sink(.init(text: "Standalone transcript", start: 0, end: 1))
                await gate.wait()
            })
            harness.control.load(FakePlaybackControl.bookSession(item: "currently-playing"), at: 123, playing: true)
            let firstKey = try #require(harness.control.mediaKey)
            #expect(harness.model.generate(for: harness.input.key, itemTitle: "Generated book"))
            var entered = gate.entered.stream.makeAsyncIterator()
            _ = await entered.next()

            harness.control.load(FakePlaybackControl.bookSession(item: "changed-during-speech"), at: 456, playing: true)
            let changedKey = try #require(harness.control.mediaKey)
            await gate.open()
            await harness.model.waitForAttempt()

            #expect(firstKey != changedKey)
            #expect(harness.control.mediaKey == changedKey && harness.control.currentTime == 456)
            #expect(harness.control.isPlaybackRequested && harness.control.linkCount == 0)
            #expect(calls.withLock { $0 } == 1)
            #expect(harness.model.notice(for: harness.input.key) == nil)
            #expect(
                harness.model.transcript(for: harness.input.key)?.cues.map(\.segment.text) == ["Standalone transcript"])
        }

        @Test func dismissDuringStandaloneGenerationKeepsTheAppOwnedAttemptAlive() async throws {
            let gate = GenerateGate()
            let calls = Mutex(0)
            let harness = try await setup(speech: { _, _, _, _, sink in
                calls.withLock { $0 += 1 }
                try await sink(.init(text: "Standalone transcript", start: 0, end: 1))
                await gate.wait()
            })
            #expect(harness.model.generate(for: harness.input.key, itemTitle: "Generated book"))
            var entered = gate.entered.stream.makeAsyncIterator()
            _ = await entered.next()
            #expect(harness.model.activeKey == harness.input.key)
            #expect(harness.model.activeTitle == "Generated book")
            let generation = harness.model.generation
            harness.model.dismiss(for: harness.input.key)
            #expect(harness.model.generation == generation && harness.model.isBusy)
            #expect(!harness.model.generate(for: harness.input.key))

            await gate.open()
            await harness.model.waitForAttempt()
            #expect(!harness.model.isBusy)
            #expect(harness.control.linkCount == 0 && harness.control.calls.isEmpty)
            #expect(calls.withLock { $0 } == 1)
            #expect(
                harness.model.transcript(for: harness.input.key)?.cues.map(\.segment.text) == ["Standalone transcript"])
        }

        @Test func restartingCurrentPlayerDuringStandaloneSpeechDoesNotRelink() async throws {
            let gate = GenerateGate()
            let calls = Mutex(0)
            let harness = try await setup(speech: { _, _, _, _, sink in
                calls.withLock { $0 += 1 }
                try await sink(.init(text: "Standalone transcript", start: 0, end: 1))
                await gate.wait()
            })
            #expect(harness.model.generate(for: harness.input.key))
            var entered = gate.entered.stream.makeAsyncIterator()
            _ = await entered.next()

            harness.control.start(FakePlaybackControl.bookSession(), at: 9)
            await gate.open()
            await harness.model.waitForAttempt()

            #expect(calls.withLock { $0 } == 1)
            #expect(harness.control.linkCount == 0)
            #expect(harness.control.phase == .starting && harness.control.isPlaybackRequested)
            #expect(harness.model.notice(for: harness.input.key) == nil)
            #expect(
                harness.model.transcript(for: harness.input.key)?.cues.map(\.segment.text) == ["Standalone transcript"])
        }

        @Test func playbackRebindDuringStandaloneSpeechDoesNotHideCompletedText() async throws {
            let gate = GenerateGate()
            let harness = try await setup(speech: { _, _, _, _, sink in
                try await sink(.init(text: "Standalone transcript", start: 0, end: 1))
                await gate.wait()
            })
            let key = harness.input.key
            #expect(harness.model.generate(for: key))
            var entered = gate.entered.stream.makeAsyncIterator()
            _ = await entered.next()

            harness.current.bind(harness.control)  // Same object, new binding generation.
            await gate.open()
            await harness.model.waitForAttempt()

            #expect(!harness.model.isBusy)
            #expect(harness.model.notice(for: key) == nil)
            #expect(harness.model.transcript(for: key)?.cues.map(\.segment.text) == ["Standalone transcript"])
            #expect(harness.control.linkCount == 0 && harness.control.calls.isEmpty)
        }

        @Test func sameMetadataDifferentGenuineBindingKeepsTextButCannotReadOrSeek() async throws {
            let harness = try await setup()
            #expect(harness.model.generate(for: harness.input.key))
            await harness.model.waitForAttempt()
            #expect(await harness.model.linkTranscriptToCurrentPlayback(for: harness.input.key))
            let id = try #require(harness.model.paragraphID(at: 0, for: harness.input.key))
            weak var original = harness.control.loadedAudioSet
            let other = try await GenerateInput(
                connections: harness.source.store, connection: #require(harness.source.accounts.activeConnection))
            let input = try await other.issue()
            await input.abandonBeforeStart()
            #expect(input.binding.key == harness.control.loadedAudioSet?.key)
            #expect(input.binding.entries.map(\.track) == harness.control.loadedAudioSet?.entries.map(\.track))
            harness.control.loadedAudioSet = input.binding
            #expect(original != nil)  // The completed slot still owns its ORIGINAL issued input.
            #expect(harness.model.transcript(for: harness.input.key) != nil)
            #expect(harness.model.currentParagraph(for: harness.input.key) == nil)
            #expect(harness.model.paragraphIDs(for: harness.input.key).count == 1)
            await harness.model.userRead(id, for: harness.input.key)
            #expect(harness.control.calls.isEmpty)
            #expect(harness.model.canReleaseRetainedSource(for: harness.input.key))
            #expect(harness.model.releaseRetainedSource(for: harness.input.key))
            #expect(original == nil)
            #expect(harness.model.transcript(for: harness.input.key) != nil)
            #expect(harness.control.loadedAudioSet === input.binding)
        }

        @Test(arguments: ["cancel", "sessionEnd"])
        func completedDismissalKeepsReopenTextUntilExplicitRetirement(retirement: String) async throws {
            let harness = try await setup()
            #expect(harness.model.generate(for: harness.input.key))
            await harness.model.waitForAttempt()
            #expect(await harness.model.linkTranscriptToCurrentPlayback(for: harness.input.key))
            weak var binding = harness.control.loadedAudioSet
            let urls = try #require(binding).entries.map(\.url)
            let generation = harness.model.generation
            let ids = harness.model.paragraphIDs(for: harness.input.key)
            #expect(ids.count == 1)
            harness.model.dismiss(for: harness.input.key)
            let other = MediaKey(serverConnectionID: harness.input.key.serverConnectionID, libraryItemId: "other")
            #expect(harness.model.transcript(for: other) == nil)
            harness.model.dismiss(for: other)
            #expect(harness.model.generation == generation && !harness.model.isBusy)
            #expect(
                harness.model.transcript(for: harness.input.key)?.cues.map(\.segment.text) == ["Genuine captured audio"]
            )
            #expect(harness.model.paragraphIDs(for: harness.input.key) == ids)
            #expect(harness.model.currentParagraph(for: harness.input.key) == ids.first)
            #expect(harness.control.calls.isEmpty && harness.control.currentTime == 7.5)
            #expect(!harness.control.isPlaybackRequested && binding != nil)
            if retirement == "cancel" {
                harness.model.cancel()
            } else {
                await harness.model.sessionWillEnd(.signOut)
            }
            #expect(harness.model.transcript(for: harness.input.key) == nil && binding != nil)
            try await harness.input.storage.retryCleanup()
            #expect(urls.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
            harness.control.loadedAudioSet = nil
            #expect(binding == nil)
            try await harness.input.storage.retryCleanup()
            #expect(urls.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        }

        @Test func missingSpeechAssetsAreReportedBeforeAudioIsLinked() async throws {
            let calls = Mutex(0)
            let installCalls = Mutex(0)
            let harness = try await setup(
                speech: { _, _, _, _, _ in calls.withLock { $0 += 1 } },
                assetStatus: { _ in .supported },
                installAssets: { _ in
                    installCalls.withLock { $0 += 1 }; return .installed
                })
            let locale = Locale(identifier: "en-US")
            #expect(harness.model.generate(for: harness.input.key, locale: locale))
            await harness.model.waitForAttempt()
            #expect(harness.model.unavailable == .supported)
            #expect(!harness.model.failed && !harness.model.isBusy)
            #expect(harness.control.linkCount == 0 && harness.control.calls.isEmpty)
            #expect(harness.control.loadedAudioSet == nil)
            #expect(calls.withLock { $0 } == 0 && installCalls.withLock { $0 } == 0)
            let next = try await harness.input.issue()
            await next.abandonBeforeStart()
        }

        @Test func speechAssetsInstallOnlyAfterExplicitRequestAndThenGenerate() async throws {
            let status = Mutex<SpeechAssetStatus>(.supported)
            let installs = Mutex<[String]>([])
            let recognizedLocales = Mutex<[String]>([])
            let checkedLocales = Mutex<[String]>([])
            let japanese = Locale(identifier: "ja-JP")
            let locale = Locale.current.identifier == japanese.identifier ? Locale(identifier: "en-US") : japanese
            try #require(Locale.current.identifier != locale.identifier)
            let speech: SessionSpeechTranscriber.Stream = { url, requestedLocale, limits, _, sink in
                recognizedLocales.withLock { $0.append(requestedLocale.identifier) }
                let file = try AVAudioFile(forReading: url)
                _ = try SpeechFileTranscriber.inputDuration(
                    frames: file.length, rate: file.processingFormat.sampleRate, limits: limits)
                try await sink(.init(text: "Explicit language", start: 0, end: 1))
            }
            let harness = try await setup(
                speech: speech, speechLocales: { [locale] },
                assetStatus: { requested in
                    checkedLocales.withLock { $0.append(requested.identifier) }
                    return status.withLock { $0 }
                },
                installAssets: { requested in
                    installs.withLock { $0.append(requested.identifier) }
                    status.withLock { $0 = .installed }
                    return .installed
                })
            await harness.model.loadSupportedSpeechLocales()
            #expect(harness.model.supportedSpeechLocales.map(\.identifier) == [locale.identifier])
            await harness.model.refreshSpeechAssetStatus(for: locale)
            #expect(harness.model.speechAssetStatus == .supported)
            #expect(installs.withLock { $0 }.isEmpty)
            await harness.model.installSpeechAssets(for: locale)
            #expect(installs.withLock { $0 } == [locale.identifier])
            #expect(harness.model.speechAssetStatus == .installed)
            #expect(!harness.model.speechAssetInstallFailed && !harness.model.isInstallingSpeechAssets)
            #expect(harness.control.linkCount == 0)
            #expect(harness.model.generate(for: harness.input.key, locale: locale))
            await harness.model.waitForAttempt()
            #expect(
                harness.model.transcript(for: harness.input.key)?.cues.map(\.segment.text) == ["Explicit language"]
            )
            #expect(recognizedLocales.withLock { $0 } == [locale.identifier])
            #expect(checkedLocales.withLock { $0 } == [locale.identifier, locale.identifier])
        }

        @Test func speechAssetInstallCanBeCancelledOffMainAndBlocksSameLocaleGeneration() async throws {
            let cancellation = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let installs = Mutex(0)
            let locale = Locale(identifier: "en-US")
            let cancellationGate = GenerateGate()
            let harness = try await setup(installAssets: { _ in
                installs.withLock { $0 += 1 }
                return try await withTaskCancellationHandler {
                    await cancellationGate.wait()
                    try Task.checkCancellation()
                    return .installed
                } onCancel: {
                    cancellation.continuation.yield(Thread.isMainThread)
                    cancellation.continuation.finish()
                }
            })
            let install = Task { await harness.model.installSpeechAssets(for: locale) }
            var events = cancellationGate.entered.stream.makeAsyncIterator()
            _ = await events.next()
            #expect(harness.model.isInstallingSpeechAssets(for: locale))
            #expect(!harness.model.generate(for: harness.input.key, locale: locale))
            #expect(harness.model.startIssue(for: harness.input.key) == .installingSpeechAssets)
            await harness.model.installSpeechAssets(for: locale)
            #expect(installs.withLock { $0 } == 1)
            harness.model.cancelSpeechAssetInstall()
            var cancellationEvents = cancellation.stream.makeAsyncIterator()
            let cancellationWasMain = await cancellationEvents.next()
            #expect(cancellationWasMain == false)
            #expect(harness.model.isInstallingSpeechAssets(for: locale))
            await cancellationGate.open()
            await install.value
            #expect(!harness.model.isInstallingSpeechAssets && !harness.model.speechAssetInstallFailed)
            #expect(harness.control.linkCount == 0 && harness.control.calls.isEmpty)
        }

        @Test func downloadAlreadyInProgressIsNotReportedAsAnInstallFailure() async throws {
            let harness = try await setup(
                assetStatus: { _ in .downloading }, installAssets: { _ in .downloading })
            await harness.model.installSpeechAssets(for: Locale(identifier: "en-US"))
            #expect(harness.model.speechAssetStatus == .downloading)
            #expect(!harness.model.speechAssetInstallFailed && !harness.model.isInstallingSpeechAssets)
        }

        @Test func speechAssetInstallFailuresRemainVisibleAndRetryable() async throws {
            let mode = Mutex(0)
            let harness = try await setup(
                assetStatus: { _ in .supported },
                installAssets: { _ in
                    switch mode.withLock({ $0 }) {
                    case 0: throw SpeechFileError.unavailable(.supported)
                    case 1: throw URLError(.cannotConnectToHost)
                    default: return .unknown
                    }
                })
            let locale = Locale(identifier: "en-US")
            await harness.model.installSpeechAssets(for: locale)
            #expect(harness.model.speechAssetStatus == .supported && harness.model.speechAssetInstallFailed)
            mode.withLock { $0 = 1 }
            await harness.model.installSpeechAssets(for: locale)
            #expect(harness.model.speechAssetStatus == .supported && harness.model.speechAssetInstallFailed)
            mode.withLock { $0 = 2 }
            await harness.model.installSpeechAssets(for: locale)
            #expect(harness.model.speechAssetStatus == .unknown && harness.model.speechAssetInstallFailed)
        }

        @Test func localeAssetStatusStaysScopedAcrossConcurrentSelectionsAndInstall() async throws {
            let oldGate = GenerateGate()
            let newGate = GenerateGate()
            let installRaceGate = GenerateGate()
            let oldLocale = Locale(identifier: "ja-JP")
            let newLocale = Locale(identifier: "en-US")
            let staleLocale = Locale(identifier: "fr-CA")
            let harness = try await setup(assetStatus: { requested in
                if requested.identifier == oldLocale.identifier {
                    await oldGate.wait()
                    return .supported
                }
                if requested.identifier == staleLocale.identifier {
                    await installRaceGate.wait()
                    return .supported
                }
                await newGate.wait()
                return .installed
            })
            let oldRefresh = Task { await harness.model.refreshSpeechAssetStatus(for: oldLocale) }
            var oldEntered = oldGate.entered.stream.makeAsyncIterator()
            _ = await oldEntered.next()
            let newRefresh = Task { await harness.model.refreshSpeechAssetStatus(for: newLocale) }
            var newEntered = newGate.entered.stream.makeAsyncIterator()
            _ = await newEntered.next()
            await newGate.open()
            await newRefresh.value
            await oldGate.open()
            await oldRefresh.value
            #expect(harness.model.assetStatus(for: newLocale) == .installed)
            #expect(harness.model.assetStatus(for: oldLocale) == .supported)

            let staleRefresh = Task { await harness.model.refreshSpeechAssetStatus(for: staleLocale) }
            var staleEntered = installRaceGate.entered.stream.makeAsyncIterator()
            _ = await staleEntered.next()
            await harness.model.installSpeechAssets(for: newLocale)
            await installRaceGate.open()
            await staleRefresh.value
            #expect(harness.model.assetStatus(for: newLocale) == .installed)
            #expect(harness.model.assetStatus(for: staleLocale) == .supported)
        }

        @Test func installingOneLocaleDoesNotBlockAnotherInstalledLocale() async throws {
            let installGate = GenerateGate()
            let english = Locale(identifier: "en-US")
            let japanese = Locale(identifier: "ja-JP")
            let harness = try await setup(
                speechLocales: { [english, japanese] },
                assetStatus: { $0.identifier == english.identifier ? .supported : .installed },
                installAssets: { _ in
                    await installGate.wait()
                    return .installed
                })
            await harness.model.loadSupportedSpeechLocales()
            await harness.model.refreshSpeechAssetStatus(for: english)
            await harness.model.refreshSpeechAssetStatus(for: japanese)
            let installing = Task { await harness.model.installSpeechAssets(for: english) }
            var entered = installGate.entered.stream.makeAsyncIterator()
            _ = await entered.next()
            #expect(harness.model.isInstallingSpeechAssets(for: english))
            #expect(!harness.model.isInstallingSpeechAssets(for: japanese))
            #expect(harness.model.assetStatus(for: japanese) == .installed)
            #expect(harness.model.generate(for: harness.input.key, locale: japanese))
            await harness.model.waitForAttempt()
            #expect(
                harness.model.transcript(for: harness.input.key)?.cues.map(\.segment.text) == ["Genuine captured audio"]
            )
            await installGate.open()
            await installing.value
            #expect(harness.model.assetStatus(for: english) == .installed)
            #expect(harness.model.assetStatus(for: japanese) == .installed)
        }

        @Test func olderSameLocaleRefreshCannotOverwriteNewerAssetStatus() async throws {
            let olderGate = GenerateGate()
            let newerGate = GenerateGate()
            let lookups = Mutex(0)
            let locale = Locale(identifier: "en-US")
            let harness = try await setup(assetStatus: { _ in
                let lookup = lookups.withLock { value -> Int in
                    value += 1
                    return value
                }
                if lookup == 1 {
                    await olderGate.wait()
                    return .supported
                }
                await newerGate.wait()
                return .installed
            })
            let older = Task { await harness.model.refreshSpeechAssetStatus(for: locale) }
            var olderEntered = olderGate.entered.stream.makeAsyncIterator()
            _ = await olderEntered.next()
            #expect(harness.model.isRefreshingSpeechAssetStatus(for: locale))
            let newer = Task { await harness.model.refreshSpeechAssetStatus(for: locale) }
            var newerEntered = newerGate.entered.stream.makeAsyncIterator()
            _ = await newerEntered.next()
            await newerGate.open()
            await newer.value
            #expect(!harness.model.isRefreshingSpeechAssetStatus(for: locale))
            await olderGate.open()
            await older.value
            #expect(harness.model.assetStatus(for: locale) == .installed)
            #expect(!harness.model.isRefreshingSpeechAssetStatus(for: locale))
        }

        @Test func installingSpeechAssetsSupersedesAndClearsALocaleStatusCheck() async throws {
            let gate = GenerateGate()
            let locale = Locale(identifier: "en-US")
            let harness = try await setup(assetStatus: { _ in
                await gate.wait()
                return .supported
            })
            let refresh = Task { await harness.model.refreshSpeechAssetStatus(for: locale) }
            var entered = gate.entered.stream.makeAsyncIterator()
            _ = await entered.next()
            #expect(harness.model.isRefreshingSpeechAssetStatus(for: locale))

            await harness.model.installSpeechAssets(for: locale)
            #expect(!harness.model.isRefreshingSpeechAssetStatus(for: locale))
            #expect(harness.model.assetStatus(for: locale) == .installed)
            await gate.open()
            await refresh.value
            #expect(!harness.model.isRefreshingSpeechAssetStatus(for: locale))
            #expect(harness.model.assetStatus(for: locale) == .installed)
        }

        @Test func installFailureForOneLocaleDoesNotAffectAnotherLocale() async throws {
            let english = Locale(identifier: "en-US")
            let japanese = Locale(identifier: "ja-JP")
            let harness = try await setup(
                assetStatus: { $0.identifier == english.identifier ? .supported : .installed },
                installAssets: { _ in throw URLError(.cannotConnectToHost) })
            await harness.model.refreshSpeechAssetStatus(for: japanese)
            await harness.model.installSpeechAssets(for: english)
            #expect(harness.model.assetStatus(for: english) == .supported)
            #expect(harness.model.assetInstallFailed(for: english))
            #expect(harness.model.assetStatus(for: japanese) == .installed)
            #expect(!harness.model.assetInstallFailed(for: japanese))
            await harness.model.refreshSpeechAssetStatus(for: japanese)
            #expect(harness.model.assetInstallFailed(for: english))
            #expect(!harness.model.assetInstallFailed(for: japanese))
        }

        @Test func installIsIgnoredWhileGenerationOwnsTheModel() async throws {
            let gate = GenerateGate()
            let installs = Mutex(0)
            let harness = try await setup(
                speech: { _, _, _, _, _ in await gate.wait() },
                installAssets: { _ in
                    installs.withLock { $0 += 1 }; return .installed
                })
            #expect(harness.model.generate(for: harness.input.key))
            var entered = gate.entered.stream.makeAsyncIterator()
            _ = await entered.next()
            await harness.model.installSpeechAssets(for: Locale(identifier: "en-US"))
            #expect(installs.withLock { $0 } == 0)
            harness.model.cancel()
            await gate.open()
            await harness.model.waitForAttempt()
        }

        @Test func pendingPlayRefusalDuringExplicitLinkKeepsTranscriptWithoutSeeking() async throws {
            let speechCalls = Mutex(0)
            let harness = try await setup(speech: { _, _, _, _, sink in
                speechCalls.withLock { $0 += 1 }
                try await sink(.init(text: "Standalone transcript", start: 0, end: 1))
            })
            #expect(harness.model.generate(for: harness.input.key))
            await harness.model.waitForAttempt()
            harness.control.pendingPlayKey = MediaKey(
                serverConnectionID: UUID(), libraryItemId: "another-item")

            let linked = await harness.model.linkTranscriptToCurrentPlayback(for: harness.input.key)
            #expect(!linked)
            #expect(speechCalls.withLock { $0 } == 1)
            #expect(harness.control.linkCount == 1)
            #expect(harness.control.loadedAudioSet == nil)
            #expect(!harness.model.failed(for: harness.input.key))
            #expect(
                harness.model.transcript(for: harness.input.key)?.cues.map(\.segment.text) == ["Standalone transcript"])
            #expect(harness.control.calls.isEmpty)
        }

        @Test func unchangedExplicitLinkRefusalPreservesTranscriptAndPlayback() async throws {
            let harness = try await setup(speech: { _, _, _, _, sink in
                try await sink(.init(text: "Standalone transcript", start: 0, end: 1))
            })
            #expect(harness.model.generate(for: harness.input.key))
            await harness.model.waitForAttempt()
            harness.control.linkRefusesWithoutChange = true

            let linked = await harness.model.linkTranscriptToCurrentPlayback(for: harness.input.key)
            #expect(!linked)
            #expect(harness.control.linkCount == 1)
            #expect(harness.control.phase == .loaded && harness.control.loadedAudioSet == nil)
            #expect(!harness.model.isBusy && harness.control.calls.isEmpty)
            #expect(harness.control.startGeneration == 0)
            #expect(!harness.model.failed(for: harness.input.key))
            #expect(
                harness.model.transcript(for: harness.input.key)?.cues.map(\.segment.text) == ["Standalone transcript"])
        }

        @Test func explicitLinkFailureHasNoSpeechSeekOrOrdinaryFallback() async throws {
            let speechCalls = Mutex(0)
            let harness = try await setup(speech: { _, _, _, _, sink in
                speechCalls.withLock { $0 += 1 }
                try await sink(.init(text: "Standalone transcript", start: 0, end: 1))
            })
            #expect(harness.model.generate(for: harness.input.key))
            await harness.model.waitForAttempt()
            harness.control.linkFails = true

            let linked = await harness.model.linkTranscriptToCurrentPlayback(for: harness.input.key)
            #expect(!linked)
            #expect(harness.control.phase == .unloaded)
            #expect(harness.model.notice(for: harness.input.key) == nil)
            #expect(!harness.model.isBusy)
            #expect(
                harness.model.transcript(for: harness.input.key)?.cues.map(\.segment.text) == ["Standalone transcript"])
            #expect(speechCalls.withLock { $0 } == 1 && harness.control.calls.isEmpty)
        }

        @Test(arguments: [SpeechAssetStatus.unsupported, .supported, .downloading, .unknown])
        func unavailableSpeechRemainsTypedAndNeverPublishes(status: SpeechAssetStatus) async throws {
            let harness = try await setup(speech: { _, _, _, _, _ in throw SpeechFileError.unavailable(status) })
            #expect(harness.model.generate(for: harness.input.key))
            await harness.model.waitForAttempt()
            #expect(harness.model.unavailable == status && !harness.model.failed)
            #expect(!harness.model.isBusy && harness.model.transcript(for: harness.input.key) == nil)
            #expect(harness.control.calls.isEmpty)
        }

        @Test func completedTextAndSeekRejectOriginalAccountActivationRevocation() async throws {
            let harness = try await setup()
            #expect(harness.model.generate(for: harness.input.key))
            await harness.model.waitForAttempt()
            let id = try #require(harness.model.paragraphID(at: 0, for: harness.input.key))
            harness.source.accounts.endActivation(of: harness.input.key.serverConnectionID)
            #expect(harness.model.transcript(for: harness.input.key) == nil)
            #expect(harness.model.currentParagraph(for: harness.input.key) == nil)
            #expect(harness.model.paragraphIDs(for: harness.input.key).isEmpty)
            await harness.model.userRead(id, for: harness.input.key)
            #expect(harness.control.calls.isEmpty && harness.control.currentTime == 7.5)
        }

        @Test(arguments: ["file", "snapshot", "tracks", "duration", "transcript", "capacity", "metadata", "group"])
        func limitRefusalIsTypedAndNeverReturnsPartialText(kind: String) async throws {
            // This checks classification at the production error boundary, not physical limit behavior.
            let expectedReason: SessionTranscriptLimitReason
            switch kind {
            case "snapshot": expectedReason = .downloadedBookBytes
            case "tracks": expectedReason = .trackCount
            case "duration": expectedReason = .singleAudioFileDuration
            case "transcript", "group": expectedReason = .transcriptOutput
            case "capacity": expectedReason = .downloadCapacity
            case "metadata": expectedReason = .downloadMetadata
            default: expectedReason = .singleAudioFileBytes
            }
            let harness = try await setup(speech: { _, _, _, _, _ in
                switch kind {
                case "snapshot": throw AudioSnapshotError.logicalBytesLimitExceeded
                case "tracks": throw LocalItemStore.StoreError.audioCaptureTrackLimitExceeded
                case "duration": throw SpeechFileError.durationLimitExceeded
                case "transcript": throw TranscriptValidationError.limitExceeded
                case "capacity": throw AudioSnapshotError.capacityUnavailable
                case "metadata": throw LocalItemStore.StoreError.audioCaptureLimitExceeded
                case "group": throw SpeechCoarseGroupError.groupLimitExceeded
                default: throw SpeechFileError.fileSizeLimitExceeded
                }
            })
            #expect(harness.model.generate(for: harness.input.key))
            await harness.model.waitForAttempt()
            #expect(harness.model.limitationReached && !harness.model.failed)
            #expect(harness.model.limitationReason(for: harness.input.key) == expectedReason)
            #expect(!harness.model.isBusy && harness.model.transcript(for: harness.input.key) == nil)
            #expect(harness.control.calls.isEmpty)
            #expect(harness.control.loadedAudioSet == nil)
            try await harness.input.storage.retryCleanup()
            let namespace = harness.input.root.appending(path: "Data/Library/Caches/AudioSourceSets-v2")
            #expect(try FileManager.default.contentsOfDirectory(atPath: namespace.path).isEmpty)
        }

        @Test func ignoredSpeechBoundaryCannotPublishAfterAccountRevocation() async throws {
            let gate = GenerateGate()
            let harness = try await setup(speech: { _, _, _, _, sink in
                await gate.wait()
                try await sink(.init(text: "late", start: 0, end: 1))
            })
            #expect(harness.model.generate(for: harness.input.key))
            var entered = gate.entered.stream.makeAsyncIterator()
            _ = await entered.next()
            harness.source.accounts.endActivation(of: harness.input.key.serverConnectionID)
            #expect(harness.model.isBusy)
            #expect(!harness.model.generate(for: harness.input.key))
            await gate.open()
            await harness.model.waitForAttempt()
            #expect(!harness.model.isBusy && !harness.model.failed)
            #expect(harness.model.transcript(for: harness.input.key) == nil && harness.control.calls.isEmpty)
        }
    }
#endif
