import Darwin
import Foundation

public enum ResourceManifestFormat: String, Codable, CaseIterable, Sendable {
    case json, typescript, swift

    var suffix: String { self == .typescript ? "ts" : rawValue }
}

public struct ProjectSyncRequest: Codable, Sendable {
    public let projectId: String
    public let categoryId: String?
    public let destination: String
    public let includeShared: Bool
    public let manifest: ResourceManifestFormat?

    public init(projectId: String, categoryId: String? = nil, destination: String, includeShared: Bool = true,
                manifest: ResourceManifestFormat? = nil) {
        self.projectId = projectId
        self.categoryId = categoryId
        self.destination = destination
        self.includeShared = includeShared
        self.manifest = manifest
    }
}

public struct ProjectSyncResult: Codable, Sendable {
    public struct Resource: Codable, Sendable {
        public let assetId: String
        public let name: String
        public let path: String
        public let mimeType: String
        public let sha256: String
    }

    public fileprivate(set) var resources: [Resource] = []
    public fileprivate(set) var copied = 0
    public fileprivate(set) var reused = 0
    public fileprivate(set) var problems: [String] = []
    public fileprivate(set) var manifestPath: String?
}

extension LibraryStore {
    public static func syncProject(_ request: ProjectSyncRequest, in location: URL) throws -> ProjectSyncResult {
        let library = try open(location)
        guard let project = library.projects.first(where: { $0.id == request.projectId }),
              let requestedRoot = absoluteFileURL(request.destination), let root = canonicalFileURL(requestedRoot) else {
            throw ImportError.invalidTarget
        }
        try requireDirectory(root, create: false)
        let categories = Dictionary(uniqueKeysWithValues: library.categories.map { ($0.id, $0) })
        let scopePath = try deliveryPath(project, categoryID: request.categoryId, categories: categories)
        let projectRoot = root.appendingPathComponent(scopePath[0], isDirectory: true)
        let profile = library.indexURL.deletingLastPathComponent()
        guard !root.pathComponents.contains(".git"), !overlaps(projectRoot, library.vaultURL),
              !overlaps(projectRoot, profile.appendingPathComponent("thumbnails")),
              !overlaps(projectRoot, library.indexURL) else { throw MutationError.unsafeDirectory }
        let scope: LibraryScope = request.categoryId.map { .category(project.id, $0) } ?? .project(project.id)
        let candidates = library.matching(scope, query: "").filter {
            $0.reviewStatus == AssetReview.approved.rawValue && (request.includeShared || !$0.shared)
        }.sorted { $0.id < $1.id }
        let assignments = Dictionary(uniqueKeysWithValues: library.memberships.filter { $0.projectID == project.id }
            .map { ($0.assetID, $0) })

        var result = ProjectSyncResult()
        var usedPaths = Set<String>()
        for asset in candidates {
            do {
                guard let source = library.originalURL(for: asset) else { throw CocoaError(.fileNoSuchFile) }
                let path = try deliveryPath(project, categoryID: assignments[asset.id]?.categoryID, categories: categories)
                let directory = try makeDeliveryDirectory(path, in: root)
                let hash = try sha256(source)
                let placement = try syncFile(source, name: filename(asset.name), hash: hash, into: directory, usedPaths: &usedPaths)
                result.resources.append(.init(assetId: asset.id, name: asset.name,
                                              path: relativePath(placement.target, to: root), mimeType: asset.mimeType, sha256: hash))
                if placement.copied { result.copied += 1 }
                else { result.reused += 1 }
            } catch {
                result.problems.append("\(asset.name) · \(error.localizedDescription)")
            }
        }

        if let format = request.manifest {
            let directory = try makeDeliveryDirectory(scopePath, in: root)
            let manifest = ResourceManifest(projectId: project.id, categoryId: request.categoryId, assets: result.resources)
            let output = try writeManifest(manifest, format: format, in: directory)
            result.manifestPath = relativePath(output, to: root)
        }
        return result
    }
}

private func relativePath(_ item: URL, to root: URL) -> String {
    String(item.path.dropFirst(root.path == "/" ? 1 : root.path.count + 1))
}

