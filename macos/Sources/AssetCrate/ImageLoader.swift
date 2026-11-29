import AssetCrateCore
import Foundation
import CoreGraphics

actor ImageLoader {
    private let thumbnails = NSCache<NSURL, CGImage>()

    init() {
        thumbnails.totalCostLimit = 18 * 1024 * 1024
        thumbnails.countLimit = 128
    }

    func thumbnail(for asset: LibraryAsset, in snapshot: LibrarySnapshot) -> CGImage? {
        guard !Task.isCancelled else { return nil }
        if let url = snapshot.thumbnailURL(for: asset), let image = cachedThumbnail(url) { return image }
        guard asset.mediaKind == .image else { return nil }
        return snapshot.originalURL(for: asset).flatMap(cachedThumbnail)
    }

    private func cachedThumbnail(_ url: URL) -> CGImage? {
        if let image = thumbnails.object(forKey: url as NSURL) { return image }
        guard let image = AssetImageIO.thumbnail(url, maxPixels: 400) else { return nil }
        thumbnails.setObject(image, forKey: url as NSURL, cost: image.bytesPerRow * image.height)
        return image
    }

    func preview(_ url: URL, maxPixels: Int) -> CGImage? {
        guard !Task.isCancelled else { return nil }
        return AssetImageIO.thumbnail(url, maxPixels: maxPixels)
    }

}
