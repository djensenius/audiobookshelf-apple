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
/// The directory must already exist on the source volume. The caller must ensure appropriate
/// protection and backup exclusion for both the directory and the actual clone, including
/// from creation onward, and verify and enforce those properties on the clone before use.
/// Cloning copies source attributes and extended attributes (with system-documented exceptions)
/// and inherits destination ACLs; the directory alone does not establish clone metadata.
/// The caller must also clean abandoned snapshots after crashes, without deleting live snapshots.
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

    /// The caller retains ownership of `sourceFD`; this helper never closes it. `directory`
    /// must be a local file URL without a query, fragment, user information, port, NUL,
    /// encoded separators or dot path components.
    public convenience init(sourceFD: Int32, directory: URL) throws {
        try self.init(sourceFD: sourceFD, directory: directory, remove: Self.unlink)
    }

    init(
        sourceFD: Int32,
        directory: URL,
        clone: (Int32, Int32, String) -> Int32 = { fclonefileat($0, $1, $2, 0) },
        remove: @escaping (Int32, String) throws -> Void = AudioFileSnapshot.unlink
    ) throws {
        var source = stat()
        guard fstat(sourceFD, &source) == 0 else {
            throw SystemError(operation: "fstat", code: errno)
        }
        guard source.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
            throw SystemError(operation: "regular file", code: EINVAL)
        }
        guard directory.isFileURL,
            let components = URLComponents(url: directory, resolvingAgainstBaseURL: true),
            components.query == nil, components.fragment == nil,
            components.user == nil, components.password == nil, components.port == nil,
            components.percentEncodedPath.range(of: "%2f", options: .caseInsensitive) == nil,
            components.host == nil || components.host == "" || components.host?.lowercased() == "localhost"
        else {
            throw SystemError(operation: "directory URL", code: EINVAL)
        }
        // Validate the exact bytes passed to `open`, not Characters: a `/` followed by a
        // combining mark is one Character, which would hide a `.` or `..` component.
        guard !directory.path(percentEncoded: false).utf8.contains(0),
            var path = directory.withUnsafeFileSystemRepresentation({
                $0.map { Array(UnsafeBufferPointer(start: $0, count: strlen($0) + 1)) }
            })
        else {
            throw SystemError(operation: "directory URL", code: EINVAL)
        }
        let slash = CChar(UInt8(ascii: "/"))
        let dot = CChar(UInt8(ascii: "."))
        while path.count > 2 && path[path.count - 2] == slash { path.remove(at: path.count - 2) }
        guard path.first == slash,
            !path.dropLast().split(separator: slash).contains(where: {
                $0.elementsEqual([dot]) || $0.elementsEqual([dot, dot])
            })
        else {
            throw SystemError(operation: "directory URL", code: EINVAL)
        }
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw SystemError(operation: "open directory", code: errno) }

        let name = "audio-snapshot-\(UUID().uuidString)"
        guard clone(sourceFD, fd, name) == 0 else {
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
