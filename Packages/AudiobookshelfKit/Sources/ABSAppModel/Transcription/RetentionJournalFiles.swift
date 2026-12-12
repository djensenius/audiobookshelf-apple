import CryptoKit
import Darwin
import Foundation

/// Descriptor-relative private files. The configured Application Support parent is trusted;
/// every journal-controlled path component is a fixed name or generated UUID and is opened
/// without following symlinks. As with the app container itself, concurrent mutation by code
/// outside this journal's advisory-lock contract is not supported.
enum JournalFiles {
    // Darwin's class C is complete-until-first-user-authentication. The SDK exposes
    // the fcntl commands but not the class constants; reject unknown platform behavior.
    static let protectionClassC: Int32 = 3

    struct Root {
        let fd: Int32
        let url: URL
    }

    static func root(parent: URL) throws -> Root {
        guard parent.isFileURL else { throw RetentionJournal.OpenError.unavailable }
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let parentFD = open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parentFD >= 0 else { throw RetentionJournal.OpenError.unavailable }
        defer { close(parentFD) }
        let name = "TranscriptRetention"
        if mkdirat(parentFD, name, 0o700) != 0, errno != EEXIST {
            throw RetentionJournal.OpenError.unavailable
        }
        let fd = openat(parentFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw RetentionJournal.OpenError.unavailable }
        let url = parent.appendingPathComponent(name, isDirectory: true)
        do {
            try checkDirectory(fd)
            try checkIdentity(fd, parent: parentFD, name: name)
            var mutableURL = url
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try mutableURL.setResourceValues(values)
            guard
                try URL(fileURLWithPath: url.path).resourceValues(forKeys: [.isExcludedFromBackupKey])
                    .isExcludedFromBackup == true
            else { throw RetentionJournal.OpenError.unavailable }
            try checkIdentity(fd, parent: parentFD, name: name)
            guard fsync(parentFD) == 0 else { throw RetentionJournal.OpenError.unavailable }
            return Root(fd: fd, url: url)
        } catch {
            close(fd)
            throw error
        }
    }

    static func checkDirectory(_ fd: Int32) throws {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
            info.st_uid == geteuid(), info.st_mode & 0o077 == 0
        else { throw RetentionJournal.OpenError.unavailable }
    }

    private static func checkIdentity(_ fd: Int32, parent: Int32, name: String) throws {
        var descriptor = stat()
        var path = stat()
        guard fstat(fd, &descriptor) == 0,
            fstatat(parent, name, &path, AT_SYMLINK_NOFOLLOW) == 0,
            descriptor.st_dev == path.st_dev, descriptor.st_ino == path.st_ino,
            descriptor.st_mode & mode_t(S_IFMT) == path.st_mode & mode_t(S_IFMT)
        else { throw RetentionJournal.OpenError.unavailable }
    }

    private static func checkFile(
        _ fd: Int32, directory: Int32, directoryURL: URL, name: String, hooks: RetentionJournal.Hooks
    ) throws {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
            info.st_uid == geteuid(), info.st_nlink == 1, info.st_mode & 0o077 == 0,
            hooks.getProtectionClass(fd) == protectionClassC
        else { throw RetentionJournal.OpenError.unavailable }
        try checkIdentity(fd, parent: directory, name: name)
        let url = URL(fileURLWithPath: directoryURL.appendingPathComponent(name).path)
        guard
            try url.resourceValues(forKeys: [.fileProtectionKey]).fileProtection
                == .completeUntilFirstUserAuthentication
        else { throw RetentionJournal.OpenError.unavailable }
        try checkIdentity(fd, parent: directory, name: name)
    }

