import ABSCore
import Darwin
import Foundation

/// Publishes covers without exposing a cross-volume move's partially copied destination.
/// Synchronous: URLSession owns the source only until its completion callback returns.
struct DownloadedCoverPublisher: Sendable {
    /// Injectable filesystem operations let tests force a partial cross-volume copy or a
    /// failed commit. Production always stages first and commits with same-volume rename.
    var stage: @Sendable (URL, URL) throws -> Void = {
        try FileManager.default.moveItem(at: $0, to: $1)
    }
    var commit: @Sendable (URL, URL) throws -> Void = { source, destination in
        guard rename(source.path(percentEncoded: false), destination.path(percentEncoded: false)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    func publish(at source: URL, to destination: URL) throws {
        let manager = FileManager.default
        let parent = destination.deletingLastPathComponent()
        try manager.createDirectory(at: parent, withIntermediateDirectories: true)
        // A private, uniquely owned directory on the destination volume. Even if moveItem
        // must copy then remove, its incomplete bytes are never at the published path.
        let directory = parent.appending(path: ".cover-publication-\(UUID().uuidString)", directoryHint: .isDirectory)
        try manager.createDirectory(
            at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer {
            do {
                try manager.removeItem(at: directory)
            } catch {
                Log.downloads.error(
                    "Couldn't clean up cover staging: \(Log.redact(String(describing: error)), privacy: .public)")
            }
        }
        Self.protect(directory)
        let staged = directory.appending(path: "cover")
        try stage(source, staged)
        Self.protect(staged)
        // rename(2) replaces the directory entry, never the existing inode's contents.
        // It also fails without removing the old destination. No unlink-before-rename.
        try commit(staged, destination)
    }

    /// Match the download mover's best-effort data-protection policy, but apply it before
    /// publication (and to staging, where a cross-volume copy may temporarily live).
    private static func protect(_ url: URL) {
        do {
            try FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: url.path(percentEncoded: false))
        } catch {
            Log.downloads.error(
                "Couldn't set file protection on a download: \(Log.redact(String(describing: error)), privacy: .public)"
            )
        }
    }
}
