import ABSCore
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Loads the artwork for Lock Screen, Control Center and CarPlay Now Playing (#721): the item's
/// medium (600 px) cover as image data for ``NowPlayingCoverProvider``.
///
/// The cover file comes from `ensureFile` (the app passes ``ImagePipeline/ensureCoverFile(for:)``:
/// the stored file, a downloaded cover, then the network), then is downsampled again with ImageIO
/// so that a huge source (an external cover URL isn't resized by a server, and a downloaded one
/// may be thousands of pixels wide) is never decoded or handed to the system at full size.
public struct NowPlayingCoverLoader: Sendable {
    /// The file holding exactly the cover for an ``ImageKey``; throws when there is none.
    public typealias EnsureFile = @Sendable (ImageKey) async throws -> URL

    /// The longest side, in pixels, of the artwork handed to the system: the medium bucket.
    public static let maxPixelSize = ImageWidthBucket.medium.rawValue

    private let ensureFile: EnsureFile

    public init(ensureFile: @escaping EnsureFile) {
        self.ensureFile = ensureFile
    }

    /// A loader over `pipeline`.
    public init(pipeline: ImagePipeline) {
        self.init(ensureFile: { try await pipeline.ensureCoverFile(for: $0) })
    }

    /// The provider for ``NowPlayingBridge``.
    public var provider: NowPlayingCoverProvider {
        { cover in await load(cover) }
    }

    /// The image key of `cover`: the item's medium cover, or its absolute `http(s)` `coverPath` URL.
    static func imageKey(for cover: NowPlayingCover) -> ImageKey {
        var external: URL?
        if let url = URL(string: cover.coverPath), let scheme = url.scheme?.lowercased(),
            scheme == "http" || scheme == "https"
        {
            external = url
        }
        return CoverRef(entityID: cover.key.libraryItemId, updatedAt: cover.updatedAt, externalURL: external)
            .key(serverID: cover.key.serverConnectionID, bucket: .medium)
    }

    /// JPEG (PNG when the cover has transparency) data for `cover`, at most
    /// ``maxPixelSize`` px on its long side; `nil` on any failure, including cancellation.
    public func load(_ cover: NowPlayingCover) async -> Data? {
        do {
            let url = try await ensureFile(Self.imageKey(for: cover))
            try Task.checkCancellation()
            return try await Self.artworkData(of: url)
        } catch {
            return nil
        }
    }

    private struct EncodingFailed: Error {}

    @concurrent private static func artworkData(of url: URL) async throws -> Data {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
            let image = CGImageSourceCreateThumbnailAtIndex(
                source, 0,
                [
                    kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                ] as CFDictionary)
        else { throw EncodingFailed() }
        let hasAlpha: Bool
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: hasAlpha = false
        default: hasAlpha = true
        }
        let data = NSMutableData()
        guard
            let destination = CGImageDestinationCreateWithData(
                data, (hasAlpha ? UTType.png : UTType.jpeg).identifier as CFString, 1, nil)
        else { throw EncodingFailed() }
        CGImageDestinationAddImage(
            destination, image, hasAlpha ? nil : [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw EncodingFailed() }
        return data as Data
    }
}
