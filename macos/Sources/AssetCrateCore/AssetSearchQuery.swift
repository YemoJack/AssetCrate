import Foundation

public struct AssetSearchQuery: Equatable, Sendable {
    public enum Comparison: Equatable, Sendable {
        case equal, greaterThan, greaterThanOrEqual, lessThan, lessThanOrEqual

        func evaluate(_ lhs: Int64, _ rhs: Int64) -> Bool {
            switch self {
            case .equal: lhs == rhs
            case .greaterThan: lhs > rhs
            case .greaterThanOrEqual: lhs >= rhs
            case .lessThan: lhs < rhs
            case .lessThanOrEqual: lhs <= rhs
            }
        }
    }

    public enum Predicate: Equatable, Sendable {
        case text(String)
        case tag(String)
        case mediaKind(AssetMediaKind)
        case format(String)
        case rating(Comparison, Int)
        case favorite(Bool)
        case versions(Comparison, Int)
        case width(Comparison, Int)
        case height(Comparison, Int)
        case size(Comparison, Int64)
        case unassigned(Bool)
        case prompt(String)
        case model(String)
    }

    public struct Clause: Equatable, Sendable {
        public let negated: Bool
        public let predicate: Predicate
    }

    public let raw: String
    public let clauses: [Clause]

    public var isEmpty: Bool { clauses.isEmpty }

    public static func parse(_ raw: String) -> AssetSearchQuery {
        let tokens = tokenizeSearchInput(raw)
        var clauses: [Clause] = []
        for token in tokens {
            guard !token.raw.isEmpty else { continue }
            if let structured = parseStructuredClause(token) {
                clauses.append(structured)
            } else {
                let text = token.negated ? token.body : token.raw
                if !text.isEmpty {
                    clauses.append(Clause(negated: token.negated, predicate: .text(text)))
                }
            }
        }
        return AssetSearchQuery(raw: raw, clauses: clauses)
    }

    public func matches(_ asset: LibraryAsset, assignedAssetIDs: Set<String>) -> Bool {
        guard !clauses.isEmpty else { return true }
        var searchable: String?
        var foldedTags: Set<String>?

        func searchableText() -> String {
            if let searchable { return searchable }
            let computed = ([asset.name, asset.notes] + asset.tags + [asset.generation?.searchableText ?? ""])
                .joined(separator: " ")
                .precomposedStringWithCanonicalMapping
                .lowercased()
            searchable = computed
            return computed
        }

        func assetTags() -> Set<String> {
            if let foldedTags { return foldedTags }
            let computed = Set(asset.tags.map { $0.precomposedStringWithCanonicalMapping.lowercased() })
            foldedTags = computed
            return computed
        }

        for clause in clauses {
            let matched: Bool
            switch clause.predicate {
            case .text(let needle):
                matched = searchableText().contains(needle.precomposedStringWithCanonicalMapping.lowercased())
            case .tag(let tag):
                matched = assetTags().contains(tag.precomposedStringWithCanonicalMapping.lowercased())
            case .mediaKind(let kind):
                matched = asset.mediaKind == kind
            case .format(let expected):
                matched = normalizedAssetFormat(for: asset) == expected
            case .rating(let op, let value):
                matched = op.evaluate(Int64(asset.rating), Int64(value))
            case .favorite(let expected):
                matched = asset.favorite == expected
            case .versions(let op, let value):
                matched = op.evaluate(Int64(asset.versionCount), Int64(value))
            case .width(let op, let value):
                matched = op.evaluate(Int64(asset.width), Int64(value))
            case .height(let op, let value):
                matched = op.evaluate(Int64(asset.height), Int64(value))
            case .size(let op, let value):
                matched = op.evaluate(asset.size, value)
            case .unassigned(let expected):
                matched = (!assignedAssetIDs.contains(asset.id)) == expected
            case .prompt(let needle):
                let hay = [asset.generation?.prompt, asset.generation?.negativePrompt]
                    .compactMap { $0 }
                    .joined(separator: " ")
                    .precomposedStringWithCanonicalMapping
                    .lowercased()
                matched = !hay.isEmpty && hay.contains(needle.precomposedStringWithCanonicalMapping.lowercased())
            case .model(let needle):
                let hay = (asset.generation?.model ?? "").precomposedStringWithCanonicalMapping.lowercased()
                matched = !hay.isEmpty && hay.contains(needle.precomposedStringWithCanonicalMapping.lowercased())
            }
            if clause.negated ? matched : !matched { return false }
        }
        return true
    }

    var needsAssignmentSet: Bool {
        clauses.contains {
            if case .unassigned = $0.predicate { return true }
            return false
        }
    }
}

private struct SearchToken {
    let raw: String
    let negated: Bool
    let body: String
    let wasQuoted: Bool
}

private func tokenizeSearchInput(_ input: String) -> [SearchToken] {
    var tokens: [SearchToken] = []
    var index = input.startIndex
    let end = input.endIndex

    while index < end {
        while index < end, input[index].isWhitespace { index = input.index(after: index) }
        guard index < end else { break }

        var negated = false
        let tokenStart = index
        if input[index] == "-" {
            let next = input.index(after: index)
            if next < end && !input[next].isWhitespace {
                negated = true
                index = next
            }
        }

        var body = ""
        var wasQuoted = false
        while index < end && !input[index].isWhitespace {
            let ch = input[index]
            if ch == "\"" {
                wasQuoted = true
                index = input.index(after: index)
                while index < end && input[index] != "\"" {
                    body.append(input[index])
                    index = input.index(after: index)
                }
                if index < end && input[index] == "\"" {
                    index = input.index(after: index)
                }
            } else {
                body.append(ch)
                index = input.index(after: index)
            }
        }

        let raw = String(input[tokenStart..<index])
        tokens.append(SearchToken(raw: raw, negated: negated, body: body, wasQuoted: wasQuoted))
    }
    return tokens
}

