import ABSCore
import CryptoKit
import Darwin
import Foundation

/// Private metadata only. This is not credential, logout, reader, or deletion integration.
/// The caller must bind an account and every transition to accepted credential authority.
struct RetentionCatalog: Sendable {
    typealias Result<T: Sendable> = RetentionJournal.Result<T>
    typealias Token = RetentionJournal.Token
    typealias Reservation = RetentionJournal.Reservation

    private let journal: RetentionJournal

    struct Account: Equatable, Sendable {
        let id: UUID

        /// Matches the existing server-login natural key, not a connection-row UUID.
        init(address: ServerAddress, userID: String) {
            var hash = SHA256()
            let addressBytes = Data(address.description.precomposedStringWithCanonicalMapping.utf8)
            var length = UInt64(addressBytes.count).bigEndian
            withUnsafeBytes(of: &length) { hash.update(bufferPointer: $0) }
            hash.update(data: addressBytes)
            hash.update(data: Data(userID.precomposedStringWithCanonicalMapping.utf8))
            id = Self.uuid(Array(hash.finalize().prefix(16)))
        }

        fileprivate static func uuid(_ bytes: [UInt8]) -> UUID {
            UUID(
                uuid: (
                    bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                    bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
                ))
        }
    }
}

// Each operation executes on the journal actor, comparing all relevant records from one
// verified file and changing at most one record in one atomic replacement.
extension RetentionJournal {
    func catalogCurrent(_ account: RetentionCatalog.Account, token: Token)
        -> Result<RetentionCatalog.Observation>
    {
        guard reservation == RetentionCatalog.journalReservation, generation == token.generation else {
            return .rejected
        }
        do {
            let old = try read()
            defer { close(old.fd) }
            guard old.header.generation == token.generation, old.header.state == .active,
                let revision = old.header.revision
            else {
                return .rejected
            }
            guard let epoch = try JournalFormat.find(catalogAccountScope(account.id), in: old) else {
                return .value(.init(account: account.id, token: token, revision: revision, state: .empty))
            }
            guard epoch != RetentionCatalog.journalReservation.epoch else {
                invalidateGeneration()
                return .unavailable
            }
            let reservation = RetentionCatalog.reservation(account: account.id, epoch: epoch)
            var retired: UUID?
            try JournalFormat.forEach(in: old) { entry in
                if entry.scope.episode == nil, entry.candidate == epoch, entry.scope.item != account.id {
                    throw OpenError.unavailable
                }
                if entry.scope == catalogRetirementScope(epoch) {
                    retired = entry.candidate
                }
            }
            guard retired == nil || retired == account.id else {
                invalidateGeneration()
                return .unavailable
            }
            let state: RetentionCatalog.AccountState = retired == nil ? .active(reservation) : .retired(reservation)
            return .value(.init(account: account.id, token: token, revision: revision, state: state))
        } catch {
            invalidateGeneration()
            return .unavailable
        }
    }

    func catalogActivate(
        _ account: RetentionCatalog.Account, replacing previous: Reservation?, epoch: UUID,
        observed: RetentionCatalog.Observation
    ) -> Result<Reservation> {
        let token = observed.token
        guard reservation == RetentionCatalog.journalReservation, generation == token.generation else {
            return .rejected
        }
        guard observed.account == account.id,
            previous.map({ observed.state == .retired($0) }) ?? (observed.state == .empty)
        else { return .rejected }
        do {
            let old = try read()
            defer { close(old.fd) }
            guard old.header.generation == token.generation, old.header.state == .active,
                old.header.revision == observed.revision
            else {
                return .rejected
            }
            let scope = catalogAccountScope(account.id)
            let current = try JournalFormat.find(scope, in: old)
            guard current == previous?.epoch else { return .rejected }
            if let previous {
                guard previous == RetentionCatalog.reservation(account: account.id, epoch: previous.epoch),
                    try JournalFormat.find(catalogRetirementScope(previous.epoch), in: old) == account.id
                else { return .rejected }
            }
            guard epoch != RetentionCatalog.journalReservation.epoch else { return .rejected }
            var used = false
            try JournalFormat.forEach(in: old) { entry in
                if (entry.scope.episode == nil && entry.candidate == epoch)
                    || (entry.scope.episode == RetentionCatalog.retirementTag && entry.scope.item == epoch)
                {
                    used = true
                }
            }
            guard !used else { return .rejected }
            let reservation = RetentionCatalog.reservation(account: account.id, epoch: epoch)
            var header = old.header
            header.revision = UUID()
            guard replace(old, header: header, change: .init(scope: scope, candidate: epoch)) else {
                return .indeterminate
            }
            return .value(reservation)
        } catch {
            invalidateGeneration()
            return .unavailable
        }
    }

