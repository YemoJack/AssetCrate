import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum AssetImageIO {
    public static func imageCount(_ url: URL) -> Int? {
        autoreleasepool { imageSource(url).map(CGImageSourceGetCount) }
    }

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

    static func prepare(_ url: URL, mime: String) throws -> PreparedMedia {
        try autoreleasepool {
            let identifiers: [String: Set<String>] = [
                "image/png": ["public.png"], "image/jpeg": ["public.jpeg"], "image/webp": ["org.webmproject.webp"],
                "image/gif": ["com.compuserve.gif"], "image/tiff": ["public.tiff"],
                "image/bmp": ["com.microsoft.bmp"], "image/vnd.microsoft.icon": ["com.microsoft.ico"],
                "image/vnd.adobe.photoshop": ["com.adobe.photoshop-image"],
                "image/heic": ["public.heic", "public.heif"], "image/heif": ["public.heic", "public.heif"],
            ]
            guard let source = imageSource(url), let type = CGImageSourceGetType(source),
                  identifiers[mime]?.contains(type as String) == true,
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 0,
                  let height = properties[kCGImagePropertyPixelHeight] as? Int, height > 0,
                  let image = thumbnail(source: source, maxPixels: 400),
                  CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else {
                throw ImportError.unsupportedImage
            }
            let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
            let rotated = (5...8).contains(orientation)
            return PreparedMedia(width: rotated ? height : width, height: rotated ? width : height,
                                 thumbnail: encoded(image, jpeg: mime == "image/jpeg"))
        }
    }

    static func encoded(_ image: CGImage, jpeg: Bool = false) -> Data? {
        let data = NSMutableData()
        let type = jpeg ? UTType.jpeg : .png
        guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { return nil }
        let options = jpeg ? [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary : nil
        CGImageDestinationAddImage(destination, image, options)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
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
