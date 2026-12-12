import Darwin
import Foundation

/// Two ephemeral scratch files for a future sorter, not catalog authority. The caller holds
/// the same exclusive cooperative directory lock required by RetentionScratchFiles throughout.
/// Only logical file lengths are capped; this does not bound physical allocation.
enum RetentionScratchStorage {
    static let maximumLength: Int64 = 1_073_741_824
    static let maximumTransfer = 65_536

    enum File: Int, Sendable {
        case first, second
    }

    enum Error: Swift.Error, Equatable {
        case invalid, limit, io, poisoned, closed
    }

    enum IO: Sendable {
        case read, write, truncate
    }

    /// Fault injection can only force errors or reduce a real transfer, never forge success.
    enum Action {
        case proceed, interrupt, fail, zero, short(Int)
    }

    struct Hooks {
        var action: (IO) -> Action = { _ in .proceed }
        var fileFailure: (File, RetentionScratchFiles.Operation) -> Bool = { _, _ in false }
        var didClose: (File, Int32) -> Void = { _, _ in }
        /// Generated-data lifecycle seam; used to stop a child before unlink.
        var visit: (File, RetentionScratchFiles.Point, String) throws -> Void = { _, _, _ in }
    }

    /// The closure receives no descriptor. An escaped handle is invalid as soon as the closure
    /// finishes, before either descriptor is closed. Successful results may only be used after
    /// this function returns successfully, including both checked closes.
    static func withFiles<T>(
        directory: Int32, directoryURL: URL, limit: Int64 = maximumLength, hooks: Hooks = Hooks(),
        body: (Storage) throws -> T
    ) throws -> T {
        guard limit >= 0, limit <= maximumLength else { throw Error.invalid }
        func fileHooks(_ file: File) -> RetentionScratchFiles.Hooks {
            RetentionScratchFiles.Hooks(
                fail: { hooks.fileFailure(file, $0) },
                didClose: { hooks.didClose(file, $0) },
                visit: { try hooks.visit(file, $0, $1) })
        }
        return try RetentionScratchFiles.withFile(
            directory: directory, directoryURL: directoryURL, hooks: fileHooks(.first)
        ) { first in
            try RetentionScratchFiles.withFile(
                directory: directory, directoryURL: directoryURL, hooks: fileHooks(.second)
            ) { second in
                let storage = Storage(first: first, second: second, limit: limit, action: hooks.action)
                defer { storage.invalidate() }
                let result = try body(storage)
                try storage.finish()
                return result
            }
        }
    }

    final class Storage: CustomReflectable {
        private var descriptors: [Int32]
        private let limit: Int64
        private var action: (IO) -> Action
        private let lock = NSRecursiveLock()
        private var lengths: [Int64] = [0, 0]
        private var closed = false
        private var poisoned = false
        private var busy = false

