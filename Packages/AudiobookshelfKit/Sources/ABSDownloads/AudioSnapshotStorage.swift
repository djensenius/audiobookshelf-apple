import ABSCore
import ABSData
import Darwin
import Foundation
import Synchronization

package enum AudioSnapshotError: Error, Equatable {
    case unsupportedPlatform, unsafeSource, unsafeNamespace, invalidMetadata, limitExceeded
    case capacityUnavailable, busy
    case system(String, Int32)
}

/// A producer-issued immutable capture, NOT playback installation or mapping permission.
/// Retain this entire object for all lazy opens. URLs are historical after revocation; future
/// consumers must check currency at use, not reacquire by key. No public revision constructor.
package final class OwnedAudioSnapshotSet: Sendable {
    package let id: UUID
    package let key: MediaKey
    package let item: LocalLibraryItemDTO
    package let entries: [AudioSnapshotEntry]
    package let logicalBytes: Int64
    fileprivate let namespace: AudioSnapshotNamespace

    fileprivate init(id: UUID, key: MediaKey, capture: AudioSnapshotCapture, namespace: AudioSnapshotNamespace) {
        self.id = id
        self.key = key
        self.item = capture.item
        self.entries = capture.entries
        self.logicalBytes = capture.logicalBytes
        self.namespace = namespace
    }

    package var isRevoked: Bool { namespace.isRevoked(id) }
    func protectPlayback() throws { try namespace.protectPlayback(id) }
    func abandonUnissuedProtection() { namespace.abandonUnissuedProtection(id) }

    /// Revocation denies new use. Unissued captures unlink immediately; an exposed source requires
    /// its matching gate stop acknowledgment (or final owner release) before any reaper can unlink.
    package func revokeAndUnlink() throws { try namespace.revoke(id) }

    // No unlink/user callback here. Final namespace FD closure happens outside its mutex.
    deinit { namespace.released(id) }
}

/// Non-enabling layer A (#896). No production composition invokes this producer yet.
package actor AudioSnapshotStorage {
    package static let maximumTracks = 128
    package static let maximumLogicalBytes: Int64 = 4 * 1024 * 1024 * 1024
    private let namespace: AudioSnapshotNamespace
    private let capacity: any StorageCapacityProviding
    private var capturing = false

    /// Only app-private Application Support is accepted by the package-facing constructor.
    /// iOS remains unsupported until creation-time protection has device validation.
    package init(locations: DownloadLocations) throws {
        let root = try AudioSourceRoot.qualify(locations: locations)
        namespace = try AudioSnapshotNamespace(locations: locations, qualifiedRoot: root)
        capacity = VolumeStorageCapacity(locations: locations)
    }

    /// Internal hosted-test seam accepts only a descriptor-minted origin/child capability.
    init(locations: DownloadLocations, qualifiedRoot: AudioSourceRoot) throws {
        namespace = try AudioSnapshotNamespace(locations: locations, qualifiedRoot: qualifiedRoot)
        capacity = VolumeStorageCapacity(locations: locations)
    }

    /// Generated-fixture injection can force failures, never bypass real platform checks.
    init(
        locations: DownloadLocations, capacity: any StorageCapacityProviding,
        hooks: AudioSnapshotNamespace.Hooks = .init()
    ) throws {
        namespace = try AudioSnapshotNamespace(locations: locations, hooks: hooks)
        self.capacity = capacity
    }

    /// Captures through `manager`, whose gate decides whether a deletion closed the media meanwhile.
    /// Internal: the production binding is the manager's own ``AudioSourceSets`` (#898 adds the
    /// admission route), so no caller can pass an unrelated manager.
    func capture(
        using manager: DownloadManager, key: MediaKey, serverAddress: String, serverUserID: String
    ) async throws -> OwnedAudioSnapshotSet {
        guard !capturing else { throw AudioSnapshotError.busy }
        capturing = true
        defer { capturing = false }
        // Before any suspension, like a playback start: a deletion after this invalidates the capture.
        let admission = manager.sourceGate.admit(key)
        let directory = try namespace.reserve(key: key)
        do {
            // Capacity and namespace preparation occur OUTSIDE manager/store capture exclusion.
            let available: Int64
            do { available = try await capacity.availableCapacity() } catch {
                throw AudioSnapshotError.capacityUnavailable
            }
            guard available >= DownloadManager.storageHeadroom else { throw AudioSnapshotError.capacityUnavailable }
            let namespace = namespace
            let capture = try await manager.captureLocalAudio(
                key: key, serverAddress: serverAddress, serverUserID: serverUserID, namespace: namespace
            ) { item in
                try AudioSnapshotCapture.capture(
                    item: item, key: key, namespace: namespace, directory: directory, capacity: available)
            }
            try Task.checkCancellation()
            let set = OwnedAudioSnapshotSet(id: directory.id, key: key, capture: capture, namespace: namespace)
            guard manager.sourceGate.validate(admission, files: Set(set.entries.map(\.file.relativePath))) else {
                // A deletion closed the media after the hold: nothing was admitted, unlink at once.
                try? set.revokeAndUnlink()
                throw AudioSnapshotError.busy
            }
            return set
        } catch {
            namespace.released(directory.id)
            // A cleanup failure remains in its slot and blocks new admission; it is NOT lost
            // when the primary capture error is rethrown. retryCleanup surfaces it separately.
            try? namespace.reap()
            throw error
        }
    }

    /// Budget bookkeeping only, NOT an engine-installation receipt or account admission.
    package func promoteCandidate(_ set: OwnedAudioSnapshotSet) throws {
        guard set.namespace === namespace else { throw AudioSnapshotError.unsafeNamespace }
        try namespace.promoteCandidate(set.id)
    }
    package func retryCleanup() throws { try namespace.reap() }

    /// Whether `set` was captured into this storage's namespace.
    nonisolated package func owns(_ set: OwnedAudioSnapshotSet) -> Bool { set.namespace === namespace }

    nonisolated func revokeSlots(for closure: LocalAudioSourceGate.Closure) -> AudioSnapshotNamespace.Revocation {
        namespace.revoke(for: closure)
    }
}

