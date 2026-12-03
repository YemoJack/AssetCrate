import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum AssetMediaKind: String, CaseIterable, Codable, Sendable {
    case image, audio, model, video, document, font

    public init(mimeType: String) {
        self = AssetMedia.kind(for: mimeType)
    }
}

public enum AssetPreviewStrategy: String, CaseIterable, Sendable {
    case inApp, quickLook, defaultApp, systemPreview
}

public struct AssetPreviewPolicy: Sendable {
    public let quickPreview: AssetPreviewStrategy
    public let open: AssetPreviewStrategy

    init(quickPreview: AssetPreviewStrategy = .inApp, open: AssetPreviewStrategy = .inApp) {
        self.quickPreview = quickPreview
        self.open = open
    }
}

struct AssetTypeHandler: Sendable {
    let kind: AssetMediaKind
    let formats: [String: String]
    let raster: Bool
    let thumbnailExtension: String?
    let previewPolicy: AssetPreviewPolicy
    let prepare: @Sendable (URL, String) async throws -> PreparedMedia

    init(_ kind: AssetMediaKind, _ formats: [String: String], raster: Bool = false, thumbnail: String? = "png",
         preview: AssetPreviewPolicy = .init(),
         prepare: @escaping @Sendable (URL, String) async throws -> PreparedMedia) {
        self.kind = kind
        self.formats = formats
        self.raster = raster
        self.thumbnailExtension = thumbnail
        self.previewPolicy = preview
        self.prepare = prepare
    }
}

struct AssetTypeRegistry: Sendable {
    private let extensions: [String: AssetTypeHandler]
    private let mimes: [String: AssetTypeHandler]
    let formats: [String: String]

    init(_ handlers: [AssetTypeHandler]) {
        extensions = Dictionary(uniqueKeysWithValues: handlers.flatMap { handler in handler.formats.keys.map { ($0, handler) } })
        mimes = Dictionary(uniqueKeysWithValues: handlers.flatMap { handler in Set(handler.formats.values).map { ($0, handler) } })
        formats = Dictionary(uniqueKeysWithValues: handlers.flatMap { $0.formats.map { ($0.key, $0.value) } })
    }

    func handler(for mime: String) -> AssetTypeHandler? { mimes[mime.lowercased()] }
    func mime(for pathExtension: String) -> String? {
        let key = pathExtension.lowercased()
        return extensions[key]?.formats[key]
    }
}

struct PreparedMedia: Sendable {
    var width = 0
    var height = 0
    var durationMS: Int64?
    var thumbnail: Data?
    var hasAlpha: Bool?
}

public enum AssetMedia {
    static let registry = AssetTypeRegistry([
        .init(.image, ["jpg": "image/jpeg", "jpeg": "image/jpeg"], raster: true, thumbnail: "jpg") { url, mime in
            try AssetImageIO.prepare(url, mime: mime)
        },
        .init(.image, [
            "png": "image/png", "webp": "image/webp", "gif": "image/gif",
            "heic": "image/heic", "heif": "image/heif", "tif": "image/tiff", "tiff": "image/tiff",
            "bmp": "image/bmp", "ico": "image/vnd.microsoft.icon",
        ], raster: true) { url, mime in try AssetImageIO.prepare(url, mime: mime) },
        .init(.image, ["psd": "image/vnd.adobe.photoshop"], raster: true,
              preview: .init(quickPreview: .quickLook, open: .defaultApp)) { url, mime in
            try AssetImageIO.prepare(url, mime: mime)
        },
        .init(.audio, [
            "wav": "audio/wav", "mp3": "audio/mpeg", "m4a": "audio/mp4", "aac": "audio/aac",
            "aiff": "audio/aiff", "aif": "audio/aiff", "flac": "audio/flac", "caf": "audio/x-caf",
            "ogg": "audio/ogg", "oga": "audio/ogg", "opus": "audio/ogg",
        ]) { url, _ in try waveform(from: url) },
        .init(.model, ["glb": "model/gltf-binary", "obj": "model/obj"]) { url, mime in
            try validateModel(url, mimeType: mime)
            return PreparedMedia(thumbnail: modelThumbnail(url, mimeType: mime))
        },
        .init(.model, ["usdz": "model/vnd.usdz+zip"],
              preview: .init(quickPreview: .quickLook, open: .defaultApp)) { url, mime in
            try validateModel(url, mimeType: mime)
            return PreparedMedia(thumbnail: modelThumbnail(url, mimeType: mime))
        },
        .init(.document, ["pdf": "application/pdf"], preview: .init(quickPreview: .quickLook, open: .systemPreview)) {
            url, _ in try preparePDF(url)
        },
        .init(.video, ["mp4": "video/mp4", "mov": "video/quicktime", "m4v": "video/x-m4v"]) { url, _ in
            try await prepareVideo(url)
        },
        .init(.image, ["svg": "image/svg+xml"]) { url, _ in try prepareSVG(url) },
        .init(.font, ["ttf": "font/ttf", "otf": "font/otf", "ttc": "font/collection"]) { url, mime in
            try prepareFont(url, mime: mime)
        },
    ])

    public static var importTypes: [UTType] {
        Array(Set(registry.formats.keys.compactMap { UTType(filenameExtension: $0) })).sorted { $0.identifier < $1.identifier }
    }

