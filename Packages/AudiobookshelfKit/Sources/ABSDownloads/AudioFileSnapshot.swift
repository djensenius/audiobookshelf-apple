import Darwin
import Foundation

/// An explicitly released copy-on-write clone of a caller-opened regular file.
///
/// The caller must safely open the source and keep its descriptor open and synchronized
/// against writes, truncation and closure throughout cloning. This does not establish a
/// coherent multi-file generation or prove that a player reads the same file or bytes;
/// the caller must compare the actual player/source identity. The caller must also prevent
/// mutation or replacement of the snapshot and keep the trusted private directory and its
/// path stable. The caller must serialize access to this instance and its release.
///
/// The directory must already exist on the source volume, have appropriate file protection,
/// and be excluded from backup. The caller is responsible for those properties and for
/// cleaning abandoned snapshots after crashes, without deleting other live snapshots.
/// Cloning has no full-copy fallback. Retained original blocks and later changes can use
/// storage, and release does not guarantee forensic erasure. Dropping this instance closes
/// its directory descriptor but does not release the snapshot.
public final class AudioFileSnapshot {
    public struct SystemError: Error, Equatable {
        public let operation: String
        public let code: Int32
    }

    /// Valid until successful release, provided the caller keeps the directory path stable.
    public let url: URL
    private let directoryFD: Int32
    private let name: String
    private let remove: (Int32, String) throws -> Void
    private var released = false

    /// The caller retains ownership of `sourceFD`; this helper never closes it.
    public convenience init(sourceFD: Int32, directory: URL) throws {
        try self.init(sourceFD: sourceFD, directory: directory, remove: Self.unlink)
    }

    init(sourceFD: Int32, directory: URL, remove: @escaping (Int32, String) throws -> Void) throws {
        var source = stat()
        guard fstat(sourceFD, &source) == 0 else {
            throw SystemError(operation: "fstat", code: errno)
        }
        guard source.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
            throw SystemError(operation: "regular file", code: EINVAL)
        }
        guard directory.isFileURL else {
            throw SystemError(operation: "directory URL", code: EINVAL)
        }
        var path = directory.path(percentEncoded: false)
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        guard path.hasPrefix("/") else {
            throw SystemError(operation: "directory URL", code: EINVAL)
        }
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw SystemError(operation: "open directory", code: errno) }

        let name = "audio-snapshot-\(UUID().uuidString)"
        guard fclonefileat(sourceFD, fd, name, 0) == 0 else {
            let code = errno
            close(fd)
            throw SystemError(operation: "fclonefileat", code: code)
        }
        self.directoryFD = fd
        self.name = name
        self.url = directory.appending(path: name, directoryHint: .notDirectory)
        self.remove = remove
    }

    /// Removes only this snapshot. On failure it remains owned and release can be retried.
    /// Releasing an already released snapshot is a no-op.
    public func release() throws {
        guard !released else { return }
        try remove(directoryFD, name)
        released = true
    }

    deinit {
        close(directoryFD)
    }

    private static func unlink(_ fd: Int32, _ name: String) throws {
        guard unlinkat(fd, name, 0) == 0 else {
            throw SystemError(operation: "unlinkat", code: errno)
        }
    }
}
