import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum ProjectSyncImageFormat: String, CaseIterable, Codable, Equatable, Sendable {
    case original
    case png
    case jpeg
    case heic
    case avif
}

public enum ProjectSyncAlphaBackground: String, CaseIterable, Codable, Equatable, Sendable {
    case white
    case black
}

public enum ProjectSyncScaleSet: String, CaseIterable, Codable, Equatable, Sendable {
    case single
    case retina2x
    case retina3x

    struct VariantSpec: Equatable, Sendable {
        let key: String
        let filenameSuffix: String
        let factor: Double
    }

    var variants: [VariantSpec] {
        switch self {
        case .single:
            return [.init(key: "", filenameSuffix: "", factor: 1.0)]
        case .retina2x:
            return [
                .init(key: "@2x", filenameSuffix: "@2x", factor: 1.0),
                .init(key: "@1x", filenameSuffix: "", factor: 0.5),
            ]
        case .retina3x:
            return [
                .init(key: "@3x", filenameSuffix: "@3x", factor: 1.0),
                .init(key: "@2x", filenameSuffix: "@2x", factor: 2.0 / 3.0),
                .init(key: "@1x", filenameSuffix: "", factor: 1.0 / 3.0),
            ]
        }
    }
}

public struct ProjectSyncTransform: Codable, Equatable, Sendable {
    public var imageFormat: ProjectSyncImageFormat
    public var quality: Double
    public var maxDimension: Int?
    public var shrinkOnly: Bool
    public var stripMetadata: Bool
    public var alphaBackground: ProjectSyncAlphaBackground
    public var scaleSet: ProjectSyncScaleSet

    public init(imageFormat: ProjectSyncImageFormat = .original, quality: Double = 0.85,
                maxDimension: Int? = nil, shrinkOnly: Bool = true, stripMetadata: Bool = false,
                alphaBackground: ProjectSyncAlphaBackground = .white,
                scaleSet: ProjectSyncScaleSet = .single) {
        self.imageFormat = imageFormat
        self.quality = quality
        self.maxDimension = maxDimension
        self.shrinkOnly = shrinkOnly
        self.stripMetadata = stripMetadata
        self.alphaBackground = alphaBackground
        self.scaleSet = scaleSet
    }

    private enum CodingKeys: String, CodingKey {
        case imageFormat, quality, maxDimension, shrinkOnly, stripMetadata, alphaBackground, scaleSet
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        imageFormat = try container.decodeIfPresent(ProjectSyncImageFormat.self, forKey: .imageFormat) ?? .original
        quality = try container.decodeIfPresent(Double.self, forKey: .quality) ?? 0.85
        maxDimension = try container.decodeIfPresent(Int.self, forKey: .maxDimension)
        shrinkOnly = try container.decodeIfPresent(Bool.self, forKey: .shrinkOnly) ?? true
        stripMetadata = try container.decodeIfPresent(Bool.self, forKey: .stripMetadata) ?? false
        alphaBackground = try container.decodeIfPresent(ProjectSyncAlphaBackground.self, forKey: .alphaBackground) ?? .white
        scaleSet = try container.decodeIfPresent(ProjectSyncScaleSet.self, forKey: .scaleSet) ?? .single
    }

    public var isIdentity: Bool {
        let clean = normalized()
        return clean.imageFormat == .original && clean.maxDimension == nil
            && !clean.stripMetadata && clean.scaleSet == .single
    }

    public func normalized() -> ProjectSyncTransform {
        let clampedQuality = min(1.0, max(0.1, (quality * 100).rounded() / 100))
        let clampedMax = maxDimension.flatMap { $0 > 0 ? min($0, 32_768) : nil }
        return ProjectSyncTransform(
            imageFormat: imageFormat,
            quality: clampedQuality,
            maxDimension: clampedMax,
            shrinkOnly: shrinkOnly,
            stripMetadata: stripMetadata,
            alphaBackground: alphaBackground,
            scaleSet: scaleSet
        )
    }

    func signature(layout: ProjectSyncLayout, naming: ProjectSyncNaming, variantKey: String, transformed: Bool) -> String {
        let clean = normalized()
        if clean.isIdentity && variantKey.isEmpty {
            return syncPathSignature(layout: layout, naming: naming)
        }
        if !transformed {
            return "v2:pass:\(layout.rawValue):\(naming.rawValue)"
        }
        let qualityText = String(format: "%.2f", clean.quality)
        let maxText = clean.maxDimension.map(String.init) ?? "none"
        let canonical = [
            "v2", "img",
            layout.rawValue, naming.rawValue,
            clean.imageFormat.rawValue, qualityText,
            maxText, clean.shrinkOnly ? "1" : "0",
            clean.stripMetadata ? "1" : "0",
            clean.alphaBackground.rawValue,
            clean.scaleSet.rawValue, variantKey,
        ].joined(separator: ":")
        return canonical
    }
}

