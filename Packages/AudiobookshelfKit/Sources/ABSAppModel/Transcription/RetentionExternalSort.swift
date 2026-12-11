import CryptoKit
import Foundation

/// Initial runs contain at most 128 records of at most 256 bytes. Subsequent passes merge two
/// runs using two cursors and implicit run boundaries, without a per-run metadata array.
/// The logical-length cap includes both files and all per-slot tags; it does not bound physical
/// allocation. A merge may fail even when its input alone fits. Records use bytewise
/// lexicographic order. Record-by-record I/O favors auditability over throughput.
///
/// Inert generated-metadata primitive, not catalog authority. The caller holds the scratch
/// storage's cooperative private-directory/advisory-lock contract throughout. No protection
/// against malicious same-UID mutation, power loss, physical-device behavior or secure erasure
/// is claimed. SHA-256 tags detect accidental damage subject to collision resistance; they
/// are not authentication against an adversary able to rewrite scratch data.
///
/// Every `provisional` invocation is tentative: the caller must perform no irreversible
/// effects and discard all results unless this entire function returns successfully, including
/// validation and both checked closes. This API has no production consumer.
enum RetentionExternalSort {
    static let maximumRecordLength = 256
    static let maximumRunRecords = 128
    private static let tagLength = 32

    enum Error: Swift.Error, Equatable {
        case invalid, corrupt, overflow
    }

    enum Seam {
        case initial, merge
    }

    struct Hooks {
        var storage = RetentionScratchStorage.Hooks()
        /// Generated-data tests only. Operations still go through the checked storage API.
        var seam: (Seam, RetentionScratchStorage.File, RetentionScratchStorage.Storage) throws -> Void =
            { _, _, _ in }
    }

