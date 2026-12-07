import Darwin
import Foundation
import Synchronization

/// A generated-data diagnostic app, not an app-hosted test or a device-encryption proof.
@main
struct RetentionJournalIOSCheck {
    private struct Failure: Error {}

    private static func value<T>(_ result: RetentionJournal.Result<T>) throws -> T {
        guard case .value(let value) = result else { throw Failure() }
        return value
    }

    static func main() async throws {
        let parent = URL.applicationSupportDirectory
            .appendingPathComponent("retention-probe-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        let reservation = RetentionJournal.Reservation.fresh(account: UUID())
        let epoch = parent.appendingPathComponent("TranscriptRetention")
            .appendingPathComponent(reservation.epoch.uuidString)
        let observed = Mutex(false)
        let fail = Mutex(false)
        let hooks = RetentionJournal.Hooks { point, fd in
            if point == .protectedEmptyFile {
                var info = stat()
                let names = try FileManager.default.contentsOfDirectory(atPath: epoch.path)
                guard let pending = names.first(where: { $0.hasPrefix(".pending-") }),
                    fstat(fd, &info) == 0, info.st_size == 0,
                    fcntl(fd, F_GETPROTECTIONCLASS) == JournalFiles.protectionClassC,
                    try epoch.appendingPathComponent(pending)
                        .resourceValues(forKeys: [.fileProtectionKey]).fileProtection
                        == .completeUntilFirstUserAuthentication
                else { throw Failure() }
                observed.withLock { $0 = true }
            }
            if point == .renamed, fail.withLock({ $0 }) {
                fail.withLock { $0 = false }
                throw Failure()
            }
        }
        let journal = try RetentionJournal(reservation: reservation, create: true, parent: parent, hooks: hooks)
        let (token, _) = try value(await journal.recover())
        _ = try value(await journal.admit(token))
        let book = RetentionJournal.Scope(item: UUID(), episode: nil)
        let episode = RetentionJournal.Scope(item: book.item, episode: UUID())
        let first = UUID()
        let second = UUID()
        let ticket = try value(await journal.read(scope: book, token: token))
        _ = try value(await journal.select(first, replacing: ticket))
        let epTicket = try value(await journal.read(scope: episode, token: token))
        _ = try value(await journal.select(second, replacing: epTicket))
        let current = try value(await journal.read(scope: book, token: token))
        let replacement = UUID()
        fail.withLock { $0 = true }
        guard case .indeterminate = await journal.select(replacement, replacing: current) else { throw Failure() }
        let (recovered, authority) = try value(await journal.recover())
        guard try value(await journal.read(scope: book, token: recovered)).candidate == replacement,
            try value(await journal.read(scope: episode, token: recovered)).candidate == second,
            try value(await journal.validate(current)) == false,
            observed.withLock({ $0 })
        else { throw Failure() }
        _ = try value(await journal.retire(recovered, expected: authority))
        let (_, retired) = try value(await journal.recover())
        guard retired == .retired else { throw Failure() }
        let root = parent.appendingPathComponent("TranscriptRetention")
        guard try root.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true else {
            throw Failure()
        }
        for name in ["lock", "state"] {
            guard
                try epoch.appendingPathComponent(name).resourceValues(forKeys: [.fileProtectionKey]).fileProtection
                    == .completeUntilFirstUserAuthentication
            else { throw Failure() }
        }
        print("PASS simulator private journal protection, recovery, scoped selections and tombstone")
        fflush(stdout)
    }
}