public enum ProjectSyncDeliveryMode: String, Codable, Equatable, Sendable {
    case original
    case transformed
    case passthrough
}

enum SyncTransformError: LocalizedError {
    case unsupportedSVG
    case unsupportedEncoder(String)
    case decodeFailed
    case encodeFailed

    var errorDescription: String? {
        switch self {
        case .unsupportedSVG: "该 SVG 超出本地静态渲染范围，无法转换为位图。"
        case .unsupportedEncoder(let format): "当前系统不支持编码为 \(format.uppercased())。"
        case .decodeFailed: "无法解码源图片，无法执行交付转换。"
        case .encodeFailed: "图片编码失败，请检查源图片或目标格式。"
        }
    }
}

struct PlannedDeliveryVariant: Sendable {
    let variantKey: String
    let filenameSuffix: String
    let factor: Double
    let mode: ProjectSyncDeliveryMode
    let outputExtension: String?
    let outputMimeType: String
    let passthroughReason: String?
}

struct RenderedSyncPayload: Sendable {
    let data: Data
    let sha256: String
    let mimeType: String
    let width: Int
    let height: Int
}

enum SyncImageTransformer {
    private static let supportedDestinationTypes: Set<String> = {
        Set((CGImageDestinationCopyTypeIdentifiers() as? [String]) ?? [])
    }()

    static func planVariants(for asset: LibraryAsset, sourceURL: URL, transform: ProjectSyncTransform) -> [PlannedDeliveryVariant] {
        let clean = transform.normalized()
        if clean.isIdentity {
            return [.init(variantKey: "", filenameSuffix: "", factor: 1.0, mode: .original,
                          outputExtension: nil, outputMimeType: asset.mimeType, passthroughReason: nil)]
        }

        guard asset.mediaKind == .image else {
            return [.init(variantKey: "", filenameSuffix: "", factor: 1.0, mode: .passthrough,
                          outputExtension: nil, outputMimeType: asset.mimeType, passthroughReason: nil)]
        }

        let mime = asset.mimeType.lowercased()
        if mime == "image/gif", (AssetImageIO.imageCount(sourceURL) ?? 1) > 1 {
            return [.init(variantKey: "", filenameSuffix: "", factor: 1.0, mode: .passthrough,
                          outputExtension: nil, outputMimeType: asset.mimeType,
                          passthroughReason: "多帧动图透传原件。")]
        }

        if mime == "image/svg+xml" && clean.imageFormat == .original {
            return [.init(variantKey: "", filenameSuffix: "", factor: 1.0, mode: .passthrough,
                          outputExtension: nil, outputMimeType: asset.mimeType,
                          passthroughReason: "矢量 SVG 在保持原格式时透传原件。")]
        }

        if mime == "image/webp" && clean.imageFormat == .original {
            return [.init(variantKey: "", filenameSuffix: "", factor: 1.0, mode: .passthrough,
                          outputExtension: nil, outputMimeType: asset.mimeType,
                          passthroughReason: "macOS 原生暂不支持 WebP 编码，已透传原件。")]
        }

        if mime == "image/vnd.adobe.photoshop" && clean.imageFormat == .original {
            return [.init(variantKey: "", filenameSuffix: "", factor: 1.0, mode: .passthrough,
                          outputExtension: nil, outputMimeType: asset.mimeType,
                          passthroughReason: "PSD 在保持原格式时透传原件，如需转换请指定目标格式。")]
        }

        let targetSpec = outputFormatSpec(for: mime, requested: clean.imageFormat)
        return clean.scaleSet.variants.map { spec in
            PlannedDeliveryVariant(
                variantKey: spec.key,
                filenameSuffix: spec.filenameSuffix,
                factor: spec.factor,
                mode: .transformed,
                outputExtension: targetSpec.extensionName,
                outputMimeType: targetSpec.mimeType,
                passthroughReason: nil
            )
        }
    }

