import Darwin
import Foundation
import Testing

@testable import ABSDownloads

#if os(macOS)
    @Suite struct AudioSnapshotOwnershipTests {
        private func fixture(_ body: (AudioSourceRootAncestry, URL, URL) throws -> Void) throws {
            let temporary = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(
                at: temporary, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer {
                do { try FileManager.default.removeItem(at: temporary) } catch {
                    Issue.record(error, "Generated cleanup failed")
                }
            }
            let canonical = try #require(realpath(temporary.path, nil))
            defer { free(canonical) }
            let data = URL(filePath: String(cString: canonical)).appending(path: "Data")
            let library = data.appending(path: "Library")
            let support = library.appending(path: "Application Support")
            for path in [data, library, support] {
                try FileManager.default.createDirectory(
                    at: path, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            }
            try body(AudioSourceRootAncestry(dataDirectory: data), support, library)
        }

        private func pin(_ url: URL) throws -> [UInt64] {
            var info = stat()
            try #require(lstat(url.path, &info) == 0)
            return [UInt64(info.st_dev), UInt64(info.st_ino), UInt64(info.st_mode), UInt64(info.st_nlink)]
        }

        @Test func independentOpenFailuresDoNotReleaseRetainedLockAndSameInodeReacquires() throws {
            try fixture { ancestry, support, _ in
                var first: AudioSnapshotOwnership? = try .structuralFixture(ancestry: ancestry)
                weak var released = first
                var retained = first
                let owner = support.appending(path: "ownership/.owner")
                let before = try pin(owner)
                first = nil
                for _ in 0..<3 {
                    #expect(throws: AudioSnapshotError.busy) {
                        try AudioSnapshotOwnership.structuralFixture(ancestry: ancestry)
                    }
                    try retained?.validate()
                    #expect(try pin(owner) == before)
                }
                retained = nil
                #expect(released == nil)
                var next: AudioSnapshotOwnership? = try .structuralFixture(ancestry: ancestry)
                weak var nextReleased = next
                try next?.validate()
                #expect(try pin(owner) == before)
                next = nil
                #expect(nextReleased == nil)
            }
        }

        // Metadata errors must not be confused with lock contention; no chown privilege needed.
        @Test(arguments: 0..<12)
        func unsafeAnchorOrOwnerRefusesWithoutRepair(kind: Int) throws {
            try fixture { ancestry, support, _ in
                var initial: AudioSnapshotOwnership? = try .structuralFixture(ancestry: ancestry)
                initial = nil
                #expect(initial == nil)
                let anchor = support.appending(path: "ownership")
                let owner = anchor.appending(path: ".owner")
                let target = kind == 0 || kind == 1 ? anchor : owner
                if kind == 0 || kind == 2 {
                    try #require(chmod(target.path, kind == 0 ? 0o750 : 0o640) == 0)
                } else if kind == 1 || kind == 3 {
                    let acl = try #require(
                        acl_from_text(
                            "!#acl 1\ngroup:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:allow:read\n"))
                    defer { acl_free(UnsafeMutableRawPointer(acl)) }
                    try #require(acl_set_file(target.path, ACL_TYPE_EXTENDED, acl) == 0)
                } else if kind == 4 {
                    try FileManager.default.linkItem(at: owner, to: support.appending(path: "owner-link"))
                } else if kind == 5 || kind == 6 {
                    try FileManager.default.removeItem(at: owner)
                    if kind == 5 {
                        try FileManager.default.createSymbolicLink(at: owner, withDestinationURL: support)
                    } else {
                        try FileManager.default.createDirectory(at: owner, withIntermediateDirectories: false)
                    }
                } else if kind == 7 {
                    try Data().write(to: anchor.appending(path: ".DS_Store"))
                } else if kind == 8 {
                    try Data("generated".utf8).write(to: owner)
                } else if kind == 11 {
                    try FileManager.default.removeItem(at: owner)
                    try #require(mkfifo(owner.path, mode_t(0o600)) == 0)
                } else {
                    try FileManager.default.moveItem(at: anchor, to: support.appending(path: "saved"))
                    if kind == 9 {
                        try FileManager.default.createSymbolicLink(
                            at: anchor, withDestinationURL: support.appending(path: "saved"))
                    } else {
                        try Data().write(to: anchor)
                    }
                }
                let observed = kind == 9 || kind == 10 ? anchor : target
                let before = try pin(observed)
                let names = try FileManager.default.contentsOfDirectory(atPath: support.path).sorted()
                let anchorNames =
                    kind == 10 ? [] : try FileManager.default.contentsOfDirectory(atPath: anchor.path).sorted()
                let expected: [AudioSnapshotError] = [
                    .system("private directory access policy", EACCES), .unsafeSource,
                    .unsafeNamespace, .unsafeSource, .unsafeSource,
                    .system("open durable owner", ELOOP), .system("open durable owner", EISDIR),
                    .unsafeNamespace, .unsafeNamespace,
                    .system("open ownership", ENOTDIR), .system("open ownership", ENOTDIR), .unsafeSource,
                ]
                #expect(throws: expected[kind]) {
                    try AudioSnapshotOwnership.structuralFixture(ancestry: ancestry)
                }
                #expect(try pin(observed) == before)
                #expect(try FileManager.default.contentsOfDirectory(atPath: support.path).sorted() == names)
                if kind != 10 {
                    #expect(try FileManager.default.contentsOfDirectory(atPath: anchor.path).sorted() == anchorNames)
                }
                if kind == 8 { #expect(try Data(contentsOf: owner) == Data("generated".utf8)) }
                if kind == 1 || kind == 3 {
                    let acl = try #require(acl_get_file(target.path, ACL_TYPE_EXTENDED))
                    defer { acl_free(UnsafeMutableRawPointer(acl)) }
                    var entry: acl_entry_t?
                    #expect(acl_get_entry(acl, Int32(ACL_FIRST_ENTRY.rawValue), &entry) == 0)
                }
            }
        }

        @Test(arguments: [false, true], [false, true])
        func livingOwnerRefusesDurableNameLossWithoutRepair(anchor: Bool, replacement: Bool) throws {
            try fixture { ancestry, support, _ in
                let owner = try AudioSnapshotOwnership.structuralFixture(ancestry: ancestry)
                let target = support.appending(path: anchor ? "ownership" : "ownership/.owner")
                let saved = anchor ? target.appendingPathExtension("saved") : support.appending(path: "owner.saved")
                let before = try pin(target)
                try FileManager.default.moveItem(at: target, to: saved)
                if replacement {
                    if anchor {
                        try FileManager.default.createDirectory(
                            at: target, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                    } else {
                        try Data().write(to: target)
                        try #require(chmod(target.path, 0o600) == 0)
                    }
                }
                let names = try FileManager.default.contentsOfDirectory(atPath: support.path).sorted()
                let replacementPin = replacement ? try pin(target) : nil
                if !anchor {
                    #expect(
                        try FileManager.default.contentsOfDirectory(atPath: target.deletingLastPathComponent().path)
                            == (replacement ? [".owner"] : []))
                    #expect(try Data(contentsOf: saved).isEmpty)
                }
                #expect(throws: AudioSnapshotError.unsafeNamespace) { try owner.validate() }
                #expect(try pin(saved) == before)
                if let replacementPin { #expect(try pin(target) == replacementPin) }
                #expect(try FileManager.default.contentsOfDirectory(atPath: support.path).sorted() == names)
                if !anchor {
                    #expect(
                        try FileManager.default.contentsOfDirectory(atPath: target.deletingLastPathComponent().path)
                            == (replacement ? [".owner"] : []))
                    #expect(try Data(contentsOf: saved).isEmpty)
                }
                #expect(FileManager.default.fileExists(atPath: target.path) == replacement)
                if replacement { try FileManager.default.removeItem(at: target) }
                try FileManager.default.moveItem(at: saved, to: target)
                // This primitive has no terminal latch. Restoring the SAME inode can validate again.
                try owner.validate()
            }
        }

        @Test func emptyExistingAnchorCanCreateOwnerButCacheOnlyPurgeCannotSplitLock() throws {
            try fixture { ancestry, support, library in
                let anchor = support.appending(path: "ownership")
                try FileManager.default.createDirectory(
                    at: anchor, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                let owner = try AudioSnapshotOwnership.structuralFixture(ancestry: ancestry)
                let before = try pin(anchor.appending(path: ".owner"))
                let caches = library.appending(path: "Caches")
                try FileManager.default.createDirectory(at: caches, withIntermediateDirectories: false)
                try Data().write(to: caches.appending(path: ".owner"))
                try FileManager.default.moveItem(at: caches, to: library.appending(path: "Caches-saved"))
                try FileManager.default.createDirectory(at: caches, withIntermediateDirectories: false)
                try owner.validate()
                for _ in 0..<2 {
                    #expect(throws: AudioSnapshotError.busy) {
                        try AudioSnapshotOwnership.structuralFixture(ancestry: ancestry)
                    }
                }
                #expect(try pin(anchor.appending(path: ".owner")) == before)
                #expect(try FileManager.default.contentsOfDirectory(atPath: caches.path).isEmpty)
            }
        }
    }
#endif
