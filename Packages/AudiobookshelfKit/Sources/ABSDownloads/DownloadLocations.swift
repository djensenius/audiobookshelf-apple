import ABSCore
import Foundation

/// Where downloads and sealed resume data live: the app's private container, never the App
/// Group (ADR 0003). Stored paths are relative to ``downloadsRoot``, so they survive the
/// container moving (ADR 0002).
public struct DownloadLocations: Sendable {
    /// `Application Support/Downloads/`; part destinations are relative to it.
    public let downloadsRoot: URL
    /// `Application Support/ResumeData/`, for ``ResumeDataVault``.
    public let resumeDataRoot: URL
    /// `Application Support/Transfers/`: one empty marker per part, written when its current
    /// transfer starts (see ``markTransferStart(partID:)``).
    let transfersRoot: URL
    /// `Application Support/Transfers/Incoming/`: each checked file a transfer finished, staged
    /// by the session delegate until its completion's write publishes it to its destination
    /// (``DownloadStore`` `completePart(partID:attemptID:finalBytes:now:publishing:)`; #835).
    /// A file is named `<part id>.<attempt id>` (see ``stagedFile(partID:attemptID:)``), with a
    /// suffix when that name is taken, or `<part id>.legacy-<uuid>` for a task an earlier build
    /// made. One that isn't published (a stale or legacy transfer's, or a part deleted or
    /// replaced meanwhile) stays here: nothing deletes it, and its part downloads again.
    /// Offering such files back to the listener is #846.
    let incomingRoot: URL
    /// `Application Support/SurvivorsToStop/`: one empty marker per quiesced connection whose
    /// surviving transfers no session listing has cancelled yet (see
    /// ``markSurvivorsToStop(connectionID:)``).
    let survivorsToStopRoot: URL

    /// - Parameter root: the directory that holds `Downloads/` and `ResumeData/`; tests pass a
    ///   temporary directory.
    public init(root: URL = .applicationSupportDirectory) {
        downloadsRoot = root.appending(path: "Downloads", directoryHint: .isDirectory)
        resumeDataRoot = root.appending(path: "ResumeData", directoryHint: .isDirectory)
        transfersRoot = root.appending(path: "Transfers", directoryHint: .isDirectory)
        incomingRoot = transfersRoot.appending(path: "Incoming", directoryHint: .isDirectory)
        survivorsToStopRoot = root.appending(path: "SurvivorsToStop", directoryHint: .isDirectory)
    }

