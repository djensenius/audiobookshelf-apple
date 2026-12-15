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
