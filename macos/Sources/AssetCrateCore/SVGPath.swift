import CoreGraphics
import Foundation

struct SVGNumbers {
    private let bytes: [UInt8]
    private var offset = 0

    init(_ text: String) { bytes = Array(text.utf8) }

    var end: Bool {
        var copy = self
        copy.separators()
        return copy.peek == nil
    }

    mutating func letter() -> UInt8? {
        separators()
        guard let byte = peek, Self.isLetter(byte) else { return nil }
        offset += 1
        return byte
    }

    mutating func word() -> String? {
        separators()
        let start = offset
        while let byte = peek, Self.isLetter(byte) { offset += 1 }
        return offset == start ? nil : String(decoding: bytes[start..<offset], as: UTF8.self)
    }

    mutating func take(_ byte: UInt8) -> Bool {
        separators()
        guard peek == byte else { return false }
        offset += 1
        return true
    }

    mutating func flag() -> Bool? {
        separators()
        guard let byte = peek, byte == 48 || byte == 49 else { return nil }
        offset += 1
        return byte == 49
    }

    mutating func number() -> CGFloat? {
        separators()
        let start = offset
        if peek == 43 || peek == 45 { offset += 1 }
        let integral = digits()
        var fraction = 0
        if peek == 46 {
            offset += 1
            fraction = digits()
        }
        guard integral + fraction > 0 else { offset = start; return nil }
        if peek == 69 || peek == 101 {
            let exponent = offset
            offset += 1
            if peek == 43 || peek == 45 { offset += 1 }
            if digits() == 0 { offset = exponent }
        }
        guard let value = Double(String(decoding: bytes[start..<offset], as: UTF8.self)), value.isFinite,
              abs(value) <= 1_000_000_000 else { offset = start; return nil }
        return CGFloat(value)
    }

    mutating func list(limit: Int) -> [CGFloat]? {
        var values: [CGFloat] = []
        while !end {
            guard values.count < limit, let value = number() else { return nil }
            values.append(value)
        }
        return values
    }

    private var peek: UInt8? { offset < bytes.count ? bytes[offset] : nil }

    private mutating func digits() -> Int {
        let start = offset
        while let byte = peek, (48...57).contains(byte) { offset += 1 }
        return offset - start
    }

    private mutating func separators() {
        while let byte = peek, byte == 44 || byte == 32 || (9...13).contains(byte) { offset += 1 }
    }

    private static func isLetter(_ byte: UInt8) -> Bool {
        (65...90).contains(byte) || (97...122).contains(byte)
    }
}

func parseSVGPath(_ text: String) -> CGPath? {
    var input = SVGNumbers(text)
    let path = CGMutablePath()
    var current = CGPoint.zero
    var start = CGPoint.zero
    var control = CGPoint.zero
    var previous: UInt8 = 0
    var command: UInt8 = 0
    var count = 0

    while !input.end {
        count += 1
        guard count <= 20_000 else { return nil }
        if let next = input.letter() { command = next }
        let upper = command & 0xDF
        let relative = command != upper
        if path.isEmpty && upper != 77 { return nil }

        func readPoint() -> CGPoint? {
            guard let x = input.number(), let y = input.number() else { return nil }
            return CGPoint(x: relative ? current.x + x : x, y: relative ? current.y + y : y)
        }

        func reflected() -> CGPoint {
            CGPoint(x: 2 * current.x - control.x, y: 2 * current.y - control.y)
        }

        switch upper {
        case 77: // M
            guard let point = readPoint() else { return nil }
            current = point
            start = point
            path.move(to: point)
            command = relative ? 108 : 76
        case 76: // L
            guard let point = readPoint() else { return nil }
            current = point
            path.addLine(to: point)
        case 72: // H
            guard let x = input.number() else { return nil }
            current.x = relative ? current.x + x : x
            path.addLine(to: current)
        case 86: // V
            guard let y = input.number() else { return nil }
            current.y = relative ? current.y + y : y
            path.addLine(to: current)
        case 67: // C
            guard let first = readPoint(), let second = readPoint(), let end = readPoint() else { return nil }
            path.addCurve(to: end, control1: first, control2: second)
            current = end
            control = second
        case 83: // S
            guard let second = readPoint(), let end = readPoint() else { return nil }
            path.addCurve(to: end, control1: previous == 67 || previous == 83 ? reflected() : current, control2: second)
            current = end
            control = second
        case 81: // Q
            guard let point = readPoint(), let end = readPoint() else { return nil }
            path.addQuadCurve(to: end, control: point)
            current = end
            control = point
        case 84: // T
            guard let end = readPoint() else { return nil }
            let point = previous == 81 || previous == 84 ? reflected() : current
            path.addQuadCurve(to: end, control: point)
            current = end
            control = point
        case 65: // A
            guard let xRadius = input.number(), let yRadius = input.number(), let angle = input.number(),
                  let large = input.flag(), let sweep = input.flag(), let end = readPoint() else { return nil }
            addSVGArc(path, from: current, to: end, xRadius: abs(xRadius), yRadius: abs(yRadius),
                      angle: angle * .pi / 180, large: large, sweep: sweep)
            current = end
        case 90: // Z
            path.closeSubpath()
            current = start
            command = 0
        default: return nil
        }
        previous = upper
    }
    return path
}

private func addSVGArc(_ path: CGMutablePath, from: CGPoint, to: CGPoint, xRadius: CGFloat, yRadius: CGFloat,
                       angle: CGFloat, large: Bool, sweep: Bool) {
    if from == to { return }
    guard min(xRadius, yRadius) > 0.000_001 else { path.addLine(to: to); return }

    // Convert SVG's endpoint parameters to the center and angles of a unit circle.
    let cosine = cos(angle)
    let sine = sin(angle)
    let halfX = (from.x - to.x) / 2
    let halfY = (from.y - to.y) / 2
    let rotatedX = cosine * halfX + sine * halfY
    let rotatedY = -sine * halfX + cosine * halfY
    let stretch = max(1, hypot(rotatedX / xRadius, rotatedY / yRadius))
    let rx = xRadius * stretch
    let ry = yRadius * stretch
    let u = rotatedX / rx
    let v = rotatedY / ry
    let squaredLength = u * u + v * v
    guard squaredLength > 0 else { path.addLine(to: to); return }
    let coefficient = (large == sweep ? -1.0 : 1.0) * sqrt(max(0, 1 / squaredLength - 1))
    let centerX = coefficient * v * rx
    let centerY = -coefficient * u * ry
    let translationX = cosine * centerX - sine * centerY + (from.x + to.x) / 2
    let translationY = sine * centerX + cosine * centerY + (from.y + to.y) / 2
    let start = atan2((rotatedY - centerY) / ry, (rotatedX - centerX) / rx)
    let end = atan2((-rotatedY - centerY) / ry, (-rotatedX - centerX) / rx)
    let transform = CGAffineTransform(a: cosine * rx, b: sine * rx, c: -sine * ry, d: cosine * ry,
                                      tx: translationX, ty: translationY)
    path.addArc(center: .zero, radius: 1, startAngle: start, endAngle: end, clockwise: !sweep, transform: transform)
}
