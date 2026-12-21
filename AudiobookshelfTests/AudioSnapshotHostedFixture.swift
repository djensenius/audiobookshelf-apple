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
    fileprivate typealias Pin = AudioSourceRootCompositionTests.FixturePin

    /// Bounded, known-node registry. No recursive discovery, guessed cleanup or foreign replacement.
    final class AudioHostedPins: Sendable {
        enum Root: Sendable { case support(AudioSourceRoot), cache(AudioSnapshotCacheRoot) }
        let root: Root
        private let pins = Mutex<[String: Pin]>([:])

        init(_ root: Root) throws {
            self.root = root
            let pin = try borrow { try Pin.descriptor($0) }
            pins.withLock { $0[""] = pin }
        }

        func borrow<T>(_ body: (Int32) throws -> T) throws -> T {
            switch root {
            case .support(let source): return try source.withSnapshotSupportDescriptor(body)
            case .cache(let cache): return try cache.withSnapshotDescriptor(body)
            }
        }

        func directory<T>(_ path: String, _ body: (Int32) throws -> T) throws -> T {
            let values = pins.withLock { $0 }
            return try borrow { rootFD in
                let rootPin = try #require(values[""])
                let current = try Pin.descriptor(rootFD)
                try #require(Self.matches(current, rootPin))
                var fd = rootFD
                var opened: [Int32] = []
                defer { for value in opened.reversed() { close(value) } }
                var prefix = ""
                for component in path.split(separator: "/").map(String.init) {
                    prefix = prefix.isEmpty ? component : prefix + "/" + component
                    let pin = try #require(values[prefix])
                    try pin.requireNamed(parent: fd, name: component)
                    let next = openat(fd, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    try #require(next >= 0)
                    opened.append(next)
                    let actual = try Pin.descriptor(next)
                    try #require(Self.matches(actual, pin))
                    fd = next
                }
                return try body(fd)
            }
        }

        @discardableResult fileprivate func remember(_ path: String, finalizedMode: Bool = false) throws -> Pin? {
            let parts = Self.parts(path)
            let value = try directory(parts.parent) { try Pin.receipt($0, parts.name) }
            if let value {
                let prior = pins.withLock { $0[path] }
                if let prior {
                    let ownedModeChange =
                        finalizedMode && prior.mode & 0o7777 == 0o600
                        && value.mode & 0o7777 == 0o400 && prior.device == value.device && prior.inode == value.inode
                    try #require(Self.matches(prior, value) || ownedModeChange)
                }
                pins.withLock { $0[path] = value }
            }
            return value
        }

        fileprivate func pin(_ path: String) throws -> Pin { try #require(pins.withLock { $0[path] }) }

        func check() throws {
            let values = pins.withLock { $0 }
            try #require(values.count <= 16)
            for (path, pin) in values where pin.mode & S_IFMT == S_IFDIR {
                let expected = Dictionary(
                    uniqueKeysWithValues: values.compactMap { key, value in
                        let parts = Self.parts(key)
                        return !key.isEmpty && parts.parent == path ? (parts.name, value) : nil
                    })
                let maximum: Int
                if case .support = root, path.isEmpty { maximum = 5 } else { maximum = 4 }
                let listing = try directory(path) { try Pin.listing($0, maximum: maximum) }
                try #require(Set(listing.keys) == Set(expected.keys))
                for (name, actual) in listing {
                    let original = try #require(expected[name])
                    try #require(Self.matches(actual, original))
                }
            }
        }

        func forgetReapedSet(_ id: UUID) throws {
            let path = "snapshots/" + id.uuidString
            let absent = try directory("snapshots") { try Pin.receipt($0, id.uuidString) }
            try #require(absent == nil)
            pins.withLock { values in
                for key in Array(values.keys) where key == path || key.hasPrefix(path + "/") { values[key] = nil }
            }
        }

        func removeAll() throws {
            try check()  // Preflight the entire registered tree before deleting ANY node.
            let values = pins.withLock { $0 }
            let names = values.keys.filter { !$0.isEmpty }.sorted {
                let left = Self.removalOrder($0)
                let right = Self.removalOrder($1)
                return left == right ? $0.split(separator: "/").count > $1.split(separator: "/").count : left < right
            }
            for path in names {
                let parts = Self.parts(path)
                try directory(parts.parent) { fd in
                    let expected = try #require(values[path])
                    let actual = try Pin.required(fd, parts.name)
                    try #require(Self.matches(actual, expected))
                    try expected.remove(parent: fd, name: parts.name)
                }
                pins.withLock { $0[path] = nil }
            }
        }

        private static func removalOrder(_ path: String) -> Int {
            if path.hasPrefix(".audio-") { return 2 }
            return path.hasPrefix("ownership") ? 1 : 0
        }

        private static func matches(_ left: Pin, _ right: Pin) -> Bool {
            left.device == right.device && left.inode == right.inode && left.mode == right.mode
                && left.uid == right.uid && (left.mode & S_IFMT == S_IFDIR || left.links == right.links)
        }

        private static func parts(_ path: String) -> (parent: String, name: String) {
            let components = path.split(separator: "/").map(String.init)
            return (components.dropLast().joined(separator: "/"), components.last ?? "")
        }
    }

    final class AudioHostedEvents: Sendable {
        private struct Log {
            var rows: [AudioSnapshotOwnerEvent] = []
            var truncated = false
        }
        private let log = Mutex(Log())
        func append(_ event: AudioSnapshotOwnerEvent) {
            log.withLock {
                if $0.rows.count < 64 { $0.rows.append(event) } else { $0.truncated = true }
            }
        }
        func acquired() throws -> UUID {
            let rows = try checked()
            let owners = rows.compactMap {
                if case .acquired(let id) = $0 { return id }; return nil
            }
            return try #require(owners.last)
        }
        func drained(_ id: UUID, namespace: Bool = true) throws {
            let rows = try checked()
            try #require(rows.contains(.acquired(owner: id)))
            if namespace { try #require(rows.contains(.namespaceDeinit(owner: id))) }
            try #require(rows.contains(.closed(owner: id, ownerClose: 0, anchorClose: 0)))
        }
        func allClosed() throws {
            for row in try checked() {
                if case .acquired(let id) = row { try drained(id, namespace: false) }
            }
        }
        private func checked() throws -> [AudioSnapshotOwnerEvent] {
            let value = log.withLock { $0 }
            try #require(!value.truncated)
            return value.rows
        }
    }

    final class AudioHostedCloneIndices: Sendable {
        private let indices = Mutex<[Int]>([])

        func append(_ index: Int) throws {
            let recorded = indices.withLock {
                guard $0.count < 4 else { return false }
                $0.append(index)
                return true
            }
            try #require(recorded)
        }

        func values() -> [Int] { indices.withLock { $0 } }
    }

    @MainActor
    final class AudioSnapshotHostedFixture {
        let origin: AudioSourceRoot
        let cacheOrigin: AudioSnapshotCacheRoot
        private let fixedSupport: [Pin?]
        private let fixedCache: Pin?
        private var source: AudioSourceRoot?
        private var cache: AudioSnapshotCacheRoot?
        private var supportPins: AudioHostedPins?
        private var cachePins: AudioHostedPins?
        private var defaults: UserDefaults?
        private let suite = "AudioSnapshotHostedFixture." + UUID().uuidString
        let events = AudioHostedEvents()
        let clones = AudioHostedCloneIndices()
        var environment: AppEnvironment?
        var item: LocalLibraryItemDTO?
        var sourcePaths: [String] = []
        var sources: [URL] = []
        var cleanupAllowed = true
        private var displaced = false
        nonisolated static let samples: [[Int16]] = [
            [0, 1, -2, 300, -400, 7, 8, 9], [90, -80, 70, -60, 50, -40, 30, -20],
        ]
        nonisolated static var payloads: [Data] { samples.map(wav) }

        init() throws {
            origin = try AudioSourceRoot.testOrigin()
            cacheOrigin = try origin.qualifySnapshotCacheOrigin()
            fixedSupport = try AudioSnapshotHostedFixture.supportReceipts(origin)
            fixedCache = try cacheOrigin.withSnapshotOriginDescriptor { try Pin.receipt($0, "AudioSourceSets-v2") }
        }

        func prepare() async throws {
            self.source = try origin.makeTestChild()
            let source = try #require(self.source)
            supportPins = try AudioHostedPins(.support(source))
            let support = try #require(supportPins)
            _ = try support.remember(".audio-source-test-root")
            _ = try support.remember("Downloads")
            self.cache = try cacheOrigin.makeTestChild()
            let cache = try #require(self.cache)
            cachePins = try AudioHostedPins(.cache(cache))
            _ = try cachePins?.remember(".audio-snapshot-cache-test-root")
            let defaults = try #require(UserDefaults(suiteName: suite))
            self.defaults = defaults
            environment = AppEnvironment(
                settings: AppSettings(defaults: defaults), storeLocation: .inMemory,
                keychain: ConnectTestKeychain(), downloadsRoot: source.url,
                makeDownloadSession: { URLSession(configuration: .ephemeral, delegate: $0, delegateQueue: nil) },
                makeForegroundDownloadSession: nil, realtime: false)
            let env = try #require(environment)
            let stack = try #require(env.downloads)
            await stack.lifecycle.launch().value
            await stack.manager.waitForStartupRepair()
            for name in ["Downloads", "ResumeData", "Transfers"] { _ = try support.remember(name) }
            let container = try #require(env.dataStack).container
            let address = try #require(ServerAddress("https://generated.invalid"))
            let connection = try await ServerConnectionStore(modelContainer: container).upsertLogin(
                address: address, userId: "generated-user", username: "generated", authMethod: .local,
                serverVersion: nil)
            let id = "generated-" + UUID().uuidString.lowercased()
            let escaped = try DownloadLayout.escapedIdentifier(id)
            try #require(escaped == id)
            let relative = connection.id.uuidString + "/" + id
            let connectionPath = "Downloads/" + connection.id.uuidString
            try makeDirectory(connectionPath)
            try makeDirectory("Downloads/" + relative)
            sourcePaths = (0..<2).map { "Downloads/" + relative + "/\($0).wav" }
            for index in 0..<2 { try makeFile(sourcePaths[index], bytes: Self.payloads[index]) }
            let key = MediaKey(serverConnectionID: connection.id, libraryItemId: id)
            let tracks = (0..<2).map {
                LocalMediaSnapshot.AudioTrack(
                    index: $0, title: "Generated \($0)", duration: 0.001, startOffset: Double($0) * 0.001,
                    mimeType: "audio/wav", ino: "generated-ino-\($0)")
            }
            let parts = (0..<2).map {
                DownloadPartDTO(
                    kind: .audio, serverPath: "/generated/\($0)", filename: "\($0).wav", mimeType: "audio/wav",
                    serverIno: tracks[$0].ino, trackIndex: $0, expectedBytes: Int64(Self.payloads[$0].count),
                    bytesWritten: Int64(Self.payloads[$0].count), destinationRelativePath: relative + "/\($0).wav",
                    state: .completed)
            }
            _ = try await stack.localItems.upsertFromDownload(
                DownloadRecordDTO(
                    key: key, mediaType: .book, title: "Generated", relativeDirectory: relative,
                    media: LocalMediaSnapshot(metadata: .init(title: "Generated"), audioTracks: tracks), parts: parts),
                coverUpdatedAt: nil)
            let readback = try await stack.localItems.item(serverConnectionID: connection.id, libraryItemId: id)
            item = try #require(readback)
            try #require(item?.serverAddress == connection.address && item?.serverUserId == connection.userId)
            let locations = DownloadLocations(root: source.url)
            sources = try (0..<2).map { try locations.fileURL(forRelativePath: relative + "/\($0).wav") }
            try ordinaryUnchanged()
        }

        func dedicatedManager() async throws -> DownloadManager {
            let env = try #require(environment)
            let stack = try #require(env.downloads)
            try #require(stack.manager.audioSets.storage == nil)
            let store = await stack.manager.store
            let locations = try self.locations()
            // Own item hold, shared capture executor/gate; NOT exclusion against another manager.
            return DownloadManager(
                store: store, localItems: stack.localItems, engine: stack.engine, locations: locations,
                capacity: VolumeStorageCapacity(locations: locations), sourceGate: stack.manager.sourceGate)
        }

        func storage(capacity: (any StorageCapacityProviding)? = nil) throws -> AudioSnapshotStorage {
            let source = try #require(self.source)
            let cache = try #require(self.cache)
            let support = try #require(supportPins)
            let caches = try #require(cachePins)
            let paths = sourcePaths
            let originals = sources
            let clones = self.clones
            let events = self.events
            let locations = try self.locations()
            cleanupAllowed = false
            defer {
                do {
                    _ = try support.remember("ownership")
                    _ = try support.remember("ownership/.owner")
                    _ = try caches.remember("snapshots")
                } catch { Issue.record(error, "Partial constructor pins refused; preserve fixture") }
            }
            return try AudioSnapshotStorage(
                locations: locations, fixture: .pairedFixture(source: source, cache: cache),
                capacity: capacity ?? VolumeStorageCapacity(locations: locations),
                hooks: .init(
                    beforeClone: { index in
                        let sets = try caches.directory("snapshots") { try Pin.listing($0) }
                        try #require(sets.count == 1)
                        let name = try #require(sets.keys.first)
                        _ = try caches.remember("snapshots/" + name)
                        try #require(UUID(uuidString: name) != nil && (0..<2).contains(index))
                        try support.check()
                        let namespace = try caches.pin("snapshots")
                        let cachePin = try caches.pin("")
                        try #require(namespace.mode & 0o7777 == 0o700 && namespace.device == cachePin.device)
                        let owner = try caches.directory("snapshots") { try Pin.receipt($0, ".owner") }
                        try #require(owner == nil)
                        for path in paths {
                            let pin = try support.pin(path)
                            try #require(pin.mode & 0o7777 == 0o400 && pin.device == namespace.device)
                        }
                        for i in 0..<2 {
                            let bytes = try Data(contentsOf: originals[i])
                            try #require(bytes == AudioSnapshotHostedFixture.payloads[i])
                        }
                        try clones.append(index)
                    },
                    beforeRecordClone: {
                        let observed = clones.values()
                        let index = try #require(observed.last)
                        let sets = try caches.directory("snapshots") { try Pin.listing($0) }
                        let name = try #require(sets.keys.first)
                        _ = try caches.remember("snapshots/" + name + "/\(index)")
                    }, ownerEvent: { events.append($0) }))
        }

        func capture(_ storage: AudioSnapshotStorage, _ manager: DownloadManager) async throws -> OwnedAudioSnapshotSet
        {
            let item = try #require(self.item)
            return try await storage.capture(
                using: manager, key: key(), serverAddress: item.serverAddress, serverUserID: item.serverUserId)
        }

        func key() throws -> MediaKey {
            let item = try #require(self.item)
            return MediaKey(serverConnectionID: item.serverConnectionID, libraryItemId: item.libraryItemId)
        }
        func locations() throws -> DownloadLocations { DownloadLocations(root: try #require(source).url) }

        func ordinaryUnchanged() throws {
            let support = try #require(supportPins)
            try support.check()
            for index in sources.indices {
                let bytes = try Data(contentsOf: sources[index])
                try #require(bytes == Self.payloads[index])
            }
            let stack = try #require(environment?.downloads)
            try #require(stack.manager.audioSets.storage == nil)
        }

        func checkSet(_ set: OwnedAudioSnapshotSet) throws {
            let caches = try #require(cachePins)
            let support = try #require(supportPins)
            let name = set.id.uuidString
            let listing = try caches.directory("snapshots") { try Pin.listing($0) }
            try #require(Set(listing.keys) == [name])
            let leaves = try caches.directory("snapshots/" + name) { try Pin.listing($0) }
            try #require(Set(leaves.keys) == ["0", "1"])
            try #require(set.entries.count == 2)
            for index in 0..<2 {
                let entry = set.entries[index]
                let pin = try #require(leaves[String(index)])
                try #require(entry.sourceIndex == index && entry.track.index == index)
                try #require(
                    entry.url.lastPathComponent == String(index) && entry.byteLength == Self.payloads[index].count)
                try #require(pin.mode & 0o7777 == 0o400 && pin.links == 1)
                for path in sourcePaths {
                    let original = try support.pin(path)
                    try #require(pin.device == original.device && pin.inode != original.inode)
                }
                let bytes = try Data(contentsOf: entry.url)
                try #require(bytes == Self.payloads[index])
            }
            try #require(leaves["0"]?.inode != leaves["1"]?.inode)
            try caches.check()
            try ordinaryUnchanged()
        }

        func busy() throws {
            let support = try #require(supportPins)
            let caches = try #require(cachePins)
            try support.check()
            try liveNamespaceUnchanged()
            let before = try caches.borrow { try Pin.listing($0) }
            let sourceRoot = try #require(source)
            let cacheRoot = try #require(cache)
            do {
                _ = try AudioSnapshotStorage(
                    locations: locations(), fixture: .pairedFixture(source: sourceRoot, cache: cacheRoot),
                    capacity: VolumeStorageCapacity(locations: locations()))
                Issue.record("Independent common constructor unexpectedly acquired live owner")
                throw AudioSnapshotError.unsafeNamespace
            } catch let error as AudioSnapshotError {
                try #require(error == .busy)
            }
            let after = try caches.borrow { try Pin.listing($0) }
            try #require(after == before)
            try liveNamespaceUnchanged()
            try ordinaryUnchanged()
        }

        private func liveNamespaceUnchanged() throws {
            let caches = try #require(cachePins)
            let namespace = try caches.pin("snapshots")
            try caches.borrow { parent in
                let name = displaced ? "saved-snapshots" : "snapshots"
                if displaced {
                    let absent = try Pin.receipt(parent, "snapshots")
                    try #require(absent == nil)
                }
                try namespace.withDirectory(parent: parent, name: name) { fd in
                    let sets = try Pin.listing(fd)
                    try #require(sets.count == 1)
                    let id = try #require(sets.keys.first)
                    let set = try caches.pin("snapshots/" + id)
                    try set.withDirectory(parent: fd, name: id) { files in
                        let leaves = try Pin.listing(files)
                        for index in 0..<2 {
                            let original = try caches.pin("snapshots/" + id + "/\(index)")
                            try #require(leaves[String(index)] == original)
                            let cache = try #require(self.cache)
                            let url = cache.url.appending(path: name + "/" + id + "/\(index)")
                            let bytes = try Data(contentsOf: url)
                            try #require(bytes == Self.payloads[index])
                        }
                        try #require(Set(leaves.keys) == ["0", "1"])
                    }
                }
            }
        }

        func moveNamespace(restore: Bool) throws {
            let caches = try #require(cachePins)
            try caches.borrow { fd in
                let pin = try caches.pin("snapshots")
                let from = restore ? "saved-snapshots" : "snapshots"
                let to = restore ? "snapshots" : "saved-snapshots"
                try pin.requireNamed(parent: fd, name: from)
                let absent = try Pin.receipt(fd, to)
                try #require(absent == nil)
                if !restore { displaced = true }  // Register saved-name responsibility BEFORE mutation.
                let moved = Darwin.renameatx_np(fd, from, fd, to, UInt32(RENAME_EXCL))
                try #require(moved == 0)
                if restore { displaced = false }
                try pin.requireNamed(parent: fd, name: to)
            }
        }

        func namespaceEmpty(reaped: UUID? = nil) throws {
            let caches = try #require(cachePins)
            if let reaped { try caches.forgetReapedSet(reaped) }
            let listing = try caches.directory("snapshots") { try Pin.listing($0) }
            try #require(listing.isEmpty)
            try caches.check()
        }

        func ownerRoundTrip() throws -> UUID {
            let events = self.events
            let source = try #require(self.source)
            let owner = try AudioSnapshotOwnership.testFixture(root: source, observer: { events.append($0) })
            try owner.validate()
            try ordinaryUnchanged()  // Includes the ORIGINAL anchor and .owner pins.
            return owner.observationID
        }

        func cleanup() {
            defer {
                do {
                    let support = try Self.supportReceipts(origin)
                    let caches = try cacheOrigin.withSnapshotOriginDescriptor {
                        try Pin.receipt($0, "AudioSourceSets-v2")
                    }
                    try #require(support == fixedSupport && caches == fixedCache)
                } catch { Issue.record(error, "Fixed production-name receipts changed") }
                defaults?.removePersistentDomain(forName: suite)
                withExtendedLifetime(environment) {}
            }
            do {
                try #require(cleanupAllowed)
                try #require((source == nil || supportPins != nil) && (cache == nil || cachePins != nil))
                try events.allClosed()
                if displaced { try moveNamespace(restore: true) }
                try supportPins?.check()
                try cachePins?.check()
                try cachePins?.removeAll()
                try supportPins?.removeAll()
                if let cache, let cachePins {
                    let root = try cachePins.pin("")
                    try cacheOrigin.withSnapshotOriginDescriptor {
                        try root.remove(parent: $0, name: cache.url.lastPathComponent)
                    }
                }
                if let source, let supportPins {
                    let root = try supportPins.pin("")
                    try origin.withSnapshotOriginDescriptor {
                        try root.remove(parent: $0, name: source.url.lastPathComponent)
                    }
                }
            } catch { Issue.record(error, "Pinned hosted cleanup refused; owned remnants preserved") }
        }

        private func makeDirectory(_ path: String) throws {
            let support = try #require(supportPins)
            let parts = path.split(separator: "/").map(String.init)
            try support.directory(parts.dropLast().joined(separator: "/")) { fd in
                try #require(mkdirat(fd, parts.last!, 0o700) == 0)
            }
            _ = try support.remember(path)
        }

        private func makeFile(_ path: String, bytes: Data) throws {
            let support = try #require(supportPins)
            let parts = path.split(separator: "/").map(String.init)
            try support.directory(parts.dropLast().joined(separator: "/")) { parent in
                let fd = openat(
                    parent, parts.last!, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
                try #require(fd >= 0)
                defer { close(fd) }
                _ = try support.remember(path)
                let count = bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
                try #require(count == bytes.count)
                try #require(fchmod(fd, 0o400) == 0)
            }
            // Owned-FD mode change is intentional; replace the initial receipt only here.
            // Registry pins compare identity on removal, while check() uses final named metadata.
            _ = try support.remember(path, finalizedMode: true)
        }

        private static func supportReceipts(_ origin: AudioSourceRoot) throws -> [Pin?] {
            try origin.withSnapshotOriginDescriptor {
                try [
                    Pin.receipt($0, "AudioSourceSetOwnership-v2"), Pin.receipt($0, "AudioSourceSets"),
                    Pin.receipt($0, "ownership"),
                ]
            }
        }

        nonisolated private static func wav(_ samples: [Int16]) -> Data {
            var bytes = Data()
            func ascii(_ value: String) { bytes.append(contentsOf: value.utf8) }
            func u16(_ value: UInt16) {
                bytes.append(UInt8(value & 255))
                bytes.append(UInt8(value >> 8))
            }
            func u32(_ value: UInt32) {
                u16(UInt16(value & 65535))
                u16(UInt16(value >> 16))
            }
            ascii("RIFF")
            u32(UInt32(36 + samples.count * 2))
            ascii("WAVEfmt ")
            u32(16)
            u16(1)
            u16(1)
            u32(8000)
            u32(16000)
            u16(2)
            u16(16)
            ascii("data")
            u32(UInt32(samples.count * 2))
            for sample in samples { u16(UInt16(bitPattern: sample)) }
            return bytes
        }
    }
#endif
