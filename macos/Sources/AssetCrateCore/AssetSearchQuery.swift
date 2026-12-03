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
    let compiled: CompiledSearchQuery

    public var isEmpty: Bool { clauses.isEmpty }

    public init(raw: String, clauses: [Clause]) {
        self.raw = raw
        self.clauses = clauses
        self.compiled = CompiledSearchQuery(clauses: clauses)
    }

    public static func == (lhs: AssetSearchQuery, rhs: AssetSearchQuery) -> Bool {
        lhs.raw == rhs.raw && lhs.clauses == rhs.clauses
    }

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
        compiled.matches(asset, assignedAssetIDs: assignedAssetIDs)
    }

    func matches(_ asset: LibraryAsset, assetIndex: Int, assignedAssetIDs: Set<String>,
                 textIndex: LibraryIndexCache.SearchTextIndex?) -> Bool {
        compiled.matches(asset, assetIndex: assetIndex, assignedAssetIDs: assignedAssetIDs, textIndex: textIndex)
    }

    var needsAssignmentSet: Bool { compiled.needsAssignmentSet }
    var needsSearchText: Bool { compiled.needsSearchText }
}

struct CompiledSearchQuery: Sendable {
    enum CompiledPredicate: Sendable {
        case text(CompiledTextPattern)
        case tag(String)
        case mediaKind(AssetMediaKind)
        case format(String)
        case rating(AssetSearchQuery.Comparison, Int)
        case favorite(Bool)
        case versions(AssetSearchQuery.Comparison, Int)
        case width(AssetSearchQuery.Comparison, Int)
        case height(AssetSearchQuery.Comparison, Int)
        case size(AssetSearchQuery.Comparison, Int64)
        case unassigned(Bool)
        case prompt(CompiledTextPattern)
        case model(CompiledTextPattern)

        var cost: Int {
            switch self {
            case .favorite, .rating, .mediaKind, .width, .height, .size, .versions, .unassigned: return 0
            case .format: return 1
            case .tag: return 2
            case .model: return 3
            case .prompt: return 4
            case .text: return 5
            }
        }
    }

    struct CompiledClause: Sendable {
        let negated: Bool
        let predicate: CompiledPredicate
    }

    let clauses: [CompiledClause]
    let needsAssignmentSet: Bool
    let needsSearchText: Bool

    init(clauses: [AssetSearchQuery.Clause]) {
        var needsAssigned = false
        var needsText = false
        var built: [CompiledClause] = []
        built.reserveCapacity(clauses.count)

        for clause in clauses {
            let compiledPredicate: CompiledPredicate
            switch clause.predicate {
            case .text(let needle):
                needsText = true
                compiledPredicate = .text(CompiledTextPattern(needle))
            case .tag(let tag):
                needsText = true
                compiledPredicate = .tag(foldNormalizedLower(tag))
            case .mediaKind(let kind):
                compiledPredicate = .mediaKind(kind)
            case .format(let expected):
                needsText = true
                compiledPredicate = .format(expected)
            case .rating(let op, let value):
                compiledPredicate = .rating(op, value)
            case .favorite(let expected):
                compiledPredicate = .favorite(expected)
            case .versions(let op, let value):
                compiledPredicate = .versions(op, value)
            case .width(let op, let value):
                compiledPredicate = .width(op, value)
            case .height(let op, let value):
                compiledPredicate = .height(op, value)
            case .size(let op, let value):
                compiledPredicate = .size(op, value)
            case .unassigned(let expected):
                needsAssigned = true
                compiledPredicate = .unassigned(expected)
            case .prompt(let needle):
                needsText = true
                compiledPredicate = .prompt(CompiledTextPattern(needle))
            case .model(let needle):
                needsText = true
                compiledPredicate = .model(CompiledTextPattern(needle))
            }
            built.append(CompiledClause(negated: clause.negated, predicate: compiledPredicate))
        }

        // Order cheapest predicates first for fastest short-circuit rejection (AND semantics are commutative).
        if built.count > 1 {
            built.sort { $0.predicate.cost < $1.predicate.cost }
        }
        self.clauses = built
        self.needsAssignmentSet = needsAssigned
        self.needsSearchText = needsText
    }

    var isEmpty: Bool { clauses.isEmpty }

