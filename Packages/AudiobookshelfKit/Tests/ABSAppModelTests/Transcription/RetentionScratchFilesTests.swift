import Darwin
import Foundation
import Testing

@testable import ABSAppModel

private typealias Scratch = RetentionScratchFiles
private struct ScratchTestError: Error {}

@Suite(.timeLimit(.minutes(1))) struct RetentionScratchFilesTests {
    private func withDirectory(_ body: (URL, Int32) throws -> Void) throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("scratch-lifecycle-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer {
            do {
                try FileManager.default.removeItem(at: url)
            } catch {
                Issue.record("Fixture cleanup failed: \(error)")
            }
        }
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw ScratchTestError() }
        defer {
            if close(fd) != 0 { Issue.record("Fixture directory close failed") }
        }
        try body(url, fd)
    }

    private func failure(_ body: () throws -> Void) throws -> Scratch.Failure {
        do {
            try body()
        } catch let error as Scratch.Failure {
            return error
        }
        throw ScratchTestError()
    }

    @Test func protectedEmptyBeforeUnlinkAndClosedAfterBody() throws {
        try withDirectory { url, directory in
            var closed = false
            var protected = false
            let hooks = Scratch.Hooks { point, name in
                if point == .beforeUnlink {
                    let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
                    guard fd >= 0 else { throw ScratchTestError() }
                    defer { close(fd) }
                    var info = stat()
                    let protection =
                        try url.appendingPathComponent(name).resourceValues(forKeys: [.fileProtectionKey])
                        .fileProtection
                    protected =
                        fstat(fd, &info) == 0 && info.st_size == 0 && info.st_nlink == 1
                        && info.st_uid == geteuid() && info.st_mode & 0o7777 == 0o600
                        && fcntl(fd, F_GETPROTECTIONCLASS) == JournalFiles.protectionClassC
                        && protection == .completeUntilFirstUserAuthentication
                }
                if point == .afterClose { closed = true }
            }
            let result = try Scratch.withFile(directory: directory, directoryURL: url, hooks: hooks) {
                fd throws -> UInt8 in
                var info = stat()
                #expect(fstat(fd, &info) == 0)
                #expect(info.st_nlink == 0)
                #expect(info.st_size == 0)
                #expect(try FileManager.default.contentsOfDirectory(atPath: url.path).isEmpty)
                var byte: UInt8 = 42
                #expect(write(fd, &byte, 1) == 1)
                #expect(lseek(fd, 0, SEEK_SET) == 0)
                byte = 0
                #expect(read(fd, &byte, 1) == 1)
                return byte
            }
            #expect(protected)
            #expect(result == 42)
            #expect(closed)
        }
    }

    @Test(arguments: [
        Scratch.Point.beforeCreate, .afterCreate, .beforeProtection, .afterProtection, .beforeUnlink,
    ])
    fileprivate func injectedFailuresCloseAndRemoveOnlyOwnedFile(point: Scratch.Point) throws {
        try withDirectory { url, directory in
            var closed = false
            var bodyCalled = false
            let hooks = Scratch.Hooks { current, _ in
                if current == .afterClose { closed = true }
                if current == point { throw ScratchTestError() }
            }
            let error = try failure {
                try Scratch.withFile(directory: directory, directoryURL: url, hooks: hooks) { _ in
                    bodyCalled = true
                }
            }
            let phase: Scratch.Phase
            switch point {
            case .beforeCreate: phase = .create
            case .afterCreate, .afterProtection: phase = .verification
            case .beforeProtection: phase = .protection
            case .beforeUnlink: phase = .unlink
            default: throw ScratchTestError()
            }
            #expect(error.phase == phase)
            #expect(error.cleanup.isEmpty)
            #expect(error.unresolvedName == nil)
            #expect(!bodyCalled)
            #expect(try FileManager.default.contentsOfDirectory(atPath: url.path).isEmpty)
            #expect(closed == (point != .beforeCreate))
        }
    }

    @Test func cleanupAndCloseFailuresAreBothObservable() throws {
        try withDirectory { url, directory in
            var closed = false
            let hooks = Scratch.Hooks { point, _ in
                if point == .afterClose { closed = true }
                if point == .afterCreate || point == .beforeCleanup || point == .beforeClose {
                    throw ScratchTestError()
                }
            }
            let error = try failure {
                try Scratch.withFile(directory: directory, directoryURL: url, hooks: hooks) { _ in }
            }
            #expect(error.phase == .verification)
            #expect(error.cleanup == [.unlink, .close])
            let name = try #require(error.unresolvedName)
            #expect(try FileManager.default.contentsOfDirectory(atPath: url.path) == [name])
            #expect(try url.appendingPathComponent(name).resourceValues(forKeys: [.fileSizeKey]).fileSize == 0)
            #expect(closed)
        }
    }

    private func exerciseProtectionFailure(_ operation: Scratch.Operation, occurrence: Int) throws {
        try withDirectory { url, directory in
            var calls = 0
            var closeResults: [Int32] = []
            var bodyCalled = false
            let hooks = Scratch.Hooks(
                fail: { current in
                    guard current == operation else { return false }
                    calls += 1
                    return calls == occurrence
                },
                didClose: { closeResults.append($0) })
            let error = try failure {
                try Scratch.withFile(directory: directory, directoryURL: url, hooks: hooks) { _ in
                    bodyCalled = true
                }
            }
            let phase: Scratch.Phase = operation == .getProtection && occurrence >= 3 ? .unlink : .protection
            #expect(error.phase == phase)
            #expect(error.cleanup.isEmpty)
            #expect(error.unresolvedName == nil)
            #expect(calls == occurrence)
            #expect(!bodyCalled)
            #expect(closeResults == [0])
            #expect(try FileManager.default.contentsOfDirectory(atPath: url.path).isEmpty)
        }
    }

    @Test(arguments: [1, 2, 3, 4])
    func injectedProtectionGetErrorResultsFailClosed(occurrence: Int) throws {
        try exerciseProtectionFailure(.getProtection, occurrence: occurrence)
    }

    @Test func injectedProtectionSetErrorResultFailsClosed() throws {
        try exerciseProtectionFailure(.setProtection, occurrence: 1)
    }

    @Test func injectedUnlinkErrorResultRunsOwnedCleanup() throws {
        try withDirectory { url, directory in
            var operations: [Scratch.Operation] = []
            var closeResults: [Int32] = []
            var bodyCalled = false
            let hooks = Scratch.Hooks(
                fail: { operation in
                    operations.append(operation)
                    return operation == .unlink
                },
                didClose: { closeResults.append($0) })
            let error = try failure {
                try Scratch.withFile(directory: directory, directoryURL: url, hooks: hooks) { _ in
                    bodyCalled = true
                }
            }
            #expect(error.phase == .unlink)
            #expect(error.cleanup.isEmpty)
            #expect(error.unresolvedName == nil)
            #expect(operations.filter { $0 == .unlink || $0 == .cleanupUnlink } == [.unlink, .cleanupUnlink])
            #expect(!bodyCalled)
            #expect(closeResults == [0])
            #expect(try FileManager.default.contentsOfDirectory(atPath: url.path).isEmpty)
        }
    }

    @Test(arguments: [false, true])
    func injectedCleanupUnlinkErrorReportsProtectedEmptyResidual(failClose: Bool) throws {
        try withDirectory { url, directory in
            var operations: [Scratch.Operation] = []
            var closeResults: [Int32] = []
            var bodyCalled = false
            let hooks = Scratch.Hooks(
                fail: { operation in
                    operations.append(operation)
                    return operation == .unlink || operation == .cleanupUnlink || (operation == .close && failClose)
                },
                didClose: { closeResults.append($0) })
            let error = try failure {
                try Scratch.withFile(directory: directory, directoryURL: url, hooks: hooks) { _ in
                    bodyCalled = true
                }
            }
            #expect(error.phase == .unlink)
            #expect(error.cleanup == (failClose ? [.unlink, .close] : [.unlink]))
            let name = try #require(error.unresolvedName)
            #expect(operations.filter { $0 == .unlink || $0 == .cleanupUnlink } == [.unlink, .cleanupUnlink])
            #expect(!bodyCalled)
            #expect(closeResults == [0])
            #expect(try FileManager.default.contentsOfDirectory(atPath: url.path) == [name])
            var info = stat()
            #expect(fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0)
            #expect(info.st_size == 0)
            #expect(info.st_nlink == 1)
            #expect(info.st_uid == geteuid())
            #expect(info.st_mode & 0o7777 == 0o600)
            #expect(
                try url.appendingPathComponent(name).resourceValues(forKeys: [.fileProtectionKey]).fileProtection
                    == .completeUntilFirstUserAuthentication)
        }
    }

    @Test(arguments: [false, true])
    func injectedCloseErrorIsReportedWithoutRetrying(throwFromBody: Bool) throws {
        try withDirectory { url, directory in
            var closeAttempts = 0
            var closeResults: [Int32] = []
            var bodyCalled = false
            let hooks = Scratch.Hooks(
                fail: { operation in
                    if operation == .close {
                        closeAttempts += 1
                        return true
                    }
                    return false
                },
                didClose: { closeResults.append($0) })
            let error = try failure {
                try Scratch.withFile(directory: directory, directoryURL: url, hooks: hooks) { _ in
                    bodyCalled = true
                    if throwFromBody { throw ScratchTestError() }
                }
            }
            #expect(bodyCalled)
            #expect(error.phase == (throwFromBody ? .body : nil))
            #expect(error.cleanup == [.close])
            #expect(error.unresolvedName == nil)
            #expect(closeAttempts == 1)
            #expect(closeResults == [0])
            #expect(try FileManager.default.contentsOfDirectory(atPath: url.path).isEmpty)
        }
    }

    @Test func createCollisionDoesNotRemoveExistingEntry() throws {
        try withDirectory { url, directory in
            let bytes = Data([13, 17])
            var name = ""
            let hooks = Scratch.Hooks { point, proposed in
                if point == .beforeCreate {
                    name = proposed
                    try bytes.write(to: url.appendingPathComponent(proposed))
                }
            }
            let error = try failure {
                try Scratch.withFile(directory: directory, directoryURL: url, hooks: hooks) { _ in
                    Issue.record("Unexpected body")
                    return ()
                }
            }
            #expect(error.phase == .create)
            #expect(error.cleanup.isEmpty)
            #expect(error.unresolvedName == nil)
            #expect(try Data(contentsOf: url.appendingPathComponent(name)) == bytes)
        }
    }

    @Test func hardLinkedFileIsNotRemovedWhenIdentityIsUncertain() throws {
        try withDirectory { url, directory in
            var name = ""
            let hooks = Scratch.Hooks { point, proposed in
                if point == .afterCreate {
                    name = proposed
                    guard linkat(directory, proposed, directory, "alias", 0) == 0 else { throw ScratchTestError() }
                }
            }
            let error = try failure {
                try Scratch.withFile(directory: directory, directoryURL: url, hooks: hooks) { _ in
                    Issue.record("Unexpected body")
                    return ()
                }
            }
            #expect(error.phase == .verification)
            #expect(error.cleanup == [.identity])
            #expect(error.unresolvedName == name)
            #expect(FileManager.default.fileExists(atPath: url.appendingPathComponent(name).path))
            #expect(FileManager.default.fileExists(atPath: url.appendingPathComponent("alias").path))
        }
    }

    @Test func bodyFailureAndCloseFailureAreObservable() throws {
        try withDirectory { url, directory in
            let hooks = Scratch.Hooks { point, _ in
                if point == .beforeClose { throw ScratchTestError() }
            }
            let error = try failure {
                try Scratch.withFile(directory: directory, directoryURL: url, hooks: hooks) { _ in
                    throw ScratchTestError()
                }
            }
            #expect(error.phase == .body)
            #expect(error.cause is ScratchTestError)
            #expect(error.cleanup == [.close])
            #expect(try FileManager.default.contentsOfDirectory(atPath: url.path).isEmpty)
        }
    }

    @Test func closeFailurePreventsSuccessfulReturn() throws {
        try withDirectory { url, directory in
            var bodyCalled = false
            var closeAttempted = false
            let hooks = Scratch.Hooks { point, _ in
                if point == .beforeClose { throw ScratchTestError() }
                if point == .afterClose { closeAttempted = true }
            }
            let error = try failure {
                try Scratch.withFile(directory: directory, directoryURL: url, hooks: hooks) { _ in
                    bodyCalled = true
                }
            }
            #expect(bodyCalled)
            #expect(closeAttempted)
            #expect(error.phase == nil)
            #expect(error.cleanup == [.close])
            #expect(error.unresolvedName == nil)
            #expect(try FileManager.default.contentsOfDirectory(atPath: url.path).isEmpty)
        }
    }

    @Test func changedPermissionsFailBeforeBody() throws {
        try withDirectory { url, directory in
            let hooks = Scratch.Hooks { point, name in
                if point == .afterCreate, fchmodat(directory, name, 0o400, 0) != 0 { throw ScratchTestError() }
            }
            let error = try failure {
                try Scratch.withFile(directory: directory, directoryURL: url, hooks: hooks) { _ in
                    Issue.record("Unexpected body")
                    return ()
                }
            }
            #expect(error.phase == .verification)
            #expect(error.cleanup.isEmpty)
            #expect(try FileManager.default.contentsOfDirectory(atPath: url.path).isEmpty)
        }
    }

    @Test(
        arguments: [
            Scratch.Point.afterCreate, .beforeProtection, .afterProtection, .beforeUnlink, .beforeCleanup,
        ], [false, true])
    fileprivate func detectedReplacementIsNeverRemoved(point: Scratch.Point, symlink: Bool) throws {
        try withDirectory { url, directory in
            let sentinel = url.appendingPathComponent("sentinel")
            let bytes = Data([7, 9, 11])
            try bytes.write(to: sentinel)
            var replacementName = ""
            let hooks = Scratch.Hooks { current, name in
                if current == .afterCreate && point == .beforeCleanup { throw ScratchTestError() }
                guard current == point else { return }
                replacementName = name
                guard renameat(directory, name, directory, "original") == 0 else { throw ScratchTestError() }
                if symlink {
                    guard symlinkat("sentinel", directory, name) == 0 else { throw ScratchTestError() }
                } else {
                    guard renameat(directory, "sentinel", directory, name) == 0 else { throw ScratchTestError() }
                }
            }
            let error = try failure {
                try Scratch.withFile(directory: directory, directoryURL: url, hooks: hooks) { _ in
                    Issue.record("Unexpected body")
                    return ()
                }
            }
            #expect(error.cleanup == [.identity])
            #expect(!replacementName.isEmpty)
            #expect(error.unresolvedName == replacementName)
            #expect(try Data(contentsOf: url.appendingPathComponent(replacementName)) == bytes)
            #expect(FileManager.default.fileExists(atPath: url.appendingPathComponent("original").path))
        }
    }

    @Test func mismatchedOrSymlinkedDirectoryFailsBeforeCreation() throws {
        try withDirectory { url, directory in
            try withDirectory { other, _ in
                let wrong = try failure {
                    try Scratch.withFile(directory: directory, directoryURL: other) { _ in }
                }
                #expect(wrong.phase == .directory)
                #expect(wrong.cleanup.isEmpty)
                let link = other.appendingPathComponent("link")
                try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
                let symlink = try failure {
                    try Scratch.withFile(directory: directory, directoryURL: link) { _ in }
                }
                #expect(symlink.phase == .directory)
                #expect(symlink.cleanup.isEmpty)
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: url.path).isEmpty)
        }
    }
}