    /// Create an empty, exclusive no-follow file, assign and verify its protection before any
    /// content bytes, and keep the descriptor throughout. Foundation's URL protection value
    /// is checked on a fresh URL and matched to the descriptor's inode before and after.
    static func createProtected(
        directory: Int32, directoryURL: URL, name: String, hooks: RetentionJournal.Hooks
    ) throws -> Int32 {
        let fd = openat(
            directory, name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { throw RetentionJournal.OpenError.unavailable }
        do {
            try checkIdentity(fd, parent: directory, name: name)
            let path = directoryURL.appendingPathComponent(name).path
            try FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: path)
            guard hooks.getProtectionClass(fd) == protectionClassC,
                hooks.setProtectionClass(fd, protectionClassC) == 0,
                hooks.getProtectionClass(fd) == protectionClassC
            else { throw RetentionJournal.OpenError.unavailable }
            try checkFile(fd, directory: directory, directoryURL: directoryURL, name: name, hooks: hooks)
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_size == 0 else {
                throw RetentionJournal.OpenError.unavailable
            }
            try hooks.visit(.protectedEmptyFile, fd)
            return fd
        } catch {
            close(fd)
            _ = unlinkat(directory, name, 0)
            throw error
        }
    }

    static func openProtected(
        directory: Int32, directoryURL: URL, name: String, hooks: RetentionJournal.Hooks = .init()
    ) throws -> Int32 {
        let fd = openat(directory, name, O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw RetentionJournal.OpenError.unavailable }
        do {
            try checkFile(fd, directory: directory, directoryURL: directoryURL, name: name, hooks: hooks)
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    /// Remove only this epoch's abandoned staging files after acquiring its exclusive lock.
    /// A crash before setting protection can leave an *empty* file; a nonempty staging file
    /// must still have the expected protection. Catalog scratch is removed only after global
    /// validation. Enumeration uses one entry at a time under the cooperative lock; inspection
    /// and unlink are not atomic against outsiders. A failed post-unlink fsync is uncertain.
    static func removeAbandonedStaging(
        directory: Int32, directoryURL: URL, cleanScratch: Bool = false,
        scratchFailure: (RetentionJournal.ScratchCleanupOperation) -> Bool = { _ in false }
    ) throws {
        let scanFD = openat(directory, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard scanFD >= 0 else { throw RetentionJournal.OpenError.unavailable }
        guard let stream = fdopendir(scanFD) else {
            close(scanFD)
            throw RetentionJournal.OpenError.unavailable
        }
        defer { closedir(stream) }
        var removed = false
        var removedScratch = false
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw RetentionJournal.OpenError.unavailable }
                break
            }
            let name = withUnsafePointer(to: entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
            }
            let scratch = cleanScratch && name.hasPrefix(".scratch-")
            guard scratch || name.hasPrefix(".pending-") else { continue }
            let prefix = scratch ? ".scratch-" : ".pending-"
            let identifier = String(name.dropFirst(prefix.count))
            guard let uuid = UUID(uuidString: identifier), uuid.uuidString == identifier else {
                throw RetentionJournal.OpenError.unavailable
            }
            var info = stat()
            guard !(scratch && scratchFailure(.inspect)),
                fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), info.st_uid == geteuid(),
                info.st_nlink == 1, info.st_mode & 0o077 == 0
            else { throw RetentionJournal.OpenError.unavailable }
            if scratch {
                // Creation can stop before protection is assigned. Content is never written
                // while named; do not remove an unexpected nonempty or non-private file.
                guard info.st_size == 0, info.st_mode & 0o7000 == 0 else {
                    throw RetentionJournal.OpenError.unavailable
                }
            } else if info.st_size > 0 {
                let fd = try openProtected(directory: directory, directoryURL: directoryURL, name: name)
                close(fd)
            }
            guard !(scratch && scratchFailure(.unlink)), unlinkat(directory, name, 0) == 0 else {
                throw RetentionJournal.OpenError.unavailable
            }
            removed = true
            if scratch { removedScratch = true }
        }
        if removed, (removedScratch && scratchFailure(.sync)) || fsync(directory) != 0 {
            throw RetentionJournal.OpenError.unavailable
        }
    }

    /// Staging and destination are in the same pinned directory. F_FULLFSYNC is requested for
    /// the complete staged file, then renameat and directory fsync. Failure at any point is
    /// indeterminate to the caller. A crash may leave staging; recovery verifies the
    /// authoritative reservation before removing it under the epoch lock.
    static func replace(
        directory: Int32, directoryURL: URL, old: JournalFormat.OpenFile?,
        header: JournalFormat.Header, change: JournalFormat.Entry?, hooks: RetentionJournal.Hooks
    ) throws {
        let name = ".pending-" + UUID().uuidString
        let fd = try createProtected(directory: directory, directoryURL: directoryURL, name: name, hooks: hooks)
        defer {
            close(fd)
            _ = unlinkat(directory, name, 0)
        }
        var hash = SHA256()
        func append(_ bytes: Data) throws {
            hash.update(data: bytes)
            try writeAll(fd, bytes)
        }
        try append(JournalFormat.encode(header))
        var inserted = false
        if let old {
            try JournalFormat.forEach(in: old) { entry in
                if let change, !inserted, !JournalFormat.less(entry.scope, change.scope) {
                    try append(JournalFormat.encode(change))
                    inserted = true
                    if entry.scope == change.scope { return }
                }
                try append(JournalFormat.encode(entry))
            }
        }
        if let change, !inserted { try append(JournalFormat.encode(change)) }
        try writeAll(fd, Data(hash.finalize()))
        try hooks.visit(.written, fd)
        guard fcntl(fd, F_FULLFSYNC) == 0 else { throw RetentionJournal.OpenError.indeterminate }
        try hooks.visit(.fileSynced, fd)
        guard renameat(directory, name, directory, "state") == 0 else {
            throw RetentionJournal.OpenError.indeterminate
        }
        try hooks.visit(.renamed, fd)
        guard fsync(directory) == 0 else { throw RetentionJournal.OpenError.indeterminate }
        try hooks.visit(.directorySynced, fd)
    }

    private static func writeAll(_ fd: Int32, _ data: Data) throws {
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw RetentionJournal.OpenError.indeterminate }
                offset += count
            }
        }
    }
}