    func catalogRetire(_ reservation: Reservation, token: Token) -> Result<Void> {
        guard self.reservation == RetentionCatalog.journalReservation, generation == token.generation else {
            return .rejected
        }
        guard
            reservation == RetentionCatalog.reservation(account: reservation.account, epoch: reservation.epoch)
        else { return .rejected }
        do {
            let old = try read()
            defer { close(old.fd) }
            guard old.header.generation == token.generation, old.header.state == .active else {
                return .rejected
            }
            let scope = catalogRetirementScope(reservation.epoch)
            if let existing = try JournalFormat.find(scope, in: old) {
                return existing == reservation.account ? .value(()) : .rejected
            }
            guard try JournalFormat.find(catalogAccountScope(reservation.account), in: old) == reservation.epoch
            else { return .rejected }
            var header = old.header
            header.revision = UUID()
            guard replace(old, header: header, change: .init(scope: scope, candidate: reservation.account))
            else {
                return .indeterminate
            }
            return .value(())
        } catch {
            invalidateGeneration()
            return .unavailable
        }
    }

    func catalogCleanupCompleted(_ reservation: Reservation, token: Token) -> Result<Void> {
        guard self.reservation == RetentionCatalog.journalReservation, generation == token.generation else {
            return .rejected
        }
        guard
            reservation == RetentionCatalog.reservation(account: reservation.account, epoch: reservation.epoch)
        else { return .rejected }
        do {
            let old = try read()
            defer { close(old.fd) }
            guard old.header.generation == token.generation, old.header.state == .active,
                try JournalFormat.find(catalogRetirementScope(reservation.epoch), in: old)
                    == reservation.account
            else { return .rejected }
            let scope = catalogCompletionScope(reservation.epoch)
            if let existing = try JournalFormat.find(scope, in: old) {
                return existing == reservation.account ? .value(()) : .unavailable
            }
            var header = old.header
            header.revision = UUID()
            guard replace(old, header: header, change: .init(scope: scope, candidate: reservation.account))
            else {
                return .indeterminate
            }
            return .value(())
        } catch {
            invalidateGeneration()
            return .unavailable
        }
    }

    func catalogPending(token: Token, after cursor: RetentionCatalog.Cursor?, limit: Int)
        -> Result<RetentionCatalog.Page>
    {
        guard reservation == RetentionCatalog.journalReservation, generation == token.generation,
            (1...128).contains(limit),
            cursor == nil || cursor?.token == token
        else { return .rejected }
        do {
            let old = try read()
            defer { close(old.fd) }
            guard old.header.generation == token.generation, old.header.state == .active,
                let revision = old.header.revision, cursor == nil || cursor?.revision == revision
            else { return .rejected }
            var found: [JournalFormat.Entry] = []
            try JournalFormat.forEach(in: old) { entry in
                guard
                    entry.scope.episode == nil || entry.scope.episode == RetentionCatalog.retirementTag
                        || entry.scope.episode == RetentionCatalog.completionTag
                else { throw OpenError.unavailable }
                guard entry.scope.episode == RetentionCatalog.retirementTag else { return }
                if let cursor, !JournalFormat.less(catalogRetirementScope(cursor.after), entry.scope) { return }
                if found.count <= limit { found.append(entry) }
            }
            let more = found.count > limit
            if more { found.removeLast() }
            let epochs = Set(found.map(\.scope.item))
            var completions: [UUID: UUID] = [:]
            try JournalFormat.forEach(in: old) { entry in
                if entry.scope.episode == RetentionCatalog.completionTag, epochs.contains(entry.scope.item) {
                    completions[entry.scope.item] = entry.candidate
                }
            }
            var pending: [Reservation] = []
            for entry in found {
                let completion = completions[entry.scope.item]
                guard completion == nil || completion == entry.candidate else {
                    invalidateGeneration()
                    return .unavailable
                }
                if completion == nil {
                    pending.append(
                        RetentionCatalog.reservation(account: entry.candidate, epoch: entry.scope.item))
                }
            }
            let next =
                more
                ? found.last.map {
                    RetentionCatalog.Cursor(token: token, revision: revision, after: $0.scope.item)
                } : nil
            return .value(.init(reservations: pending, next: next))
        } catch {
            invalidateGeneration()
            return .unavailable
        }
    }

