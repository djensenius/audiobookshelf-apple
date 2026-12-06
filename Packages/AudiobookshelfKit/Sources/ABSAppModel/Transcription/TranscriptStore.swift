import CryptoKit
import Darwin
import Foundation

/// Private, opaque transcript bytes. The caller supplies stable account, item and episode
/// identities, an immutable source, and the authority to use them; hashes are path components,
/// not authentication or encryption. Use a private application container, never an App Group.
/// The root is excluded from backup; on iOS it uses complete-until-first-authentication file
/// protection inherited by new files. On macOS the store relies on container and file
/// permissions and does not provide encryption. A caller-selected root must be a local
/// filesystem directory whose rename has POSIX atomic replacement semantics.
///
/// One owner must serialize *all* operations (including callbacks) and own the only instance
/// accessing this root. No other process, session, or code may mutate it concurrently. This
/// type does not coordinate processes, validate credentials, implement logout, or recover
/// abandoned staging files after a crash. In particular it never sweeps staging files.
///
/// A completed replacement is published with a same-directory POSIX rename, so readers see
/// the old or the new file, not staging. This is atomic visibility, not durable storage:
/// neither file nor directory is synced, and power loss can lose even a successful commit.
/// Cancellation checks cannot close the race between the final check and rename. Integration
/// must coordinate cancellation and session authority with publication.
/// The caller must handle deletion failures, hide old results on logout and retry separately.
public struct TranscriptStore {
    public struct Scope: Sendable {
        public let account: String
        public let item: String
        public let episode: String?

        public init(account: String, item: String, episode: String? = nil) {
            self.account = account
            self.item = item
            self.episode = episode
        }
    }

    public enum Disposition {
        case complete
        case abandon
    }

    public enum StoreError: Error {
        case invalidChunkBound
        case chunkTooLarge
        case writerClosed
        /// Both the original failure and the failure to remove its staging file.
        case cleanupFailed(original: any Error, cleanup: any Error)
    }

    private let root: URL

    /// `root` must be a trusted private directory owned exclusively by the caller.
    public init(root: URL = URL.applicationSupportDirectory.appending(path: "Transcripts", directoryHint: .isDirectory))
    {
        self.root = root
    }

