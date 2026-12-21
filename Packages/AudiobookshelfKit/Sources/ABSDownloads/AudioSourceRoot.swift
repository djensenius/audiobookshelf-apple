import CoreFoundation
import Darwin
import Foundation
import Security

/// Descriptor-owned eligibility for snapshots, not permission to capture or pair a book.
/// Production minting is read-only and accepts only the OS-provided private sandbox origin.
public final class AudioSourceRoot: Sendable {
    let url: URL
    fileprivate let fd: Int32
    fileprivate let origin: AudioSourceRoot?
    /// Origin borrows its Support FD from this retained owner; a test child owns its own FD.
    fileprivate let ancestry: AudioSourceRootAncestry?
    private let testMarker: (device: dev_t, inode: ino_t)?
    private let paths: AudioSourceRootPaths?

    private init(
        url: URL, fd: Int32, origin: AudioSourceRoot? = nil,
        ancestry: AudioSourceRootAncestry? = nil, testMarker: (device: dev_t, inode: ino_t)? = nil,
        paths: AudioSourceRootPaths? = nil
    ) {
        self.url = url
        self.fd = fd
        self.origin = origin
        self.ancestry = ancestry
        self.testMarker = testMarker
        self.paths = paths
    }

    deinit { if ancestry == nil { close(fd) } }

    /// No path resolution, directory creation, chmod, ACL repair or download relocation.
    /// Unsupported origins leave the caller's ordinary download stack usable.
    public static func qualify(locations: DownloadLocations) throws -> AudioSourceRoot {
        // Reject a caller's non-origin path before opening any directories.
        #if os(iOS) && !targetEnvironment(macCatalyst)
            guard try freshIOSPaths().acceptsDownloads(locations.downloadsRoot) else {
                throw AudioSnapshotError.unsafeNamespace
            }
        #else
            guard
                equalPath(
                    locations.downloadsRoot,
                    URL.applicationSupportDirectory.appending(path: "Downloads", directoryHint: .isDirectory))
            else { throw AudioSnapshotError.unsafeNamespace }
        #endif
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
        #elseif os(iOS) && !targetEnvironment(macCatalyst)
            return try qualifyIOSOrigin()
        #else
            throw AudioSnapshotError.unsupportedPlatform
        #endif
    }

    /// Attempt eligibility only: no filesystem, protection or installed-Speech attestation.
    /// Physical behavior remains unverified until experimental TestFlight evaluation.
    package static var isNativeIOSAttemptSupported: Bool {
        do {
            try requireNativeIOSApplication()
            return true
        } catch { return false }
    }

    private static func requireNativeIOSApplication() throws {
        #if os(iOS) && !targetEnvironment(macCatalyst)
            #if targetEnvironment(simulator)
                let isSimulator = true
            #else
                let isSimulator = false
            #endif
            // Keep the native qualification body typechecked in simulator compilations too.
            let process = ProcessInfo.processInfo
            guard !isSimulator, !process.isiOSAppOnVision, !process.isiOSAppOnMac,
                !process.isMacCatalystApp
            else { throw AudioSnapshotError.unsupportedPlatform }
            let bundle = Bundle.main
            try requireIOSApplicationBundle(
                url: bundle.bundleURL, identifier: bundle.bundleIdentifier, info: bundle.infoDictionary ?? [:])
        #else
            throw AudioSnapshotError.unsupportedPlatform
        #endif
    }

    /// Observation policy only. Supplied metadata cannot mint an origin or enable an attempt.
    static func requireIOSApplicationBundle(url: URL, identifier: String?, info: [String: Any]) throws {
        guard url.isFileURL, url.pathExtension == "app", let identifier, !identifier.isEmpty,
            info["NSExtension"] == nil,
            info["CFBundlePackageType"] as? String == "APPL",
            info["CFBundleSupportedPlatforms"] as? [String] == ["iPhoneOS"]
        else { throw AudioSnapshotError.unsupportedPlatform }
    }

    #if os(iOS) && !targetEnvironment(macCatalyst)
        private static func freshIOSPaths() throws -> AudioSourceRootPaths {
            try .ios(
                home: URL(filePath: NSHomeDirectory(), directoryHint: .isDirectory),
                support: .applicationSupportDirectory, caches: .cachesDirectory)
        }