    static func expectedOutputDimensions(asset: LibraryAsset, sourceURL: URL, variant: PlannedDeliveryVariant,
                                         transform: ProjectSyncTransform) throws -> (width: Int, height: Int) {
        let clean = transform.normalized()
        let mime = asset.mimeType.lowercased()
        let spec = outputFormatSpec(for: mime, requested: clean.imageFormat)
        guard supportedDestinationTypes.contains(spec.uti) else {
            throw SyncTransformError.unsupportedEncoder(spec.extensionName ?? clean.imageFormat.rawValue)
        }
        if mime == "image/svg+xml" {
            let baseMax = max(asset.width, asset.height)
            let svgBase = baseMax > 0 ? baseMax : 1024
            let targetMax = computeTargetMaxDimension(baseMax: svgBase, transform: clean, factor: variant.factor)
            guard let image = AssetMedia.svgPreview(sourceURL, maxPixels: targetMax) else {
                throw SyncTransformError.unsupportedSVG
            }
            return (image.width, image.height)
        }
        let sourceWidth: Int
        let sourceHeight: Int
        if asset.width > 0, asset.height > 0 {
            sourceWidth = asset.width
            sourceHeight = asset.height
        } else if let dims = imageDimensions(at: sourceURL) {
            sourceWidth = dims.width
            sourceHeight = dims.height
        } else {
            throw SyncTransformError.decodeFailed
        }
        let sourceMax = max(sourceWidth, sourceHeight)
        let targetMax = computeTargetMaxDimension(baseMax: sourceMax, transform: clean, factor: variant.factor)
        if targetMax == sourceMax {
            return (sourceWidth, sourceHeight)
        }
        let scale = Double(targetMax) / Double(sourceMax)
        return (
            max(1, Int((Double(sourceWidth) * scale).rounded())),
            max(1, Int((Double(sourceHeight) * scale).rounded()))
        )
    }

    static func renderVariants(asset: LibraryAsset, sourceURL: URL, variants: [PlannedDeliveryVariant],
                               transform: ProjectSyncTransform) throws -> [String: RenderedSyncPayload] {
        guard !variants.isEmpty else { return [:] }
        if variants.count == 1 {
            let only = variants[0]
            return [only.variantKey: try render(asset: asset, sourceURL: sourceURL, variant: only, transform: transform)]
        }
        let clean = transform.normalized()
        let mime = asset.mimeType.lowercased()
        let spec = outputFormatSpec(for: mime, requested: clean.imageFormat)
        guard supportedDestinationTypes.contains(spec.uti) else {
            throw SyncTransformError.unsupportedEncoder(spec.extensionName ?? clean.imageFormat.rawValue)
        }
        if mime == "image/svg+xml" {
            var results: [String: RenderedSyncPayload] = [:]
            results.reserveCapacity(variants.count)
            for variant in variants {
                results[variant.variantKey] = try render(asset: asset, sourceURL: sourceURL, variant: variant, transform: clean)
            }
            return results
        }

        // Single decode for multi-scale raster variants (@2x/@1x, @3x/@2x/@1x):
        // decode once at the largest requested variant dimension, then downsample in memory.
        return try autoreleasepool {
            guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let rawWidth = properties[kCGImagePropertyPixelWidth] as? Int, rawWidth > 0,
                  let rawHeight = properties[kCGImagePropertyPixelHeight] as? Int, rawHeight > 0 else {
                throw SyncTransformError.decodeFailed
            }
            let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
            let rotated = (5...8).contains(orientation)
            let sourceWidth = rotated ? rawHeight : rawWidth
            let sourceHeight = rotated ? rawWidth : rawHeight
            let sourceMax = max(sourceWidth, sourceHeight)

            let variantTargets = variants.map { variant in
                (variant: variant, targetMax: computeTargetMaxDimension(baseMax: sourceMax, transform: clean, factor: variant.factor))
            }
            let maxTargetMax = variantTargets.map(\.targetMax).max() ?? sourceMax
            let baseImage = try decodeRasterImage(from: source, sourceMax: sourceMax, targetMax: maxTargetMax)
            let baseMax = max(baseImage.width, baseImage.height)

            var results: [String: RenderedSyncPayload] = [:]
            results.reserveCapacity(variants.count)
            for (variant, targetMax) in variantTargets {
                try autoreleasepool {
                    let resized: CGImage
                    if targetMax == maxTargetMax || targetMax == baseMax {
                        resized = baseImage
                    } else {
                        let scale = Double(targetMax) / Double(baseMax)
                        let targetW = max(1, Int((Double(baseImage.width) * scale).rounded()))
                        let targetH = max(1, Int((Double(baseImage.height) * scale).rounded()))
                        resized = try resample(baseImage, width: targetW, height: targetH)
                    }
                    let finalImage: CGImage
                    if spec.supportsAlpha || isOpaqueSRGB(resized) {
                        finalImage = resized
                    } else {
                        finalImage = try flattenAlpha(resized, background: clean.alphaBackground)
                    }
                    let data = try encode(finalImage, uti: spec.uti, lossy: spec.lossy, quality: clean.quality)
                    let digest = hexDigest(SHA256.hash(data: data))
                    results[variant.variantKey] = RenderedSyncPayload(
                        data: data,
                        sha256: digest,
                        mimeType: spec.mimeType,
                        width: finalImage.width,
                        height: finalImage.height
                    )
                }
            }
            return results
        }
    }

