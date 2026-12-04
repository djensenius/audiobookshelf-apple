import ABSCore
import Darwin
import Foundation

/// Descriptor-relative cover publication. Only the configured application-support URL is
/// trusted; Downloads itself and every stored path component are opened without following links.
struct DownloadedCoverPublisher: Sendable {
    struct Destination: Sendable {
        var locations: DownloadLocations
        var relativePath: String
    }

    static let stagingPrefix = ".cover-publication-"
    /// Synchronous seams for partial-copy and commit-failure tests. Descriptors are borrowed.
    var copy: @Sendable (Int32, Int32) throws -> Void = Self.copyBytes
    var commit: @Sendable (Int32, String, Int32, String) throws -> Void = {
        guard renameat($0, $1, $2, $3) == 0 else { throw failure() }
    }

    func publish(at source: URL, to destination: Destination) throws {
        _ = try destination.locations.fileURL(forRelativePath: destination.relativePath)
        let components = destination.relativePath.unicodeScalars.split(separator: "/")
            .map { String(String.UnicodeScalarView($0)) }
        guard !destination.relativePath.utf8.contains(0), let name = components.last else {
            throw DownloadLocations.PathError.invalidRelativePath(destination.relativePath)
        }
        try Self.withRoot(destination.locations, create: true) { root in
            // Staging is outside item/connection folders: account and item cleanup may
            // recursively delete those while a URLSession completion is still copying.
            let staging = Self.stagingPrefix + UUID().uuidString + ".partial"
            let file = openat(
                root, staging, O_WRONLY | O_CREAT | O_EXCL | O_EXLOCK | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC,
                mode_t(0o600))
            guard file >= 0 else { throw Self.failure() }
            defer { close(file) }
            defer {
                if unlinkat(root, staging, 0) != 0, errno != ENOENT {
                    Log.downloads.error("Couldn't clean up cover staging: \(errno, privacy: .public)")
                }
            }
            // prepare() gives Downloads class C. Copy that class by descriptor rather than
            // reopening a pathname that could have changed into a symlink.
            let protection = fcntl(root, F_GETPROTECTIONCLASS)
            if protection < 0 || fcntl(file, F_SETPROTECTIONCLASS, protection) != 0 {
                Log.downloads.error("Couldn't set cover file protection: \(errno, privacy: .public)")
            }
            let input = open(source.path(percentEncoded: false), O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
            guard input >= 0 else { throw Self.failure() }
            defer { close(input) }
            var info = stat()
            guard fstat(input, &info) == 0 else { throw Self.failure() }
            guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { throw POSIXError(.EINVAL) }
            try copy(input, file)
            // Create/open destination directories only after the slow copy: cleanup can
            // remove an unreferenced item's folders while this callback is still running.
            try Self.withParent(root: root, components: components.dropLast()) { parent in
                // Both paths are single names relative to pinned directories. A swapped
                // parent symlink cannot redirect either the commit or deferred cleanup.
                try commit(root, staging, parent, name)
            }
        }
        // URLSession still owns the input and removes it when the synchronous callback returns.
    }

    static func isStagingPath(_ path: String) -> Bool {
        guard path.hasPrefix(stagingPrefix), path.hasSuffix(".partial"),
            !path.utf8.contains(47)
        else { return false }
        let identifier = String(path.dropFirst(stagingPrefix.count).dropLast(".partial".count))
        return UUID(uuidString: identifier) != nil
    }

    /// Age is not evidence that a writer died. O_EXLOCK atomically acquires the same
    /// flock(2) lock held by publishers, including publishers in another process.
    static func removeAbandoned(_ path: String, locations: DownloadLocations, before cutoff: Date) -> Bool {
        guard isStagingPath(path) else { return false }
        do {
            return try withRoot(locations, create: false) { root in
                let file = openat(root, path, O_RDONLY | O_EXLOCK | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
                guard file >= 0 else {
                    if errno == ENOENT { return true }
                    if errno == EWOULDBLOCK { return false }
                    throw failure()
                }
                defer { close(file) }
                var info = stat()
                guard fstat(file, &info) == 0 else { throw failure() }
                guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
                    Date(
                        timeIntervalSince1970: Double(info.st_mtimespec.tv_sec)
                            + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000) < cutoff
                else { return false }
                guard unlinkat(root, path, 0) == 0 || errno == ENOENT else { throw failure() }
                return true
            }
        } catch {
            Log.downloads.error(
                "Couldn't clean up abandoned cover staging: \(Log.redact(String(describing: error)), privacy: .public)")
            return false
        }
    }

    private static func withRoot<T>(
        _ locations: DownloadLocations, create: Bool, _ body: (Int32) throws -> T
    ) throws -> T {
        let support = locations.downloadsRoot.deletingLastPathComponent()
        if create {
            // This bootstrap path comes from configuration, never a stored relative path.
            try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        }
        let directory = open(support.path(percentEncoded: false), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw failure() }
        defer { close(directory) }
        let name = locations.downloadsRoot.lastPathComponent
        if create, mkdirat(directory, name, mode_t(0o700)) != 0, errno != EEXIST { throw failure() }
        let root = openat(directory, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { throw failure() }
        defer { close(root) }
        return try body(root)
    }

    private static func withParent<T>(
        root: Int32, components: ArraySlice<String>, _ body: (Int32) throws -> T
    ) throws -> T {
        guard let component = components.first else { return try body(root) }
        if mkdirat(root, component, mode_t(0o700)) != 0, errno != EEXIST { throw failure() }
        let child = openat(root, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard child >= 0 else { throw failure() }
        defer { close(child) }
        return try withParent(root: child, components: components.dropFirst(), body)
    }

    static func copyBytes(_ source: Int32, _ destination: Int32) throws {
        var bytes = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = read(source, &bytes, bytes.count)
            if count == 0 { return }
            if count < 0 {
                if errno == EINTR { continue }
                throw failure()
            }
            try bytes.withUnsafeBytes { buffer in
                var offset = 0
                while offset < count {
                    let written = write(destination, buffer.baseAddress!.advanced(by: offset), count - offset)
                    if written < 0, errno == EINTR { continue }
                    guard written > 0 else { throw failure() }
                    offset += written
                }
            }
        }
    }

    private static func failure() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
