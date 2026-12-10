import ABSCore
import CryptoKit
import Foundation
import Synchronization
import Testing

@testable import ABSAppModel

private typealias Catalog = RetentionCatalog

private struct CatalogTestError: Error {}

private func catalogValue<T>(_ result: Catalog.Result<T>) throws -> T {
    guard case .value(let value) = result else { throw CatalogTestError() }
    return value
}

private func catalogRejected<T>(_ result: Catalog.Result<T>) -> Bool {
    if case .rejected = result { return true }
    return false
}

private func catalogIndeterminate<T>(_ result: Catalog.Result<T>) -> Bool {
    if case .indeterminate = result { return true }
    return false
}

private func catalogUnavailable<T>(_ result: Catalog.Result<T>) -> Bool {
    if case .unavailable = result { return true }
    return false
}

private func attempt(
    _ catalog: Catalog, _ account: Catalog.Account, replacing previous: Catalog.Reservation?, token: Catalog.Token
) async throws -> Catalog.Result<Catalog.Reservation> {
    let observed = try catalogValue(await catalog.current(account, token: token))
    return await catalog.activate(account, replacing: previous, observed: observed)
}

private final class CatalogFault: Sendable {
    let point = Mutex<RetentionJournal.FaultPoint?>(nil)

    var hooks: RetentionJournal.Hooks {
        RetentionJournal.Hooks { [self] at, _ in
            let fail = point.withLock { point in
                guard point == at else { return false }
                point = nil
                return true
            }
            if fail { throw POSIXError(.EIO) }
        }
    }
}

