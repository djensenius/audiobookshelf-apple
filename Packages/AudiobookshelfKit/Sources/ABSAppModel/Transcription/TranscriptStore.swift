import CryptoKit
import Darwin
import Foundation
import Synchronization

/// Private, opaque transcript bytes. The caller supplies stable account, item and episode
/// identities, an immutable source, and the authority to use them; hashes are path components,
/// not authentication or encryption. Use a private application container, never an App Group.
/// The root is excluded from backup. For writes on iOS, the store requests
/// complete-until-first-authentication file protection on the root, account directory and
/// empty staging file before any producer bytes are written. It does not repair or verify
/// protection on existing result files; device protection remains to be validated. On macOS
/// the store relies on container and file permissions and does not provide encryption. A
/// caller-selected root must be a local filesystem directory whose rename has POSIX atomic
/// replacement semantics.
///
/// One owner must own the only instance accessing this root. This instance rejects overlapping
/// operations, including reentrant callbacks, without queuing them. It does not coordinate
/// separately constructed instances or processes; no other session or code may access this root
/// concurrently. This type does not validate credentials, implement logout, or recover
/// abandoned staging files after a crash. In particular it never sweeps staging files.
/// POSIX I/O is synchronous, including in the async producer transaction; callers must schedule
/// store operations away from the UI executor.
///
/// A completed replacement is published with a same-directory POSIX rename, so readers see
/// the old or the new file, not staging. This is atomic visibility, not durable storage:
/// neither file nor directory is synced, and power loss can lose even a successful commit.
/// Cancellation checks cannot close the race between the final check and rename. Integration
/// must coordinate cancellation and session authority with publication. The #817 credential
/// gate and durable epoch journal remain integration prerequisites.
/// The caller must handle deletion failures, hide old results on logout and retry separately.
public final class TranscriptStore: Sendable {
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

    /// One bounded chunk or an explicit end to a replacement.
    public enum ProducerStep: Sendable {
        case chunk(Data)
        case complete
        case abandon
    }

    public enum StoreError: Error {
        case invalidChunkBound
        case chunkTooLarge
        case busy
        /// Both the original failure and the failure to close or remove its staging file.
        case cleanupFailed(original: any Error, cleanup: any Error)
    }

    private let root: URL
    private let protection: @Sendable (URL) throws -> Void
    private let writeOperation: @Sendable (Int32, UnsafeRawPointer, Int) -> Int
    private let busy = Mutex(false)

    /// `root` must be a trusted private directory owned exclusively by the caller.
    public init(root: URL = URL.applicationSupportDirectory.appending(path: "Transcripts", directoryHint: .isDirectory))
    {
        self.root = root
        self.protection = Self.applyProtection
        self.writeOperation = { Darwin.write($0, $1, $2) }
    }

    init(
        root: URL,
        writeOperation: @escaping @Sendable (Int32, UnsafeRawPointer, Int) -> Int = { Darwin.write($0, $1, $2) },
        protection: @escaping @Sendable (URL) throws -> Void
    ) {
        self.root = root
        self.protection = protection
        self.writeOperation = writeOperation
    }

