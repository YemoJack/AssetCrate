import Foundation
import GRDB
import zlib

public struct ImageGenerationMetadata: Codable, Equatable, Sendable {
    public fileprivate(set) var prompt: String?
    public fileprivate(set) var negativePrompt: String?
    public fileprivate(set) var model: String?
    public fileprivate(set) var seed: String?
    public fileprivate(set) var sampler: String?
    public fileprivate(set) var steps: String?

    init(prompt: String? = nil, negativePrompt: String? = nil, model: String? = nil,
         seed: String? = nil, sampler: String? = nil, steps: String? = nil) {
        self.prompt = prompt
        self.negativePrompt = negativePrompt
        self.model = model
        self.seed = seed
        self.sampler = sampler
        self.steps = steps
    }

    public var searchableText: String { [prompt, negativePrompt, model, seed, sampler, steps].compactMap { $0 }.joined(separator: " ") }
    public var isEmpty: Bool { searchableText.isEmpty }
}

public enum PNGGeneration {
    private static let pngSignature = Data([137, 80, 78, 71, 13, 10, 26, 10])
    private static let maxTextBytes = 1_048_576
    private static let parameterPattern = #/(?:^|,\s*)(Steps|Sampler|Seed|Model(?: name)?):\s*([^,\n]+)/#

    public static func read(_ url: URL) -> ImageGenerationMetadata? {
        guard let text = try? textChunks(url) else { return nil }
        var result = ImageGenerationMetadata()
        if let parameters = text["parameters"] {
            parseParameters(parameters, into: &result)
        }
        if let prompt = text["prompt"] {
            if !parseGraph(prompt, into: &result) { result.prompt = prompt }
        }
        result.prompt = text["positive prompt"] ?? result.prompt
        result.negativePrompt = text["negative prompt"] ?? result.negativePrompt
        result.model = text["model"] ?? text["model name"] ?? text["checkpoint"] ?? result.model
        result.seed = text["seed"] ?? result.seed
        result.sampler = text["sampler"] ?? result.sampler
        result.steps = text["steps"] ?? result.steps
        return result.isEmpty ? nil : result
    }

    static func encoded(for url: URL, mimeType: String) throws -> String {
        guard mimeType == "image/png", let metadata = read(url) else { return "" }
        return String(decoding: try JSONEncoder().encode(metadata), as: UTF8.self)
    }

    private static func textChunks(_ url: URL) throws -> [String: String] {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard try file.read(upToCount: 8) == pngSignature else { return [:] }
        let size = try file.seekToEnd()
        try file.seek(toOffset: 8)
        var result: [String: String] = [:]
        var remaining = maxTextBytes * 4
        let accepted = Set(["prompt", "positive prompt", "negative prompt", "model", "model name", "checkpoint",
                            "seed", "sampler", "steps", "parameters"])
        for _ in 0..<16_384 {
            guard let header = try file.read(upToCount: 8), header.count == 8 else { break }
            let length = Int(word(header.prefix(4)))
            let end = try file.offset() + UInt64(length) + 4
            guard length <= 0x7fff_ffff, end <= size else { break }
            let kind = Data(header.suffix(4))
            let type = String(decoding: kind, as: UTF8.self)
            if type == "IEND" { break }
            if ["tEXt", "iTXt", "zTXt"].contains(type), length <= maxTextBytes, remaining > 0,
               let data = try file.read(upToCount: length), data.count == length,
               let expected = try file.read(upToCount: 4), expected.count == 4,
               let separator = data.firstIndex(of: 0), (1...79).contains(separator) {
                let key = latin1(data.prefix(separator)).lowercased().replacingOccurrences(of: "_", with: " ")
                if accepted.contains(key), checksum(kind, data) == word(expected),
                   let decoded = decodeText(Data(data.dropFirst(separator + 1)), type: type) {
                    let value = String(decoded.unicodeScalars.filter {
                        !CharacterSet.controlCharacters.contains($0) || [9, 10, 13].contains($0.value)
                    }).trimmingCharacters(in: .whitespacesAndNewlines)
                    remaining -= value.utf8.count
                    if !value.isEmpty, remaining >= 0 { result[key] = value }
                }
            }
            try file.seek(toOffset: end)
        }
        return result
    }

    private static func decodeText(_ payload: Data, type: String) -> String? {
        switch type {
        case "tEXt": return latin1(payload)
        case "zTXt":
            guard payload.first == 0, let inflated = inflate(Data(payload.dropFirst())) else { return nil }
            return latin1(inflated)
        default:
            guard payload.count >= 4, payload[0] <= 1, payload[1] == 0,
                  let languageEnd = payload.dropFirst(2).firstIndex(of: 0),
                  let keywordEnd = payload.dropFirst(languageEnd + 1).firstIndex(of: 0) else { return nil }
            let text = Data(payload.dropFirst(keywordEnd + 1))
            let bytes = payload[0] == 0 ? text : inflate(text)
            return bytes.flatMap { String(data: $0, encoding: .utf8) }
        }
    }

