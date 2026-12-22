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

        @Test(arguments: [false, true])
        func relativeAncestryDescentRefusesLibraryOrSupportSymlink(library: Bool) throws {
            try withRoot { root in
                let paths = try mirror(root)
                let replaced = library ? paths.library : paths.support
                let saved = root.appending(path: "saved-directory")
                try FileManager.default.moveItem(at: replaced, to: saved)
                try FileManager.default.createSymbolicLink(at: replaced, withDestinationURL: saved)
                var before = stat()
                try #require(lstat(replaced.path, &before) == 0)
                #expect(throws: (any Error).self) { try AudioSourceRootAncestry(dataDirectory: paths.data) }
                var after = stat()
                try #require(lstat(replaced.path, &after) == 0)
                #expect(before.st_dev == after.st_dev && before.st_ino == after.st_ino)
                #expect(after.st_mode & S_IFMT == S_IFLNK)
                let destination = try FileManager.default.destinationOfSymbolicLink(atPath: replaced.path)
                #expect(destination == saved.path)
            }
        }

        @Test(arguments: 0..<6)
        func cachesDescentRefusesUnsafeOrMissingLeafWithoutRepair(kind: Int) throws {
            try withRoot { root in
                let paths = try mirror(root)
                let ancestry = try AudioSourceRootAncestry(dataDirectory: paths.data)
                let caches = paths.library.appending(path: "Caches")
                if kind == 1 {
                    try FileManager.default.createSymbolicLink(at: caches, withDestinationURL: paths.support)
                } else if kind == 2 {
                    try Data().write(to: caches)
                } else if kind >= 3 {
                    try FileManager.default.createDirectory(
                        at: caches, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                    if kind == 3 { try #require(chmod(caches.path, 0o720) == 0) }
                    if kind == 4 {
                        let acl = try #require(
                            acl_from_text(
                                "!#acl 1\ngroup:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:allow:read\n"))
                        defer { acl_free(UnsafeMutableRawPointer(acl)) }
                        try #require(acl_set_file(caches.path, ACL_TYPE_EXTENDED, acl) == 0)
                    }
                }
                let before = try FileManager.default.contentsOfDirectory(atPath: paths.library.path).sorted()
                var cacheBefore = stat()
                let existed = lstat(caches.path, &cacheBefore) == 0
                let support = try leafState(paths.support)
                try ancestry.validate()  // Source ancestry never depends on Caches.
                if kind == 5 {
                    let fd = try ancestry.openCaches()
                    defer { close(fd) }
                    try ancestry.validateCaches(fd)
                } else {
                    let expected: [AudioSnapshotError] = [
                        .system("open private sandbox directory", ENOENT),
                        .system("open private sandbox directory", ENOTDIR),
                        .system("open private sandbox directory", ENOTDIR),
                        .system("directory owner or write policy", EACCES), .unsafeSource,
                    ]
                    #expect(throws: expected[kind]) { try ancestry.openCaches() }
                }
                #expect(try FileManager.default.contentsOfDirectory(atPath: paths.library.path).sorted() == before)
                #expect(try leafState(paths.support) == support)
                var cacheAfter = stat()
                #expect((lstat(caches.path, &cacheAfter) == 0) == existed)
                if existed {
                    #expect(cacheBefore.st_dev == cacheAfter.st_dev && cacheBefore.st_ino == cacheAfter.st_ino)
                    #expect(cacheBefore.st_mode == cacheAfter.st_mode && cacheBefore.st_uid == cacheAfter.st_uid)
                    #expect(cacheBefore.st_nlink == cacheAfter.st_nlink && cacheBefore.st_size == cacheAfter.st_size)
                }
                if kind == 3 {
                    var unchanged = stat()
                    try #require(lstat(caches.path, &unchanged) == 0)
                    #expect(unchanged.st_mode & 0o777 == 0o720)
                }
                if kind == 4 {
                    let retained = try #require(acl_get_file(caches.path, ACL_TYPE_EXTENDED))
                    defer { acl_free(UnsafeMutableRawPointer(retained)) }
                    var entry: acl_entry_t?
                    #expect(acl_get_entry(retained, Int32(ACL_FIRST_ENTRY.rawValue), &entry) == 0)
                }
            }
        }

        @Test(arguments: [false, true])
        func cachesPinRejectsReplacedLibraryOrCachesWithSupportIntact(library: Bool) throws {
            try withRoot { root in
                let paths = try mirror(root)
                let caches = paths.library.appending(path: "Caches")
                try FileManager.default.createDirectory(
                    at: caches, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                let ancestry = try AudioSourceRootAncestry(dataDirectory: paths.data)
                let fd = try ancestry.openCaches()
                defer { close(fd) }
                let support = try leafState(paths.support)
                let replaced = library ? paths.library : caches
                let saved = replaced.appendingPathExtension("saved")
                try FileManager.default.moveItem(at: replaced, to: saved)
                try FileManager.default.createDirectory(
                    at: replaced, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                if library {
                    for name in ["Caches", "Application Support"] {
                        try FileManager.default.moveItem(
                            at: saved.appending(path: name), to: paths.library.appending(path: name))
                    }
                }
                #expect(try leafState(paths.support) == support)
                #expect(throws: AudioSnapshotError.unsafeNamespace) { try ancestry.validateCaches(fd) }
                #expect(try leafState(paths.support) == support)
            }
        }

        @Test func validationScopeExpiresAndRejectsAnotherParentEvenWithIdenticalPins() throws {
            try withRoot { root in
                let paths = try mirror(root)
                let locations = DownloadLocations(root: paths.support)
                let selected = try AudioSnapshotRoots(
                    locations: locations, fixture: .structuralFixture(dataDirectory: paths.data))
                let wrong = try AudioSnapshotRoots(
                    locations: locations, fixture: .structuralFixture(dataDirectory: paths.data))
                let owner = try selected.acquireOwner()
                try FileManager.default.createDirectory(
                    at: paths.library.appending(path: "Caches"), withIntermediateDirectories: false,
                    attributes: [.posixPermissions: 0o700])
                let destination = try selected.openDestination()
                var expired: AudioSnapshotValidationScope?
                try selected.withValidatedScope { scope in
                    expired = scope  // Deliberate misuse: validity must expire, not rely on comments.
                    try owner.validate(in: scope)
                    try destination.withDescriptor(in: scope) { _ in }
                    try scope.withSupportDescriptor { _ in }
                }
                let scope = try #require(expired)
                #expect(throws: AudioSnapshotError.unsafeNamespace) { try owner.validate(in: scope) }
                #expect(throws: AudioSnapshotError.unsafeNamespace) { try scope.withSupportDescriptor { _ in } }
                #expect(throws: AudioSnapshotError.unsafeNamespace) {
                    try destination.withDescriptor(in: scope) { _ in }
                }
                try wrong.withValidatedScope { scope in
                    #expect(throws: AudioSnapshotError.unsafeNamespace) { try owner.validate(in: scope) }
                }
                try selected.withValidatedScope { scope in
                    try owner.validate(in: scope)
                    let saved = root.appending(path: "saved-Support")
                    try FileManager.default.moveItem(at: paths.support, to: saved)
                    try FileManager.default.createDirectory(
                        at: paths.support, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                    #expect(throws: AudioSnapshotError.unsafeNamespace) { try owner.validate(in: scope) }
                    try FileManager.default.removeItem(at: paths.support)
                    try FileManager.default.moveItem(at: saved, to: paths.support)
                }
                try owner.validate()  // Standalone safety remains independently validated.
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
                try AudioSourceRoot.requireLocalVolume(pinnedFD: fd, at: directory)
                #expect(try AudioSnapshotNamespace.checkDirectory(fd).st_uid == geteuid())
            }
        }

        @Test func localVolumeBracketRejectsReplacedDataBeforeQueryAndPreservesBothTrees() throws {
            try withRoot { root in
                let paths = try mirror(root)
                let original = try leafState(paths.support)
                let fd = try AudioSnapshotNamespace.openDirectory(paths.data, searchOnly: true)
                defer { close(fd) }
                let pinned = try AudioSnapshotNamespace.checkDirectory(fd)
                let saved = root.appending(path: "Data-saved")
                try FileManager.default.moveItem(at: paths.data, to: saved)
                let replacement = try mirror(root)
                let before = try leafState(replacement.support)
                var replacementPin = stat()
                try #require(lstat(replacement.data.path, &replacementPin) == 0)
                try #require(replacementPin.st_dev != pinned.st_dev || replacementPin.st_ino != pinned.st_ino)
                #expect(throws: AudioSnapshotError.unsafeNamespace) {
                    try AudioSourceRoot.requireLocalVolume(pinnedFD: fd, at: paths.data)
                }
                var after = stat()
                try #require(lstat(replacement.data.path, &after) == 0)
                #expect(after.st_dev == replacementPin.st_dev && after.st_ino == replacementPin.st_ino)
                #expect(after.st_mode == replacementPin.st_mode && after.st_uid == replacementPin.st_uid)
                #expect(after.st_nlink == replacementPin.st_nlink && after.st_size == replacementPin.st_size)
                #expect(try leafState(replacement.support) == before)
                #expect(try leafState(saved.appending(path: "Library/Application Support")) == original)
                #expect(try FileManager.default.contentsOfDirectory(atPath: replacement.data.path) == ["Library"])
                #expect(
                    try FileManager.default.contentsOfDirectory(atPath: replacement.library.path) == [
                        "Application Support"
                    ])
            }
        }

        @Test(arguments: 0..<4)
        func localVolumeDecisionRequiresExplicitTrue(kind: Int) throws {
            let results: [Result<Bool?, any Error>] = [
                .success(true), .success(nil), .success(false), .failure(CocoaError(.fileReadUnknown)),
            ]
            if kind == 0 {
                try AudioSourceRoot.requireLocalVolumeResult(results[kind])
            } else {
                #expect(throws: AudioSnapshotError.unsafeNamespace) {
                    try AudioSourceRoot.requireLocalVolumeResult(results[kind])
                }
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

        @Test(arguments: [false, true])
        func relativeDownloadsBindingRejectsReplacementOrSymlinkWithoutRepair(symlink: Bool) throws {
            try withRoot { root in
                let paths = try mirror(root)
                let downloads = paths.support.appending(path: "Downloads")
                try FileManager.default.createDirectory(
                    at: downloads, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                let locations = DownloadLocations(root: paths.support)
                let roots = try AudioSnapshotRoots(
                    locations: locations, fixture: .structuralFixture(dataDirectory: paths.data))
                let original = try AudioSnapshotNamespace.openDirectory(downloads)
                defer { close(original) }
                try roots.validateSource(locations, sourceFD: original)
                let saved = paths.support.appending(path: "Downloads-saved")
                try FileManager.default.moveItem(at: downloads, to: saved)
                if symlink {
                    try FileManager.default.createSymbolicLink(at: downloads, withDestinationURL: saved)
                } else {
                    try FileManager.default.createDirectory(
                        at: downloads, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                }
                let before = try FileManager.default.contentsOfDirectory(atPath: paths.support.path).sorted()
                var namedBefore = stat()
                try #require(lstat(downloads.path, &namedBefore) == 0)
                #expect {
                    try roots.validateSource(locations, sourceFD: original)
                } throws: { error in
                    guard let failure = error as? AudioSnapshotError else { return false }
                    guard symlink else { return failure == .unsafeSource }
                    // O_DIRECTORY and O_NOFOLLOW can reject the final symlink in either order.
                    return failure == .system("open qualified downloads", ELOOP)
                        || failure == .system("open qualified downloads", ENOTDIR)
                }
                var namedAfter = stat()
                try #require(lstat(downloads.path, &namedAfter) == 0)
                #expect(namedBefore.st_dev == namedAfter.st_dev && namedBefore.st_ino == namedAfter.st_ino)
                #expect(namedBefore.st_mode == namedAfter.st_mode)
                let after = try FileManager.default.contentsOfDirectory(atPath: paths.support.path).sorted()
                #expect(after == before)
                let retained = try AudioSnapshotNamespace.openDirectory(saved)
                defer { close(retained) }
                let retainedInfo = try AudioSnapshotNamespace.checkDirectory(retained)
                let originalInfo = try AudioSnapshotNamespace.checkDirectory(original)
                #expect(retainedInfo.st_ino == originalInfo.st_ino)
                #expect(!FileManager.default.fileExists(atPath: paths.library.appending(path: "Caches").path))
            }
        }

        @Test func denyOnlyACLIsRejectedNotMistakenForEmpty() throws {
            try withRoot { root in
                let text = "!#acl 1\ngroup:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:deny:write\n"
                let acl = try #require(acl_from_text(text))
                defer { acl_free(UnsafeMutableRawPointer(acl)) }
                try #require(acl_set_file(root.path, ACL_TYPE_EXTENDED, acl) == 0)
                // A stale absence errno must not turn the real entry into an empty ACL.
                errno = ENOENT
                #expect(throws: AudioSnapshotError.unsafeSource) { try AudioSnapshotNamespace.openDirectory(root) }
                let retained = try #require(acl_get_file(root.path, ACL_TYPE_EXTENDED))
                defer { acl_free(UnsafeMutableRawPointer(retained)) }
                var entry: acl_entry_t?
                let result = acl_get_entry(retained, Int32(ACL_FIRST_ENTRY.rawValue), &entry)
                #expect(result == 0)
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

/// Metadata policy tests are not installed-app or physical-device attestation.
@Suite struct AudioSourceRootIOSApplicationTests {
    @Test func consistentBundleObservationAloneDoesNotEnableHostOrSimulatorAttempts() throws {
        try AudioSourceRoot.requireIOSApplicationBundle(
            url: URL(filePath: "/generated/Example.app"), identifier: "generated.example",
            info: ["CFBundlePackageType": "APPL", "CFBundleSupportedPlatforms": ["iPhoneOS"]])
        #if !os(iOS) || targetEnvironment(simulator) || targetEnvironment(macCatalyst)
            #expect(!AudioSourceRoot.isNativeIOSAttemptSupported)
        #endif
    }

    @Test(arguments: 0..<12)
    func malformedOrNonNativeBundleObservationRefuses(kind: Int) {
        var url = URL(filePath: "/generated/Example.app")
        var identifier: String? = "generated.example"
        var info: [String: Any] = [
            "CFBundlePackageType": "APPL", "CFBundleSupportedPlatforms": ["iPhoneOS"],
        ]
        switch kind {
        case 0: url = URL(filePath: "/generated/Example.appex")
        case 1: url = URL(string: "https://generated.example/Example.app")!
        case 2: identifier = nil
        case 3: identifier = ""
        case 4: info["NSExtension"] = [String: String]()
        case 5: info["CFBundlePackageType"] = nil
        case 6: info["CFBundlePackageType"] = "XPC!"
        case 7: info["CFBundleSupportedPlatforms"] = nil
        case 8: info["CFBundleSupportedPlatforms"] = ["iPhoneSimulator"]
        case 9: info["CFBundleSupportedPlatforms"] = ["MacOSX"]
        case 10: info["CFBundleSupportedPlatforms"] = ["iPhoneOS", "XR OS"]
        default: info["CFBundleSupportedPlatforms"] = "iPhoneOS"
        }
        #expect(throws: AudioSnapshotError.unsupportedPlatform) {
            try AudioSourceRoot.requireIOSApplicationBundle(url: url, identifier: identifier, info: info)
        }
    }
}

#if os(iOS)
    @Suite struct AudioSourceRootIOSCompilePathTests {
        @Test func structuralRootsRejectBeforeOpeningSuppliedPaths() throws {
            let fixture = FileManager.default.temporaryDirectory.appending(
                path: "native-input-refusal-" + UUID().uuidString)
            let data = fixture.appending(path: "Data")
            let support = data.appending(path: "Library/Application Support")
            try #require(!FileManager.default.fileExists(atPath: fixture.path))
            #expect(throws: AudioSnapshotError.unsupportedPlatform) {
                try AudioSnapshotRoots(
                    locations: DownloadLocations(root: support), fixture: .structuralFixture(dataDirectory: data))
            }
            #expect(!FileManager.default.fileExists(atPath: fixture.path))
            #expect(!FileManager.default.fileExists(atPath: data.path))
            #expect(!FileManager.default.fileExists(atPath: support.path))
        }

        #if !targetEnvironment(macCatalyst)
            @Test func nativeModeSelectsFoundationProtectedCopyWithoutCreatingPayload() {
                switch AudioSnapshotCreationMode.native {
                case .protectedCopy(let fileSystem, _):
                    #expect(fileSystem is FoundationAudioProtectedTrackFileSystem)
                case .clone:
                    Issue.record("Native iOS must not select clone or clone-to-copy fallback")
                }
            }
        #endif

        #if targetEnvironment(simulator) || targetEnvironment(macCatalyst)
            @Test func unsupportedEnvironmentRefusesOriginAndProductionNamespace() {
                #expect(!AudioSourceRoot.isNativeIOSAttemptSupported)
                #expect(throws: AudioSnapshotError.unsupportedPlatform) { try AudioSourceRoot.testOrigin() }
                #expect(throws: AudioSnapshotError.unsupportedPlatform) {
                    try AudioSnapshotNamespace(locations: DownloadLocations())
                }
            }
        #endif
    }
#endif

/// Portable observation-policy tests do not demonstrate filesystem ACL support on iOS.
@Suite struct AudioSourceRootACLObservationTests {
    @Test func missingENOENTIsAbsent() throws {
        try AudioSnapshotNamespace.requireEmptyACL(.missing(error: ENOENT))
    }

    @Test func nonnullFirstEntryMinusOneEINVALIsEmpty() throws {
        try AudioSnapshotNamespace.requireEmptyACL(.firstEntry(result: -1, error: EINVAL))
    }

    @Test func missingENOTSUPIsUnsupported() {
        #expect(throws: AudioSnapshotError.unsupportedPlatform) {
            try AudioSnapshotNamespace.requireEmptyACL(.missing(error: ENOTSUP))
        }
    }

    @Test func missingEOPNOTSUPPIsUnsupported() {
        #expect(throws: AudioSnapshotError.unsupportedPlatform) {
            try AudioSnapshotNamespace.requireEmptyACL(.missing(error: EOPNOTSUPP))
        }
    }

    @Test func missingENOSYSIsUnsupported() {
        #expect(throws: AudioSnapshotError.unsupportedPlatform) {
            try AudioSnapshotNamespace.requireEmptyACL(.missing(error: ENOSYS))
        }
    }

    @Test(arguments: [Int32(0), EINVAL, EACCES, EIO, EBADF])
    func missingOtherErrorNeverMeansAbsent(error: Int32) {
        #expect(throws: AudioSnapshotError.unsafeSource) {
            try AudioSnapshotNamespace.requireEmptyACL(.missing(error: error))
        }
    }

    @Test(arguments: [Int32(0), ENOENT, EACCES, EIO, ENOTSUP, EOPNOTSUPP, ENOSYS])
    func minusOneWithoutEINVALNeverMeansEmpty(error: Int32) {
        #expect(throws: AudioSnapshotError.unsafeSource) {
            try AudioSnapshotNamespace.requireEmptyACL(.firstEntry(result: -1, error: error))
        }
    }

    @Test(arguments: [Int32(0), EINVAL, ENOENT])
    func realEntryRejectsEvenWithStaleEmptyOrAbsentError(error: Int32) {
        #expect(throws: AudioSnapshotError.unsafeSource) {
            try AudioSnapshotNamespace.requireEmptyACL(.firstEntry(result: 0, error: error))
        }
    }

    @Test(arguments: [Int32(-2), 1, 2, Int32.max], [Int32(0), EINVAL, ENOENT])
    func unexpectedEntryResultNeverMeansEmpty(result: Int32, error: Int32) {
        #expect(throws: AudioSnapshotError.unsafeSource) {
            try AudioSnapshotNamespace.requireEmptyACL(.firstEntry(result: result, error: error))
        }
    }
}