/// Immutable descriptors are held until every set releases this owner. Mutable slot state is
/// protected by `state`; a unique operation token serializes filesystem mutation OUTSIDE it.
/// Source traversal/cloning uses independent owned FDs and never changes namespace state.
final class AudioSnapshotNamespace: @unchecked Sendable {
    struct Directory: Sendable {
        let id: UUID
        let fd: Int32
        let url: URL
    }
    struct Hooks: Sendable {
        var beforeCapture: (@Sendable () async throws -> Void)? = nil
        var beforeClone: @Sendable (Int) throws -> Void = { _ in }
        var verifyClone: @Sendable (Int) throws -> Void = { _ in }
        var beforeRemove: @Sendable () throws -> Void = {}
    }
    /// Exact generations revoked by one closure; only its matching stop may authorize unlink.
    struct Revocation: Sendable {
        fileprivate let namespace: AudioSnapshotNamespace
        fileprivate let closure: LocalAudioSourceGate.Closure
        fileprivate let slots: Set<UUID>

        func authorizeUnlink(after stopped: LocalAudioSourceGate.StoppedClosure) {
            guard stopped.matches(closure) else { return }
            namespace.state.withLock { state in
                for id in slots { state.slots[id]?.unlinkAuthorized = true }
            }
        }
    }
    private struct Slot {
        var key: MediaKey?
        var directory: Directory
        var released = false
        var revoked = false
        var unlinked = false
        var unlinkAuthorized = true  // Unissued captures have no engine consumer.
    }
    private struct State {
        var slots: [UUID: Slot] = [:]
        var active: UUID?
        var cleanupFailed = false
        var operation: UUID?
    }
    private let state = Mutex(State())
    private let root: URL
    private let rootFD: Int32
    private let sourceFD: Int32
    private let lockFD: Int32
    private let qualifiedRoot: AudioSourceRoot?
    private let locations: DownloadLocations
    let device: dev_t
    let hooks: Hooks

