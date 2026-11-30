import CoreGraphics
import CoreText
import Foundation

extension AssetMedia {
    public struct FontFace: Sendable {
        public let family: String
        public let style: String
        public let displayName: String
    }

    public static func fontFace(_ url: URL) -> FontFace? {
        guard let font = fontAtURL(url, size: 18) else { return nil }
        return FontFace(family: CTFontCopyFamilyName(font) as String,
                        style: (CTFontCopyName(font, kCTFontSubFamilyNameKey) as String?) ?? "",
                        displayName: CTFontCopyDisplayName(font) as String)
    }

    public static func fontSample(_ url: URL, text: String, size: CGFloat) -> CGImage? {
        guard let font = fontAtURL(url, size: max(10, min(size, 160))), let context = CGContext(
            data: nil, width: 800, height: 280, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }

        context.setFillColor(red: 0.98, green: 0.98, blue: 0.97, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 800, height: 280))
        let color = CGColor(gray: 0.15, alpha: 1)
        let foreground = NSAttributedString.Key(kCTForegroundColorAttributeName as String)
        let fontAttribute = NSAttributedString.Key(kCTFontAttributeName as String)
        let lines = text.split(whereSeparator: \.isNewline).prefix(3).map { String($0.prefix(160)) }
        var baseline: CGFloat = 250
        for line in lines {
            let value = NSAttributedString(string: line, attributes: [fontAttribute: font, foreground: color])
            let layout = CTLineCreateWithAttributedString(value)
            let truncated = CTLineCreateTruncatedLine(layout, 752, .end, nil) ?? layout
            baseline -= CTFontGetAscent(font)
            if baseline < 24 { break }
            context.textPosition = CGPoint(x: 24, y: baseline)
            CTLineDraw(truncated, context)
            baseline -= CTFontGetDescent(font) + CTFontGetLeading(font) + 8
        }
        return context.makeImage()
    }

    private static func fontAtURL(_ url: URL, size: CGFloat) -> CTFont? {
        guard let descriptors = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor],
              let descriptor = descriptors.first else { return nil }
        let font = CTFontCreateWithFontDescriptor(descriptor, size, nil)
        guard let fontURL = CTFontCopyAttribute(font, kCTFontURLAttribute) as? URL,
              fontURL.standardizedFileURL.resolvingSymlinksInPath() == url.standardizedFileURL.resolvingSymlinksInPath(),
              CTFontGetGlyphCount(font) > 0 else { return nil }
        return font
    }
}

func prepareFont(_ url: URL, mime: String) throws -> PreparedMedia {
    let reader = try FileHandle(forReadingFrom: url)
    defer { try? reader.close() }
    let length = try reader.seekToEnd()

    func section(_ offset: UInt64, _ size: Int) throws -> Data {
        guard offset <= length, UInt64(size) <= length - offset else { throw ImportError.unsupportedAsset }
        try reader.seek(toOffset: offset)
        guard let data = try reader.read(upToCount: size), data.count == size else { throw ImportError.unsupportedAsset }
        return data
    }

    func word(_ data: Data, at offset: Int, bytes: Int = 4) -> UInt64 {
        data[offset..<(offset + bytes)].reduce(0) { ($0 << 8) | UInt64($1) }
    }

    let header = try section(0, 12)
    var offsets: [UInt64] = [0]
    if mime == "font/collection" {
        let version = word(header, at: 4)
        let count = Int(word(header, at: 8))
        guard word(header, at: 0) == 0x74746366, version == 0x00010000 || version == 0x00020000,
              (1...256).contains(count) else { throw ImportError.unsupportedAsset }
        let table = try section(12, count * 4 + (version == 0x00020000 ? 12 : 0))
        offsets = (0..<count).map { word(table, at: $0 * 4) }
        if version == 0x00020000 {
            let dsigLength = word(table, at: count * 4 + 4)
            let dsigOffset = word(table, at: count * 4 + 8)
            guard dsigOffset <= length, dsigLength <= length - dsigOffset else { throw ImportError.unsupportedAsset }
        }
    }
    for offset in offsets {
        try Task.checkCancellation()
        let face = try section(offset, 12)
        let signature = word(face, at: 0)
        let validTrueType = signature == 0x00010000 || signature == 0x74727565
        let validOpenType = signature == 0x4F54544F
        let count = Int(word(face, at: 4, bytes: 2))
        guard (1...4096).contains(count),
              mime == "font/ttf" ? validTrueType : mime == "font/otf" ? (validOpenType || validTrueType) : (validTrueType || validOpenType)
        else { throw ImportError.unsupportedAsset }
        let entries = try section(offset + 12, count * 16)
        var tags: Set<String> = []
        for index in stride(from: 0, to: entries.count, by: 16) {
            let tag = String(decoding: entries[index..<(index + 4)], as: UTF8.self)
            let start = word(entries, at: index + 8)
            let size = word(entries, at: index + 12)
            guard start <= length, size <= length - start, tags.insert(tag).inserted else { throw ImportError.unsupportedAsset }
        }
        guard ["head", "cmap", "maxp", "name"].allSatisfy(tags.contains),
              !tags.isDisjoint(with: ["glyf", "CFF ", "CFF2", "sbix", "CBDT", "EBDT"])
        else { throw ImportError.unsupportedAsset }
    }
    let sample = AssetMedia.fontSample(url, text: "Aa 永 123", size: 128)
    let thumbnail = sample.flatMap { AssetImageIO.encoded($0) }
    return PreparedMedia(thumbnail: thumbnail)
}
