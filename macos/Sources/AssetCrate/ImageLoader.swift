import AssetCrateCore
import Foundation
import CoreGraphics

actor ImageLoader {
    struct RenderedImage: Sendable {
        let image: CGImage
        let hasTransparency: Bool
    }

    struct ThumbnailSource: Equatable, Sendable {
        let id: String
        let path: String
        let thumbnailPath: String
        let mimeType: String

        init(_ asset: LibraryAsset) {
            id = asset.id
            path = asset.path
            thumbnailPath = asset.thumbnailPath
            mimeType = asset.mimeType
        }
    }

    // NSCache is thread safe. Cards can use a warm thumbnail without awaiting the decode actor.
    private final class ThumbnailCache: @unchecked Sendable {
        final class Entry {
            let source: ThumbnailSource
            let result: RenderedImage

            init(source: ThumbnailSource, result: RenderedImage) {
                self.source = source
                self.result = result
            }
        }

        let entries = NSCache<NSString, Entry>()

        init() {
            entries.totalCostLimit = 18 * 1024 * 1024
            entries.countLimit = 128
        }
    }

    private nonisolated let thumbnails = ThumbnailCache()

    nonisolated func cachedThumbnail(for source: ThumbnailSource) -> RenderedImage? {
        guard let entry = thumbnails.entries.object(forKey: source.id as NSString), entry.source == source else { return nil }
        return entry.result
    }

    static func canLoadThumbnail(for asset: LibraryAsset) -> Bool {
        !asset.thumbnailPath.isEmpty || (asset.mediaKind == .image && asset.mimeType != "image/svg+xml")
    }

    func prepareThumbnails(for assets: ArraySlice<LibraryAsset>, in snapshot: LibrarySnapshot) {
        for asset in assets {
            guard !Task.isCancelled else { return }
            if Self.canLoadThumbnail(for: asset) { _ = thumbnail(for: asset, in: snapshot) }
        }
    }

    func thumbnail(for asset: LibraryAsset, in snapshot: LibrarySnapshot) -> RenderedImage? {
        guard !Task.isCancelled else { return nil }
        let source = ThumbnailSource(asset)
        if let image = cachedThumbnail(for: source) { return image }
        var image = snapshot.thumbnailURL(for: asset).flatMap { AssetImageIO.thumbnail($0, maxPixels: 400) }
        if image == nil, asset.mediaKind == .image, asset.mimeType != "image/svg+xml" {
            image = snapshot.originalURL(for: asset).flatMap { AssetImageIO.thumbnail($0, maxPixels: 400) }
        }
        guard let image else { return nil }
        let result = RenderedImage(image: image, hasTransparency: asset.mediaKind == .image && AssetImageIO.containsTransparency(image))
        thumbnails.entries.setObject(.init(source: source, result: result), forKey: source.id as NSString,
                                     cost: image.bytesPerRow * image.height)
        return result
    }

    func preview(_ url: URL, mime: String, maxPixels: Int) -> RenderedImage? {
        guard !Task.isCancelled else { return nil }
        let image = mime == "image/svg+xml" ? AssetMedia.svgPreview(url, maxPixels: maxPixels)
            : AssetImageIO.thumbnail(url, maxPixels: maxPixels)
        return image.map { RenderedImage(image: $0, hasTransparency: AssetImageIO.containsTransparency($0)) }
    }

}
