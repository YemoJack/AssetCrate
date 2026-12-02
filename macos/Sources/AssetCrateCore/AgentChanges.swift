import Darwin
import Foundation
import GRDB

public struct AgentChangeRequest: Decodable, Sendable {
    public let assetIds: [String]
    public let addTags: [String]?
    public let tags: [String]?
    public let reviewStatus: AssetReview?
    public let favorite: Bool?
    public let rating: Int?
    public let notes: String?
    public let placement: Placement?

    public struct Placement: Decodable, Sendable {
        public let projectId: String
        public let categoryId: String?

        public init(projectId: String, categoryId: String? = nil) {
            self.projectId = projectId
            self.categoryId = categoryId
        }
    }

    public init(assetIds: [String], addTags: [String]? = nil, tags: [String]? = nil,
                reviewStatus: AssetReview? = nil, favorite: Bool? = nil, rating: Int? = nil,
                notes: String? = nil, placement: Placement? = nil) {
        self.assetIds = assetIds
        self.addTags = addTags
        self.tags = tags
        self.reviewStatus = reviewStatus
        self.favorite = favorite
        self.rating = rating
        self.notes = notes
        self.placement = placement
    }
}

public struct AgentImportRequest: Decodable, Sendable {
    public let files: [String]
    public let placement: AgentChangeRequest.Placement?
    public let tags: [String]?
    public let reviewStatus: AssetReview?
    public let favorite: Bool?
    public let rating: Int?
    public let notes: String?

    public init(files: [String], placement: AgentChangeRequest.Placement? = nil,
                tags: [String]? = nil, reviewStatus: AssetReview? = nil,
                favorite: Bool? = nil, rating: Int? = nil, notes: String? = nil) {
        self.files = files
        self.placement = placement
        self.tags = tags
        self.reviewStatus = reviewStatus
        self.favorite = favorite
        self.rating = rating
        self.notes = notes
    }
}

public struct AgentOriginalUpdateRequest: Decodable, Sendable {
    public let assetId: String
    public let sourcePath: String
    public let note: String?

    public init(assetId: String, sourcePath: String, note: String? = nil) {
        self.assetId = assetId
        self.sourcePath = sourcePath
        self.note = note
    }
}

public struct AgentBatch: Codable, Equatable, Identifiable, Sendable {
    public enum Kind: String, Codable, Equatable, Sendable {
        case metadata
        case importAssets
        case updateOriginal
    }

    public enum Status: String, Codable, Sendable {
        case proposed, approved, applied, undoApproved, undone, rejected
    }

    public struct Fields: Codable, Equatable, Sendable {
        public var tags: [String]?
        public var reviewStatus: String?
        public var favorite: Bool?
        public var rating: Int?
        public var notes: String?

        public init(tags: [String]? = nil, reviewStatus: String? = nil, favorite: Bool? = nil,
                    rating: Int? = nil, notes: String? = nil) {
            self.tags = tags
            self.reviewStatus = reviewStatus
            self.favorite = favorite
            self.rating = rating
            self.notes = notes
        }

        fileprivate func selecting(_ fields: Self) -> Self {
            Self(tags: fields.tags == nil ? nil : tags,
                 reviewStatus: fields.reviewStatus == nil ? nil : reviewStatus,
                 favorite: fields.favorite == nil ? nil : favorite,
                 rating: fields.rating == nil ? nil : rating,
                 notes: fields.notes == nil ? nil : notes)
        }

        fileprivate mutating func removeUnchanged(from current: Self) {
            if tags == current.tags { tags = nil }
            if reviewStatus == current.reviewStatus { reviewStatus = nil }
            if favorite == current.favorite { favorite = nil }
            if rating == current.rating { rating = nil }
            if notes == current.notes { notes = nil }
        }

