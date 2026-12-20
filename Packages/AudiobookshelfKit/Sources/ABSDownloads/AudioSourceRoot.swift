import CoreFoundation
import Darwin
import Foundation
import Security

/// Descriptor-owned eligibility for snapshots, not permission to capture or pair a book.
/// Production minting is read-only and accepts only the OS-provided private sandbox origin.
public final class AudioSourceRoot: Sendable {
    let url: URL
    private let fd: Int32
    private let origin: AudioSourceRoot?
    /// Origin borrows its Support FD from this retained owner; a test child owns its own FD.
    private let ancestry: AudioSourceRootAncestry?
    private let testMarker: (device: dev_t, inode: ino_t)?

    private init(
        url: URL, fd: Int32, origin: AudioSourceRoot? = nil,
        ancestry: AudioSourceRootAncestry? = nil, testMarker: (device: dev_t, inode: ino_t)? = nil
    ) {
        self.url = url
        self.fd = fd
        self.origin = origin
        self.ancestry = ancestry
        self.testMarker = testMarker
    }

    deinit { if ancestry == nil { close(fd) } }

    /// No path resolution, directory creation, chmod, ACL repair or download relocation.
    /// Unsupported origins leave the caller's ordinary download stack usable.
    public static func qualify(locations: DownloadLocations) throws -> AudioSourceRoot {
        // Reject a caller's non-origin path before opening any directories.
        guard
            equalPath(
                locations.downloadsRoot,
                URL.applicationSupportDirectory.appending(path: "Downloads", directoryHint: .isDirectory))
        else { throw AudioSnapshotError.unsafeNamespace }
        let root = try qualifyOrigin()
        try root.validate(locations: locations)
        return root
    }

    private static func qualifyOrigin() throws -> AudioSourceRoot {
        #if os(macOS)
            guard let task = SecTaskCreateFromSelf(nil),
                let sandbox = SecTaskCopyValueForEntitlement(task, "com.apple.security.app-sandbox" as CFString, nil),
                CFGetTypeID(sandbox) == CFBooleanGetTypeID(), CFEqual(sandbox, kCFBooleanTrue)
            else { throw AudioSnapshotError.unsupportedPlatform }
            let expected = URL.applicationSupportDirectory
            let home = FileManager.default.homeDirectoryForCurrentUser
            // Both URLs use the sandbox-provided home, not independent identity proofs.
            guard let bundleID = Bundle.main.bundleIdentifier, !bundleID.isEmpty,
                Array(home.pathComponents.suffix(4)) == ["Library", "Containers", bundleID, "Data"]
            else { throw AudioSnapshotError.unsupportedPlatform }
            let privateSupport = home.appending(path: "Library/Application Support", directoryHint: .isDirectory)
            guard equalPath(expected, privateSupport), !expected.pathComponents.contains("Group Containers")
            else { throw AudioSnapshotError.unsafeNamespace }
            let ancestry = try AudioSourceRootAncestry(dataDirectory: home)
            return AudioSourceRoot(url: expected, fd: ancestry.supportFD, ancestry: ancestry)
        #else
            throw AudioSnapshotError.unsupportedPlatform
        #endif
    }

    /// Reopen with kernel-enforced no-symlink traversal; compare the name to the pinned descriptor.
    /// All filesystem work stays outside namespace/provider leaf mutexes.
    func validate(locations: DownloadLocations) throws {
        if let origin { try origin.validateIdentity() }
        try validateIdentity()
        guard Self.equalPath(locations.downloadsRoot, url.appending(path: "Downloads", directoryHint: .isDirectory))
        else { throw AudioSnapshotError.unsafeNamespace }
        let downloads = try AudioSnapshotNamespace.openDirectory(locations.downloadsRoot)
        defer { close(downloads) }
        let source = try AudioSnapshotNamespace.checkDirectory(downloads)
        let root = try AudioSnapshotNamespace.checkDirectory(fd, privateAccess: origin != nil)
        guard source.st_dev == root.st_dev else { throw AudioSnapshotError.unsafeNamespace }
    }