    public static let formatLabels = Dictionary(grouping: registry.formats, by: \.value)
        .mapValues { formats in formats.map { $0.key.uppercased() }.sorted().joined(separator: " / ") }

    public static func mimeType(forExtension value: String) -> String? { registry.mime(for: value) }
    public static func canCopyPNG(mimeType: String) -> Bool { registry.handler(for: mimeType)?.raster == true }

    public static func previewPolicy(for mimeType: String, isMultipageTIFF: Bool = false) -> AssetPreviewPolicy {
        if mimeType.lowercased() == "image/tiff", isMultipageTIFF {
            return AssetPreviewPolicy(quickPreview: .quickLook, open: .defaultApp)
        }
        return registry.handler(for: mimeType)?.previewPolicy ?? AssetPreviewPolicy()
    }

    fileprivate static func kind(for mime: String) -> AssetMediaKind {
        let value = mime.lowercased()
        if let handler = registry.handler(for: value) { return handler.kind }
        if value.hasPrefix("audio/") { return .audio }
        if value.hasPrefix("model/") { return .model }
        if value.hasPrefix("video/") { return .video }
        if value.hasPrefix("font/") { return .font }
        return .image
    }

    static func prepare(_ source: URL, mime: String) async throws -> PreparedMedia {
        try Task.checkCancellation()
        guard let handler = registry.handler(for: mime) else { throw ImportError.unsupportedAsset }
        let prepared = try await handler.prepare(source, mime)
        try Task.checkCancellation()
        return prepared
    }

    static func thumbnailExtension(for mime: String) -> String { registry.handler(for: mime)?.thumbnailExtension ?? "png" }

    static func writeThumbnail(_ media: PreparedMedia, to url: URL) throws -> String {
        guard let thumbnail = media.thumbnail else { return "" }
        try thumbnail.write(to: url, options: .withoutOverwriting)
        return url.path
    }

    private static func waveform(from source: URL) throws -> PreparedMedia {
        let audio = try AVAudioFile(forReading: source, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = audio.processingFormat
        guard audio.length > 0, format.sampleRate > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096),
              let channels = buffer.floatChannelData else { throw ImportError.unsupportedAsset }

        let width = 384
        let height = 144
        let columns = min(120, Int(audio.length))
        guard let canvas = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                     bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw ImportError.thumbnailWrite
        }
        canvas.setFillColor(red: 0.21, green: 0.34, blue: 0.66, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: width, height: height))
        canvas.setFillColor(red: 0.78, green: 0.89, blue: 1, alpha: 1)
        let spacing = (Double(width) - 24) / Double(columns)
        for position in 0..<columns {
            try Task.checkCancellation()
            let start = audio.length / Int64(columns) * Int64(position)
            let window = min(4096, max(1, audio.length / Int64(columns)))
            let sample = start + max(0, (audio.length / Int64(columns) - window) / 2)
            if audio.framePosition != sample { audio.framePosition = sample }
            try audio.read(into: buffer, frameCount: AVAudioFrameCount(window))
            var peak: Float = 0
            for channel in 0..<Int(format.channelCount) {
                let samples = channels[channel]
                for offset in 0..<Int(buffer.frameLength) {
                    if samples[offset].isFinite { peak = max(peak, abs(samples[offset])) }
                }
            }
            let bar = max(2, Double(min(peak, 1)) * (Double(height) - 26))
            canvas.fill(CGRect(x: 12 + spacing * Double(position), y: (Double(height) - bar) / 2,
                               width: max(1, spacing * 0.64), height: bar))
        }
        guard let image = canvas.makeImage(), let thumbnail = AssetImageIO.encoded(image) else {
            throw ImportError.thumbnailWrite
        }
        let duration = Int64((Double(audio.length) / format.sampleRate * 1000).rounded())
        return PreparedMedia(durationMS: duration, thumbnail: thumbnail)
    }

    public static func validateModel(_ url: URL, mimeType: String) throws {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard let header = try file.read(upToCount: 20), !header.isEmpty else { throw ImportError.unsupportedAsset }
        switch mimeType {
        case "model/gltf-binary":
            func word(_ offset: Int) -> UInt32 {
                header[offset..<(offset + 4)].reversed().reduce(0) { ($0 << 8) | UInt32($1) }
            }
            guard header.count == 20, header.starts(with: "glTF".utf8), word(4) == 2, word(16) == 0x4e4f534a
            else { throw ImportError.unsupportedAsset }
            let length = Int(word(12))
            guard (2...16_777_216).contains(length), UInt64(word(8)) == (try file.seekToEnd()),
                  UInt64(length) + 20 <= UInt64(word(8)) else { throw ImportError.unsupportedAsset }
            try file.seek(toOffset: 20)
            guard let json = try file.read(upToCount: length), json.count == length,
                  let asset = try JSONSerialization.jsonObject(with: json) as? [String: Any]
            else { throw ImportError.unsupportedAsset }
            let resources = (asset["buffers"] as? [[String: Any]] ?? []) + (asset["images"] as? [[String: Any]] ?? [])
            guard resources.allSatisfy({ ($0["uri"] as? String).map { $0.hasPrefix("data:") } ?? true })
            else { throw ImportError.externalModelResources }
        case "model/vnd.usdz+zip":
            guard header.starts(with: [0x50, 0x4b, 0x03, 0x04]) else { throw ImportError.unsupportedAsset }
        default: break
        }
    }
}