        fileprivate func write(to assetId: String, db: Database) throws {
            let encodedTags = try tags.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }
            try db.execute(sql: """
                UPDATE assets SET tags_json = COALESCE(?, tags_json), review_status = COALESCE(?, review_status),
                favorite = COALESCE(?, favorite), rating = COALESCE(?, rating),
                notes = COALESCE(?, notes) WHERE id = ?
                """, arguments: [encodedTags, reviewStatus, favorite, rating, notes, assetId])
        }
    }

    public struct Membership: Codable, Equatable, Sendable {
        public let categoryId: String?
        public let addedAt: Int64

        fileprivate static func read(assetId: String, projectId: String, db: Database) throws -> Self? {
            try Row.fetchOne(db, sql: "SELECT category_id, added_at FROM project_assets WHERE asset_id = ? AND project_id = ?",
                             arguments: [assetId, projectId]).map { Self(categoryId: $0["category_id"], addedAt: $0["added_at"]) }
        }
    }

    public struct Entry: Codable, Equatable, Sendable {
        public let assetId: String
        public let name: String
        public let before: Fields
        public let after: Fields
        public let placement: Placement?
        public let affectedProjectIds: [String]?
    }

    public struct Placement: Codable, Equatable, Sendable {
        public let projectId: String
        public let before: Membership?
        public let after: Membership
    }

    public struct ImportPlacement: Codable, Equatable, Sendable {
        public let projectId: String
        public let categoryId: String?
    }

    public struct ImportEntry: Codable, Equatable, Sendable {
        public let sourcePath: String
        public let filename: String
        public let mimeType: String
        public let size: Int64
        public let width: Int
        public let height: Int
        public let durationMs: Int64?
        public let sha256: String
        public let fileIdentity: String
        public let fileModified: String
        public let duplicateAssetId: String?
        public let duplicateAssetName: String?
        public var appliedAssetId: String?
        public var appliedAction: String?
        public var initialSha256: String?
        public var attachedProjectId: String?
    }

    public struct OriginalUpdateEntry: Codable, Equatable, Sendable {
        public let assetId: String
        public let assetName: String
        public let mimeType: String
        public let beforeVersion: Int?
        public let beforeSha256: String
        public let beforeSize: Int64
        public let beforeWidth: Int
        public let beforeHeight: Int
        public let beforeDurationMs: Int64?
        public let sourcePath: String
        public let sourceFilename: String
        public let sourceSha256: String
        public let sourceSize: Int64
        public let sourceWidth: Int
        public let sourceHeight: Int
        public let sourceDurationMs: Int64?
        public let sourceFileIdentity: String
        public let note: String?
        public var baselineVersion: Int?
        public var appliedVersion: Int?
        public var restoredVersion: Int?
    }

    public struct Project: Codable, Equatable, Sendable {
        public let id: String
        public let name: String
    }

    public let id: String
    public let createdAt: Int64
    public let kind: Kind?
    public let entries: [Entry]
    public var imports: [ImportEntry]?
    public let importPlacement: ImportPlacement?
    public let importMetadata: Fields?
    public var originalUpdate: OriginalUpdateEntry?
    public let projects: [Project]
    public let categories: [String: String]
    public fileprivate(set) var status: Status

    public var batchKind: Kind { kind ?? .metadata }

    public var assetCount: Int {
        switch batchKind {
        case .metadata: return entries.count
        case .importAssets: return imports?.count ?? 0
        case .updateOriginal: return originalUpdate == nil ? 0 : 1
        }
    }

    public var isEmpty: Bool { assetCount == 0 }

    public var summaryTitle: String {
        switch batchKind {
        case .metadata: return "\(assetCount) 项素材"
        case .importAssets: return "导入 \(assetCount) 项素材"
        case .updateOriginal: return "更新原件 · \(originalUpdate?.assetName ?? "1 项素材")"
        }
    }

    public func approvalDetails(undo: Bool) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        func json(_ value: Fields) -> String {
            (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        }
        func placementDescription(_ membership: Membership?) -> String {
            guard let membership else { return "未加入" }
            return membership.categoryId.map { categories[$0] ?? $0 } ?? "项目内未分类"
        }
        let projectNames = Dictionary(uniqueKeysWithValues: projects.map { ($0.id, $0.name) })

        switch batchKind {
        case .metadata:
            return entries.map { (entry: Entry) -> String in
                let before = undo ? entry.after : entry.before
                let after = undo ? entry.before : entry.after
                var lines = ["\(entry.name) [\(entry.assetId)]"]
                if before != after { lines.append("\(json(before)) → \(json(after))") }
                if let move = entry.placement {
                    let before = undo ? move.after : move.before
                    let after = undo ? move.before : move.after
                    lines.append("\(projectNames[move.projectId] ?? move.projectId) / "
                        + "\(placementDescription(before)) → \(placementDescription(after))")
                }
                return lines.joined(separator: "\n")
            }.joined(separator: "\n\n")

        case .importAssets:
            var sections: [String] = []
            if let placement = importPlacement {
                let projectName = projectNames[placement.projectId] ?? placement.projectId
                let categoryName = placement.categoryId.map { categories[$0] ?? $0 } ?? "项目内未分类"
                sections.append("目标位置：\(projectName) / \(categoryName)")
            } else {
                sections.append("目标位置：仅托管素材库（不加入项目）")
            }
            if let meta = importMetadata, meta != Fields() {
                sections.append("初始标注：\(json(meta))")
            }
            let items = (imports ?? []).map { (item: ImportEntry) -> String in
                var lines = ["\(item.filename)  (\(item.mimeType) · \(formatBytes(item.size))\(formatDimensions(width: item.width, height: item.height, durationMs: item.durationMs)))"]
                lines.append("源文件：\(item.sourcePath)")
                if undo {
                    switch item.appliedAction {
                    case "imported":
                        lines.append("撤销动作：将新建托管原件移入废纸篓并移除索引记录 [\(item.appliedAssetId ?? "")]")
                    case "linked":
                        let projectName = item.attachedProjectId.map { projectNames[$0] ?? $0 } ?? ""
                        lines.append("撤销动作：移除重复素材 [\(item.appliedAssetId ?? "")] 在 \(projectName) 的项目归属")
                    default:
                        lines.append("撤销动作：无文件或归属改动")
                    }
                } else if let dupId = item.duplicateAssetId {
                    let dupName = item.duplicateAssetName ?? dupId
                    let suffix = importPlacement != nil ? "去重复用并归类，不重复复制文件" : "已存在相同内容，跳过重复复制"
                    lines.append("重复提示：与已有素材 \(dupName) [\(dupId)] SHA-256 相同（\(suffix)）")
                } else {
                    lines.append("导入动作：复制入托管库、生成缩略图与 v1 快照（保留源文件）")
                }
                return lines.joined(separator: "\n")
            }
            sections.append(contentsOf: items)
            return sections.joined(separator: "\n\n")

        case .updateOriginal:
            guard let item = originalUpdate else { return "" }
            let beforeVer = item.beforeVersion.map { "v\($0)" } ?? "基线(v1)"
            let nextVer = item.appliedVersion.map { "v\($0)" } ?? item.beforeVersion.map { "v\($0 + 1)" } ?? "v2"
            var lines: [String] = [
                "目标素材：\(item.assetName) [\(item.assetId)]",
                "格式：\(item.mimeType)",
            ]
            if undo {
                let targetVer = item.baselineVersion ?? item.beforeVersion ?? 1
                lines.append("撤销动作：通过版本恢复从 \(nextVer) 切回 v\(targetVer)（保留完整历史快照与审计记录）")
                lines.append("规格还原：\(formatBytes(item.sourceSize))\(formatDimensions(width: item.sourceWidth, height: item.sourceHeight, durationMs: item.sourceDurationMs)) → \(formatBytes(item.beforeSize))\(formatDimensions(width: item.beforeWidth, height: item.beforeHeight, durationMs: item.beforeDurationMs))")
            } else {
                lines.append("版本变更：\(beforeVer) → \(nextVer)")
                lines.append("体积变化：\(formatBytes(item.beforeSize)) → \(formatBytes(item.sourceSize))")
                let beforeDim = formatDimensions(width: item.beforeWidth, height: item.beforeHeight, durationMs: item.beforeDurationMs)
                let afterDim = formatDimensions(width: item.sourceWidth, height: item.sourceHeight, durationMs: item.sourceDurationMs)
                if !beforeDim.isEmpty || !afterDim.isEmpty {
                    lines.append("规格对比：\(beforeDim.trimmingCharacters(in: .whitespaces)) → \(afterDim.trimmingCharacters(in: .whitespaces))")
                }
                lines.append("SHA-256：\(item.beforeSha256.prefix(12))… → \(item.sourceSha256.prefix(12))…")
                lines.append("新源文件：\(item.sourcePath)")
                if let note = item.note, !note.isEmpty {
                    lines.append("版本备注：\(note)")
                }
            }
            return lines.joined(separator: "\n")
        }
    }
}

enum AgentChangeError: LocalizedError {
    case invalidRequest, invalidDetail(String), noChanges, unknownBatch, retiredBatch, staleReview, approvalRequired, conflict(String)

    var errorDescription: String? {
        switch self {
        case .invalidRequest: return "Invalid AssetCrate proposal. Choose 1–200 assets and valid metadata changes."
        case .invalidDetail(let detail): return "Invalid AssetCrate proposal: \(detail)"
        case .noChanges: return "The requested changes already match the library."
        case .unknownBatch: return "AssetCrate batch not found."
        case .retiredBatch: return "This batch contains only retired changes."
        case .staleReview: return "Batch status changed. Reopen the Agent approvals window."
        case .approvalRequired: return "Open Agent 提案与撤销 in the AssetCrate File menu to review and approve this batch."
        case .conflict(let detail): return "The library changed after this batch was prepared: \(detail). No changes were applied."
        }
    }
}

