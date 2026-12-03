import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum AssetImageIO {
    public static func imageCount(_ url: URL) -> Int? {
        autoreleasepool { imageSource(url).map(CGImageSourceGetCount) }
    }

    public static func pixelDimensions(_ url: URL) -> (width: Int, height: Int)? {
        autoreleasepool {
            guard let source = imageSource(url),
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 0,
                  let height = properties[kCGImagePropertyPixelHeight] as? Int, height > 0 else {
                return nil
            }
            let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
            let rotated = (5...8).contains(orientation)
            return rotated ? (height, width) : (width, height)
        }
    }

    /// Bounds concurrent image-decoding workers to prevent macOS xzone malloc from retaining
    /// excessive per-worker `Malloc Large (empty)` arenas after heavy bursts.
    public static func recommendedDecodeConcurrency(
        itemCount: Int,
        hasLargeMedia: Bool,
        processorCount: Int = ProcessInfo.processInfo.activeProcessorCount
    ) -> Int {
        guard itemCount > 1 else { return max(1, itemCount) }
        let cap = hasLargeMedia ? 2 : min(4, max(2, processorCount))
        return min(itemCount, cap)
    }

    static func isHeavyMedia(mime: String, fileSize: Int64, maxDimension: Int? = nil) -> Bool {
        if fileSize >= 4_000_000 { return true }
        if let maxDimension, maxDimension > 3_000 { return true }
        let lower = mime.lowercased()
        if lower == "image/vnd.adobe.photoshop" || lower == "image/tiff"
            || lower.hasPrefix("video/") || lower.hasPrefix("model/") {
            return true
        }
        return false
    }

    public static func thumbnail(_ url: URL, maxPixels: Int) -> CGImage? {
        autoreleasepool {
            imageSource(url).flatMap { thumbnail(source: $0, maxPixels: maxPixels) }
        }
    }

    public static func containsTransparency(_ image: CGImage) -> Bool {
        autoreleasepool {
            let alphaInfo = image.alphaInfo
            switch alphaInfo {
            case .first, .last, .premultipliedFirst, .premultipliedLast, .alphaOnly:
                break
            default:
                return false
            }

            let width = image.width
            let height = image.height
            guard width > 0, height > 0 else { return false }

            // Direct pixel scan for standard 8-bpc buffers up to 1024px (bounds transient memory <= 4 MiB).
            if max(width, height) <= 1024,
               image.bitsPerComponent == 8,
               !image.bitmapInfo.contains(.floatComponents),
               image.decode == nil,
               let cfData = image.dataProvider?.data,
               let base = CFDataGetBytePtr(cfData) {
                let length = CFDataGetLength(cfData)
                let bpr = image.bytesPerRow
                if alphaInfo == .alphaOnly, image.bitsPerPixel == 8, bpr >= width,
                   length >= (height - 1) * bpr + width {
                    for y in 0..<height {
                        let row = base + y * bpr
                        var x = 0
                        while x + 8 <= width {
                            let word = UnsafeRawPointer(row + x).loadUnaligned(as: UInt64.self)
                            if word != ~UInt64(0) { return true }
                            x += 8
                        }
                        while x < width {
                            if row[x] < 255 { return true }
                            x += 1
                        }
                    }
                    return false
                }

                let byteOrder = image.bitmapInfo.intersection(.byteOrderMask)
                let supportedOrder = byteOrder == .byteOrderDefault || byteOrder == .byteOrder32Big || byteOrder == .byteOrder32Little
                if alphaInfo != .alphaOnly, image.bitsPerPixel == 32, supportedOrder,
                   bpr >= width * 4, length >= (height - 1) * bpr + width * 4 {
                    let isFirst = (alphaInfo == .first || alphaInfo == .premultipliedFirst)
                    let isLittle = (byteOrder == .byteOrder32Little)
                    // Big-endian/default: first -> byte 0, last -> byte 3.
                    // Little-endian 32-bit reverses byte order within the 32-bit pixel word.
                    let alphaOffset = (isFirst != isLittle) ? 0 : 3
                    let alphaMask: UInt32 = (alphaOffset == 0) ? 0x0000_00FF : 0xFF00_0000
                    let maskVec = SIMD4<UInt32>(repeating: alphaMask)
                    for y in 0..<height {
                        let row = UnsafeRawPointer(base + y * bpr)
                        var x = 0
                        while x + 4 <= width {
                            let chunk = row.loadUnaligned(fromByteOffset: x * 4, as: SIMD4<UInt32>.self)
                            if (chunk & maskVec) != maskVec { return true }
                            x += 4
                        }
                        let alphaRow = base + y * bpr + alphaOffset
                        while x < width {
                            if alphaRow[x * 4] < 255 { return true }
                            x += 1
                        }
                    }
                    return false
                }
            }

            // Fallback for large (>1024px) previews or exotic pixel formats: bounded 400px RGBA draw.
            let scale = min(1, 400.0 / Double(max(width, height)))
            let drawWidth = max(1, Int(Double(width) * scale))
            let drawHeight = max(1, Int(Double(height) * scale))
            let rgba = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            guard let bitmap = CGContext(data: nil, width: drawWidth, height: drawHeight, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: rgba),
                  let pixels = bitmap.data?.assumingMemoryBound(to: UInt8.self) else { return false }
            bitmap.setBlendMode(.copy)
            bitmap.draw(image, in: CGRect(x: 0, y: 0, width: drawWidth, height: drawHeight))
            let maskVec = SIMD4<UInt32>(repeating: 0xFF00_0000)
            for y in 0..<drawHeight {
                let row = UnsafeRawPointer(pixels + y * bitmap.bytesPerRow)
                var x = 0
                while x + 4 <= drawWidth {
                    let chunk = row.loadUnaligned(fromByteOffset: x * 4, as: SIMD4<UInt32>.self)
                    if (chunk & maskVec) != maskVec { return true }
                    x += 4
                }
                let firstAlpha = pixels + y * bitmap.bytesPerRow + 3
                while x < drawWidth {
                    if firstAlpha[x * 4] < 255 { return true }
                    x += 1
                }
            }
            return false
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
            let isJPEG = mime == "image/jpeg"
            let hasAlpha = isJPEG ? false : containsTransparency(image)
            return PreparedMedia(width: rotated ? height : width, height: rotated ? width : height,
                                 thumbnail: encoded(image, jpeg: isJPEG), hasAlpha: hasAlpha)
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
