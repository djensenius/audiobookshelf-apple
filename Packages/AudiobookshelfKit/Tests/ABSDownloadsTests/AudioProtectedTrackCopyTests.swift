import Darwin
import Foundation
import Testing

@testable import ABSDownloads

#if os(macOS)
    /// Host fakes test sequencing only, never iOS protection enforcement or ACL qualification.
    @Suite(.timeLimit(.minutes(1))) struct AudioProtectedTrackCopyTests {
        private enum ControlError: Error, Equatable { case denied }

        private final class FileSystem: AudioProtectedTrackFileSystem {
            var creates = 0
            var reads = 0
            var create: (URL) throws -> Void = { url in
                let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
                guard fd >= 0 else { throw ControlError.denied }
                close(fd)
            }
            var readback: (URL) throws -> FileProtectionType? = { _ in .completeUntilFirstUserAuthentication }

            func createEmpty(at url: URL) throws {
                creates += 1
                try create(url)
            }

            func protectionClass(at url: URL) throws -> FileProtectionType? {
                reads += 1
                return try readback(url)
            }
        }

        private final class Parent {
            let url: URL
            let fd: Int32
            let device: dev_t

            init() throws {
                let temporary = FileManager.default.temporaryDirectory.appending(
                    path: "protected-copy-" + UUID().uuidString)
                try FileManager.default.createDirectory(
                    at: temporary, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                guard let canonical = realpath(temporary.path, nil) else { throw ControlError.denied }
                defer { free(canonical) }
                url = URL(filePath: String(cString: canonical), directoryHint: .isDirectory)
                fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
                var info = stat()
                guard fd >= 0, fstat(fd, &info) == 0 else { throw ControlError.denied }
                device = info.st_dev
            }

            deinit {
                close(fd)
                try? FileManager.default.removeItem(at: url)
            }

            var leaf: URL { url.appending(path: "0") }

            func info(_ name: String = "0") throws -> stat {
                var value = stat()
                guard fstatat(fd, name, &value, AT_SYMLINK_NOFOLLOW) == 0 else { throw ControlError.denied }
                return value
            }

            func writer(
                _ fs: FileSystem, leaf: Int = 0, record: (CapturedFileIdentity) throws -> Void = { _ in }
            ) throws -> AudioProtectedTrackWriter {
                try AudioProtectedTrackCopy.create(
                    parentFD: fd, parentURL: url, device: device, leaf: leaf, fileSystem: fs, record: record)
            }

            func createAndDrop(_ fs: FileSystem, leaf: Int = 0) throws {
                let created = try self.writer(fs, leaf: leaf)
                _ = created.descriptor
            }
        }

        private func descriptorPath(_ fd: Int32) -> (result: Int32, error: Int32, path: String) {
            var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            let observed = buffer.withUnsafeMutableBufferPointer { pointer in
                let result = fcntl(fd, F_GETPATH, pointer.baseAddress!)
                let failure = errno
                return (result, failure)
            }
            return (observed.0, observed.1, String(cString: buffer))
        }

        private func openDescriptorPath(_ fd: Int32) throws -> String {
            let observed = descriptorPath(fd)
            try #require(observed.result == 0)
            return observed.path
        }

        // Compare the path captured while open, including this test's known rename. A reused
        // integer is not ownership; a live FD to either owned leaf must still fail this check.
        private func noLongerNamesLeaf(_ fd: Int32, expected: String, mayBeDisplaced: Bool = false) -> Bool {
            let flags = fcntl(fd, F_GETFD)
            let failure = errno
            if flags == -1 && failure == EBADF { return true }
            let observed = descriptorPath(fd)
            return (observed.result == -1 && observed.error == EBADF)
                || (observed.result == 0 && observed.path != expected
                    && (!mayBeDisplaced || observed.path != expected + ".displaced"))
        }

        @Test(arguments: ["mode", "inode", "symlink-component", "device", "dotdot", "non-file"])
        func invalidParentPinDeclinesBeforeCreation(_ kind: String) throws {
            let parent = try Parent()
            let other = try Parent()
            let fs = FileSystem()
            var url = parent.url
            var device = parent.device
            defer { _ = fchmod(parent.fd, 0o700) }
            switch kind {
            case "mode": try #require(fchmod(parent.fd, 0o755) == 0)
            case "inode": url = other.url
            case "symlink-component":
                let link = other.url.appending(path: "link")
                try FileManager.default.createSymbolicLink(
                    atPath: link.path, withDestinationPath: parent.url.deletingLastPathComponent().path)
                url = link.appending(path: parent.url.lastPathComponent, directoryHint: .isDirectory)
            case "device": device ^= 1
            case "dotdot":
                url = try #require(URL(string: parent.url.absoluteString + "/../" + parent.url.lastPathComponent + "/"))
                try #require(url.path.split(separator: "/").contains(".."))
            default: url = try #require(URL(string: "https://example.invalid/parent"))
            }
            let before = CapturedFileIdentity(name: ".", info: try parent.info("."))
            let otherBefore = CapturedFileIdentity(name: ".", info: try other.info("."))
            let names = try FileManager.default.contentsOfDirectory(atPath: other.url.path).sorted()
            #expect(throws: (any Error).self) {
                let created = try AudioProtectedTrackCopy.create(
                    parentFD: parent.fd, parentURL: url, device: device, leaf: 0, fileSystem: fs, record: { _ in })
                _ = created.descriptor
            }
            #expect(fs.creates == 0)
            #expect(before.matches(try parent.info(".")))
            #expect(otherBefore.matches(try other.info(".")))
            #expect(try FileManager.default.contentsOfDirectory(atPath: parent.url.path).isEmpty)
            #expect(try FileManager.default.contentsOfDirectory(atPath: other.url.path).sorted() == names)
        }

        @Test func parentReplacementDuringReadbackPreservesRecordedOriginal() throws {
            let parent = try Parent()
            let displacedOwner = try Parent()
            let displaced = displacedOwner.url.appending(path: "original")
            let fs = FileSystem()
            var recorded: CapturedFileIdentity?
            fs.readback = { _ in
                try FileManager.default.moveItem(at: parent.url, to: displaced)
                try FileManager.default.createDirectory(
                    at: parent.url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                return .completeUntilFirstUserAuthentication
            }
            do {
                let created = try parent.writer(fs) { recorded = $0 }
                _ = created.descriptor
                Issue.record("accepted replaced parent")
            } catch {
                #expect(fs.creates == 1 && fs.reads == 1)
                let identity = try #require(recorded)
                #expect(identity.matches(try parent.info()))
                #expect(try parent.info().st_size == 0)
                #expect(try FileManager.default.contentsOfDirectory(atPath: displaced.path) == ["0"])
                #expect(try FileManager.default.contentsOfDirectory(atPath: parent.url.path).isEmpty)
            }
            // Parent and displacedOwner clean only these uniquely owned test fixture trees.
        }

        @Test func createThenThrowPreservesUnknownLeafAndOriginalError() throws {
            let parent = try Parent()
            let fs = FileSystem()
            let create = fs.create
            fs.create = { url in
                try create(url)
                throw ControlError.denied
            }
            var recorded = false
            do {
                let created = try parent.writer(fs) { _ in recorded = true }
                _ = created.descriptor
                Issue.record("accepted throwing creation")
            } catch {
                #expect(error as? ControlError == .denied)
                #expect(!recorded && fs.reads == 0 && fs.creates == 1)
                #expect(try parent.info().st_size == 0)
            }
        }

        @Test(arguments: ["file", "directory", "live-link", "dangling-link", "fifo"])
        func existingNodesNeverInvokeCreatorOrChange(_ kind: String) throws {
            let parent = try Parent()
            let fs = FileSystem()
            switch kind {
            case "file": try Data("untouched".utf8).write(to: parent.leaf)
            case "directory":
                try FileManager.default.createDirectory(at: parent.leaf, withIntermediateDirectories: false)
            case "live-link":
                try Data([42]).write(to: parent.url.appending(path: "target"))
                try FileManager.default.createSymbolicLink(atPath: parent.leaf.path, withDestinationPath: "target")
            case "dangling-link":
                try FileManager.default.createSymbolicLink(atPath: parent.leaf.path, withDestinationPath: "absent")
            default: try #require(mkfifo(parent.leaf.path, 0o600) == 0)
            }
            let before = try parent.info()
            #expect(throws: (any Error).self) { try parent.createAndDrop(fs) }
            #expect(fs.creates == 0)
            #expect(CapturedFileIdentity(name: "0", info: before).matches(try parent.info()))
            if kind == "file" { #expect(try Data(contentsOf: parent.leaf) == Data("untouched".utf8)) }
        }

        @Test func nonemptyCreationIsRecordedAndPreserved() throws {
            let parent = try Parent()
            let fs = FileSystem()
            fs.create = { try Data([1]).write(to: $0, options: .withoutOverwriting) }
            var recorded: CapturedFileIdentity?
            do {
                let writer = try parent.writer(fs) { recorded = $0 }
                _ = writer.descriptor
                Issue.record("accepted nonempty creation")
            } catch {
                #expect(recorded?.size == 1)
                #expect(try parent.info().st_size == 1)
                #expect(fs.reads == 0)
            }
        }

        @Test func missingLeafAndAuxiliaryNameDecline() throws {
            let missing = try Parent()
            let noCreate = FileSystem()
            noCreate.create = { _ in }
            #expect(throws: (any Error).self) { try missing.createAndDrop(noCreate) }
            #expect(try FileManager.default.contentsOfDirectory(atPath: missing.url.path).isEmpty)
            let parent = try Parent()
            let fs = FileSystem()
            let create = fs.create
            fs.create = { url in
                try create(url)
                try Data().write(to: url.deletingLastPathComponent().appending(path: "aux"))
            }
            #expect(throws: (any Error).self) { try parent.createAndDrop(fs) }
            #expect(try parent.info().st_size == 0)
            #expect(fs.reads == 0)
        }

        @Test(arguments: ["nil", "wrong", "throw"])
        func rejectedReadbackNeverAdmitsPayload(_ kind: String) throws {
            let parent = try Parent()
            let fs = FileSystem()
            fs.readback = { _ in
                if kind == "throw" { throw ControlError.denied }
                return kind == "nil" ? nil : .complete
            }
            #expect(throws: (any Error).self) { try parent.createAndDrop(fs) }
            #expect(fs.reads == 1)
            #expect(try parent.info().st_size == 0)
        }

        @Test func readbackReplacementIsCaughtByIdentityBracket() throws {
            let parent = try Parent()
            let fs = FileSystem()
            fs.readback = { url in
                try FileManager.default.moveItem(at: url, to: url.appendingPathExtension("displaced"))
                try Data().write(to: url, options: .withoutOverwriting)
                return .completeUntilFirstUserAuthentication
            }
            #expect(throws: (any Error).self) { try parent.createAndDrop(fs) }
            #expect(try parent.info().st_size == 0)
            #expect(try parent.info("0.displaced").st_size == 0)
        }

        @Test func throwingRecorderLeavesCreatedLeaf() throws {
            let parent = try Parent()
            let fs = FileSystem()
            var called = false
            do {
                let writer = try parent.writer(fs) { _ in
                    called = true
                    throw ControlError.denied
                }
                _ = writer.descriptor
                Issue.record("accepted failed recording")
            } catch {
                #expect(called)
                #expect(fs.reads == 0)
                #expect(try parent.info().st_size == 0)
            }
        }

        @Test(arguments: ["hard-link", "fifo"])
        func createdUnsafeNodesDeclineWithoutBlocking(_ kind: String) throws {
            let parent = try Parent()
            let fs = FileSystem()
            if kind == "hard-link" { try fs.create(parent.leaf) }
            fs.create = { url in
                if kind == "fifo" {
                    try #require(mkfifo(url.path, 0o600) == 0)
                } else {
                    try #require(link(parent.leaf.path, url.path) == 0)
                }
            }
            // The hard-link fixture has a valid {0,1} prefix, isolating the nlink refusal.
            // Type preflight now refuses the FIFO before opening; O_NONBLOCK remains required.
            #expect(throws: (any Error).self) { try parent.createAndDrop(fs, leaf: kind == "fifo" ? 0 : 1) }
            let info = try parent.info()
            #expect(kind == "fifo" ? info.st_mode & S_IFMT == S_IFIFO : info.st_nlink == 2)
        }

        @Test func sealedIdentityGrowsWithoutChangingInodeOrModeAndClosesWriter() throws {
            let parent = try Parent()
            let fs = FileSystem()
            var creation: CapturedFileIdentity?
            let writer = try parent.writer(fs) { creation = $0 }
            let fd = writer.descriptor
            let expectedPath = try openDescriptorPath(fd)
            try #require(fcntl(fd, F_GETFD) & FD_CLOEXEC != 0)
            try #require(Data([1, 2, 3]).withUnsafeBytes { pwrite(fd, $0.baseAddress!, $0.count, 0) } == 3)
            let sealed = try writer.finish(length: 3)
            #expect(creation?.size == 0)
            #expect(sealed.size == 3)
            #expect(sealed.inode == creation?.inode)
            #expect(sealed.mode == creation?.mode)
            #expect(sealed.matches(try parent.info()))
            #expect(fs.reads == 2)
            #expect(noLongerNamesLeaf(fd, expected: expectedPath))
        }

        @Test func writerDeinitAndFinishErrorCloseWithoutUnlinking() throws {
            let parent = try Parent()
            let fs = FileSystem()
            func droppedDescriptor() throws -> (fd: Int32, path: String) {
                let writer = try parent.writer(fs)
                return (writer.descriptor, try openDescriptorPath(writer.descriptor))
            }
            let dropped = try droppedDescriptor()
            #expect(noLongerNamesLeaf(dropped.fd, expected: dropped.path))
            #expect(try parent.info().st_size == 0)
            let other = try Parent()
            let writer = try other.writer(fs)
            let fd = writer.descriptor
            let expectedPath = try openDescriptorPath(fd)
            do {
                _ = try writer.finish(length: 1)
                Issue.record("accepted incorrect sealed length")
            } catch {
                #expect(noLongerNamesLeaf(fd, expected: expectedPath))
                #expect(try other.info().st_size == 0)
            }
        }

        @Test(arguments: ["nil", "wrong", "throw", "replacement", "mode", "links"])
        func finishRechecksClassAndSealedIdentity(_ kind: String) throws {
            let parent = try Parent()
            let fs = FileSystem()
            let writer = try parent.writer(fs)
            let fd = writer.descriptor
            let expectedPath = try openDescriptorPath(fd)
            if kind == "mode" { try #require(fchmod(fd, 0o640) == 0) }
            if kind == "links" {
                try #require(link(parent.leaf.path, parent.url.appending(path: "1").path) == 0)
            }
            fs.readback = { url in
                switch kind {
                case "nil": return nil
                case "wrong": return .complete
                case "throw": throw ControlError.denied
                case "replacement":
                    try FileManager.default.moveItem(at: url, to: url.appendingPathExtension("displaced"))
                    try Data().write(to: url, options: .withoutOverwriting)
                    return .completeUntilFirstUserAuthentication
                default: return .completeUntilFirstUserAuthentication
                }
            }
            do {
                _ = try writer.finish(length: 0)
                Issue.record("accepted invalid sealed identity or class")
            } catch {
                #expect(noLongerNamesLeaf(fd, expected: expectedPath, mayBeDisplaced: kind == "replacement"))
                #expect(try parent.info().st_size == 0)
            }
        }

        @Test(arguments: [-1, 128, 1]) func leafBoundsAndMissingPrefixDecline(_ leaf: Int) throws {
            let parent = try Parent()
            let fs = FileSystem()
            #expect(throws: (any Error).self) { try parent.createAndDrop(fs, leaf: leaf) }
            #expect(fs.creates == (leaf == 1 ? 1 : 0))
        }
    }
#endif