/// Fixed-width encoding permits bounded-memory integrity checking and rewrites without imposing
/// a fixed cap on the number of item/episode scopes. No filenames or user-provided strings are
/// encoded. UUIDs in this primitive are opaque identifiers supplied by the future integration.
enum JournalFormat {
    enum State: UInt8 {
        case reserved = 0
        case active = 1
        case retired = 2
    }

    struct Header {
        let reservation: RetentionJournal.Reservation
        var generation: UUID
        var revision: UUID?
        var state: State

        var authority: RetentionJournal.Authority {
            switch state {
            case .reserved: return .reserved
            case .active: return .active(revision!)
            case .retired: return .retired
            }
        }
    }

    struct Entry {
        let scope: RetentionJournal.Scope
        let candidate: UUID
    }

    struct OpenFile {
        let fd: Int32
        let header: Header
        let count: Int64
        let scan: @Sendable () -> Void
    }

    private static let magic = Data([0x41, 0x42, 0x53, 0x52, 0x4a, 0x30, 0x30, 0x31])
    private static let headerLength = 89
    private static let entryLength = 49
    private static let digestLength = 32
    private static let zero = [UInt8](repeating: 0, count: 16)

    static func encode(_ header: Header) -> Data {
        var data = magic
        data.append(contentsOf: bytes(header.reservation.account))
        data.append(contentsOf: bytes(header.reservation.epoch))
        data.append(contentsOf: bytes(header.reservation.nonce))
        data.append(contentsOf: bytes(header.generation))
        data.append(contentsOf: header.revision.map(bytes) ?? zero)
        data.append(header.state.rawValue)
        return data
    }