    /// Snapshot use depends on the qualified private ancestry, not the original Downloads name.
    /// Internal only: this checks existing pins and mints no new source-selection authority.
    func validateSnapshotAncestry() throws {
        if let origin { try origin.validateIdentity() }
        try validateIdentity()
    }

    /// Bind namespace creation's actual descriptors to this capability immediately before mkdirat.
    /// The source is compared to Downloads opened relative to the pinned root, not a caller URL.
    func validateNamespaceDescriptors(parentFD: Int32, sourceFD: Int32) throws {
        if let origin { try origin.validateIdentity() }
        try validateIdentity()
        let pinned = try AudioSnapshotNamespace.checkDirectory(fd, privateAccess: origin != nil)
        let parent = try AudioSnapshotNamespace.checkDirectory(parentFD, privateAccess: origin != nil)
        guard parent.st_dev == pinned.st_dev, parent.st_ino == pinned.st_ino else {
            throw AudioSnapshotError.unsafeNamespace
        }
        let downloads = openat(fd, "Downloads", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard downloads >= 0 else { throw AudioSnapshotError.system("open qualified downloads", errno) }
        defer { close(downloads) }
        let expected = try AudioSnapshotNamespace.checkDirectory(downloads)
        let source = try AudioSnapshotNamespace.checkDirectory(sourceFD)
        guard source.st_dev == pinned.st_dev, source.st_dev == expected.st_dev, source.st_ino == expected.st_ino else {
            throw AudioSnapshotError.unsafeNamespace
        }
    }

    private func validateIdentity() throws {
        try ancestry?.validate()
        let named = try AudioSnapshotNamespace.openDirectory(url)
        defer { close(named) }
        let actual = try AudioSnapshotNamespace.checkDirectory(named, privateAccess: origin != nil)
        let pinned = try AudioSnapshotNamespace.checkDirectory(fd, privateAccess: origin != nil)
        if let origin {
            let parent = try AudioSnapshotNamespace.checkDirectory(origin.fd)
            guard pinned.st_dev == parent.st_dev else { throw AudioSnapshotError.unsafeNamespace }
        }
        guard actual.st_dev == pinned.st_dev, actual.st_ino == pinned.st_ino else {
            throw AudioSnapshotError.unsafeNamespace
        }
    }

    /// Locality is a path-based Foundation query, bracketed against the same retained pin.
    /// Call only with a capability-retained URL, outside ALL locks; no FD ownership transfers.
    static func requireLocalVolume(pinnedFD: Int32, at url: URL) throws {
        let named = try AudioSnapshotNamespace.openDirectory(url, searchOnly: true)
        defer { close(named) }
        let pinned = try AudioSnapshotNamespace.checkDirectory(pinnedFD)
        let before = try AudioSnapshotNamespace.checkDirectory(named)
        guard before.st_dev == pinned.st_dev, before.st_ino == pinned.st_ino else {
            throw AudioSnapshotError.unsafeNamespace
        }
        var fresh = URL(filePath: url.path(percentEncoded: false), directoryHint: .isDirectory)
        fresh.removeAllCachedResourceValues()
        try requireLocalVolumeResult(Result { try fresh.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal })
        let reopened = try AudioSnapshotNamespace.openDirectory(url, searchOnly: true)
        defer { close(reopened) }
        let after = try AudioSnapshotNamespace.checkDirectory(reopened)
        guard after.st_dev == pinned.st_dev, after.st_ino == pinned.st_ino else {
            throw AudioSnapshotError.unsafeNamespace
        }
    }

    /// Pure fail-closed mapping only; this result cannot mint or validate a capability.
    static func requireLocalVolumeResult(_ result: Result<Bool?, any Error>) throws {
        guard case .success(let isLocal) = result, isLocal == true else {
            throw AudioSnapshotError.unsafeNamespace
        }
    }

    /// Comparison only, after validateSnapshotAncestry(); never a source-authority mint.
    func validateSnapshotDevice(_ device: dev_t) throws {
        let pinned = try AudioSnapshotNamespace.checkDirectory(fd, privateAccess: origin != nil)
        guard device == pinned.st_dev else { throw AudioSnapshotError.unsafeNamespace }
    }

    private static func equalPath(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.isFileURL && rhs.isFileURL && lhs.path.utf8.elementsEqual(rhs.path.utf8)
    }

    func qualifySnapshotCacheOrigin() throws -> AudioSnapshotCacheRoot {
        guard origin == nil, let ancestry else { throw AudioSnapshotError.unsafeNamespace }
        try validateIdentity()
        guard Self.equalPath(URL.cachesDirectory, ancestry.cachesURL) else {
            throw AudioSnapshotError.unsafeNamespace
        }
        return try AudioSnapshotCacheRoot(source: self, ancestry: ancestry)
    }

    func validateTestChild() throws {
        guard let origin, let testMarker else { throw AudioSnapshotError.unsafeNamespace }
        let name = url.lastPathComponent
        let prefix = "AudioSourceQualification-"
        guard name.hasPrefix(prefix), let id = UUID(uuidString: String(name.dropFirst(prefix.count))),
            name == prefix + id.uuidString,
            Self.equalPath(url, origin.url.appending(path: name, directoryHint: .isDirectory))
        else { throw AudioSnapshotError.unsafeNamespace }
        try origin.validateIdentity()
        try validateIdentity()
        let child = try AudioSnapshotNamespace.checkDirectory(fd, privateAccess: true)
        guard child.st_mode & 0o7777 == 0o700 else { throw AudioSnapshotError.unsafeNamespace }
        try AudioSnapshotFixtureMarker.validate(
            parentFD: fd, name: ".audio-source-test-root", device: testMarker.device, inode: testMarker.inode)
    }

    /// Synchronous validated borrow; the closure must not close or retain the descriptor.
    func withSnapshotSupportDescriptor<T>(_ body: (Int32) throws -> T) throws -> T {
        if origin != nil { try validateTestChild() } else { try validateIdentity() }
        return try body(fd)
    }

    func withSnapshotOriginDescriptor<T>(_ body: (Int32) throws -> T) throws -> T {
        guard origin == nil, ancestry != nil else { throw AudioSnapshotError.unsafeNamespace }
        return try withSnapshotSupportDescriptor(body)
    }

    /// A host test can inspect the real origin without requiring or creating personal Downloads.
    static func testOrigin() throws -> AudioSourceRoot { try qualifyOrigin() }

    /// Hosted tests only: derived from the real qualified origin FD, never a supplied child URL.
    /// Production composition cannot call an internal seam in ABSDownloads.
    func makeTestChild() throws -> AudioSourceRoot {
        guard origin == nil else { throw AudioSnapshotError.unsafeNamespace }
        try validateIdentity()
        let name = "AudioSourceQualification-" + UUID().uuidString
        guard mkdirat(fd, name, 0o700) == 0 else { throw AudioSnapshotError.system("mkdir test root", errno) }
        let child = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard child >= 0 else {
            let failure = errno
            guard unlinkat(fd, name, AT_REMOVEDIR) == 0 else {
                throw AudioSnapshotError.system("cleanup test root \(name)", errno)
            }
            throw AudioSnapshotError.system("open test root", failure)
        }
        do {
            let info = try AudioSnapshotNamespace.checkDirectory(child, privateAccess: true)
            let parent = try AudioSnapshotNamespace.checkDirectory(fd)
            guard info.st_dev == parent.st_dev else { throw AudioSnapshotError.unsafeNamespace }
            let marker = openat(
                child, ".audio-source-test-root", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
            guard marker >= 0 else { throw AudioSnapshotError.system("mark test root", errno) }
            defer { close(marker) }
            let markerInfo = try AudioSnapshotNamespace.checkFile(marker)
            guard mkdirat(child, "Downloads", 0o700) == 0 else {
                throw AudioSnapshotError.system("mkdir test downloads", errno)
            }
            return AudioSourceRoot(
                url: url.appending(path: name, directoryHint: .isDirectory), fd: child, origin: self,
                testMarker: (markerInfo.st_dev, markerInfo.st_ino))
        } catch {
            _ = unlinkat(child, ".audio-source-test-root", 0)
            _ = unlinkat(child, "Downloads", AT_REMOVEDIR)
            close(child)
            guard unlinkat(fd, name, AT_REMOVEDIR) == 0 else {
                throw AudioSnapshotError.system("cleanup test root \(name)", errno)
            }
            throw error
        }
    }

    /// Test-owned subtree only. Refuse/preserve renamed roots or missing/replaced markers.
    /// The final path-based removal assumes cooperating owners, not hostile swap-and-restore.
    func removeTestChild() throws {
        guard let origin, let testMarker else { throw AudioSnapshotError.unsafeNamespace }
        let name = url.lastPathComponent
        let prefix = "AudioSourceQualification-"
        guard name.hasPrefix(prefix), let id = UUID(uuidString: String(name.dropFirst(prefix.count))),
            name == prefix + id.uuidString,
            Self.equalPath(url, origin.url.appending(path: name, directoryHint: .isDirectory))
        else { throw AudioSnapshotError.unsafeNamespace }
        try origin.validateIdentity()
        try validateIdentity()
        let pinned = try AudioSnapshotNamespace.checkDirectory(fd, privateAccess: true)
        var named = stat()
        guard fstatat(origin.fd, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
            named.st_mode & S_IFMT == S_IFDIR, named.st_dev == pinned.st_dev, named.st_ino == pinned.st_ino
        else { throw AudioSnapshotError.unsafeNamespace }
        let marker = openat(fd, ".audio-source-test-root", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard marker >= 0 else { throw AudioSnapshotError.unsafeNamespace }
        defer { close(marker) }
        let actual = try AudioSnapshotNamespace.checkFile(marker)
        guard actual.st_mode & 0o777 == 0o600,
            actual.st_dev == testMarker.device, actual.st_ino == testMarker.inode
        else { throw AudioSnapshotError.unsafeNamespace }
        try FileManager.default.removeItem(at: url)
    }
}

/// Structural private Data/Library/Support descriptor owner, NOT production origin authority.
/// Production invokes this only after the sandbox/exact-OS-path checks. Tests may use their
/// own mirrored directories, but cannot turn this object into an AudioSourceRoot capability.
final class AudioSourceRootAncestry: Sendable {
    private let dataDirectory: URL
    private let dataFD: Int32
    private let libraryFD: Int32
    fileprivate let supportFD: Int32

    init(dataDirectory: URL) throws {
        let dataFD = try AudioSnapshotNamespace.openDirectory(dataDirectory, searchOnly: true)
        var transferred = false
        defer { if !transferred { close(dataFD) } }
        try AudioSourceRoot.requireLocalVolume(pinnedFD: dataFD, at: dataDirectory)
        let libraryFD = try Self.openChild("Library", parentFD: dataFD, searchOnly: true)
        defer { if !transferred { close(libraryFD) } }
        let supportFD = try Self.openChild("Application Support", parentFD: libraryFD, searchOnly: false)
        defer { if !transferred { close(supportFD) } }
        let data = try AudioSnapshotNamespace.checkDirectory(dataFD)
        let library = try AudioSnapshotNamespace.checkDirectory(libraryFD)
        let support = try AudioSnapshotNamespace.checkDirectory(supportFD)
        guard data.st_dev == library.st_dev, data.st_dev == support.st_dev else {
            throw AudioSnapshotError.unsafeNamespace
        }
        self.dataDirectory = dataDirectory
        self.dataFD = dataFD
        self.libraryFD = libraryFD
        self.supportFD = supportFD
        transferred = true
    }

    // All three FDs close outside namespace/provider/account mutexes, including temporary
    // chains opened during validate. Constructor failure closes each acquired FD once.
    deinit {
        close(supportFD)
        close(libraryFD)
        close(dataFD)
    }

    func validate() throws {
        // Reopen the named chain, not just the retained descriptors. A safe unchanged Support
        // inode cannot hide a replaced Data/Library parent. No directory contents are read.
        let namedData = try AudioSnapshotNamespace.openDirectory(dataDirectory, searchOnly: true)
        defer { close(namedData) }
        try AudioSourceRoot.requireLocalVolume(pinnedFD: dataFD, at: dataDirectory)
        let namedLibrary = try Self.openChild("Library", parentFD: namedData, searchOnly: true)
        defer { close(namedLibrary) }
        let namedSupport = try Self.openChild("Application Support", parentFD: namedLibrary, searchOnly: false)
        defer { close(namedSupport) }
        let data = try AudioSnapshotNamespace.checkDirectory(dataFD)
        for (pinnedFD, namedFD) in [(dataFD, namedData), (libraryFD, namedLibrary), (supportFD, namedSupport)] {
            let pinned = try AudioSnapshotNamespace.checkDirectory(pinnedFD)
            let current = try AudioSnapshotNamespace.checkDirectory(namedFD)
            guard pinned.st_dev == data.st_dev else { throw AudioSnapshotError.unsafeNamespace }
            guard pinned.st_dev == current.st_dev, pinned.st_ino == current.st_ino else {
                throw AudioSnapshotError.unsafeNamespace
            }
        }
    }

    var cachesURL: URL { dataDirectory.appending(path: "Library/Caches", directoryHint: .isDirectory) }

    func openCaches() throws -> Int32 {
        try validate()
        let caches = try Self.openChild("Caches", parentFD: libraryFD, searchOnly: false)
        do {
            try validateCaches(caches)
            return caches
        } catch { close(caches); throw error }
    }

    func validateCaches(_ cachesFD: Int32) throws {
        try validate()
        let named = try Self.openChild("Caches", parentFD: libraryFD, searchOnly: false)
        defer { close(named) }
        let current = try AudioSnapshotNamespace.checkDirectory(named)
        let pinned = try AudioSnapshotNamespace.checkDirectory(cachesFD)
        let support = try AudioSnapshotNamespace.checkDirectory(supportFD)
        guard current.st_dev == pinned.st_dev, current.st_ino == pinned.st_ino,
            pinned.st_dev == support.st_dev
        else { throw AudioSnapshotError.unsafeNamespace }
    }

    func withSupportDescriptor<T>(_ body: (Int32) throws -> T) throws -> T {
        try validate()
        return try body(supportFD)
    }

    private static func openChild(_ name: String, parentFD: Int32, searchOnly: Bool) throws -> Int32 {
        let access = searchOnly ? O_SEARCH : O_RDONLY
        let fd = openat(parentFD, name, access | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw AudioSnapshotError.system("open private sandbox directory", errno) }
        do {
            _ = try AudioSnapshotNamespace.checkDirectory(fd)
            return fd
        } catch { close(fd); throw error }
    }
}

/// Read-only cache authority derives only from the actual source origin, never a mirror.
/// All owned descriptors close outside consumer/namespace mutexes.
final class AudioSnapshotCacheRoot: Sendable {
    private let source: AudioSourceRoot
    private let ancestry: AudioSourceRootAncestry
    private let fd: Int32
    private let origin: AudioSnapshotCacheRoot?
    private let marker: (device: dev_t, inode: ino_t)?
    let url: URL

    fileprivate init(source: AudioSourceRoot, ancestry: AudioSourceRootAncestry) throws {
        self.source = source
        self.ancestry = ancestry
        fd = try ancestry.openCaches()
        url = ancestry.cachesURL
        origin = nil
        marker = nil
    }

    private init(origin: AudioSnapshotCacheRoot, name: String, fd: Int32, marker: stat) {
        self.origin = origin
        source = origin.source
        ancestry = origin.ancestry
        self.fd = fd
        self.marker = (marker.st_dev, marker.st_ino)
        url = origin.url.appending(path: name, directoryHint: .isDirectory)
    }

    deinit { close(fd) }

    func validate() throws {
        try source.validateSnapshotAncestry()
        if let origin {
            try origin.validate()
            let pinned = try AudioSnapshotNamespace.checkDirectory(fd, privateAccess: true)
            let parent = try AudioSnapshotNamespace.checkDirectory(origin.fd)
            var named = stat()
            guard pinned.st_mode & 0o7777 == 0o700,
                fstatat(origin.fd, url.lastPathComponent, &named, AT_SYMLINK_NOFOLLOW) == 0,
                named.st_mode & S_IFMT == S_IFDIR, named.st_dev == pinned.st_dev,
                named.st_ino == pinned.st_ino,
                pinned.st_dev == parent.st_dev
            else { throw AudioSnapshotError.unsafeNamespace }
        } else {
            try ancestry.validateCaches(fd)
        }
    }

    func validateTestChild() throws {
        guard origin != nil, let marker else { throw AudioSnapshotError.unsafeNamespace }
        try validate()
        try AudioSnapshotFixtureMarker.validate(
            parentFD: fd, name: ".audio-snapshot-cache-test-root", device: marker.device, inode: marker.inode)
    }

    /// No descriptor ownership transfers through either synchronous borrow.
    func withSnapshotDescriptor<T>(_ body: (Int32) throws -> T) throws -> T {
        if origin != nil { try validateTestChild() } else { try validate() }
        return try body(fd)
    }

    func withSnapshotOriginDescriptor<T>(_ body: (Int32) throws -> T) throws -> T {
        guard origin == nil else { throw AudioSnapshotError.unsafeNamespace }
        return try withSnapshotDescriptor(body)
    }

    func makeTestChild() throws -> AudioSnapshotCacheRoot {
        guard origin == nil else { throw AudioSnapshotError.unsafeNamespace }
        try validate()
        let name = "AudioSnapshotCacheQualification-" + UUID().uuidString
        guard mkdirat(fd, name, 0o700) == 0 else {
            throw AudioSnapshotCacheFixtureError(leaf: name, underlying: .system("mkdir cache fixture", errno))
        }
        let child = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard child >= 0 else {
            // Without a pin, even an empty same-name node is not deletion authority.
            throw AudioSnapshotCacheFixtureError(
                leaf: name, underlying: .system("open cache fixture; preserved", errno))
        }
        do {
            let info = try AudioSnapshotNamespace.checkDirectory(child, privateAccess: true)
            let parent = try AudioSnapshotNamespace.checkDirectory(fd)
            guard info.st_dev == parent.st_dev else { throw AudioSnapshotError.unsafeNamespace }
            let marker = openat(
                child, ".audio-snapshot-cache-test-root", O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
                mode_t(0o600))
            guard marker >= 0 else { throw AudioSnapshotError.system("mark cache fixture", errno) }
            defer { close(marker) }
            let pin = try AudioSnapshotNamespace.checkFile(marker)
            try AudioSnapshotFixtureMarker.validate(
                parentFD: child, name: ".audio-snapshot-cache-test-root", device: pin.st_dev, inode: pin.st_ino)
            return AudioSnapshotCacheRoot(origin: self, name: name, fd: child, marker: pin)
        } catch let failure as AudioSnapshotError {
            close(child)
            // Only the generated leaf and typed path-free cause describe the preserved remnant.
            throw AudioSnapshotCacheFixtureError(leaf: name, underlying: failure)
        } catch {
            close(child)
            throw error
        }
    }
}

/// Bounded fixture diagnostics, not a general filesystem error or path wrapper.
struct AudioSnapshotCacheFixtureError: Error, CustomStringConvertible {
    let leaf: String
    let underlying: AudioSnapshotError

    var description: String { "Cache fixture \(leaf) preserved: \(underlying)" }
}

private enum AudioSnapshotFixtureMarker {
    static func validate(parentFD: Int32, name: String, device: dev_t, inode: ino_t) throws {
        let marker = openat(parentFD, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard marker >= 0 else { throw AudioSnapshotError.unsafeNamespace }
        defer { close(marker) }
        let info = try AudioSnapshotNamespace.checkFile(marker)
        let parent = try AudioSnapshotNamespace.checkDirectory(parentFD, privateAccess: true)
        guard info.st_mode & 0o7777 == 0o600, info.st_size == 0,
            info.st_dev == device, info.st_ino == inode, info.st_dev == parent.st_dev
        else { throw AudioSnapshotError.unsafeNamespace }
    }
}
