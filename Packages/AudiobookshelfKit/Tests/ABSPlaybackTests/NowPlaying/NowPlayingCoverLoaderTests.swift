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

    /// A temporary image file in `type`, `width` by `height` pixels, with or without alpha.
    private static func writeImage(width: Int, height: Int, type: UTType, alpha: Bool = false) throws -> URL {
        let info = alpha ? CGImageAlphaInfo.premultipliedLast : CGImageAlphaInfo.noneSkipLast
        let context = try #require(
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info.rawValue))
        context.setFillColor(red: 0.2, green: 0.5, blue: 0.8, alpha: alpha ? 0.5 : 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try #require(context.makeImage())
        let url = FileManager.default.temporaryDirectory.appending(path: "cover-\(UUID().uuidString)")
        let destination = try #require(
            CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        try #require(CGImageDestinationFinalize(destination))
        return url
    }

    private static func properties(of data: Data) throws -> (type: String, width: Int, height: Int) {
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let values = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        return (
            CGImageSourceGetType(source) as String? ?? "",
            values[kCGImagePropertyPixelWidth] as? Int ?? 0, values[kCGImagePropertyPixelHeight] as? Int ?? 0
        )
    }

    @Test("a stored cover is returned as a JPEG at the medium size")
    func found() async throws {
        let file = try Self.writeImage(width: 400, height: 300, type: .png)
        defer { try? FileManager.default.removeItem(at: file) }
        let keys = Keys()
        let loader = NowPlayingCoverLoader { key in
            keys.record(key)
            return file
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

    @Test("a huge cover is downsampled to the medium size")
    func hugeCoverIsDownsampled() async throws {
        let file = try Self.writeImage(width: 3719, height: 3719, type: .jpeg)
        defer { try? FileManager.default.removeItem(at: file) }
        let loader = NowPlayingCoverLoader { _ in file }
        let data = try #require(await loader.load(NowPlayingCover(key: Self.mediaKey, coverPath: "/c")))
        let props = try Self.properties(of: data)
        #expect(props.type == UTType.jpeg.identifier)
        #expect(max(props.width, props.height) == NowPlayingCoverLoader.maxPixelSize)
        #expect(props.width == props.height)
    }

    @Test("a cover with transparency stays PNG")
    func transparentCoverIsPNG() async throws {
        let file = try Self.writeImage(width: 100, height: 100, type: .png, alpha: true)
        defer { try? FileManager.default.removeItem(at: file) }
        let loader = NowPlayingCoverLoader { _ in file }
        let data = try #require(await loader.load(NowPlayingCover(key: Self.mediaKey, coverPath: "/c")))
        #expect(try Self.properties(of: data).type == UTType.png.identifier)
    }

    @Test("an external URL and the item's updatedAt are in the key")
    func externalURLAndUpdatedAt() async throws {
        let file = try Self.writeImage(width: 50, height: 50, type: .png)
        defer { try? FileManager.default.removeItem(at: file) }
        let keys = Keys()
        let loader = NowPlayingCoverLoader { key in
            keys.record(key)
            return file
        }
        let cover = NowPlayingCover(
            key: Self.mediaKey, coverPath: "https://example.com/art.jpg", updatedAt: 1_700_000_000_000)
        #expect(await loader.load(cover) != nil)
        let key = try #require(keys.all.first)
        #expect(key.externalURL == URL(string: "https://example.com/art.jpg"))
        #expect(key.updatedAt == 1_700_000_000_000)
        #expect(key.bucket == .medium)
    }

    @Test("a throwing, missing, or corrupt cover is nil")
    func failuresAreNil() async throws {
        let cover = NowPlayingCover(key: Self.mediaKey, coverPath: "/c")
        #expect(await NowPlayingCoverLoader { _ in throw Missing() }.load(cover) == nil)
        let missing = FileManager.default.temporaryDirectory.appending(path: "missing-\(UUID().uuidString)")
        #expect(await NowPlayingCoverLoader { _ in missing }.load(cover) == nil)
        let corrupt = FileManager.default.temporaryDirectory.appending(path: "corrupt-\(UUID().uuidString)")
        try Data("not an image".utf8).write(to: corrupt)
        defer { try? FileManager.default.removeItem(at: corrupt) }
        #expect(await NowPlayingCoverLoader { _ in corrupt }.load(cover) == nil)
    }
}