    private static func latin1<T: Sequence>(_ bytes: T) -> String where T.Element == UInt8 {
        String(String.UnicodeScalarView(bytes.map { UnicodeScalar($0) }))
    }

    private static func word<T: Sequence>(_ bytes: T) -> UInt32 where T.Element == UInt8 {
        bytes.reduce(0) { ($0 << 8) | UInt32($1) }
    }

    private static func checksum(_ type: Data, _ payload: Data) -> UInt32 {
        (type + payload).withUnsafeBytes { buffer in
            UInt32(crc32(0, buffer.bindMemory(to: UInt8.self).baseAddress, uInt(buffer.count)))
        }
    }

    private static func inflate(_ bytes: Data) -> Data? {
        var output = Data(count: maxTextBytes)
        var written = uLongf(maxTextBytes)
        let status = output.withUnsafeMutableBytes { destination in
            bytes.withUnsafeBytes { source in
                uncompress(destination.bindMemory(to: UInt8.self).baseAddress, &written,
                           source.bindMemory(to: UInt8.self).baseAddress, uLong(bytes.count))
            }
        }
        return status == Z_OK ? Data(output.prefix(Int(written))) : nil
    }

    private static func parseParameters(_ text: String, into result: inout ImageGenerationMetadata) {
        guard let start = text.range(of: #"(?:^|\n)Steps:\s*\d+"#, options: .regularExpression) else { return }
        let description = text[..<start.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        if let split = description.range(of: "\nNegative prompt:", options: .caseInsensitive) {
            result.prompt = description[..<split.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            result.negativePrompt = description[split.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        } else if !description.isEmpty {
            result.prompt = description
        }
        let parameters = text[start.lowerBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        for match in parameters.matches(of: parameterPattern) {
            let value = match.2.trimmingCharacters(in: .whitespacesAndNewlines)
            switch match.1 {
            case "Model", "Model name": result.model = value
            case "Seed": result.seed = value
            case "Sampler": result.sampler = value
            case "Steps": result.steps = value
            default: break
            }
        }
    }

    private static func parseGraph(_ value: String, into result: inout ImageGenerationMetadata) -> Bool {
        guard value.hasPrefix("{"),
              let nodes = (try? JSONSerialization.jsonObject(with: Data(value.utf8))) as? [String: [String: Any]],
              nodes.values.contains(where: { $0["class_type"] is String }) else { return false }
        func inputs(_ node: [String: Any]) -> [String: Any] { node["inputs"] as? [String: Any] ?? [:] }
        func connectedText(_ link: Any?) -> String? {
            guard let nodeID = (link as? [Any])?.first as? String, let node = nodes[nodeID] else { return nil }
            return inputs(node)["text"] as? String
        }
        let ordered = nodes.keys.sorted().compactMap { nodes[$0] }
        for node in ordered {
            let values = inputs(node)
            if let name = values["ckpt_name"] as? String { result.model = result.model ?? name }
            if node["class_type"] as? String == "KSampler" || node["class_type"] as? String == "KSamplerAdvanced" {
                result.prompt = result.prompt ?? connectedText(values["positive"])
                result.negativePrompt = result.negativePrompt ?? connectedText(values["negative"])
                result.seed = result.seed ?? ((values["seed"] ?? values["noise_seed"]) as? NSNumber)?.stringValue
                result.sampler = result.sampler ?? values["sampler_name"] as? String
                result.steps = result.steps ?? (values["steps"] as? NSNumber)?.stringValue
            }
        }
        return true
    }
}

extension LibraryStore {
    public static func indexPNGGeneration(in location: URL) throws -> PortableMetadataResult {
        try withWritableIndex(location) { index, queue in
            let library = try queue.read { try snapshot(db: $0, index: index) }
            let pending = try queue.read { db in
                Set(try String.fetchAll(db, sql: "SELECT id FROM assets WHERE mime_type = 'image/png' AND generation_json IS NULL"))
            }
            var result = PortableMetadataResult()
            for asset in library.assets where pending.contains(asset.id) {
                guard let original = library.originalURL(for: asset) else {
                    result.problems.append("\(asset.name) · 原图不可用")
                    continue
                }
                let metadata = try PNGGeneration.encoded(for: original, mimeType: asset.mimeType)
                try queue.write { db in
                    try db.execute(sql: "UPDATE assets SET generation_json = ? WHERE id = ?", arguments: [metadata, asset.id])
                }
                result.assets += 1
            }
            return result
        }
    }
}