private func overlaps(_ a: URL, _ b: URL) -> Bool {
    let lhs = a.path.precomposedStringWithCanonicalMapping.lowercased()
    let rhs = b.path.precomposedStringWithCanonicalMapping.lowercased()
    return lhs == rhs || lhs.hasPrefix(rhs + "/") || rhs.hasPrefix(lhs + "/")
}

private func syncFile(_ source: URL, name: String, hash: String, into directory: URL,
                      usedPaths: inout Set<String>) throws -> (target: URL, copied: Bool) {
    let stem = (name as NSString).deletingPathExtension
    let extensionName = (name as NSString).pathExtension
    let staged = directory.appendingPathComponent(".assetcrate-sync-\(newIdentifier())")
    var prepared = false
    defer { try? removeStagedFile(staged) }
    for number in 0..<10_000 {
        let suffix = number == 0 ? "" : " (\(number))"
        var boundedStem = stem
        let ending = suffix + (extensionName.isEmpty ? "" : "." + extensionName)
        while (boundedStem + ending).utf8.count > 255, !boundedStem.isEmpty { boundedStem.removeLast() }
        let target = directory.appendingPathComponent(boundedStem + ending)
        let key = target.path.precomposedStringWithCanonicalMapping.lowercased()
        guard !usedPaths.contains(key) else { continue }
        if let info = try statIfPresent(target) {
            if isType(info, S_IFREG), canonicalFileURL(target)?.path == target.path, (try? sha256(target)) == hash {
                usedPaths.insert(key)
                return (target, false)
            }
            continue
        }
        if !prepared {
            try FileManager.default.copyItem(at: source, to: staged)
            guard try sha256(staged) == hash else { throw ImportError.sourceChanged }
            prepared = true
        }
        if link(staged.path, target.path) == 0 {
            usedPaths.insert(key)
            return (target, true)
        }
        if errno != EEXIST { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
    throw CocoaError(.fileWriteFileExists)
}

private struct ResourceManifest: Codable {
    let projectId: String
    let categoryId: String?
    let assets: [ProjectSyncResult.Resource]
    var generatedBy = "AssetCrate"

    var ownership: String {
        let scope = projectId + "/" + (categoryId ?? "")
        return "// AssetCrate resource manifest " + Data(scope.utf8).base64EncodedString() + "\n"
    }
}

private func writeManifest(_ manifest: ResourceManifest, format: ResourceManifestFormat, in directory: URL) throws -> URL {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    let content: Data
    switch format {
    case .json:
        content = try encoder.encode(manifest) + Data("\n".utf8)
    case .typescript:
        let records = String(decoding: try encoder.encode(manifest.assets), as: UTF8.self)
        content = Data((manifest.ownership + "export const assetCrateResources = \(records) as const;\n").utf8)
    case .swift:
        let records = manifest.assets.map { "        \($0.assetId.debugDescription): \($0.path.debugDescription)," }
            .joined(separator: "\n")
        let paths = records.isEmpty ? "[:]" : "[\n\(records)\n    ]"
        content = Data((manifest.ownership + """
            enum AssetCrateResources {
                static let paths: [String: String] = \(paths)
            }

            """).utf8)
    }
    for number in 0..<10_000 {
        let suffix = number == 0 ? "" : "-\(number)"
        let output = directory.appendingPathComponent("assetcrate-assets\(suffix).\(format.suffix)")
        if let info = try statIfPresent(output) {
            guard isType(info, S_IFREG), info.st_size <= 32 * 1024 * 1024, canonicalFileURL(output)?.path == output.path
            else { continue }
            let existing = try Data(contentsOf: output)
            let owned: Bool
            if format == .json {
                let old = try? JSONDecoder().decode(ResourceManifest.self, from: existing)
                owned = old?.generatedBy == manifest.generatedBy && old?.projectId == manifest.projectId
                    && old?.categoryId == manifest.categoryId
            } else {
                owned = existing.starts(with: manifest.ownership.utf8)
            }
            guard owned else { continue }
            if existing != content { try content.write(to: output, options: .atomic) }
            return output
        }
        do {
            try content.write(to: output, options: .withoutOverwriting)
            return output
        } catch let error as CocoaError where error.code == .fileWriteFileExists {
            continue
        }
    }
    throw CocoaError(.fileWriteFileExists)
}
