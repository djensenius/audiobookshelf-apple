import Darwin
import Foundation
import Synchronization

/// Standalone generated-data process-death check. Compile with the two journal source files;
/// the child exits inside the real write path, and the parent reopens through a new executor.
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
        if CommandLine.arguments.count > 1 {
            try await child()
        } else {
            for operation in ["reserve", "select", "retire"] {
                for point in ["written", "fileSynced", "renamed", "directorySynced"] {
                    try await check(operation: operation, point: point)
                    print("PASS process crash \(operation) \(point)")
                }
            }
        }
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
