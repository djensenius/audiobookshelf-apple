import Darwin
import Foundation
import Testing

#if os(macOS)
    @Suite struct OwnerHelperInterpreterTests {
        enum ValidMagicFixture: CaseIterable, Sendable {
            case thin64, fat32
            var bytes: [UInt8] { self == .thin64 ? [0xCF, 0xFA, 0xED, 0xFE] : [0xCA, 0xFE, 0xBA, 0xBE] }
        }

        enum InvalidDeveloperInput: CaseIterable, Sendable {
            case empty, relative, dotRelative, embeddedNul, missing
            var expectedError: OwnerHelperInterpreterError {
                switch self {
                case .empty: .emptyDeveloperDirectory
                case .relative, .dotRelative: .relativeDeveloperDirectory
                case .embeddedNul, .missing: .invalidDeveloperDirectory
                }
            }
        }

        enum InvalidFrameworkFixture: CaseIterable, Sendable {
            case missingFramework, missingInterpreter, nonExecutable, directoryAtBinary
            case nonMachOScript, truncatedHeader, escapesFrameworkSiblingPrefix, wrongSuffixInsideFramework
            var expectedError: OwnerHelperInterpreterError {
                switch self {
                case .missingFramework: .missingFramework
                case .missingInterpreter: .missingInterpreter
                case .nonExecutable, .directoryAtBinary: .notRegularExecutable
                case .nonMachOScript, .truncatedHeader: .notMachO
                case .escapesFrameworkSiblingPrefix: .escapesFramework
                case .wrongSuffixInsideFramework: .invalidPathShape
                }
            }
            var opensHeaderFD: Bool { self == .nonExecutable || self == .nonMachOScript || self == .truncatedHeader }
        }

        private func withOwnedDirectory(_ body: (URL) throws -> Void) throws {
            let original = FileManager.default.temporaryDirectory.appending(path: "owner-helper-" + UUID().uuidString)
            try FileManager.default.createDirectory(
                at: original, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            var owned = stat()
            defer {
                var current = stat()
                if lstat(original.path(percentEncoded: false), &current) == 0,
                    current.st_dev == owned.st_dev, current.st_ino == owned.st_ino
                {
                    do { try FileManager.default.removeItem(at: original) } catch {
                        Issue.record(error, "Generated cleanup failed")
                    }
                }
            }
            let raw = original.path(percentEncoded: false)
            try #require(lstat(raw, &owned) == 0 && (owned.st_mode & S_IFMT) == S_IFDIR && owned.st_uid == geteuid())
            let resolved = try #require(realpath(raw, nil))
            defer { free(resolved) }
            let canonical = URL(filePath: String(cString: resolved))
            var pinned = stat()
            try #require(lstat(canonical.path(percentEncoded: false), &pinned) == 0)
            try #require(pinned.st_dev == owned.st_dev && pinned.st_ino == owned.st_ino)
            try #require(
                try FileManager.default.contentsOfDirectory(atPath: canonical.path(percentEncoded: false)).isEmpty)
            try body(canonical)
        }
        private func observeClose(_ body: ((Int32) -> Int32) throws -> Void) rethrows -> ([Int32], [Int32]) {
            var flags: [Int32] = []
            var results: [Int32] = []
            try body { fd in
                flags.append(fcntl(fd, F_GETFD))
                let result = Darwin.close(fd)
                results.append(result)
                return result
            }
            return (flags, results)
        }
        /// Writes synthetic metadata/header bytes only; fixtures are never executed.
        private func writeHeaderFixture(at url: URL, bytes: [UInt8], mode: mode_t) throws {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(bytes).write(to: url)
            try #require(chmod(url.path(percentEncoded: false), mode) == 0)
        }
        private func createVersionedFramework(
            developer: URL, version: String, bytes: [UInt8]?, mode: mode_t = 0o700
        ) throws -> URL {
            let versions = developer.appending(
                path: "Library/Frameworks/Python3.framework/Versions", directoryHint: .isDirectory)
            let binary = versions.appending(path: "\(version)/Resources/Python.app/Contents/MacOS/Python")
            try FileManager.default.createDirectory(
                at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let bytes { try writeHeaderFixture(at: binary, bytes: bytes, mode: mode) }
            try FileManager.default.createSymbolicLink(
                atPath: versions.appending(path: "Current").path(percentEncoded: false), withDestinationPath: version)
            return binary
        }

        @Test func selectedConfiguredDeveloperDirectoryResolvesFrameworkPythonMetadataOnly() throws {
            var resolved: URL?
            let (flags, results) = try observeClose {
                resolved = try OwnerHelperInterpreter.selected(closeHeaderFD: $0)
            }
            let url = try #require(resolved)
            let path = url.path(percentEncoded: false)
            #expect(OwnerHelperInterpreter.launchLabel == "selected-framework-python-I-S-c")
            #expect(path != "/usr/bin/python3")
            #expect(Array(url.pathComponents.suffix(4)) == ["Python.app", "Contents", "MacOS", "Python"])
            let raw =
                ProcessInfo.processInfo.environment["DEVELOPER_DIR"] ?? OwnerHelperInterpreter.defaultDeveloperDirectory
            let canonicalDeveloper = try OwnerHelperInterpreter.canonicalPath(
                raw, missingError: .invalidDeveloperDirectory)
            let canonicalFramework = try OwnerHelperInterpreter.canonicalPath(
                canonicalDeveloper + "/Library/Frameworks/Python3.framework", missingError: .missingFramework)
            let frameworkURL = URL(filePath: canonicalFramework, directoryHint: .isDirectory)
            let frameworkParts = frameworkURL.pathComponents.filter { $0 != "/" }
            let resolvedParts = url.pathComponents.filter { $0 != "/" }
            #expect(resolvedParts.count > frameworkParts.count)
            #expect(Array(resolvedParts.prefix(frameworkParts.count)) == frameworkParts)
            var info = stat()
            try #require(lstat(path, &info) == 0)
            #expect((info.st_mode & S_IFMT) == S_IFREG && (info.st_mode & mode_t(S_IXUSR | S_IXGRP | S_IXOTH)) != 0)
            #expect(flags.count == 1 && (flags[0] & FD_CLOEXEC) != 0 && results == [0])
        }
        @Test(arguments: ValidMagicFixture.allCases)
        func legitimateDeveloperAndCurrentAliasesResolveMetadataOnly(magic: ValidMagicFixture) throws {
            try withOwnedDirectory { root in
                let realDev = root.appending(path: "RealXcode/Contents/Developer", directoryHint: .isDirectory)
                let expected = try createVersionedFramework(developer: realDev, version: "3.99", bytes: magic.bytes)
                let aliasRoot = root.appending(path: "XcodeAlias")
                try FileManager.default.createSymbolicLink(
                    atPath: aliasRoot.path(percentEncoded: false), withDestinationPath: "RealXcode")
                let aliased = aliasRoot.appending(path: "Contents/Developer", directoryHint: .isDirectory)
                var resolved: URL?
                let (flags, results) = try observeClose {
                    resolved = try OwnerHelperInterpreter.resolve(
                        developerDirectory: aliased.path(percentEncoded: false), closeHeaderFD: $0)
                }
                let actualPath = try #require(resolved).path(percentEncoded: false)
                let expectedPath = expected.path(percentEncoded: false)
                #expect(actualPath == expectedPath)
                var actualInfo = stat()
                var expectedInfo = stat()
                try #require(lstat(actualPath, &actualInfo) == 0 && lstat(expectedPath, &expectedInfo) == 0)
                #expect(actualInfo.st_dev == expectedInfo.st_dev && actualInfo.st_ino == expectedInfo.st_ino)
                #expect(flags.count == 1 && (flags[0] & FD_CLOEXEC) != 0 && results == [0])
            }
        }
        @Test(arguments: InvalidDeveloperInput.allCases)
        func invalidDeveloperDirectoriesFailClosedWithoutFallback(input: InvalidDeveloperInput) throws {
            try withOwnedDirectory { root in
                let candidate =
                    switch input {
                    case .empty: ""
                    case .relative: "Applications/Xcode.app/Contents/Developer"
                    case .dotRelative: "./Developer"
                    case .embeddedNul: "/Applications/Xcode.app\0/Contents/Developer"
                    case .missing: root.appending(path: "missing-developer").path(percentEncoded: false)
                    }
                let (flags, results) = observeClose { closeFD in
                    #expect(throws: input.expectedError) {
                        _ = try OwnerHelperInterpreter.resolve(developerDirectory: candidate, closeHeaderFD: closeFD)
                    }
                }
                #expect(flags.isEmpty && results.isEmpty)
            }
        }
        @Test(arguments: InvalidFrameworkFixture.allCases)
        func invalidFrameworkFixturesFailClosedAndCloseHeaderFD(kind: InvalidFrameworkFixture) throws {
            try withOwnedDirectory { root in
                let dev = root.appending(path: "Developer", directoryHint: .isDirectory)
                try FileManager.default.createDirectory(at: dev, withIntermediateDirectories: true)
                let thin = ValidMagicFixture.thin64.bytes
                switch kind {
                case .missingFramework: break
                case .missingInterpreter: _ = try createVersionedFramework(developer: dev, version: "3.99", bytes: nil)
                case .nonExecutable:
                    _ = try createVersionedFramework(developer: dev, version: "3.99", bytes: thin, mode: 0o600)
                case .directoryAtBinary:
                    let binary = try createVersionedFramework(developer: dev, version: "3.99", bytes: nil)
                    try FileManager.default.createDirectory(at: binary, withIntermediateDirectories: false)
                case .nonMachOScript:
                    _ = try createVersionedFramework(developer: dev, version: "3.99", bytes: Array("#!/bin/sh\n".utf8))
                case .truncatedHeader:
                    _ = try createVersionedFramework(developer: dev, version: "3.99", bytes: [0xCF, 0xFA, 0xED])
                case .escapesFrameworkSiblingPrefix:
                    let frameworks = dev.appending(path: "Library/Frameworks", directoryHint: .isDirectory)
                    let sibling = frameworks.appending(
                        path: "Python3.framework-evil/Versions/3.99/Resources/Python.app/Contents/MacOS/Python")
                    try writeHeaderFixture(at: sibling, bytes: thin, mode: 0o700)
                    let versions = frameworks.appending(path: "Python3.framework/Versions", directoryHint: .isDirectory)
                    try FileManager.default.createDirectory(at: versions, withIntermediateDirectories: true)
                    try FileManager.default.createSymbolicLink(
                        atPath: versions.appending(path: "Current").path(percentEncoded: false),
                        withDestinationPath: "../../Python3.framework-evil/Versions/3.99")
                case .wrongSuffixInsideFramework:
                    let binary = try createVersionedFramework(developer: dev, version: "3.99", bytes: nil)
                    let target = dev.appending(path: "Library/Frameworks/Python3.framework/Versions/3.99/bin/python3")
                    try writeHeaderFixture(at: target, bytes: thin, mode: 0o700)
                    try FileManager.default.createSymbolicLink(
                        atPath: binary.path(percentEncoded: false), withDestinationPath: "../../../../bin/python3")
                }
                let (flags, results) = observeClose { closeFD in
                    #expect(throws: kind.expectedError) {
                        _ = try OwnerHelperInterpreter.resolve(
                            developerDirectory: dev.path(percentEncoded: false), closeHeaderFD: closeFD)
                    }
                }
                let expectedCount = kind.opensHeaderFD ? 1 : 0
                #expect(flags.count == expectedCount && results == Array(repeating: Int32(0), count: expectedCount))
                if let first = flags.first { #expect((first & FD_CLOEXEC) != 0) }
            }
        }
    }
#endif
