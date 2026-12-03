import CoreGraphics
import Foundation

extension AssetMedia {
    public static func svgPreview(_ url: URL, maxPixels: Int) -> CGImage? {
        guard let document = try? StaticSVG.read(url) else { return nil }
        return document.image(maxPixels: maxPixels)
    }
}

func prepareSVG(_ url: URL) throws -> PreparedMedia {
    let svg = try StaticSVG.read(url)
    let dimensions = svg.size
    let rendered = svg.image(maxPixels: 400)
    return PreparedMedia(width: Int(dimensions.width.rounded()), height: Int(dimensions.height.rounded()),
                         thumbnail: rendered.flatMap { AssetImageIO.encoded($0) },
                         hasAlpha: rendered.map { AssetImageIO.containsTransparency($0) })
}

private final class StaticSVG: NSObject, XMLParserDelegate {
    private struct Shape {
        let path: CGPath
        let transform: CGAffineTransform
        let style: SVGStyle
    }

    private var isSVG = false
    private var unsupported = false
    private var depth = 0
    private var elements = 0
    private var shapes: [Shape] = []
    private var parents: [(CGAffineTransform, SVGStyle)] = []
    private var viewBox = CGRect.zero
    private var stretch = false
    private(set) var size = CGSize.zero

    static func read(_ url: URL) throws -> StaticSVG {
        let reader = try FileHandle(forReadingFrom: url)
        defer { try? reader.close() }
        let limit = 16 * 1024 * 1024
        guard let data = try reader.read(upToCount: limit + 1), data.count <= limit,
              let text = decodedXML(data), !text.contains("<!ENTITY") else {
            throw ImportError.unsupportedAsset
        }
        let document = StaticSVG()
        document.unsupported = text.contains("<!DOCTYPE")
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = document
        let parsed = parser.parse()
        try Task.checkCancellation()
        guard parsed, parser.parserError == nil, document.isSVG, document.depth == 0 else {
            throw ImportError.unsupportedAsset
        }
        return document
    }

    private static func decodedXML(_ data: Data) -> String? {
        let bytes = Array(data.prefix(4))
        if bytes == [0, 0, 0xFE, 0xFF] || bytes == [0xFF, 0xFE, 0, 0] { return String(data: data, encoding: .utf32) }
        if bytes.starts(with: [0xFE, 0xFF]) || bytes.starts(with: [0xFF, 0xFE]) { return String(data: data, encoding: .utf16) }
        if bytes == [0, 0, 0, 60] { return String(data: data, encoding: .utf32BigEndian) }
        if bytes == [60, 0, 0, 0] { return String(data: data, encoding: .utf32LittleEndian) }
        if bytes.starts(with: [0, 60]) { return String(data: data, encoding: .utf16BigEndian) }
        if bytes.starts(with: [60, 0]) { return String(data: data, encoding: .utf16LittleEndian) }
        guard let text = String(data: data, encoding: .utf8), !text.contains("\0") else { return nil }
        return text
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        depth += 1
        elements += 1
        let svgNamespace = namespaceURI == nil || namespaceURI == "" || namespaceURI == "http://www.w3.org/2000/svg"
        if depth == 1 {
            isSVG = name == "svg" && svgNamespace
            guard isSVG else { parser.abortParsing(); return }
            configureViewport(attributes)
        }
        if Task.isCancelled { parser.abortParsing(); return }
        guard !unsupported, svgNamespace, depth <= 64, elements <= 4_000,
              let style = SVGStyle(attributes, inheriting: parents.last?.1 ?? SVGStyle()),
              let transform = svgTransform(attributes["transform"]) else {
            unsupported = true
            return
        }
        let absolute = transform.concatenating(parents.last?.0 ?? .identity)
        guard [absolute.a, absolute.b, absolute.c, absolute.d, absolute.tx, absolute.ty].allSatisfy({
            $0.isFinite && abs($0) <= 1_000_000_000
        }) else { unsupported = true; return }
        parents.append((absolute, style))
        switch name {
        case "svg" where depth == 1, "g":
            if style.opacity != 1 { unsupported = true }
        case "title", "desc":
            return
        case "path", "rect", "circle", "ellipse", "line", "polyline", "polygon":
            guard let path = svgShape(name, attributes) else { unsupported = true; return }
            shapes.append(Shape(path: path, transform: absolute, style: style))
        default:
            unsupported = true
        }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        if !unsupported { _ = parents.popLast() }
        depth -= 1
    }

