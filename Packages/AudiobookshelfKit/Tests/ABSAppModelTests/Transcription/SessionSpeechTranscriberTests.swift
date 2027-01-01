import ABSCore
import ABSData
import ABSPlayback
import AVFoundation
import Darwin
import Foundation
import Synchronization
import Testing

@testable import ABSAppModel
@testable import ABSDownloads

@Suite(.timeLimit(.minutes(1))) struct SessionSpeechTranscriberTests {
    typealias Gate = SpeechFileTranscriberTests.Gate
    enum Failure: Error, Equatable { case admission, start, finish, output }
    final class Order: Sendable {
        let values = Mutex<[Int]>([])
    }

    /// Controls only Apple's session boundary. All coarse grouping, child cancellation,
    /// finalization and joining are exercised through the actual SpeechSessionRunner.
    actor Session: SpeechFileSession {
        let entered = Gate()
        let release = Gate()
        let cancelEntered = Gate()
        let cancelRelease = Gate()
        let finishEntered = Gate()
        let finishRelease = Gate()
        let runs: [TimedTranscriptRun]
        let holdOutput: Bool
        let holdFinish: Bool
        let holdCancel: Bool
        let failure: Failure?
        private(set) var outputExited = false
        private(set) var finishExited = false
        private(set) var cancelExited = false

        init(
            runs: [TimedTranscriptRun] = [.init(text: "ok", start: 0, end: 1)],
            holdOutput: Bool = false, holdFinish: Bool = false, holdCancel: Bool = false,
            failure: Failure? = nil
        ) {
            self.runs = runs
            self.holdOutput = holdOutput
            self.holdFinish = holdFinish
            self.holdCancel = holdCancel
            self.failure = failure
        }

        func start() async throws {
            if failure == .start { throw Failure.start }
        }

        func finish() async throws {
            await finishEntered.open()
            if holdFinish { await finishRelease.wait() }
            finishExited = true
            if failure == .finish { throw Failure.finish }
        }

        func cancel() async {
            await cancelEntered.open()
            if holdCancel { await cancelRelease.wait() }
            await release.open()
            await finishRelease.open()
            cancelExited = true
        }

        func collect(limits: TranscriptValidationLimits) async throws -> [TimedTranscriptRun] {
            throw Failure.output  // This adapter must use the streaming runner, never collect.
        }

        func stream(
            limits: TranscriptValidationLimits, maxRunBytes: Int,
            sink: @escaping @Sendable (TimedTranscriptRun) async throws -> Void
        ) async throws {
            await entered.open()
            if holdOutput { await release.wait() }
            defer { outputExited = true }
            var events: [TranscriptEvent] = [.result(isFinal: true)]
            events += runs.map { .run(text: $0.text, start: $0.start, end: $0.end) }
            events.append(.completed)
            let fake = TimedTranscriptValidatorTests.FakeEvents(events: events, failure: nil)
            try await TimedTranscriptValidator.stream(fake, limits: limits, maxRunBytes: maxRunBytes, sink: sink)
            if failure == .output { throw Failure.output }
        }
    }

    let limits = SpeechFileLimits(
        maxFileBytes: 1_000_000, maxFrames: 100_000, maxDuration: 10,
        maxResults: 100, maxEvents: 100, maxRuns: 100, maxTextBytes: 100_000)

    /// Generated silent media only; the fake preparation actually opens it, checks its bounds
    /// and keeps that file frame alive until the real runner returns. No Speech/model call.
    private func media() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "session-speech-" + UUID().uuidString + ".caf")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000))
        buffer.frameLength = 16_000
        let channels = try #require(buffer.floatChannelData)
        let samples = channels[0]
        samples.update(repeating: 0, count: 16_000)
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
        return url
    }

    private func tracks(_ url: URL) -> [SessionSpeechTranscriber.Track] {
        [10.0, 0, 30].enumerated().map {
            .init(sourceIndex: $0.offset, url: url, start: $0.element, duration: 2)
        }
    }

    private func transcriber(
        sessions: [Session], order: Order = Order(),
        bounds: SessionSpeechTranscriber.Bounds = .init(),
        authority: @escaping @Sendable () throws -> Void = {},
        afterTrack: @escaping @Sendable (Int) -> Void = { _ in }
    ) -> SessionSpeechTranscriber {
        SessionSpeechTranscriber(
            locale: Locale(identifier: "en-CA"), limits: limits, bounds: bounds, checkAuthority: authority,
            testingStream: { url, _, limits, bytes, sink in
                let index = order.values.withLock { value in
                    let index = value.count
                    value.append(index)
                    return index
                }
                guard index < sessions.count else { throw Failure.output }
                let file = try AVAudioFile(forReading: url)
                let duration = try SpeechFileTranscriber.inputDuration(
                    frames: file.length, rate: file.processingFormat.sampleRate, limits: limits)
                try await SpeechSessionRunner.streamCoarse(
                    sessions[index], limits: limits.validationLimits(duration: duration),
                    maxGroupBytes: bytes, sink: sink)
                withExtendedLifetime(file) {}
                afterTrack(index)
            })
    }

    @Test func allTracksUseOriginalOrderAndFrozenOffsetsWithoutGapSnapping() async throws {
        let url = try media()
        defer { try? FileManager.default.removeItem(at: url) }
        let sessions = [Session(), Session(), Session()]
        let order = Order()
        let progress = Mutex<[SessionTranscriptProgress]>([])
        let adapter = transcriber(sessions: sessions, order: order)
        let result = try await adapter.transcribeTracks(
            tracks(url), checkInput: {}, verifyTrack: {},
            reportProgress: { update in progress.withLock { $0.append(update) } })
        #expect(order.values.withLock { $0 } == [0, 1, 2])
        let trackProgress = progress.withLock { $0.filter { $0.phase == .transcribing } }
        #expect(trackProgress.map(\.currentTrack).compactMap { $0 }.contains(1))
        #expect(trackProgress.map(\.currentTrack).compactMap { $0 }.contains(2))
        #expect(trackProgress.map(\.currentTrack).compactMap { $0 }.contains(3))
        let fractions = trackProgress.compactMap(\.fractionCompleted)
        #expect(fractions == fractions.sorted())
        #expect(fractions.last == 1)
        #expect(progress.withLock { $0.last?.phase } == .finalizing)
        #expect(result.cues.map(\.segment.sourceIndex) == [1, 0, 2])
        #expect(result.cues.map(\.start) == [0, 10, 30])
        #expect(result.cues.map(\.end) == [1, 11, 31])
        #expect(result.cue(at: 5) == nil)
        for session in sessions {
            #expect(await session.outputExited)
            #expect(await session.finishExited)
        }
    }

    @Test(arguments: [false, true])
    func admissionFailsBeforeFirstOrSecondPrepare(second: Bool) async throws {
        let url = try media()
        defer { try? FileManager.default.removeItem(at: url) }
        let allowed = Mutex(second)
        let order = Order()
        let adapter = transcriber(
            sessions: [Session(), Session()], order: order,
            authority: { if !allowed.withLock({ $0 }) { throw Failure.admission } },
            afterTrack: { _ in allowed.withLock { $0 = false } })
        await #expect(throws: Failure.admission) {
            try await adapter.transcribeTracks(tracks(url), checkInput: {}, verifyTrack: {})
        }
        #expect(order.values.withLock { $0.count } == (second ? 1 : 0))
    }

    @Test(arguments: [Failure.start, .finish, .output])
    func actualRunnerFailureDiscardsAllProvisionalText(failure: Failure) async throws {
        let url = try media()
        defer { try? FileManager.default.removeItem(at: url) }
        let session = Session(failure: failure)
        let order = Order()
        let adapter = transcriber(sessions: [session], order: order)
        await #expect(throws: failure) {
            try await adapter.transcribeTracks(tracks(url), checkInput: {}, verifyTrack: {})
        }
        #expect(order.values.withLock { $0.count } == 1)
        #expect(await session.cancelExited)
        #expect(await session.outputExited)
    }

    @Test(arguments: ["bytes", "groups", "utf16"])
    func aggregateAndPerGroupCapsAreEnforcedOnActualRunnerOutput(kind: String) async throws {
        let url = try media()
        defer { try? FileManager.default.removeItem(at: url) }
        let bounds: SessionSpeechTranscriber.Bounds
        let runs: [TimedTranscriptRun]
        switch kind {
        case "bytes":
            bounds = .init(textBytes: 1)
            runs = [.init(text: "ok", start: 0, end: 1)]
        case "groups":
            bounds = .init(groups: 1)
            runs = [.init(text: "a", start: 0, end: 0.5), .init(text: "b", start: 1, end: 1.5)]
        default:
            bounds = .init(groupUTF16: 1)
            runs = [.init(text: "😀", start: 0, end: 1)]
        }
        let adapter = transcriber(sessions: [Session(runs: runs)], bounds: bounds)
        await #expect(throws: TranscriptValidationError.limitExceeded) {
            try await adapter.transcribeTracks(tracks(url), checkInput: {}, verifyTrack: {})
        }
    }

    @Test func lateOutputIsDeniedAndActualCancellationJoinsBeforeFailureReturns() async throws {
        let url = try media()
        defer { try? FileManager.default.removeItem(at: url) }
        let runs: [TimedTranscriptRun] = [
            .init(text: "first", start: 0, end: 0.5), .init(text: "late", start: 1, end: 1.5),
        ]
        let session = Session(runs: runs, holdOutput: true, holdFinish: true, holdCancel: true)
        let current = Mutex(true)
        let returned = Mutex(false)
        let adapter = transcriber(sessions: [session])
        let task = Task {
            defer { returned.withLock { $0 = true } }
            return try await adapter.transcribeTracks(
                tracks(url), checkInput: { if !current.withLock({ $0 }) { throw Failure.admission } }, verifyTrack: {})
        }
        await session.entered.wait()
        await session.finishEntered.wait()
        current.withLock { $0 = false }
        await session.release.open()
        await session.cancelEntered.wait()
        #expect(!returned.withLock { $0 })
        #expect(!(await session.cancelExited))
        await session.cancelRelease.open()
        await #expect(throws: Failure.admission) { try await task.value }
        #expect(await session.cancelExited)
        #expect(await session.outputExited)
        #expect(await session.finishExited)
    }

    @Test func mailboxCancellationJoinsActualRunnerChildrenAndCancellationResource() async throws {
        let url = try media()
        defer { try? FileManager.default.removeItem(at: url) }
        let session = Session(holdOutput: true, holdFinish: true, holdCancel: true)
        let adapter = transcriber(sessions: [session])
        let signal = SpeechInputCancellation()
        let returned = Mutex(false)
        let task = Task {
            defer { returned.withLock { $0 = true } }
            return try await SessionSpeechTranscriber.joined(
                requests: signal.requests, request: { signal.request() }, finish: { signal.finish() }
            ) {
                try await adapter.transcribeTracks(Array(tracks(url).prefix(1)), checkInput: {}, verifyTrack: {})
            }
        }
        await session.entered.wait()
        await session.finishEntered.wait()
        await MainActor.run { signal.request() }
        await session.cancelEntered.wait()
        #expect(!returned.withLock { $0 })
        #expect(!(await session.cancelExited))
        await session.cancelRelease.open()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await session.cancelExited)
        #expect(await session.outputExited)
        #expect(await session.finishExited)
    }

    @Test func realMailboxCancelsOffMainOnceAndJoinedWaitsForRunner() async throws {
        let signal = SpeechInputCancellation()
        let (events, event) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let calls = Mutex(0)
        let entered = Gate()
        let release = Gate()
        let returned = Mutex(false)
        let runnerExited = Mutex(false)
        let task = Task {
            defer { returned.withLock { $0 = true } }
            return try await SessionSpeechTranscriber.joined(
                requests: signal.requests, request: { signal.request() }, finish: { signal.finish() }
            ) {
                defer { runnerExited.withLock { $0 = true } }
                await withTaskCancellationHandler {
                    await entered.open()
                    await release.wait()
                } onCancel: {
                    calls.withLock { $0 += 1 }
                    event.yield(Thread.isMainThread)  // Nonblocking: never occupies a cooperative thread waiting.
                }
                try Task.checkCancellation()
            }
        }
        await entered.wait()
        await MainActor.run { signal.request() }
        var iterator = events.makeAsyncIterator()
        let onMain = await iterator.next()
        #expect(onMain == false)
        await MainActor.run { signal.request() }
        #expect(calls.withLock { $0 } == 1)
        #expect(!returned.withLock { $0 })
        #expect(!runnerExited.withLock { $0 })
        await release.open()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(runnerExited.withLock { $0 })
        #expect(returned.withLock { $0 })
        event.finish()
    }

    #if os(macOS)
        /// Real capture/issuance over generated media and an in-memory account/store. Only
        /// transfer scheduling is inert; no fixture manufactures input or playback authority.
        private final class InputFixture: Sendable {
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

            init(audio: URL) async throws {
                let canonical = try #require(realpath(FileManager.default.temporaryDirectory.path, nil))
                defer { free(canonical) }
                let root = URL(filePath: String(cString: canonical), directoryHint: .isDirectory).appending(
                    path: "composed-speech-" + UUID().uuidString)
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
                let metadata = FileMetadata(
                    filename: "generated.caf", ext: ".caf", path: "/generated.caf",
                    size: try Data(contentsOf: audio).count)
                let book = LibraryItem(
                    id: "generated", libraryId: "library", mediaType: .book,
                    media: .book(
                        Book(
                            id: "book", libraryItemId: "generated", metadata: BookMetadata(title: "Generated"),
                            audioFiles: [
                                AudioFile(
                                    index: 1, ino: "one", metadata: metadata, duration: 2, mimeType: "audio/x-caf")
                            ],
                            tracks: [
                                AudioTrack(
                                    index: 1, startOffset: 7, duration: 2,
                                    contentUrl: "/generated.caf", mimeType: "audio/x-caf", metadata: metadata)
                            ])))
                let container = try DataStack(location: .inMemory).container
                let connections = ServerConnectionStore(modelContainer: container)
                let connection = try await connections.upsertLogin(
                    address: #require(ServerAddress("https://abs.example.com")), userId: "usr_1", username: "reader",
                    authMethod: .local, serverVersion: "2.26.0")
                let downloads = DownloadStore(modelContainer: container)
                let items = LocalItemStore(sharingWith: downloads)
                var record = try DownloadPlanner(locations: locations).plan(
                    item: book, episodeID: nil, connectionID: connection.id, existingCoverPath: nil)
                for index in record.parts.indices {
                    record.parts[index].state = .completed
                    record.parts[index].bytesWritten = record.parts[index].expectedBytes
                }
                let item = try await items.upsertFromDownload(record)
                let file = try #require(item.files.first(where: { $0.kind == .audio }))
                let destination = try locations.fileURL(forRelativePath: file.relativePath)
                try FileManager.default.createDirectory(
                    at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: audio, to: destination)
                let manager = DownloadManager(
                    store: downloads, localItems: items, engine: Engine(), locations: locations, capacity: Capacity())
                let storage = try AudioSnapshotStorage(
                    locations: locations, fixture: .structuralFixture(dataDirectory: data), capacity: Capacity())
                manager.audioSets.install(storage)
                self.manager = manager
                self.storage = storage
                key = MediaKey(serverConnectionID: connection.id, libraryItemId: book.id, episodeId: nil)
                self.root = root
                installed = true
            }

            func issue() async throws -> TranscriptionInputOwner {
                try await manager.issueTranscriptionInput(
                    key: key, serverAddress: "https://abs.example.com", serverUserID: "usr_1")
            }

            deinit { try? FileManager.default.removeItem(at: root) }
        }

        @Test func composedOwnerTranscribesAndItsRealUsageACKAllowsCleanup() async throws {
            let audio = try media()
            defer { try? FileManager.default.removeItem(at: audio) }
            let fixture = try await InputFixture(audio: audio)
            var input: TranscriptionInputOwner? = try await fixture.issue()
            let urls = try #require(input).binding.entries.map(\.url)
            let session = Session()
            let checks = Mutex(0)
            let order = Order()
            let adapter = transcriber(
                sessions: [session], order: order, authority: { checks.withLock { $0 += 1 } })
            let transcript = try await adapter.transcribe(#require(input))
            #expect(transcript.cues.map(\.segment.text) == ["ok"])
            #expect(transcript.cues.map(\.segment.sourceIndex) == [0])
            #expect(transcript.cues.map(\.start) == [7] && transcript.cues.map(\.end) == [8])
            #expect(order.values.withLock { $0 } == [0] && checks.withLock { $0 } > 0)
            #expect(await session.outputExited)
            #expect(await session.finishExited)
            #expect(urls.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
            await #expect(throws: AudioSnapshotError.busy) { try await adapter.transcribe(#require(input)) }
            let closure = fixture.manager.sourceGate.beginClosing(fixture.key)
            defer { closure.finish() }
            let revoked = try #require(fixture.manager.audioSets.closeAdmissions(for: closure))
            revoked.authorizeUnlink(after: await fixture.manager.sourceGate.stopPlayback(for: closure))
            try await fixture.storage.retryCleanup()
            #expect(urls.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
            input = nil
            closure.finish()
            try await fixture.storage.retryCleanup()
            let next = try await fixture.issue()
            await next.abandonBeforeStart()
        }

        @Test(.serialized, arguments: [false, true])
        func composedOwnerCancellationHoldsClonesUntilListenerAndRunnerJoin(revocation: Bool) async throws {
            let audio = try media()
            defer { try? FileManager.default.removeItem(at: audio) }
            let fixture = try await InputFixture(audio: audio)
            var input: TranscriptionInputOwner? = try await fixture.issue()
            let urls = try #require(input).binding.entries.map(\.url)
            let session = Session(
                runs: [.init(text: "first", start: 0, end: 0.5), .init(text: "late", start: 1, end: 1.5)],
                holdFinish: true, holdCancel: true)
            let provisional = Gate()
            let provisionalText = Mutex<[String]>([])
            let (events, entered) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let releaseHandler = DispatchSemaphore(value: 0)
            defer { releaseHandler.signal(); entered.finish() }
            let handlerExited = Mutex(false)
            let frameExited = Mutex(false)
            let returned = Mutex(false)
            let exposedText = Mutex(false)
            let checks = Mutex(0)
            let adapter = SessionSpeechTranscriber(
                locale: Locale(identifier: "en-CA"), limits: limits,
                checkAuthority: { checks.withLock { $0 += 1 } },
                testingStream: { url, _, limits, bytes, sink in
                    let file = try AVAudioFile(forReading: url)
                    defer { withExtendedLifetime(file) {}; frameExited.withLock { $0 = true } }
                    let duration = try SpeechFileTranscriber.inputDuration(
                        frames: file.length, rate: file.processingFormat.sampleRate, limits: limits)
                    try await withTaskCancellationHandler {
                        try await SpeechSessionRunner.streamCoarse(
                            session, limits: limits.validationLimits(duration: duration), maxGroupBytes: bytes
                        ) { run in
                            try await sink(run)
                            provisionalText.withLock { $0.append(run.text) }
                            await provisional.open()
                            await session.release.wait()
                        }
                    } onCancel: {
                        entered.yield(Thread.isMainThread)
                        releaseHandler.wait()
                        handlerExited.withLock { $0 = true }
                        entered.yield(Thread.isMainThread)
                    }
                })
            var task: Task<Void, any Error>? = Task { [owner = try #require(input)] in
                defer { returned.withLock { $0 = true } }
                _ = try await adapter.transcribe(owner)
                exposedText.withLock { $0 = true }
            }
            await session.entered.wait()
            await session.finishEntered.wait()
            await provisional.wait()
            #expect(provisionalText.withLock { $0 } == ["first"])
            // Observe outer cancellation BEFORE closing admissions, so the closure cannot mask
            // a broken caller-cancellation route. The other case starts with real revocation.
            var iterator = events.makeAsyncIterator()
            if !revocation {
                task?.cancel()
                #expect(await iterator.next() == false)
            }
            let closure = fixture.manager.sourceGate.beginClosing(fixture.key)
            defer { closure.finish() }
            let revoked = fixture.manager.audioSets.closeAdmissions(for: closure)
            #expect(revoked != nil)
            revoked?.authorizeUnlink(after: await fixture.manager.sourceGate.stopPlayback(for: closure))
            if revocation { #expect(await iterator.next() == false) }
            #expect(!handlerExited.withLock { $0 } && !returned.withLock { $0 })
            await #expect(throws: Never.self) { try await fixture.storage.retryCleanup() }
            #expect(urls.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
            await #expect(throws: AudioSnapshotError.busy) { try await fixture.issue() }
            // Unblock synchronous cancellation BEFORE any continuation resume: the reverse
            // ordering can deadlock Swift's task-status lock against the blocked handler.
            releaseHandler.signal()
            #expect(await iterator.next() == false)  // Handler exit observed, not a scheduling assumption.
            await session.cancelEntered.wait()
            #expect(handlerExited.withLock { $0 } && !frameExited.withLock { $0 })
            #expect(!returned.withLock { $0 } && !exposedText.withLock { $0 })
            await #expect(throws: Never.self) { try await fixture.storage.retryCleanup() }
            #expect(urls.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
            await #expect(throws: AudioSnapshotError.busy) { try await fixture.issue() }
            await session.cancelRelease.open()
            await #expect(throws: CancellationError.self) { try await task?.value }
            #expect(await session.cancelExited)
            #expect(await session.outputExited)
            #expect(await session.finishExited)
            #expect(provisionalText.withLock { $0 } == ["first"])
            #expect(frameExited.withLock { $0 } && returned.withLock { $0 })
            #expect(!exposedText.withLock { $0 } && checks.withLock { $0 } > 0)
            #expect(urls.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
            // Running usage's real ACK allows unlink with the owner retained, not slot reuse.
            await #expect(throws: AudioSnapshotError.busy) { try await fixture.issue() }
            task = nil
            input = nil
            closure.finish()
            try await fixture.storage.retryCleanup()
            let next = try await fixture.issue()
            await next.abandonBeforeStart()
        }
    #endif

    @Test func finalAuthorityFailureAndInvalidLimitsNeverYieldATranscript() async throws {
        let url = try media()
        defer { try? FileManager.default.removeItem(at: url) }
        let allowed = Mutex(true)
        let adapter = transcriber(
            sessions: [Session()], authority: { if !allowed.withLock({ $0 }) { throw Failure.admission } },
            afterTrack: { _ in allowed.withLock { $0 = false } })
        await #expect(throws: Failure.admission) {
            try await adapter.transcribeTracks(Array(tracks(url).prefix(1)), checkInput: {}, verifyTrack: {})
        }
        let invalid = transcriber(sessions: [], bounds: .init(groups: 0))
        await #expect(throws: SpeechFileError.invalidLimits) {
            try await invalid.transcribeTracks(tracks(url), checkInput: {}, verifyTrack: {})
        }
    }
}
