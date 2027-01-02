#if os(macOS)
    import ABSCore
    import Darwin
    import Foundation
    import SwiftData
    import Synchronization
    import Testing

    @testable import ABSData

    /// Exactly one new opt-in declaration; a normal package run reports it skipped, not passed.
    @Suite struct LocalAudioCaptureResourceTests {
        @Test(.enabled(if: ProcessInfo.processInfo.environment["ABS_AUDIO_CAPTURE_QUALIFICATION"] == "1"))
        func measure() async throws {
            let input = try CaptureResourceInput()
            let receiptURL = input.directory.appending(path: "\(input.phase).json")
            guard !FileManager.default.fileExists(atPath: receiptURL.path) else { throw ResourceError.existingReceipt }
            let storeURL = input.directory.appending(path: "Generated.store")
            let manifestURL = input.directory.appending(path: "seed-manifest.json")
            if input.phase == "seed" {
                guard try FileManager.default.contentsOfDirectory(atPath: input.directory.path) == [".owner"] else {
                    throw ResourceError.nonemptySeed
                }
                let fixture = try GeneratedAudioCaptureFixture(
                    encodedBytes: input.bytes, tracks: input.tracks, chapters: input.chapters)
                let stack = try DataStack(location: .url(storeURL))
                _ = try await fixture.seed(stack: stack, connectionID: input.storeID)
                let manifest = CaptureSeedManifest(
                    bytes: input.bytes, tracks: input.tracks, chapters: input.chapters,
                    descriptionBytes: fixture.media.metadata.description?.utf8.count ?? 0,
                    storeID: input.storeID, sourcePin: input.sourcePin)
                try JSONEncoder().encode(manifest).write(to: manifestURL, options: .withoutOverwriting)
                try input.writeReceipt(
                    CaptureResourceReceipt(input: input, outcome: "seeded", performCalls: 0), to: receiptURL)
                return
            }
            for file in [
                manifestURL, storeURL, input.directory.appending(path: "Generated.store-wal"),
                input.directory.appending(path: "Generated.store-shm"),
            ] {
                guard file.resolvingSymlinksInPath().path == file.path else { throw ResourceError.unsafeRoot }
            }
            let manifest = try JSONDecoder().decode(CaptureSeedManifest.self, from: Data(contentsOf: manifestURL))
            guard manifest.bytes == input.bytes, manifest.tracks == input.tracks, manifest.chapters == input.chapters,
                manifest.storeID == input.storeID, manifest.sourcePin == input.sourcePin,
                FileManager.default.fileExists(atPath: storeURL.path)
            else { throw ResourceError.manifestMismatch }

            // Before opening the container: both phases include container/context/actor setup and
            // the first real read. Neither measurement phase constructs or re-encodes the fixture.
            let before = try CaptureProcessPeakRSS.read()
            let clock = ContinuousClock()
            let start = clock.now
            let stack = try DataStack(location: .url(storeURL), allowsSave: false)
            let downloads = DownloadStore(modelContainer: stack.container)
            let items = LocalItemStore(sharingWith: downloads)
            let key = MediaKey(
                serverConnectionID: input.storeID,
                libraryItemId: GeneratedAudioCaptureFixture.libraryItemID)
            let probe = Mutex(0)
            let outcome: String
            if input.phase == "ordinary" {
                let item = try #require(
                    try await items.item(
                        serverConnectionID: key.serverConnectionID,
                        libraryItemId: key.libraryItemId))
                guard item.media.audioTracks.count == input.tracks, item.media.chapters.count == input.chapters,
                    item.media.metadata.description?.utf8.count == manifest.descriptionBytes,
                    item.files.count == input.tracks
                else { throw ResourceError.materializedInputMismatch }
                outcome = "read"
                // Keep the ordinary DTO alive until its contents have actually been observed.
                withExtendedLifetime(item) {}
            } else {
                do {
                    try await items.captureLocalAudio(
                        key: key, serverAddress: GeneratedAudioCaptureFixture.address,
                        serverUserID: GeneratedAudioCaptureFixture.userID
                    ) { _ in
                        probe.withLock { $0 += 1 }
                    }
                    outcome = "accepted"
                } catch LocalItemStore.StoreError.audioCaptureLimitExceeded {
                    outcome = "limitExceeded"
                } catch LocalItemStore.StoreError.audioCaptureTrackLimitExceeded {
                    outcome = "limitExceeded"
                }
            }
            let elapsed = start.duration(to: clock.now)
            let after = try CaptureProcessPeakRSS.read()
            let calls = probe.withLock { $0 }
            if input.phase == "capture" {
                guard calls == (outcome == "accepted" ? 1 : 0) else { throw ResourceError.performCountMismatch }
                // The exact 1 MiB boundary is observational, not assumed to pass either guard.
                if input.bytes > LocalItemStore.maximumAudioCaptureMetadataBytes || input.tracks > 128 {
                    guard outcome == "limitExceeded", calls == 0 else { throw ResourceError.expectedLimitRejection }
                } else if input.bytes < LocalItemStore.maximumAudioCaptureMetadataBytes {
                    guard outcome == "accepted" else { throw ResourceError.unexpectedRejection }
                }
            }
            var receipt = CaptureResourceReceipt(input: input, outcome: outcome, performCalls: calls)
            receipt.elapsedSeconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
            receipt.baselinePeakRSSBytes = before.peakBytes
            receipt.finalPeakRSSBytes = after.peakBytes
            receipt.peakRSSIncreaseBytes = after.peakBytes - before.peakBytes
            try input.writeReceipt(receipt, to: receiptURL)
        }
    }

    private struct CaptureSeedManifest: Codable {
        let bytes: Int
        let tracks: Int
        let chapters: Int
        let descriptionBytes: Int
        let storeID: UUID
        let sourcePin: String
    }

    private struct CaptureResourceReceipt: Codable {
        let phase: String
        let buildConfiguration: String
        let pid: Int32
        let requestedEncodedJSONBytes: Int
        let generatorEncodedJSONBytes: Int
        let tracks: Int
        let chapters: Int
        let storeID: UUID
        let sourcePin: String
        let outcome: String
        let performCalls: Int
        var elapsedSeconds: Double?
        var baselinePeakRSSBytes: Int64?
        var finalPeakRSSBytes: Int64?
        var peakRSSIncreaseBytes: Int64?

        init(input: CaptureResourceInput, outcome: String, performCalls: Int) {
            phase = input.phase
            #if DEBUG
                buildConfiguration = "debug"
            #else
                buildConfiguration = "non-debug"
            #endif
            pid = getpid()
            requestedEncodedJSONBytes = input.bytes
            // The seed generator verifies this exact count; measurement phases match its manifest.
            generatorEncodedJSONBytes = input.bytes
            tracks = input.tracks
            chapters = input.chapters
            storeID = input.storeID
            sourcePin = input.sourcePin
            self.outcome = outcome
            self.performCalls = performCalls
        }
    }

    private struct CaptureResourceInput {
        let phase: String
        let bytes: Int
        let tracks: Int
        let chapters: Int
        let storeID: UUID
        let sourcePin: String
        let directory: URL

        init() throws {
            let env = ProcessInfo.processInfo.environment
            guard let phase = env["ABS_AUDIO_CAPTURE_PHASE"], ["seed", "ordinary", "capture"].contains(phase),
                let bytes = env["ABS_AUDIO_CAPTURE_BYTES"].flatMap(Int.init), (1...67_108_864).contains(bytes),
                let tracks = env["ABS_AUDIO_CAPTURE_TRACKS"].flatMap(Int.init), (1...129).contains(tracks),
                let chapters = env["ABS_AUDIO_CAPTURE_CHAPTERS"].flatMap(Int.init), (0...100_000).contains(chapters),
                let storeID = env["ABS_AUDIO_CAPTURE_STORE_ID"].flatMap(UUID.init(uuidString:)),
                let sourcePin = env["ABS_AUDIO_CAPTURE_SOURCE_PIN"], !sourcePin.isEmpty, sourcePin.utf8.count <= 256,
                let rootPath = env["ABS_AUDIO_CAPTURE_ROOT"],
                let runID = env["ABS_AUDIO_CAPTURE_RUN_ID"].flatMap(UUID.init(uuidString:))
            else { throw ResourceError.invalidEnvironment }
            var repository = URL(fileURLWithPath: #filePath)
            for _ in 0..<5 { repository.deleteLastPathComponent() }
            repository = repository.resolvingSymlinksInPath()
            let expected = repository.appending(path: ".build/audio-capture-metadata/run-\(runID.uuidString)")
            let root = URL(fileURLWithPath: rootPath).standardizedFileURL
            guard root.path == expected.path, root.resolvingSymlinksInPath().path == expected.path,
                try String(contentsOf: root.appending(path: ".owner"), encoding: .utf8) == runID.uuidString
            else { throw ResourceError.unsafeRoot }
            let directory = root.appending(path: "bytes-\(bytes)-tracks-\(tracks)-chapters-\(chapters)")
            guard directory.resolvingSymlinksInPath().path == directory.path,
                try String(contentsOf: directory.appending(path: ".owner"), encoding: .utf8) == storeID.uuidString
            else { throw ResourceError.unsafeRoot }
            self.phase = phase
            self.bytes = bytes
            self.tracks = tracks
            self.chapters = chapters
            self.storeID = storeID
            self.sourcePin = sourcePin
            self.directory = directory
        }

        func writeReceipt(_ receipt: CaptureResourceReceipt, to url: URL) throws {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(receipt).write(to: url, options: .withoutOverwriting)
            print("AUDIO_CAPTURE_RESOURCE_RECEIPT phase=\(phase) pid=\(receipt.pid) path=\(url.path)")
        }
    }

    private struct CaptureProcessPeakRSS {
        let peakBytes: Int64

        static func read() throws -> Self {
            var usage = rusage()
            guard getrusage(RUSAGE_SELF, &usage) == 0 else { throw ResourceError.memorySampleFailed }
            // Darwin ru_maxrss is bytes, not Linux's KiB. It is process-lifetime high water.
            return Self(peakBytes: Int64(usage.ru_maxrss))
        }
    }

    private enum ResourceError: Error {
        case invalidEnvironment, unsafeRoot, nonemptySeed, existingReceipt, manifestMismatch
        case materializedInputMismatch, memorySampleFailed, performCountMismatch
        case expectedLimitRejection, unexpectedRejection
    }
#endif