extension LibraryStore {
    public static func proposeAgentChanges(_ request: AgentChangeRequest, in location: URL) throws -> AgentBatch {
        let ids = Set(request.assetIds)
        guard !ids.isEmpty, request.assetIds.count <= 200, (request.rating.map { (0...5).contains($0) } ?? true),
              request.tags == nil || request.addTags == nil,
              [request.tags, request.addTags].compactMap({ $0 }).allSatisfy({
                  $0.count <= 100 && $0.allSatisfy { $0.utf8.count <= 400 }
              }), request.notes?.utf8.count ?? 0 <= 20_000 else { throw AgentChangeError.invalidRequest }

        return try withWritableIndex(location, mirror: false) { _, queue in
            try queue.write { db in
                try createAgentBatches(db)
                if let destination = request.placement {
                    try checkProject(destination.projectId, active: true, db: db)
                    if let category = destination.categoryId {
                        try checkCategory(category, project: destination.projectId, db: db)
                    }
                }

                let createdAt = nowMilliseconds()
                var entries: [AgentBatch.Entry] = []
                var projectIds = Set<String>()
                var categoryIds = Set<String>()
                for id in ids.sorted() {
                    guard let row = try Row.fetchOne(db, sql: "SELECT * FROM assets WHERE id = ?", arguments: [id])
                    else { throw MutationError.invalidAssets }
                    let asset = LibraryAsset(row: row)
                    let current = agentFields(asset)
                    let proposedTags = request.tags ?? request.addTags.map { asset.tags + $0 }
                    var after = AgentBatch.Fields(tags: proposedTags.map(normalizedAssetTags), reviewStatus: request.reviewStatus?.rawValue,
                                                 favorite: request.favorite, rating: request.rating,
                                                 notes: request.notes)
                    after.removeUnchanged(from: current)
                    var placement: AgentBatch.Placement?
                    if let destination = request.placement {
                        let before = try AgentBatch.Membership.read(assetId: id, projectId: destination.projectId, db: db)
                        if before == nil || before?.categoryId != destination.categoryId {
                            placement = .init(projectId: destination.projectId, before: before,
                                              after: .init(categoryId: destination.categoryId, addedAt: before?.addedAt ?? createdAt))
                            projectIds.insert(destination.projectId)
                            if let category = destination.categoryId { categoryIds.insert(category) }
                            if let category = before?.categoryId { categoryIds.insert(category) }
                        }
                    }
                    let affectedProjects = after != AgentBatch.Fields() ? try agentProjectIds(for: id, db: db) : nil
                    if let affectedProjects { projectIds.formUnion(affectedProjects) }
                    else if placement == nil { continue }
                    entries.append(.init(assetId: id, name: asset.name, before: current.selecting(after), after: after,
                                         placement: placement, affectedProjectIds: affectedProjects))
                }
                guard !entries.isEmpty else { throw AgentChangeError.noChanges }
                let projects = try loadAgentProjects(projectIds, db: db)
                let categories = try loadAgentCategories(categoryIds, db: db)
                let proposal = AgentBatch(id: newIdentifier(), createdAt: createdAt, kind: .metadata, entries: entries,
                                          imports: nil, importPlacement: nil, importMetadata: nil, originalUpdate: nil,
                                          projects: projects, categories: categories, status: .proposed)
                try db.execute(sql: "INSERT INTO assetcrate_agent_batches(id, created_at, proposal, status) VALUES (?, ?, ?, ?)",
                               arguments: [proposal.id, createdAt, try JSONEncoder().encode(proposal), proposal.status.rawValue])
                return proposal
            }
        }
    }

    public static func proposeAgentImport(_ request: AgentImportRequest, in location: URL) async throws -> AgentBatch {
        guard !request.files.isEmpty, request.files.count <= 50 else {
            throw AgentChangeError.invalidDetail("Choose 1–50 local files to import.")
        }
        guard (request.rating.map { (0...5).contains($0) } ?? true),
              (request.tags.map { $0.count <= 100 && $0.allSatisfy { $0.utf8.count <= 400 } } ?? true),
              request.notes?.utf8.count ?? 0 <= 20_000 else {
            throw AgentChangeError.invalidDetail("Invalid initial metadata values.")
        }

        // Prepare and validate every source file outside the write lock.
        let initialSnapshot = try open(location)
        let initialVault = initialSnapshot.vaultURL
        let initialAssets = initialSnapshot.assetsURL
        let initialThumbnails = initialSnapshot.indexURL.deletingLastPathComponent().appendingPathComponent("thumbnails", isDirectory: true)

        var seenPaths = Set<String>()
        var seenHashes = Set<String>()
        var preparedSources: [(url: URL, prepared: PreparedFile)] = []
        for rawPath in request.files {
            let (source, state) = try validateAgentExternalFile(rawPath, vault: initialVault, assets: initialAssets, thumbnails: initialThumbnails)
            guard seenPaths.insert(source.path).inserted else { continue }
            guard let mime = mimeType(for: source) else {
                throw AgentChangeError.invalidDetail("Unsupported asset format: \(source.lastPathComponent)")
            }
            let prepared = try await prepareFile(source, mime: mime, state: state)
            guard seenHashes.insert(prepared.hash).inserted else {
                throw AgentChangeError.invalidDetail("Duplicate file content within the same import batch: \(source.lastPathComponent)")
            }
            preparedSources.append((source, prepared))
        }
        guard !preparedSources.isEmpty else {
            throw AgentChangeError.invalidDetail("Choose 1–50 valid local files to import.")
        }

        let normalizedMeta = AgentBatch.Fields(
            tags: request.tags.map(normalizedAssetTags),
            reviewStatus: request.reviewStatus?.rawValue,
            favorite: request.favorite,
            rating: request.rating,
            notes: request.notes
        )
        let importMetadata: AgentBatch.Fields? = normalizedMeta == AgentBatch.Fields() ? nil : normalizedMeta

        return try withWritableIndex(location, mirror: false) { index, queue in
            let profile = index.deletingLastPathComponent()
            let (vault, assets) = try queue.read { try vaultLocation(db: $0, profile: profile) }
            let thumbnails = profile.appendingPathComponent("thumbnails", isDirectory: true)
            let importer = ManagedImporter(queue: queue, assets: assets, thumbnails: thumbnails)

            return try queue.write { db in
                try createAgentBatches(db)
                var target: ImportTarget?
                var projectIds = Set<String>()
                var categoryIds = Set<String>()
                if let placement = request.placement {
                    try checkProject(placement.projectId, active: true, db: db)
                    if let category = placement.categoryId {
                        try checkCategory(category, project: placement.projectId, db: db)
                        categoryIds.insert(category)
                    }
                    projectIds.insert(placement.projectId)
                    target = try ImportTarget(project: placement.projectId, category: placement.categoryId, db: db)
                }

                var entries: [AgentBatch.ImportEntry] = []
                var hasActionableWork = false
                for (source, prepared) in preparedSources {
                    guard !inside(source, directory: vault), !inside(source, directory: assets), !inside(source, directory: thumbnails) else {
                        throw AgentChangeError.invalidDetail("Source file cannot be inside the managed AssetCrate vault: \(source.lastPathComponent)")
                    }
                    guard let verified = try prepared.state.revalidateSource(source, hash: prepared.hash, verifyHash: true) else {
                        throw ImportError.sourceChanged
                    }
                    let duplicateId = try findDuplicateInDB(hash: prepared.hash, projectId: target?.project, assets: assets, db: db)
                    let duplicateName = try duplicateId.flatMap { id in
                        try String.fetchOne(db, sql: "SELECT name FROM assets WHERE id = ?", arguments: [id])
                    }
                    if let duplicateId {
                        if let placement = request.placement {
                            let existingMembership = try AgentBatch.Membership.read(assetId: duplicateId, projectId: placement.projectId, db: db)
                            if existingMembership == nil { hasActionableWork = true }
                        }
                    } else {
                        hasActionableWork = true
                    }
                    entries.append(.init(
                        sourcePath: source.path,
                        filename: source.lastPathComponent,
                        mimeType: prepared.mime,
                        size: verified.size,
                        width: prepared.media.width,
                        height: prepared.media.height,
                        durationMs: prepared.media.durationMS,
                        sha256: prepared.hash,
                        fileIdentity: verified.identity,
                        fileModified: verified.modification,
                        duplicateAssetId: duplicateId,
                        duplicateAssetName: duplicateName,
                        appliedAssetId: nil,
                        appliedAction: nil,
                        initialSha256: nil,
                        attachedProjectId: nil
                    ))
                }
                _ = importer // ensure vault helper types remain referenced
                guard hasActionableWork else { throw AgentChangeError.noChanges }

                let createdAt = nowMilliseconds()
                let projects = try loadAgentProjects(projectIds, db: db)
                let categories = try loadAgentCategories(categoryIds, db: db)
                let placement = request.placement.map { AgentBatch.ImportPlacement(projectId: $0.projectId, categoryId: $0.categoryId) }
                let proposal = AgentBatch(
                    id: newIdentifier(),
                    createdAt: createdAt,
                    kind: .importAssets,
                    entries: [],
                    imports: entries,
                    importPlacement: placement,
                    importMetadata: importMetadata,
                    originalUpdate: nil,
                    projects: projects,
                    categories: categories,
                    status: .proposed
                )
                try db.execute(sql: "INSERT INTO assetcrate_agent_batches(id, created_at, proposal, status) VALUES (?, ?, ?, ?)",
                               arguments: [proposal.id, createdAt, try JSONEncoder().encode(proposal), proposal.status.rawValue])
                return proposal
            }
        }
    }