    func catalogActive(token: Token, after cursor: RetentionCatalog.ActiveCursor?, limit: Int)
        -> Result<RetentionCatalog.ActivePage>
    {
        guard reservation == RetentionCatalog.journalReservation, generation == token.generation,
            (1...128).contains(limit), cursor == nil || cursor?.token == token
        else { return .rejected }
        do {
            let old = try read()
            defer { close(old.fd) }
            guard old.header.generation == token.generation, old.header.state == .active,
                let revision = old.header.revision, cursor == nil || cursor?.revision == revision
            else { return .rejected }
            var found: [JournalFormat.Entry] = []
            try JournalFormat.forEach(in: old) { entry in
                guard
                    entry.scope.episode == nil || entry.scope.episode == RetentionCatalog.retirementTag
                        || entry.scope.episode == RetentionCatalog.completionTag
                else { throw OpenError.unavailable }
                guard entry.scope.episode == nil else { return }
                if let cursor, !JournalFormat.less(catalogAccountScope(cursor.after), entry.scope) { return }
                if found.count <= limit { found.append(entry) }
            }
            let more = found.count > limit
            if more { found.removeLast() }
            let epochs = Set(found.map(\.candidate))
            var retirements: [UUID: UUID] = [:]
            var seenEpochs: Set<UUID> = []
            try JournalFormat.forEach(in: old) { entry in
                if entry.scope.episode == nil, epochs.contains(entry.candidate) {
                    guard seenEpochs.insert(entry.candidate).inserted else { throw OpenError.unavailable }
                } else if entry.scope.episode == RetentionCatalog.retirementTag, epochs.contains(entry.scope.item) {
                    retirements[entry.scope.item] = entry.candidate
                }
            }
            var active: [Reservation] = []
            for entry in found {
                let account = entry.scope.item
                let epoch = entry.candidate
                guard epoch != RetentionCatalog.journalReservation.epoch else {
                    invalidateGeneration()
                    return .unavailable
                }
                let retired = retirements[epoch]
                guard retired == nil || retired == account else {
                    invalidateGeneration()
                    return .unavailable
                }
                if retired == nil {
                    active.append(RetentionCatalog.reservation(account: account, epoch: epoch))
                }
            }
            let next =
                more
                ? found.last.map {
                    RetentionCatalog.ActiveCursor(token: token, revision: revision, after: $0.scope.item)
                } : nil
            return .value(.init(reservations: active, next: next))
        } catch {
            invalidateGeneration()
            return .unavailable
        }
    }

    private func catalogAccountScope(_ account: UUID) -> Scope {
        Scope(item: account, episode: nil)
    }

    private func catalogRetirementScope(_ epoch: UUID) -> Scope {
        Scope(item: epoch, episode: RetentionCatalog.retirementTag)
    }

    private func catalogCompletionScope(_ epoch: UUID) -> Scope {
        Scope(item: epoch, episode: RetentionCatalog.completionTag)
    }
}

extension RetentionCatalog {
    struct Cursor: Sendable {
        let token: Token
        let revision: UUID
        let after: UUID
    }

    struct Page: Sendable {
        let reservations: [Reservation]
        let next: Cursor?
    }

    struct ActiveCursor: Sendable {
        fileprivate let token: Token
        fileprivate let revision: UUID
        fileprivate let after: UUID
    }