    static func render(asset: LibraryAsset, sourceURL: URL, variant: PlannedDeliveryVariant,
                       transform: ProjectSyncTransform) throws -> RenderedSyncPayload {
        try autoreleasepool {
            let clean = transform.normalized()
            let mime = asset.mimeType.lowercased()
            let spec = outputFormatSpec(for: mime, requested: clean.imageFormat)
            guard supportedDestinationTypes.contains(spec.uti) else {
                throw SyncTransformError.unsupportedEncoder(spec.extensionName ?? clean.imageFormat.rawValue)
            }

            let decoded: CGImage
            if mime == "image/svg+xml" {
                let baseMax = max(asset.width, asset.height)
                let svgBase = baseMax > 0 ? baseMax : 1024
                let targetMax = computeTargetMaxDimension(baseMax: svgBase, transform: clean, factor: variant.factor)
                guard let image = AssetMedia.svgPreview(sourceURL, maxPixels: targetMax) else {
                    throw SyncTransformError.unsupportedSVG
                }
                decoded = image
            } else {
                decoded = try decodeRasterImage(from: sourceURL, transform: clean, factor: variant.factor)
            }

            let finalImage: CGImage
            if spec.supportsAlpha || isOpaqueSRGB(decoded) {
                finalImage = decoded
            } else {
                finalImage = try flattenAlpha(decoded, background: clean.alphaBackground)
            }

            let data = try encode(finalImage, uti: spec.uti, lossy: spec.lossy, quality: clean.quality)
            let digest = hexDigest(SHA256.hash(data: data))
            return RenderedSyncPayload(
                data: data,
                sha256: digest,
                mimeType: spec.mimeType,
                width: finalImage.width,
                height: finalImage.height
            )
        }
    }

    static func imageDimensions(at url: URL) -> (width: Int, height: Int)? {
        autoreleasepool {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 0,
                  let height = properties[kCGImagePropertyPixelHeight] as? Int, height > 0 else { return nil }
            let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
            let rotated = (5...8).contains(orientation)
            return rotated ? (height, width) : (width, height)
        }
    }

    private struct OutputFormatSpec {
        let uti: String
        let extensionName: String?
        let mimeType: String
        let supportsAlpha: Bool
        let lossy: Bool
    }

    private static func outputFormatSpec(for sourceMime: String, requested: ProjectSyncImageFormat) -> OutputFormatSpec {
        switch requested {
        case .png:
            return .init(uti: UTType.png.identifier, extensionName: "png", mimeType: "image/png", supportsAlpha: true, lossy: false)
        case .jpeg:
            return .init(uti: UTType.jpeg.identifier, extensionName: "jpg", mimeType: "image/jpeg", supportsAlpha: false, lossy: true)
        case .heic:
            return .init(uti: UTType.heic.identifier, extensionName: "heic", mimeType: "image/heic", supportsAlpha: true, lossy: true)
        case .avif:
            return .init(uti: "public.avif", extensionName: "avif", mimeType: "image/avif", supportsAlpha: true, lossy: true)
        case .original:
            switch sourceMime {
            case "image/jpeg":
                return .init(uti: UTType.jpeg.identifier, extensionName: nil, mimeType: "image/jpeg", supportsAlpha: false, lossy: true)
            case "image/heic", "image/heif":
                return .init(uti: UTType.heic.identifier, extensionName: nil, mimeType: sourceMime, supportsAlpha: true, lossy: true)
            case "image/tiff":
                return .init(uti: UTType.tiff.identifier, extensionName: nil, mimeType: "image/tiff", supportsAlpha: true, lossy: false)
            case "image/bmp":
                return .init(uti: UTType.bmp.identifier, extensionName: nil, mimeType: "image/bmp", supportsAlpha: false, lossy: false)
            case "image/gif":
                return .init(uti: UTType.gif.identifier, extensionName: nil, mimeType: "image/gif", supportsAlpha: true, lossy: false)
            case "image/vnd.microsoft.icon":
                return .init(uti: UTType.ico.identifier, extensionName: nil, mimeType: "image/vnd.microsoft.icon", supportsAlpha: true, lossy: false)
            default:
                return .init(uti: UTType.png.identifier, extensionName: nil, mimeType: "image/png", supportsAlpha: true, lossy: false)
            }
        }
    }

