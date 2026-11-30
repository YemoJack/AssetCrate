import AssetCrateCore
import Foundation
import CoreGraphics

actor ImageLoader {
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
            let image: CGImage

            init(source: ThumbnailSource, image: CGImage) {
                self.source = source
                self.image = image
            }
        }

        let entries = NSCache<NSString, Entry>()

        init() {
            entries.totalCostLimit = 18 * 1024 * 1024
            entries.countLimit = 128
        }
    }

    private nonisolated let thumbnails = ThumbnailCache()

    nonisolated func cachedThumbnail(for source: ThumbnailSource) -> CGImage? {
        guard let entry = thumbnails.entries.object(forKey: source.id as NSString), entry.source == source else { return nil }
        return entry.image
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

    func thumbnail(for asset: LibraryAsset, in snapshot: LibrarySnapshot) -> CGImage? {
        guard !Task.isCancelled else { return nil }
        let source = ThumbnailSource(asset)
        if let image = cachedThumbnail(for: source) { return image }
        var image = snapshot.thumbnailURL(for: asset).flatMap { AssetImageIO.thumbnail($0, maxPixels: 400) }
        if image == nil, asset.mediaKind == .image, asset.mimeType != "image/svg+xml" {
            image = snapshot.originalURL(for: asset).flatMap { AssetImageIO.thumbnail($0, maxPixels: 400) }
        }
        if let image {
            thumbnails.entries.setObject(.init(source: source, image: image), forKey: source.id as NSString,
                                         cost: image.bytesPerRow * image.height)
        }
        return image
    }

    func preview(_ url: URL, mime: String, maxPixels: Int) -> CGImage? {
        guard !Task.isCancelled else { return nil }
        if mime == "image/svg+xml" { return AssetMedia.svgPreview(url, maxPixels: maxPixels) }
        return AssetImageIO.thumbnail(url, maxPixels: maxPixels)
    }

}
