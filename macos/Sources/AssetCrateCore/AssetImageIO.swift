import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum AssetImageIO {
    public static func thumbnail(_ url: URL, maxPixels: Int) -> CGImage? {
        autoreleasepool {
            imageSource(url).flatMap { thumbnail(source: $0, maxPixels: maxPixels) }
        }
    }

    public static func pngData(_ url: URL) -> Data? {
        autoreleasepool {
            guard let source = imageSource(url),
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int,
                  let height = properties[kCGImagePropertyPixelHeight] as? Int,
                  let image = thumbnail(source: source, maxPixels: max(width, height)) else { return nil }
            let data = NSMutableData()
            guard let output = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
                return nil
            }
            CGImageDestinationAddImage(output, image, nil)
            return CGImageDestinationFinalize(output) ? data as Data : nil
        }
    }

    static func writeThumbnail(from sourceURL: URL, to destination: URL, jpeg: Bool) throws -> (width: Int, height: Int) {
        try autoreleasepool {
            guard let source = imageSource(sourceURL),
                  let type = CGImageSourceGetType(source),
                  [UTType.png, .jpeg, .webP, .gif].contains(where: { $0.identifier == type as String }),
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 0,
                  let height = properties[kCGImagePropertyPixelHeight] as? Int, height > 0,
                  let image = thumbnail(source: source, maxPixels: 400) else {
                throw ImportError.unsupportedImage
            }
            let typeID = jpeg ? UTType.jpeg.identifier : UTType.png.identifier
            guard let target = CGImageDestinationCreateWithURL(destination as CFURL, typeID as CFString, 1, nil) else {
                throw ImportError.thumbnailWrite
            }
            let options = jpeg ? [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary : nil
            CGImageDestinationAddImage(target, image, options)
            guard CGImageDestinationFinalize(target) else { throw ImportError.thumbnailWrite }
            let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
            return (5...8).contains(orientation) ? (height, width) : (width, height)
        }
    }

    private static func imageSource(_ url: URL) -> CGImageSource? {
        CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
    }

    private static func thumbnail(source: CGImageSource, maxPixels: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
            kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary)
    }
}
