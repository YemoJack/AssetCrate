import Foundation

public enum ProjectSyncLayout: String, CaseIterable, Codable, Equatable, Sendable {
    case projectTree
    case categoryTree
    case flat
}

public enum ProjectSyncNaming: String, CaseIterable, Codable, Equatable, Sendable {
    case preserve
    case kebabCase
    case snakeCase
    case lowerASCII
}

public struct ProjectSyncFilters: Codable, Equatable, Sendable {
    public var includeTags: [String]
    public var excludeTags: [String]
    public var mediaKinds: [AssetMediaKind]
    public var includeFormats: [String]
    public var excludeFormats: [String]
    public var favoritesOnly: Bool
    public var minRating: Int

    public init(includeTags: [String] = [], excludeTags: [String] = [], mediaKinds: [AssetMediaKind] = [],
                includeFormats: [String] = [], excludeFormats: [String] = [], favoritesOnly: Bool = false,
                minRating: Int = 0) {
        self.includeTags = includeTags
        self.excludeTags = excludeTags
        self.mediaKinds = mediaKinds
        self.includeFormats = includeFormats
        self.excludeFormats = excludeFormats
        self.favoritesOnly = favoritesOnly
        self.minRating = minRating
    }

    private enum CodingKeys: String, CodingKey {
        case includeTags, excludeTags, mediaKinds, includeFormats, excludeFormats, favoritesOnly, minRating
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        includeTags = try container.decodeIfPresent([String].self, forKey: .includeTags) ?? []
        excludeTags = try container.decodeIfPresent([String].self, forKey: .excludeTags) ?? []
        mediaKinds = try container.decodeIfPresent([AssetMediaKind].self, forKey: .mediaKinds) ?? []
        includeFormats = try container.decodeIfPresent([String].self, forKey: .includeFormats) ?? []
        excludeFormats = try container.decodeIfPresent([String].self, forKey: .excludeFormats) ?? []
        favoritesOnly = try container.decodeIfPresent(Bool.self, forKey: .favoritesOnly) ?? false
        minRating = try container.decodeIfPresent(Int.self, forKey: .minRating) ?? 0
    }

    public var isEmpty: Bool {
        let clean = normalized()
        return clean.includeTags.isEmpty && clean.excludeTags.isEmpty && clean.mediaKinds.isEmpty
            && clean.includeFormats.isEmpty && clean.excludeFormats.isEmpty && !clean.favoritesOnly && clean.minRating == 0
    }

    public func normalized() -> ProjectSyncFilters {
        var uniqueKinds: [AssetMediaKind] = []
        for kind in mediaKinds where !uniqueKinds.contains(kind) { uniqueKinds.append(kind) }
        return ProjectSyncFilters(
            includeTags: normalizedFilterTags(includeTags),
            excludeTags: normalizedFilterTags(excludeTags),
            mediaKinds: uniqueKinds,
            includeFormats: normalizedFilterFormats(includeFormats),
            excludeFormats: normalizedFilterFormats(excludeFormats),
            favoritesOnly: favoritesOnly,
            minRating: min(5, max(0, minRating))
        )
    }

    public func matches(_ asset: LibraryAsset) -> Bool {
        let clean = normalized()
        if clean.favoritesOnly, !asset.favorite { return false }
        if clean.minRating > 0, asset.rating < clean.minRating { return false }
        if !clean.mediaKinds.isEmpty, !clean.mediaKinds.contains(asset.mediaKind) { return false }

        let assetTags = Set(asset.tags.map(foldedFilterKey))
        if !clean.includeTags.isEmpty {
            let required = clean.includeTags.map(foldedFilterKey)
            guard required.allSatisfy(assetTags.contains) else { return false }
        }
        if !clean.excludeTags.isEmpty {
            let excluded = clean.excludeTags.map(foldedFilterKey)
            guard !excluded.contains(where: assetTags.contains) else { return false }
        }

        if !clean.includeFormats.isEmpty || !clean.excludeFormats.isEmpty {
            let format = canonicalFormatExtension(for: asset)
            if !clean.includeFormats.isEmpty {
                guard let format, clean.includeFormats.contains(format) else { return false }
            }
            if !clean.excludeFormats.isEmpty, let format, clean.excludeFormats.contains(format) {
                return false
            }
        }
        return true
    }
}

