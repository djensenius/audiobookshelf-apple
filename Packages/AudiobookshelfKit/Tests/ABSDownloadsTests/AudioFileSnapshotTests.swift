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

    @Test func rejectsAmbiguousDirectoryURLsBeforeCloning() throws {
        try withDirectory { directory in
            let source = directory.appending(path: "source")
            try Data("bytes".utf8).write(to: source)
            let handle = try FileHandle(forReadingFrom: source)
            defer { try? handle.close() }
            let base = try #require(URLComponents(url: directory, resolvingAgainstBaseURL: true))
            var variants: [URLComponents] = []
            for value in ["q=1", ""] {
                var components = base
                components.query = value
                variants.append(components)
            }
            for value in ["section", ""] {
                var components = base
                components.fragment = value
                variants.append(components)
            }
            var remote = base
            remote.host = "example.invalid"
            variants.append(remote)
            var user = base
            user.host = "localhost"
            user.user = "user"
            variants.append(user)
            var port = base
            port.host = "localhost"
            port.port = 1234
            variants.append(port)

            var cloneCalls = 0
            for components in variants {
                let url = try #require(components.url)
                #expect(throws: AudioFileSnapshot.SystemError(operation: "directory URL", code: EINVAL)) {
                    try AudioFileSnapshot(
                        sourceFD: handle.fileDescriptor, directory: url,
                        clone: { _, _, _ in
                            cloneCalls += 1
                            return -1
                        })
                }
            }
            #expect(cloneCalls == 0)
            #expect(
                try FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false)) == ["source"]
            )
        }
    }

    @Test func rejectsAmbiguousPathComponentsBeforeCloning() throws {
        try withDirectory { directory in
            let source = directory.appending(path: "source")
            try Data("bytes".utf8).write(to: source)
            let handle = try FileHandle(forReadingFrom: source)
            defer { try? handle.close() }
            let link = directory.appending(path: "link")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: directory)
            let path = link.path(percentEncoded: false)
            let urls = [
                URL(fileURLWithPath: path + "/.", isDirectory: true),
                URL(fileURLWithPath: path + "/./.", isDirectory: true),
                URL(fileURLWithPath: path + "/../link", isDirectory: true),
                try #require(URL(string: link.absoluteString + "/%2E")),
                try #require(URL(string: directory.absoluteString + "%00suffix")),
            ]
            var cloneCalls = 0
            for url in urls {
                #expect(throws: AudioFileSnapshot.SystemError(operation: "directory URL", code: EINVAL)) {
                    try AudioFileSnapshot(
                        sourceFD: handle.fileDescriptor, directory: url,
                        clone: { _, _, _ in
                            cloneCalls += 1
                            errno = EIO
                            return -1
                        })
                }
            }
            #expect(cloneCalls == 0)
        }
    }

    @Test func rejectsDotComponentsHiddenByCombiningMarksBeforeCloning() throws {
        try withDirectory { directory in
            let source = directory.appending(path: "source")
            try Data("bytes".utf8).write(to: source)
            let handle = try FileHandle(forReadingFrom: source)
            defer { try? handle.close() }
            // A combining mark after `/` joins it into one Character, but `open` still sees the
            // separator, so each of these would otherwise open a real directory via `.` or `..`.
            let path = directory.path(percentEncoded: false)
            try FileManager.default.createDirectory(
                atPath: path + "/trusted/\u{301}target", withIntermediateDirectories: true)
            try FileManager.default.createDirectory(atPath: path + "/\u{301}target", withIntermediateDirectories: true)
            let urls = [
                URL(fileURLWithPath: path + "/trusted/../\u{301}target", isDirectory: true),
                URL(fileURLWithPath: path + "/trusted/./\u{301}target", isDirectory: true),
                URL(fileURLWithPath: path + "/trusted/\u{301}target/../\u{301}target", isDirectory: true),
                URL(fileURLWithPath: path + "/trusted/\u{301}target/..", isDirectory: true),
                try #require(URL(string: directory.absoluteString + "trusted/%2E%2E/%CC%81target")),
            ]
            var cloneCalls = 0
            for url in urls {
                #expect(throws: AudioFileSnapshot.SystemError(operation: "directory URL", code: EINVAL)) {
                    try AudioFileSnapshot(
                        sourceFD: handle.fileDescriptor, directory: url,
                        clone: { _, _, _ in
                            cloneCalls += 1
                            errno = EIO
                            return -1
                        })
                }
            }
            #expect(cloneCalls == 0)
        }
    }

    @Test func acceptsDotsFollowedByCombiningMarksAsOrdinaryNames() throws {
        try withDirectory { directory in
            let source = directory.appending(path: "source")
            try Data("bytes".utf8).write(to: source)
            let handle = try FileHandle(forReadingFrom: source)
            defer { try? handle.close() }
            for name in [".\u{301}", "..\u{301}", "\u{301}"] {
                let destination = directory.appending(path: name, directoryHint: .isDirectory)
                try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
                let snapshot = try AudioFileSnapshot(sourceFD: handle.fileDescriptor, directory: destination)
                defer { try? snapshot.release() }
                #expect(try Data(contentsOf: snapshot.url) == Data("bytes".utf8))
                try snapshot.release()
            }
        }
    }

    @Test func rejectsEncodedDirectorySeparatorsBeforeCloning() throws {
        try withDirectory { directory in
            let source = directory.appending(path: "source")
            try Data("bytes".utf8).write(to: source)
            let handle = try FileHandle(forReadingFrom: source)
            defer { try? handle.close() }
            let parent = directory.appending(path: "parent", directoryHint: .isDirectory)
            let child = parent.appending(path: "child", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
            let base =
                parent.absoluteString.hasSuffix("/") ? String(parent.absoluteString.dropLast()) : parent.absoluteString
            var cloneCalls = 0
            for separator in ["%2F", "%2f"] {
                let url = try #require(URL(string: "\(base)\(separator)child/"))
                #expect(throws: AudioFileSnapshot.SystemError(operation: "directory URL", code: EINVAL)) {
                    try AudioFileSnapshot(
                        sourceFD: handle.fileDescriptor, directory: url,
                        clone: { _, _, _ in
                            cloneCalls += 1
                            errno = EIO
                            return -1
                        })
                }
            }
            #expect(cloneCalls == 0)
        }
    }

    @Test func acceptsLocalhostAndEncodedPath() throws {
        try withDirectory { directory in
            let destination = directory.appending(path: "space # and ? %2F caf\u{E9}")
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
            let source = directory.appending(path: "source")
            try Data("bytes".utf8).write(to: source)
            let handle = try FileHandle(forReadingFrom: source)
            defer { try? handle.close() }
            var components = try #require(URLComponents(url: destination, resolvingAgainstBaseURL: true))
            components.host = "localhost"
            let snapshot = try AudioFileSnapshot(sourceFD: handle.fileDescriptor, directory: #require(components.url))
            defer { try? snapshot.release() }
            #expect(try Data(contentsOf: snapshot.url) == Data("bytes".utf8))
            try snapshot.release()
        }
    }

    @Test func injectedCloneErrorsAreReportedWithoutFallback() throws {
        try withDirectory { directory in
            let source = directory.appending(path: "source")
            try Data("bytes".utf8).write(to: source)
            let handle = try FileHandle(forReadingFrom: source)
            defer { try? handle.close() }
            for code in [ENOTSUP, EXDEV, ENOSPC] {
                var cloneCalls = 0
                #expect(throws: AudioFileSnapshot.SystemError(operation: "fclonefileat", code: code)) {
                    try AudioFileSnapshot(sourceFD: handle.fileDescriptor, directory: directory) { sourceFD, fd, name in
                        cloneCalls += 1
                        #expect(sourceFD == handle.fileDescriptor)
                        #expect(fd >= 0)
                        #expect(name.hasPrefix("audio-snapshot-"))
                        errno = code
                        return -1
                    }
                }
                #expect(cloneCalls == 1)
                #expect(
                    try FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false)) == [
                        "source"
                    ])
                #expect(fcntl(handle.fileDescriptor, F_GETFD) != -1)
            }
        }
    }

    @Test func releaseReportsFailureAndCanBeRetried() throws {
        try withDirectory { directory in
            let source = directory.appending(path: "source")
            try Data("bytes".utf8).write(to: source)
            let handle = try FileHandle(forReadingFrom: source)
            defer { try? handle.close() }
            var fail = true
            let snapshot = try AudioFileSnapshot(
                sourceFD: handle.fileDescriptor, directory: directory,
                remove: { fd, name in
                    if fail { throw AudioFileSnapshot.SystemError(operation: "unlinkat", code: EACCES) }
                    guard unlinkat(fd, name, 0) == 0 else {
                        throw AudioFileSnapshot.SystemError(operation: "unlinkat", code: errno)
                    }
                })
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