    func matches(_ asset: LibraryAsset, assignedAssetIDs: Set<String>) -> Bool {
        guard !clauses.isEmpty else { return true }
        var searchable: String?
        var foldedTags: [String]?

        func searchableText() -> String {
            if let searchable { return searchable }
            let computed = foldNormalizedLower(([asset.name, asset.notes] + asset.tags + [asset.generation?.searchableText ?? ""]).joined(separator: " "))
            searchable = computed
            return computed
        }

        func assetTags() -> [String] {
            if let foldedTags { return foldedTags }
            let computed = asset.tags.map { foldNormalizedLower($0) }
            foldedTags = computed
            return computed
        }

        for clause in clauses {
            let matched: Bool
            switch clause.predicate {
            case .text(let pattern):
                matched = searchableText().contains(pattern.folded)
            case .tag(let foldedTag):
                matched = assetTags().contains(foldedTag)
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
            case .prompt(let pattern):
                let hay = foldNormalizedLower([asset.generation?.prompt, asset.generation?.negativePrompt].compactMap { $0 }.joined(separator: " "))
                matched = !hay.isEmpty && hay.contains(pattern.folded)
            case .model(let pattern):
                let hay = foldNormalizedLower(asset.generation?.model ?? "")
                matched = !hay.isEmpty && hay.contains(pattern.folded)
            }
            if clause.negated ? matched : !matched { return false }
        }
        return true
    }

    func matches(_ asset: LibraryAsset, assetIndex: Int, assignedAssetIDs: Set<String>,
                 textIndex: LibraryIndexCache.SearchTextIndex?) -> Bool {
        guard !clauses.isEmpty else { return true }
        for clause in clauses {
            let matched: Bool
            switch clause.predicate {
            case .favorite(let expected):
                matched = asset.favorite == expected
            case .rating(let op, let value):
                matched = op.evaluate(Int64(asset.rating), Int64(value))
            case .mediaKind(let kind):
                matched = asset.mediaKind == kind
            case .width(let op, let value):
                matched = op.evaluate(Int64(asset.width), Int64(value))
            case .height(let op, let value):
                matched = op.evaluate(Int64(asset.height), Int64(value))
            case .size(let op, let value):
                matched = op.evaluate(asset.size, value)
            case .versions(let op, let value):
                matched = op.evaluate(Int64(asset.versionCount), Int64(value))
            case .unassigned(let expected):
                matched = (!assignedAssetIDs.contains(asset.id)) == expected
            case .format(let expected):
                if let textIndex {
                    matched = textIndex.normalizedFormats[assetIndex] == expected
                } else {
                    matched = normalizedAssetFormat(for: asset) == expected
                }
            case .tag(let foldedTag):
                if let textIndex {
                    matched = textIndex.foldedTags[assetIndex].contains(foldedTag)
                } else {
                    matched = asset.tags.contains { foldNormalizedLower($0) == foldedTag }
                }
            case .model(let pattern):
                if let textIndex {
                    if let entry = textIndex.foldedModels[assetIndex] {
                        matched = utf8BytesContains(entry.utf8, multiScalarHaystack: entry.multiScalar, pattern: pattern)
                    } else {
                        matched = false
                    }
                } else {
                    let hay = foldNormalizedLower(asset.generation?.model ?? "")
                    matched = !hay.isEmpty && hay.contains(pattern.folded)
                }
            case .prompt(let pattern):
                if let textIndex {
                    if let entry = textIndex.foldedPrompts[assetIndex] {
                        matched = utf8BytesContains(entry.utf8, multiScalarHaystack: entry.multiScalar, pattern: pattern)
                    } else {
                        matched = false
                    }
                } else {
                    let hay = foldNormalizedLower([asset.generation?.prompt, asset.generation?.negativePrompt].compactMap { $0 }.joined(separator: " "))
                    matched = !hay.isEmpty && hay.contains(pattern.folded)
                }
            case .text(let pattern):
                if let textIndex {
                    let slice = textIndex.searchableSlices[assetIndex]
                    matched = textIndex.searchableArena.withUnsafeBufferPointer { buf in
                        guard let base = buf.baseAddress else { return false }
                        return utf8ArenaContains(base: base + slice.start, length: slice.length,
                                                 multiScalarHaystack: slice.multiScalar, pattern: pattern)
                    }
                } else {
                    let hay = foldNormalizedLower(([asset.name, asset.notes] + asset.tags + [asset.generation?.searchableText ?? ""]).joined(separator: " "))
                    matched = hay.contains(pattern.folded)
                }
            }
            if clause.negated ? matched : !matched { return false }
        }
        return true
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

func normalizedAssetFormat(for asset: LibraryAsset) -> String? {
    if let dot = asset.name.lastIndex(of: "."), dot != asset.name.startIndex {
        let afterDot = asset.name.index(after: dot)
        if afterDot < asset.name.endIndex {
            return canonicalSyncExtension(String(asset.name[afterDot...]))
        }
    }
    let mime = asset.mimeType.lowercased()
    if let match = AssetMedia.registry.formats.first(where: { $0.value == mime })?.key {
        return canonicalSyncExtension(match)
    }
    return nil
}