public struct ProjectSyncTarget: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let projectId: String
    public let categoryId: String?
    public var name: String
    public var destination: String
    public var manifest: ResourceManifestFormat?
    public var filters: ProjectSyncFilters
    public var layout: ProjectSyncLayout
    public var naming: ProjectSyncNaming
    public var transform: ProjectSyncTransform
    public let updatedAt: Int64

    public init(id: String, projectId: String, categoryId: String?, name: String, destination: String,
                manifest: ResourceManifestFormat?, filters: ProjectSyncFilters = .init(),
                layout: ProjectSyncLayout = .projectTree, naming: ProjectSyncNaming = .preserve,
                transform: ProjectSyncTransform = .init(), updatedAt: Int64) {
        self.id = id
        self.projectId = projectId
        self.categoryId = categoryId
        self.name = name
        self.destination = destination
        self.manifest = manifest
        self.filters = filters.normalized()
        self.layout = layout
        self.naming = naming
        self.transform = transform.normalized()
        self.updatedAt = updatedAt
    }

    public func request(mode: ProjectSyncMode? = nil) -> ProjectSyncRequest {
        ProjectSyncRequest(
            projectId: projectId,
            categoryId: categoryId,
            destination: destination,
            manifest: manifest,
            mode: mode,
            targetId: id,
            targetName: name,
            filters: filters.isEmpty ? nil : filters,
            layout: layout == .projectTree ? nil : layout,
            naming: naming == .preserve ? nil : naming,
            transform: transform.isIdentity ? nil : transform
        )
    }
}

public struct ProjectSyncTargetInput: Equatable, Sendable {
    public var id: String?
    public var projectId: String
    public var categoryId: String?
    public var name: String?
    public var destination: String
    public var manifest: ResourceManifestFormat?
    public var filters: ProjectSyncFilters
    public var layout: ProjectSyncLayout
    public var naming: ProjectSyncNaming
    public var transform: ProjectSyncTransform

    public init(id: String? = nil, projectId: String, categoryId: String? = nil, name: String? = nil,
                destination: String, manifest: ResourceManifestFormat? = nil,
                filters: ProjectSyncFilters = .init(), layout: ProjectSyncLayout = .projectTree,
                naming: ProjectSyncNaming = .preserve, transform: ProjectSyncTransform = .init()) {
        self.id = id
        self.projectId = projectId
        self.categoryId = categoryId
        self.name = name
        self.destination = destination
        self.manifest = manifest
        self.filters = filters
        self.layout = layout
        self.naming = naming
        self.transform = transform
    }
}

struct SyncLayoutConfiguration: Codable, Equatable, Sendable {
    var layout: ProjectSyncLayout = .projectTree
    var naming: ProjectSyncNaming = .preserve

    private enum CodingKeys: String, CodingKey { case layout, naming }

    init(layout: ProjectSyncLayout = .projectTree, naming: ProjectSyncNaming = .preserve) {
        self.layout = layout
        self.naming = naming
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        layout = try container.decodeIfPresent(ProjectSyncLayout.self, forKey: .layout) ?? .projectTree
        naming = try container.decodeIfPresent(ProjectSyncNaming.self, forKey: .naming) ?? .preserve
    }
}

func syncPathSignature(layout: ProjectSyncLayout, naming: ProjectSyncNaming) -> String {
    if layout == .projectTree && naming == .preserve { return "" }
    return "v1:\(layout.rawValue):\(naming.rawValue)"
}

func defaultSyncTargetName(for destination: String) -> String {
    let name = URL(fileURLWithPath: destination).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
    return name.isEmpty || name == "/" ? "默认目标" : name
}

func normalizedSyncTargetName(_ name: String?, fallback destination: String) -> String {
    let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return trimmed.isEmpty ? defaultSyncTargetName(for: destination) : trimmed
}

func formattedSyncFilename(_ rawName: String, naming: ProjectSyncNaming, outputExtension: String? = nil) -> String {
    let sanitized = filename(rawName)
    let (rawStem, rawExtension) = splitFilenameParts(sanitized)
    let chosenExtension = outputExtension ?? rawExtension
    if naming == .preserve {
        guard outputExtension != nil else { return sanitized }
        let candidate = rawStem + (chosenExtension.isEmpty ? "" : "." + chosenExtension)
        return filename(candidate)
    }
    let normalizedExtension = normalizedFilenameExtension(chosenExtension, asciiOnly: naming == .lowerASCII)
    let separator = naming == .snakeCase ? "_" : "-"
    let stem = normalizeFilenameStem(rawStem, separator: separator, asciiOnly: naming == .lowerASCII)
    let candidate = stem + (normalizedExtension.isEmpty ? "" : "." + normalizedExtension)
    return filename(candidate)
}

func numberedSyncFilename(_ name: String, number: Int, naming: ProjectSyncNaming = .preserve,
                          variantSuffix: String = "") -> String {
    let (stemPart, extensionName) = splitFilenameParts(name)
    var stem = stemPart
    let suffix: String
    if number == 0 {
        suffix = ""
    } else {
        switch naming {
        case .preserve: suffix = " (\(number))"
        case .kebabCase, .lowerASCII: suffix = "-\(number)"
        case .snakeCase: suffix = "_\(number)"
        }
    }
    let ending = suffix + variantSuffix + (extensionName.isEmpty ? "" : "." + extensionName)
    while (stem + ending).utf8.count > 255, !stem.isEmpty { stem.removeLast() }
    return stem + ending
}