@Suite(.timeLimit(.minutes(1))) struct RetentionCatalogTests {
    private func root() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("retention-catalog-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return url
    }

    private func account(_ user: String) throws -> Catalog.Account {
        Catalog.Account(address: try #require(ServerAddress("https://example.invalid/abs")), userID: user)
    }

    private func identifier(_ number: Int) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-0000-0000-%012X", number))!
    }

    private func stateURL(_ parent: URL) -> URL {
        parent.appendingPathComponent("TranscriptRetention")
            .appendingPathComponent(Catalog.journalReservation.epoch.uuidString)
            .appendingPathComponent("state")
    }

    // Install generated, correctly checksummed records into the locked test catalog.
    private func install(_ entries: [JournalFormat.Entry], parent: URL) throws {
        let state = stateURL(parent)
        let original = try Data(contentsOf: state)
        let headerSize = JournalFormat.encode(
            .init(reservation: Catalog.journalReservation, generation: UUID(), revision: UUID(), state: .active)
        ).count
        var data = Data(original.prefix(headerSize))
        for entry in entries.sorted(by: { JournalFormat.less($0.scope, $1.scope) }) {
            data.append(JournalFormat.encode(entry))
        }
        data.append(contentsOf: SHA256.hash(data: data))
        let file = try FileHandle(forWritingTo: state)
        defer { try? file.close() }
        try file.truncate(atOffset: 0)
        try file.write(contentsOf: data)
        try file.synchronize()
    }

    @Test func discoveryScansAreBoundedForLargePagesAndTombstoneHistory() async throws {
        let parent = try root()
        defer { try? FileManager.default.removeItem(at: parent) }
        let scans = Mutex(0)
        var hooks = RetentionJournal.Hooks()
        hooks.scan = { scans.withLock { $0 += 1 } }
        let catalog = try Catalog(create: true, parent: parent, hooks: hooks)
        let token = try catalogValue(await catalog.recover())
        var entries: [JournalFormat.Entry] = []
        var expectedActive: [Catalog.Reservation] = []
        var expectedPending: [Catalog.Reservation] = []
        for number in 1...160 {
            let account = identifier(number)
            let epoch = identifier(1000 + number)
            let reservation = Catalog.reservation(account: account, epoch: epoch)
            entries.append(.init(scope: .init(item: account, episode: nil), candidate: epoch))
            if number.isMultiple(of: 2) {
                entries.append(.init(scope: .init(item: epoch, episode: Catalog.retirementTag), candidate: account))
                if number.isMultiple(of: 4) {
                    entries.append(.init(scope: .init(item: epoch, episode: Catalog.completionTag), candidate: account))
                } else {
                    expectedPending.append(reservation)
                }
            } else {
                expectedActive.append(reservation)
            }
        }
        for number in 2000..<2200 {
            let epoch = identifier(number)
            let account = identifier(9000 + number)
            entries.append(.init(scope: .init(item: epoch, episode: Catalog.retirementTag), candidate: account))
            entries.append(.init(scope: .init(item: epoch, episode: Catalog.completionTag), candidate: account))
        }
        try install(entries, parent: parent)

        scans.withLock { $0 = 0 }
        let firstActive = try catalogValue(await catalog.active(token: token, limit: 128))
        let activeScans = scans.withLock { $0 }
        #expect(activeScans <= 4)
        #expect(firstActive.reservations == Array(expectedActive.prefix(64)))
        let activeNext = try #require(firstActive.next)
        let lastActive = try catalogValue(await catalog.active(token: token, after: activeNext, limit: 128))
        #expect(firstActive.reservations + lastActive.reservations == expectedActive)
        #expect(lastActive.next == nil)

        scans.withLock { $0 = 0 }
        let firstPending = try catalogValue(await catalog.pending(token: token, limit: 128))
        let pendingScans = scans.withLock { $0 }
        #expect(pendingScans <= 4)
        #expect(firstPending.reservations == expectedPending)
        var cursor = try #require(firstPending.next)
        repeat {
            let page = try catalogValue(await catalog.pending(token: token, after: cursor, limit: 128))
            #expect(page.reservations.isEmpty)
            guard let next = page.next else { break }
            cursor = next
        } while true
    }

    @Test(arguments: [0, 1])
    func currentRejectsBothOwnersOfAnUnretiredEpoch(duplicate: Int) async throws {
        let parent = try root()
        defer { try? FileManager.default.removeItem(at: parent) }
        let scans = Mutex(0)
        var hooks = RetentionJournal.Hooks()
        hooks.scan = { scans.withLock { $0 += 1 } }
        let catalog = try Catalog(create: true, parent: parent, hooks: hooks)
        let token = try catalogValue(await catalog.recover())
        let owners = try [account("owner-a"), account("owner-b")]
        let unrelated = try account("unrelated")
        let epoch = identifier(1000)
        let otherEpoch = identifier(1001)
        try install(
            owners.map { .init(scope: .init(item: $0.id, episode: nil), candidate: epoch) }
                + [.init(scope: .init(item: unrelated.id, episode: nil), candidate: otherEpoch)],
            parent: parent)

        #expect(
            try catalogValue(await catalog.current(unrelated, token: token)).state
                == .active(Catalog.reservation(account: unrelated.id, epoch: otherEpoch)))
        scans.withLock { $0 = 0 }
        #expect(catalogUnavailable(await catalog.current(owners[duplicate], token: token)))
        #expect(scans.withLock { $0 } <= 4)
        #expect(catalogRejected(await catalog.current(unrelated, token: token)))
    }

    @Test func activeRejectsDuplicateEpochAcrossPageBoundaries() async throws {
        let parent = try root()
        defer { try? FileManager.default.removeItem(at: parent) }
        let catalog = try Catalog(create: true, parent: parent)
        let token = try catalogValue(await catalog.recover())
        let accounts = try (0..<4).map { try account("page-\($0)") }.sorted {
            JournalFormat.less(.init(item: $0.id, episode: nil), .init(item: $1.id, episode: nil))
        }
        let epochs = [identifier(1000), identifier(1001), identifier(1002), identifier(1002)]
        let entries = zip(accounts, epochs).map {
            JournalFormat.Entry(scope: .init(item: $0.0.id, episode: nil), candidate: $0.1)
        }
        try install(entries, parent: parent)
        let first = try catalogValue(await catalog.active(token: token, limit: 1))
        #expect(first.reservations == [Catalog.reservation(account: accounts[0].id, epoch: epochs[0])])
        let next = try #require(first.next)
        let second = try catalogValue(await catalog.active(token: token, after: next, limit: 1))
        #expect(second.reservations == [Catalog.reservation(account: accounts[1].id, epoch: epochs[1])])
        let cursor = try #require(second.next)
        #expect(catalogUnavailable(await catalog.active(token: token, after: cursor, limit: 1)))
        #expect(catalogRejected(await catalog.active(token: token, after: cursor, limit: 1)))

        let recovered = try catalogValue(await catalog.recover())
        #expect(catalogUnavailable(await catalog.active(token: recovered, limit: 128)))
        #expect(catalogRejected(await catalog.active(token: recovered)))
    }

    @Test func activeChecksOwnersBeforeTheCursorToo() async throws {
        let parent = try root()
        defer { try? FileManager.default.removeItem(at: parent) }
        let catalog = try Catalog(create: true, parent: parent)
        let token = try catalogValue(await catalog.recover())
        let accounts = try (0..<3).map { try account("cursor-\($0)") }.sorted {
            JournalFormat.less(.init(item: $0.id, episode: nil), .init(item: $1.id, episode: nil))
        }
        let epochs = [identifier(1000), identifier(1001), identifier(1002)]
        func entries(_ epochs: [UUID]) -> [JournalFormat.Entry] {
            zip(accounts, epochs).map {
                .init(scope: .init(item: $0.0.id, episode: nil), candidate: $0.1)
            }
        }
        try install(entries(epochs), parent: parent)
        let page = try catalogValue(await catalog.active(token: token, limit: 1))
        let cursor = try #require(page.next)
        // Position a cursor after the first account, then synthesize a corrupt snapshot with
        // that same revision; legitimate catalog mutations would instead invalidate the cursor.
        try install(entries([epochs[0], epochs[1], epochs[0]]), parent: parent)
        let second = try catalogValue(await catalog.active(token: token, after: cursor, limit: 1))
        let last = try #require(second.next)
        #expect(catalogUnavailable(await catalog.active(token: token, after: last, limit: 1)))
        #expect(catalogRejected(await catalog.active(token: token)))
    }

    @Test(
        arguments: [
            "retire", "retireExisting", "retireWrongOwner", "pending", "pendingWrongOwner",
            "cleanup", "cleanupExisting", "cleanupWrongOwner",
        ])
    func retirementWorkRejectsAmbiguousOwners(operation: String) async throws {
        let parent = try root()
        defer { try? FileManager.default.removeItem(at: parent) }
        let catalog = try Catalog(create: true, parent: parent)
        let token = try catalogValue(await catalog.recover())
        let account = identifier(1)
        let other = identifier(2)
        let epoch = identifier(1000)
        let reservation = Catalog.reservation(account: account, epoch: epoch)
        var entries: [JournalFormat.Entry] = [
            .init(scope: .init(item: other, episode: nil), candidate: epoch)
        ]
        if !operation.hasSuffix("WrongOwner") {
            entries.append(.init(scope: .init(item: account, episode: nil), candidate: epoch))
        }
        if operation != "retire" {
            entries.append(.init(scope: .init(item: epoch, episode: Catalog.retirementTag), candidate: account))
        }
        if operation == "cleanupExisting" {
            entries.append(.init(scope: .init(item: epoch, episode: Catalog.completionTag), candidate: account))
        }
        try install(entries, parent: parent)
        let before = try Data(contentsOf: stateURL(parent))
        switch operation {
        case "retire", "retireExisting", "retireWrongOwner":
            #expect(catalogUnavailable(await catalog.retire(reservation, token: token)))
        case "pending", "pendingWrongOwner":
            #expect(catalogUnavailable(await catalog.pending(token: token)))
        default:
            #expect(catalogUnavailable(await catalog.cleanupCompleted(reservation, token: token)))
        }
        #expect(try Data(contentsOf: stateURL(parent)) == before)
        #expect(catalogRejected(await catalog.pending(token: token)))
    }

    @Test func pendingChecksOwnershipBeyondTheCurrentPage() async throws {
        let parent = try root()
        defer { try? FileManager.default.removeItem(at: parent) }
        let scans = Mutex(0)
        var hooks = RetentionJournal.Hooks()
        hooks.scan = { scans.withLock { $0 += 1 } }
        let catalog = try Catalog(create: true, parent: parent, hooks: hooks)
        let token = try catalogValue(await catalog.recover())
        let account = identifier(1)
        let other = identifier(2)
        let first = identifier(1000)
        let second = identifier(1001)
        try install(
            [
                .init(scope: .init(item: account, episode: nil), candidate: second),
                .init(scope: .init(item: other, episode: nil), candidate: second),
                .init(scope: .init(item: first, episode: Catalog.retirementTag), candidate: account),
                .init(scope: .init(item: second, episode: Catalog.retirementTag), candidate: account),
            ], parent: parent)
        scans.withLock { $0 = 0 }
        let page = try catalogValue(await catalog.pending(token: token, limit: 1))
        #expect(scans.withLock { $0 } <= 4)
        #expect(page.reservations == [Catalog.reservation(account: account, epoch: first)])
        let cursor = try #require(page.next)
        #expect(catalogUnavailable(await catalog.pending(token: token, after: cursor, limit: 1)))
        #expect(catalogRejected(await catalog.pending(token: token)))
    }

    @Test func mismatchedCompletionInvalidatesTokenBeforeAnyFurtherMutation() async throws {
        let parent = try root()
        defer { try? FileManager.default.removeItem(at: parent) }
        let catalog = try Catalog(create: true, parent: parent)
        let token = try catalogValue(await catalog.recover())
        let account = identifier(1)
        let epoch = identifier(1000)
        let reservation = Catalog.reservation(account: account, epoch: epoch)
        let unrelated = try self.account("mutation")
        let observed = try catalogValue(await catalog.current(unrelated, token: token))
        try install(
            [
                .init(scope: .init(item: account, episode: nil), candidate: epoch),
                .init(scope: .init(item: epoch, episode: Catalog.retirementTag), candidate: account),
                .init(scope: .init(item: epoch, episode: Catalog.completionTag), candidate: identifier(2)),
            ], parent: parent)
        let before = try Data(contentsOf: stateURL(parent))
        #expect(catalogUnavailable(await catalog.cleanupCompleted(reservation, token: token)))
        #expect(catalogRejected(await catalog.activate(unrelated, replacing: nil, observed: observed)))
        #expect(try Data(contentsOf: stateURL(parent)) == before)
    }

    @Test func orphanCompletionCannotBeTurnedIntoRetirement() async throws {
        let parent = try root()
        defer { try? FileManager.default.removeItem(at: parent) }
        let catalog = try Catalog(create: true, parent: parent)
        let token = try catalogValue(await catalog.recover())
        let account = identifier(1)
        let epoch = identifier(1000)
        try install(
            [
                .init(scope: .init(item: account, episode: nil), candidate: epoch),
                .init(scope: .init(item: epoch, episode: Catalog.completionTag), candidate: account),
            ], parent: parent)
        let before = try Data(contentsOf: stateURL(parent))
        #expect(
            catalogUnavailable(await catalog.retire(Catalog.reservation(account: account, epoch: epoch), token: token)))
        #expect(catalogRejected(await catalog.pending(token: token)))
        #expect(try Data(contentsOf: stateURL(parent)) == before)
    }

    @Test func replacementRejectsAnAmbiguouslyOwnedPreviousEpoch() async throws {
        let parent = try root()
        defer { try? FileManager.default.removeItem(at: parent) }
        let catalog = try Catalog(create: true, parent: parent)
        let token = try catalogValue(await catalog.recover())
        let account = try account("replace")
        let other = identifier(2)
        let epoch = identifier(1000)
        let previous = Catalog.reservation(account: account.id, epoch: epoch)
        let entries: [JournalFormat.Entry] = [
            .init(scope: .init(item: account.id, episode: nil), candidate: epoch),
            .init(scope: .init(item: epoch, episode: Catalog.retirementTag), candidate: account.id),
        ]
        try install(entries, parent: parent)
        let observed = try catalogValue(await catalog.current(account, token: token))
        // Preserve the revision to exercise a stale observation against synthetic corruption.
        try install(entries + [.init(scope: .init(item: other, episode: nil), candidate: epoch)], parent: parent)
        let before = try Data(contentsOf: stateURL(parent))
        #expect(catalogUnavailable(await catalog.activate(account, replacing: previous, observed: observed)))
        #expect(try Data(contentsOf: stateURL(parent)) == before)
        #expect(catalogRejected(await catalog.current(account, token: token)))
    }

    @Test func activationDoesNotReuseAnOrphanCompletionEpoch() async throws {
        let parent = try root()
        defer { try? FileManager.default.removeItem(at: parent) }
        let journal = try RetentionJournal(reservation: Catalog.journalReservation, create: true, parent: parent)
        let (token, _) = try catalogValue(await journal.recover())
        _ = try catalogValue(await journal.admit(token))
        let account = try account("new")
        let observed = try catalogValue(await journal.catalogCurrent(account, token: token))
        let epoch = identifier(1000)
        try install(
            [.init(scope: .init(item: epoch, episode: Catalog.completionTag), candidate: account.id)], parent: parent)
        let before = try Data(contentsOf: stateURL(parent))
        #expect(
            catalogUnavailable(await journal.catalogActivate(account, replacing: nil, epoch: epoch, observed: observed))
        )
        #expect(catalogRejected(await journal.catalogCurrent(account, token: token)))
        #expect(try Data(contentsOf: stateURL(parent)) == before)
    }

    @Test(arguments: ["currentOrphan", "activeOrphan", "currentMismatch", "activeMismatch"])
    func discoveryRejectsInconsistentCompletion(operation: String) async throws {
        let parent = try root()
        defer { try? FileManager.default.removeItem(at: parent) }
        let catalog = try Catalog(create: true, parent: parent)
        let token = try catalogValue(await catalog.recover())
        let account = try account("completion")
        let epoch = identifier(1000)
        var entries: [JournalFormat.Entry] = [
            .init(scope: .init(item: account.id, episode: nil), candidate: epoch),
            .init(scope: .init(item: epoch, episode: Catalog.completionTag), candidate: identifier(2)),
        ]
        if operation.hasSuffix("Mismatch") {
            entries.append(.init(scope: .init(item: epoch, episode: Catalog.retirementTag), candidate: account.id))
        }
        try install(entries, parent: parent)
        if operation.hasPrefix("current") {
            #expect(catalogUnavailable(await catalog.current(account, token: token)))
        } else {
            #expect(catalogUnavailable(await catalog.active(token: token)))
        }
        #expect(catalogRejected(await catalog.pending(token: token)))
    }

    @Test(arguments: ["completion", "retirement", "duplicateEpoch", "reservedEpoch", "pendingTag", "activeTag"])
    func discoveryRejectsMalformedCatalogRecords(kind: String) async throws {
        let parent = try root()
        defer { try? FileManager.default.removeItem(at: parent) }
        let catalog = try Catalog(create: true, parent: parent)
        let token = try catalogValue(await catalog.recover())
        let account = identifier(1)
        let epoch = identifier(1000)
        var entries: [JournalFormat.Entry] = [
            .init(
                scope: .init(item: account, episode: nil),
                candidate: kind == "reservedEpoch" ? Catalog.journalReservation.epoch : epoch),
            .init(
                scope: .init(item: epoch, episode: Catalog.retirementTag),
                candidate: kind == "retirement" ? identifier(2) : account),
        ]
        if kind == "completion" {
            entries.append(.init(scope: .init(item: epoch, episode: Catalog.completionTag), candidate: identifier(2)))
        }
        if kind == "duplicateEpoch" {
            entries.append(.init(scope: .init(item: identifier(2), episode: nil), candidate: epoch))
        }
        if kind.hasSuffix("Tag") {
            entries.append(.init(scope: .init(item: identifier(9999), episode: identifier(3)), candidate: account))
        }
        try install(entries, parent: parent)
        if ["retirement", "duplicateEpoch", "reservedEpoch", "activeTag"].contains(kind) {
            #expect(catalogUnavailable(await catalog.active(token: token, limit: 2)))
        } else {
            #expect(catalogUnavailable(await catalog.pending(token: token, limit: 1)))
        }
        #expect(catalogRejected(await catalog.active(token: token)))
    }

    @Test func malformedLookaheadIsCheckedOnlyWhenItsPageIsVisited() async throws {
        let parent = try root()
        defer { try? FileManager.default.removeItem(at: parent) }
        let catalog = try Catalog(create: true, parent: parent)
        let token = try catalogValue(await catalog.recover())
        let account = identifier(1)
        let first = identifier(1000)
        let second = identifier(1001)
        try install(
            [
                .init(scope: .init(item: first, episode: Catalog.retirementTag), candidate: account),
                .init(scope: .init(item: second, episode: Catalog.retirementTag), candidate: account),
                .init(scope: .init(item: second, episode: Catalog.completionTag), candidate: identifier(2)),
            ], parent: parent)
        let page = try catalogValue(await catalog.pending(token: token, limit: 1))
        #expect(page.reservations == [Catalog.reservation(account: account, epoch: first)])
        let next = try #require(page.next)
        #expect(catalogUnavailable(await catalog.pending(token: token, after: next, limit: 1)))
        #expect(catalogRejected(await catalog.pending(token: token)))
    }

    @Test func epochCollisionNeverReassignsActiveOrRetiredEpoch() async throws {
        let parent = try root()
        defer { try? FileManager.default.removeItem(at: parent) }
        let journal = try RetentionJournal(reservation: Catalog.journalReservation, create: true, parent: parent)
        let (token, _) = try catalogValue(await journal.recover())
        _ = try catalogValue(await journal.admit(token))
        let a = try account("a")
        let b = try account("b")
        let epoch = UUID()
        let emptyA = try catalogValue(await journal.catalogCurrent(a, token: token))
        let first = try catalogValue(await journal.catalogActivate(a, replacing: nil, epoch: epoch, observed: emptyA))
        let emptyB = try catalogValue(await journal.catalogCurrent(b, token: token))
        #expect(catalogRejected(await journal.catalogActivate(b, replacing: nil, epoch: epoch, observed: emptyB)))
        _ = try catalogValue(await journal.catalogRetire(first, token: token))
        let nextB = try catalogValue(await journal.catalogCurrent(b, token: token))
        #expect(catalogRejected(await journal.catalogActivate(b, replacing: nil, epoch: epoch, observed: nextB)))
        let retiredA = try catalogValue(await journal.catalogCurrent(a, token: token))
        #expect(catalogRejected(await journal.catalogActivate(a, replacing: first, epoch: epoch, observed: retiredA)))
    }

    @Test func catalogOperationsRejectAnOrdinaryEpochJournal() async throws {
        let parent = try root()
        defer { try? FileManager.default.removeItem(at: parent) }
        let reservation = RetentionJournal.Reservation.fresh(account: UUID())
        let journal = try RetentionJournal(reservation: reservation, create: true, parent: parent)
        let (token, _) = try catalogValue(await journal.recover())
        let revision = try catalogValue(await journal.admit(token))
        let a = try account("a")
        #expect(catalogRejected(await journal.catalogCurrent(a, token: token)))
        let catalog = try Catalog(create: true, parent: parent)
        let catalogToken = try catalogValue(await catalog.recover())
        let observation = try catalogValue(await catalog.current(a, token: catalogToken))
        #expect(catalogRejected(await journal.catalogActivate(a, replacing: nil, epoch: UUID(), observed: observation)))
        #expect(catalogRejected(await journal.catalogRetire(reservation, token: token)))
        #expect(catalogRejected(await journal.catalogCleanupCompleted(reservation, token: token)))
        #expect(catalogRejected(await journal.catalogPending(token: token, after: nil, limit: 1)))
        #expect(catalogRejected(await journal.catalogActive(token: token, after: nil, limit: 1)))
        _ = try catalogValue(await journal.retire(token, expected: .active(revision)))
    }

    @Test func identityUsesNormalizedServerAndUser() throws {
        let a = Catalog.Account(address: try #require(ServerAddress("HTTPS://EXAMPLE.INVALID:443/abs/")), userID: "u")
        #expect(a == (try account("u")))
        #expect(a != (try account("U")))
        let differentServer = Catalog.Account(
            address: try #require(ServerAddress("https://other.invalid/abs")), userID: "u")
        #expect(a != differentServer)
    }

    @Test func canonicallyEquivalentUserIDsShareRetirementWithoutMergingDistinctKeys() async throws {
        let parent = try root()
        defer { try? FileManager.default.removeItem(at: parent) }
        let catalog = try Catalog(create: true, parent: parent)
        let token = try catalogValue(await catalog.recover())
        let composed = try account("caf\u{00E9}")
        let decomposed = try account("cafe\u{0301}")
        #expect("caf\u{00E9}" == "cafe\u{0301}")
        #expect(composed == decomposed)
        #expect(composed != (try account("caf\u{00C9}")))
        #expect(composed != (try account("cafe")))
        #expect((try account("\u{FB01}")) != (try account("fi")))
        #expect((try account("\u{AC00}")) == (try account("\u{1100}\u{1161}")))
        let composedAddress = try #require(ServerAddress("https://example.invalid/\u{00E9}"))
        let decomposedAddress = try #require(ServerAddress("https://example.invalid/e\u{0301}"))
        #expect(composedAddress.description != decomposedAddress.description)
        #expect(
            Catalog.Account(address: composedAddress, userID: "u")
                != Catalog.Account(address: decomposedAddress, userID: "u"))
        let first = try catalogValue(await attempt(catalog, composed, replacing: nil, token: token))
        #expect(try catalogValue(await catalog.current(decomposed, token: token)).state == .active(first))
        _ = try catalogValue(await catalog.retire(first, token: token))
        #expect(try catalogValue(await catalog.current(decomposed, token: token)).state == .retired(first))
    }

    @Test func retirementReentryAndIndependentAccountsPersist() async throws {
        let parent = try root()
        defer { try? FileManager.default.removeItem(at: parent) }
        let untouched = parent.appendingPathComponent("unrelated-data")
        try Data([1, 2, 3]).write(to: untouched)
        let a = try account("a")
        let b = try account("b")
        var catalog: Catalog? = try Catalog(create: true, parent: parent)
        let token = try catalogValue(await #require(catalog).recover())
        #expect(try catalogValue(await #require(catalog).current(a, token: token)).state == .empty)
        let first = try catalogValue(await attempt(#require(catalog), a, replacing: nil, token: token))
        let other = try catalogValue(await attempt(#require(catalog), b, replacing: nil, token: token))
        #expect(try catalogRejected(await attempt(#require(catalog), a, replacing: first, token: token)))
        _ = try catalogValue(await #require(catalog).retire(first, token: token))
        #expect(try catalogValue(await #require(catalog).current(a, token: token)).state == .retired(first))
        let second = try catalogValue(await attempt(#require(catalog), a, replacing: first, token: token))
        #expect(second != first)
        _ = try catalogValue(await #require(catalog).retire(first, token: token))
        #expect(try catalogValue(await #require(catalog).current(a, token: token)).state == .active(second))
        #expect(try catalogValue(await #require(catalog).current(b, token: token)).state == .active(other))
        catalog = nil

        catalog = try Catalog(create: false, parent: parent)
        let reopened = try catalogValue(await #require(catalog).recover())
        #expect(try catalogRejected(await #require(catalog).current(a, token: token)))
        #expect(try catalogValue(await #require(catalog).current(a, token: reopened)).state == .active(second))
        #expect(try catalogValue(await #require(catalog).current(b, token: reopened)).state == .active(other))
        let page = try catalogValue(await #require(catalog).pending(token: reopened))
        #expect(page.reservations == [first])
        _ = try catalogValue(await #require(catalog).cleanupCompleted(first, token: reopened))
        #expect(try catalogValue(await #require(catalog).pending(token: reopened)).reservations.isEmpty)
        #expect(try Data(contentsOf: untouched) == Data([1, 2, 3]))
        #expect(try catalogRejected(await attempt(#require(catalog), a, replacing: first, token: reopened)))
    }

    @Test func overlapIsSerializedAndStaleRetirementCannotRetireReplacement() async throws {
        let parent = try root()
        defer { try? FileManager.default.removeItem(at: parent) }
        let catalog = try Catalog(create: true, parent: parent)
        let token = try catalogValue(await catalog.recover())
        let a = try account("a")
        let first = try catalogValue(await attempt(catalog, a, replacing: nil, token: token))
        let stale = try catalogValue(await catalog.current(a, token: token))
        async let retired = catalog.retire(first, token: token)
        async let early = catalog.activate(a, replacing: first, observed: stale)
        _ = try catalogValue(await retired)
        #expect(catalogRejected(await early))
        #expect(catalogRejected(await catalog.activate(a, replacing: first, observed: stale)))
        let second = try catalogValue(await attempt(catalog, a, replacing: first, token: token))
        _ = try catalogValue(await catalog.retire(first, token: token))
        #expect(try catalogValue(await catalog.current(a, token: token)).state == .active(second))
        _ = try catalogValue(await catalog.retire(second, token: token))
        let current = try catalogValue(await catalog.current(a, token: token))
        async let x = catalog.activate(a, replacing: second, observed: current)
        async let y = catalog.activate(a, replacing: second, observed: current)
        let (one, two) = await (x, y)
        #expect(catalogRejected(one) != catalogRejected(two))
        if case .value = one {} else if case .value = two {} else { Issue.record("No replacement succeeded") }
    }

    @Test(arguments: [RetentionJournal.FaultPoint.written, .renamed])
    func ambiguousRetirementRequiresRecovery(point: RetentionJournal.FaultPoint) async throws {
        let parent = try root()
        defer { try? FileManager.default.removeItem(at: parent) }
        let fault = CatalogFault()
        let a = try account("a")
        var catalog: Catalog? = try Catalog(create: true, parent: parent, hooks: fault.hooks)
        let token = try catalogValue(await #require(catalog).recover())
        let first = try catalogValue(await attempt(#require(catalog), a, replacing: nil, token: token))
        fault.point.withLock { $0 = point }
        #expect(try catalogIndeterminate(await #require(catalog).retire(first, token: token)))
        #expect(try catalogRejected(await #require(catalog).current(a, token: token)))
        catalog = nil
        catalog = try Catalog(create: false, parent: parent, hooks: fault.hooks)
        let recovered = try catalogValue(await #require(catalog).recover())
        let state = try catalogValue(await #require(catalog).current(a, token: recovered)).state
        if point == .written {
            #expect(state == .active(first))
            #expect(try catalogValue(await #require(catalog).pending(token: recovered)).reservations.isEmpty)
            _ = try catalogValue(await #require(catalog).retire(first, token: recovered))
        } else {
            #expect(state == .retired(first))
        }
        #expect(try catalogValue(await #require(catalog).pending(token: recovered)).reservations == [first])
        _ = try catalogValue(await attempt(#require(catalog), a, replacing: first, token: recovered))
    }

    @Test(arguments: [RetentionJournal.FaultPoint.written, .renamed])
    func ambiguousReplacementPreservesRetirementWork(point: RetentionJournal.FaultPoint) async throws {
        let parent = try root()
        defer { try? FileManager.default.removeItem(at: parent) }
        let fault = CatalogFault()
        let a = try account("a")
        var catalog: Catalog? = try Catalog(create: true, parent: parent, hooks: fault.hooks)
        let token = try catalogValue(await #require(catalog).recover())
        let first = try catalogValue(await attempt(#require(catalog), a, replacing: nil, token: token))
        _ = try catalogValue(await #require(catalog).retire(first, token: token))
        let observed = try catalogValue(await #require(catalog).current(a, token: token))
        fault.point.withLock { $0 = point }
        #expect(try catalogIndeterminate(await #require(catalog).activate(a, replacing: first, observed: observed)))
        catalog = nil
        catalog = try Catalog(create: false, parent: parent, hooks: fault.hooks)
        let recovered = try catalogValue(await #require(catalog).recover())
        let state = try catalogValue(await #require(catalog).current(a, token: recovered)).state
        if point == .written {
            #expect(state == .retired(first))
        } else if case .active(let replacement) = state {
            #expect(replacement != first)
        } else {
            Issue.record("Replacement did not survive the rename")
        }
        #expect(try catalogValue(await #require(catalog).pending(token: recovered)).reservations == [first])
    }

    @Test func pagingRejectsMutationAndCompletionNeverRemovesTombstone() async throws {
        let parent = try root()
        defer { try? FileManager.default.removeItem(at: parent) }
        let catalog = try Catalog(create: true, parent: parent)
        let token = try catalogValue(await catalog.recover())
        let a = try account("a")
        let first = try catalogValue(await attempt(catalog, a, replacing: nil, token: token))
        _ = try catalogValue(await catalog.retire(first, token: token))
        let second = try catalogValue(await attempt(catalog, a, replacing: first, token: token))
        _ = try catalogValue(await catalog.retire(second, token: token))
        let page = try catalogValue(await catalog.pending(token: token, limit: 1))
        let cursor = try #require(page.next)
        let next = try catalogValue(await catalog.pending(token: token, after: cursor, limit: 1))
        #expect(
            Set(page.reservations.map(\.epoch) + next.reservations.map(\.epoch)) == Set([first.epoch, second.epoch]))
        _ = try catalogValue(await catalog.cleanupCompleted(first, token: token))
        #expect(catalogRejected(await catalog.pending(token: token, after: cursor, limit: 1)))
        #expect(try catalogRejected(await attempt(catalog, a, replacing: first, token: token)))
        _ = try catalogValue(await attempt(catalog, a, replacing: second, token: token))
        #expect(
            catalogRejected(
                await catalog.cleanupCompleted(
                    .init(account: first.account, epoch: first.epoch, nonce: UUID()), token: token)))
    }

    @Test func activeDiscoveryIsBoundedFencedAndExcludesRetiredAccounts() async throws {
        let parent = try root()
        defer { try? FileManager.default.removeItem(at: parent) }
        var catalog: Catalog? = try Catalog(create: true, parent: parent)
        let token = try catalogValue(await #require(catalog).recover())
        let a = try account("a")
        let b = try account("b")
        let c = try account("c")
        #expect(try catalogRejected(await #require(catalog).active(token: token, limit: 0)))
        let first = try catalogValue(await attempt(#require(catalog), a, replacing: nil, token: token))
        let second = try catalogValue(await attempt(#require(catalog), b, replacing: nil, token: token))
        let third = try catalogValue(await attempt(#require(catalog), c, replacing: nil, token: token))
        _ = try catalogValue(await #require(catalog).retire(second, token: token))
        var cursor: Catalog.ActiveCursor?
        var discovered: [Catalog.Reservation] = []
        repeat {
            let page = try catalogValue(await #require(catalog).active(token: token, after: cursor, limit: 1))
            discovered.append(contentsOf: page.reservations)
            cursor = page.next
        } while cursor != nil
        #expect(Set(discovered.map(\.epoch)) == Set([first.epoch, third.epoch]))
        let page = try catalogValue(await #require(catalog).active(token: token, limit: 1))
        let stale = try #require(page.next)
        _ = try catalogValue(await #require(catalog).retire(first, token: token))
        #expect(try catalogRejected(await #require(catalog).active(token: token, after: stale, limit: 1)))
        catalog = nil
        catalog = try Catalog(create: false, parent: parent)
        let recovered = try catalogValue(await #require(catalog).recover())
        #expect(try catalogRejected(await #require(catalog).active(token: token)))
        #expect(try catalogRejected(await #require(catalog).active(token: recovered, after: stale, limit: 1)))
        let pageAfterReopen = try catalogValue(await #require(catalog).active(token: recovered))
        #expect(pageAfterReopen.reservations == [third])
        let pending = try catalogValue(await #require(catalog).pending(token: recovered))
        #expect(Set(pending.reservations.map(\.epoch)) == Set([first.epoch, second.epoch]))
    }

    @Test func missingBusyAndCorruptAuthorityFailClosed() async throws {
        let parent = try root()
        defer { try? FileManager.default.removeItem(at: parent) }
        #expect(throws: (any Error).self) { try Catalog(create: false, parent: parent) }
        var catalog: Catalog? = try Catalog(create: true, parent: parent)
        let token = try catalogValue(await #require(catalog).recover())
        let a = try account("a")
        _ = try catalogValue(await attempt(#require(catalog), a, replacing: nil, token: token))
        #expect(throws: RetentionJournal.OpenError.busy) { try Catalog(create: false, parent: parent) }
        catalog = nil
        let state = parent.appendingPathComponent("TranscriptRetention")
            .appendingPathComponent(Catalog.journalReservation.epoch.uuidString)
            .appendingPathComponent("state")
        try Data([0]).write(to: state)
        catalog = try Catalog(create: false, parent: parent)
        if case .unavailable = try await #require(catalog).recover() {
        } else {
            Issue.record("Corrupt catalog was accepted")
        }
    }
}