    static func sort(
        directory: Int32, directoryURL: URL, recordLength: Int, runRecords: Int = maximumRunRecords,
        limit: Int64 = RetentionScratchStorage.maximumLength, hooks: Hooks = Hooks(),
        next: () throws -> Data?, provisional: (Data) throws -> Void
    ) throws {
        guard (1...maximumRecordLength).contains(recordLength),
            (1...maximumRunRecords).contains(runRecords)
        else { throw Error.invalid }
        let slotLength = recordLength + tagLength
        let identity = UUID().uuidString

        try RetentionScratchStorage.withFiles(
            directory: directory, directoryURL: directoryURL, limit: limit, hooks: hooks.storage
        ) { storage in
            func offset(_ index: Int64) throws -> Int64 {
                guard index >= 0 else { throw Error.invalid }
                let (value, overflow) = index.multipliedReportingOverflow(by: Int64(slotLength))
                guard !overflow else { throw Error.overflow }
                return value
            }
            func add(_ left: Int64, _ right: Int64) throws -> Int64 {
                let (result, overflow) = left.addingReportingOverflow(right)
                guard !overflow else { throw Error.overflow }
                return result
            }
            func increment(_ value: Int64) throws -> Int64 { try add(value, 1) }
            func tag(_ payload: Data, file: RetentionScratchStorage.File, pass: UInt64, index: Int64) -> Data {
                var hash = SHA256()
                hash.update(data: Data("RetentionExternalSort-v1".utf8))
                hash.update(data: Data(identity.utf8))
                hash.update(data: Data([UInt8(file.rawValue)]))
                var passBytes = pass.bigEndian
                var indexBytes = UInt64(index).bigEndian
                withUnsafeBytes(of: &passBytes) { hash.update(data: $0) }
                withUnsafeBytes(of: &indexBytes) { hash.update(data: $0) }
                hash.update(data: payload)
                return Data(hash.finalize())
            }
            func write(_ payload: Data, file: RetentionScratchStorage.File, pass: UInt64, index: Int64) throws {
                guard payload.count == recordLength else { throw Error.invalid }
                let position = try offset(index)
                var slot = payload
                slot.append(tag(payload, file: file, pass: pass, index: index))
                try storage.write(file, offset: position, bytes: slot)
            }
            func read(file: RetentionScratchStorage.File, pass: UInt64, index: Int64) throws -> Data {
                let slot = try storage.read(file, offset: offset(index), count: slotLength)
                let payload = Data(slot.prefix(recordLength))
                guard Data(slot.suffix(tagLength)) == tag(payload, file: file, pass: pass, index: index) else {
                    throw Error.corrupt
                }
                return payload
            }
            func less(_ left: Data, _ right: Data) -> Bool {
                left.lexicographicallyPrecedes(right)
            }
            func verify(file: RetentionScratchStorage.File, pass: UInt64, count: Int64, width: Int64) throws {
                guard width > 0, try storage.length(of: file) == offset(count) else { throw Error.corrupt }
                var previous: Data?
                var index: Int64 = 0
                while index < count {
                    if index % width == 0 { previous = nil }
                    let value = try read(file: file, pass: pass, index: index)
                    if let previous, less(value, previous) { throw Error.corrupt }
                    previous = value
                    index = try increment(index)
                }
            }

            var count: Int64 = 0
            var inputEnded = false
            while !inputEnded {
                var run: [Data] = []
                run.reserveCapacity(runRecords)
                while run.count < runRecords {
                    guard let value = try next() else {
                        inputEnded = true
                        break
                    }
                    guard value.count == recordLength else { throw Error.invalid }
                    // A small Data slice may retain an arbitrarily large producer-owned buffer.
                    // The copying bytes initializer bounds every retained run record.
                    run.append(value.withUnsafeBytes { Data(bytes: $0.baseAddress!, count: $0.count) })
                }
                run.sort(by: less)
                for value in run {
                    try write(value, file: .first, pass: 0, index: count)
                    count = try increment(count)
                }
            }
            try hooks.seam(.initial, .first, storage)
            var source: RetentionScratchStorage.File = .first
            var destination: RetentionScratchStorage.File = .second
            var pass: UInt64 = 0
            var width = Int64(runRecords)
            try verify(file: source, pass: pass, count: count, width: width)

            while width < count {
                let (nextPass, overflow) = pass.addingReportingOverflow(1)
                guard !overflow else { throw Error.overflow }
                let outputWidth = width > count / 2 ? count : try add(width, width)
                var start: Int64 = 0
                var output: Int64 = 0
                while start < count {
                    let middle = try add(start, min(width, count - start))
                    let end = try add(middle, min(width, count - middle))
                    var left = start
                    var right = middle
                    var leftValue: Data?
                    var rightValue: Data?
                    var leftPrevious: Data?
                    var rightPrevious: Data?
                    var outputPrevious: Data?
                    while left < middle || right < end || leftValue != nil || rightValue != nil {
                        if leftValue == nil, left < middle {
                            let value = try read(file: source, pass: pass, index: left)
                            if let leftPrevious, less(value, leftPrevious) { throw Error.corrupt }
                            leftPrevious = value
                            leftValue = value
                            left = try increment(left)
                        }
                        if rightValue == nil, right < end {
                            let value = try read(file: source, pass: pass, index: right)
                            if let rightPrevious, less(value, rightPrevious) { throw Error.corrupt }
                            rightPrevious = value
                            rightValue = value
                            right = try increment(right)
                        }
                        let value: Data
                        if let l = leftValue, let r = rightValue {
                            if less(r, l) { value = r; rightValue = nil } else { value = l; leftValue = nil }
                        } else if let l = leftValue {
                            value = l
                            leftValue = nil
                        } else if let r = rightValue {
                            value = r
                            rightValue = nil
                        } else {
                            throw Error.corrupt
                        }
                        if let outputPrevious, less(value, outputPrevious) { throw Error.corrupt }
                        outputPrevious = value
                        try write(value, file: destination, pass: nextPass, index: output)
                        output = try increment(output)
                    }
                    guard left == middle, right == end, output == end else { throw Error.corrupt }
                    start = end
                }
                guard output == count else { throw Error.corrupt }
                try hooks.seam(.merge, destination, storage)
                try verify(file: destination, pass: nextPass, count: count, width: outputWidth)
                try verify(file: source, pass: pass, count: count, width: width)
                try storage.truncate(source, to: 0)
                swap(&source, &destination)
                pass = nextPass
                width = outputWidth
            }

            // Results remain provisional even after the last callback: storage.finish and both
            // owned descriptor closes occur only after this closure has returned.
            var index: Int64 = 0
            var previous: Data?
            while index < count {
                let value = try read(file: source, pass: pass, index: index)
                if let previous, less(value, previous) { throw Error.corrupt }
                try provisional(value)
                previous = value
                index = try increment(index)
            }
            try verify(file: source, pass: pass, count: count, width: max(1, count))
        }
    }
}
