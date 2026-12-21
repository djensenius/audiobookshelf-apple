import ABSCore
import ABSData
import Darwin
import Foundation

extension DownloadManager {
    /// Internal producer seam only; no player/mapping admission is enabled by this operation.
    /// Lock order: manager item hold -> shared store executor -> bounded filesystem operations.
    func captureLocalAudio<T: Sendable>(
        key: MediaKey, serverAddress: String, serverUserID: String, namespace: AudioSnapshotNamespace,
        perform: @escaping @Sendable (LocalLibraryItemDTO) throws -> T
    ) async throws -> T {
        try await holdingItem(key) {
            try Task.checkCancellation()
            try namespace.verifySourceRoot(locations.downloadsRoot)
            // Optional test suspension OUTSIDE the store turn; production has no callback/hop.
            if let beforeCapture = namespace.hooks.beforeCapture { try await beforeCapture() }
            try Task.checkCancellation()
            return try await localItems.captureLocalAudio(
                key: key, serverAddress: serverAddress, serverUserID: serverUserID, perform: perform)
        }
    }
}

/// Frozen original source-array order. Normalization belongs to the later playback binding;
/// neither sorting by track number nor dropping contained tracks may change sourceIndex here.
package struct AudioSnapshotEntry: Sendable {
    package let sourceIndex: Int
    package let track: LocalMediaSnapshot.AudioTrack
    package let file: LocalFileDTO
    package let url: URL
    package let byteLength: Int64
}

struct AudioSnapshotCapture: Sendable {
    let item: LocalLibraryItemDTO
    let entries: [AudioSnapshotEntry]
    let logicalBytes: Int64

    static func capture(
        item: LocalLibraryItemDTO, key: MediaKey, namespace: AudioSnapshotNamespace,
        directory: AudioSnapshotNamespace.Directory, capacity: Int64
    ) throws -> Self {
        defer { namespace.finishCreating(directory) }
        return try captureUnderExternalCreator(
            item: item, key: key, namespace: namespace, directory: directory, capacity: capacity)
    }

