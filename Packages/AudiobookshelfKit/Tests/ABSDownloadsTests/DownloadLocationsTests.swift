import Darwin
import Foundation
import Testing

@testable import ABSData
@testable import ABSDownloads

@Suite struct DownloadLocationsTests {
    private let root = FileManager.default.temporaryDirectory.appending(path: "locations-\(UUID().uuidString)")

    @Test func resolvesRelativePathsUnderDownloadsRoot() throws {
        let locations = DownloadLocations(root: root)
        let url = try locations.fileURL(forRelativePath: "li_1/Chapter 1.mp3")
        #expect(url == root.appending(path: "Downloads/li_1/Chapter 1.mp3"))
        #expect(locations.resumeDataRoot.path(percentEncoded: false).hasSuffix("/ResumeData/"))
    }

    @Test(arguments: [
        "", "/etc/passwd", "../outside.mp3", "li_1/../../outside.mp3", "./li_1/1.mp3", "li_1//1.mp3", "li_1/",
        // A combining mark after `/` joins it into one Character, but the `/` still separates.
        "../\u{0301}x", "li_1/../\u{0301}../x", "/\u{0301}etc/passwd", "./\u{0301}x", "li_1//\u{0301}x",
    ])
    func rejectsPathsThatCouldLeaveTheRoot(path: String) {
        #expect(throws: DownloadLocations.PathError.invalidRelativePath(path)) {
            try DownloadLocations(root: root).fileURL(forRelativePath: path)
        }
    }

    /// `..` followed by a combining mark is an ordinary name, not the parent directory.
    @Test(arguments: ["li_1/..\u{0301}/1.mp3", "li_1/\u{0301}x/1.mp3", "\u{0301}../1.mp3", ".\u{0301}/1.mp3"])
    func acceptsCombiningMarkNamesInsideTheRoot(path: String) throws {
        let locations = DownloadLocations(root: root)
        let url = try locations.fileURL(forRelativePath: path)
        // Compare scalars: a combining mark would merge with the root's trailing `/` as Characters.
        let resolved = url.standardizedFileURL.path(percentEncoded: false).unicodeScalars
        #expect(
            resolved.starts(
                with: locations.downloadsRoot.standardizedFileURL.path(percentEncoded: false).unicodeScalars))
        let depth = path.unicodeScalars.split(separator: "/").count
        #expect(url.standardizedFileURL.pathComponents.count == locations.downloadsRoot.pathComponents.count + depth)
    }

    @Test func prepareCreatesDirectoriesExcludedFromBackup() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let locations = DownloadLocations(root: root)

        try locations.prepare()
        let file = try locations.fileURL(forRelativePath: "li_1/1.mp3")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("kept".utf8).write(to: file)
        // Running it again changes nothing.
        try locations.prepare()

        for directory in [locations.downloadsRoot, locations.resumeDataRoot, locations.transfersRoot] {
            // A fresh URL, so no cached values are read.
            let values = try URL(filePath: directory.path(percentEncoded: false))
                .resourceValues(forKeys: [.isDirectoryKey, .isExcludedFromBackupKey])
            #expect(values.isDirectory == true)
            #expect(values.isExcludedFromBackup == true)
            #if os(iOS)
                let attributes = try FileManager.default.attributesOfItem(atPath: directory.path(percentEncoded: false))
                #expect(
                    attributes[.protectionKey] as? FileProtectionType == .completeUntilFirstUserAuthentication)
            #endif
        }
        #expect(try Data(contentsOf: file) == Data("kept".utf8))
    }

    @Test func moveReplacesExistingFile() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = try DownloadLocations(root: root).fileURL(forRelativePath: "li_1/1.mp3")
        let first = root.appending(path: "first.tmp")
        let second = root.appending(path: "second.tmp")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: first)
        try Data("newer".utf8).write(to: second)

        try DownloadLocations.moveFile(at: first, to: destination)
        try DownloadLocations.moveFile(at: second, to: destination)

        #expect(try Data(contentsOf: destination) == Data("newer".utf8))
        #expect(DownloadLocations.fileSize(at: destination) == 5)
        #expect(!FileManager.default.fileExists(atPath: second.path(percentEncoded: false)))
        #expect(DownloadLocations.fileSize(at: root.appending(path: "missing")) == nil)
    }

    private func staged(_ text: String, locations: DownloadLocations) throws -> URL {
        let file = locations.stagedFile(partID: UUID(), attemptID: UUID())
        try FileManager.default.createDirectory(at: locations.incomingRoot, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file, options: .withoutOverwriting)
        return file
    }

    // Deliberately keep the default temporary root uncanonicalized (/var on macOS/iPhone).
    @Test func freshPublicationUnderUncanonicalTemporaryRootNeverChangesAnyOldOpenInode() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let locations = DownloadLocations(root: root)
        let destination = try locations.fileURL(forRelativePath: "book/audio.mp3")
        var held: [(Int32, Data, ino_t)] = []
        defer { for (fd, _, _) in held { close(fd) } }
        for text in ["first whole payload", "second replacement", "third"] {
            let source = try staged(text, locations: locations)
            var before = stat()
            #expect(lstat(source.path, &before) == 0)
            try DownloadLocations.publishFresh(staged: source, to: destination)
            var published = stat()
            #expect(lstat(destination.path, &published) == 0)
            #expect(before.st_ino == published.st_ino)
            #expect(try Data(contentsOf: destination) == Data(text.utf8))
            #expect(!FileManager.default.fileExists(atPath: source.path))
            for (fd, expected, inode) in held {
                #expect(published.st_ino != inode)
                var actual = Data(count: expected.count)
                let readCount = actual.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, 0) }
                #expect(readCount == expected.count)
                #expect(actual == expected)
            }
            let fd = open(destination.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            try #require(fd >= 0)
            held.append((fd, Data(text.utf8), published.st_ino))
        }
    }

    @Test(arguments: [
        ("hardlink", EACCES), ("symlink", ELOOP), ("directory", EACCES), ("invalid-name", EINVAL),
        ("destination-hardlink-nlink-refusal", EACCES), ("destination-directory", EINVAL),
        ("destination-symlink", EINVAL), ("writable-source", EACCES), ("writable-incoming", EACCES),
    ])
    func refusesUnsafePublicationWithoutLosingStagedBytes(kind: String, code: Int32) throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let locations = DownloadLocations(root: root)
        let source = try staged("safe staged bytes", locations: locations)
        let destination = try locations.fileURL(forRelativePath: "book/audio.mp3")
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        var offered = source
        switch kind {
        case "hardlink":
            #expect(link(source.path, root.appending(path: "alias").path) == 0)
        case "symlink":
            offered = locations.stagedFile(partID: UUID(), attemptID: UUID())
            #expect(symlink(source.path, offered.path) == 0)
        case "directory":
            offered = locations.stagedFile(partID: UUID(), attemptID: UUID())
            try FileManager.default.createDirectory(at: offered, withIntermediateDirectories: false)
        case "invalid-name":
            offered = locations.incomingRoot.appending(path: "ordinary-file")
            try Data("not a transfer".utf8).write(to: offered)
        case "destination-directory":
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        case "destination-symlink":
            #expect(symlink(source.path, destination.path) == 0)
        case "writable-source": #expect(chmod(source.path, 0o666) == 0)
        case "writable-incoming": #expect(chmod(locations.incomingRoot.path, 0o777) == 0)
        default:
            // Same-inode destination is rejected by nlink first, not the later inode check.
            #expect(link(source.path, destination.path) == 0)
        }
        do {
            try DownloadLocations.publishFresh(staged: offered, to: destination)
            Issue.record("Unsafe publication unexpectedly succeeded")
        } catch {
            let error = error as NSError
            #expect(error.domain == NSPOSIXErrorDomain && error.code == Int(code))
        }
        #expect(try Data(contentsOf: source) == Data("safe staged bytes".utf8))
        if kind == "invalid-name" { #expect(try Data(contentsOf: offered) == Data("not a transfer".utf8)) }
    }

    @Test(arguments: [false, true])
    func refusesSymlinkAtEitherFinalParentWithoutLosingStagedBytes(sourceAlias: Bool) throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let locations = DownloadLocations(root: root)
        let source = try staged("kept", locations: locations)
        let destination = try locations.fileURL(forRelativePath: "book/audio.mp3")
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let parent = sourceAlias ? locations.incomingRoot : destination.deletingLastPathComponent()
        let moved = root.appending(path: "held-parent")
        try FileManager.default.moveItem(at: parent, to: moved)
        #expect(symlink(moved.path, parent.path) == 0)
        // Darwin reports ENOTDIR or ELOOP for a final directory symlink; require this OS's
        // exact no-follow errno, never an unrelated error from publication's earlier checks.
        let fd = open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        let code = errno
        if fd >= 0 { close(fd) }
        try #require(fd < 0 && (code == ENOTDIR || code == ELOOP))
        do {
            try DownloadLocations.publishFresh(staged: source, to: destination)
            Issue.record("Final-parent alias unexpectedly accepted")
        } catch {
            let error = error as NSError
            #expect(error.domain == NSPOSIXErrorDomain && error.code == Int(code))
        }
        let kept = sourceAlias ? moved.appending(path: source.lastPathComponent) : source
        #expect(try Data(contentsOf: kept) == Data("kept".utf8))
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    @Test func refusesCrossDevicePublicationWithoutCopyFallback() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let locations = DownloadLocations(root: root)
        let source = try staged("kept", locations: locations)
        var from = stat()
        var device = stat()
        try #require(lstat(source.path, &from) == 0 && stat("/dev", &device) == 0)
        try #require(from.st_dev != device.st_dev)
        let target = URL(filePath: "/dev/abs-generated-" + UUID().uuidString)
        do {
            try DownloadLocations.publishFresh(staged: source, to: target)
            Issue.record("Cross-device publication unexpectedly succeeded")
        } catch {
            let error = error as NSError
            #expect(error.domain == NSPOSIXErrorDomain && error.code == Int(EXDEV))
        }
        #expect(try Data(contentsOf: source) == Data("kept".utf8))
    }

    @Test(.timeLimit(.minutes(1))) func realCompletionSaveRetryKeepsFreshInodeAndOldOpenBytes() async throws {
        let network = StubGate()
        let harness = try await DownloadHarness { _ in .status(200, gate: network) }
        let partID = UUID()
        let record = try await harness.addRecord(parts: [partID])
        let destination = harness.fileURL("li_1/1.mp3")
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let old = Data("old complete audio".utf8)
        try old.write(to: destination)
        let fd = open(destination.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        try #require(fd >= 0)
        defer { close(fd) }
        var oldInfo = stat()
        #expect(fstat(fd, &oldInfo) == 0)
        let clock = FiringClock()
        let engine = harness.makeEngine(clock: clock)
        await engine.start(partIDs: [partID])
        await harness.waitForRequests(1)
        let task = try #require(await harness.session?.session.allTasks.first { $0.partID == partID })
        let attempt = try #require(task.attemptID)
        let source = harness.locations.stagedFile(partID: partID, attemptID: attempt)
        try FileManager.default.createDirectory(at: harness.locations.incomingRoot, withIntermediateDirectories: true)
        try Data("audio-bytes".utf8).write(to: source, options: .withoutOverwriting)
        await harness.store.failNextCommit(with: TestError())
        await engine.delegate.post(.completed(task, .staged(bytes: 11, file: source)))
        _ = await clock.started.first { _ in true }
        var published = stat()
        #expect(lstat(destination.path, &published) == 0)
        #expect(published.st_ino != oldInfo.st_ino)
        let running = try await harness.store.part(id: partID)
        #expect(running?.state == .running)
        clock.fire()
        #expect(await engine.nextRecordComplete() != nil)
        let saved = try await harness.store.record(id: record.id)
        #expect(saved == nil)
        var retried = stat()
        #expect(lstat(destination.path, &retried) == 0)
        #expect(retried.st_ino == published.st_ino)
        #expect(try Data(contentsOf: destination) == Data("audio-bytes".utf8))
        var bytes = Data(count: old.count)
        let count = bytes.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, 0) }
        #expect(count == old.count && bytes == old)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func freshRenameUsesActualEngineMovedFileClassification(isNewer: Bool) async throws {
        let harness = try await DownloadHarness { _ in .status(200) }
        let part = UUID()
        try await harness.addRecord(parts: [part], state: .downloading, partState: .running)
        try harness.locations.markTransferStart(partID: part)
        let start = try #require(harness.locations.transferStart(partID: part))
        let source = try staged("audio-bytes", locations: harness.locations)
        try FileManager.default.setAttributes(
            [.modificationDate: isNewer ? start.addingTimeInterval(60) : Date.distantPast], ofItemAtPath: source.path)
        try DownloadLocations.publishFresh(staged: source, to: harness.fileURL("li_1/1.mp3"))
        let engine = harness.makeEngine()
        #expect(await engine.activate())
        #expect(await engine.nextRecordComplete() != nil)
        // Activation calls the private movedFileSize, not an mtime-only imitation of it.
        #expect(harness.requests.count == (isNewer ? 0 : 1))
    }

    @Test func recognisesOutOfSpaceErrors() {
        let posix = NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        let wrapped = NSError(
            domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError, userInfo: [NSUnderlyingErrorKey: posix])
        #expect(DownloadLocations.isOutOfSpace(CocoaError(.fileWriteOutOfSpace)))
        #expect(DownloadLocations.isOutOfSpace(wrapped))
        #expect(!DownloadLocations.isOutOfSpace(CocoaError(.fileWriteNoPermission)))
        #expect(!DownloadLocations.isOutOfSpace(URLError(.networkConnectionLost)))
    }
}