    init(
        locations: DownloadLocations, hooks: Hooks = .init(), qualifiedRoot: AudioSourceRoot? = nil
    ) throws {
        #if !os(macOS)
            // No post-clone protection repair may be passed off as protected creation.
            throw AudioSnapshotError.unsupportedPlatform
        #else
            self.hooks = hooks
            self.qualifiedRoot = qualifiedRoot
            self.locations = locations
            try qualifiedRoot?.validate(locations: locations)
            let root = locations.downloadsRoot.deletingLastPathComponent().appending(path: "AudioSourceSets")
            self.root = root
            guard !root.pathComponents.contains("Group Containers") else { throw AudioSnapshotError.unsafeNamespace }
            let source = try Self.openDirectory(locations.downloadsRoot)
            var sourceOwned = true
            defer { if sourceOwned { close(source) } }
            let parent = try Self.openDirectory(root.deletingLastPathComponent())
            defer { close(parent) }
            try qualifiedRoot?.validateNamespaceDescriptors(parentFD: parent, sourceFD: source)
            if mkdirat(parent, "AudioSourceSets", 0o700) != 0, errno != EEXIST {
                throw AudioSnapshotError.system("mkdir namespace", errno)
            }
            let fd = openat(parent, "AudioSourceSets", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw AudioSnapshotError.system("open namespace", errno) }
            var rootOwned = true
            defer { if rootOwned { close(fd) } }
            let info = try Self.checkDirectory(fd, privateAccess: true)
            try AudioSourceRoot.checkLocal(fd)
            try AudioSourceRoot.checkLocal(source)
            var sourceInfo = stat()
            guard fstat(source, &sourceInfo) == 0, sourceInfo.st_dev == info.st_dev else {
                throw AudioSnapshotError.system("snapshot volume identity", EXDEV)
            }
            let lock = openat(fd, ".owner", O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, mode_t(0o600))
            guard lock >= 0 else { throw AudioSnapshotError.system("open owner lock", errno) }
            var lockOwned = true
            defer { if lockOwned { close(lock) } }
            let lockInfo = try Self.checkFile(lock)
            guard lockInfo.st_mode & 0o777 == 0o600, flock(lock, LOCK_EX | LOCK_NB) == 0 else {
                throw AudioSnapshotError.busy
            }
            try Self.verifyOwnerLock(rootFD: fd, lockFD: lock)
            // Lock file is never unlinked/replaced, including while reclaiming abandoned sets.
            try Self.verifyBackupExclusion(root: root, fd: fd, establishing: true)
            // All processes using this namespace must hold the SAME exclusive owner lock.
            // A retained set keeps that lock held even when its storage actor is dropped.
            do { try Self.reclaimAbandoned(root: root, rootFD: fd, hooks: hooks) } catch AudioSnapshotError
                .unsafeNamespace
            { throw AudioSnapshotError.system("abandoned namespace policy", EINVAL) }
            rootFD = fd
            sourceFD = source
            lockFD = lock
            device = info.st_dev
            rootOwned = false
            sourceOwned = false
            lockOwned = false
        #endif
    }

    deinit {
        let directories = state.withLock { Array($0.slots.values.map(\.directory)) }
        for directory in directories where directory.fd >= 0 { close(directory.fd) }
        close(sourceFD)
        close(rootFD)
        close(lockFD)
    }

    func reserve(key: MediaKey) throws -> Directory {
        try qualifiedRoot?.validate(locations: locations)
        try verifySourceRoot(locations.downloadsRoot)
        try Self.verifyOwnerLock(rootFD: rootFD, lockFD: lockFD)
        try AudioSourceRoot.checkLocal(rootFD)
        try Self.verifyBackupExclusion(root: root, fd: rootFD, establishing: false)
        try reap()
        let token = UUID()
        let id = UUID()
        let placeholder = Directory(id: id, fd: -1, url: root.appending(path: id.uuidString))
        try state.withLock { state in
            guard state.operation == nil, !state.cleanupFailed, state.slots.count < 2,
                !state.slots.values.contains(where: { $0.revoked || $0.directory.id != state.active })
            else { throw AudioSnapshotError.busy }
            state.operation = token
            state.slots[id] = Slot(key: key, directory: placeholder, released: true)
        }
        var created = false
        var fd: Int32 = -1
        do {
            guard mkdirat(rootFD, id.uuidString, 0o700) == 0 else {
                throw AudioSnapshotError.system("mkdir set", errno)
            }
            created = true
            fd = openat(rootFD, id.uuidString, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw AudioSnapshotError.system("open set", errno) }
            _ = try Self.checkDirectory(fd, privateAccess: true)
            let directory = Directory(id: id, fd: fd, url: placeholder.url)
            state.withLock { state in
                precondition(state.operation == token)
                state.slots[id]?.directory = directory
                state.slots[id]?.released = false
                state.operation = nil
            }
            return directory
        } catch {
            state.withLock { state in
                precondition(state.operation == token)
                if created {
                    state.slots[id]?.directory = Directory(id: id, fd: fd, url: placeholder.url)
                } else {
                    state.slots[id] = nil
                }
                state.operation = nil
            }
            throw error
        }
    }

