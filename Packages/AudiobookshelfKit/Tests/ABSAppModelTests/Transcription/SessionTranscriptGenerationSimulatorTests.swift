#if os(iOS) && targetEnvironment(simulator)
    import ABSCore
    import ABSData
    import ABSPlayback
    import Foundation
    import Testing

    @testable import ABSAppModel
    @testable import ABSDownloads

    /// Eligibility negatives only: no storage installation, audio, Speech or asset operations.
    @MainActor @Suite struct SessionTranscriptGenerationSimulatorTests {
        private struct Engine: DownloadEngineControlling {
            var updates: AsyncStream<DownloadUpdate> { AsyncStream { $0.finish() } }
            var progress: AsyncStream<DownloadProgress> { AsyncStream { $0.finish() } }
            func start(partIDs: [UUID]) async { Issue.record("Unexpected download start") }
            func stop(partIDs: [UUID], keepingResumeData: Bool) async {}
            func attachSurvivingTransfers() async -> Bool { false }
            func pause(recordID: UUID) async throws -> Bool { false }
            func resume(recordID: UUID) async throws -> Bool { false }
            func resume(recordID: UUID, unlessQuiescedSince generation: Int) async throws -> Bool { false }
            func quiesceGeneration() async -> Int { 0 }
            func hasQuiesced(connectionID: UUID, since generation: Int) async -> Bool { false }
        }
        private struct Capacity: StorageCapacityProviding {
            func availableCapacity() async throws -> Int64 {
                Issue.record("Unsupported simulator must not attempt capture")
                return .max
            }
        }

        @Test func productionAndInjectedSpeechStayUnavailableAndCannotGenerate() async throws {
            let container = try DataStack(location: .inMemory).container
            let accounts = AccountManager(
                store: ServerConnectionStore(modelContainer: container), keychain: InMemoryKeychain())
            let lifecycle = SessionLifecycle(source: FakeAccountSource(log: CallLog()))
            let root = FileManager.default.temporaryDirectory.appending(path: "simulator-generate-" + UUID().uuidString)
            try #require(!FileManager.default.fileExists(atPath: root.path))
            let store = DownloadStore(modelContainer: container)
            let downloads = DownloadManager(
                store: store, localItems: LocalItemStore(sharingWith: store), engine: Engine(),
                locations: DownloadLocations(root: root), capacity: Capacity())
            let production = SessionTranscriptGeneration(accounts: accounts, lifecycle: lifecycle, downloads: downloads)
            let injected = SessionTranscriptGeneration(
                accounts: accounts, lifecycle: lifecycle, downloads: downloads,
                testingSpeech: { _, _, _, _, _ in Issue.record("Unsupported simulator must not invoke Speech") })
            let current = CurrentPlayback()
            let control = FakePlaybackControl()
            control.load(FakePlaybackControl.bookSession(), at: 0, playing: false)
            control.mediaKey = FakePlaybackControl.key()
            current.bind(control)
            for generation in [production, injected] {
                #expect(!generation.isSupported)
                let model = SessionTranscriptModel(playback: current, production: generation)
                await model.sessionDidStart(
                    SessionContext(
                        identity: SessionIdentity(connectionID: FakePlaybackControl.serverID, userID: "reader"),
                        client: nil, isOffline: true, sessionID: 1))
                #expect(!model.isAvailable)
                #expect(!model.generate(for: FakePlaybackControl.key()))
                #expect(!model.isBusy)
            }
            #expect(downloads.audioSets.storage == nil)
            #expect(control.calls.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: root.path))
        }
    }
#endif