        private static func qualifyIOSOrigin() throws -> AudioSourceRoot {
            try requireNativeIOSApplication()
            // Cooperative platform assumption: an installed signed native app's OS sandbox and
            // private-directory APIs. Bundle/path/UID checks are NOT independent attestation.
            let paths = try freshIOSPaths()
            let home = try openIOSHome(paths: paths)
            defer { close(home) }
            let ancestry = try AudioSourceRootAncestry(dataDirectory: paths.home)
            try ancestry.validateDataPin(home)
            let root = AudioSourceRoot(
                url: paths.support, fd: ancestry.supportFD, ancestry: ancestry, paths: paths)
            try root.validateIdentity()
            try root.validateIOSHomeAssociation()
            return root
        }

        /// Only fresh trusted OS URLs reach this bracket; canonical traversal follows NO symlinks.
        private static func openIOSHome(paths: AudioSourceRootPaths) throws -> Int32 {
            let flags = O_SEARCH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
            let before = open(paths.osHome.path, flags)
            guard before >= 0 else { throw AudioSnapshotError.system("open OS home", errno) }
            defer { close(before) }
            let canonical = try AudioSnapshotNamespace.openDirectory(paths.home, searchOnly: true)
            var transferred = false
            defer { if !transferred { close(canonical) } }
            let after = open(paths.osHome.path, flags)
            guard after >= 0 else { throw AudioSnapshotError.system("reopen OS home", errno) }
            defer { close(after) }
            let pinned = try AudioSnapshotNamespace.checkDirectory(canonical)
            for fd in [before, after] {
                let actual = try AudioSnapshotNamespace.checkDirectory(fd)
                guard actual.st_dev == pinned.st_dev, actual.st_ino == pinned.st_ino,
                    actual.st_uid == pinned.st_uid, actual.st_mode == pinned.st_mode
                else { throw AudioSnapshotError.unsafeNamespace }
            }
            transferred = true
            return canonical
        }

        /// Raw-home bracket reruns at origin mint and cache-capability mint, not every use.
        private func validateIOSHomeAssociation() throws {
            guard let paths, let ancestry, try Self.freshIOSPaths() == paths else {
                throw AudioSnapshotError.unsafeNamespace
            }
            let home = try Self.openIOSHome(paths: paths)
            defer { close(home) }
            try ancestry.validateDataPin(home)
        }
    #endif

    /// Reopen with kernel-enforced no-symlink traversal; compare the name to the pinned descriptor.
    /// All filesystem work stays outside namespace/provider leaf mutexes.
    func validate(locations: DownloadLocations) throws {
        try validateDownloadsURL(locations.downloadsRoot)
    }

    fileprivate func validateDownloadsURL(_ downloadsURL: URL) throws {
        if let origin { try origin.validateIdentity() }
        try validateIdentity()
        if let paths {
            guard paths.acceptsDownloads(downloadsURL) else { throw AudioSnapshotError.unsafeNamespace }
            let downloads = try privateRelativeDownloads(supportFD: fd)
            defer { close(downloads) }
            try validateIdentity()
            let reopened = try privateRelativeDownloads(supportFD: fd, matching: downloads)
            close(reopened)
            return
        }
        guard Self.equalPath(downloadsURL, url.appending(path: "Downloads", directoryHint: .isDirectory))
        else { throw AudioSnapshotError.unsafeNamespace }
        let downloads = try AudioSnapshotNamespace.openDirectory(downloadsURL)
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
        let downloads = try privateRelativeDownloads(
            supportFD: fd, matching: sourceFD, mismatch: .unsafeNamespace)
        close(downloads)
    }

    private func validateIdentity() throws {
        try ancestry?.validate()
        try validateIdentityPins()
    }

    fileprivate func validateIdentityPins() throws {
        #if os(iOS) && !targetEnvironment(macCatalyst)
            if let paths {
                guard try Self.freshIOSPaths() == paths else { throw AudioSnapshotError.unsafeNamespace }
            }
        #endif
        try origin?.validateIdentityPins()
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
        #if os(iOS) && !targetEnvironment(macCatalyst)
            guard let paths else { throw AudioSnapshotError.unsafeNamespace }
            let fresh = try Self.freshIOSPaths()
            guard fresh == paths,
                Self.equalPath(fresh.osCaches, paths.osCaches), Self.equalPath(fresh.caches, ancestry.cachesURL)
            else { throw AudioSnapshotError.unsafeNamespace }
            try validateIOSHomeAssociation()
        #else
            guard Self.equalPath(URL.cachesDirectory, ancestry.cachesURL) else {
                throw AudioSnapshotError.unsafeNamespace
            }
        #endif
        return try AudioSnapshotCacheRoot(source: self, ancestry: ancestry)
    }