    struct ActivePage: Sendable {
        let reservations: [Reservation]
        let next: ActiveCursor?
    }

    enum AccountState: Equatable, Sendable {
        case empty
        case active(Reservation)
        case retired(Reservation)
    }

    struct Observation: Sendable {
        fileprivate let account: UUID
        fileprivate let token: Token
        fileprivate let revision: UUID
        let state: AccountState

        fileprivate init(account: UUID, token: Token, revision: UUID, state: AccountState) {
            self.account = account
            self.token = token
            self.revision = revision
            self.state = state
        }
    }

    // These are format identifiers, not credentials or secrets.
    static let journalReservation = Reservation(
        account: UUID(uuidString: "23B63E70-7244-47A4-9E31-B972030975E6")!,
        epoch: UUID(uuidString: "FCD73C00-328F-444E-A3DA-2CB8F7101662")!,
        nonce: UUID(uuidString: "75C66480-5956-4EA7-804B-1C4E2849D1BF")!)
    static let retirementTag = UUID(uuidString: "5F3575A8-3EAE-474F-80C9-6F1F1BD9EC50")!
    static let completionTag = UUID(uuidString: "3163715C-39F7-4FE9-AB82-280B75DDF010")!

    /// `create` is only for a positively established new catalog, never recovery from loss.
    init(
        create: Bool, parent: URL = .applicationSupportDirectory,
        hooks: RetentionJournal.Hooks = .init()
    ) throws {
        journal = try RetentionJournal(
            reservation: Self.journalReservation, create: create, parent: parent, hooks: hooks)
    }

    func recover() async -> Result<Token> {
        switch await journal.recover() {
        case .value(let (token, authority)):
            switch authority {
            case .reserved:
                switch await journal.admit(token) {
                case .value: return .value(token)
                case .rejected: return .rejected
                case .unavailable: return .unavailable
                case .indeterminate: return .indeterminate
                }
            case .active: return .value(token)
            case .retired: return .unavailable
            }
        case .rejected: return .rejected
        case .unavailable: return .unavailable
        case .indeterminate: return .indeterminate
        }
    }

    func current(_ account: Account, token: Token) async -> Result<Observation> {
        await journal.catalogCurrent(account, token: token)
    }

    /// A replacement requires the exact previous epoch and its durable retirement marker.
    /// `nil` means a positively absent active pointer, not an unreadable or missing catalog.
    func activate(_ account: Account, replacing previous: Reservation?, observed: Observation) async
        -> Result<Reservation>
    {
        await journal.catalogActivate(account, replacing: previous, epoch: UUID(), observed: observed)
    }

    func retire(_ reservation: Reservation, token: Token) async -> Result<Void> {
        await journal.catalogRetire(reservation, token: token)
    }

    /// The caller must have positively established that the exact retired epoch's readers and
    /// writers are drained and its data deleted. This method does not perform or prove cleanup.
    func cleanupCompleted(_ reservation: Reservation, token: Token) async -> Result<Void> {
        await journal.catalogCleanupCompleted(reservation, token: token)
    }

    /// Pages are generation- and revision-bound; a concurrent mutation requires restarting.
    func pending(token: Token, after: Cursor? = nil, limit: Int = 32) async -> Result<Page> {
        await journal.catalogPending(token: token, after: after, limit: limit)
    }

    /// Discovery only, not evidence that a credential is present or an orphan is safe to retire.
    func active(token: Token, after: ActiveCursor? = nil, limit: Int = 32) async -> Result<ActivePage> {
        await journal.catalogActive(token: token, after: after, limit: limit)
    }

    static func reservation(account: UUID, epoch: UUID) -> Reservation {
        var hash = SHA256()
        hash.update(data: Data("ABS-retention-reservation-v1".utf8))
        withUnsafeBytes(of: account.uuid) { hash.update(bufferPointer: $0) }
        withUnsafeBytes(of: epoch.uuid) { hash.update(bufferPointer: $0) }
        return Reservation(account: account, epoch: epoch, nonce: Account.uuid(Array(hash.finalize().prefix(16))))
    }
}