func pathRuleFromSignature(_ signature: String) -> (layout: ProjectSyncLayout, naming: ProjectSyncNaming) {
    if signature.isEmpty { return (.projectTree, .preserve) }
    let parts = signature.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
    if parts.count >= 3, parts[0] == "v1",
       let layout = ProjectSyncLayout(rawValue: parts[1]),
       let naming = ProjectSyncNaming(rawValue: parts[2]) {
        return (layout, naming)
    }
    if parts.count >= 4, parts[0] == "v2",
       let layout = ProjectSyncLayout(rawValue: parts[2]),
       let naming = ProjectSyncNaming(rawValue: parts[3]) {
        return (layout, naming)
    }
    return (.projectTree, .preserve)
}

func canonicalSyncExtension(_ ext: String) -> String {
    canonicalFormatName(ext)
}

private func splitFilenameParts(_ name: String) -> (stem: String, extensionName: String) {
    guard let dot = name.lastIndex(of: "."), dot != name.startIndex else {
        return (name, "")
    }
    let stem = String(name[..<dot])
    let ext = String(name[name.index(after: dot)...])
    return (stem, ext)
}

private func normalizedFilenameExtension(_ ext: String, asciiOnly: Bool) -> String {
    let lowered = ext.lowercased()
    if asciiOnly {
        return String(lowered.unicodeScalars.filter { ($0.value >= 97 && $0.value <= 122) || ($0.value >= 48 && $0.value <= 57) })
    }
    return String(lowered.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
}

private func normalizeFilenameStem(_ stem: String, separator: String, asciiOnly: Bool) -> String {
    var prepared = stem
    if asciiOnly {
        prepared = prepared.applyingTransform(.toLatin, reverse: false) ?? prepared
        prepared = prepared.applyingTransform(.stripDiacritics, reverse: false) ?? prepared
    }
    let scalars = Array(prepared.unicodeScalars)
    var tokens: [String] = []
    var current = ""

    func isTokenScalar(_ scalar: UnicodeScalar) -> Bool {
        if asciiOnly {
            return (scalar.value >= 65 && scalar.value <= 90)
                || (scalar.value >= 97 && scalar.value <= 122)
                || (scalar.value >= 48 && scalar.value <= 57)
        }
        return CharacterSet.alphanumerics.contains(scalar)
    }

    func flush() {
        if !current.isEmpty {
            tokens.append(current.lowercased())
            current = ""
        }
    }

    for index in scalars.indices {
        let scalar = scalars[index]
        guard isTokenScalar(scalar) else {
            flush()
            continue
        }
        if !current.isEmpty, CharacterSet.uppercaseLetters.contains(scalar) {
            let previous = scalars[index - 1]
            let nextIsLower = index + 1 < scalars.count && CharacterSet.lowercaseLetters.contains(scalars[index + 1])
            if CharacterSet.lowercaseLetters.contains(previous)
                || (CharacterSet.uppercaseLetters.contains(previous) && nextIsLower) {
                flush()
            }
        }
        current.unicodeScalars.append(scalar)
    }
    flush()

    let joined = tokens.joined(separator: separator)
    let fallback = joined.isEmpty ? "asset" : joined
    if fallback.range(of: #"^(con|prn|aux|nul|com[1-9]|lpt[1-9])$"#, options: [.regularExpression, .caseInsensitive]) != nil {
        return "_" + fallback
    }
    return fallback
}

private func foldedFilterKey(_ value: String) -> String {
    value.precomposedStringWithCanonicalMapping.lowercased()
}

private func normalizedFilterTags(_ tags: [String]) -> [String] {
    var seen: Set<String> = []
    var result: [String] = []
    for raw in tags {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { continue }
        let key = foldedFilterKey(trimmed)
        if seen.insert(key).inserted { result.append(trimmed) }
    }
    return result
}

private func canonicalFormatName(_ value: String) -> String {
    var cleaned = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    while cleaned.hasPrefix(".") { cleaned.removeFirst() }
    switch cleaned {
    case "jpeg": return "jpg"
    case "tif": return "tiff"
    case "aif": return "aiff"
    default: return cleaned
    }
}

private func normalizedFilterFormats(_ formats: [String]) -> [String] {
    var seen: Set<String> = []
    var result: [String] = []
    for raw in formats {
        let cleaned = canonicalFormatName(raw)
        guard !cleaned.isEmpty else { continue }
        if seen.insert(cleaned).inserted { result.append(cleaned) }
    }
    return result
}

private func canonicalFormatExtension(for asset: LibraryAsset) -> String? {
    let ext = (asset.name as NSString).pathExtension
    if !ext.isEmpty { return canonicalFormatName(ext) }
    let mime = asset.mimeType.lowercased()
    if let match = AssetMedia.registry.formats.first(where: { $0.value == mime })?.key {
        return canonicalFormatName(match)
    }
    return nil
}
