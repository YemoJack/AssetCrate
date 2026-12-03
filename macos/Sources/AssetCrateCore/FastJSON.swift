import Foundation

enum FastJSON {
    static func decodeStringArray(_ json: String) -> [String] {
        if json.isEmpty || json == "[]" { return [] }
        var copy = json
        if let parsed = copy.withUTF8({ parseStringArray($0) }) {
            return parsed
        }
        return (try? JSONDecoder().decode([String].self, from: Data(json.utf8))) ?? []
    }

    static func decodeGenerationMetadata(_ json: String) -> ImageGenerationMetadata? {
        if json.isEmpty { return nil }
        var copy = json
        switch copy.withUTF8({ parseGenerationMetadata($0) }) {
        case .decoded(let value):
            return value
        case .fallback:
            return try? JSONDecoder().decode(ImageGenerationMetadata.self, from: Data(json.utf8))
        }
    }

    private enum GenerationParseResult {
        case decoded(ImageGenerationMetadata)
        case fallback
    }

    @inline(__always)
    private static func skipWhitespace(_ buf: UnsafeBufferPointer<UInt8>, _ i: inout Int) {
        let n = buf.count
        while i < n {
            let b = buf[i]
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                i += 1
            } else {
                break
            }
        }
    }

    private static func parseJSONString(_ buf: UnsafeBufferPointer<UInt8>, _ i: inout Int) -> String? {
        let n = buf.count
        guard i < n, buf[i] == 0x22 else { return nil }
        i += 1
        let start = i
        while i < n {
            let b = buf[i]
            if b == 0x22 {
                let slice = UnsafeBufferPointer(rebasing: buf[start..<i])
                i += 1
                return String(decoding: slice, as: UTF8.self)
            }
            if b == 0x5C { break }
            if b < 0x20 { return nil }
            i += 1
        }
        guard i < n else { return nil }

        var out: [UInt8] = []
        out.reserveCapacity((i - start) + 16)
        if i > start {
            out.append(contentsOf: buf[start..<i])
        }
        while i < n {
            let b = buf[i]
            if b == 0x22 {
                i += 1
                return String(decoding: out, as: UTF8.self)
            }
            if b == 0x5C {
                i += 1
                guard i < n else { return nil }
                switch buf[i] {
                case 0x22: out.append(0x22)
                case 0x5C: out.append(0x5C)
                case 0x2F: out.append(0x2F)
                case 0x6E: out.append(0x0A)
                case 0x72: out.append(0x0D)
                case 0x74: out.append(0x09)
                case 0x62: out.append(0x08)
                case 0x66: out.append(0x0C)
                default: return nil
                }
                i += 1
            } else if b < 0x20 {
                return nil
            } else {
                out.append(b)
                i += 1
            }
        }
        return nil
    }

    private static func parseStringArray(_ buf: UnsafeBufferPointer<UInt8>) -> [String]? {
        let n = buf.count
        var i = 0
        skipWhitespace(buf, &i)
        guard i < n, buf[i] == 0x5B else { return nil }
        i += 1
        skipWhitespace(buf, &i)
        if i < n, buf[i] == 0x5D {
            i += 1
            skipWhitespace(buf, &i)
            return i == n ? [] : nil
        }
        var result: [String] = []
        result.reserveCapacity(4)
        while true {
            guard let item = parseJSONString(buf, &i) else { return nil }
            result.append(item)
            skipWhitespace(buf, &i)
            guard i < n else { return nil }
            let sep = buf[i]
            if sep == 0x2C {
                i += 1
                skipWhitespace(buf, &i)
            } else if sep == 0x5D {
                i += 1
                skipWhitespace(buf, &i)
                return i == n ? result : nil
            } else {
                return nil
            }
        }
    }

    private static func parseGenerationMetadata(_ buf: UnsafeBufferPointer<UInt8>) -> GenerationParseResult {
        let n = buf.count
        var i = 0
        skipWhitespace(buf, &i)
        guard i < n, buf[i] == 0x7B else { return .fallback } // '{'
        i += 1
        skipWhitespace(buf, &i)
        if i < n, buf[i] == 0x7D { // '}'
            i += 1
            skipWhitespace(buf, &i)
            return i == n ? .decoded(ImageGenerationMetadata()) : .fallback
        }

        var prompt: String?
        var negativePrompt: String?
        var model: String?
        var seed: String?
        var sampler: String?
        var steps: String?

        while true {
            guard let key = parseJSONString(buf, &i) else { return .fallback }
            skipWhitespace(buf, &i)
            guard i < n, buf[i] == 0x3A else { return .fallback } // ':'
            i += 1
            skipWhitespace(buf, &i)
            guard i < n else { return .fallback }

            let value: String?
            if buf[i] == 0x22 {
                guard let parsed = parseJSONString(buf, &i) else { return .fallback }
                value = parsed
            } else if i + 4 <= n,
                      buf[i] == 0x6E, buf[i + 1] == 0x75, buf[i + 2] == 0x6C, buf[i + 3] == 0x6C {
                i += 4
                value = nil
            } else {
                return .fallback
            }

            switch key {
            case "prompt": prompt = value
            case "negativePrompt": negativePrompt = value
            case "model": model = value
            case "seed": seed = value
            case "sampler": sampler = value
            case "steps": steps = value
            default: return .fallback
            }

            skipWhitespace(buf, &i)
            guard i < n else { return .fallback }
            let sep = buf[i]
            if sep == 0x2C {
                i += 1
                skipWhitespace(buf, &i)
            } else if sep == 0x7D {
                i += 1
                skipWhitespace(buf, &i)
                guard i == n else { return .fallback }
                return .decoded(ImageGenerationMetadata(
                    prompt: prompt,
                    negativePrompt: negativePrompt,
                    model: model,
                    seed: seed,
                    sampler: sampler,
                    steps: steps
                ))
            } else {
                return .fallback
            }
        }
    }
}
