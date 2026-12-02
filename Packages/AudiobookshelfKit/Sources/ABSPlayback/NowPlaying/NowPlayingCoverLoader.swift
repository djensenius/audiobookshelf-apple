import ABSCore
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Loads the artwork for Lock Screen, Control Center and CarPlay Now Playing (#721): the item's
/// medium (600 px) cover as image data for ``NowPlayingCoverProvider``.
///
/// The image comes from `loadImage` (the app passes ``ImagePipeline/cgImage(for:size:)``). That is
/// the pipeline's validated decode: a downloaded cover, the stored file or the network, with the
/// source-size and sample-depth limits, a leased file that eviction can't remove mid-decode, a damaged
/// stored file discarded and refetched, and a decode downsampled to the box, so a huge source (an
/// external cover URL isn't resized by a server, and a downloaded one may be thousands of pixels
/// wide) is never decoded or handed to the system at full size. This only encodes the result.
public struct NowPlayingCoverLoader: Sendable {
    /// The decoded cover for an ``ImageKey``; throws when there is none.
    public typealias LoadImage = @Sendable (ImageKey) async throws -> CGImage

    /// The longest side, in pixels, of the artwork handed to the system: the medium bucket.
    public static let maxPixelSize = ImageWidthBucket.medium.rawValue

    private let loadImage: LoadImage

    public init(loadImage: @escaping LoadImage) {
        self.loadImage = loadImage
    }

    /// A loader over `pipeline`.
    public init(pipeline: ImagePipeline) {
        let side = Double(Self.maxPixelSize)
        self.init(loadImage: { try await pipeline.cgImage(for: $0, size: CGSize(width: side, height: side)) })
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

    /// JPEG (PNG when the cover has transparency) data for `cover`; `nil` on any failure,
    /// including cancellation.
    public func load(_ cover: NowPlayingCover) async -> Data? {
        do {
            let image = try await loadImage(Self.imageKey(for: cover))
            try Task.checkCancellation()
            return try await Self.encoded(image)
        } catch {
            return nil
        }
    }

    private struct EncodingFailed: Error {}

    @concurrent private static func encoded(_ image: CGImage) async throws -> Data {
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
