import ABSCore
import Darwin
import Foundation
import Synchronization

/// Standalone generated-data process-death checks; each child exits inside the real write path,
/// and its parent reopens through a new executor.
@main
struct RetentionJournalCrashCheck {
    private struct Failure: Error {
        let message: String
    }

    private static func value<T>(_ result: RetentionJournal.Result<T>) throws -> T {
        guard case .value(let value) = result else { throw Failure(message: "unexpected journal result") }
        return value
    }

    static func main() async throws {
        if CommandLine.arguments.dropFirst().first == "catalog" {
            try await catalogChild()
        } else if CommandLine.arguments.dropFirst().first == "scratch" {
            try await scratchChild()
        } else if CommandLine.arguments.count > 1 {
            try await child()
        } else {
            for operation in ["reserve", "select", "retire"] {
                for point in ["written", "fileSynced", "renamed", "directorySynced"] {
                    try await check(operation: operation, point: point)
                    print("PASS process crash \(operation) \(point)")
                }
            }
            for operation in ["activate", "retire", "cleanup"] {
                for point in ["written", "fileSynced", "renamed", "directorySynced"] {
                    try await checkCatalog(operation: operation, point: point)
                    print("PASS catalog process crash \(operation) \(point)")
                }
            }
            for point in ["afterCreate", "afterProtection"] {
                try await checkScratch(point: point)
                print("PASS catalog scratch process crash \(point)")
            }
        }
    }

