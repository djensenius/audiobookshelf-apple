import Darwin
import Dispatch
import Foundation

/// Mechanism errors only; these do not change snapshot admission or confer namespace authority.
enum AudioTrackCopyError: Error, Equatable {
    case unsafeFile, protectionUnavailable, invalidLength, noProgress, unexpectedEOF, sourceGrew
    case capacityDeclined(Int32)
    case system(String, Int32)
}

protocol AudioProtectedTrackFileSystem {
    func createEmpty(at url: URL) throws
    func protectionClass(at url: URL) throws -> FileProtectionType?
}

#if os(iOS) && !targetEnvironment(macCatalyst)
    struct FoundationAudioProtectedTrackFileSystem: AudioProtectedTrackFileSystem {
        func createEmpty(at url: URL) throws {
            try Data().write(
                to: url,
                options: [
                    .withoutOverwriting, .completeFileProtectionUntilFirstUserAuthentication,
                ])
        }

        func protectionClass(at url: URL) throws -> FileProtectionType? {
            // Deliberately uncached: no URL resource-value cache participates in this decision.
            try FileManager.default.attributesOfItem(atPath: url.path)[.protectionKey] as? FileProtectionType
        }
    }
#endif

/// Unwired mechanism, NOT iOS origin/ACL qualification. The caller must exclusively own a
/// stable parent/path throughout creation, copying and finish, and retain recorded creation
/// facts for cleanup. A growing creation identity is NOT a sealed snapshot identity.
/// Before any live caller: size-agnostic creating-slot ownership plus resealing, real iOS
/// origin/ACL qualification, a shared publish/store/delete lease across managers, counted
/// consumer drain ACKs, cheap revocation probes, capacity reservation and device qualification
/// remain hard integration gates. The existing macOS clone path is unchanged; no fallback.
/// Never call inside LocalItemStore.captureLocalAudio's perform closure, a holdingItem body,
/// on the store executor or on MainActor. No cancellation can interrupt a blocked syscall.
enum AudioProtectedTrackCopy {
    static func create(
        parentFD: Int32, parentURL: URL, device: dev_t, leaf: Int,
        fileSystem: any AudioProtectedTrackFileSystem,
        record: (CapturedFileIdentity) throws -> Void
    ) throws -> AudioProtectedTrackWriter {
        dispatchPrecondition(condition: .notOnQueue(.main))
        guard (0..<AudioSnapshotStorage.maximumTracks).contains(leaf) else { throw AudioTrackCopyError.unsafeFile }
        let parent = try checkProtectedParent(parentFD, url: parentURL, device: device)
        let name = String(leaf)
        var absent = stat()
        guard fstatat(parentFD, name, &absent, AT_SYMLINK_NOFOLLOW) != 0 else {
            throw AudioTrackCopyError.unsafeFile
        }
        guard errno == ENOENT else { throw AudioTrackCopyError.system("precheck protected leaf", errno) }
        let url = parentURL.appending(path: name)
        try fileSystem.createEmpty(at: url)
        // Record immediately, including nodes which subsequently fail type/size/class checks.
        let created = try protectedNamedStat(parentFD, name: name)
        let identity = CapturedFileIdentity(name: name, info: created)
        try record(identity)
        guard created.st_dev == device else { throw AudioTrackCopyError.unsafeFile }
        try checkProtectedFile(created, identity: identity, length: 0)
        try checkProtectedListing(parentFD, leaf: leaf)
        let fd = openat(parentFD, name, O_WRONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw AudioTrackCopyError.system("open protected payload", errno) }
        var transferred = false
        defer { if !transferred { close(fd) } }
        try verifyProtectedClass(
            fd: fd, parentFD: parentFD, url: url, identity: identity, length: 0, fileSystem: fileSystem)
        let currentParent = try checkProtectedParent(parentFD, url: parentURL, device: device)
        guard currentParent.st_ino == parent.st_ino else { throw AudioTrackCopyError.unsafeFile }
        try checkProtectedListing(parentFD, leaf: leaf)
        // Finish may outlive this call: own a checked duplicate, never a borrowed parent FD.
        let ownedParent = fcntl(parentFD, F_DUPFD_CLOEXEC, 0)
        guard ownedParent >= 0 else { throw AudioTrackCopyError.system("dup protected parent", errno) }
        var duplicate = stat()
        guard fstat(ownedParent, &duplicate) == 0,
            duplicate.st_dev == parent.st_dev, duplicate.st_ino == parent.st_ino
        else {
            close(ownedParent)
            throw AudioTrackCopyError.unsafeFile
        }
        transferred = true
        return AudioProtectedTrackWriter(
            descriptor: fd, parentFD: ownedParent, parentURL: parentURL,
            creation: identity, fileSystem: fileSystem)
    }
}

struct AudioProtectedTrackWriter: ~Copyable {
    /// Borrowed payload FD: never close it or retain it past this writer's finish or deinit.
    private(set) var descriptor: Int32
    private let parentFD: Int32
    private let parentURL: URL
    private let creation: CapturedFileIdentity
    private let fileSystem: any AudioProtectedTrackFileSystem

