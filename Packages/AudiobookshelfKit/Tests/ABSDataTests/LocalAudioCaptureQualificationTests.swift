import ABSCore
import Foundation
import SwiftData
import Synchronization
import Testing

@testable import ABSData

@Suite struct LocalAudioCaptureQualificationTests {
    @Test(arguments: [128, 129])
    func selectedBookTrackLimitRunsBeforePerform(tracks: Int) async throws {
        let fixture = try GeneratedAudioCaptureFixture(encodedBytes: 524_288, tracks: tracks, chapters: 1000)
        let store = try await fixture.seed(stack: DataStack(location: .inMemory), connectionID: UUID())
        let probe = Mutex(0)
        var rejected = false
        do {
            try await store.items.captureLocalAudio(
                key: store.key, serverAddress: GeneratedAudioCaptureFixture.address,
                serverUserID: GeneratedAudioCaptureFixture.userID
            ) { item in
                probe.withLock { $0 += 1 }
                #expect(item.media.audioTracks.count == tracks)
                #expect(item.files.count == tracks)
                #expect(item.libraryItemId == store.key.libraryItemId)
                #expect(item.serverConnectionID == store.key.serverConnectionID)
                #expect(item.serverAddress == GeneratedAudioCaptureFixture.address)
                #expect(item.serverUserId == GeneratedAudioCaptureFixture.userID)
                for (track, file) in zip(item.media.audioTracks, item.files) {
                    #expect(file.trackIndex == track.index)
                    #expect(file.serverIno == track.ino)
                    #expect(
                        file.relativePath
                            == "\(fixture.directory(connectionID: store.key.serverConnectionID))/track-\(track.index).mp3"
                    )
                }
            }
        } catch LocalItemStore.StoreError.audioCaptureTrackLimitExceeded {
            rejected = true
        }
        #expect(rejected == (tracks == 129))
        #expect(probe.withLock { $0 } == (tracks == 129 ? 0 : 1))
        // The ordinary facade still accepts the same generated download, including 129 tracks.
        let ordinary = try #require(
            try await store.items.item(
                serverConnectionID: store.key.serverConnectionID,
                libraryItemId: store.key.libraryItemId))
        #expect(ordinary.media.audioTracks.count == tracks)
    }

    @Test func oversizedMetadataRunsNoPerform() async throws {
        let fixture = try GeneratedAudioCaptureFixture(encodedBytes: 1_048_577, tracks: 2, chapters: 1000)
        let store = try await fixture.seed(stack: DataStack(location: .inMemory), connectionID: UUID())
        let probe = Mutex(0)
        await #expect(throws: LocalItemStore.StoreError.audioCaptureLimitExceeded) {
            try await store.items.captureLocalAudio(
                key: store.key, serverAddress: GeneratedAudioCaptureFixture.address,
                serverUserID: GeneratedAudioCaptureFixture.userID
            ) { _ in probe.withLock { $0 += 1 } }
        }
        #expect(probe.withLock { $0 } == 0)
        let ordinary = try #require(
            try await store.items.item(
                serverConnectionID: store.key.serverConnectionID,
                libraryItemId: store.key.libraryItemId))
        #expect(try JSONEncoder().encode(ordinary.media).count == fixture.encodedBytes)
    }

    @Test func episodeSelectionDoesNotCapWholePodcastAt128Episodes() async throws {
        let stack = try DataStack(location: .inMemory)
        let context = ModelContext(stack.container)
        let connectionID = UUID()
        context.insert(Fixtures.connection(id: connectionID))
        try context.save()
        let downloads = DownloadStore(modelContainer: stack.container)
        let items = LocalItemStore(sharingWith: downloads)
        let key = MediaKey(serverConnectionID: connectionID, libraryItemId: "generated-podcast", episodeId: "ep-0")
        let track = LocalMediaSnapshot.AudioTrack(
            index: 0, title: "Generated", duration: 1, startOffset: 0, mimeType: "audio/mpeg", ino: "ino-0")
        let media = LocalMediaSnapshot(
            metadata: .init(title: "Generated podcast"),
            episodes: (0..<129).map {
                .init(id: "ep-\($0)", title: "Generated", duration: 1, track: track)
            })
        let directory = "\(connectionID.uuidString)/\(key.libraryItemId)"
        let item = LocalLibraryItem(
            serverConnectionID: connectionID, serverAddress: GeneratedAudioCaptureFixture.address,
            serverUserId: GeneratedAudioCaptureFixture.userID, libraryItemId: key.libraryItemId,
            mediaType: .podcast, title: "Generated podcast", relativeDirectory: directory, media: media)
        context.insert(item)
        item.files = [
            LocalFile(
                kind: .audio, relativePath: "\(directory)/episodes/ep-0/ep-0.mp3", filename: "ep-0.mp3",
                mimeType: "audio/mpeg", size: 1, serverIno: "ino-0", trackIndex: 0, episodeId: "ep-0")
        ]
        try context.save()
        let probe = Mutex(0)
        try await items.captureLocalAudio(
            key: key, serverAddress: GeneratedAudioCaptureFixture.address,
            serverUserID: GeneratedAudioCaptureFixture.userID
        ) { captured in
            probe.withLock { $0 += 1 }
            #expect(captured.media.episodes.count == 129)
        }
        #expect(probe.withLock { $0 } == 1)
    }
}

