import Darwin
import Foundation

public enum ResourceManifestFormat: String, Codable, CaseIterable, Sendable {
    case json, typescript, swift

    var suffix: String { self == .typescript ? "ts" : rawValue }
}

public enum ProjectSyncMode: String, Codable, Sendable {
    case preview, incremental
}

public struct ProjectSyncRequest: Codable, Equatable, Sendable {
    public let projectId: String
    public let categoryId: String?
    public let destination: String
    public let manifest: ResourceManifestFormat?
    public let mode: ProjectSyncMode?
    public let targetId: String?
    public let targetName: String?
    public let filters: ProjectSyncFilters?
    public let layout: ProjectSyncLayout?
    public let naming: ProjectSyncNaming?
    public let transform: ProjectSyncTransform?

    public init(projectId: String, categoryId: String? = nil, destination: String,
                manifest: ResourceManifestFormat? = nil, mode: ProjectSyncMode? = nil,
                targetId: String? = nil, targetName: String? = nil,
                filters: ProjectSyncFilters? = nil, layout: ProjectSyncLayout? = nil,
                naming: ProjectSyncNaming? = nil, transform: ProjectSyncTransform? = nil) {
        self.projectId = projectId
        self.categoryId = categoryId
        self.destination = destination
        self.manifest = manifest
        self.mode = mode
        self.targetId = targetId
        self.targetName = targetName
        self.filters = filters?.normalized()
        self.layout = layout
        self.naming = naming
        self.transform = transform?.normalized()
    }

    private enum CodingKeys: String, CodingKey {
        case projectId, categoryId, destination, manifest, mode, targetId, targetName, filters, layout, naming, transform
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        projectId = try container.decode(String.self, forKey: .projectId)
        categoryId = try container.decodeIfPresent(String.self, forKey: .categoryId)
        targetId = try container.decodeIfPresent(String.self, forKey: .targetId)
        destination = try container.decodeIfPresent(String.self, forKey: .destination) ?? ""
        manifest = try container.decodeIfPresent(ResourceManifestFormat.self, forKey: .manifest)
        mode = try container.decodeIfPresent(ProjectSyncMode.self, forKey: .mode)
        targetName = try container.decodeIfPresent(String.self, forKey: .targetName)
        filters = try container.decodeIfPresent(ProjectSyncFilters.self, forKey: .filters)?.normalized()
        layout = try container.decodeIfPresent(ProjectSyncLayout.self, forKey: .layout)
        naming = try container.decodeIfPresent(ProjectSyncNaming.self, forKey: .naming)
        transform = try container.decodeIfPresent(ProjectSyncTransform.self, forKey: .transform)?.normalized()
    }

    public var effectiveFilters: ProjectSyncFilters { (filters ?? .init()).normalized() }
    public var effectiveLayout: ProjectSyncLayout { layout ?? .projectTree }
    public var effectiveNaming: ProjectSyncNaming { naming ?? .preserve }
    public var effectiveTransform: ProjectSyncTransform { (transform ?? .init()).normalized() }
    var pathSignature: String { syncPathSignature(layout: effectiveLayout, naming: effectiveNaming) }
}

public struct ProjectSyncResult: Codable, Sendable {
    public struct Resource: Codable, Equatable, Sendable {
        public let assetId: String
        public let name: String
        public let path: String
        public let mimeType: String
        public let sha256: String
        public let version: Int?
        public let sourceSha256: String?
        public let width: Int?
        public let height: Int?
        public let variant: String?

        public init(assetId: String, name: String, path: String, mimeType: String, sha256: String,
                    version: Int?, sourceSha256: String? = nil, width: Int? = nil, height: Int? = nil,
                    variant: String? = nil) {
            self.assetId = assetId
            self.name = name
            self.path = path
            self.mimeType = mimeType
            self.sha256 = sha256
            self.version = version
            self.sourceSha256 = sourceSha256
            self.width = width
            self.height = height
            self.variant = variant
        }
    }

    public fileprivate(set) var resources: [Resource] = []
    public fileprivate(set) var copied = 0
    public fileprivate(set) var reused = 0
    public fileprivate(set) var problems: [String] = []
    public fileprivate(set) var manifestPath: String?
}

