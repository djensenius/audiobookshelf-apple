import ABSCore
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
