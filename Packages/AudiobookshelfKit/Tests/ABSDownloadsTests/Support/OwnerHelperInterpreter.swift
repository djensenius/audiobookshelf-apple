import Darwin
import Foundation

#if os(macOS)
    enum OwnerHelperInterpreterError: Error, Equatable, Sendable {
        case emptyDeveloperDirectory, relativeDeveloperDirectory, invalidDeveloperDirectory
        case missingFramework, escapesFramework, invalidPathShape
        case missingInterpreter, notRegularExecutable, notMachO
        case unreadableMetadata(Int32), unreadableHeader(Int32)
    }

    /// Host-test-only resolver for the selected Xcode's framework Python executable.
    enum OwnerHelperInterpreter {
        static let defaultDeveloperDirectory = "/Applications/Xcode.app/Contents/Developer"
        static let launchLabel = "selected-framework-python-I-S-c"

        private static let frameworkSubpath = "Library/Frameworks/Python3.framework"
        private static let candidateSubpath = "Versions/Current/Resources/Python.app/Contents/MacOS/Python"
        private static let expectedSuffix = ["Python.app", "Contents", "MacOS", "Python"]
        // Header magic recognition only (thin 64-bit or universal fat Mach-O), not signing or trust attestation.
        private static let validMachOMagics: Set<UInt32> = [
            0xCF_FA_ED_FE, 0xFE_ED_FA_CF, 0xCA_FE_BA_BE, 0xCA_FE_BA_BF,
        ]

        static func selected(closeHeaderFD: (Int32) -> Int32 = Darwin.close) throws -> URL {
            try resolve(
                developerDirectory: ProcessInfo.processInfo.environment["DEVELOPER_DIR"],
                closeHeaderFD: closeHeaderFD)
        }

        static func resolve(
            developerDirectory: String?, closeHeaderFD: (Int32) -> Int32 = Darwin.close
        ) throws -> URL {
            let rawPath = developerDirectory ?? defaultDeveloperDirectory
            guard !rawPath.isEmpty else { throw OwnerHelperInterpreterError.emptyDeveloperDirectory }
            guard rawPath.hasPrefix("/") else { throw OwnerHelperInterpreterError.relativeDeveloperDirectory }
            guard !rawPath.utf8.contains(0) else { throw OwnerHelperInterpreterError.invalidDeveloperDirectory }

            let developerPath = try canonicalPath(rawPath, missingError: .invalidDeveloperDirectory)
            try requireDirectory(atPath: developerPath, missingError: .invalidDeveloperDirectory)
            let developerURL = URL(filePath: developerPath, directoryHint: .isDirectory)

            let frameworkPath = try canonicalPath(
                joinPath(developerPath, frameworkSubpath), missingError: .missingFramework)
            let frameworkURL = URL(filePath: frameworkPath, directoryHint: .isDirectory)
            guard isStrictDescendant(frameworkURL, of: developerURL) else {
                throw OwnerHelperInterpreterError.escapesFramework
            }
            try requireDirectory(atPath: frameworkPath, missingError: .missingFramework)

            let candidatePath = try canonicalPath(
                joinPath(frameworkPath, candidateSubpath), missingError: .missingInterpreter)
            let candidateURL = URL(filePath: candidatePath, directoryHint: .notDirectory)
            guard isStrictDescendant(candidateURL, of: frameworkURL) else {
                throw OwnerHelperInterpreterError.escapesFramework
            }
            guard hasExpectedSuffix(candidateURL) else { throw OwnerHelperInterpreterError.invalidPathShape }

            var linkInfo = stat()
            guard lstat(candidatePath, &linkInfo) == 0 else {
                let error = errno
                if error == ENOENT || error == ENOTDIR { throw OwnerHelperInterpreterError.missingInterpreter }
                throw OwnerHelperInterpreterError.unreadableMetadata(error)
            }
            guard (linkInfo.st_mode & S_IFMT) == S_IFREG else { throw OwnerHelperInterpreterError.notRegularExecutable }

            let fd = open(candidatePath, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
            guard fd >= 0 else {
                let error = errno
                if error == ENOENT || error == ENOTDIR { throw OwnerHelperInterpreterError.missingInterpreter }
                if error == ELOOP { throw OwnerHelperInterpreterError.notRegularExecutable }
                throw OwnerHelperInterpreterError.unreadableHeader(error)
            }
            defer { _ = closeHeaderFD(fd) }

            var fileInfo = stat()
            guard fstat(fd, &fileInfo) == 0 else { throw OwnerHelperInterpreterError.unreadableHeader(errno) }
            guard (fileInfo.st_mode & S_IFMT) == S_IFREG,
                fileInfo.st_dev == linkInfo.st_dev, fileInfo.st_ino == linkInfo.st_ino,
                (fileInfo.st_mode & mode_t(S_IXUSR | S_IXGRP | S_IXOTH)) != 0,
                access(candidatePath, X_OK) == 0
            else { throw OwnerHelperInterpreterError.notRegularExecutable }

            try validateMachOHeader(fd: fd)
            return candidateURL
        }

        static func canonicalPath(_ path: String, missingError: OwnerHelperInterpreterError) throws -> String {
            guard let resolved = realpath(path, nil) else {
                let error = errno
                if error == ENOENT || error == ENOTDIR { throw missingError }
                throw OwnerHelperInterpreterError.unreadableMetadata(error)
            }
            defer { free(resolved) }
            let physical = String(cString: resolved)
            guard physical.hasPrefix("/") else { throw missingError }
            return physical
        }
        private static func joinPath(_ base: String, _ relative: String) -> String {
            base == "/" ? "/\(relative)" : "\(base)/\(relative)"
        }
        private static func requireDirectory(atPath path: String, missingError: OwnerHelperInterpreterError) throws {
            var info = stat()
            guard lstat(path, &info) == 0 else {
                let error = errno
                if error == ENOENT || error == ENOTDIR { throw missingError }
                throw OwnerHelperInterpreterError.unreadableMetadata(error)
            }
            guard (info.st_mode & S_IFMT) == S_IFDIR else { throw missingError }
        }
        private static func normalizedComponents(of url: URL) -> [String] {
            url.pathComponents.filter { $0 != "/" }
        }
        private static func isStrictDescendant(_ child: URL, of parent: URL) -> Bool {
            guard child.path(percentEncoded: false).hasPrefix("/"),
                parent.path(percentEncoded: false).hasPrefix("/")
            else { return false }
            let parentParts = normalizedComponents(of: parent)
            let childParts = normalizedComponents(of: child)
            guard !parentParts.contains("."), !parentParts.contains(".."),
                !childParts.contains("."), !childParts.contains(".."),
                childParts.count > parentParts.count
            else { return false }
            return Array(childParts.prefix(parentParts.count)) == parentParts
        }
        private static func hasExpectedSuffix(_ candidate: URL) -> Bool {
            let parts = normalizedComponents(of: candidate)
            return parts.count >= expectedSuffix.count && Array(parts.suffix(expectedSuffix.count)) == expectedSuffix
        }
        private static func validateMachOHeader(fd: Int32) throws {
            var header = [UInt8](repeating: 0, count: 4)
            var totalRead = 0
            for _ in 0..<8 where totalRead < 4 {
                let count = header.withUnsafeMutableBytes { buffer -> Int in
                    guard let base = buffer.baseAddress else { return 0 }
                    return read(fd, base.advanced(by: totalRead), 4 - totalRead)
                }
                if count > 0 {
                    totalRead += count
                } else if count == 0 {
                    break
                } else {
                    let readError = errno
                    if readError == EINTR { continue }
                    throw OwnerHelperInterpreterError.unreadableHeader(readError)
                }
            }
            guard totalRead == 4 else { throw OwnerHelperInterpreterError.notMachO }
            let magic = header.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            guard validMachOMagics.contains(magic) else { throw OwnerHelperInterpreterError.notMachO }
        }
    }
#endif