    public static func proposeAgentOriginalUpdate(_ request: AgentOriginalUpdateRequest, in location: URL) async throws -> AgentBatch {
        let trimmedNote = request.note?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedNote: String? = (trimmedNote?.isEmpty == false) ? trimmedNote : nil
        guard !request.assetId.isEmpty, (normalizedNote?.utf8.count ?? 0) <= 2_000 else {
            throw AgentChangeError.invalidDetail("Invalid assetId or version note.")
        }

        let initialSnapshot = try open(location)
        let initialThumbnails = initialSnapshot.indexURL.deletingLastPathComponent().appendingPathComponent("thumbnails", isDirectory: true)
        let (source, sourceState) = try validateAgentExternalFile(
            request.sourcePath,
            vault: initialSnapshot.vaultURL,
            assets: initialSnapshot.assetsURL,
            thumbnails: initialThumbnails
        )
        guard let sourceMime = mimeType(for: source) else {
            throw AgentChangeError.invalidDetail("Unsupported asset format: \(source.lastPathComponent)")
        }
        let prepared = try await prepareFile(source, mime: sourceMime, state: sourceState)

        return try withWritableIndex(location, mirror: false) { index, queue in
            let profile = index.deletingLastPathComponent()
            let (vault, assets) = try queue.read { try vaultLocation(db: $0, profile: profile) }
            let thumbnails = profile.appendingPathComponent("thumbnails", isDirectory: true)
            guard !inside(source, directory: vault), !inside(source, directory: assets), !inside(source, directory: thumbnails) else {
                throw AgentChangeError.invalidDetail("Source file cannot be inside the managed AssetCrate vault.")
            }
            guard let verifiedSource = try prepared.state.revalidateSource(source, hash: prepared.hash, verifyHash: true) else {
                throw ImportError.sourceChanged
            }

            let library = try queue.read { try snapshot(db: $0, index: index) }
            guard let asset = library.assets.first(where: { $0.id == request.assetId }) else {
                throw MutationError.invalidAssets
            }
            guard asset.storageMode == "managed" else {
                throw AgentChangeError.invalidDetail("Only managed assets support original updates.")
            }
            guard let original = library.originalURL(for: asset),
                  let currentHash = try verifyManagedOriginalUnmodified(asset, original: original) else {
                throw AgentChangeError.conflict("\(asset.name) 存在未确认的外部改动或原件缺失，请先在原生 App 确认")
            }
            guard sourceMime == asset.mimeType else {
                throw OriginalUpdateError.formatMismatch
            }
            guard prepared.hash != currentHash else {
                throw AgentChangeError.noChanges
            }

            return try queue.write { db in
                try createAgentBatches(db)
                if let duplicateId = try findDuplicateInDB(hash: prepared.hash, projectId: nil, assets: assets, db: db, excluding: asset.id) {
                    let duplicateName = try String.fetchOne(db, sql: "SELECT name FROM assets WHERE id = ?", arguments: [duplicateId]) ?? duplicateId
                    throw AgentChangeError.conflict("新文件内容与库内已有素材重复：\(duplicateName) [\(duplicateId)]")
                }

                let affectedProjectIds = Set(try agentProjectIds(for: asset.id, db: db))
                let projects = try loadAgentProjects(affectedProjectIds, db: db)
                let createdAt = nowMilliseconds()
                let entry = AgentBatch.OriginalUpdateEntry(
                    assetId: asset.id,
                    assetName: asset.name,
                    mimeType: asset.mimeType,
                    beforeVersion: asset.currentVersion,
                    beforeSha256: currentHash,
                    beforeSize: asset.size,
                    beforeWidth: asset.width,
                    beforeHeight: asset.height,
                    beforeDurationMs: asset.durationMS,
                    sourcePath: source.path,
                    sourceFilename: source.lastPathComponent,
                    sourceSha256: prepared.hash,
                    sourceSize: verifiedSource.size,
                    sourceWidth: prepared.media.width,
                    sourceHeight: prepared.media.height,
                    sourceDurationMs: prepared.media.durationMS,
                    sourceFileIdentity: verifiedSource.identity,
                    note: normalizedNote,
                    baselineVersion: nil,
                    appliedVersion: nil,
                    restoredVersion: nil
                )
                let proposal = AgentBatch(
                    id: newIdentifier(),
                    createdAt: createdAt,
                    kind: .updateOriginal,
                    entries: [],
                    imports: nil,
                    importPlacement: nil,
                    importMetadata: nil,
                    originalUpdate: entry,
                    projects: projects,
                    categories: [:],
                    status: .proposed
                )
                try db.execute(sql: "INSERT INTO assetcrate_agent_batches(id, created_at, proposal, status) VALUES (?, ?, ?, ?)",
                               arguments: [proposal.id, createdAt, try JSONEncoder().encode(proposal), proposal.status.rawValue])
                return proposal
            }
        }
    }

    public static func reviewableAgentBatches(in location: URL) throws -> [AgentBatch] {
        let index = try existingIndex(location)
        return try reader(index).read { db in
            guard try db.tableExists("assetcrate_agent_batches") else { return [] }
            return try Row.fetchAll(db, sql: """
                SELECT id, proposal, status FROM assetcrate_agent_batches
                WHERE status IN ('proposed', 'approved', 'applied', 'undoApproved')
                ORDER BY created_at DESC
                """).map(decodeAgentBatch).filter { !$0.isEmpty }
        }
    }

    public static func reviewAgentBatch(_ batch: AgentBatch, approve: Bool, in location: URL) throws {
        try withWritableIndex(location, mirror: false) { _, queue in
            try queue.write { db in
                let stored = try readAgentBatch(batch.id, db: db)
                guard !stored.isEmpty else { throw AgentChangeError.retiredBatch }
                guard stored == batch else { throw AgentChangeError.staleReview }
                switch stored.status {
                case .proposed:
                    try setAgentStatus(stored.id, status: approve ? .approved : .rejected, db: db)
                case .applied where approve:
                    try setAgentStatus(stored.id, status: .undoApproved, db: db)
                default: throw AgentChangeError.staleReview
                }
            }
        }
    }

    public static func executeAgentBatch(_ id: String, undo: Bool, in location: URL) async throws -> AgentBatch {
        try await executeAgentBatch(id, undo: undo, in: location) { url in
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        }
    }