    static func encode(_ entry: Entry) -> Data {
        var data = Data(bytes(entry.scope.item))
        data.append(entry.scope.episode == nil ? 0 : 1)
        data.append(contentsOf: entry.scope.episode.map(bytes) ?? zero)
        data.append(contentsOf: bytes(entry.candidate))
        return data
    }

    static func less(_ lhs: RetentionJournal.Scope, _ rhs: RetentionJournal.Scope) -> Bool {
        scopeBytes(lhs).lexicographicallyPrecedes(scopeBytes(rhs))
    }

    private static func scopeBytes(_ scope: RetentionJournal.Scope) -> [UInt8] {
        bytes(scope.item) + [scope.episode == nil ? 0 : 1] + (scope.episode.map(bytes) ?? zero)
    }

    private static func bytes(_ uuid: UUID) -> [UInt8] {
        withUnsafeBytes(of: uuid.uuid) { Array($0) }
    }

    private static func uuid(_ bytes: ArraySlice<UInt8>) -> UUID {
        let b = Array(bytes)
        return UUID(
            uuid: (
                b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
                b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]
            ))
    }

    static func read(
        _ fd: Int32, reservation: RetentionJournal.Reservation, scan: @escaping @Sendable () -> Void = {}
    ) throws -> OpenFile {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_size >= headerLength + digestLength,
            (info.st_size - Int64(headerLength + digestLength)) % Int64(entryLength) == 0,
            lseek(fd, 0, SEEK_SET) == 0
        else { throw RetentionJournal.OpenError.unavailable }
        let count = (info.st_size - Int64(headerLength + digestLength)) / Int64(entryLength)
        var remaining = info.st_size - Int64(digestLength)
        var hash = SHA256()
        while remaining > 0 {
            let amount = Int(min(remaining, 4096))
            hash.update(data: try readExactly(fd, amount))
            remaining -= Int64(amount)
        }
        guard Data(hash.finalize()) == (try readExactly(fd, digestLength)),
            lseek(fd, 0, SEEK_SET) == 0
        else { throw RetentionJournal.OpenError.unavailable }
        let raw = [UInt8](try readExactly(fd, headerLength))
        guard Data(raw[0..<8]) == magic, let state = State(rawValue: raw[88]),
            uuid(raw[8..<24]) == reservation.account, uuid(raw[24..<40]) == reservation.epoch,
            uuid(raw[40..<56]) == reservation.nonce, Array(raw[56..<72]) != zero
        else { throw RetentionJournal.OpenError.unavailable }
        let revisionBytes = Array(raw[72..<88])
        let revision = revisionBytes == zero ? nil : uuid(raw[72..<88])
        guard (state == .active) == (revision != nil), state != .reserved || count == 0 else {
            throw RetentionJournal.OpenError.unavailable
        }
        let header = Header(
            reservation: reservation, generation: uuid(raw[56..<72]), revision: revision, state: state)
        let file = OpenFile(fd: fd, header: header, count: count, scan: scan)
        var previous: RetentionJournal.Scope?
        try forEach(in: file) { entry in
            if let previous, !less(previous, entry.scope) { throw RetentionJournal.OpenError.unavailable }
            previous = entry.scope
        }
        return file
    }

    static func find(_ scope: RetentionJournal.Scope, in file: OpenFile) throws -> UUID? {
        var candidate: UUID?
        try forEach(in: file) { entry in
            if entry.scope == scope { candidate = entry.candidate }
        }
        return candidate
    }

    /// Independent positional reads do not change the descriptor's shared seek position.
    /// The caller must exhaust the cursor to verify its checksum and exact length.
    struct Cursor {
        private let file: OpenFile
        private let end: Int64
        private var position: Int64 = Int64(headerLength)
        private var remaining: Int64
        private var hash = SHA256()
        private var previous: RetentionJournal.Scope?
        private var finished = false
        private var failed = false

        init(_ file: OpenFile) throws {
            file.scan()
            guard file.count >= 0 else { throw RetentionJournal.OpenError.unavailable }
            let (entries, overflow) = file.count.multipliedReportingOverflow(by: Int64(entryLength))
            let (end, endOverflow) = entries.addingReportingOverflow(Int64(headerLength))
            let (size, sizeOverflow) = end.addingReportingOverflow(Int64(digestLength))
            var info = stat()
            guard !overflow, !endOverflow, !sizeOverflow, fstat(file.fd, &info) == 0,
                info.st_size == size
            else { throw RetentionJournal.OpenError.unavailable }
            let header = try Self.read(file.fd, offset: 0, count: headerLength)
            guard header == encode(file.header) else { throw RetentionJournal.OpenError.unavailable }
            self.file = file
            self.end = end
            remaining = file.count
            hash.update(data: header)
        }

        mutating func next() throws -> Entry? {
            guard !failed else { throw RetentionJournal.OpenError.unavailable }
            if finished { return nil }
            do {
                if remaining == 0 {
                    var info = stat()
                    guard position == end, fstat(file.fd, &info) == 0,
                        info.st_size == end + Int64(digestLength),
                        Data(hash.finalize()) == (try Self.read(file.fd, offset: end, count: digestLength))
                    else { throw RetentionJournal.OpenError.unavailable }
                    finished = true
                    return nil
                }
                let data = try Self.read(file.fd, offset: position, count: entryLength)
                let raw = [UInt8](data)
                guard raw[16] <= 1, raw[16] == 1 || Array(raw[17..<33]) == zero else {
                    throw RetentionJournal.OpenError.unavailable
                }
                let scope = RetentionJournal.Scope(
                    item: uuid(raw[0..<16]), episode: raw[16] == 1 ? uuid(raw[17..<33]) : nil)
                guard previous.map({ less($0, scope) }) ?? true else {
                    throw RetentionJournal.OpenError.unavailable
                }
                previous = scope
                hash.update(data: data)
                position += Int64(entryLength)
                remaining -= 1
                return Entry(scope: scope, candidate: uuid(raw[33..<49]))
            } catch {
                failed = true
                throw error
            }
        }

        private static func read(_ fd: Int32, offset: Int64, count: Int) throws -> Data {
            var data = Data(count: count)
            try data.withUnsafeMutableBytes { bytes in
                var read = 0
                while read < count {
                    let amount = pread(fd, bytes.baseAddress!.advanced(by: read), count - read, offset + Int64(read))
                    if amount < 0, errno == EINTR { continue }
                    guard amount > 0 else { throw RetentionJournal.OpenError.unavailable }
                    read += amount
                }
            }
            return data
        }
    }

    static func forEach(in file: OpenFile, body: (Entry) throws -> Void) throws {
        file.scan()
        guard lseek(file.fd, off_t(headerLength), SEEK_SET) == headerLength else {
            throw RetentionJournal.OpenError.unavailable
        }
        for _ in 0..<file.count {
            let raw = [UInt8](try readExactly(file.fd, entryLength))
            guard raw[16] <= 1, raw[16] == 1 || Array(raw[17..<33]) == zero else {
                throw RetentionJournal.OpenError.unavailable
            }
            let scope = RetentionJournal.Scope(
                item: uuid(raw[0..<16]), episode: raw[16] == 1 ? uuid(raw[17..<33]) : nil)
            try body(Entry(scope: scope, candidate: uuid(raw[33..<49])))
        }
    }

    private static func readExactly(_ fd: Int32, _ count: Int) throws -> Data {
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { bytes in
            var offset = 0
            while offset < count {
                let amount = Darwin.read(fd, bytes.baseAddress!.advanced(by: offset), count - offset)
                if amount < 0, errno == EINTR { continue }
                guard amount > 0 else { throw RetentionJournal.OpenError.unavailable }
                offset += amount
            }
        }
        return data
    }
}
