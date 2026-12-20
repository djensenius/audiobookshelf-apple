import ABSCore
import ABSData
import Darwin
import Foundation
import Testing

@testable import ABSDownloads
@testable import Audiobookshelf

#if os(macOS)
    @MainActor
    @Suite(.serialized, .timeLimit(.minutes(1)))
    struct AudioSourceRootCompositionTests {
        /// Source-origin/stack qualification only, not snapshot storage or ownership qualification.
        /// Failure to qualify the signed host fails; only the fresh marked child is mutated.
        /// Personal Downloads/store are never opened.
        @Test func exactSourceOriginChildQualifiesIsolatedStackAndProductionProbeRefusesChild() async throws {
            let origin = try AudioSourceRoot.testOrigin()
            let child = try origin.makeTestChild()
            defer {
                do { try child.removeTestChild() } catch {
                    Issue.record(error, "Test child cleanup refused or failed")
                }
            }
            let root = child.url
            let suite = "AudioSourceRootCompositionTests." + UUID().uuidString
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            #expect(FileManager.default.fileExists(atPath: root.appending(path: ".audio-source-test-root").path))
            let locations = DownloadLocations(root: root)
            try child.validate(locations: locations)
            let parentFD = try AudioSnapshotNamespace.openDirectory(root)
            defer { close(parentFD) }
            let sourceFD = try AudioSnapshotNamespace.openDirectory(locations.downloadsRoot)
            defer { close(sourceFD) }
            try child.validateNamespaceDescriptors(parentFD: parentFD, sourceFD: sourceFD)
            #expect(throws: AudioSnapshotError.unsafeNamespace) {
                try child.validateNamespaceDescriptors(parentFD: sourceFD, sourceFD: sourceFD)
            }
            #expect(throws: AudioSnapshotError.unsafeNamespace) {
                try child.validateNamespaceDescriptors(parentFD: parentFD, sourceFD: parentFD)
            }
            let environment = AppEnvironment(
                settings: AppSettings(defaults: defaults), storeLocation: .inMemory,
                keychain: ConnectTestKeychain(), downloadsRoot: root,
                makeDownloadSession: { URLSession(configuration: .ephemeral, delegate: $0, delegateQueue: nil) },
                makeForegroundDownloadSession: nil, realtime: false)
            let stack = try #require(environment.downloads)
            await stack.lifecycle.launch().value
            let manager = stack.manager
            let localItems = stack.localItems
            let gate = manager.sourceGate
            // Even a legitimate marked child cannot be smuggled through the production factory.
            #expect(throws: AudioSnapshotError.unsafeNamespace) { try stack.qualifyAudioSourceRoot() }
            #expect(environment.downloads?.manager === manager)
            #expect(environment.downloads?.localItems === localItems)
            #expect(environment.downloads?.manager.sourceGate === gate)
            #expect(manager.audioSets.storage == nil)
            #expect(try await localItems.allItems().isEmpty)
            #expect(!FileManager.default.fileExists(atPath: root.appending(path: "AudioSourceSets").path))
            try child.validate(locations: locations)
            #expect(throws: AudioSnapshotError.unsafeNamespace) { try child.makeTestChild() }
            // Refuse cleanup with a missing original marker; restore only this generated fixture.
            let marker = root.appending(path: ".audio-source-test-root")
            let preservedMarker = root.appending(path: ".preserved-test-marker")
            try FileManager.default.moveItem(at: marker, to: preservedMarker)
            #expect(throws: AudioSnapshotError.unsafeNamespace) { try child.removeTestChild() }
            #expect(FileManager.default.fileExists(atPath: preservedMarker.path))
            try FileManager.default.moveItem(at: preservedMarker, to: marker)
            let renamed = root.deletingLastPathComponent().appending(path: root.lastPathComponent + ".renamed")
            try FileManager.default.moveItem(at: root, to: renamed)
            #expect(throws: AudioSnapshotError.system("open directory", ENOENT)) { try child.removeTestChild() }
            #expect(FileManager.default.fileExists(atPath: renamed.appending(path: ".audio-source-test-root").path))
            try FileManager.default.moveItem(at: renamed, to: root)
        }
    }
#endif