    /// The outer storage capture owns creation through final admission and Speech hold issuance.
    /// All payload FDs below close before this returns, before that outer creator can finish.
    static func captureUnderExternalCreator(
        item: LocalLibraryItemDTO, key: MediaKey, namespace: AudioSnapshotNamespace,
        directory: AudioSnapshotNamespace.Directory, capacity: Int64
    ) throws -> Self {
        let audio = item.files.filter { $0.kind == .audio && exact($0.episodeId, key.episodeId) }
        let tracks: [LocalMediaSnapshot.AudioTrack]
        let chapters: [LocalMediaSnapshot.Chapter]
        if let episodeID = key.episodeId {
            let episodes = item.media.episodes.filter { $0.id.utf8.elementsEqual(episodeID.utf8) }
            guard item.mediaType == .podcast, episodes.count == 1, let track = episodes[0].track,
                audio.count == 1
            else { throw AudioSnapshotError.invalidMetadata }
            tracks = [track]
            chapters = episodes[0].chapters
        } else {
            guard item.mediaType == .book else { throw AudioSnapshotError.invalidMetadata }
            tracks = item.media.audioTracks
            chapters = item.media.chapters
        }
        guard tracks.count <= AudioSnapshotStorage.maximumTracks else { throw AudioSnapshotError.limitExceeded }
        guard item.media.snapshotVersion == LocalMediaSnapshot.currentVersion,
            !tracks.isEmpty, audio.count == tracks.count,
            Set(tracks.map(\.index)).count == tracks.count,
            tracks.allSatisfy({
                $0.index >= 0 && $0.startOffset.isFinite && $0.startOffset >= 0
                    && $0.duration.isFinite && $0.duration > 0 && ($0.startOffset + $0.duration).isFinite
            }),
            chapters.allSatisfy({ $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end >= $0.start })
        else { throw AudioSnapshotError.invalidMetadata }
        let itemFolder =
            "\(key.serverConnectionID.uuidString)/\(try DownloadLayout.escapedIdentifier(key.libraryItemId))"
        let selectedFolder =
            try key.episodeId.map { itemFolder + "/episodes/" + (try DownloadLayout.escapedIdentifier($0)) }
            ?? itemFolder
        guard item.relativeDirectory.utf8.elementsEqual(itemFolder.utf8) else { throw AudioSnapshotError.unsafeSource }
        let prefix = Array((selectedFolder + "/").utf8)
        var files: [LocalFileDTO] = []
        var paths: Set<String> = []
        for track in tracks {
            let matches = key.episodeId == nil ? audio.filter { $0.trackIndex == track.index } : audio
            guard matches.count == 1, let file = matches.first, file.trackIndex == track.index,
                let ino = track.ino, !ino.isEmpty, file.serverIno?.utf8.elementsEqual(ino.utf8) == true,
                file.relativePath.utf8.starts(with: prefix),
                !file.relativePath.utf8.dropFirst(prefix.count).isEmpty,
                !file.relativePath.utf8.dropFirst(prefix.count).contains(UInt8(ascii: "/")),
                item.files.filter({
                    DownloadLayout.collisionKey($0.relativePath) == DownloadLayout.collisionKey(file.relativePath)
                }).count == 1,
                item.coverRelativePath.map({
                    DownloadLayout.collisionKey($0) != DownloadLayout.collisionKey(file.relativePath)
                }) ?? true,
                paths.insert(DownloadLayout.collisionKey(file.relativePath)).inserted
            else { throw AudioSnapshotError.invalidMetadata }
            files.append(file)
        }
        var descriptors: [Int32] = []
        defer { for fd in descriptors { close(fd) } }
        var identities: Set<String> = []
        var lengths: [Int64] = []
        var total: Int64 = 0
        // Open ALL sources before cloning ANY. Every FD remains owned through the final clone.
        for file in files {
            try Task.checkCancellation()
            let fd = try namespace.openSource(file.relativePath)
            descriptors.append(fd)
            let info = try AudioSnapshotNamespace.checkFile(fd)
            guard info.st_dev == namespace.device, info.st_size > 0,
                identities.insert("\(info.st_dev):\(info.st_ino)").inserted
            else { throw AudioSnapshotError.unsafeSource }
            let (sum, overflow) = total.addingReportingOverflow(info.st_size)
            guard !overflow, sum <= AudioSnapshotStorage.maximumLogicalBytes else {
                throw AudioSnapshotError.limitExceeded
            }
            total = sum
            lengths.append(info.st_size)
        }
        guard capacity >= total + DownloadManager.storageHeadroom else { throw AudioSnapshotError.capacityUnavailable }
        try namespace.verifyDestination(directory)
        var entries: [AudioSnapshotEntry] = []
        var capturedFiles: [CapturedFileIdentity] = []
        for index in tracks.indices {
            try Task.checkCancellation()
            let name = String(index)
            try namespace.hooks.beforeClone(index)
            try namespace.verifyDestination(directory)
            guard fclonefileat(descriptors[index], directory.fd, name, 0) == 0 else {
                throw AudioSnapshotError.system("fclonefileat", errno)
            }
            // Identity is the very first operation after clone creation. If stat/record fails,
            // cleanup preserves the unknown name and its bounded slot instead of guessing.
            var created = stat()
            guard fstatat(directory.fd, name, &created, AT_SYMLINK_NOFOLLOW) == 0 else {
                throw AudioSnapshotError.system("stat created clone", errno)
            }
            let identity = CapturedFileIdentity(name: name, info: created)
            try namespace.recordClone(identity, in: directory)
            let clone = openat(directory.fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard clone >= 0 else { throw AudioSnapshotError.system("open clone", errno) }
            defer { close(clone) }
            let info = try AudioSnapshotNamespace.checkFile(clone)
            let original = try AudioSnapshotNamespace.checkFile(descriptors[index])
            guard identity.matches(info), info.st_dev == namespace.device, info.st_size == lengths[index],
                info.st_ino != original.st_ino, info.st_mode == original.st_mode
            else { throw AudioSnapshotError.unsafeSource }
            try namespace.hooks.verifyClone(index)
            capturedFiles.append(identity)
            entries.append(
                AudioSnapshotEntry(
                    sourceIndex: index, track: tracks[index], file: files[index],
                    url: directory.url.appending(path: name), byteLength: lengths[index]))
        }
        try namespace.commitCapture(directory, files: capturedFiles)
        try Task.checkCancellation()
        return Self(item: item, entries: entries, logicalBytes: total)
    }

    private static func exact(_ lhs: String?, _ rhs: String?) -> Bool {
        lhs.map { Data($0.utf8) } == rhs.map { Data($0.utf8) }
    }
}