        /// Do not expose the borrowed descriptors through Swift's default reflection.
        var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .class) }

        fileprivate init(first: Int32, second: Int32, limit: Int64, action: @escaping (IO) -> Action) {
            descriptors = [first, second]
            self.limit = limit
            self.action = action
        }

        fileprivate func invalidate() {
            lock.lock()
            defer { lock.unlock() }
            closed = true
            descriptors = [-1, -1]
            action = { _ in .proceed }
        }

        fileprivate func finish() throws {
            lock.lock()
            defer { lock.unlock() }
            guard !closed else { throw Error.closed }
            closed = true
            descriptors = [-1, -1]
            action = { _ in .proceed }
            guard !poisoned, !busy else { throw Error.poisoned }
        }

        private func perform<T>(_ body: () throws -> T) throws -> T {
            lock.lock()
            defer { lock.unlock() }
            guard !closed else { throw Error.closed }
            guard !poisoned else { throw Error.poisoned }
            guard !busy else {
                poisoned = true
                throw Error.poisoned
            }
            busy = true
            defer { busy = false }
            do {
                let value = try body()
                guard !poisoned else { throw Error.poisoned }
                return value
            } catch {
                poisoned = true
                throw error
            }
        }

        private func end(offset: Int64, count: Int) throws -> Int64 {
            guard offset >= 0, count >= 0, count <= maximumTransfer, let amount = Int64(exactly: count) else {
                throw Error.invalid
            }
            let (end, overflow) = offset.addingReportingOverflow(amount)
            guard !overflow else { throw Error.invalid }
            return end
        }

        private func checkLength(_ newLength: Int64, file: File) throws {
            guard newLength >= 0 else { throw Error.invalid }
            let (total, overflow) = newLength.addingReportingOverflow(lengths[1 - file.rawValue])
            guard !overflow, total <= limit else { throw Error.limit }
        }

        func length(of file: File) throws -> Int64 {
            try perform { lengths[file.rawValue] }
        }

        func truncate(_ file: File, to length: Int64) throws {
            try perform {
                try checkLength(length, file: file)
                while true {
                    let choice = action(.truncate)
                    guard !poisoned else { throw Error.poisoned }
                    let result: Int32
                    switch choice {
                    case .proceed: result = ftruncate(descriptors[file.rawValue], off_t(length))
                    case .interrupt: errno = EINTR; result = -1
                    case .fail, .zero, .short: throw Error.io
                    }
                    if result == 0 { break }
                    if errno != EINTR { throw Error.io }
                }
                lengths[file.rawValue] = length
            }
        }

        func write(_ file: File, offset: Int64, bytes: Data) throws {
            try perform {
                let end = try end(offset: offset, count: bytes.count)
                if bytes.isEmpty {
                    guard offset <= lengths[file.rawValue] else { throw Error.invalid }
                    return
                }
                let length = max(lengths[file.rawValue], end)
                try checkLength(length, file: file)
                try bytes.withUnsafeBytes { buffer in
                    var written = 0
                    while written < buffer.count {
                        let requested = buffer.count - written
                        let choice = action(.write)
                        guard !poisoned else { throw Error.poisoned }
                        let amount: Int
                        switch choice {
                        case .interrupt: errno = EINTR; amount = -1
                        case .fail: throw Error.io
                        case .zero: amount = 0
                        case .proceed:
                            amount = pwrite(
                                descriptors[file.rawValue], buffer.baseAddress!.advanced(by: written),
                                requested, off_t(offset + Int64(written)))
                        case .short(let maximum):
                            guard maximum > 0 else { throw Error.io }
                            amount = pwrite(
                                descriptors[file.rawValue], buffer.baseAddress!.advanced(by: written),
                                min(requested, maximum), off_t(offset + Int64(written)))
                        }
                        if amount < 0, errno == EINTR { continue }
                        guard amount > 0, amount <= requested else { throw Error.io }
                        written += amount
                    }
                }
                lengths[file.rawValue] = length
            }
        }

        func read(_ file: File, offset: Int64, count: Int) throws -> Data {
            try perform {
                let end = try end(offset: offset, count: count)
                guard end <= lengths[file.rawValue] else { throw Error.invalid }
                var data = Data(count: count)
                try data.withUnsafeMutableBytes { buffer in
                    var read = 0
                    while read < count {
                        let requested = count - read
                        let choice = action(.read)
                        guard !poisoned else { throw Error.poisoned }
                        let amount: Int
                        switch choice {
                        case .interrupt: errno = EINTR; amount = -1
                        case .fail: throw Error.io
                        case .zero: amount = 0
                        case .proceed:
                            amount = pread(
                                descriptors[file.rawValue], buffer.baseAddress!.advanced(by: read),
                                requested, off_t(offset + Int64(read)))
                        case .short(let maximum):
                            guard maximum > 0 else { throw Error.io }
                            amount = pread(
                                descriptors[file.rawValue], buffer.baseAddress!.advanced(by: read),
                                min(requested, maximum), off_t(offset + Int64(read)))
                        }
                        if amount < 0, errno == EINTR { continue }
                        guard amount > 0, amount <= requested else { throw Error.io }
                        read += amount
                    }
                }
                return data
            }
        }
    }
}