    /// Creates ``downloadsRoot``, ``resumeDataRoot`` and ``transfersRoot`` (which holds the staged
    /// files of ``incomingRoot``) if needed and excludes them from backups: downloads can be
    /// fetched again, resume data is sealed to this device's key, and a staged file, which may
    /// stay until #846 offers it back, is a download too. Safe to call again; existing contents
    /// are kept.
    ///
    /// The directories also get `completeUntilFirstUserAuthentication` protection, which new
    /// files inherit, so downloads play while the device is locked. Failing to set it (for
    /// example on a volume without data protection, as on many Macs) is logged, not fatal.
    ///
    /// - Throws: if a directory can't be created or excluded from backups.
    public func prepare() throws {
        let manager = FileManager.default
        for directory in [downloadsRoot, resumeDataRoot, transfersRoot] {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var directory = directory
            try directory.setResourceValues(values)
            do {
                try manager.setAttributes(
                    [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                    ofItemAtPath: directory.path(percentEncoded: false))
            } catch {
                Log.downloads.error(
                    "Couldn't set file protection on a download directory: \(Log.redact(String(describing: error)), privacy: .public)"
                )
            }
        }
    }

    public enum PathError: Error, Equatable {
        /// The stored path is empty, absolute, or leaves the downloads root.
        case invalidRelativePath(String)
    }

    /// The file URL for a path relative to ``downloadsRoot``.
    ///
    /// - Throws: ``PathError/invalidRelativePath(_:)`` for an empty or absolute path or one
    ///   with `.` or `..` components, so a stored path can't point outside the root.
    public func fileURL(forRelativePath path: String) throws -> URL {
        // Split on scalars, not Characters: a `/` followed by a combining mark is one Character,
        // which would hide the boundary (`../\u{301}x` would pass as one component), but the file
        // system still sees the `/`. A component such as `..\u{301}` is an ordinary name.
        let components = path.unicodeScalars.split(separator: "/", omittingEmptySubsequences: false)
        guard !path.unicodeScalars.isEmpty, path.unicodeScalars.first != "/",
            components.allSatisfy({
                !$0.isEmpty && !$0.elementsEqual(".".unicodeScalars) && !$0.elementsEqual("..".unicodeScalars)
            })
        else { throw PathError.invalidRelativePath(path) }
        return downloadsRoot.appending(path: path, directoryHint: .notDirectory)
    }

    /// Moves a finished download to `destination`, replacing any file there. Synchronous: the
    /// system deletes `location` once the delegate callback returns.
    ///
    /// The file gets `completeUntilFirstUserAuthentication` protection so it plays while the
    /// device is locked; failing to set it (for example on a volume without data protection)
    /// is logged, not fatal.
    static func moveFile(at location: URL, to destination: URL) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if manager.fileExists(atPath: destination.path(percentEncoded: false)) {
            _ = try manager.replaceItemAt(destination, withItemAt: location)
        } else {
            try manager.moveItem(at: location, to: destination)
        }
        do {
            try manager.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: destination.path(percentEncoded: false))
        } catch {
            Log.downloads.error(
                "Couldn't set file protection on a download: \(Log.redact(String(describing: error)), privacy: .public)"
            )
        }
    }

    /// Where a file finished by transfer `attemptID` of `partID` is staged
    /// (``incomingRoot``) when the name was free.
    func stagedFile(partID: UUID, attemptID: UUID) -> URL {
        incomingRoot.appending(path: "\(partID.uuidString).\(attemptID.uuidString)", directoryHint: .notDirectory)
    }

    /// Moves a finished download into `directory` as `name`, or as `name` with a unique suffix
    /// when that is taken: a staged file is never replaced. Synchronous, as
    /// ``moveFile(at:to:)``; the file goes under a temporary name first, so a process that ends
    /// meanwhile leaves no partial file under a staged name. Returns where it went.
    static func stage(_ location: URL, in directory: URL, name: String) throws -> URL {
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let partial = directory.appending(path: ".partial-\(UUID().uuidString)", directoryHint: .notDirectory)
        try moveFile(at: location, to: partial)
        let staged = directory.appending(path: name, directoryHint: .notDirectory)
        do {
            try manager.moveItem(at: partial, to: staged)
            return staged
        } catch  where manager.fileExists(atPath: staged.path(percentEncoded: false)) {
            let unique = directory.appending(path: "\(name)-\(UUID().uuidString)", directoryHint: .notDirectory)
            try manager.moveItem(at: partial, to: unique)
            return unique
        }
    }

    /// The size of the file at `url`, or `nil` if it can't be read.
    static func fileSize(at url: URL) -> Int64? {
        (try? URL(filePath: url.path(percentEncoded: false)).resourceValues(forKeys: [.fileSizeKey]).fileSize)
            .map(Int64.init)
    }

    // MARK: - Transfer generations

    /// Records that a new transfer of `partID` starts now. A file at the part's destination
    /// modified after this marker was moved there by that transfer; an older one wasn't.
    func markTransferStart(partID: UUID) throws {
        try FileManager.default.createDirectory(at: transfersRoot, withIntermediateDirectories: true)
        try Data().write(
            to: transferMarker(partID: partID), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    /// Ends `partID`'s transfer generation, so no file at its destination counts as moved by it.
    ///
    /// - Returns: `false` when the marker may still be there: only a missing marker counts as
    ///   removed, since a failure that also hides the marker's metadata doesn't prove it's gone.
    @discardableResult
    func clearTransferMarker(partID: UUID) -> Bool {
        do {
            try FileManager.default.removeItem(at: transferMarker(partID: partID))
            return true
        } catch  where Self.isMissingFile(error) {
            return true
        } catch {
            return false
        }
    }

    /// When `partID`'s current transfer started, or `nil` without a marker.
    func transferStart(partID: UUID) -> Date? {
        // A fresh URL, so no cached values are read.
        try? URL(filePath: transferMarker(partID: partID).path(percentEncoded: false))
            .resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    private func transferMarker(partID: UUID) -> URL {
        transfersRoot.appending(path: partID.uuidString, directoryHint: .notDirectory)
    }

    // MARK: - Survivors to stop

    /// Records that `connectionID` was quiesced, so a later launch cancels its transfers that
    /// survived a relaunch instead of adopting them (ADR 0003). A file, not a store row: the
    /// marker matters most when the download store can't be read.
    func markSurvivorsToStop(connectionID: UUID) throws {
        try FileManager.default.createDirectory(at: survivorsToStopRoot, withIntermediateDirectories: true)
        try Data().write(
            to: survivorsToStopMarker(connectionID: connectionID),
            options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    /// Forgets `connectionID`'s marker once its survivors are cancelled and its resume data is
    /// deleted. A missing marker counts as removed.
    ///
    /// - Throws: if the marker is there but can't be removed.
    func clearSurvivorsToStop(connectionID: UUID) throws {
        do {
            try FileManager.default.removeItem(at: survivorsToStopMarker(connectionID: connectionID))
        } catch  where Self.isMissingFile(error) {}
    }

    /// The connections with a marker; empty when there are none.
    ///
    /// - Throws: if the directory exists but can't be read, so no marker is taken for absent.
    func connectionsWithSurvivorsToStop() throws -> Set<UUID> {
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: survivorsToStopRoot.path(percentEncoded: false))
        } catch  where Self.isMissingFile(error) {
            return []
        }
        return Set(names.compactMap(UUID.init(uuidString:)))
    }

    private static func isMissingFile(_ error: any Error) -> Bool {
        let error = error as NSError
        return
            (error.domain == NSCocoaErrorDomain
            && (error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError))
            || (error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT))
    }

    private func survivorsToStopMarker(connectionID: UUID) -> URL {
        survivorsToStopRoot.appending(path: connectionID.uuidString, directoryHint: .notDirectory)
    }

    /// Whether `error`, or an error it wraps, is `NSFileWriteOutOfSpaceError` or `ENOSPC`.
    static func isOutOfSpace(_ error: any Error) -> Bool {
        var next: NSError? = error as NSError
        for _ in 0..<8 {
            guard let error = next else { return false }
            if (error.domain == NSCocoaErrorDomain && error.code == NSFileWriteOutOfSpaceError)
                || (error.domain == NSPOSIXErrorDomain && error.code == Int(ENOSPC))
            {
                return true
            }
            next = error.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }
}
