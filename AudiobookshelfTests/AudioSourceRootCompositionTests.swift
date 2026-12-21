import ABSCore
import ABSData
import ABSPlayback
import Darwin
import Foundation
import Synchronization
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

#if os(macOS)
    extension AudioSourceRootCompositionTests {
        enum CacheFixtureState: CaseIterable, Sendable { case intact, namespaceRemoved, renamed, replaced }

        /// Primitive contention only: test glue is not evidence of future storage-constructor ordering.
        @Test(arguments: CacheFixtureState.allCases)
        func exactCacheOriginPairedFixtureKeepsDurableOwnerBusyAcrossCacheChildLoss(
            state: CacheFixtureState
        ) throws {
            let origin = try AudioSourceRoot.testOrigin()
            let cacheOrigin = try origin.qualifySnapshotCacheOrigin()
            let supportReceipts = try origin.withSnapshotOriginDescriptor {
                try [
                    FixturePin.receipt($0, "AudioSourceSetOwnership-v2"), FixturePin.receipt($0, "AudioSourceSets"),
                    FixturePin.receipt($0, "ownership"),
                ]
            }
            let cacheReceipt = try cacheOrigin.withSnapshotOriginDescriptor {
                try FixturePin.receipt($0, "AudioSourceSets-v2")
            }
            defer {
                do {
                    let after = try origin.withSnapshotOriginDescriptor {
                        try [
                            FixturePin.receipt($0, "AudioSourceSetOwnership-v2"),
                            FixturePin.receipt($0, "AudioSourceSets"),
                            FixturePin.receipt($0, "ownership"),
                        ]
                    }
                    #expect(after == supportReceipts)
                    #expect(
                        try cacheOrigin.withSnapshotOriginDescriptor {
                            try FixturePin.receipt($0, "AudioSourceSets-v2")
                        } == cacheReceipt)
                } catch { Issue.record(error, "Fixed-name receipt check failed") }
            }
            #expect(throws: AudioSnapshotError.unsafeNamespace) {
                try AudioSnapshotOwnership.testFixture(root: origin)
            }
            #expect(
                try origin.withSnapshotOriginDescriptor {
                    try FixturePin.receipt($0, "ownership")
                } == supportReceipts[2])
            let source = try origin.makeTestChild()
            var sourcePins: [String: FixturePin] = [:]
            weak var firstReleased: AudioSnapshotOwnership?
            weak var retainedReleased: AudioSnapshotOwnership?
            weak var reacquiredReleased: AudioSnapshotOwnership?
            var allOwnersReleased = true  // No acquisition has been attempted yet.
            defer {
                do {
                    // Hard refusal, not merely an expectation or an assumption about defer order.
                    guard allOwnersReleased, firstReleased == nil, retainedReleased == nil,
                        reacquiredReleased == nil
                    else { throw AudioSnapshotError.busy }
                    try source.withSnapshotSupportDescriptor { fd in
                        var expected = sourcePins
                        expected["root"] = nil
                        expected[".owner"] = nil
                        expected["marker"] = nil
                        expected[".audio-source-test-root"] = sourcePins["marker"]
                        try #require(FixturePin.listing(fd) == expected)
                        if let anchor = sourcePins["ownership"] {
                            try anchor.withDirectory(parent: fd, name: "ownership") { anchorFD in
                                let owner = try #require(sourcePins[".owner"])
                                try #require(FixturePin.listing(anchorFD) == [".owner": owner])
                                try owner.remove(parent: anchorFD, name: ".owner")
                            }
                            try anchor.remove(parent: fd, name: "ownership")
                        }
                        try #require(sourcePins["Downloads"]).remove(parent: fd, name: "Downloads")
                        try #require(sourcePins["marker"]).remove(parent: fd, name: ".audio-source-test-root")
                    }
                    try origin.withSnapshotOriginDescriptor {
                        try #require(sourcePins["root"]).remove(parent: $0, name: source.url.lastPathComponent)
                    }
                } catch { Issue.record(error, "Source fixture cleanup refused; owned remnants preserved") }
            }
            try source.withSnapshotSupportDescriptor {
                sourcePins["root"] = try FixturePin.descriptor($0)
                sourcePins["Downloads"] = try FixturePin.required($0, "Downloads")
                sourcePins["marker"] = try FixturePin.required($0, ".audio-source-test-root")
            }
            let cache = try cacheOrigin.makeTestChild()
            var cachePins: [String: FixturePin] = [:]
            let cacheName = cache.url.lastPathComponent
            let savedName = cacheName + ".saved"
            var renamed = false
            var replacement: FixturePin?
            defer {
                do {
                    // Restore only this fixture's pinned nodes, never a foreign same-name node.
                    try cacheOrigin.withSnapshotOriginDescriptor { parent in
                        if renamed {
                            let original = try #require(cachePins["root"])
                            try original.requireNamed(parent: parent, name: savedName)
                            if let replacement { try replacement.remove(parent: parent, name: cacheName) }
                            try #require(try FixturePin.receipt(parent, cacheName) == nil)
                            try #require(renameat(parent, savedName, parent, cacheName) == 0)
                        }
                    }
                    try cache.withSnapshotDescriptor { fd in
                        var expected = cachePins
                        expected["root"] = nil
                        expected["marker"] = nil
                        expected[".audio-snapshot-cache-test-root"] = cachePins["marker"]
                        try #require(FixturePin.listing(fd) == expected)
                        if let snapshots = cachePins["snapshots"] {
                            try snapshots.remove(parent: fd, name: "snapshots")
                        }
                        try #require(cachePins["marker"]).remove(parent: fd, name: ".audio-snapshot-cache-test-root")
                    }
                    try cacheOrigin.withSnapshotOriginDescriptor {
                        try #require(cachePins["root"]).remove(parent: $0, name: cacheName)
                    }
                } catch { Issue.record(error, "Cache fixture cleanup refused; owned remnants preserved") }
            }
            try cache.withSnapshotDescriptor {
                cachePins["root"] = try FixturePin.descriptor($0)
                cachePins["marker"] = try FixturePin.required($0, ".audio-snapshot-cache-test-root")
            }
            // Missing or same-name replacement markers refuse lending; restore only owned pins.
            try cache.withSnapshotDescriptor { fd in
                let marker = try #require(cachePins["marker"])
                let name = ".audio-snapshot-cache-test-root"
                try #require(renameat(fd, name, fd, ".saved-marker") == 0)
                var markerReplacement: FixturePin?
                defer {
                    do {
                        try marker.requireNamed(parent: fd, name: ".saved-marker")
                        if let markerReplacement { try markerReplacement.remove(parent: fd, name: name) }
                        try #require(try FixturePin.receipt(fd, name) == nil)
                        try #require(renameat(fd, ".saved-marker", fd, name) == 0)
                    } catch { Issue.record(error, "Cache marker restore refused") }
                }
                #expect(throws: AudioSnapshotError.unsafeNamespace) { try cache.withSnapshotDescriptor { _ in } }
                #expect(try FixturePin.required(fd, ".saved-marker") == marker)
                let replacementFD = openat(fd, name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
                try #require(replacementFD >= 0)
                defer { close(replacementFD) }
                let replacementPin = try FixturePin.descriptor(replacementFD)
                markerReplacement = replacementPin
                try #require(FixturePin.required(fd, name) == replacementPin)
                #expect(replacementPin.inode != marker.inode)
                #expect(throws: AudioSnapshotError.unsafeNamespace) { try cache.withSnapshotDescriptor { _ in } }
                #expect(try FixturePin.required(fd, name) == replacementPin)
                #expect(try FixturePin.required(fd, ".saved-marker") == marker)
            }
            #expect(sourcePins["root"]?.device == cachePins["root"]?.device)
            #expect(throws: AudioSnapshotError.unsafeNamespace) { try source.qualifySnapshotCacheOrigin() }
            #expect(throws: AudioSnapshotError.unsafeNamespace) { try cache.makeTestChild() }
            #expect(throws: AudioSnapshotError.unsafeNamespace) {
                try source.withSnapshotOriginDescriptor { _ in }
            }
            // CacheRoot's type has no origin-minting API; its necessary origin-only borrow refuses children.
            #expect(throws: AudioSnapshotError.unsafeNamespace) {
                try cache.withSnapshotOriginDescriptor { _ in }
            }
            var first: AudioSnapshotOwnership?
            var retained: AudioSnapshotOwnership?
            var reacquired: AudioSnapshotOwnership?
            defer {
                first = nil
                retained = nil
                reacquired = nil
                allOwnersReleased = firstReleased == nil && retainedReleased == nil && reacquiredReleased == nil
                #expect(allOwnersReleased)
            }
            allOwnersReleased = false
            first = try .testFixture(root: source)
            firstReleased = first
            retained = first
            retainedReleased = retained
            try source.withSnapshotSupportDescriptor { parent in
                let anchor = try FixturePin.required(parent, "ownership")
                sourcePins["ownership"] = anchor
                try anchor.withDirectory(parent: parent, name: "ownership") {
                    sourcePins[".owner"] = try FixturePin.required($0, ".owner")
                }
            }
            let ownerPin = try #require(sourcePins[".owner"])
            #expect(ownerPin.mode & 0o7777 == 0o600)
            #expect(ownerPin.links == 1)
            first = nil  // The retained strong reference alone must still exclude independent opens.
            for _ in 0..<2 {
                try assertBusyWithoutFixtureChange(source: source, cache: cache)
            }
            if state == .namespaceRemoved {
                try cache.withSnapshotDescriptor { fd in
                    try #require(mkdirat(fd, "snapshots", 0o700) == 0)
                    let snapshots = try FixturePin.required(fd, "snapshots")
                    cachePins["snapshots"] = snapshots
                    // Nonrecursive teardown preserves an unknown nonempty directory and its contents.
                    try snapshots.withDirectory(parent: fd, name: "snapshots") { namespace in
                        let unknown = openat(
                            namespace, ".generated-unknown-marker", O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC,
                            mode_t(0o600))
                        try #require(unknown >= 0)
                        close(unknown)
                        let marker = try FixturePin.required(namespace, ".generated-unknown-marker")
                        #expect(throws: AudioSnapshotError.system("remove fixture leaf", ENOTEMPTY)) {
                            try snapshots.remove(parent: fd, name: "snapshots")
                        }
                        #expect(try FixturePin.listing(namespace) == [".generated-unknown-marker": marker])
                        try marker.remove(parent: namespace, name: ".generated-unknown-marker")
                    }
                    try snapshots.remove(parent: fd, name: "snapshots")
                    cachePins["snapshots"] = nil
                }
            } else if state == .renamed || state == .replaced {
                try cacheOrigin.withSnapshotOriginDescriptor { parent in
                    try #require(cachePins["root"]).requireNamed(parent: parent, name: cacheName)
                    try #require(try FixturePin.receipt(parent, savedName) == nil)
                    try #require(renameat(parent, cacheName, parent, savedName) == 0)
                    renamed = true
                    if state == .replaced {
                        try #require(mkdirat(parent, cacheName, 0o700) == 0)
                        replacement = try FixturePin.required(parent, cacheName)
                    }
                }
                #expect(throws: AudioSnapshotError.unsafeNamespace) { try cache.validateTestChild() }
            }
            // This closure is test-target ordering glue ONLY, not a production constructor property.
            var cacheCalls = 0
            let sourceBefore = try source.withSnapshotSupportDescriptor { try FixturePin.listing($0) }
            let cacheBefore = try cacheOrigin.withSnapshotOriginDescriptor { parent in
                try #require(cachePins["root"]).withDirectory(
                    parent: parent, name: renamed ? savedName : cacheName
                ) { try FixturePin.listing($0) }
            }
            for _ in 0..<2 {
                #expect(throws: AudioSnapshotError.busy) {
                    let owner = try AudioSnapshotOwnership.testFixture(root: source)
                    defer { withExtendedLifetime(owner) {} }
                    cacheCalls += 1
                    try cache.validateTestChild()
                }
                try retained?.validate()
            }
            #expect(cacheCalls == 0)
            #expect(try source.withSnapshotSupportDescriptor { try FixturePin.listing($0) } == sourceBefore)
            try cacheOrigin.withSnapshotOriginDescriptor { parent in
                try #require(cachePins["root"]).withDirectory(
                    parent: parent, name: renamed ? savedName : cacheName
                ) { fd in
                    let currentListing = try FixturePin.listing(fd)
                    #expect(currentListing == cacheBefore)
                    let currentSnapshots = try FixturePin.receipt(fd, "snapshots")
                    #expect(currentSnapshots == nil)
                }
                if let replacement {
                    #expect(try FixturePin.required(parent, cacheName) == replacement)
                    try replacement.withDirectory(parent: parent, name: cacheName) { fd in
                        let currentListing = try FixturePin.listing(fd)
                        #expect(currentListing.isEmpty)
                    }
                } else if renamed {
                    #expect(try FixturePin.receipt(parent, cacheName) == nil)
                }
            }
            retained = nil
            #expect(firstReleased == nil)
            #expect(retainedReleased == nil)
            reacquired = try .testFixture(root: source)
            reacquiredReleased = reacquired
            try reacquired?.validate()
            try source.withSnapshotSupportDescriptor { parent in
                try #require(sourcePins["ownership"]).withDirectory(parent: parent, name: "ownership") { fd in
                    let currentOwner = try FixturePin.required(fd, ".owner")
                    #expect(currentOwner == ownerPin)
                }
            }
        }

        @MainActor private final class HostedWeakObjects {
            weak var manager: DownloadManager?
            weak var provider: AudioSourceSets?
            weak var storage: AudioSnapshotStorage?
            weak var service: LocalPlaybackSessionService?
            weak var set: OwnedAudioSnapshotSet?
            weak var binding: LocalAudioSetBinding?

            func requireProducerDrain() throws {
                try #require(manager == nil && provider == nil && storage == nil && service == nil)
            }
        }

        @Test func actualPairedStorageCaptureBindingLeaseLossAndOriginalOwnerReacquisition() async throws {
            let fixture = try AudioSnapshotHostedFixture()
            defer { fixture.cleanup() }
            try await fixture.prepare()
            let weakObjects = HostedWeakObjects()
            var stream: ResolvedStream? = try await retainedRevokedStream(fixture, weakObjects)
            let oldID = try #require(stream?.audioSet?.id)
            let owner = try fixture.events.acquired()
            try weakObjects.requireProducerDrain()
            try #require(weakObjects.binding != nil && weakObjects.set != nil)
            try fixture.busy()  // The binding alone, not a manager or service, keeps the owner busy.
            stream = nil
            try #require(weakObjects.binding == nil && weakObjects.set == nil)
            try fixture.events.drained(owner)
            try await recaptureAndReap(fixture, oldID: oldID)
            let finalOwner = try fixture.ownerRoundTrip()
            try fixture.events.drained(finalOwner, namespace: false)
            fixture.cleanupAllowed = true
        }

        private func retainedRevokedStream(_ fixture: AudioSnapshotHostedFixture, _ weakObjects: HostedWeakObjects)
            async throws -> ResolvedStream
        {
            let manager = try await fixture.dedicatedManager()
            let storage = try fixture.storage()
            let provider = manager.audioSets
            provider.install(storage)
            let set = try await fixture.capture(storage, manager)
            try fixture.checkSet(set)
            try provider.admit(set)
            let env = try #require(fixture.environment)
            let stack = try #require(env.downloads)
            let item = try #require(fixture.item)
            let progress = try #require(env.localProgress)
            let calls = Mutex(0)
            let files = stack.playbackFiles
            let service = LocalPlaybackSessionService(
                serverConnectionID: item.serverConnectionID, items: files.items, progress: progress,
                fileURL: { path in
                    calls.withLock { $0 += 1 }
                    return try files.fileURL(path)
                }, fileExists: files.fileExists, audioSets: provider)
            weakObjects.manager = manager
            weakObjects.storage = storage
            weakObjects.provider = provider
            weakObjects.service = service
            weakObjects.set = set
            let session = try await service.startSession(
                itemID: item.libraryItemId, episodeID: nil, forceTranscode: false, audioSet: .current)
            let stream = try await service.resolveStream(for: session)
            let binding = try #require(stream.audioSet)
            weakObjects.binding = binding
            try #require(binding.retains(set) && binding.id == set.id)
            try #require(stream.urls == set.entries.map(\.url))
            try #require(binding.entries.map(\.sourceIndex) == [0, 1])
            try #require(calls.withLock { $0 } == 0)
            for index in 0..<2 { try decodeGeneratedTrack(stream.urls[index], index: index) }
            provider.withdraw(set.key)
            try fixture.busy()
            try fixture.checkSet(set)
            try fixture.moveNamespace(restore: false)
            let revokedAfterLoss = binding.isRevoked
            try #require(revokedAfterLoss)
            try await terminalRefusals(fixture, manager: manager, storage: storage, service: service, binding: binding)
            try #require(calls.withLock { $0 } == 0)
            try fixture.busy()
            try fixture.moveNamespace(restore: true)
            let revokedAfterRestore = binding.isRevoked
            try #require(revokedAfterRestore)  // Restoring the SAME inode cannot clear either terminal latch.
            try await terminalRefusals(fixture, manager: manager, storage: storage, service: service, binding: binding)
            try #require(calls.withLock { $0 } == 0)
            try fixture.busy()
            try fixture.checkSet(set)
            let observed = fixture.clones.values()
            try #require(observed == [0, 1])
            // No closeSession/syncSession: their serialized tails can retain this service/provider.
            return stream
        }

        private func terminalRefusals(
            _ fixture: AudioSnapshotHostedFixture, manager: DownloadManager, storage: AudioSnapshotStorage,
            service: LocalPlaybackSessionService, binding: LocalAudioSetBinding
        ) async throws {
            let key = try fixture.key()
            do {
                _ = try await service.startSession(
                    itemID: key.libraryItemId, episodeID: nil, forceTranscode: false, audioSet: .required(binding))
                Issue.record("Revoked required binding unexpectedly started")
                throw AudioSnapshotError.unsafeNamespace
            } catch let error as LocalPlaybackError {
                try #require(error == .audioSetUnavailable(key))
            }
            do {
                _ = try await fixture.capture(storage, manager)
                Issue.record("Terminal storage unexpectedly captured")
                throw AudioSnapshotError.unsafeNamespace
            } catch let error as AudioSnapshotError {
                try #require(error == .cacheUnavailable)
            }
        }

        private func decodeGeneratedTrack(_ url: URL, index: Int) throws {
            let reader = try LocalAudioChunkReader(url: url, chunkFrames: 3)
            try #require(reader.totalFrames == 8 && reader.sampleRate == 8000 && reader.channelCount == 1)
            var samples: [Int16] = []
            for _ in 0..<3 {
                let next = try reader.next()
                let chunk = try #require(next)
                try #require(chunk.frameOffset == Int64(samples.count) && chunk.frameCount <= 3)
                samples.append(contentsOf: chunk.channels[0])
            }
            let eof = try reader.next()
            try #require(eof == nil && samples == AudioSnapshotHostedFixture.samples[index])
        }

        private func recaptureAndReap(_ fixture: AudioSnapshotHostedFixture, oldID: UUID) async throws {
            let weakObjects = HostedWeakObjects()
            let owner = try await recaptureScope(fixture, oldID: oldID, weakObjects: weakObjects)
            try weakObjects.requireProducerDrain()
            try #require(weakObjects.set == nil)
            try fixture.events.drained(owner)
        }

        private func recaptureScope(
            _ fixture: AudioSnapshotHostedFixture, oldID: UUID, weakObjects: HostedWeakObjects
        ) async throws -> UUID {
            let manager = try await fixture.dedicatedManager()
            let storage = try fixture.storage()
            let provider = manager.audioSets
            provider.install(storage)
            weakObjects.manager = manager
            weakObjects.provider = provider
            weakObjects.storage = storage
            let owner = try fixture.events.acquired()
            try fixture.namespaceEmpty(reaped: oldID)
            var set: OwnedAudioSnapshotSet? = try await fixture.capture(storage, manager)
            weakObjects.set = set
            let newID = try #require(set?.id)
            try #require(newID != oldID)
            if let set { try fixture.checkSet(set) }
            // Old clone inodes are FREE after reclaim; compare only CURRENT live sources/siblings.
            set = nil
            try #require(weakObjects.set == nil)
            try await storage.retryCleanup()
            try fixture.namespaceEmpty(reaped: newID)
            try fixture.ordinaryUnchanged()
            let observed = fixture.clones.values()
            try #require(observed == [0, 1, 0, 1])
            return owner  // Set2 was never admitted, and no second playback service exists.
        }

        private struct HostedUnknownCapacity: StorageCapacityProviding {
            enum Unavailable: Error { case generated }
            func availableCapacity() throws -> Int64 { throw Unavailable.generated }
        }

        @Test func actualPairedStorageUnknownCapacityDeclinesCaptureButOrdinaryLocalResolutionSurvives() async throws {
            let fixture = try AudioSnapshotHostedFixture()
            defer { fixture.cleanup() }
            try await fixture.prepare()
            let weakObjects = HostedWeakObjects()
            let owner = try await unknownCapacityScope(fixture, weakObjects)
            try weakObjects.requireProducerDrain()
            try fixture.events.drained(owner)
            let finalOwner = try fixture.ownerRoundTrip()
            try fixture.events.drained(finalOwner, namespace: false)
            fixture.cleanupAllowed = true
        }

        private func unknownCapacityScope(_ fixture: AudioSnapshotHostedFixture, _ weakObjects: HostedWeakObjects)
            async throws -> UUID
        {
            let manager = try await fixture.dedicatedManager()
            let storage = try fixture.storage(capacity: HostedUnknownCapacity())
            let provider = manager.audioSets
            provider.install(storage)
            weakObjects.manager = manager
            weakObjects.provider = provider
            weakObjects.storage = storage
            let owner = try fixture.events.acquired()
            do {
                _ = try await fixture.capture(storage, manager)
                Issue.record("Unknown capacity unexpectedly published a set")
                throw AudioSnapshotError.unsafeNamespace
            } catch let error as AudioSnapshotError {
                try #require(error == .capacityUnavailable)
            }
            try fixture.namespaceEmpty()
            let observed = fixture.clones.values()
            try #require(observed.isEmpty)
            let key = try fixture.key()
            guard case .none = provider.admittedSet(for: key) else {
                Issue.record("Capacity failure must not admit a set")
                throw AudioSnapshotError.unsafeNamespace
            }
            let env = try #require(fixture.environment)
            let stack = try #require(env.downloads)
            let progress = try #require(env.localProgress)
            let files = stack.playbackFiles
            let calls = Mutex(0)
            let ordinaryProvider = try #require(files.audioSets)
            guard case .none = ordinaryProvider.admittedSet(for: key) else {
                Issue.record("Production provider must remain ordinary")
                throw AudioSnapshotError.unsafeNamespace
            }
            let service = LocalPlaybackSessionService(
                serverConnectionID: key.serverConnectionID, items: files.items, progress: progress,
                fileURL: { path in
                    calls.withLock { $0 += 1 }
                    return try files.fileURL(path)
                }, fileExists: files.fileExists, audioSets: files.audioSets)
            let session = try await service.startSession(
                itemID: key.libraryItemId, episodeID: nil, forceTranscode: false, audioSet: .current)
            let stream = try await service.resolveStream(for: session)
            try #require(stream.audioSet == nil && stream.urls == fixture.sources)
            try #require(calls.withLock { $0 } > 0)
            try await service.closeSession(id: session.id, report: nil)
            let saved = try await progress.session(id: session.id)
            try #require(saved == nil)
            try fixture.ordinaryUnchanged()
            return owner
        }

        private func assertBusyWithoutFixtureChange(source: AudioSourceRoot, cache: AudioSnapshotCacheRoot) throws {
            let support = try source.withSnapshotSupportDescriptor { try FixturePin.listing($0) }
            let caches = try cache.withSnapshotDescriptor { try FixturePin.listing($0) }
            #expect(throws: AudioSnapshotError.busy) { try AudioSnapshotOwnership.testFixture(root: source) }
            #expect(try source.withSnapshotSupportDescriptor { try FixturePin.listing($0) } == support)
            try cache.withSnapshotDescriptor { fd in
                let currentListing = try FixturePin.listing(fd)
                #expect(currentListing == caches)
                let currentSnapshots = try FixturePin.receipt(fd, "snapshots")
                #expect(currentSnapshots == nil)
            }
        }

        /// Receipts never open fixed production names. All mutations require exact fixture pins.
        struct FixturePin: Equatable, Sendable {
            let device: dev_t
            let inode: ino_t
            let mode: mode_t
            let uid: uid_t
            let links: nlink_t

            init(_ info: stat) {
                device = info.st_dev
                inode = info.st_ino
                mode = info.st_mode
                uid = info.st_uid
                links = info.st_nlink
            }

            static func descriptor(_ fd: Int32) throws -> Self {
                var info = stat()
                try #require(fstat(fd, &info) == 0)
                return Self(info)
            }

            static func receipt(_ parent: Int32, _ name: String) throws -> Self? {
                var info = stat()
                if fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { return Self(info) }
                let failure = errno
                guard failure == ENOENT else { throw AudioSnapshotError.system("fixture receipt", failure) }
                return nil
            }

            static func required(_ parent: Int32, _ name: String) throws -> Self {
                let value = try receipt(parent, name)
                return try #require(value)
            }

            func requireNamed(parent: Int32, name: String) throws {
                let named = try Self.required(parent, name)
                try #require(named.device == device && named.inode == inode && named.mode & S_IFMT == mode & S_IFMT)
            }

            func remove(parent: Int32, name: String) throws {
                try requireNamed(parent: parent, name: name)
                guard unlinkat(parent, name, mode & S_IFMT == S_IFDIR ? AT_REMOVEDIR : 0) == 0 else {
                    throw AudioSnapshotError.system("remove fixture leaf", errno)
                }
            }

            func withDirectory<T>(parent: Int32, name: String, _ body: (Int32) throws -> T) throws -> T {
                try requireNamed(parent: parent, name: name)
                let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard fd >= 0 else { throw AudioSnapshotError.system("open fixture directory", errno) }
                defer { close(fd) }
                let opened = try Self.descriptor(fd)
                try #require(opened.device == device && opened.inode == inode && opened.mode & S_IFMT == mode & S_IFMT)
                return try body(fd)
            }

            static func listing(_ fd: Int32, maximum: Int = 4) throws -> [String: Self] {
                let scan = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
                guard scan >= 0 else { throw AudioSnapshotError.system("open fixture listing", errno) }
                guard let stream = fdopendir(scan) else {
                    let failure = errno
                    close(scan)
                    throw AudioSnapshotError.system("open fixture stream", failure)
                }
                defer { closedir(stream) }
                var result: [String: Self] = [:]
                while true {
                    errno = 0
                    guard let entry = readdir(stream) else {
                        guard errno == 0 else { throw AudioSnapshotError.system("read fixture listing", errno) }
                        return result
                    }
                    let name = withUnsafePointer(to: entry.pointee.d_name) {
                        $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
                    }
                    if name == "." || name == ".." { continue }
                    guard result.count < maximum else { throw AudioSnapshotError.unsafeNamespace }
                    result[name] = try required(fd, name)
                }
            }
        }
    }
#endif