extension LibraryStore {
    public static func syncProject(_ request: ProjectSyncRequest, in location: URL) throws -> ProjectSyncResult {
        let index = try existingIndex(location)
        let (library, resolved) = try reader(index).read { db in
            (try snapshot(db: db, index: index), try resolveProjectSyncRequest(request, db: db))
        }
        let context = try ProjectSyncContext(resolved, library: library)
        return try withProjectSyncDestination(context.root) { identity in
            guard identity == context.rootIdentity else { throw ProjectSyncError.changed }
            var result = ProjectSyncResult()
            var usedPaths = Set<String>()
            for asset in context.candidates {
                do {
                    let source = try confirmedSyncSource(asset, in: library)
                    let directory = try makeDeliveryDirectory(context.folder(for: asset), in: context.root)
                    let variants = SyncImageTransformer.planVariants(for: asset, sourceURL: source.url,
                                                                     transform: context.request.effectiveTransform)
                    for variant in variants {
                        let baseName = context.filename(for: asset, outputExtension: variant.outputExtension)
                        if variant.mode == .transformed {
                            let rendered = try SyncImageTransformer.render(asset: asset, sourceURL: source.url,
                                                                           variant: variant,
                                                                           transform: context.request.effectiveTransform)
                            let placement = try syncData(rendered.data, hash: rendered.sha256, name: baseName,
                                                         naming: context.request.effectiveNaming,
                                                         variantSuffix: variant.filenameSuffix,
                                                         into: directory, usedPaths: &usedPaths)
                            result.resources.append(.init(
                                assetId: asset.id, name: asset.name,
                                path: relativePath(placement.target, to: context.root),
                                mimeType: rendered.mimeType, sha256: rendered.sha256, version: asset.currentVersion,
                                sourceSha256: source.hash, width: rendered.width, height: rendered.height,
                                variant: variant.variantKey.isEmpty ? nil : variant.variantKey
                            ))
                            if placement.copied { result.copied += 1 } else { result.reused += 1 }
                        } else {
                            let placement = try syncFile(source, name: baseName,
                                                         naming: context.request.effectiveNaming,
                                                         into: directory, usedPaths: &usedPaths)
                            result.resources.append(.init(
                                assetId: asset.id, name: asset.name,
                                path: relativePath(placement.target, to: context.root),
                                mimeType: asset.mimeType, sha256: source.hash, version: asset.currentVersion,
                                sourceSha256: nil,
                                width: asset.width > 0 ? asset.width : nil,
                                height: asset.height > 0 ? asset.height : nil,
                                variant: nil
                            ))
                            if placement.copied { result.copied += 1 } else { result.reused += 1 }
                        }
                    }
                } catch {
                    result.problems.append("\(asset.name) · \(error.localizedDescription)")
                }
            }
            result.manifestPath = try context.writeManifest(for: result.resources)
            return result
        }
    }
}

struct ProjectSyncContext {
    let request: ProjectSyncRequest
    let library: LibrarySnapshot
    let root: URL
    let rootIdentity: String
    let scopePath: [String]
    let scopeAssetIDs: Set<String>
    let candidates: [LibraryAsset]

    private let project: LibraryProject
    private let categories: [String: LibraryCategory]
    private let assignments: [String: LibraryMembership]

    init(_ request: ProjectSyncRequest, library: LibrarySnapshot) throws {
        guard let project = library.projects.first(where: { $0.id == request.projectId }),
              request.categoryId != "" else { throw ImportError.invalidTarget }
        guard !request.destination.isEmpty,
              let requestedRoot = absoluteFileURL(request.destination),
              let root = canonicalFileURL(requestedRoot)
        else { throw ProjectSyncError.destinationUnavailable }
        try requireDirectory(root, create: false)
        guard let info = try statIfPresent(root), isType(info, S_IFDIR) else { throw MutationError.unsafeDirectory }

        let filters = request.effectiveFilters
        let layout = request.effectiveLayout
        let naming = request.effectiveNaming
        let transform = request.effectiveTransform
        self.request = ProjectSyncRequest(
            projectId: request.projectId,
            categoryId: request.categoryId,
            destination: root.path,
            manifest: request.manifest,
            mode: request.mode,
            targetId: request.targetId,
            targetName: request.targetName,
            filters: filters.isEmpty ? nil : filters,
            layout: layout == .projectTree ? nil : layout,
            naming: naming == .preserve ? nil : naming,
            transform: transform.isIdentity ? nil : transform
        )
        self.library = library
        self.root = root
        rootIdentity = directoryIdentity(info)
        self.project = project
        categories = Dictionary(uniqueKeysWithValues: library.categories.map { ($0.id, $0) })
        let fullScopePath = try deliveryPath(project, categoryID: request.categoryId, categories: categories)
        switch layout {
        case .projectTree: scopePath = fullScopePath
        case .categoryTree: scopePath = Array(fullScopePath.dropFirst())
        case .flat: scopePath = []
        }
        let scope: LibraryScope = request.categoryId.map { .category(project.id, $0) } ?? .project(project.id)
        let scoped = library.matching(scope, query: "").sorted { $0.id < $1.id }
        scopeAssetIDs = Set(scoped.map(\.id))
        candidates = filters.isEmpty ? scoped : scoped.filter { filters.matches($0) }
        assignments = Dictionary(uniqueKeysWithValues: library.memberships.filter { $0.projectID == project.id }
            .map { ($0.assetID, $0) })
        try checkPath(scopePath)
    }

