import Darwin
import Foundation
import Testing

@testable import ABSDownloads

#if os(macOS)
    @Suite struct AudioSourceRootTests {
        private func withRoot(_ body: (URL) throws -> Void) throws {
            let temporary = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(
                at: temporary, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer {
                do { try FileManager.default.removeItem(at: temporary) } catch { Issue.record(error) }
            }
            let path = try #require(realpath(temporary.path, nil))
            defer { free(path) }
            let root = URL(filePath: String(cString: path), directoryHint: .isDirectory)
            try Data("generated-root-test".utf8).write(to: root.appending(path: ".audio-source-test-root"))
            try body(root)
        }

        private func mirror(_ root: URL) throws -> (data: URL, library: URL, support: URL) {
            let data = root.appending(path: "Data")
            let library = data.appending(path: "Library")
            let support = library.appending(path: "Application Support")
            for (directory, mode) in [(data, 0o700), (library, 0o755), (support, 0o755)] {
                try FileManager.default.createDirectory(
                    at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: mode])
            }
            try Data("generated unchanged leaf".utf8).write(to: support.appending(path: "leaf-marker"))
            return (data, library, support)
        }

        private struct LeafState: Equatable {
            let device: dev_t
            let inode: ino_t
            let mode: mode_t
            let bytes: Data
            let names: [String]
        }

        private func leafState(_ support: URL) throws -> LeafState {
            var info = stat()
            try #require(lstat(support.path, &info) == 0)
            return LeafState(
                device: info.st_dev, inode: info.st_ino, mode: info.st_mode,
                bytes: try Data(contentsOf: support.appending(path: "leaf-marker")),
                names: try FileManager.default.contentsOfDirectory(atPath: support.path).sorted())
        }

        @Test func safeMirroredPrivateAncestryPassesWithoutMintingProductionAuthority() throws {
            try withRoot { root in
                let paths = try mirror(root)
                let before = try leafState(paths.support)
                #expect(before.mode & 0o777 == 0o755)
                let ancestry = try AudioSourceRootAncestry(dataDirectory: paths.data)
                try ancestry.validate()
                #expect(try leafState(paths.support) == before)
                #expect(try FileManager.default.contentsOfDirectory(atPath: paths.data.path) == ["Library"])
                #expect(
                    try FileManager.default.contentsOfDirectory(atPath: paths.library.path) == ["Application Support"])
            }
        }

        @Test(arguments: [false, true], [false, true])
        func unsafeSandboxAncestorRejectsMintAndRevalidation(library: Bool, acl: Bool) throws {
            try withRoot { root in
                let paths = try mirror(root)
                let parent = library ? paths.library : paths.data
                let mode: mode_t = library ? 0o755 : 0o700
                let before = try leafState(paths.support)
                let ancestry = try AudioSourceRootAncestry(dataDirectory: paths.data)
                try ancestry.validate()
                let empty = try #require(acl_init(0))
                defer { acl_free(UnsafeMutableRawPointer(empty)) }
                defer {
                    if acl {
                        #expect(acl_set_file(parent.path, ACL_TYPE_EXTENDED, empty) == 0)
                    } else {
                        #expect(chmod(parent.path, mode) == 0)
                    }
                }
                if acl {
                    let text = "!#acl 1\ngroup:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:allow:read\n"
                    let granted = try #require(acl_from_text(text))
                    defer { acl_free(UnsafeMutableRawPointer(granted)) }
                    try #require(acl_set_file(parent.path, ACL_TYPE_EXTENDED, granted) == 0)
                } else {
                    try #require(chmod(parent.path, mode | 0o020) == 0)
                }
                let expected: AudioSnapshotError =
                    acl ? .unsafeSource : .system("directory owner or write policy", EACCES)
                #expect(throws: expected) { try AudioSourceRootAncestry(dataDirectory: paths.data) }
                #expect(throws: expected) { try ancestry.validate() }
                #expect(try leafState(paths.support) == before)
                #expect(try FileManager.default.contentsOfDirectory(atPath: paths.data.path) == ["Library"])
                #expect(
                    try FileManager.default.contentsOfDirectory(atPath: paths.library.path) == ["Application Support"])
                var unchanged = stat()
                try #require(lstat(parent.path, &unchanged) == 0)
                if acl {
                    let retained = try #require(acl_get_file(parent.path, ACL_TYPE_EXTENDED))
                    defer { acl_free(UnsafeMutableRawPointer(retained)) }
                    var entry: acl_entry_t?
                    #expect(acl_get_entry(retained, Int32(ACL_FIRST_ENTRY.rawValue), &entry) == 0)
                } else {
                    #expect(unchanged.st_mode & 0o777 == (mode | 0o020))
                }
            }
        }

        @Test(arguments: [false, true])
        func replacementAncestorInvalidatesRetainedChainWithUnchangedLeaf(library: Bool) throws {
            try withRoot { root in
                let paths = try mirror(root)
                let ancestry = try AudioSourceRootAncestry(dataDirectory: paths.data)
                let before = try leafState(paths.support)
                let parent = library ? paths.library : paths.data
                let saved = parent.deletingLastPathComponent().appending(path: parent.lastPathComponent + "-saved")
                try FileManager.default.moveItem(at: parent, to: saved)
                try FileManager.default.createDirectory(
                    at: parent, withIntermediateDirectories: false,
                    attributes: [.posixPermissions: library ? 0o755 : 0o700])
                // Move the original child back under a NEW parent: Support's inode/bytes/mode
                // stay the same, so a leaf-only identity check would incorrectly admit it.
                let child = library ? "Application Support" : "Library"
                try FileManager.default.moveItem(at: saved.appending(path: child), to: parent.appending(path: child))
                #expect(try leafState(paths.support) == before)
                #expect(throws: AudioSnapshotError.unsafeNamespace) { try ancestry.validate() }
                #expect(try leafState(paths.support) == before)
            }
        }

        @Test func mirroredDataSymlinkIsRejectedBySearchOnlyAtomicOpen() throws {
            try withRoot { root in
                let paths = try mirror(root)
                let alias = root.appending(path: "Data-alias")
                try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: paths.data)
                #expect(throws: AudioSnapshotError.system("open directory", ELOOP)) {
                    try AudioSourceRootAncestry(dataDirectory: alias)
                }
            }
        }

        @Test func unsandboxedPackageProcessCannotMintProductionOrigin() throws {
            #expect(throws: AudioSnapshotError.unsupportedPlatform) { try AudioSourceRoot.testOrigin() }
        }

        @Test func productionMintRejectsTemporaryOriginWithoutCreatingNamespace() throws {
            try withRoot { root in
                let before = try FileManager.default.contentsOfDirectory(atPath: root.path)
                #expect(throws: AudioSnapshotError.unsafeNamespace) {
                    try AudioSourceRoot.qualify(locations: DownloadLocations(root: root))
                }
                #expect(throws: AudioSnapshotError.unsafeNamespace) {
                    try AudioSnapshotStorage(locations: DownloadLocations(root: root))
                }
                #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == before)
            }
        }

        @Test func atomicDirectoryOpenRejectsSymlinkAncestryWithoutResolvingIt() throws {
            try withRoot { root in
                let directory = root.appending(path: "real")
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
                let alias = root.appending(path: "alias")
                try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: directory)
                #expect(throws: AudioSnapshotError.system("open directory", ELOOP)) {
                    try AudioSnapshotNamespace.openDirectory(alias)
                }
                let fd = try AudioSnapshotNamespace.openDirectory(directory)
                defer { close(fd) }
                try AudioSourceRoot.checkLocal(fd)
                #expect(try AudioSnapshotNamespace.checkDirectory(fd).st_uid == geteuid())
            }
        }

        @Test func unsafePermissionsAreRejectedNotRepaired() throws {
            try withRoot { root in
                #expect(chmod(root.path, 0o720) == 0)
                #expect(throws: (any Error).self) { try AudioSnapshotNamespace.openDirectory(root) }
                var unchanged = stat()
                #expect(lstat(root.path, &unchanged) == 0)
                #expect(unchanged.st_mode & 0o777 == 0o720)
            }
        }

        @Test func extendedACLIsRejectedNotRemoved() throws {
            try withRoot { root in
                let text = "!#acl 1\ngroup:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:allow:read\n"
                let acl = try #require(acl_from_text(text))
                defer { acl_free(UnsafeMutableRawPointer(acl)) }
                try #require(acl_set_file(root.path, ACL_TYPE_EXTENDED, acl) == 0)
                #expect(throws: (any Error).self) { try AudioSnapshotNamespace.openDirectory(root) }
                let retained = try #require(acl_get_file(root.path, ACL_TYPE_EXTENDED))
                defer { acl_free(UnsafeMutableRawPointer(retained)) }
                var entry: acl_entry_t?
                #expect(acl_get_entry(retained, Int32(ACL_FIRST_ENTRY.rawValue), &entry) == 0)
            }
        }
    }
#endif
