import CryptoKit
import Darwin
import Foundation

/// Private, unwired metadata journal. This is not credential authority, candidate durability,
/// reader revocation, cleanup, or logout integration. A caller must bind the reservation to
/// the accepted credential transition, keep candidates immutable and durable before selection,
/// and revalidate a ticket at delivery. The journal stores UUIDs only, never transcript content.
///
/// One executor owns an epoch's advisory lock for its lifetime, including across suspension.
/// Other epochs have different locks. No claim is made that filesystem I/O can be interrupted
/// or that a stalled owner allows retirement of that epoch. An owner must be discarded on
/// process shutdown. Every reconstruction and ambiguous write requires `recover()`, which
/// atomically advances a persisted generation. Requests queued with an earlier generation
/// cannot take effect after recovery. The caller must deny delivery as soon as retirement or
/// recovery is requested; already-open readers and cached text are outside this primitive.
///
/// The format is a sorted stream of fixed-size records with a SHA-256 integrity check. Reads and
/// rewrites use bounded buffers; disk usage grows with selected scopes and has no fixed quota
/// or eviction. A checksum detects accidental damage, not malicious tampering or rollback of a
/// whole previously valid file. All participants must cooperate with the private-directory and
/// advisory-lock contract, and must never remove or replace the lock or epoch directories.
actor RetentionJournal {
    struct Reservation: Equatable, Sendable {
        let account: UUID
        let epoch: UUID
        let nonce: UUID

        static func fresh(account: UUID) -> Self {
            Self(account: account, epoch: UUID(), nonce: UUID())
        }
    }

    struct Scope: Equatable, Sendable {
        let item: UUID
        let episode: UUID?
    }

    struct Token: Equatable, Sendable {
        let generation: UUID

        fileprivate init(generation: UUID) {
            self.generation = generation
        }
    }

    struct Ticket: Equatable, Sendable {
        fileprivate let token: Token
        fileprivate let revision: UUID
        let scope: Scope
        let candidate: UUID?
    }

    enum Authority: Equatable, Sendable {
        case reserved
        case active(UUID)
        case retired
    }

    enum Result<Value: Sendable>: Sendable {
        case value(Value)
        case rejected
        case unavailable
        case indeterminate
    }

    enum FaultPoint: Equatable, Sendable {
        case protectedEmptyFile
        case written
        case fileSynced
        case renamed
        case directorySynced
    }

    enum ScratchCleanupOperation: Sendable {
        case inspect, unlink, sync
    }

    /// Synchronous, generated-data test seam. The descriptor at `protectedEmptyFile` is borrowed.
    struct Hooks: Sendable {
        var visit: @Sendable (FaultPoint, Int32) throws -> Void = { _, _ in }
        var getProtectionClass: @Sendable (Int32) -> Int32 = { fcntl($0, F_GETPROTECTIONCLASS) }
        var setProtectionClass: @Sendable (Int32, Int32) -> Int32 = { fcntl($0, F_SETPROTECTIONCLASS, $1) }
        var scan: @Sendable () -> Void = {}
        var catalogScratchLimit: Int64 = RetentionScratchStorage.maximumLength
        var catalogSortHooks: @Sendable () -> RetentionExternalSort.Hooks = { .init() }
        var scratchCleanupFailure: @Sendable (ScratchCleanupOperation) -> Bool = { _ in false }
    }

    enum OpenError: Error {
        case unavailable
        case busy
        case indeterminate
    }

    let reservation: Reservation
    private let directory: Int32
    private let lock: Int32
    private let directoryURL: URL
    private let hooks: Hooks
    private(set) var generation: UUID?

    /// The production root is in the app's private container, not the App Group. The alternate
    /// parent is internal solely for isolated tests. Never recreate an existing epoch on failure.
    init(
        reservation: Reservation,
        create: Bool,
        parent: URL = .applicationSupportDirectory,
        hooks: Hooks = Hooks()
    ) throws {
        self.reservation = reservation
        self.hooks = hooks
        let root: JournalFiles.Root
        do {
            root = try JournalFiles.root(parent: parent)
        } catch {
            throw OpenError.unavailable
        }
        defer { close(root.fd) }
        let name = reservation.epoch.uuidString
        if create {
            guard mkdirat(root.fd, name, 0o700) == 0 else { throw OpenError.unavailable }
            guard fsync(root.fd) == 0 else { throw OpenError.indeterminate }
        }
        let epoch = openat(root.fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard epoch >= 0 else { throw OpenError.unavailable }
        let epochURL = root.url.appendingPathComponent(name, isDirectory: true)
        do {
            try JournalFiles.checkDirectory(epoch)
            let lockFD: Int32
            if create {
                lockFD = try JournalFiles.createProtected(
                    directory: epoch, directoryURL: epochURL, name: "lock", hooks: Hooks())
            } else {
                lockFD = try JournalFiles.openProtected(directory: epoch, directoryURL: epochURL, name: "lock")
            }
            guard flock(lockFD, LOCK_EX | LOCK_NB) == 0 else {
                let busy = errno == EWOULDBLOCK
                close(lockFD)
                throw busy ? OpenError.busy : OpenError.unavailable
            }
            do {
                if create {
                    let header = JournalFormat.Header(
                        reservation: reservation, generation: UUID(), revision: nil, state: .reserved)
                    do {
                        try JournalFiles.replace(
                            directory: epoch, directoryURL: epochURL, old: nil, header: header,
                            change: nil, hooks: hooks)
                    } catch {
                        throw OpenError.indeterminate
                    }
                }
                self.directory = epoch
                self.directoryURL = epochURL
                self.lock = lockFD
            } catch {
                close(lockFD)
                throw error
            }
        } catch let error as OpenError {
            close(epoch)
            throw error
        } catch {
            close(epoch)
            throw OpenError.unavailable
        }
    }

    deinit {
        close(lock)
        close(directory)
    }

    /// Acquires a new on-disk generation before returning authority. Prior tokens and tickets
    /// cannot authorize work, including work enqueued before an indeterminate result. No cached
    /// observation or successful write result is itself a recovery fence.
    func recover() -> Result<(Token, Authority)> {
        generation = nil
        do {
            let old = try read()
            defer { close(old.fd) }
            try JournalFiles.removeAbandonedStaging(
                directory: directory, directoryURL: directoryURL,
                cleanScratch: reservation == RetentionCatalog.journalReservation,
                scratchFailure: hooks.scratchCleanupFailure)
            var header = old.header
            header.generation = UUID()
            do {
                try JournalFiles.replace(
                    directory: directory, directoryURL: directoryURL, old: old,
                    header: header, change: nil, hooks: hooks)
            } catch {
                return .indeterminate
            }
            generation = header.generation
            return .value((Token(generation: header.generation), header.authority))
        } catch {
            return .unavailable
        }
    }

    func admit(_ token: Token) -> Result<UUID> {
        guard generation == token.generation else { return .rejected }
        do {
            let old = try read()
            defer { close(old.fd) }
            guard old.header.generation == token.generation, old.header.state == .reserved else {
                return .rejected
            }
            var header = old.header
            let revision = UUID()
            header.state = .active
            header.revision = revision
            guard replace(old, header: header, change: nil) else { return .indeterminate }
            return .value(revision)
        } catch {
            generation = nil
            return .unavailable
        }
    }

    /// Read and validate the epoch and the one scope from the same locked file. The returned
    /// ticket is not a reader lease: `validate` must be coordinated with actual delivery.
    func read(scope: Scope, token: Token) -> Result<Ticket> {
        guard generation == token.generation else { return .rejected }
        do {
            let old = try read()
            defer { close(old.fd) }
            guard old.header.generation == token.generation, old.header.state == .active,
                let revision = old.header.revision
            else { return .rejected }
            let candidate = try JournalFormat.find(scope, in: old)
            return .value(Ticket(token: token, revision: revision, scope: scope, candidate: candidate))
        } catch {
            generation = nil
            return .unavailable
        }
    }

    func validate(_ ticket: Ticket) -> Result<Bool> {
        switch read(scope: ticket.scope, token: ticket.token) {
        case .value(let current):
            return .value(current == ticket)
        case .rejected:
            return .value(false)
        case .unavailable:
            return .unavailable
        case .indeterminate:
            return .indeterminate
        }
    }

    /// Only the specified scope changes, and only if both its previous candidate and the active
    /// epoch revision still match. No candidate file is deleted by this journal.
    func select(_ candidate: UUID, replacing ticket: Ticket) -> Result<UUID> {
        guard generation == ticket.token.generation else { return .rejected }
        do {
            let old = try read()
            defer { close(old.fd) }
            guard old.header.generation == ticket.token.generation, old.header.state == .active,
                old.header.revision == ticket.revision,
                try JournalFormat.find(ticket.scope, in: old) == ticket.candidate
            else { return .rejected }
            var header = old.header
            let revision = UUID()
            header.revision = revision
            let change = JournalFormat.Entry(scope: ticket.scope, candidate: candidate)
            guard replace(old, header: header, change: change) else { return .indeterminate }
            return .value(revision)
        } catch {
            generation = nil
            return .unavailable
        }
    }

    /// Reserved-to-retired and active-to-retired both compare the positive reservation and the
    /// observed authority. Retirement invalidates all local tickets, even on failure.
    func retire(_ token: Token, expected: Authority) -> Result<Void> {
        guard generation == token.generation else { return .rejected }
        generation = nil
        do {
            let old = try read()
            defer { close(old.fd) }
            guard old.header.generation == token.generation, old.header.authority == expected,
                old.header.state != .retired
            else { return .rejected }
            var header = old.header
            header.state = .retired
            header.revision = nil
            header.generation = UUID()
            do {
                try JournalFiles.replace(
                    directory: directory, directoryURL: directoryURL, old: old,
                    header: header, change: nil, hooks: hooks)
                return .value(())
            } catch {
                return .indeterminate
            }
        } catch {
            return .unavailable
        }
    }

    // Actor-isolated transaction support for the catalog extension. These do not return
    // Sendable descriptors or invoke callers; the extension must close each verified file.
    func invalidateGeneration() {
        generation = nil
    }

    func read() throws -> JournalFormat.OpenFile {
        let fd = try JournalFiles.openProtected(directory: directory, directoryURL: directoryURL, name: "state")
        do {
            // Settle a previous rename before treating its contents as authority. An error is
            // never interpreted as an absent reservation or an established retirement.
            guard fcntl(fd, F_FULLFSYNC) == 0, fsync(directory) == 0 else { throw OpenError.unavailable }
            let file = try JournalFormat.read(fd, reservation: reservation, scan: hooks.scan)
            // Both sorts and their checked scratch closes finish synchronously under this actor's
            // pinned directory and lock, before recovery cleanup or any catalog result/write.
            if reservation == RetentionCatalog.journalReservation {
                try RetentionCatalogValidation.validate(
                    file: file, directory: directory, directoryURL: directoryURL,
                    format: .init(
                        retirement: RetentionCatalog.retirementTag, completion: RetentionCatalog.completionTag,
                        reservedEpoch: RetentionCatalog.journalReservation.epoch),
                    limit: hooks.catalogScratchLimit, hooks: hooks.catalogSortHooks())
            }
            return file
        } catch {
            close(fd)
            throw error
        }
    }

    func replace(
        _ old: JournalFormat.OpenFile, header: JournalFormat.Header, change: JournalFormat.Entry?
    ) -> Bool {
        do {
            try JournalFiles.replace(
                directory: directory, directoryURL: directoryURL, old: old,
                header: header, change: change, hooks: hooks)
            return true
        } catch {
            generation = nil
            return false
        }
    }
}