    func parser(_ parser: XMLParser, foundProcessingInstructionWithTarget target: String, data: String?) {
        unsupported = true
    }

    func parser(_ parser: XMLParser, resolveExternalEntityName name: String, systemID: String?) -> Data? {
        nil
    }

    private func configureViewport(_ attributes: [String: String]) {
        var box = SVGNumbers(attributes["viewBox"] ?? "")
        let components = box.list(limit: 4)
        if let components, components.count == 4, components[2] > 0, components[3] > 0 {
            viewBox = CGRect(x: components[0], y: components[1], width: components[2], height: components[3])
        } else if attributes["viewBox"] != nil {
            unsupported = true
        }
        let width = svgLength(attributes["width"]) ?? (viewBox.isEmpty ? 300 : viewBox.width)
        let height = svgLength(attributes["height"]) ?? (viewBox.isEmpty ? 150 : viewBox.height)
        guard width > 0, height > 0 else { unsupported = true; return }
        size = CGSize(width: max(1, width), height: max(1, height))
        if viewBox.isEmpty { viewBox = CGRect(origin: .zero, size: size) }
        let aspect = attributes["preserveAspectRatio"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        stretch = aspect == "none"
        if let aspect, !["none", "xMidYMid", "xMidYMid meet"].contains(aspect) { unsupported = true }
    }

    func image(maxPixels: Int) -> CGImage? {
        guard !unsupported, !viewBox.isEmpty, maxPixels > 0, !Task.isCancelled,
              min(viewBox.width, viewBox.height) >= 0.000_001 else { return nil }
        let longest = max(size.width, size.height)
        let scale = CGFloat(min(maxPixels, 4096)) / longest
        let width = max(1, Int((size.width * scale).rounded()))
        let height = max(1, Int((size.height * scale).rounded()))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let xScale = CGFloat(width) / viewBox.width
        let yScale = CGFloat(height) / viewBox.height
        let fit = min(xScale, yScale)
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        if !stretch {
            context.translateBy(x: (CGFloat(width) - viewBox.width * fit) / 2, y: (CGFloat(height) - viewBox.height * fit) / 2)
        }
        context.scaleBy(x: stretch ? xScale : fit, y: stretch ? yScale : fit)
        context.translateBy(x: -viewBox.minX, y: -viewBox.minY)
        for shape in shapes {
            if Task.isCancelled { return nil }
            context.saveGState()
            context.concatenate(shape.transform)
            shape.style.paint(shape.path, in: context)
            context.restoreGState()
        }
        return context.makeImage()
    }
}

private func svgLength(_ raw: String?) -> CGFloat? {
    guard var value = raw?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
    if value.hasSuffix("px") { value.removeLast(2) }
    var numbers = SVGNumbers(value)
    guard let number = numbers.number(), numbers.end else { return nil }
    return number
}

private func svgShape(_ name: String, _ attributes: [String: String]) -> CGPath? {
    let path = CGMutablePath()
    func value(_ key: String, default fallback: CGFloat = 0) -> CGFloat? {
        attributes[key] == nil ? fallback : svgLength(attributes[key])
    }
    switch name {
    case "path":
        return parseSVGPath(attributes["d"] ?? "")
    case "rect":
        guard let x = value("x"), let y = value("y"), let w = value("width"), let h = value("height"), w >= 0, h >= 0,
              let rx = value("rx", default: svgLength(attributes["ry"]) ?? 0),
              let ry = value("ry", default: rx), rx >= 0, ry >= 0 else { return nil }
        let frame = CGRect(x: x, y: y, width: w, height: h)
        if rx == 0 || ry == 0 { path.addRect(frame) }
        else { path.addRoundedRect(in: frame, cornerWidth: min(rx, w / 2), cornerHeight: min(ry, h / 2)) }
    case "circle", "ellipse":
        guard let x = value("cx"), let y = value("cy"), let rx = value(name == "circle" ? "r" : "rx"),
              let ry = name == "circle" ? rx : value("ry"), rx >= 0, ry >= 0 else { return nil }
        path.addEllipse(in: CGRect(x: x - rx, y: y - ry, width: rx * 2, height: ry * 2))
    case "line":
        guard let x1 = value("x1"), let y1 = value("y1"), let x2 = value("x2"), let y2 = value("y2") else { return nil }
        path.move(to: CGPoint(x: x1, y: y1))
        path.addLine(to: CGPoint(x: x2, y: y2))
    case "polyline", "polygon":
        var scanner = SVGNumbers(attributes["points"] ?? "")
        guard let values = scanner.list(limit: 40_000), values.count.isMultiple(of: 2) else { return nil }
        for index in stride(from: 0, to: values.count, by: 2) {
            let point = CGPoint(x: values[index], y: values[index + 1])
            if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        if name == "polygon", !path.isEmpty { path.closeSubpath() }
    default:
        return nil
    }
    return path
}

private func svgTransform(_ raw: String?) -> CGAffineTransform? {
    var scanner = SVGNumbers(raw ?? "")
    var result = CGAffineTransform.identity
    var count = 0
    while !scanner.end {
        count += 1
        guard count <= 64, let name = scanner.word(), scanner.take(40) else { return nil }
        var values: [CGFloat] = []
        while !scanner.take(41) {
            guard values.count < 6, let value = scanner.number() else { return nil }
            values.append(value)
        }
        let transform: CGAffineTransform
        let radians = (values.first ?? 0) * .pi / 180
        switch (name, values.count) {
        case ("matrix", 6):
            transform = CGAffineTransform(a: values[0], b: values[1], c: values[2], d: values[3], tx: values[4], ty: values[5])
        case ("translate", 1), ("translate", 2):
            transform = CGAffineTransform(translationX: values[0], y: values.count == 2 ? values[1] : 0)
        case ("scale", 1), ("scale", 2):
            transform = CGAffineTransform(scaleX: values[0], y: values.count == 2 ? values[1] : values[0])
        case ("rotate", 1):
            transform = CGAffineTransform(rotationAngle: radians)
        case ("rotate", 3):
            transform = CGAffineTransform(translationX: values[1], y: values[2]).rotated(by: radians)
                .translatedBy(x: -values[1], y: -values[2])
        case ("skewX", 1):
            transform = CGAffineTransform(a: 1, b: 0, c: tan(radians), d: 1, tx: 0, ty: 0)
        case ("skewY", 1):
            transform = CGAffineTransform(a: 1, b: tan(radians), c: 0, d: 1, tx: 0, ty: 0)
        default:
            return nil
        }
        result = transform.concatenating(result)
    }
    return result
}

private struct SVGStyle {
    private static let geometry: Set<String> = [
        "x", "y", "x1", "x2", "y1", "y2", "cx", "cy", "width", "height", "rx", "ry", "r",
        "d", "points", "viewBox", "preserveAspectRatio", "transform", "id", "version", "xmlns", "xml:space", "xml:lang", "style",
    ]
    private static let presentation: Set<String> = [
        "fill", "stroke", "fill-opacity", "stroke-opacity", "stroke-width", "opacity", "fill-rule",
        "stroke-linecap", "stroke-linejoin", "stroke-miterlimit",
    ]

    private var fill: CGColor? = CGColor(gray: 0, alpha: 1)
    private var stroke: CGColor?
    private var fillOpacity: CGFloat = 1
    private var strokeOpacity: CGFloat = 1
    private(set) var opacity: CGFloat = 1
    private var strokeWidth: CGFloat = 1
    private var evenOdd = false
    private var cap: CGLineCap = .butt
    private var join: CGLineJoin = .miter
    private var miter: CGFloat = 4

    init() {}

    init?(_ attributes: [String: String], inheriting parent: Self) {
        self = parent
        opacity = 1
        var styles = attributes.filter { Self.presentation.contains($0.key) }
        guard attributes.keys.allSatisfy({ Self.geometry.contains($0) || Self.presentation.contains($0) }) else { return nil }
        for declaration in (attributes["style"] ?? "").split(separator: ";") {
            let pair = declaration.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard pair.count == 2, Self.presentation.contains(pair[0]) else { return nil }
            styles[pair[0]] = pair[1]
        }
        for (key, value) in styles {
            if value == "inherit" {
                if key == "opacity" { opacity = parent.opacity }
                continue
            }
            switch key {
            case "fill", "stroke":
                let color = value == "none" ? nil : svgColor(value)
                guard color != nil || value == "none" else { return nil }
                if key == "fill" { fill = color } else { stroke = color }
            case "fill-opacity", "stroke-opacity", "opacity", "stroke-width", "stroke-miterlimit":
                guard let number = svgLength(value), number >= 0 else { return nil }
                switch key {
                case "fill-opacity": fillOpacity = min(1, number)
                case "stroke-opacity": strokeOpacity = min(1, number)
                case "opacity": opacity = min(1, number)
                case "stroke-width": strokeWidth = number
                default: miter = max(1, number)
                }
            case "fill-rule":
                guard value == "nonzero" || value == "evenodd" else { return nil }
                evenOdd = value == "evenodd"
            case "stroke-linecap":
                guard let lineCap = ["butt": CGLineCap.butt, "round": .round, "square": .square][value] else { return nil }
                cap = lineCap
            case "stroke-linejoin":
                guard let lineJoin = ["miter": CGLineJoin.miter, "round": .round, "bevel": .bevel][value] else { return nil }
                join = lineJoin
            default: return nil
            }
        }
    }

    func paint(_ path: CGPath, in context: CGContext) {
        if opacity != 1 {
            context.setAlpha(opacity)
            context.beginTransparencyLayer(auxiliaryInfo: nil)
        }
        if let fill, let color = fill.copy(alpha: fill.alpha * fillOpacity) {
            context.setFillColor(color)
            context.addPath(path)
            context.fillPath(using: evenOdd ? .evenOdd : .winding)
        }
        if strokeWidth > 0, let stroke, let color = stroke.copy(alpha: stroke.alpha * strokeOpacity) {
            context.setStrokeColor(color)
            context.setLineWidth(strokeWidth)
            context.setLineCap(cap)
            context.setLineJoin(join)
            context.setMiterLimit(miter)
            context.addPath(path)
            context.strokePath()
        }
        if opacity != 1 { context.endTransparencyLayer() }
    }
}

private func svgColor(_ raw: String) -> CGColor? {
    var value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if value == "transparent" { return CGColor(gray: 0, alpha: 0) }
    let names = [
        "black": "#000", "white": "#fff", "red": "#f00", "green": "#008000", "blue": "#00f",
        "gray": "#808080", "grey": "#808080", "yellow": "#ff0", "orange": "#ffa500", "purple": "#800080",
        "lime": "#0f0", "cyan": "#0ff", "magenta": "#f0f", "currentcolor": "#000",
    ]
    value = names[value] ?? value
    if value.hasPrefix("#") {
        var hex = value.dropFirst().map(String.init)
        if [3, 4].contains(hex.count) { hex = hex.flatMap { [$0, $0] } }
        guard [6, 8].contains(hex.count) else { return nil }
        if hex.count == 6 { hex += ["f", "f"] }
        let components = stride(from: 0, to: 8, by: 2).compactMap { index in
            UInt8(hex[index] + hex[index + 1], radix: 16).map { CGFloat($0) / 255 }
        }
        guard components.count == 4 else { return nil }
        return CGColor(red: components[0], green: components[1], blue: components[2], alpha: components[3])
    }
    if value.hasPrefix("rgb("), value.hasSuffix(")") {
        var scanner = SVGNumbers(String(value.dropFirst(4).dropLast()))
        if let values = scanner.list(limit: 3), values.count == 3 {
            return CGColor(red: min(255, max(0, values[0])) / 255,
                           green: min(255, max(0, values[1])) / 255,
                           blue: min(255, max(0, values[2])) / 255, alpha: 1)
        }
    }
    return nil
}