    static func executeAgentBatch(_ id: String, undo: Bool, in location: URL,
                                  trash: (URL) throws -> Void) async throws -> AgentBatch {
        let initial = try withWritableIndex(location, mirror: false) { _, queue in
            try queue.read { db in try readAgentBatch(id, db: db) }
        }
        guard !initial.isEmpty else { throw AgentChangeError.retiredBatch }
        let completed: AgentBatch.Status = undo ? .undone : .applied
        if initial.status == completed || (!undo && initial.status == .undoApproved) { return initial }
        guard initial.status == (undo ? .undoApproved : .approved) else { throw AgentChangeError.approvalRequired }

        switch initial.batchKind {
        case .metadata:
            return try executeMetadataBatch(id, undo: undo, in: location)
        case .importAssets:
            return undo
                ? try undoImportBatch(id, in: location, trash: trash)
                : try await applyImportBatch(id, initial: initial, in: location)
        case .updateOriginal:
            return undo
                ? try await undoOriginalUpdateBatch(id, initial: initial, in: location, trash: trash)
                : try await applyOriginalUpdateBatch(id, initial: initial, in: location, trash: trash)
        }
    }

    private static func executeMetadataBatch(_ id: String, undo: Bool, in location: URL) throws -> AgentBatch {
        try withWritableIndex(location, mirror: false) { index, queue in
            let completedBatch = try queue.write { db -> AgentBatch in
                var batch = try readAgentBatch(id, db: db)
                guard !batch.isEmpty else { throw AgentChangeError.retiredBatch }
                let completed: AgentBatch.Status = undo ? .undone : .applied
                if batch.status == completed || (!undo && batch.status == .undoApproved) { return batch }
                guard batch.status == (undo ? .undoApproved : .approved) else { throw AgentChangeError.approvalRequired }

                for entry in batch.entries {
                    guard let row = try Row.fetchOne(db, sql: "SELECT * FROM assets WHERE id = ?", arguments: [entry.assetId])
                    else { throw AgentChangeError.conflict(entry.name) }
                    let expected = undo ? entry.after : entry.before
                    let replacement = undo ? entry.before : entry.after
                    guard agentFields(LibraryAsset(row: row)).selecting(expected) == expected else {
                        throw AgentChangeError.conflict(entry.name)
                    }
                    if let projects = entry.affectedProjectIds {
                        var expectedProjects = Set(projects)
                        if undo, let move = entry.placement { expectedProjects.insert(move.projectId) }
                        guard try Set(agentProjectIds(for: entry.assetId, db: db)) == expectedProjects else {
                            throw AgentChangeError.conflict(entry.name + " (project scope)")
                        }
                    }
                    if let move = entry.placement {
                        let actual = try AgentBatch.Membership.read(assetId: entry.assetId, projectId: move.projectId, db: db)
                        guard actual == (undo ? move.after : move.before) else { throw AgentChangeError.conflict(entry.name) }
                        try checkProject(move.projectId, active: !undo, db: db)
                        if let destination = undo ? move.before : move.after {
                            if let category = destination.categoryId { try checkCategory(category, project: move.projectId, db: db) }
                            try db.execute(sql: """
                                INSERT INTO project_assets (project_id, asset_id, category_id, added_at) VALUES (?, ?, ?, ?)
                                ON CONFLICT(project_id, asset_id) DO UPDATE SET category_id = excluded.category_id,
                                    added_at = excluded.added_at
                                """, arguments: [move.projectId, entry.assetId, destination.categoryId, destination.addedAt])
                        } else {
                            try db.execute(sql: "DELETE FROM project_assets WHERE project_id = ? AND asset_id = ?",
                                           arguments: [move.projectId, entry.assetId])
                        }
                    }
                    if replacement != AgentBatch.Fields() { try replacement.write(to: entry.assetId, db: db) }
                }
                try setAgentStatus(id, status: completed, db: db)
                batch.status = completed
                return batch
            }
            _ = try? flushPortableMetadata(in: index, queue: queue)
            return completedBatch
        }
    }

    private static func applyImportBatch(_ id: String, initial: AgentBatch, in location: URL) async throws -> AgentBatch {
        let items = initial.imports ?? []
        guard !items.isEmpty else { throw AgentChangeError.retiredBatch }

        // Re-verify and decode every source file outside the write lock before touching the library.
        var preparedByPath: [String: PreparedFile] = [:]
        for item in items {
            let source = URL(fileURLWithPath: item.sourcePath)
            guard let info = try statIfPresent(source), isType(info, S_IFREG),
                  canonicalFileURL(source)?.path == item.sourcePath else {
                throw AgentChangeError.conflict("源文件已变化或缺失：\(item.filename)")
            }
            let state = FileState(info)
            guard state.identity == item.fileIdentity, state.size == item.size else {
                throw AgentChangeError.conflict("源文件已变化：\(item.filename)")
            }
            let hash = try sha256(source)
            guard hash == item.sha256 else {
                throw AgentChangeError.conflict("源文件内容已变化：\(item.filename)")
            }
            if item.duplicateAssetId == nil {
                guard let mime = mimeType(for: source), mime == item.mimeType else {
                    throw AgentChangeError.conflict("源文件格式已变化：\(item.filename)")
                }
                let prepared = try await prepareFile(source, mime: mime, state: state)
                guard prepared.hash == item.sha256 else {
                    throw AgentChangeError.conflict("源文件内容已变化：\(item.filename)")
                }
                preparedByPath[item.sourcePath] = prepared
            }
        }

        return try withImportWriter(location) { index, writer in
            var batch = try writer.queue.read { db in try readAgentBatch(id, db: db) }
            if batch.status == .applied || batch.status == .undoApproved { return batch }
            guard batch.status == .approved else { throw AgentChangeError.approvalRequired }
            guard var importEntries = batch.imports, !importEntries.isEmpty else { throw AgentChangeError.retiredBatch }

            let profile = index.deletingLastPathComponent()
            let (vault, assets) = try writer.queue.read { try vaultLocation(db: $0, profile: profile) }
            let thumbnails = profile.appendingPathComponent("thumbnails", isDirectory: true)

            // Pre-check all placement, source files, and library preconditions before writing anything.
            let target: ImportTarget? = try writer.queue.read { db in
                guard let placement = batch.importPlacement else { return nil }
                return try ImportTarget(project: placement.projectId, category: placement.categoryId, db: db)
            }
            for item in importEntries {
                let source = URL(fileURLWithPath: item.sourcePath)
                guard !inside(source, directory: vault), !inside(source, directory: assets), !inside(source, directory: thumbnails) else {
                    throw AgentChangeError.conflict("源文件位于托管库内部：\(item.filename)")
                }
                guard let info = try statIfPresent(source), isType(info, S_IFREG),
                      canonicalFileURL(source)?.path == item.sourcePath else {
                    throw AgentChangeError.conflict("源文件已变化或缺失：\(item.filename)")
                }
                let state = FileState(info)
                guard state.identity == item.fileIdentity, state.size == item.size, try sha256(source) == item.sha256 else {
                    throw AgentChangeError.conflict("源文件已变化：\(item.filename)")
                }
                if let dupId = item.duplicateAssetId {
                    let stillMatches = try writer.queue.read { db -> Bool in
                        guard let row = try Row.fetchOne(db, sql: "SELECT sha256, storage_mode FROM assets WHERE id = ?", arguments: [dupId]) else {
                            return false
                        }
                        return (row["storage_mode"] as String?) == "managed" && (row["sha256"] as String?) == item.sha256
                    }
                    guard stillMatches else {
                        throw AgentChangeError.conflict("已有重复素材状态已变化：\(item.duplicateAssetName ?? dupId)")
                    }
                } else {
                    let unexpectedDup = try writer.findDuplicate(item.sha256, target: target)
                    if unexpectedDup != nil {
                        throw AgentChangeError.conflict("库内已存在相同内容素材：\(item.filename)")
                    }
                }
            }

            // Execute imports and duplicate attachments, rolling back partial imports if a later item fails.
            var newlyImportedIds: [String] = []
            var newlyLinked: [(projectId: String, assetId: String)] = []
            do {
                for idx in importEntries.indices {
                    var item = importEntries[idx]
                    let source = URL(fileURLWithPath: item.sourcePath)
                    if let dupId = item.duplicateAssetId {
                        let attached = try target.map { target in
                            try writer.queue.write { try target.attach(dupId, db: $0) }
                        } ?? false
                        if attached, let projectId = target?.project {
                            newlyLinked.append((projectId, dupId))
                        }
                        item.appliedAssetId = dupId
                        item.appliedAction = attached ? "linked" : "skippedDuplicate"
                        item.initialSha256 = item.sha256
                        item.attachedProjectId = attached ? target?.project : nil
                    } else {
                        guard let prepared = preparedByPath[item.sourcePath] else {
                            throw AgentChangeError.conflict("源文件状态异常：\(item.filename)")
                        }
                        let newId = try writer.importOne(source, prepared: prepared, target: target, initialFields: batch.importMetadata)
                        newlyImportedIds.append(newId)
                        item.appliedAssetId = newId
                        item.appliedAction = "imported"
                        item.initialSha256 = item.sha256
                        item.attachedProjectId = target?.project
                    }
                    importEntries[idx] = item
                }

                batch.imports = importEntries
                batch.status = .applied
                try writer.queue.write { db in
                    try saveAgentBatchState(batch, db: db)
                }
                return batch
            } catch {
                if !newlyImportedIds.isEmpty {
                    let currentSnapshot = try? writer.queue.read { try snapshot(db: $0, index: index) }
                    if let currentSnapshot {
                        let created = currentSnapshot.assets.filter { newlyImportedIds.contains($0.id) }
                        _ = deleteAssets(created, library: currentSnapshot, queue: writer.queue, trashLegacyOriginals: false) { staged in
                            try? removeStagedFile(staged)
                        }
                    }
                }
                if !newlyLinked.isEmpty {
                    try? writer.queue.write { db in
                        for (projectId, assetId) in newlyLinked {
                            try db.execute(sql: "DELETE FROM project_assets WHERE project_id = ? AND asset_id = ?",
                                           arguments: [projectId, assetId])
                        }
                    }
                }
                throw error
            }
        }
    }