    private static func checkScratch(point: String) async throws {
        let parent = FileManager.default.temporaryDirectory
            .appendingPathComponent("retention-scratch-crash-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: parent, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: parent) }
        let account = try generatedAccount("scratch")
        let previous = try await prepareCatalog(parent: parent, account: account, operation: "retire")
        let directory = parent.appendingPathComponent("TranscriptRetention")
            .appendingPathComponent(RetentionCatalog.journalReservation.epoch.uuidString)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        process.arguments = ["scratch", point, parent.path]
        try process.run()
        process.waitUntilExit()
        guard process.terminationReason == .exit, process.terminationStatus == 79 else {
            throw Failure(message: "scratch child did not exit at \(point)")
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter {
            $0.hasPrefix(".scratch-")
        }
        guard names.count == 1,
            (try FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent(names[0]).path)[.size]
                as? NSNumber)?.intValue == 0
        else { throw Failure(message: "expected one empty abandoned scratch file") }
        let catalog = try RetentionCatalog(create: false, parent: parent)
        let token = try value(await catalog.recover())
        guard try value(await catalog.current(account, token: token)).state == .active(previous),
            try value(await catalog.pending(token: token)).reservations.isEmpty,
            try FileManager.default.contentsOfDirectory(atPath: directory.path)
                .allSatisfy({ !$0.hasPrefix(".scratch-") && !$0.hasPrefix(".pending-") })
        else { throw Failure(message: "scratch recovery lost authority or left staging") }
    }

    private static func scratchChild() async throws {
        let args = CommandLine.arguments
        guard args.count == 4 else { throw Failure(message: "invalid scratch child arguments") }
        var hooks = RetentionJournal.Hooks()
        hooks.catalogSortHooks = {
            var sort = RetentionExternalSort.Hooks()
            sort.storage.visit = { _, point, _ in
                if String(describing: point) == args[2] { _exit(79) }
            }
            return sort
        }
        let catalog = try RetentionCatalog(create: false, parent: URL(fileURLWithPath: args[3]), hooks: hooks)
        _ = await catalog.recover()
        throw Failure(message: "scratch fault point was not reached")
    }

    private static func prepare(
        parent: URL, reservation: RetentionJournal.Reservation, scope: RetentionJournal.Scope, candidate: UUID
    ) async throws -> RetentionJournal.Ticket {
        let journal = try RetentionJournal(reservation: reservation, create: true, parent: parent)
        let (token, _) = try value(await journal.recover())
        _ = try value(await journal.admit(token))
        let ticket = try value(await journal.read(scope: scope, token: token))
        _ = try value(await journal.select(candidate, replacing: ticket))
        return try value(await journal.read(scope: scope, token: token))
    }

    private static func check(operation: String, point: String) async throws {
        let parent = FileManager.default.temporaryDirectory
            .appendingPathComponent("retention-crash-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: parent, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: parent) }
        let reservation = RetentionJournal.Reservation.fresh(account: UUID())
        let scope = RetentionJournal.Scope(item: UUID(), episode: UUID())
        let old = UUID()
        let replacement = UUID()
        var previousTicket: RetentionJournal.Ticket?
        if operation != "reserve" {
            previousTicket = try await prepare(parent: parent, reservation: reservation, scope: scope, candidate: old)
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        process.arguments = [
            operation, point, parent.path, reservation.account.uuidString, reservation.epoch.uuidString,
            reservation.nonce.uuidString, scope.item.uuidString, scope.episode!.uuidString, replacement.uuidString,
        ]
        try process.run()
        process.waitUntilExit()
        guard process.terminationReason == .exit, process.terminationStatus == 79 else {
            throw Failure(message: "child did not exit at \(operation) \(point)")
        }

        let journal = try RetentionJournal(reservation: reservation, create: false, parent: parent)
        let afterRename = point == "renamed" || point == "directorySynced"
        if operation == "reserve", !afterRename {
            guard case .unavailable = await journal.recover() else {
                throw Failure(message: "missing reservation was treated as authority")
            }
            return
        }
        let (token, authority) = try value(await journal.recover())
        if let previousTicket {
            guard try value(await journal.validate(previousTicket)) == false else {
                throw Failure(message: "pre-crash ticket remained valid")
            }
        }
        try await verifyJournal(
            journal, operation: operation, afterRename: afterRename, authority: authority, token: token,
            scope: scope, old: old, replacement: replacement, parent: parent, reservation: reservation)
    }

    private static func generatedAccount(_ userID: String) throws -> RetentionCatalog.Account {
        guard let address = ServerAddress("https://catalog-crash.invalid/generated") else {
            throw Failure(message: "invalid generated address")
        }
        return RetentionCatalog.Account(address: address, userID: userID)
    }

    private static func prepareCatalog(
        parent: URL, account: RetentionCatalog.Account, operation: String
    ) async throws -> RetentionJournal.Reservation {
        let catalog = try RetentionCatalog(create: true, parent: parent)
        let token = try value(await catalog.recover())
        let initial = try value(await catalog.current(account, token: token))
        let reservation = try value(await catalog.activate(account, replacing: nil, observed: initial))
        if operation != "retire" {
            _ = try value(await catalog.retire(reservation, token: token))
        }
        // No epoch files, readers or writers exist in this generated cleanup fixture.
        return reservation
    }

    private static func checkCatalog(operation: String, point: String) async throws {
        let parent = FileManager.default.temporaryDirectory
            .appendingPathComponent("retention-catalog-crash-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: parent, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: parent) }
        let user = UUID().uuidString
        let account = try generatedAccount(user)
        let previous = try await prepareCatalog(parent: parent, account: account, operation: operation)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        process.arguments = [
            "catalog", operation, point, parent.path, user, previous.account.uuidString,
            previous.epoch.uuidString, previous.nonce.uuidString,
        ]
        try process.run()
        process.waitUntilExit()
        guard process.terminationReason == .exit, process.terminationStatus == 79 else {
            throw Failure(message: "catalog child did not exit at \(operation) \(point)")
        }
        let catalog = try RetentionCatalog(create: false, parent: parent)
        let token = try value(await catalog.recover())
        let state = try value(await catalog.current(account, token: token)).state
        let pending = try value(await catalog.pending(token: token)).reservations
        let active = try value(await catalog.active(token: token)).reservations
        let afterRename = point == "renamed" || point == "directorySynced"
        switch operation {
        case "activate":
            guard pending == [previous] else { throw Failure(message: "activation lost retirement work") }
            if afterRename {
                guard case .active(let next) = state, next.account == previous.account, next != previous,
                    active == [next]
                else {
                    throw Failure(message: "replacement missing after rename")
                }
            } else if state != .retired(previous) || !active.isEmpty {
                throw Failure(message: "uncommitted replacement became active")
            }
        case "retire":
            guard state == (afterRename ? .retired(previous) : .active(previous)),
                pending == (afterRename ? [previous] : []), active == (afterRename ? [] : [previous])
            else { throw Failure(message: "incorrect recovered retirement") }
        case "cleanup":
            guard state == .retired(previous), pending == (afterRename ? [] : [previous]), active.isEmpty else {
                throw Failure(message: "incorrect recovered cleanup completion")
            }
        default:
            throw Failure(message: "invalid catalog operation")
        }
        let directory = parent.appendingPathComponent("TranscriptRetention")
            .appendingPathComponent(RetentionCatalog.journalReservation.epoch.uuidString)
        guard
            try FileManager.default.contentsOfDirectory(atPath: directory.path)
                .allSatisfy({ !$0.hasPrefix(".pending-") && !$0.hasPrefix(".scratch-") })
        else { throw Failure(message: "catalog staging or scratch remained after recovery") }
    }

    private static func catalogChild() async throws {
        let args = CommandLine.arguments
        guard args.count == 9, let accountID = UUID(uuidString: args[6]),
            let epoch = UUID(uuidString: args[7]), let nonce = UUID(uuidString: args[8])
        else { throw Failure(message: "invalid generated catalog arguments") }
        let previous = RetentionJournal.Reservation(account: accountID, epoch: epoch, nonce: nonce)
        let account = try generatedAccount(args[5])
        let armed = Mutex(false)
        let hooks = RetentionJournal.Hooks { point, _ in
            if armed.withLock({ $0 }), String(describing: point) == args[3] { _exit(79) }
        }
        let catalog = try RetentionCatalog(create: false, parent: URL(fileURLWithPath: args[4]), hooks: hooks)
        let token = try value(await catalog.recover())
        let observed = try value(await catalog.current(account, token: token))
        armed.withLock { $0 = true }
        switch args[2] {
        case "activate": _ = await catalog.activate(account, replacing: previous, observed: observed)
        case "retire": _ = await catalog.retire(previous, token: token)
        case "cleanup": _ = await catalog.cleanupCompleted(previous, token: token)
        default: throw Failure(message: "invalid generated catalog operation")
        }
        throw Failure(message: "catalog fault point was not reached")
    }

    private static func verifyJournal(
        _ journal: RetentionJournal, operation: String, afterRename: Bool, authority: RetentionJournal.Authority,
        token: RetentionJournal.Token, scope: RetentionJournal.Scope, old: UUID, replacement: UUID, parent: URL,
        reservation: RetentionJournal.Reservation
    ) async throws {
        if operation == "reserve" {
            guard authority == .reserved else { throw Failure(message: "reservation missing") }
        } else if operation == "retire", afterRename {
            guard authority == .retired else { throw Failure(message: "retirement lost") }
        } else {
            guard case .active = authority else { throw Failure(message: "active authority missing") }
            let ticket = try value(await journal.read(scope: scope, token: token))
            let expected = operation == "select" && afterRename ? replacement : old
            guard ticket.candidate == expected else { throw Failure(message: "wrong recovered candidate") }
        }
        let directory = parent.appendingPathComponent("TranscriptRetention")
            .appendingPathComponent(reservation.epoch.uuidString)
        guard
            try FileManager.default.contentsOfDirectory(atPath: directory.path)
                .allSatisfy({ !$0.hasPrefix(".pending-") })
        else { throw Failure(message: "abandoned staging was not removed") }
    }

    private static func child() async throws {
        let args = CommandLine.arguments
        guard args.count == 10,
            let account = UUID(uuidString: args[4]), let epoch = UUID(uuidString: args[5]),
            let nonce = UUID(uuidString: args[6]), let item = UUID(uuidString: args[7]),
            let episode = UUID(uuidString: args[8]), let candidate = UUID(uuidString: args[9])
        else { throw Failure(message: "invalid generated arguments") }
        let reservation = RetentionJournal.Reservation(account: account, epoch: epoch, nonce: nonce)
        let scope = RetentionJournal.Scope(item: item, episode: episode)
        let armed = Mutex(args[1] == "reserve")
        let hooks = RetentionJournal.Hooks { point, _ in
            if armed.withLock({ $0 }), String(describing: point) == args[2] {
                _exit(79)
            }
        }
        let journal = try RetentionJournal(
            reservation: reservation, create: args[1] == "reserve",
            parent: URL(fileURLWithPath: args[3]), hooks: hooks)
        if args[1] == "reserve" { throw Failure(message: "reservation fault point was not reached") }
        let (token, authority) = try value(await journal.recover())
        let ticket = try value(await journal.read(scope: scope, token: token))
        armed.withLock { $0 = true }
        switch args[1] {
        case "select":
            _ = await journal.select(candidate, replacing: ticket)
        case "retire":
            _ = await journal.retire(token, expected: authority)
        default:
            throw Failure(message: "invalid generated operation")
        }
        throw Failure(message: "fault point was not reached")
    }
}