    fileprivate init(
        descriptor: Int32, parentFD: Int32, parentURL: URL,
        creation: CapturedFileIdentity, fileSystem: any AudioProtectedTrackFileSystem
    ) {
        self.descriptor = descriptor
        self.parentFD = parentFD
        self.parentURL = parentURL
        self.creation = creation
        self.fileSystem = fileSystem
    }

    deinit {
        if descriptor >= 0 { close(descriptor) }
        close(parentFD)
    }

    /// Consumes and closes the payload writer before minting separate sealed facts.
    /// Same exclusive parent/path preconditions as create; no durability or erase guarantee.
    consuming func finish(length: Int64) throws -> CapturedFileIdentity {
        dispatchPrecondition(condition: .notOnQueue(.main))
        let writing = descriptor
        descriptor = -1
        guard close(writing) == 0 else { throw AudioTrackCopyError.system("close protected writer", errno) }
        guard length >= 0, let expected = off_t(exactly: length) else {
            throw AudioTrackCopyError.invalidLength
        }
        _ = try checkProtectedParent(parentFD, url: parentURL, device: creation.device)
        let named = try protectedNamedStat(parentFD, name: creation.name)
        try checkProtectedFile(named, identity: creation, length: expected)
        let reader = openat(parentFD, creation.name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard reader >= 0 else { throw AudioTrackCopyError.system("open protected seal", errno) }
        defer { close(reader) }
        try verifyProtectedClass(
            fd: reader, parentFD: parentFD, url: parentURL.appending(path: creation.name),
            identity: creation, length: expected, fileSystem: fileSystem)
        _ = try checkProtectedParent(parentFD, url: parentURL, device: creation.device)
        let sealed = try protectedNamedStat(parentFD, name: creation.name)
        try checkProtectedFile(sealed, identity: creation, length: expected)
        return CapturedFileIdentity(name: creation.name, info: sealed)
    }
}

// Deliberately file-private and ACL-free: these checks confer NO root/namespace qualification.
// Root, Ownership and Namespace must retain their independent fail-closed iOS ACL gate.
private func checkProtectedParent(_ fd: Int32, url: URL, device: dev_t) throws -> stat {
    guard url.isFileURL, url.query == nil, url.fragment == nil,
        url.host == nil || url.host == "", url.path.hasPrefix("/"), !url.path.utf8.contains(0),
        url.path.split(separator: "/").allSatisfy({ $0 != "." && $0 != ".." })
    else { throw AudioTrackCopyError.unsafeFile }
    var pinned = stat()
    guard fstat(fd, &pinned) == 0, pinned.st_mode & S_IFMT == S_IFDIR,
        pinned.st_uid == geteuid(), pinned.st_mode & 0o7777 == 0o700, pinned.st_dev == device
    else { throw AudioTrackCopyError.unsafeFile }
    let namedFD = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
    guard namedFD >= 0 else { throw AudioTrackCopyError.system("open protected parent", errno) }
    defer { close(namedFD) }
    var named = stat()
    guard fstat(namedFD, &named) == 0, named.st_dev == pinned.st_dev,
        named.st_ino == pinned.st_ino, named.st_mode == pinned.st_mode, named.st_uid == pinned.st_uid
    else { throw AudioTrackCopyError.unsafeFile }
    return pinned
}

private func protectedNamedStat(_ parent: Int32, name: String) throws -> stat {
    var info = stat()
    guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
        throw AudioTrackCopyError.system("stat protected leaf", errno)
    }
    return info
}

private func checkProtectedFile(_ info: stat, identity: CapturedFileIdentity, length: off_t) throws {
    guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_nlink == 1,
        info.st_mode & 0o7022 == 0, info.st_size == length,
        info.st_dev == identity.device, info.st_ino == identity.inode,
        info.st_mode == identity.mode, info.st_uid == identity.owner, info.st_nlink == identity.links
    else { throw AudioTrackCopyError.unsafeFile }
}

private func verifyProtectedClass(
    fd: Int32, parentFD: Int32, url: URL, identity: CapturedFileIdentity, length: off_t,
    fileSystem: any AudioProtectedTrackFileSystem
) throws {
    func bracket() throws {
        var pinned = stat()
        guard fstat(fd, &pinned) == 0 else { throw AudioTrackCopyError.system("fstat protected leaf", errno) }
        try checkProtectedFile(pinned, identity: identity, length: length)
        try checkProtectedFile(
            try protectedNamedStat(parentFD, name: identity.name), identity: identity, length: length)
    }
    try bracket()
    let protection = try fileSystem.protectionClass(at: url)
    try bracket()
    guard protection == .completeUntilFirstUserAuthentication else {
        throw AudioTrackCopyError.protectionUnavailable
    }
}

// The shared listing policy may throw AudioSnapshotError as well as this mechanism's errors.
private func checkProtectedListing(_ parent: Int32, leaf: Int) throws {
    guard Set(try AudioSnapshotNamespace.knownFiles(in: parent)) == Set((0...leaf).map(String.init)) else {
        throw AudioTrackCopyError.unsafeFile
    }
}