    /// Writes only chunks no larger than `maxChunkBytes`. Returning `.complete` is the
    /// explicit commit; throwing or returning `.abandon` preserves any previous result.
    /// A caught append error still prevents commit. No total-size limit or eviction is imposed.
    /// The producer is synchronous and cannot await an async stream; an integration needs a
    /// bounded bridge or a separately designed async transaction, not whole-book buffering.
    public func replace(
        _ scope: Scope, maxChunkBytes: Int, _ produce: (Writer) throws -> Disposition
    ) throws {
        guard maxChunkBytes > 0 else { throw StoreError.invalidChunkBound }
        try Task.checkCancellation()
        _ = try withAccount(scope.account, create: true) { directory in
            let staging = ".staging-\(UUID().uuidString)"
            let fd = openat(directory, staging, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
            guard fd >= 0 else { throw Self.failure() }
            let writer = Writer(fd: fd, maxChunkBytes: maxChunkBytes)
            do {
                try Task.checkCancellation()
                let disposition = try produce(writer)
                try Task.checkCancellation()
                try writer.finish()
                switch disposition {
                case .complete:
                    let name = Self.name(scope)
                    try Task.checkCancellation()
                    guard renameat(directory, staging, directory, name) == 0 else {
                        throw Self.failure()
                    }
                case .abandon:
                    guard unlinkat(directory, staging, 0) == 0 else { throw Self.failure() }
                }
            } catch {
                var original = error
                do {
                    try writer.invalidate()
                } catch {
                    original = StoreError.cleanupFailed(original: original, cleanup: error)
                }
                if unlinkat(directory, staging, 0) != 0, errno != ENOENT {
                    throw StoreError.cleanupFailed(original: original, cleanup: Self.failure())
                }
                throw original
            }
        }
    }

    /// Returns false only when the completed object is absent. Calls `consume` with chunks
    /// bounded by `maxChunkBytes` and an internal 64 KiB buffer; errors, including errors from
    /// the consumer, are propagated. The buffer limit does not truncate the result.
    /// Cancellation is cooperative: it cannot interrupt a blocking read or callback, nor make
    /// cancellation or session authority atomic with delivering a chunk.
    @discardableResult
    public func read(
        _ scope: Scope, maxChunkBytes: Int, _ consume: (Data) throws -> Void
    ) throws -> Bool {
        guard maxChunkBytes > 0 else { throw StoreError.invalidChunkBound }
        try Task.checkCancellation()
        return try withAccount(scope.account, create: false) { directory in
            let fd = openat(directory, Self.name(scope), O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            if fd < 0 {
                if errno == ENOENT { return false }
                throw Self.failure()
            }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0 else { throw Self.failure() }
            guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { throw POSIXError(.EINVAL) }
            var buffer = [UInt8](repeating: 0, count: min(maxChunkBytes, 64 * 1024))
            while true {
                try Task.checkCancellation()
                let count = Darwin.read(fd, &buffer, buffer.count)
                if count < 0, errno == EINTR { continue }
                guard count >= 0 else { throw Self.failure() }
                try Task.checkCancellation()
                if count == 0 { return true }
                try consume(Data(buffer.prefix(count)))
            }
        } ?? false
    }

    /// Deletes one completed result, leaving all others and any staging data untouched.
    public func delete(_ scope: Scope) throws {
        _ = try withAccount(scope.account, create: false) { directory in
            if unlinkat(directory, Self.name(scope), 0) != 0, errno != ENOENT { throw Self.failure() }
        }
    }

    /// Deletes the account's directory, including staging files. The caller must first stop
    /// all users of this store; this operation alone does not implement logout or retry.
    public func deleteAccount(_ account: String) throws {
        let accountURL = root.appending(path: Self.digest(account), directoryHint: .isDirectory)
        // Verify both components without following links before recursive deletion. The
        // exclusive-owner requirement rules out concurrent replacement of these paths.
        guard try withAccount(account, create: false, { _ in true }) != nil else { return }
        try FileManager.default.removeItem(at: accountURL)
    }

    public final class Writer {
        private var fd: Int32
        private let maxChunkBytes: Int
        private var failure: (any Error)?

        fileprivate init(fd: Int32, maxChunkBytes: Int) {
            self.fd = fd
            self.maxChunkBytes = maxChunkBytes
        }

        public func append(_ bytes: Data) throws {
            guard fd >= 0 else { throw StoreError.writerClosed }
            if let failure { throw failure }
            do {
                try Task.checkCancellation()
                guard bytes.count <= maxChunkBytes else { throw StoreError.chunkTooLarge }
                try bytes.withUnsafeBytes { buffer in
                    var offset = 0
                    while offset < buffer.count {
                        try Task.checkCancellation()
                        let count = Darwin.write(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                        if count < 0, errno == EINTR { continue }
                        guard count > 0 else { throw count == 0 ? POSIXError(.EIO) : TranscriptStore.failure() }
                        offset += count
                    }
                }
            } catch {
                failure = error
                throw error
            }
        }

        fileprivate func finish() throws {
            if let failure { throw failure }
            let descriptor = fd
            fd = -1
            guard close(descriptor) == 0 else { throw TranscriptStore.failure() }
        }

        fileprivate func invalidate() throws {
            if fd >= 0 {
                let descriptor = fd
                fd = -1
                guard close(descriptor) == 0 else { throw TranscriptStore.failure() }
            }
        }
    }

    private func withAccount<T>(
        _ account: String, create: Bool, _ body: (Int32) throws -> T
    ) throws -> T? {
        if create {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }
        let rootFD = open(root.path(percentEncoded: false), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if rootFD < 0 {
            if !create, errno == ENOENT { return nil }
            throw Self.failure()
        }
        defer { close(rootFD) }
        if create {
            guard fchmod(rootFD, mode_t(0o700)) == 0 else { throw Self.failure() }
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var directory = root
            try directory.setResourceValues(values)
            #if os(iOS)
                try FileManager.default.setAttributes(
                    [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                    ofItemAtPath: root.path(percentEncoded: false))
            #endif
        }
        let name = Self.digest(account)
        if create, mkdirat(rootFD, name, mode_t(0o700)) != 0, errno != EEXIST { throw Self.failure() }
        let accountFD = openat(rootFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if accountFD < 0 {
            if !create, errno == ENOENT { return nil }
            throw Self.failure()
        }
        defer { close(accountFD) }
        if create, fchmod(accountFD, mode_t(0o700)) != 0 { throw Self.failure() }
        return try body(accountFD)
    }

    private static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func name(_ scope: Scope) -> String {
        let item = digest(scope.item)
        if let episode = scope.episode { return "episode-\(item)-\(digest(episode))" }
        return "item-\(item)"
    }

    private static func failure() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
