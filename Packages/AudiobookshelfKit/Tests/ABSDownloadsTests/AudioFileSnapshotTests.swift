import Darwin
import Foundation
import Testing

@testable import ABSDownloads

@Suite struct AudioFileSnapshotTests {
    private func withDirectory(_ body: (URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "snapshot-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try body(directory)
    }

    @Test func snapshotsTheOpenFileNotItsReplacedPath() throws {
        try withDirectory { directory in
            let source = directory.appending(path: "source")
            let old = directory.appending(path: "old")
            let original = Data("synthetic original bytes".utf8)
            try original.write(to: source)
            let handle = try FileHandle(forUpdating: source)
            defer { try? handle.close() }
            try FileManager.default.moveItem(at: source, to: old)
            try Data("replacement".utf8).write(to: source)

            let snapshot = try AudioFileSnapshot(sourceFD: handle.fileDescriptor, directory: directory)
            defer { try? snapshot.release() }
            try FileManager.default.removeItem(at: old)
            try FileManager.default.removeItem(at: source)
            try handle.seek(toOffset: 0)
            try handle.write(contentsOf: Data("changed".utf8))
            #expect(try Data(contentsOf: snapshot.url) == original)
            try snapshot.release()
            #expect(!FileManager.default.fileExists(atPath: snapshot.url.path(percentEncoded: false)))
            #expect(fcntl(handle.fileDescriptor, F_GETFD) != -1)
        }
    }

    @Test func snapshotsHaveIndependentLifetimes() throws {
        try withDirectory { directory in
            let source = directory.appending(path: "source")
            try Data("first".utf8).write(to: source)
            let handle = try FileHandle(forUpdating: source)
            defer { try? handle.close() }
            let first = try AudioFileSnapshot(sourceFD: handle.fileDescriptor, directory: directory)
            defer { try? first.release() }
            try handle.seek(toOffset: 0)
            try handle.write(contentsOf: Data("other".utf8))
            let second = try AudioFileSnapshot(sourceFD: handle.fileDescriptor, directory: directory)
            defer { try? second.release() }
            #expect(first.url != second.url)
            #expect(try Data(contentsOf: first.url) == Data("first".utf8))
            #expect(try Data(contentsOf: second.url) == Data("other".utf8))
            try first.release()
            try first.release()
            #expect(try Data(contentsOf: second.url) == Data("other".utf8))
            try second.release()
        }
    }

    @Test func rejectsInvalidSourcesAndDirectories() throws {
        try withDirectory { directory in
            #expect(throws: AudioFileSnapshot.SystemError(operation: "fstat", code: EBADF)) {
                try AudioFileSnapshot(sourceFD: -1, directory: directory)
            }
            let fd = open(directory.path(percentEncoded: false), O_RDONLY)
            #expect(fd >= 0)
            defer { close(fd) }
            #expect(throws: AudioFileSnapshot.SystemError(operation: "regular file", code: EINVAL)) {
                try AudioFileSnapshot(sourceFD: fd, directory: directory)
            }
            let source = directory.appending(path: "source")
            try Data("bytes".utf8).write(to: source)
            let handle = try FileHandle(forReadingFrom: source)
            defer { try? handle.close() }
            let link = directory.appending(path: "link")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: directory)
            for url in [link, URL(fileURLWithPath: link.path(percentEncoded: false) + "/", isDirectory: true)] {
                do {
                    _ = try AudioFileSnapshot(sourceFD: handle.fileDescriptor, directory: url)
                    Issue.record("A symlink directory was accepted")
                } catch let error as AudioFileSnapshot.SystemError {
                    #expect(error.operation == "open directory")
                }
            }
            #expect(throws: AudioFileSnapshot.SystemError(operation: "open directory", code: ENOENT)) {
                try AudioFileSnapshot(sourceFD: handle.fileDescriptor, directory: directory.appending(path: "missing"))
            }
            let entries = try FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))
            #expect(entries.count == 2)
        }
    }

    @Test func releaseReportsFailureAndCanBeRetried() throws {
        try withDirectory { directory in
            let source = directory.appending(path: "source")
            try Data("bytes".utf8).write(to: source)
            let handle = try FileHandle(forReadingFrom: source)
            defer { try? handle.close() }
            var fail = true
            let snapshot = try AudioFileSnapshot(sourceFD: handle.fileDescriptor, directory: directory) { fd, name in
                if fail { throw AudioFileSnapshot.SystemError(operation: "unlinkat", code: EACCES) }
                guard unlinkat(fd, name, 0) == 0 else {
                    throw AudioFileSnapshot.SystemError(operation: "unlinkat", code: errno)
                }
            }
            defer { try? FileManager.default.removeItem(at: snapshot.url) }
            #expect(throws: AudioFileSnapshot.SystemError(operation: "unlinkat", code: EACCES)) {
                try snapshot.release()
            }
            #expect(try Data(contentsOf: snapshot.url) == Data("bytes".utf8))
            fail = false
            try snapshot.release()
            #expect(!FileManager.default.fileExists(atPath: snapshot.url.path(percentEncoded: false)))
        }
    }
}