    func folder(for asset: LibraryAsset) throws -> [String] {
        switch request.effectiveLayout {
        case .projectTree:
            return try deliveryPath(project, categoryID: assignments[asset.id]?.categoryID, categories: categories)
        case .categoryTree:
            return Array(try deliveryPath(project, categoryID: assignments[asset.id]?.categoryID, categories: categories).dropFirst())
        case .flat:
            return []
        }
    }

    func filename(for asset: LibraryAsset, outputExtension: String? = nil) -> String {
        formattedSyncFilename(asset.name, naming: request.effectiveNaming, outputExtension: outputExtension)
    }

    func checkPath(_ components: [String]) throws {
        guard components.allSatisfy(safeChild),
              !(root.pathComponents + components).contains(where: { $0.lowercased() == ".git" })
        else { throw MutationError.unsafeDirectory }
        let profile = library.indexURL.deletingLastPathComponent()
        let protected = [library.vaultURL, profile.appendingPathComponent("thumbnails"),
                         profile.appendingPathComponent(LibraryWriteLease.filename),
                         library.indexURL, URL(fileURLWithPath: library.indexURL.path + "-wal"),
                         URL(fileURLWithPath: library.indexURL.path + "-shm")]
        let target: URL
        if let first = components.first {
            target = root.appendingPathComponent(first, isDirectory: components.count > 1)
        } else {
            target = root
        }
        guard !protected.contains(where: { overlaps(target, $0) }) else { throw MutationError.unsafeDirectory }
    }

    func checkRoot() throws {
        try requireDirectory(root, create: false)
        guard let info = try statIfPresent(root), directoryIdentity(info) == rootIdentity else {
            throw ProjectSyncError.changed
        }
    }

    func writeManifest(for resources: [ProjectSyncResult.Resource]) throws -> String? {
        guard let format = request.manifest else { return nil }
        try checkRoot()
        let directory = try makeDeliveryDirectory(scopePath, in: root)
        let manifest = ResourceManifest(projectId: request.projectId, categoryId: request.categoryId, assets: resources)
        let output = try writeResourceManifest(manifest, format: format, in: directory)
        return relativePath(output, to: root)
    }
}

enum ProjectSyncError: LocalizedError {
    case busy, changed, destinationUnavailable, duplicateTargetDestination, libraryRecovery, originalChanged, retained(URL)

    var errorDescription: String? {
        switch self {
        case .busy: "该目标目录正在同步，请稍后重试。"
        case .changed: "素材、目标文件或交付记录已变化，请刷新预览后重试。"
        case .destinationUnavailable: "目标目录无法访问，请重新选择目标目录。"
        case .duplicateTargetDestination: "当前范围内已有使用该目标目录的交付目标。"
        case .libraryRecovery: "素材库有待恢复的原件更新，请在 AssetCrate 中重新打开素材库。"
        case .originalChanged: "原件内容与索引不一致，请先在 AssetCrate 中重新读取原件。"
        case .retained(let url): "目标在替换时又发生变化，原工程文件保存在 \(url.path)。"
        }
    }
}

