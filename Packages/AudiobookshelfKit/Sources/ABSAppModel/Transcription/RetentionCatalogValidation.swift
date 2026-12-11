import Foundation

/// Inert validation of one verified, pinned journal under its actor-held cooperative lock.
/// The borrowed source and directory descriptors remain caller-owned. Scratch is protected,
/// unlinked before use and checked closed by the sorter; failure never permits a fallback.
/// This cannot establish historical ownership, detect rollback, or defend against malicious
/// same-UID mutation. It is not credential, deletion, or other production authority.
enum RetentionCatalogValidation {
    private static let recordLength = 33

    struct Format {
        let retirement: UUID
        let completion: UUID
        let reservedEpoch: UUID
    }

    static func validate(
        file: JournalFormat.OpenFile, directory: Int32, directoryURL: URL, format: Format,
        runRecords: Int = RetentionExternalSort.maximumRunRecords,
        limit: Int64 = RetentionScratchStorage.maximumLength,
        hooks: RetentionExternalSort.Hooks = .init()
    ) throws {
        guard format.retirement != format.completion else { throw RetentionJournal.OpenError.unavailable }

        func bytes(_ uuid: UUID) -> Data {
            withUnsafeBytes(of: uuid.uuid) { Data($0) }
        }
        func record(key: UUID, kind: UInt8, owner: UUID) -> Data {
            var result = bytes(key)
            result.append(kind)
            result.append(bytes(owner))
            return result
        }
        // One checked cursor per sort; neither relies on another traversal's descriptor offset.
        var epochCursor = try JournalFormat.Cursor(file)
        var epoch: Data?
        var pointer: Data?
        var retired: Data?
        var completed: Data?
        func checkEpoch() throws {
            guard pointer == nil || retired == nil || pointer == retired,
                completed == nil || (retired != nil && completed == retired)
            else { throw RetentionJournal.OpenError.unavailable }
        }
        try RetentionExternalSort.sort(
            directory: directory, directoryURL: directoryURL, recordLength: recordLength,
            runRecords: runRecords, limit: limit, hooks: hooks,
            next: {
                guard let entry = try epochCursor.next() else { return nil }
                let key: UUID
                let owner: UUID
                let kind: UInt8
                if entry.scope.episode == nil {
                    key = entry.candidate
                    owner = entry.scope.item
                    kind = 0
                } else if entry.scope.episode == format.retirement {
                    key = entry.scope.item
                    owner = entry.candidate
                    kind = 1
                } else if entry.scope.episode == format.completion {
                    key = entry.scope.item
                    owner = entry.candidate
                    kind = 2
                } else {
                    throw RetentionJournal.OpenError.unavailable
                }
                guard key != format.reservedEpoch else { throw RetentionJournal.OpenError.unavailable }
                return record(key: key, kind: kind, owner: owner)
            },
            provisional: { value in
                let key = Data(value.prefix(16))
                let owner = Data(value.suffix(16))
                if epoch != key {
                    try checkEpoch()
                    epoch = key
                    pointer = nil
                    retired = nil
                    completed = nil
                }
                switch value[16] {
                case 0:
                    guard pointer == nil else { throw RetentionJournal.OpenError.unavailable }
                    pointer = owner
                case 1:
                    guard retired == nil else { throw RetentionJournal.OpenError.unavailable }
                    retired = owner
                case 2:
                    guard completed == nil else { throw RetentionJournal.OpenError.unavailable }
                    completed = owner
                default: throw RetentionJournal.OpenError.unavailable
                }
            })
        try checkEpoch()

        var accountCursor = try JournalFormat.Cursor(file)
        var account: Data?
        var hasPointer = false
        try RetentionExternalSort.sort(
            directory: directory, directoryURL: directoryURL, recordLength: recordLength,
            runRecords: runRecords, limit: limit, hooks: hooks,
            next: {
                while let entry = try accountCursor.next() {
                    if entry.scope.episode == nil {
                        return record(key: entry.scope.item, kind: 0, owner: entry.candidate)
                    }
                    if entry.scope.episode == format.retirement {
                        return record(key: entry.candidate, kind: 1, owner: entry.scope.item)
                    }
                    guard entry.scope.episode == format.completion else {
                        throw RetentionJournal.OpenError.unavailable
                    }
                }
                return nil
            },
            provisional: { value in
                let key = Data(value.prefix(16))
                if account != key {
                    account = key
                    hasPointer = false
                }
                switch value[16] {
                case 0: hasPointer = true
                case 1:
                    guard hasPointer else { throw RetentionJournal.OpenError.unavailable }
                default: throw RetentionJournal.OpenError.unavailable
                }
            })
    }
}