    private static func undoImportBatch(_ id: String, in location: URL, trash: (URL) throws -> Void) throws -> AgentBatch {
        try withWritableIndex(location) { index, queue in
            var batch = try queue.read { db in try readAgentBatch(id, db: db) }
            if batch.status == .undone { return batch }
            guard batch.status == .undoApproved else { throw AgentChangeError.approvalRequired }
            guard let importEntries = batch.imports, !importEntries.isEmpty else { throw AgentChangeError.retiredBatch }

            let library = try queue.read { try snapshot(db: $0, index: index) }
            let expectedFields = AgentBatch.Fields(
                tags: normalizedAssetTags(batch.importMetadata?.tags ?? []),
                reviewStatus: batch.importMetadata?.reviewStatus ?? "inbox",
                favorite: batch.importMetadata?.favorite ?? false,
                rating: batch.importMetadata?.rating ?? 0,
                notes: batch.importMetadata?.notes ?? ""
            )

            var assetsToDelete: [LibraryAsset] = []
            var linksToRemove: [(projectId: String, assetId: String)] = []

            try queue.read { db in
                for item in importEntries {
                    switch item.appliedAction {
                    case "imported":
                        guard let assetId = item.appliedAssetId, let expectedHash = item.initialSha256 else {
                            throw AgentChangeError.conflict("缺少导入记录：\(item.filename)")
                        }
                        guard let asset = library.assets.first(where: { $0.id == assetId }),
                              asset.storageMode == "managed" else {
                            throw AgentChangeError.conflict("素材已不存在或不再是托管素材：\(item.filename)")
                        }
                        let versionCount = try db.tableExists("asset_versions")
                            ? (try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM asset_versions WHERE asset_id = ?", arguments: [assetId]) ?? 0)
                            : 0
                        guard asset.currentVersion == 1, versionCount == 1, asset.contentHash == expectedHash else {
                            throw AgentChangeError.conflict("\(asset.name) 已被后续改版，无法撤销导入")
                        }
                        guard let original = library.originalURL(for: asset),
                              let verifiedHash = try verifyManagedOriginalUnmodified(asset, original: original),
                              verifiedHash == expectedHash else {
                            throw AgentChangeError.conflict("\(asset.name) 原件已被修改或缺失，无法撤销导入")
                        }
                        guard agentFields(asset) == expectedFields else {
                            throw AgentChangeError.conflict("\(asset.name) 的标注已被人工编辑，无法撤销导入")
                        }
                        let memberships = try Row.fetchAll(db, sql: "SELECT project_id, category_id FROM project_assets WHERE asset_id = ?",
                                                           arguments: [assetId])
                        if let placement = batch.importPlacement {
                            guard memberships.count == 1,
                                  (memberships[0]["project_id"] as String?) == placement.projectId,
                                  (memberships[0]["category_id"] as String?) == placement.categoryId else {
                                throw AgentChangeError.conflict("\(asset.name) 的项目归属已被修改，无法撤销导入")
                            }
                        } else {
                            guard memberships.isEmpty else {
                                throw AgentChangeError.conflict("\(asset.name) 已被加入其他项目，无法撤销导入")
                            }
                        }
                        assetsToDelete.append(asset)

                    case "linked":
                        guard let assetId = item.appliedAssetId, let projectId = item.attachedProjectId else { continue }
                        let actual = try AgentBatch.Membership.read(assetId: assetId, projectId: projectId, db: db)
                        guard let actual, actual.categoryId == batch.importPlacement?.categoryId else {
                            throw AgentChangeError.conflict("\(item.filename) 的项目归属已被修改，无法撤销")
                        }
                        linksToRemove.append((projectId, assetId))

                    default:
                        break
                    }
                }
            }

            if !assetsToDelete.isEmpty {
                let result = deleteAssets(assetsToDelete, library: library, queue: queue, trashLegacyOriginals: false, trash: trash)
                guard result.completed == assetsToDelete.count else {
                    let detail = result.problems.joined(separator: "; ")
                    throw AgentChangeError.conflict("移入废纸篓失败：\(detail)")
                }
            }
            try queue.write { db in
                for (projectId, assetId) in linksToRemove {
                    try db.execute(sql: "DELETE FROM project_assets WHERE project_id = ? AND asset_id = ?",
                                   arguments: [projectId, assetId])
                }
                batch.status = .undone
                try saveAgentBatchState(batch, db: db)
            }
            return batch
        }
    }

    private static func applyOriginalUpdateBatch(_ id: String, initial: AgentBatch, in location: URL,
                                                 trash: (URL) throws -> Void) async throws -> AgentBatch {
        guard let entry = initial.originalUpdate else { throw AgentChangeError.retiredBatch }
        let source = URL(fileURLWithPath: entry.sourcePath)
        guard let info = try statIfPresent(source), isType(info, S_IFREG),
              canonicalFileURL(source)?.path == entry.sourcePath else {
            throw AgentChangeError.conflict("源文件已变化或缺失：\(entry.sourceFilename)")
        }
        let state = FileState(info)
        guard state.identity == entry.sourceFileIdentity, state.size == entry.sourceSize,
              try sha256(source) == entry.sourceSha256 else {
            throw AgentChangeError.conflict("源文件已变化：\(entry.sourceFilename)")
        }

        // Pre-check target asset state BEFORE updateOriginal can create a baseline.
        try withWritableIndex(location, mirror: false) { index, queue in
            let batch = try queue.read { db in try readAgentBatch(id, db: db) }
            guard batch.status == .approved else { throw AgentChangeError.approvalRequired }
            let library = try queue.read { try snapshot(db: $0, index: index) }
            guard let asset = library.assets.first(where: { $0.id == entry.assetId }),
                  asset.storageMode == "managed" else {
                throw AgentChangeError.conflict("目标素材已不存在：\(entry.assetName)")
            }
            guard asset.currentVersion == entry.beforeVersion else {
                throw AgentChangeError.conflict("\(entry.assetName) 版本已变化")
            }
            guard let original = library.originalURL(for: asset),
                  let currentHash = try verifyManagedOriginalUnmodified(asset, original: original),
                  currentHash == entry.beforeSha256 else {
                throw AgentChangeError.conflict("\(entry.assetName) 原件已变化")
            }
        }

        var committedBatch: AgentBatch?
        let outcome = try await updateOriginal(
            entry.assetId,
            input: source,
            in: location,
            sourceKind: .file,
            note: entry.note,
            verifyInLock: { db, current, verifiedSource, oldHash, newHash in
                let stored = try readAgentBatch(id, db: db)
                guard stored.status == .approved else { throw AgentChangeError.approvalRequired }
                let versionMatches = current.currentVersion == entry.beforeVersion
                    || (entry.beforeVersion == nil && current.currentVersion == 1)
                guard versionMatches, current.contentHash == entry.beforeSha256,
                      oldHash == entry.beforeSha256, !current.hasUnconfirmedOriginal else {
                    throw AgentChangeError.conflict("\(entry.assetName) 状态已变化")
                }
                guard verifiedSource.identity == entry.sourceFileIdentity,
                      verifiedSource.size == entry.sourceSize,
                      newHash == entry.sourceSha256 else {
                    throw AgentChangeError.conflict("源文件已变化：\(entry.sourceFilename)")
                }
            },
            onCommit: { db, newVersion in
                var stored = try readAgentBatch(id, db: db)
                guard var updated = stored.originalUpdate, let newVersion else {
                    throw AgentChangeError.conflict("\(entry.assetName) 未能登记新版本")
                }
                updated.baselineVersion = entry.beforeVersion ?? 1
                updated.appliedVersion = newVersion
                stored.originalUpdate = updated
                stored.status = .applied
                try saveAgentBatchState(stored, db: db)
                committedBatch = stored
            },
            trash: trash
        )

        switch outcome {
        case .updated:
            guard let committedBatch else { throw AgentChangeError.conflict("\(entry.assetName) 批次状态未提交") }
            return committedBatch
        case .duplicate(let otherId):
            throw AgentChangeError.conflict("新文件内容与库内已有素材重复 [\(otherId)]")
        case .unchanged:
            throw AgentChangeError.conflict("\(entry.assetName) 内容未发生变化")
        }
    }

    private static func undoOriginalUpdateBatch(_ id: String, initial: AgentBatch, in location: URL,
                                                trash: (URL) throws -> Void) async throws -> AgentBatch {
        guard let entry = initial.originalUpdate,
              let appliedVersion = entry.appliedVersion,
              let baselineVersion = entry.baselineVersion else {
            throw AgentChangeError.conflict("改版批次缺少版本回滚信息")
        }

        // Verify current asset matches the version produced by this batch before restoring.
        try withWritableIndex(location, mirror: false) { index, queue in
            let batch = try queue.read { db in try readAgentBatch(id, db: db) }
            guard batch.status == .undoApproved else { throw AgentChangeError.approvalRequired }
            let library = try queue.read { try snapshot(db: $0, index: index) }
            guard let asset = library.assets.first(where: { $0.id == entry.assetId }),
                  asset.storageMode == "managed" else {
                throw AgentChangeError.conflict("目标素材已不存在：\(entry.assetName)")
            }
            guard asset.currentVersion == appliedVersion, asset.contentHash == entry.sourceSha256 else {
                throw AgentChangeError.conflict("\(entry.assetName) 已被后续改版（当前不是 v\(appliedVersion)），无法撤销")
            }
            guard let original = library.originalURL(for: asset),
                  let currentHash = try verifyManagedOriginalUnmodified(asset, original: original),
                  currentHash == entry.sourceSha256 else {
                throw AgentChangeError.conflict("\(entry.assetName) 原件存在外部改动，无法撤销")
            }
        }

        let snapshotURL = try versionPreviewURL(for: entry.assetId, version: baselineVersion, in: location)
        var committedBatch: AgentBatch?
        let outcome = try await updateOriginal(
            entry.assetId,
            input: snapshotURL,
            in: location,
            sourceKind: .restored,
            restoredFrom: baselineVersion,
            note: "撤销 Agent 改版批次",
            verifyInLock: { db, current, _, oldHash, newHash in
                let stored = try readAgentBatch(id, db: db)
                guard stored.status == .undoApproved else { throw AgentChangeError.approvalRequired }
                guard current.currentVersion == appliedVersion,
                      current.contentHash == entry.sourceSha256,
                      oldHash == entry.sourceSha256,
                      newHash == entry.beforeSha256,
                      !current.hasUnconfirmedOriginal else {
                    throw AgentChangeError.conflict("\(entry.assetName) 版本状态已变化，无法撤销")
                }
            },
            onCommit: { db, newVersion in
                var stored = try readAgentBatch(id, db: db)
                guard var updated = stored.originalUpdate, let newVersion else {
                    throw AgentChangeError.conflict("\(entry.assetName) 撤销未能登记恢复版本")
                }
                updated.restoredVersion = newVersion
                stored.originalUpdate = updated
                stored.status = .undone
                try saveAgentBatchState(stored, db: db)
                committedBatch = stored
            },
            trash: trash
        )

        switch outcome {
        case .updated:
            guard let committedBatch else { throw AgentChangeError.conflict("\(entry.assetName) 撤销状态未提交") }
            return committedBatch
        case .duplicate(let otherId):
            throw AgentChangeError.conflict("恢复版本与库内其他素材冲突 [\(otherId)]")
        case .unchanged:
            throw AgentChangeError.conflict("\(entry.assetName) 撤销未产生变化")
        }
    }
}

private func validateAgentExternalFile(_ rawPath: String, vault: URL, assets: URL, thumbnails: URL) throws -> (URL, FileState) {
    guard rawPath.hasPrefix("/"), !rawPath.contains("\0") else {
        throw AgentChangeError.invalidDetail("File path must be an absolute path: \(rawPath)")
    }
    let input = URL(fileURLWithPath: rawPath)
    guard let info = try statIfPresent(input) else {
        throw AgentChangeError.invalidDetail("File not found: \(rawPath)")
    }
    guard !isType(info, S_IFLNK) else {
        throw AgentChangeError.invalidDetail("Symbolic links are not allowed: \(rawPath)")
    }
    guard isType(info, S_IFREG) else {
        throw AgentChangeError.invalidDetail("Path must be a regular file: \(rawPath)")
    }
    guard let canonical = canonicalFileURL(input) else {
        throw AgentChangeError.invalidDetail("Cannot resolve file path: \(rawPath)")
    }
    guard !inside(canonical, directory: vault), !inside(canonical, directory: assets), !inside(canonical, directory: thumbnails) else {
        throw AgentChangeError.invalidDetail("Files inside the managed AssetCrate vault cannot be used as external sources: \(canonical.lastPathComponent)")
    }
    return (canonical, FileState(info))
}

private func verifyManagedOriginalUnmodified(_ asset: LibraryAsset, original: URL) throws -> String? {
    guard !asset.hasUnconfirmedOriginal, let state = try originalFileState(original) else { return nil }
    if asset.size != state.size { return nil }
    if let identity = asset.fileIdentity, identity != state.identity { return nil }
    if let modified = asset.fileModified, modified != state.modification { return nil }
    if let changed = asset.fileChanged, changed != state.change { return nil }
    let diskHash = try sha256(original)
    if let recorded = asset.contentHash, recorded != diskHash { return nil }
    return diskHash
}

private func findDuplicateInDB(hash: String, projectId: String?, assets: URL, db: Database, excluding excludedId: String? = nil) throws -> String? {
    let order = projectId == nil ? "" : """
        EXISTS (SELECT 1 FROM project_assets WHERE project_id = ? AND asset_id = assets.id) DESC,
        """
    let excludeClause = excludedId == nil ? "" : " AND id != ?"
    var args: [DatabaseValueConvertible] = [hash]
    if let excludedId { args.append(excludedId) }
    if let projectId { args.append(projectId) }
    let rows = try Row.fetchAll(db, sql: """
        SELECT id, file_path FROM assets WHERE sha256 = ? AND storage_mode = 'managed'\(excludeClause)
        ORDER BY \(order) imported_at, id
        """, arguments: StatementArguments(args))
    for row in rows {
        let id: String = row["id"]
        let path: String = row["file_path"]
        let file = URL(fileURLWithPath: path)
        let parent = file.deletingLastPathComponent()
        if safeChild(id), parent.path == assets.appendingPathComponent(id).path, canonicalFileURL(file)?.path == path,
           let info = try? statIfPresent(file), isType(info, S_IFREG) {
            return id
        }
    }
    return nil
}

private func loadAgentProjects(_ ids: Set<String>, db: Database) throws -> [AgentBatch.Project] {
    try ids.sorted().map { id in
        AgentBatch.Project(id: id, name: try String.fetchOne(db, sql: "SELECT name FROM projects WHERE id = ?", arguments: [id]) ?? id)
    }
}

private func loadAgentCategories(_ ids: Set<String>, db: Database) throws -> [String: String] {
    var result: [String: String] = [:]
    for id in ids {
        result[id] = try String.fetchOne(db, sql: "SELECT name FROM project_categories WHERE id = ?", arguments: [id])
    }
    return result
}

private func formatBytes(_ size: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
}

private func formatDimensions(width: Int, height: Int, durationMs: Int64?) -> String {
    var parts: [String] = []
    if width > 0, height > 0 { parts.append("\(width)×\(height)") }
    if let durationMs, durationMs > 0 {
        let seconds = Double(durationMs) / 1000.0
        parts.append(String(format: "%.1fs", seconds))
    }
    return parts.isEmpty ? "" : " · " + parts.joined(separator: " · ")
}

private func agentFields(_ asset: LibraryAsset) -> AgentBatch.Fields {
    .init(tags: asset.tags, reviewStatus: asset.reviewStatus, favorite: asset.favorite,
          rating: asset.rating, notes: asset.notes)
}

private func agentProjectIds(for id: String, db: Database) throws -> [String] {
    try String.fetchAll(db, sql: "SELECT project_id FROM project_assets WHERE asset_id = ? ORDER BY project_id", arguments: [id])
}

private func createAgentBatches(_ db: Database) throws {
    try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS assetcrate_agent_batches (
            id TEXT PRIMARY KEY, created_at INTEGER NOT NULL, proposal BLOB NOT NULL, status TEXT NOT NULL,
            reviewed_at INTEGER, applied_at INTEGER, undo_reviewed_at INTEGER, undone_at INTEGER
        )
        """)
}

private func readAgentBatch(_ id: String, db: Database) throws -> AgentBatch {
    guard try db.tableExists("assetcrate_agent_batches"),
          let row = try Row.fetchOne(db, sql: "SELECT id, proposal, status FROM assetcrate_agent_batches WHERE id = ?",
                                     arguments: [id]) else { throw AgentChangeError.unknownBatch }
    return try decodeAgentBatch(row)
}

private func decodeAgentBatch(_ row: Row) throws -> AgentBatch {
    let data: Data = row["proposal"]
    let batch = try JSONDecoder().decode(AgentBatch.self, from: data)
    guard batch.id == (row["id"] as String), let status = AgentBatch.Status(rawValue: row["status"])
    else { throw AgentChangeError.unknownBatch }
    if batch.batchKind != .metadata {
        return AgentBatch(
            id: batch.id,
            createdAt: batch.createdAt,
            kind: batch.batchKind,
            entries: batch.entries,
            imports: batch.imports,
            importPlacement: batch.importPlacement,
            importMetadata: batch.importMetadata,
            originalUpdate: batch.originalUpdate,
            projects: batch.projects,
            categories: batch.categories,
            status: status
        )
    }
    // Historical batches can contain the former shared flag. Decode and expose only actionable changes.
    let entries = batch.entries.compactMap { entry -> AgentBatch.Entry? in
        if entry.before != entry.after { return entry }
        guard entry.placement != nil else { return nil }
        return .init(assetId: entry.assetId, name: entry.name, before: entry.before, after: entry.after,
                     placement: entry.placement, affectedProjectIds: nil)
    }
    let projectIDs = Set(entries.flatMap { ($0.affectedProjectIds ?? []) + [$0.placement?.projectId].compactMap { $0 } })
    let hasUnrecordedScope = entries.contains { $0.before != $0.after && $0.affectedProjectIds == nil }
    let projects = hasUnrecordedScope ? batch.projects : batch.projects.filter { projectIDs.contains($0.id) }
    return AgentBatch(
        id: batch.id,
        createdAt: batch.createdAt,
        kind: batch.kind,
        entries: entries,
        imports: nil,
        importPlacement: nil,
        importMetadata: nil,
        originalUpdate: nil,
        projects: projects,
        categories: batch.categories,
        status: status
    )
}

private func saveAgentBatchState(_ batch: AgentBatch, db: Database) throws {
    let timestamp: String
    switch batch.status {
    case .approved, .rejected: timestamp = "reviewed_at"
    case .applied: timestamp = "applied_at"
    case .undoApproved: timestamp = "undo_reviewed_at"
    case .undone: timestamp = "undone_at"
    case .proposed: throw AgentChangeError.staleReview
    }
    let encoded = try JSONEncoder().encode(batch)
    try db.execute(sql: "UPDATE assetcrate_agent_batches SET proposal = ?, status = ?, \(timestamp) = ? WHERE id = ?",
                   arguments: [encoded, batch.status.rawValue, nowMilliseconds(), batch.id])
}

private func setAgentStatus(_ id: String, status: AgentBatch.Status, db: Database) throws {
    let timestamp: String
    switch status {
    case .approved, .rejected: timestamp = "reviewed_at"
    case .applied: timestamp = "applied_at"
    case .undoApproved: timestamp = "undo_reviewed_at"
    case .undone: timestamp = "undone_at"
    case .proposed: throw AgentChangeError.staleReview
    }
    try db.execute(sql: "UPDATE assetcrate_agent_batches SET status = ?, \(timestamp) = ? WHERE id = ?",
                   arguments: [status.rawValue, nowMilliseconds(), id])
}
