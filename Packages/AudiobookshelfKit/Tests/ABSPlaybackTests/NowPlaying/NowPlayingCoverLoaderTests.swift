import ABSCore
import ABSData
import CoreGraphics
import Foundation
import ImageIO
import Synchronization
import Testing
import UniformTypeIdentifiers

@testable import ABSPlayback

@Suite("NowPlayingCoverLoader", .timeLimit(.minutes(1)))
struct NowPlayingCoverLoaderTests {
    private static let serverID = UUID()
    private static let mediaKey = MediaKey(serverConnectionID: serverID, libraryItemId: "li_1")

    private final class Keys: Sendable {
        private let keys = Mutex<[ImageKey]>([])
        var all: [ImageKey] { keys.withLock { $0 } }
        func record(_ key: ImageKey) { keys.withLock { $0.append(key) } }
    }

    private struct Missing: Error {}

    private static func makeImage(width: Int, height: Int, alpha: Bool = false) throws -> CGImage {
        let info = alpha ? CGImageAlphaInfo.premultipliedLast : CGImageAlphaInfo.noneSkipLast
        let context = try #require(
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info.rawValue))
        context.setFillColor(red: 0.2, green: 0.5, blue: 0.8, alpha: alpha ? 0.5 : 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try #require(context.makeImage())
    }

    /// A temporary image file in `type`, `width` by `height` pixels.
    private static func writeImage(width: Int, height: Int, type: UTType) throws -> URL {
        let image = try makeImage(width: width, height: height)
        let url = FileManager.default.temporaryDirectory.appending(path: "cover-\(UUID().uuidString)")
        let destination = try #require(
            CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        try #require(CGImageDestinationFinalize(destination))
        return url
    }

    /// Downloaded covers: one file for every item.
    private struct FixedCovers: DownloadedCoverLookup {
        var file: URL
        func downloadedCover(for key: ImageKey) async -> DownloadedCover? {
            DownloadedCover(fileURL: file, updatedAt: nil)
        }
    }

    /// A loader over a real pipeline whose only source is the downloaded cover `file`.
    private static func pipelineLoader(
        downloaded file: URL, in directory: URL
    ) -> NowPlayingCoverLoader {
        let store = CoverFileStore(directory: directory.appending(path: "Images"), limit: 64 * 1_048_576)
        let pipeline = ImagePipeline(
            limits: .iPhone, fileStore: store, downloadedCovers: FixedCovers(file: file), isOnline: { false })
        return NowPlayingCoverLoader(pipeline: pipeline)
    }

    private static func properties(of data: Data) throws -> (type: String, width: Int, height: Int) {
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let values = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        return (
            CGImageSourceGetType(source) as String? ?? "",
            values[kCGImagePropertyPixelWidth] as? Int ?? 0, values[kCGImagePropertyPixelHeight] as? Int ?? 0
        )
    }

    @Test("a cover is returned as a JPEG and loaded by the medium key")
    func found() async throws {
        let image = try Self.makeImage(width: 400, height: 300)
        let keys = Keys()
        let loader = NowPlayingCoverLoader { key in
            keys.record(key)
            return image
        }
        let data = try #require(
            await loader.provider(NowPlayingCover(key: Self.mediaKey, coverPath: "/api/items/li_1/cover")))
        let props = try Self.properties(of: data)
        #expect(props.type == UTType.jpeg.identifier)
        #expect(props.width == 400 && props.height == 300)
        let key = try #require(keys.all.first)
        #expect(keys.all.count == 1)
        #expect(key.serverID == Self.serverID)
        #expect(key.entityID == "li_1")
        #expect(key.kind == .itemCover)
        #expect(key.bucket == .medium)
        #expect(key.externalURL == nil)
        #expect(key.updatedAt == nil)
    }

    @Test("a cover with transparency stays PNG")
    func transparentCoverIsPNG() async throws {
        let image = try Self.makeImage(width: 100, height: 100, alpha: true)
        let loader = NowPlayingCoverLoader { _ in image }
        let data = try #require(await loader.load(NowPlayingCover(key: Self.mediaKey, coverPath: "/c")))
        #expect(try Self.properties(of: data).type == UTType.png.identifier)
    }

    @Test("an external URL and the item's updatedAt are in the key")
    func externalURLAndUpdatedAt() async throws {
        let image = try Self.makeImage(width: 50, height: 50)
        let keys = Keys()
        let loader = NowPlayingCoverLoader { key in
            keys.record(key)
            return image
        }
        let cover = NowPlayingCover(
            key: Self.mediaKey, coverPath: "https://example.com/art.jpg", updatedAt: 1_700_000_000_000)
        #expect(await loader.load(cover) != nil)
        let key = try #require(keys.all.first)
        #expect(key.externalURL == URL(string: "https://example.com/art.jpg"))
        #expect(key.updatedAt == 1_700_000_000_000)
        #expect(key.bucket == .medium)
    }

    @Test("a failing load is nil")
    func failureIsNil() async {
        let loader = NowPlayingCoverLoader { _ in throw Missing() }
        #expect(await loader.load(NowPlayingCover(key: Self.mediaKey, coverPath: "/c")) == nil)
    }

    // MARK: Through the real pipeline

    @Test("a huge downloaded cover is downsampled to the medium size")
    func hugeDownloadedCoverIsDownsampled() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "np-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "cover.jpg")
        try FileManager.default.moveItem(at: Self.writeImage(width: 3719, height: 3719, type: .jpeg), to: file)
        let loader = Self.pipelineLoader(downloaded: file, in: directory)
        let data = try #require(await loader.load(NowPlayingCover(key: Self.mediaKey, coverPath: "cover.jpg")))
        let props = try Self.properties(of: data)
        #expect(props.type == UTType.jpeg.identifier)
        #expect(props.width == props.height)
        #expect(props.width <= 608 && props.width >= NowPlayingCoverLoader.maxPixelSize)
    }

    @Test("a source over the pipeline's dimension limit is nil, not decoded")
    func oversizedSourceIsNil() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "np-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "cover.png")
        try FileManager.default.moveItem(at: Self.writeImage(width: 4097, height: 16, type: .png), to: file)
        let loader = Self.pipelineLoader(downloaded: file, in: directory)
        #expect(await loader.load(NowPlayingCover(key: Self.mediaKey, coverPath: "cover.png")) == nil)
    }

    @Test("a corrupt or oversized downloaded cover with no server is nil")
    func corruptOrMissingDownloadIsNil() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "np-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cover = NowPlayingCover(key: Self.mediaKey, coverPath: "cover.jpg")
        let corrupt = directory.appending(path: "corrupt.jpg")
        try Data("not an image".utf8).write(to: corrupt)
        #expect(await Self.pipelineLoader(downloaded: corrupt, in: directory).load(cover) == nil)
        let missing = directory.appending(path: "missing.jpg")
        #expect(await Self.pipelineLoader(downloaded: missing, in: directory).load(cover) == nil)
    }
}