    private static func computeTargetMaxDimension(baseMax: Int, transform: ProjectSyncTransform, factor: Double) -> Int {
        let clampedBase: Int
        if let limit = transform.maxDimension {
            clampedBase = transform.shrinkOnly ? min(baseMax, limit) : limit
        } else {
            clampedBase = baseMax
        }
        return max(1, Int((Double(clampedBase) * factor).rounded()))
    }

    private static func isOpaqueSRGB(_ image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .none, .noneSkipLast, .noneSkipFirst:
            return image.colorSpace?.name == CGColorSpace.sRGB
        default:
            return false
        }
    }

    private static func decodeRasterImage(from source: CGImageSource, sourceMax: Int, targetMax: Int) throws -> CGImage {
        if targetMax <= sourceMax {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: targetMax,
                kCGImageSourceShouldCacheImmediately: true,
            ]
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                throw SyncTransformError.decodeFailed
            }
            return image
        }

        // Upscaling requested (shrinkOnly == false && targetMax > sourceMax).
        let baseOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: sourceMax,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let base = CGImageSourceCreateThumbnailAtIndex(source, 0, baseOptions as CFDictionary) else {
            throw SyncTransformError.decodeFailed
        }
        let scale = Double(targetMax) / Double(sourceMax)
        let targetWidth = max(1, Int((Double(base.width) * scale).rounded()))
        let targetHeight = max(1, Int((Double(base.height) * scale).rounded()))
        return try resample(base, width: targetWidth, height: targetHeight)
    }

    private static func decodeRasterImage(from url: URL, transform: ProjectSyncTransform, factor: Double) throws -> CGImage {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let rawWidth = properties[kCGImagePropertyPixelWidth] as? Int, rawWidth > 0,
              let rawHeight = properties[kCGImagePropertyPixelHeight] as? Int, rawHeight > 0 else {
            throw SyncTransformError.decodeFailed
        }
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        let rotated = (5...8).contains(orientation)
        let width = rotated ? rawHeight : rawWidth
        let height = rotated ? rawWidth : rawHeight
        let sourceMax = max(width, height)
        let targetMax = computeTargetMaxDimension(baseMax: sourceMax, transform: transform, factor: factor)
        return try decodeRasterImage(from: source, sourceMax: sourceMax, targetMax: targetMax)
    }

    private static func resample(_ image: CGImage, width: Int, height: Int) throws -> CGImage {
        let colorSpace = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: colorSpace, bitmapInfo: bitmapInfo) else {
            throw SyncTransformError.encodeFailed
        }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let output = context.makeImage() else { throw SyncTransformError.encodeFailed }
        return output
    }

    private static func flattenAlpha(_ image: CGImage, background: ProjectSyncAlphaBackground) throws -> CGImage {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: colorSpace, bitmapInfo: bitmapInfo) else {
            throw SyncTransformError.encodeFailed
        }
        let fill: CGFloat = background == .white ? 1.0 : 0.0
        context.setFillColor(red: fill, green: fill, blue: fill, alpha: 1.0)
        context.fill(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let output = context.makeImage() else { throw SyncTransformError.encodeFailed }
        return output
    }

    private static func encode(_ image: CGImage, uti: String, lossy: Bool, quality: Double) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, uti as CFString, 1, nil) else {
            throw SyncTransformError.unsupportedEncoder(uti)
        }
        var properties: [CFString: Any] = [:]
        if lossy {
            properties[kCGImageDestinationLossyCompressionQuality] = quality
        }
        // Adding a fresh CGImage without copying source properties strips EXIF, GPS, and PNG text chunks.
        CGImageDestinationAddImage(destination, image, properties.isEmpty ? nil : properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw SyncTransformError.encodeFailed
        }
        return data as Data
    }
}