func withProjectSyncDestination<T>(_ root: URL, _ operation: (String) throws -> T) throws -> T {
    let fd = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer { Darwin.close(fd) }
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
        let code = errno
        if code == EWOULDBLOCK { throw ProjectSyncError.busy }
        throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
    var info = stat()
    guard fstat(fd, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    return try operation(directoryIdentity(info))
}

private func directoryIdentity(_ info: stat) -> String { "\(info.st_dev):\(info.st_ino):\(info.st_birthtimespec.tv_sec):\(info.st_birthtimespec.tv_nsec)" }

func relativePath(_ item: URL, to root: URL) -> String {
    String(item.path.dropFirst(root.path == "/" ? 1 : root.path.count + 1))
}

private func overlaps(_ a: URL, _ b: URL) -> Bool {
    let lhs = a.path.precomposedStringWithCanonicalMapping.lowercased()
    let rhs = b.path.precomposedStringWithCanonicalMapping.lowercased()
    return lhs == rhs || lhs.hasPrefix(rhs + "/") || rhs.hasPrefix(lhs + "/")
}

private func syncFile(_ source: SyncFileContents, name: String, naming: ProjectSyncNaming,
                      into directory: URL, usedPaths: inout Set<String>) throws -> (target: URL, copied: Bool) {
    let staged = directory.appendingPathComponent(".assetcrate-sync-\(newIdentifier())")
    var prepared = false
    defer { try? removeStagedFile(staged) }
    for number in 0..<10_000 {
        let target = directory.appendingPathComponent(numberedSyncFilename(name, number: number, naming: naming))
        let key = target.path.precomposedStringWithCanonicalMapping.lowercased()
        guard !usedPaths.contains(key) else { continue }
        if let info = try statIfPresent(target) {
            if isType(info, S_IFREG), canonicalFileURL(target)?.path == target.path, (try? sha256(target)) == source.hash {
                usedPaths.insert(key)
                return (target, false)
            }
            continue
        }
        if !prepared {
            try copyWorkingFile(source.url, to: staged)
            guard try sha256(staged) == source.hash, try source.state.matches(source.url) else { throw ImportError.sourceChanged }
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

private func syncData(_ data: Data, hash: String, name: String, naming: ProjectSyncNaming,
                      variantSuffix: String, into directory: URL,
                      usedPaths: inout Set<String>) throws -> (target: URL, copied: Bool) {
    let staged = directory.appendingPathComponent(".assetcrate-sync-\(newIdentifier())")
    var prepared = false
    defer { try? removeStagedFile(staged) }
    for number in 0..<10_000 {
        let target = directory.appendingPathComponent(numberedSyncFilename(name, number: number, naming: naming,
                                                                           variantSuffix: variantSuffix))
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
            try data.write(to: staged, options: .withoutOverwriting)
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

private func writeResourceManifest(_ manifest: ResourceManifest, format: ResourceManifestFormat, in directory: URL) throws -> URL {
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
        let records = manifest.assets.map { resource -> String in
            let key = resource.variant.map { "\(resource.assetId)\($0)" } ?? resource.assetId
            return "        \(key.debugDescription): \(resource.path.debugDescription),"
        }
            .joined(separator: "\n")
        let paths = records.isEmpty ? "[:]" : "[\n\(records)\n    ]"
        let entryLines = manifest.assets.map { resource -> String in
            let sourceHash = resource.sourceSha256.map(\.debugDescription) ?? "nil"
            let version = resource.version.map(String.init) ?? "nil"
            let width = resource.width.map(String.init) ?? "nil"
            let height = resource.height.map(String.init) ?? "nil"
            let variant = resource.variant.map(\.debugDescription) ?? "nil"
            return "        Entry(assetId: \(resource.assetId.debugDescription), path: \(resource.path.debugDescription), mimeType: \(resource.mimeType.debugDescription), sha256: \(resource.sha256.debugDescription), sourceSha256: \(sourceHash), version: \(version), width: \(width), height: \(height), variant: \(variant)),"
        }
            .joined(separator: "\n")
        let entries = entryLines.isEmpty ? "[]" : "[\n\(entryLines)\n    ]"
        content = Data((manifest.ownership + """
            enum AssetCrateResources {
                struct Entry {
                    let assetId: String
                    let path: String
                    let mimeType: String
                    let sha256: String
                    let sourceSha256: String?
                    let version: Int?
                    let width: Int?
                    let height: Int?
                    let variant: String?
                }
                static let paths: [String: String] = \(paths)
                static let entries: [Entry] = \(entries)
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
