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
        try Self.checkLocal(downloads)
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
        try Self.checkLocal(sourceFD)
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
        try Self.checkLocal(named)
        if let origin {
            let parent = try AudioSnapshotNamespace.checkDirectory(origin.fd)
            guard pinned.st_dev == parent.st_dev else { throw AudioSnapshotError.unsafeNamespace }
        }
        guard actual.st_dev == pinned.st_dev, actual.st_ino == pinned.st_ino else {
            throw AudioSnapshotError.unsafeNamespace
        }
    }

    static func checkLocal(_ fd: Int32) throws {
        var volume = statfs()
        guard fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else {
            throw AudioSnapshotError.unsafeNamespace
        }
    }

    private static func equalPath(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.isFileURL && rhs.isFileURL && lhs.path.utf8.elementsEqual(rhs.path.utf8)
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
            try Self.checkLocal(child)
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
        try AudioSourceRoot.checkLocal(dataFD)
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
        let named = try AudioSourceRootAncestry(dataDirectory: dataDirectory)
        for (pinnedFD, namedFD) in [(dataFD, named.dataFD), (libraryFD, named.libraryFD), (supportFD, named.supportFD)]
        {
            let pinned = try AudioSnapshotNamespace.checkDirectory(pinnedFD)
            let current = try AudioSnapshotNamespace.checkDirectory(namedFD)
            try AudioSourceRoot.checkLocal(pinnedFD)
            guard pinned.st_dev == current.st_dev, pinned.st_ino == current.st_ino else {
                throw AudioSnapshotError.unsafeNamespace
            }
        }
    }

    private static func openChild(_ name: String, parentFD: Int32, searchOnly: Bool) throws -> Int32 {
        let access = searchOnly ? O_SEARCH : O_RDONLY
        let fd = openat(parentFD, name, access | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw AudioSnapshotError.system("open private sandbox directory", errno) }
        do {
            _ = try AudioSnapshotNamespace.checkDirectory(fd)
            try AudioSourceRoot.checkLocal(fd)
            return fd
        } catch { close(fd); throw error }
    }
}