    /// A handoff must first stop/release ALL old engine/input owners, then reap, then promote.
    /// A retained revoked old owner deliberately blocks promotion, not just new capture.
    func promoteCandidate(_ id: UUID) throws {
        try reap()
        try state.withLock { state in
            guard state.operation == nil, let slot = state.slots[id], !slot.revoked, !slot.released,
                state.active == nil || state.active == id
            else { throw AudioSnapshotError.busy }
            state.active = id
        }
    }

    func isRevoked(_ id: UUID) -> Bool {
        state.withLock { $0.slots[id].map { $0.revoked || $0.released } ?? true }
    }

    func released(_ id: UUID) {
        // Every engine/source/binding retains the set: final destruction proves no consumer remains.
        state.withLock {
            $0.slots[id]?.released = true
            $0.slots[id]?.unlinkAuthorized = true
        }
    }

    func protectPlayback(_ id: UUID) throws {
        try state.withLock { state in
            guard let slot = state.slots[id], !slot.revoked, !slot.released, !slot.unlinked,
                slot.unlinkAuthorized
            else {
                throw AudioSnapshotError.busy
            }
            state.slots[id]?.unlinkAuthorized = false
        }
    }

    /// Only the unique protector whose provider insertion failed may abandon an unissued slot.
    func abandonUnissuedProtection(_ id: UUID) { state.withLock { $0.slots[id]?.unlinkAuthorized = true } }

    /// Revocation denies fresh use; it never authorizes unlink of an exposed playback source.
    func revoke(for closure: LocalAudioSourceGate.Closure) -> Revocation {
        state.withLock { state in
            let ids = Set(
                state.slots.filter {
                    $0.value.key.map { LocalAudioSourceGate.covers(closure.scope.key, $0) } == true
                }.keys)
            for id in ids { state.slots[id]?.revoked = true }
            return Revocation(namespace: self, closure: closure, slots: ids)
        }
    }

    func revoke(_ id: UUID) throws {
        state.withLock { $0.slots[id]?.revoked = true }
        try reap()
    }

    func reap() throws {
        let token = UUID()
        try state.withLock { state in
            guard state.operation == nil else { throw AudioSnapshotError.busy }
            state.operation = token
        }
        do {
            while let slot = state.withLock({ state in
                state.slots.values.first {
                    $0.unlinkAuthorized && ($0.released || $0.revoked) && (!$0.unlinked || $0.released)
                }
            }) {
                // No hooks, filesystem calls, FD closes or consumer destruction under state.
                if !slot.unlinked { try Self.remove(directory: slot.directory, rootFD: rootFD, hooks: hooks) }
                let closeFD = state.withLock { state -> Int32 in
                    precondition(state.operation == token)
                    let id = slot.directory.id
                    state.slots[id]?.unlinked = true
                    if state.slots[id]?.released == true {
                        state.slots[id] = nil
                        if state.active == id { state.active = nil }
                        return slot.directory.fd
                    }
                    return -1
                }
                if closeFD >= 0 { close(closeFD) }
            }
            state.withLock { state in
                precondition(state.operation == token)
                state.cleanupFailed = false
                state.operation = nil
            }
        } catch {
            state.withLock { state in
                precondition(state.operation == token)
                state.cleanupFailed = true
                state.operation = nil
            }
            throw error
        }
    }

