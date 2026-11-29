import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum AssetMediaKind: String, Sendable {
    case image, audio, model

    public init(mimeType: String) {
        if mimeType.hasPrefix("audio/") { self = .audio }
        else if mimeType.hasPrefix("model/") { self = .model }
        else { self = .image }
    }
}

public enum AssetMedia {
    static let formats = [
        "jpg": "image/jpeg", "jpeg": "image/jpeg", "png": "image/png", "webp": "image/webp", "gif": "image/gif",
        "wav": "audio/wav", "mp3": "audio/mpeg", "m4a": "audio/mp4", "aac": "audio/aac",
        "aiff": "audio/aiff", "aif": "audio/aiff", "flac": "audio/flac", "caf": "audio/x-caf",
        "glb": "model/gltf-binary", "usdz": "model/vnd.usdz+zip", "obj": "model/obj",
    ]

    public static var importTypes: [UTType] {
        formats.keys.sorted().compactMap { UTType(filenameExtension: $0) }
    }

    public static let formatLabels = Dictionary(grouping: formats, by: \.value)
        .mapValues { formats in formats.map { $0.key.uppercased() }.sorted().joined(separator: " / ") }

    struct Derived {
        let width: Int
        let height: Int
        let durationMS: Int64?
    }

    static func derive(from source: URL, mimeType: String, thumbnail: URL) throws -> Derived {
        switch AssetMediaKind(mimeType: mimeType) {
        case .image:
            let size = try AssetImageIO.writeThumbnail(from: source, to: thumbnail, jpeg: mimeType == "image/jpeg")
            return Derived(width: size.width, height: size.height, durationMS: nil)
        case .audio:
            return try waveform(from: source, to: thumbnail)
        case .model:
            try validateModel(source, mimeType: mimeType)
            return Derived(width: 0, height: 0, durationMS: nil)
        }
    }

    private static func waveform(from source: URL, to thumbnail: URL) throws -> Derived {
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
        guard let image = canvas.makeImage(),
              let output = CGImageDestinationCreateWithURL(thumbnail as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { throw ImportError.thumbnailWrite }
        CGImageDestinationAddImage(output, image, nil)
        guard CGImageDestinationFinalize(output) else { throw ImportError.thumbnailWrite }
        let duration = Int64((Double(audio.length) / format.sampleRate * 1000).rounded())
        return Derived(width: 0, height: 0, durationMS: duration)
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
