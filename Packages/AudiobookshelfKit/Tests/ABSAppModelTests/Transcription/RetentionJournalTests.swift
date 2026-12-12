import Darwin
import Foundation
import Synchronization
import Testing

@testable import ABSAppModel

private typealias Journal = RetentionJournal

private struct MissingValue: Error {}

private func value<T>(_ result: Journal.Result<T>) throws -> T {
    guard case .value(let value) = result else { throw MissingValue() }
    return value
}

private func rejected<T>(_ result: Journal.Result<T>) -> Bool {
    if case .rejected = result { return true }
    return false
}

private func indeterminate<T>(_ result: Journal.Result<T>) -> Bool {
    if case .indeterminate = result { return true }
    return false
}

private func unavailable<T>(_ result: Journal.Result<T>) -> Bool {
    if case .unavailable = result { return true }
    return false
}

private final class Injection: Sendable {
    struct State: Sendable {
        var fail: Journal.FaultPoint?
        var emptyAndProtected: [Bool] = []
    }

    let state = Mutex(State())
    let epochDirectory: URL

    init(parent: URL, reservation: Journal.Reservation) {
        epochDirectory = parent.appendingPathComponent("TranscriptRetention", isDirectory: true)
            .appendingPathComponent(reservation.epoch.uuidString, isDirectory: true)
    }

    var hooks: Journal.Hooks {
        Journal.Hooks { [self] point, fd in
            if point == .protectedEmptyFile {
                var info = stat()
                let empty = fstat(fd, &info) == 0 && info.st_size == 0
                let names = (try? FileManager.default.contentsOfDirectory(atPath: epochDirectory.path)) ?? []
                let pending = names.filter { $0.hasPrefix(".pending-") }
                let protection =
                    pending.count == 1
                    && (try? epochDirectory.appendingPathComponent(pending[0])
                        .resourceValues(forKeys: [.fileProtectionKey]).fileProtection)
                        == .completeUntilFirstUserAuthentication
                let valid = empty && protection && fcntl(fd, F_GETPROTECTIONCLASS) == JournalFiles.protectionClassC
                state.withLock { $0.emptyAndProtected.append(valid) }
            }
            let shouldFail = state.withLock { state in
                if state.fail == point {
                    state.fail = nil
                    return true
                }
                return false
            }
            if shouldFail { throw POSIXError(.EIO) }
        }
    }

    func failOnce(_ point: Journal.FaultPoint) {
        state.withLock { $0.fail = point }
    }
}

private actor RetentionJournalGate {
    private var held: [CheckedContinuation<Void, Never>] = []
    private var started: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        await withCheckedContinuation { continuation in
            held.append(continuation)
            let waiters = started
            started.removeAll()
            for waiter in waiters { waiter.resume() }
        }
    }

    func waitForStart() async {
        if !held.isEmpty { return }
        await withCheckedContinuation { started.append($0) }
    }

    func release() {
        let waiters = held
        held.removeAll()
        for waiter in waiters { waiter.resume() }
    }
}