    private static func verifyOwnerLock(rootFD: Int32, lockFD: Int32) throws {
        let pinned = try checkFile(lockFD)
        var named = stat()
        guard fstatat(rootFD, ".owner", &named, AT_SYMLINK_NOFOLLOW) == 0,
            named.st_dev == pinned.st_dev, named.st_ino == pinned.st_ino,
            named.st_mode & 0o777 == 0o600
        else { throw AudioSnapshotError.unsafeNamespace }
    }

    private static func reclaimAbandoned(root: URL, rootFD: Int32, hooks: Hooks) throws {
        let scan = openat(rootFD, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard scan >= 0 else { throw AudioSnapshotError.system("open cleanup listing", errno) }
        guard let stream = fdopendir(scan) else { close(scan); throw AudioSnapshotError.unsafeNamespace }
        defer { closedir(stream) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw AudioSnapshotError.system("read cleanup listing", errno) }
                break
            }
            let name = withUnsafePointer(to: entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
            }
            if name == "." || name == ".." { continue }
            guard names.count < 3 else { throw AudioSnapshotError.unsafeNamespace }
            names.append(name)
        }
        for name in names where name != ".owner" {
            guard let id = UUID(uuidString: name), id.uuidString == name else {
                throw AudioSnapshotError.unsafeNamespace
            }
            let fd = openat(rootFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw AudioSnapshotError.unsafeNamespace }
            defer { close(fd) }
            _ = try Self.checkDirectory(fd, privateAccess: true)
            try remove(
                directory: Directory(id: id, fd: fd, url: root.appending(path: name)), rootFD: rootFD, hooks: hooks)
        }
    }

    private static func remove(directory: Directory, rootFD: Int32, hooks: Hooks) throws {
        try hooks.beforeRemove()
        let fd =
            directory.fd >= 0
            ? directory.fd : openat(rootFD, directory.id.uuidString, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw AudioSnapshotError.system("reopen cleanup", errno) }
        defer { if directory.fd < 0 { close(fd) } }
        _ = try Self.checkDirectory(fd, privateAccess: true)
        for index in 0..<AudioSnapshotStorage.maximumTracks {
            let name = String(index)
            var info = stat()
            if fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
                if errno == ENOENT { continue }
                throw AudioSnapshotError.system("stat cleanup", errno)
            }
            guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid() else {
                throw AudioSnapshotError.unsafeNamespace
            }
            guard unlinkat(fd, name, 0) == 0 else { throw AudioSnapshotError.system("unlink clone", errno) }
        }
        if unlinkat(rootFD, directory.id.uuidString, AT_REMOVEDIR) != 0, errno != ENOENT {
            throw AudioSnapshotError.system("remove set", errno)
        }
    }

    func verifySourceRoot(_ url: URL) throws {
        let fd = try Self.openDirectory(url)
        defer { close(fd) }
        var actual = stat()
        var expected = stat()
        guard fstat(fd, &actual) == 0, fstat(sourceFD, &expected) == 0,
            actual.st_dev == expected.st_dev, actual.st_ino == expected.st_ino
        else { throw AudioSnapshotError.unsafeSource }
    }

    func verifyDestination(_ directory: Directory) throws {
        // Capture may have suspended for capacity/item exclusion since reserve. Recheck before
        // the first clone and publication; no root/gate mutex is acquired by these FD checks.
        try qualifiedRoot?.validate(locations: locations)
        try verifySourceRoot(locations.downloadsRoot)
        try Self.verifyOwnerLock(rootFD: rootFD, lockFD: lockFD)
        let expected = try Self.checkDirectory(directory.fd, privateAccess: true)
        var named = stat()
        guard fstatat(rootFD, directory.id.uuidString, &named, AT_SYMLINK_NOFOLLOW) == 0,
            named.st_ino == expected.st_ino, named.st_dev == expected.st_dev
        else { throw AudioSnapshotError.unsafeNamespace }
        try Self.verifyBackupExclusion(root: root, fd: rootFD, establishing: false)
    }

    /// Foundation's backup API is PATH-based, not FD-atomic. Bracket it with pinned-identity
    /// checks; cooperating owners must NEVER rename/replace this private ancestry. This does
    /// not defend against an adversarial same-UID path swap-and-restore inside the bracket.
    private static func verifyBackupExclusion(root: URL, fd: Int32, establishing: Bool) throws {
        func checkIdentity() throws {
            let reopened = try openDirectory(root)
            defer { close(reopened) }
            let actual = try checkDirectory(reopened, privateAccess: true)
            let pinned = try checkDirectory(fd, privateAccess: true)
            guard actual.st_dev == pinned.st_dev, actual.st_ino == pinned.st_ino else {
                throw AudioSnapshotError.system("backup root identity", ESTALE)
            }
        }
        try checkIdentity()
        if establishing {
            var url = root
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try url.setResourceValues(values)
        }
        guard
            try URL(filePath: root.path).resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
                == true
        else {
            throw AudioSnapshotError.system("backup exclusion readback", ENOTSUP)
        }
        try checkIdentity()
    }

    func openSource(_ path: String) throws -> Int32 {
        let components = path.utf8.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false)
        guard !components.isEmpty,
            components.allSatisfy({
                !$0.isEmpty && !$0.elementsEqual([46]) && !$0.elementsEqual([46, 46]) && !$0.contains(0)
            })
        else {
            throw AudioSnapshotError.unsafeSource
        }
        var directory = dup(sourceFD)
        guard directory >= 0 else { throw AudioSnapshotError.system("dup root", errno) }
        defer { close(directory) }
        for component in components.dropLast() {
            let fd = openat(
                directory, String(decoding: component, as: UTF8.self), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw AudioSnapshotError.unsafeSource }
            close(directory)
            directory = fd
            _ = try Self.checkDirectory(fd)
        }
        let fd = openat(
            directory, String(decoding: components.last!, as: UTF8.self), O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        )
        guard fd >= 0 else { throw AudioSnapshotError.unsafeSource }
        return fd
    }

    static func openDirectory(_ url: URL, searchOnly: Bool = false) throws -> Int32 {
        guard url.isFileURL, url.query == nil, url.fragment == nil, url.host == nil || url.host == "",
            !url.path.utf8.contains(0), url.path.hasPrefix("/")
        else { throw AudioSnapshotError.system("directory URL policy", EINVAL) }
        guard
            url.path.utf8.split(separator: UInt8(ascii: "/")).allSatisfy({
                !$0.elementsEqual([46]) && !$0.elementsEqual([46, 46])
            })
        else { throw AudioSnapshotError.unsafeNamespace }
        // One kernel traversal rejects symlinks anywhere, without opening ancestor contents.
        // Both flags are public in supported macOS/iOS SDKs. Search-only ancestors
        // permit relative descent and metadata checks without reading their contents.
        let access = searchOnly ? O_SEARCH : O_RDONLY
        let fd = open(url.path, access | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw AudioSnapshotError.system("open directory", errno) }
        do {
            _ = try checkDirectory(fd)
            return fd
        } catch { close(fd); throw error }
    }

    @discardableResult static func checkDirectory(_ fd: Int32, privateAccess: Bool = false) throws -> stat {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw AudioSnapshotError.system("fstat directory", errno) }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else {
            throw AudioSnapshotError.system("directory owner or write policy", EACCES)
        }
        guard !privateAccess || info.st_mode & 0o777 == 0o700 else {
            throw AudioSnapshotError.system("private directory access policy", EACCES)
        }
        try checkACL(fd)
        return info
    }

    static func checkFile(_ fd: Int32) throws -> stat {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
            info.st_uid == geteuid(), info.st_nlink == 1, info.st_mode & 0o7022 == 0
        else { throw AudioSnapshotError.unsafeSource }
        try checkACL(fd)
        return info
    }

    private static func checkACL(_ fd: Int32) throws {
        #if os(macOS)
            guard let acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) else {
                // Darwin represents an absent extended ACL as NULL/ENOENT on supported filesystems.
                guard errno == ENOENT else { throw AudioSnapshotError.unsafeSource }
                return
            }
            defer { acl_free(UnsafeMutableRawPointer(acl)) }
            var entry: acl_entry_t?
            guard acl_get_entry(acl, Int32(ACL_FIRST_ENTRY.rawValue), &entry) == -1, errno == EINVAL else {
                throw AudioSnapshotError.unsafeSource
            }
        #else
            throw AudioSnapshotError.unsupportedPlatform
        #endif
    }
}