/// Generated JSON length is an input label, NOT SwiftData's private attribute byte length.
struct GeneratedAudioCaptureFixture: Sendable {
    static let address = "https://abs.example.com"
    static let userID = "usr_1"
    static let libraryItemID = "generated-metadata-qualification"
    let encodedBytes: Int
    let media: LocalMediaSnapshot
    let tracks: Int

    init(encodedBytes: Int, tracks: Int, chapters: Int) throws {
        guard (1...67_108_864).contains(encodedBytes), (1...129).contains(tracks),
            (0...100_000).contains(chapters)
        else { throw FixtureError.outOfRange }
        var media = LocalMediaSnapshot(
            metadata: .init(title: "Generated metadata", description: ""),
            chapters: (0..<chapters).map {
                .init(id: $0, start: Double($0), end: Double($0 + 1), title: "Generated chapter")
            },
            audioTracks: (0..<tracks).map {
                .init(
                    index: $0, title: "Generated track", duration: 100_000, startOffset: Double($0) * 100_000,
                    mimeType: "audio/mpeg", ino: "ino-\($0)")
            })
        let minimum = try JSONEncoder().encode(media).count
        guard minimum <= encodedBytes else { throw FixtureError.minimumExceedsRequestedSize }
        media.metadata.description = String(repeating: "x", count: encodedBytes - minimum)
        guard try JSONEncoder().encode(media).count == encodedBytes else { throw FixtureError.inexactSize }
        self.encodedBytes = encodedBytes
        self.media = media
        self.tracks = tracks
    }

    func directory(connectionID: UUID) -> String { "\(connectionID.uuidString)/\(Self.libraryItemID)" }

    func seed(stack: DataStack, connectionID: UUID) async throws -> (items: LocalItemStore, key: MediaKey) {
        let context = ModelContext(stack.container)
        context.insert(Fixtures.connection(id: connectionID))
        try context.save()
        let downloads = DownloadStore(modelContainer: stack.container)
        let items = LocalItemStore(sharingWith: downloads)
        let key = MediaKey(serverConnectionID: connectionID, libraryItemId: Self.libraryItemID)
        let directory = directory(connectionID: connectionID)
        let parts = (0..<tracks).map { index in
            DownloadPartDTO(
                kind: .audio, serverPath: "/generated/\(index)", filename: "track-\(index).mp3",
                mimeType: "audio/mpeg", serverIno: "ino-\(index)", trackIndex: index,
                expectedBytes: 1, bytesWritten: 1, destinationRelativePath: "\(directory)/track-\(index).mp3",
                state: .completed)
        }
        try await items.upsertFromDownload(
            DownloadRecordDTO(
                key: key, mediaType: .book, title: "Generated metadata",
                state: .downloading, relativeDirectory: directory, media: media, parts: parts))
        return (items, key)
    }

    enum FixtureError: Error { case outOfRange, minimumExceedsRequestedSize, inexactSize }
}