    /// Requests one step at a time, awaiting the producer between bounded chunks. Returning
    /// `.complete` explicitly commits; throwing, cancellation or `.abandon` preserves the old
    /// result. The producer must supply an immutable source and must not buffer a whole book.
    /// Cancellation is cooperative; a suspended producer must return or throw for cleanup
    /// and gate release to occur.
    /// No total-size limit or eviction is imposed.
    public func replace(
        _ scope: Scope, maxChunkBytes: Int, _ produce: @Sendable () async throws -> ProducerStep
    ) async throws {
        try acquire()
        defer { release() }
        guard maxChunkBytes > 0 else { throw StoreError.invalidChunkBound }
        try Task.checkCancellation()
        guard let directory = try openAccount(scope.account, create: true) else { throw POSIXError(.ENOENT) }
        defer { close(directory) }
        let staging = ".staging-\(UUID().uuidString)"
        let fd = openat(directory, staging, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { throw Self.failure() }
        var descriptor = fd
        do {
            try protection(
                root.appending(path: Self.digest(scope.account), directoryHint: .isDirectory).appending(path: staging))
            while true {
                try Task.checkCancellation()
                let step = try await produce()
                try Task.checkCancellation()
                switch step {
                case .chunk(let bytes):
                    guard bytes.count <= maxChunkBytes else { throw StoreError.chunkTooLarge }
                    try write(bytes, to: descriptor)
                case .complete:
                    let name = Self.name(scope)
                    descriptor = -1
                    guard close(fd) == 0 else { throw Self.failure() }
                    try Task.checkCancellation()
                    guard renameat(directory, staging, directory, name) == 0 else { throw Self.failure() }
                    return
                case .abandon:
                    descriptor = -1
                    guard close(fd) == 0 else { throw Self.failure() }
                    guard unlinkat(directory, staging, 0) == 0 else { throw Self.failure() }
                    return
                }
            }
        } catch {
            var original = error
            if descriptor >= 0, close(descriptor) != 0 {
                original = StoreError.cleanupFailed(original: original, cleanup: Self.failure())
            }
            if unlinkat(directory, staging, 0) != 0, errno != ENOENT {
                throw StoreError.cleanupFailed(original: original, cleanup: Self.failure())
            }
            throw original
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
        try acquire()
        defer { release() }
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
        try acquire()
        defer { release() }
        _ = try withAccount(scope.account, create: false) { directory in
            if unlinkat(directory, Self.name(scope), 0) != 0, errno != ENOENT { throw Self.failure() }
        }
    }

    /// Deletes the account's directory, including staging files. The caller must first stop
    /// all users of this store; this operation alone does not implement logout or retry.
    public func deleteAccount(_ account: String) throws {
        try acquire()
        defer { release() }
        let accountURL = root.appending(path: Self.digest(account), directoryHint: .isDirectory)
        // Verify both components without following links before recursive deletion. The
        // exclusive-owner requirement rules out concurrent replacement of these paths.
        guard try withAccount(account, create: false, { _ in true }) != nil else { return }
        try FileManager.default.removeItem(at: accountURL)
    }

    private func write(_ bytes: Data, to fd: Int32) throws {
        try bytes.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                try Task.checkCancellation()
                let count = writeOperation(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw count == 0 ? POSIXError(.EIO) : Self.failure() }
                offset += count
            }
        }
    }

    private func acquire() throws {
        let acquired = busy.withLock { state in
            guard !state else { return false }
            state = true
            return true
        }
        guard acquired else { throw StoreError.busy }
    }

    private func release() {
        busy.withLock { $0 = false }
    }

    private func withAccount<T>(
        _ account: String, create: Bool, _ body: (Int32) throws -> T
    ) throws -> T? {
        guard let accountFD = try openAccount(account, create: create) else { return nil }
        defer { close(accountFD) }
        return try body(accountFD)
    }

    private func openAccount(_ account: String, create: Bool) throws -> Int32? {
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
            try protection(root)
        }
        let name = Self.digest(account)
        if create, mkdirat(rootFD, name, mode_t(0o700)) != 0, errno != EEXIST { throw Self.failure() }
        let accountFD = openat(rootFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if accountFD < 0 {
            if !create, errno == ENOENT { return nil }
            throw Self.failure()
        }
        if create, fchmod(accountFD, mode_t(0o700)) != 0 {
            let error = Self.failure()
            close(accountFD)
            throw error
        }
        if create {
            do {
                try protection(root.appending(path: name, directoryHint: .isDirectory))
            } catch {
                close(accountFD)
                throw error
            }
        }
        return accountFD
    }

    private static func applyProtection(_ url: URL) throws {
        #if os(iOS)
            try FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: url.path(percentEncoded: false))
        #endif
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
