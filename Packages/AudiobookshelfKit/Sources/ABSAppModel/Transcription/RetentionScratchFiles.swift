import Darwin
import Foundation

/// An inert, single-file lifecycle, not a sorter or catalog authority. The caller must hold
/// the advisory lock for a pinned, private directory exclusively controlled by cooperating
/// code for the entire call. Identity checks and unlinkat are not atomic: malicious same-UID
/// pathname mutation between them is outside this contract. The descriptor passed to the body
/// is borrowed and must not be closed, duplicated, or retained by the body.
enum RetentionScratchFiles {
    enum Phase: Equatable {
        case directory, create, verification, protection, unlink, body
    }

    enum Cleanup: Equatable {
        /// The named entry could not be proven to be the created inode; it was not removed.
        case identity
        /// The owned name could not be removed. It may remain as an empty file.
        case unlink
        case close
    }

    struct Failure: Error {
        let phase: Phase?
        let cleanup: [Cleanup]
        /// A name left unresolved, not permission to remove it. Its identity may have changed.
        let unresolvedName: String?
        let cause: (any Error)?

        init(phase: Phase?, cleanup: [Cleanup], unresolvedName: String? = nil, cause: (any Error)? = nil) {
            self.phase = phase
            self.cleanup = cleanup
            self.unresolvedName = unresolvedName
            self.cause = cause
        }
    }

    enum Point: Equatable, Sendable {
        case beforeCreate, afterCreate, beforeProtection, afterProtection, beforeUnlink, beforeCleanup, beforeClose
        case afterClose
    }

    enum Operation: Equatable, Sendable {
        case getProtection, setProtection, unlink, cleanupUnlink, close
    }

    /// Generated-fixture fault seam. It can only force failures, not bypass real checks.
    /// A simulated close failure still closes the owned descriptor once and reports the real
    /// close result separately; it does not model whether a real failing close released it.
    /// No scratch descriptor is exposed before unlink.
    struct Hooks {
        var fail: (Operation) -> Bool = { _ in false }
        var didClose: (Int32) -> Void = { _ in }
        var visit: (Point, String) throws -> Void = { _, _ in }

        init(
            fail: @escaping (Operation) -> Bool = { _ in false },
            didClose: @escaping (Int32) -> Void = { _ in },
            visit: @escaping (Point, String) throws -> Void = { _, _ in }
        ) {
            self.fail = fail
            self.didClose = didClose
            self.visit = visit
        }

        init(_ visit: @escaping (Point, String) throws -> Void) {
            self.init(visit: visit)
        }
    }

    private static func protectionClass(_ fd: Int32, hooks: Hooks) -> Int32 {
        if hooks.fail(.getProtection) { return -1 }
        return fcntl(fd, F_GETPROTECTIONCLASS)
    }

    private static func setProtectionClass(_ fd: Int32, hooks: Hooks) -> Int32 {
        if hooks.fail(.setProtection) { return -1 }
        return fcntl(fd, F_SETPROTECTIONCLASS, JournalFiles.protectionClassC)
    }

    private static func unlink(
        directory: Int32, name: String, operation: Operation, hooks: Hooks
    ) -> Int32 {
        if hooks.fail(operation) { return -1 }
        return unlinkat(directory, name, 0)
    }