    func validateTestChild() throws {
        guard let origin else { throw AudioSnapshotError.unsafeNamespace }
        try origin.validateIdentity()
        try validateTestChildPins()
    }

    fileprivate func validateTestChildPins() throws {
        guard let origin, let testMarker else { throw AudioSnapshotError.unsafeNamespace }
        let name = url.lastPathComponent
        let prefix = "AudioSourceQualification-"
        guard name.hasPrefix(prefix), let id = UUID(uuidString: String(name.dropFirst(prefix.count))),
            name == prefix + id.uuidString,
            Self.equalPath(url, origin.url.appending(path: name, directoryHint: .isDirectory))
        else { throw AudioSnapshotError.unsafeNamespace }
        try validateIdentityPins()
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
        try AudioSourceRoot.requireLocalVolume(pinnedFD: dataFD, at: dataDirectory)
        try validatePins()
    }

    fileprivate func validatePins() throws {
        // Reopen the named chain, not just the retained descriptors. A safe unchanged Support
        // inode cannot hide a replaced Data/Library parent. No directory contents are read.
        let namedData = try AudioSnapshotNamespace.openDirectory(dataDirectory, searchOnly: true)
        defer { close(namedData) }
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

    fileprivate func validateDataPin(_ expectedFD: Int32) throws {
        let expected = try AudioSnapshotNamespace.checkDirectory(expectedFD)
        let pinned = try AudioSnapshotNamespace.checkDirectory(dataFD)
        guard expected.st_dev == pinned.st_dev, expected.st_ino == pinned.st_ino,
            expected.st_uid == pinned.st_uid, expected.st_mode == pinned.st_mode
        else { throw AudioSnapshotError.unsafeNamespace }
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
        try validateCachesPins(cachesFD)
    }

    fileprivate func validateCachesPins(_ cachesFD: Int32) throws {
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
    fileprivate let source: AudioSourceRoot
    fileprivate let ancestry: AudioSourceRootAncestry
    fileprivate let fd: Int32
    fileprivate let origin: AudioSnapshotCacheRoot?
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
        try validatePins()
    }

    fileprivate func validatePins() throws {
        if let origin {
            try origin.validatePins()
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
            try ancestry.validateCachesPins(fd)
        }
    }

    func validateTestChild() throws {
        try validate()
        try validateMarker()
    }

    fileprivate func validateMarker() throws {
        guard origin != nil, let marker else { throw AudioSnapshotError.unsafeNamespace }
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

/// Generated mirrors convey no production authority. Resolve them only after the platform guard.
enum AudioSnapshotFixtureRoots: Sendable {
    case structuralFixture(dataDirectory: URL)
    case pairedFixture(source: AudioSourceRoot, cache: AudioSnapshotCacheRoot)
}

/// Selector arms supply only capabilities and fixed names to the same namespace algorithm.
struct AudioSnapshotRoots: Sendable {
    private enum Selection: Sendable {
        case production(AudioSourceRoot)
        case structural(AudioSourceRootAncestry, data: URL)
        case paired(AudioSourceRoot, AudioSnapshotCacheRoot)
    }
    private let selection: Selection

    init(locations: DownloadLocations, fixture: AudioSnapshotFixtureRoots?) throws {
        #if os(iOS)
            // Mirrors and paired test capabilities must never reach native-iOS filesystem work.
            guard fixture == nil else { throw AudioSnapshotError.unsupportedPlatform }
        #endif
        switch fixture {
        case nil: selection = .production(try AudioSourceRoot.qualify(locations: locations))
        case .some(.structuralFixture(let data)):
            selection = .structural(try AudioSourceRootAncestry(dataDirectory: data), data: data)
        case .some(.pairedFixture(let source, let cache)):
            // Immutable association only: no cache path or marker I/O before acquiring ownership.
            guard let origin = source.origin, cache.origin != nil, cache.source === origin else {
                throw AudioSnapshotError.unsafeNamespace
            }
            selection = .paired(source, cache)
        }
    }

    var supportURL: URL {
        switch selection {
        case .production(let root), .paired(let root, _): return root.url
        case .structural(_, let data): return data.appending(path: "Library/Application Support")
        }
    }

    var namespaceLeaf: String {
        switch selection {
        case .paired: return "snapshots"
        default: return "AudioSourceSets-v2"
        }
    }

    func acquireOwner(
        observer: (@Sendable (AudioSnapshotOwnerEvent) -> Void)? = nil
    ) throws -> AudioSnapshotOwnership {
        switch selection {
        case .production(let root): return try .production(root: root, observer: observer)
        case .paired(let root, _): return try .testFixture(root: root, observer: observer)
        case .structural(let ancestry, _): return try .structuralFixture(ancestry: ancestry, observer: observer)
        }
    }

    func openDestination() throws -> AudioSnapshotDestination {
        switch selection {
        case .production(let root): return .qualified(try root.qualifySnapshotCacheOrigin())
        case .paired(_, let cache): return .qualified(cache)
        case .structural(let ancestry, _):
            return try .structural(ancestry: ancestry)
        }
    }

    func withValidatedScope<T>(_ body: (AudioSnapshotValidationScope) throws -> T) throws -> T {
        let ancestry: AudioSourceRootAncestry
        let source: AudioSourceRoot?
        switch selection {
        case .production(let root), .paired(let root, _):
            guard let chain = root.ancestry ?? root.origin?.ancestry else {
                throw AudioSnapshotError.unsafeNamespace
            }
            ancestry = chain
            source = root
        case .structural(let chain, _):
            ancestry = chain
            source = nil
        }
        try ancestry.validate()  // Exactly one fresh locality query in this synchronous scope.
        let scope = AudioSnapshotValidationScope(ancestry: ancestry, source: source)
        defer { scope.invalidate() }
        return try body(scope)
    }

    /// Independently owned FD. Only a qualified OS-root association may accept the /var alias.
    func openSourceDirectory(_ downloadsURL: URL) throws -> Int32 {
        #if os(iOS)
            guard case .production(let root) = selection else { throw AudioSnapshotError.unsupportedPlatform }
            try root.validateDownloadsURL(downloadsURL)
            return try withValidatedScope { scope in
                try scope.withSupportDescriptor { support in
                    try privateRelativeDownloads(supportFD: support)
                }
            }
        #else
            // Preserve macOS traversal and its original absolute-open error operations.
            return try AudioSnapshotNamespace.openDirectory(downloadsURL)
        #endif
    }

    func validateSource(_ locations: DownloadLocations, sourceFD: Int32) throws {
        #if os(iOS)
            guard case .production(let root) = selection else { throw AudioSnapshotError.unsupportedPlatform }
            try root.validateDownloadsURL(locations.downloadsRoot)
        #else
            let expected = supportURL.appending(path: "Downloads")
            guard locations.downloadsRoot.isFileURL,
                locations.downloadsRoot.path.utf8.elementsEqual(expected.path.utf8)
            else { throw AudioSnapshotError.unsafeNamespace }
        #endif
        try withValidatedScope { scope in
            try scope.validateSource(sourceFD: sourceFD)
        }
    }
}

/// Owned relative open shared with host structural validation; never mints origin authority.
fileprivate func privateRelativeDownloads(
    supportFD: Int32, matching sourceFD: Int32? = nil, mismatch: AudioSnapshotError = .unsafeSource
) throws -> Int32 {
    let fd = openat(supportFD, "Downloads", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw AudioSnapshotError.system("open qualified downloads", errno) }
    do {
        let downloads = try AudioSnapshotNamespace.checkDirectory(fd)
        let support = try AudioSnapshotNamespace.checkDirectory(supportFD)
        guard downloads.st_dev == support.st_dev else { throw mismatch }
        if let sourceFD {
            let source = try AudioSnapshotNamespace.checkDirectory(sourceFD)
            guard source.st_dev == downloads.st_dev, source.st_ino == downloads.st_ino else { throw mismatch }
        }
        return fd
    } catch { close(fd); throw error }
}

/// Pin-only binding shared by all selectors; the scope supplies the validated Support FD.
fileprivate func bindSource(supportFD: Int32, sourceFD: Int32) throws {
    let fd = try privateRelativeDownloads(supportFD: supportFD, matching: sourceFD)
    close(fd)
}

/// Ephemeral composition authority, never retained by a namespace or used after its closure.
/// Expiry is enforced even if an internal caller captures the object. No filesystem result caches.
final class AudioSnapshotValidationScope {
    private let ancestry: AudioSourceRootAncestry
    private let source: AudioSourceRoot?
    private var active = true

    fileprivate init(ancestry: AudioSourceRootAncestry, source: AudioSourceRoot?) {
        self.ancestry = ancestry
        self.source = source
    }

    fileprivate func invalidate() { active = false }

    private func validatePins() throws {
        guard active else { throw AudioSnapshotError.unsafeNamespace }
        try ancestry.validatePins()
        if let source {
            if source.origin != nil { try source.validateTestChildPins() } else { try source.validateIdentityPins() }
        }
    }

    func validateSource(sourceFD: Int32) throws {
        try withSupportDescriptor { supportFD in
            try bindSource(supportFD: supportFD, sourceFD: sourceFD)
        }
    }

    func withSupportDescriptor<T>(_ body: (Int32) throws -> T) throws -> T {
        try validatePins()
        if let source { return try body(source.fd) }
        return try body(ancestry.supportFD)
    }

    func withSupportDescriptor<T>(root: AudioSourceRoot, _ body: (Int32) throws -> T) throws -> T {
        guard source === root else { throw AudioSnapshotError.unsafeNamespace }
        return try withSupportDescriptor(body)
    }

    func withSupportDescriptor<T>(ancestry: AudioSourceRootAncestry, _ body: (Int32) throws -> T) throws -> T {
        guard source == nil, self.ancestry === ancestry else { throw AudioSnapshotError.unsafeNamespace }
        return try withSupportDescriptor(body)
    }

    fileprivate func withCacheDescriptor<T>(
        _ cache: AudioSnapshotCacheRoot, _ body: (Int32) throws -> T
    ) throws -> T {
        try validatePins()
        guard cache.ancestry === ancestry, cache.source === (source?.origin ?? source) else {
            throw AudioSnapshotError.unsafeNamespace
        }
        try cache.validatePins()
        try cache.source.validateSnapshotDevice(AudioSnapshotNamespace.checkDirectory(cache.fd).st_dev)
        if cache.origin != nil { try cache.validateMarker() }
        return try body(cache.fd)
    }

    fileprivate func withCacheDescriptor<T>(
        ancestry: AudioSourceRootAncestry, fd: Int32, _ body: (Int32) throws -> T
    ) throws -> T {
        try validatePins()
        guard source == nil, self.ancestry === ancestry else { throw AudioSnapshotError.unsafeNamespace }
        try ancestry.validateCachesPins(fd)
        return try body(fd)
    }
}

/// Structural descriptors are independently owned; qualified descriptors remain capability-owned.
final class AudioSnapshotDestination: Sendable {
    private enum Parent: Sendable {
        case qualified(AudioSnapshotCacheRoot)
        case structural(AudioSourceRootAncestry, Int32)
    }
    private let parent: Parent
    let url: URL

    private init(parent: Parent, url: URL) {
        self.parent = parent
        self.url = url
    }

    static func qualified(_ cache: AudioSnapshotCacheRoot) -> AudioSnapshotDestination {
        AudioSnapshotDestination(parent: .qualified(cache), url: cache.url)
    }

    static func structural(ancestry: AudioSourceRootAncestry) throws -> AudioSnapshotDestination {
        let fd = try ancestry.openCaches()
        return AudioSnapshotDestination(parent: .structural(ancestry, fd), url: ancestry.cachesURL)
    }

    deinit { if case .structural(_, let fd) = parent { close(fd) } }

    func withDescriptor<T>(in scope: AudioSnapshotValidationScope, _ body: (Int32) throws -> T) throws -> T {
        switch parent {
        case .qualified(let root): return try scope.withCacheDescriptor(root, body)
        case .structural(let ancestry, let fd):
            return try scope.withCacheDescriptor(ancestry: ancestry, fd: fd, body)
        }
    }
}