@Suite(.timeLimit(.minutes(1))) struct RetentionJournalTests {
    private func root() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("retention-tests-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return url
    }

    private func scope(episode: Bool = false) -> Journal.Scope {
        Journal.Scope(item: UUID(), episode: episode ? UUID() : nil)
    }

    @Test func mismatchedDescriptorClassFailsBeforeAnyContent() throws {
        let parent = try root()
        defer { try? FileManager.default.removeItem(at: parent) }
        let directory = open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        #expect(directory >= 0)
        guard directory >= 0 else { throw MissingValue() }
        defer { close(directory) }
        let visits = Mutex(0)
        let hooks = Journal.Hooks(
            visit: { _, _ in visits.withLock { $0 += 1 } },
            getProtectionClass: { _ in 4 },
            setProtectionClass: { _, _ in 0 })
        do {
            let fd = try JournalFiles.createProtected(
                directory: directory, directoryURL: parent, name: "staging", hooks: hooks)
            defer { close(fd) }
            Issue.record("A nonzero mismatched descriptor class was accepted")
        } catch {
            #expect(visits.withLock { $0 } == 0)
            #expect(!FileManager.default.fileExists(atPath: parent.appendingPathComponent("staging").path))
        }
    }

    @Test func changedDescriptorClassAfterSetFailsBeforeAnyContent() throws {
        let parent = try root()
        defer { try? FileManager.default.removeItem(at: parent) }
        let directory = open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        #expect(directory >= 0)
        guard directory >= 0 else { throw MissingValue() }
        defer { close(directory) }
        let reads = Mutex(0)
        let assigned = Mutex<Int32?>(nil)
        let visits = Mutex(0)
        let hooks = Journal.Hooks(
            visit: { _, _ in visits.withLock { $0 += 1 } },
            getProtectionClass: { _ in
                reads.withLock { count in
                    count += 1
                    return count == 1 ? 3 : 4
                }
            },
            setProtectionClass: { _, value in
                assigned.withLock { $0 = value }
                return 0
            })
        #expect(throws: (any Error).self) {
            let fd = try JournalFiles.createProtected(
                directory: directory, directoryURL: parent, name: "staging", hooks: hooks)
            close(fd)
        }
        #expect(assigned.withLock { $0 } == 3)
        #expect(reads.withLock { $0 } == 2)
        #expect(visits.withLock { $0 } == 0)
        #expect(!FileManager.default.fileExists(atPath: parent.appendingPathComponent("staging").path))
    }

    @Test func existingFileWithMismatchedDescriptorClassFailsClosed() throws {
        let parent = try root()
        defer { try? FileManager.default.removeItem(at: parent) }
        let directory = open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        #expect(directory >= 0)
        guard directory >= 0 else { throw MissingValue() }
        defer { close(directory) }
        let fd = try JournalFiles.createProtected(
            directory: directory, directoryURL: parent, name: "state", hooks: .init())
        close(fd)
        let hooks = Journal.Hooks(getProtectionClass: { _ in 4 })
        #expect(throws: (any Error).self) {
            let opened = try JournalFiles.openProtected(
                directory: directory, directoryURL: parent, name: "state", hooks: hooks)
            close(opened)
        }
    }

    @Test func independentScopesReplacementAndRetirement() async throws {
        let parent = try root()
        defer { try? FileManager.default.removeItem(at: parent) }
        let reservation = Journal.Reservation.fresh(account: UUID())
        let journal = try Journal(reservation: reservation, create: true, parent: parent)
        let (token, initial) = try value(await journal.recover())
        #expect(initial == .reserved)
        _ = try value(await journal.admit(token))
        let book = scope()
        let episode = Journal.Scope(item: book.item, episode: UUID())
        let first = UUID()
        let second = UUID()
        let replacement = UUID()

        let bookMissing = try value(await journal.read(scope: book, token: token))
        #expect(bookMissing.candidate == nil)
        _ = try value(await journal.select(first, replacing: bookMissing))
        let episodeMissing = try value(await journal.read(scope: episode, token: token))
        _ = try value(await journal.select(second, replacing: episodeMissing))
        let oldBook = try value(await journal.read(scope: book, token: token))
        let oldEpisode = try value(await journal.read(scope: episode, token: token))
        #expect(oldBook.candidate == first)
        #expect(oldEpisode.candidate == second)

        let revision = try value(await journal.select(replacement, replacing: oldBook))
        #expect(rejected(await journal.select(UUID(), replacing: oldBook)))
        #expect(try value(await journal.validate(oldEpisode)) == false)
        #expect(try value(await journal.read(scope: book, token: token)).candidate == replacement)
        #expect(try value(await journal.read(scope: episode, token: token)).candidate == second)
        _ = try value(await journal.retire(token, expected: .active(revision)))
        #expect(try value(await journal.validate(oldBook)) == false)
        #expect(rejected(await journal.read(scope: episode, token: token)))
        let (newToken, authority) = try value(await journal.recover())
        #expect(authority == .retired)
        #expect(rejected(await journal.admit(newToken)))
        #expect(rejected(await journal.select(UUID(), replacing: oldBook)))
    }

    @Test func reservationRetirementDominatesLateAdmissionAndNewEpochIsIndependent() async throws {
        let parent = try root()
        defer { try? FileManager.default.removeItem(at: parent) }
        let account = UUID()
        let oldReservation = Journal.Reservation.fresh(account: account)
        let newReservation = Journal.Reservation.fresh(account: account)
        let old = try Journal(reservation: oldReservation, create: true, parent: parent)
        let new = try Journal(reservation: newReservation, create: true, parent: parent)
        let (oldToken, authority) = try value(await old.recover())
        let (newToken, _) = try value(await new.recover())
        _ = try value(await old.retire(oldToken, expected: authority))
        #expect(rejected(await old.admit(oldToken)))
        _ = try value(await new.admit(newToken))
        let ticket = try value(await new.read(scope: scope(), token: newToken))
        let candidate = UUID()
        _ = try value(await new.select(candidate, replacing: ticket))
        let (_, retired) = try value(await old.recover())
        #expect(retired == .retired)
        #expect(try value(await new.read(scope: ticket.scope, token: newToken)).candidate == candidate)
    }

    @Test func admissionWinningRequiresRetirementToObserveItsRevision() async throws {
        let parent = try root()
        defer { try? FileManager.default.removeItem(at: parent) }
        let reservation = Journal.Reservation.fresh(account: UUID())
        let journal = try Journal(reservation: reservation, create: true, parent: parent)
        let (token, initial) = try value(await journal.recover())
        let revision = try value(await journal.admit(token))
        #expect(rejected(await journal.retire(token, expected: initial)))
        #expect(rejected(await journal.admit(token)))
        let (recovered, authority) = try value(await journal.recover())
        #expect(authority == .active(revision))
        _ = try value(await journal.retire(recovered, expected: authority))
        let (_, retired) = try value(await journal.recover())
        #expect(retired == .retired)
    }

    @Test func competingWritesCompareRevisionAndScope() async throws {
        let parent = try root()
        defer { try? FileManager.default.removeItem(at: parent) }
        let reservation = Journal.Reservation.fresh(account: UUID())
        let journal = try Journal(reservation: reservation, create: true, parent: parent)
        let (token, _) = try value(await journal.recover())
        _ = try value(await journal.admit(token))
        let selectedScope = scope()
        let ticket = try value(await journal.read(scope: selectedScope, token: token))
        let a = UUID()
        let b = UUID()
        async let first = journal.select(a, replacing: ticket)
        async let second = journal.select(b, replacing: ticket)
        let results = await (first, second)
        let firstWon: Bool
        if case .value = results.0 {
            #expect(rejected(results.1))
            firstWon = true
        } else {
            #expect(rejected(results.0))
            _ = try value(results.1)
            firstWon = false
        }
        #expect(try value(await journal.read(scope: selectedScope, token: token)).candidate == (firstWon ? a : b))
    }

    @Test(arguments: [
        Journal.FaultPoint.protectedEmptyFile, .written, .fileSynced, .renamed, .directorySynced,
    ])
    fileprivate func ambiguousWriteRequiresRecoveryAndRejectsQueuedOldGeneration(point: Journal.FaultPoint) async throws
    {
        let parent = try root()
        defer { try? FileManager.default.removeItem(at: parent) }
        let reservation = Journal.Reservation.fresh(account: UUID())
        let injection = Injection(parent: parent, reservation: reservation)
        let journal = try Journal(reservation: reservation, create: true, parent: parent, hooks: injection.hooks)
        let (token, _) = try value(await journal.recover())
        _ = try value(await journal.admit(token))
        let selectedScope = scope(episode: true)
        let before = UUID()
        let after = UUID()
        let missing = try value(await journal.read(scope: selectedScope, token: token))
        _ = try value(await journal.select(before, replacing: missing))
        let ticket = try value(await journal.read(scope: selectedScope, token: token))
        let gate = RetentionJournalGate()
        let queued = Task {
            await gate.wait()
            return await journal.select(UUID(), replacing: ticket)
        }
        await gate.waitForStart()
        injection.failOnce(point)
        #expect(indeterminate(await journal.select(after, replacing: ticket)))
        #expect(rejected(await journal.read(scope: selectedScope, token: token)))
        #expect(try value(await journal.validate(ticket)) == false)
        let (recovered, authority) = try value(await journal.recover())
        guard case .active = authority else { throw MissingValue() }
        await gate.release()
        #expect(rejected(await queued.value))
        let current = try value(await journal.read(scope: selectedScope, token: recovered))
        #expect(current.candidate == ((point == .renamed || point == .directorySynced) ? after : before))
        #expect(try value(await journal.validate(ticket)) == false)
        #expect(injection.state.withLock { !$0.emptyAndProtected.isEmpty && $0.emptyAndProtected.allSatisfy { $0 } })
    }

    @Test func queuedReadAndTicketCannotSurviveRetirement() async throws {
        let parent = try root()
        defer { try? FileManager.default.removeItem(at: parent) }
        let reservation = Journal.Reservation.fresh(account: UUID())
        let journal = try Journal(reservation: reservation, create: true, parent: parent)
        let (token, _) = try value(await journal.recover())
        let revision = try value(await journal.admit(token))
        let selectedScope = scope()
        let ticket = try value(await journal.read(scope: selectedScope, token: token))
        let gate = RetentionJournalGate()
        let queued = Task {
            await gate.wait()
            return await journal.read(scope: selectedScope, token: token)
        }
        await gate.waitForStart()
        _ = try value(await journal.retire(token, expected: .active(revision)))
        await gate.release()
        #expect(rejected(await queued.value))
        #expect(try value(await journal.validate(ticket)) == false)
    }

    private func createPersisted(parent: URL, reservation: Journal.Reservation) async throws -> (Journal.Ticket, UUID) {
        let journal = try Journal(reservation: reservation, create: true, parent: parent)
        let (token, _) = try value(await journal.recover())
        _ = try value(await journal.admit(token))
        let scope = scope()
        let ticket = try value(await journal.read(scope: scope, token: token))
        let candidate = UUID()
        _ = try value(await journal.select(candidate, replacing: ticket))
        return (try value(await journal.read(scope: scope, token: token)), candidate)
    }

    @Test func reopenChecksReservationAndFencesOldTickets() async throws {
        let parent = try root()
        defer { try? FileManager.default.removeItem(at: parent) }
        let reservation = Journal.Reservation.fresh(account: UUID())
        let (oldTicket, candidate) = try await createPersisted(parent: parent, reservation: reservation)
        let wrong = Journal.Reservation(account: reservation.account, epoch: reservation.epoch, nonce: UUID())
        do {
            let wrongJournal = try Journal(reservation: wrong, create: false, parent: parent)
            #expect(unavailable(await wrongJournal.recover()))
        }
        let journal = try Journal(reservation: reservation, create: false, parent: parent)
        let (token, authority) = try value(await journal.recover())
        guard case .active = authority else { throw MissingValue() }
        #expect(try value(await journal.read(scope: oldTicket.scope, token: token)).candidate == candidate)
        #expect(try value(await journal.validate(oldTicket)) == false)
        #expect(rejected(await journal.select(UUID(), replacing: oldTicket)))
    }

    @Test func corruptedStateIsNotMissingOrAuthority() async throws {
        let parent = try root()
        defer { try? FileManager.default.removeItem(at: parent) }
        let reservation = Journal.Reservation.fresh(account: UUID())
        _ = try await createPersisted(parent: parent, reservation: reservation)
        let file = parent.appendingPathComponent("TranscriptRetention")
            .appendingPathComponent(reservation.epoch.uuidString).appendingPathComponent("state")
        let handle = try FileHandle(forUpdating: file)
        try handle.seek(toOffset: 20)
        let original = try #require(try handle.read(upToCount: 1)?.first)
        try handle.seek(toOffset: 20)
        try handle.write(contentsOf: Data([original ^ 0xff]))
        try handle.close()
        let journal = try Journal(reservation: reservation, create: false, parent: parent)
        #expect(unavailable(await journal.recover()))
    }

    @Test func exclusiveEpochOwnerDoesNotBlockAnotherEpoch() async throws {
        let parent = try root()
        defer { try? FileManager.default.removeItem(at: parent) }
        let account = UUID()
        let reservation = Journal.Reservation.fresh(account: account)
        let owner = try Journal(reservation: reservation, create: true, parent: parent)
        do {
            _ = try Journal(reservation: reservation, create: false, parent: parent)
            Issue.record("A second owner unexpectedly acquired the epoch")
        } catch Journal.OpenError.busy {
        } catch {
            Issue.record("Expected a busy owner, got \(error)")
        }
        let other = try Journal(
            reservation: Journal.Reservation.fresh(account: account), create: true, parent: parent)
        let (token, _) = try value(await other.recover())
        _ = try value(await other.admit(token))
        let (_, authority) = try value(await owner.recover())
        #expect(authority == .reserved)
    }

    @Test(arguments: [
        Journal.FaultPoint.written, .fileSynced, .renamed, .directorySynced,
    ])
    fileprivate func retirementFailureReopensWithoutRevivingTombstone(point: Journal.FaultPoint) async throws {
        let parent = try root()
        defer { try? FileManager.default.removeItem(at: parent) }
        let reservation = Journal.Reservation.fresh(account: UUID())
        let oldTicket = try await interruptRetirement(parent: parent, reservation: reservation, point: point)
        let journal = try Journal(reservation: reservation, create: false, parent: parent)
        let (token, authority) = try value(await journal.recover())
        #expect(try value(await journal.validate(oldTicket)) == false)
        #expect(rejected(await journal.select(UUID(), replacing: oldTicket)))
        if point == .renamed || point == .directorySynced {
            #expect(authority == .retired)
            #expect(rejected(await journal.admit(token)))
        } else {
            guard case .active = authority else { throw MissingValue() }
            _ = try value(await journal.retire(token, expected: authority))
            let (_, retired) = try value(await journal.recover())
            #expect(retired == .retired)
        }
    }

    private func interruptRetirement(
        parent: URL, reservation: Journal.Reservation, point: Journal.FaultPoint
    ) async throws -> Journal.Ticket {
        let injection = Injection(parent: parent, reservation: reservation)
        let journal = try Journal(reservation: reservation, create: true, parent: parent, hooks: injection.hooks)
        let (token, _) = try value(await journal.recover())
        let revision = try value(await journal.admit(token))
        let ticket = try value(await journal.read(scope: scope(), token: token))
        injection.failOnce(point)
        #expect(indeterminate(await journal.retire(token, expected: .active(revision))))
        return ticket
    }

    @Test func abandonedStagingIsNotAuthorityAndIsRemovedAtRecovery() async throws {
        let parent = try root()
        defer { try? FileManager.default.removeItem(at: parent) }
        let reservation = Journal.Reservation.fresh(account: UUID())
        let (ticket, candidate) = try await createPersisted(parent: parent, reservation: reservation)
        let directory = parent.appendingPathComponent("TranscriptRetention")
            .appendingPathComponent(reservation.epoch.uuidString)
        let pending = directory.appendingPathComponent(".pending-" + UUID().uuidString)
        // A crash before setting protection can leave an empty file, but no content bytes.
        #expect(
            FileManager.default.createFile(atPath: pending.path, contents: nil, attributes: [.posixPermissions: 0o600]))
        let wrong = Journal.Reservation(account: reservation.account, epoch: reservation.epoch, nonce: UUID())
        do {
            let other = try Journal(reservation: wrong, create: false, parent: parent)
            #expect(unavailable(await other.recover()))
        }
        #expect(FileManager.default.fileExists(atPath: pending.path))
        let journal = try Journal(reservation: reservation, create: false, parent: parent)
        let (token, _) = try value(await journal.recover())
        #expect(!FileManager.default.fileExists(atPath: pending.path))
        #expect(try value(await journal.read(scope: ticket.scope, token: token)).candidate == candidate)
    }

    @Test func symlinkedRootAndStateFailClosed() async throws {
        let parent = try root()
        defer { try? FileManager.default.removeItem(at: parent) }
        let outside = parent.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        let rootLink = parent.appendingPathComponent("TranscriptRetention")
        try FileManager.default.createSymbolicLink(at: rootLink, withDestinationURL: outside)
        let reservation = Journal.Reservation.fresh(account: UUID())
        #expect(throws: (any Error).self) {
            try Journal(reservation: reservation, create: true, parent: parent)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
        try FileManager.default.removeItem(at: rootLink)

        _ = try await createPersisted(parent: parent, reservation: reservation)
        let state = rootLink.appendingPathComponent(reservation.epoch.uuidString).appendingPathComponent("state")
        let sentinel = outside.appendingPathComponent("sentinel")
        let bytes = Data([1, 2, 3])
        try bytes.write(to: sentinel)
        try FileManager.default.removeItem(at: state)
        try FileManager.default.createSymbolicLink(at: state, withDestinationURL: sentinel)
        let journal = try Journal(reservation: reservation, create: false, parent: parent)
        #expect(unavailable(await journal.recover()))
        #expect(try Data(contentsOf: sentinel) == bytes)
    }

    @Test func symlinkedAuxiliaryFilesAndHardLinkedStateFailClosed() async throws {
        let parent = try root()
        defer { try? FileManager.default.removeItem(at: parent) }
        let sentinel = parent.appendingPathComponent("sentinel")
        let bytes = Data([4, 5, 6])
        try bytes.write(to: sentinel)
        let root = parent.appendingPathComponent("TranscriptRetention")

        let first = Journal.Reservation.fresh(account: UUID())
        _ = try await createPersisted(parent: parent, reservation: first)
        let firstDirectory = root.appendingPathComponent(first.epoch.uuidString)
        let lock = firstDirectory.appendingPathComponent("lock")
        try FileManager.default.removeItem(at: lock)
        try FileManager.default.createSymbolicLink(at: lock, withDestinationURL: sentinel)
        #expect(throws: (any Error).self) {
            try Journal(reservation: first, create: false, parent: parent)
        }

        let second = Journal.Reservation.fresh(account: UUID())
        _ = try await createPersisted(parent: parent, reservation: second)
        let secondDirectory = root.appendingPathComponent(second.epoch.uuidString)
        let pending = secondDirectory.appendingPathComponent(".pending-" + UUID().uuidString)
        try FileManager.default.createSymbolicLink(at: pending, withDestinationURL: sentinel)
        do {
            let journal = try Journal(reservation: second, create: false, parent: parent)
            #expect(unavailable(await journal.recover()))
        }
        #expect(try Data(contentsOf: sentinel) == bytes)

        let third = Journal.Reservation.fresh(account: UUID())
        _ = try await createPersisted(parent: parent, reservation: third)
        let state = root.appendingPathComponent(third.epoch.uuidString).appendingPathComponent("state")
        let alias = parent.appendingPathComponent("hard-link")
        try FileManager.default.linkItem(at: state, to: alias)
        let journal = try Journal(reservation: third, create: false, parent: parent)
        #expect(unavailable(await journal.recover()))
        #expect(try Data(contentsOf: alias) == Data(contentsOf: state))
    }

    @Test func rootIsBackupExcludedAndEpochDirectoryIsPrivate() async throws {
        let parent = try root()
        defer { try? FileManager.default.removeItem(at: parent) }
        let reservation = Journal.Reservation.fresh(account: UUID())
        let journal = try Journal(reservation: reservation, create: true, parent: parent)
        let root = parent.appendingPathComponent("TranscriptRetention", isDirectory: true)
        #expect(try root.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        let epoch = root.appendingPathComponent(reservation.epoch.uuidString, isDirectory: true)
        let attrs = try FileManager.default.attributesOfItem(atPath: epoch.path)
        #expect((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o700)
        let (_, authority) = try value(await journal.recover())
        #expect(authority == .reserved)
    }

    @Test func manyScopesStreamAcrossIntegrityBuffers() async throws {
        let parent = try root()
        defer { try? FileManager.default.removeItem(at: parent) }
        let reservation = Journal.Reservation.fresh(account: UUID())
        let journal = try Journal(reservation: reservation, create: true, parent: parent)
        let (token, _) = try value(await journal.recover())
        _ = try value(await journal.admit(token))
        let scopes = (0..<100).map { scope(episode: $0.isMultiple(of: 2)) }
        let candidates = (0..<100).map { _ in UUID() }
        for index in scopes.indices {
            let missing = try value(await journal.read(scope: scopes[index], token: token))
            _ = try value(await journal.select(candidates[index], replacing: missing))
        }
        for index in scopes.indices {
            #expect(try value(await journal.read(scope: scopes[index], token: token)).candidate == candidates[index])
        }
        let state = parent.appendingPathComponent("TranscriptRetention")
            .appendingPathComponent(reservation.epoch.uuidString).appendingPathComponent("state")
        #expect(try state.resourceValues(forKeys: [.fileSizeKey]).fileSize == 89 + 100 * 49 + 32)
    }

    @Test func stalledOldEpochDoesNotHoldANewEpoch() async throws {
        let parent = try root()
        defer { try? FileManager.default.removeItem(at: parent) }
        let armed = Mutex(false)
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let hooks = Journal.Hooks { point, _ in
            if point == .written, armed.withLock({ $0 }) {
                entered.signal()
                release.wait()
            }
        }
        let account = UUID()
        let old = try Journal(
            reservation: Journal.Reservation.fresh(account: account), create: true, parent: parent, hooks: hooks)
        let (oldToken, _) = try value(await old.recover())
        _ = try value(await old.admit(oldToken))
        let ticket = try value(await old.read(scope: scope(), token: oldToken))
        let new = try Journal(
            reservation: Journal.Reservation.fresh(account: account), create: true, parent: parent)
        let (newToken, _) = try value(await new.recover())
        armed.withLock { $0 = true }
        let pending = Task { await old.select(UUID(), replacing: ticket) }
        defer { release.signal() }
        let started = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: entered.wait(timeout: .now() + 10) == .success)
            }
        }
        #expect(started)
        guard started else {
            release.signal()
            _ = await pending.value
            throw MissingValue()
        }
        _ = try value(await new.admit(newToken))
        release.signal()
        _ = try value(await pending.value)
    }
}