    static func withFile<T>(
        directory: Int32, directoryURL: URL, hooks: Hooks = Hooks(), body: (Int32) throws -> T
    ) throws -> T {
        let name = ".scratch-" + UUID().uuidString
        var fd: Int32 = -1
        var linked = false
        var phase: Phase = .directory
        var failed: Phase?
        var cause: (any Error)?
        var value: T?
        var cleanup: [Cleanup] = []

        do {
            try checkDirectory(directory, url: directoryURL)
            phase = .create
            try hooks.visit(.beforeCreate, name)
            fd = openat(
                directory, name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, mode_t(0o600))
            guard fd >= 0 else { throw Failure(phase: phase, cleanup: []) }
            linked = true
            phase = .verification
            try hooks.visit(.afterCreate, name)
            try checkNamedFile(fd, directory: directory, name: name)
            try checkDirectory(directory, url: directoryURL)

            phase = .protection
            try hooks.visit(.beforeProtection, name)
            try checkDirectory(directory, url: directoryURL)
            try checkNamedFile(fd, directory: directory, name: name)
            try FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: directoryURL.appendingPathComponent(name).path)
            guard protectionClass(fd, hooks: hooks) == JournalFiles.protectionClassC,
                setProtectionClass(fd, hooks: hooks) == 0,
                protectionClass(fd, hooks: hooks) == JournalFiles.protectionClassC
            else { throw Failure(phase: phase, cleanup: []) }

            phase = .verification
            try hooks.visit(.afterProtection, name)
            try checkDirectory(directory, url: directoryURL)
            try checkNamedFile(fd, directory: directory, name: name)
            guard
                try directoryURL.appendingPathComponent(name)
                    .resourceValues(forKeys: [.fileProtectionKey]).fileProtection
                    == .completeUntilFirstUserAuthentication
            else { throw Failure(phase: phase, cleanup: []) }
            try checkNamedFile(fd, directory: directory, name: name)

            phase = .unlink
            try hooks.visit(.beforeUnlink, name)
            try checkDirectory(directory, url: directoryURL)
            try checkNamedFile(fd, directory: directory, name: name)
            guard protectionClass(fd, hooks: hooks) == JournalFiles.protectionClassC,
                unlink(directory: directory, name: name, operation: .unlink, hooks: hooks) == 0
            else { throw Failure(phase: phase, cleanup: []) }
            linked = false
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_nlink == 0, info.st_size == 0,
                info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o600,
                protectionClass(fd, hooks: hooks) == JournalFiles.protectionClassC
            else { throw Failure(phase: phase, cleanup: []) }
            phase = .body
            value = try body(fd)
        } catch {
            failed = phase
            cause = error
        }

        if linked {
            do {
                try hooks.visit(.beforeCleanup, name)
            } catch {
                cleanup.append(.unlink)
            }
            if cleanup.isEmpty {
                do {
                    // Never unlink an entry whose identity or ownership is uncertain.
                    try checkIdentity(fd, directory: directory, name: name)
                } catch {
                    cleanup.append(.identity)
                }
            }
            if cleanup.isEmpty {
                if unlink(directory: directory, name: name, operation: .cleanupUnlink, hooks: hooks) == 0 {
                    linked = false
                } else {
                    cleanup.append(.unlink)
                }
            }
        }
        if fd >= 0 {
            do {
                try hooks.visit(.beforeClose, name)
            } catch {
                cleanup.append(.close)
            }
            // Do not retry close after an error: the descriptor may already have been released
            // and reused. Surface the error, including when another operation already failed.
            let failClose = hooks.fail(.close)
            let closeResult = close(fd)
            hooks.didClose(closeResult)
            let reportedCloseResult: Int32 = failClose ? -1 : closeResult
            if reportedCloseResult != 0, !cleanup.contains(.close) { cleanup.append(.close) }
            do {
                try hooks.visit(.afterClose, name)
            } catch {
                if !cleanup.contains(.close) { cleanup.append(.close) }
            }
        }
        if failed != nil || !cleanup.isEmpty {
            throw Failure(phase: failed, cleanup: cleanup, unresolvedName: linked ? name : nil, cause: cause)
        }
        guard let value else { throw Failure(phase: .body, cleanup: []) }
        return value
    }

    private static func checkDirectory(_ fd: Int32, url: URL) throws {
        var descriptor = stat()
        var path = stat()
        guard url.isFileURL, fstat(fd, &descriptor) == 0, lstat(url.path, &path) == 0,
            descriptor.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
            path.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
            descriptor.st_uid == geteuid(), descriptor.st_mode & 0o077 == 0,
            descriptor.st_dev == path.st_dev, descriptor.st_ino == path.st_ino
        else { throw Failure(phase: .directory, cleanup: []) }
    }

    private static func checkIdentity(_ fd: Int32, directory: Int32, name: String) throws {
        var descriptor = stat()
        var path = stat()
        guard fstat(fd, &descriptor) == 0, fstatat(directory, name, &path, AT_SYMLINK_NOFOLLOW) == 0,
            descriptor.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
            path.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
            descriptor.st_uid == geteuid(), path.st_uid == geteuid(),
            descriptor.st_nlink == 1, path.st_nlink == 1,
            descriptor.st_dev == path.st_dev, descriptor.st_ino == path.st_ino
        else { throw Failure(phase: .verification, cleanup: []) }
    }

    private static func checkNamedFile(_ fd: Int32, directory: Int32, name: String) throws {
        try checkIdentity(fd, directory: directory, name: name)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_size == 0, info.st_mode & 0o7777 == 0o600 else {
            throw Failure(phase: .verification, cleanup: [])
        }
    }
}