private func parseStructuredClause(_ token: SearchToken) -> AssetSearchQuery.Clause? {
    guard let colon = token.body.firstIndex(of: ":") else { return nil }
    let key = String(token.body[..<colon]).lowercased()
    let value = String(token.body[token.body.index(after: colon)...]).trimmingCharacters(in: .whitespacesAndNewlines)
    guard !key.isEmpty, !value.isEmpty else { return nil }

    switch key {
    case "tag":
        return .init(negated: token.negated, predicate: .tag(value))
    case "kind", "type":
        guard let kind = parseMediaKind(value) else { return nil }
        return .init(negated: token.negated, predicate: .mediaKind(kind))
    case "format", "ext":
        let normalized = canonicalSyncExtension(value)
        guard !normalized.isEmpty else { return nil }
        return .init(negated: token.negated, predicate: .format(normalized))
    case "rating":
        guard let (op, number) = parseComparisonInt(value), (0...5).contains(number) else { return nil }
        return .init(negated: token.negated, predicate: .rating(op, number))
    case "is":
        switch value.lowercased() {
        case "favorite", "fav", "starred":
            return .init(negated: token.negated, predicate: .favorite(true))
        case "unassigned":
            return .init(negated: token.negated, predicate: .unassigned(true))
        default:
            return nil
        }
    case "favorite", "fav":
        guard let flag = parseBool(value) else { return nil }
        return .init(negated: token.negated, predicate: .favorite(flag))
    case "has":
        switch value.lowercased() {
        case "versions", "version", "history":
            return .init(negated: token.negated, predicate: .versions(.greaterThanOrEqual, 2))
        default:
            return nil
        }
    case "versions", "version":
        guard let (op, number) = parseComparisonInt(value), number >= 0 else { return nil }
        return .init(negated: token.negated, predicate: .versions(op, number))
    case "width", "w":
        guard let (op, number) = parseComparisonInt(value), number >= 0 else { return nil }
        return .init(negated: token.negated, predicate: .width(op, number))
    case "height", "h":
        guard let (op, number) = parseComparisonInt(value), number >= 0 else { return nil }
        return .init(negated: token.negated, predicate: .height(op, number))
    case "size":
        guard let (op, bytes) = parseComparisonBytes(value) else { return nil }
        return .init(negated: token.negated, predicate: .size(op, bytes))
    case "unassigned":
        guard let flag = parseBool(value) else { return nil }
        return .init(negated: token.negated, predicate: .unassigned(flag))
    case "prompt":
        return .init(negated: token.negated, predicate: .prompt(value))
    case "model":
        return .init(negated: token.negated, predicate: .model(value))
    default:
        return nil
    }
}

private func parseMediaKind(_ raw: String) -> AssetMediaKind? {
    switch raw.lowercased() {
    case "image", "img", "图片": return .image
    case "audio", "音频": return .audio
    case "video", "视频": return .video
    case "model", "3d", "模型": return .model
    case "document", "doc", "pdf", "文档": return .document
    case "font", "字体": return .font
    default: return nil
    }
}

private func parseBool(_ raw: String) -> Bool? {
    switch raw.lowercased() {
    case "true", "1", "yes", "y": return true
    case "false", "0", "no", "n": return false
    default: return nil
    }
}

private func splitComparison(_ raw: String) -> (AssetSearchQuery.Comparison, String) {
    if raw.hasPrefix(">=") { return (.greaterThanOrEqual, String(raw.dropFirst(2))) }
    if raw.hasPrefix("<=") { return (.lessThanOrEqual, String(raw.dropFirst(2))) }
    if raw.hasPrefix(">") { return (.greaterThan, String(raw.dropFirst(1))) }
    if raw.hasPrefix("<") { return (.lessThan, String(raw.dropFirst(1))) }
    if raw.hasPrefix("=") { return (.equal, String(raw.dropFirst(1))) }
    return (.equal, raw)
}

private func parseComparisonInt(_ raw: String) -> (AssetSearchQuery.Comparison, Int)? {
    let (op, rest) = splitComparison(raw)
    guard let value = Int(rest) else { return nil }
    return (op, value)
}

private func parseComparisonBytes(_ raw: String) -> (AssetSearchQuery.Comparison, Int64)? {
    let (op, rest) = splitComparison(raw.lowercased())
    guard !rest.isEmpty else { return nil }
    let multiplier: Double
    let numeric: String
    if rest.hasSuffix("gb") {
        multiplier = 1024 * 1024 * 1024
        numeric = String(rest.dropLast(2))
    } else if rest.hasSuffix("mb") {
        multiplier = 1024 * 1024
        numeric = String(rest.dropLast(2))
    } else if rest.hasSuffix("kb") {
        multiplier = 1024
        numeric = String(rest.dropLast(2))
    } else if rest.hasSuffix("b") {
        multiplier = 1
        numeric = String(rest.dropLast(1))
    } else {
        multiplier = 1
        numeric = rest
    }
    guard let value = Double(numeric), value.isFinite, value >= 0 else { return nil }
    let bytes = value * multiplier
    guard bytes <= Double(Int64.max) else { return nil }
    return (op, Int64(bytes.rounded()))
}

private func normalizedAssetFormat(for asset: LibraryAsset) -> String? {
    let ext = (asset.name as NSString).pathExtension
    if !ext.isEmpty { return canonicalSyncExtension(ext) }
    let mime = asset.mimeType.lowercased()
    if let match = AssetMedia.registry.formats.first(where: { $0.value == mime })?.key {
        return canonicalSyncExtension(match)
    }
    return nil
}
