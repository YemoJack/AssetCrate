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
    }
}

public struct AgentBatch: Codable, Equatable, Identifiable, Sendable {
    public enum Status: String, Codable, Sendable {
        case proposed, approved, applied, undoApproved, undone, rejected
    }

    public struct Fields: Codable, Equatable, Sendable {
        public var tags: [String]?
        public var reviewStatus: String?
        public var favorite: Bool?
        public var rating: Int?
        public var notes: String?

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

    public struct Project: Codable, Equatable, Sendable {
        public let id: String
        public let name: String
    }

    public let id: String
    public let createdAt: Int64
    public let entries: [Entry]
    public let projects: [Project]
    public let categories: [String: String]
    public fileprivate(set) var status: Status
    public var assetCount: Int { entries.count }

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
        return entries.map { entry in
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
    }
}

enum AgentChangeError: LocalizedError {
    case invalidRequest, noChanges, unknownBatch, retiredBatch, staleReview, approvalRequired, conflict(String)

    var errorDescription: String? {
        switch self {
        case .invalidRequest: return "Invalid AssetCrate proposal. Choose 1–200 assets and valid metadata changes."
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
                let projects = try projectIds.sorted().map { id in
                    AgentBatch.Project(id: id, name: try String.fetchOne(db, sql: "SELECT name FROM projects WHERE id = ?",
                                                                        arguments: [id]) ?? id)
                }
                var categories: [String: String] = [:]
                for id in categoryIds {
                    categories[id] = try String.fetchOne(db, sql: "SELECT name FROM project_categories WHERE id = ?", arguments: [id])
                }
                let proposal = AgentBatch(id: newIdentifier(), createdAt: createdAt, entries: entries,
                                          projects: projects, categories: categories, status: .proposed)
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
                """).map(decodeAgentBatch).filter { !$0.entries.isEmpty }
        }
    }

    public static func reviewAgentBatch(_ batch: AgentBatch, approve: Bool, in location: URL) throws {
        try withWritableIndex(location, mirror: false) { _, queue in
            try queue.write { db in
                let stored = try readAgentBatch(batch.id, db: db)
                guard !stored.entries.isEmpty else { throw AgentChangeError.retiredBatch }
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

    public static func executeAgentBatch(_ id: String, undo: Bool, in location: URL) throws -> AgentBatch {
        try withWritableIndex(location, mirror: false) { index, queue in
            let completedBatch = try queue.write { db -> AgentBatch in
                var batch = try readAgentBatch(id, db: db)
                guard !batch.entries.isEmpty else { throw AgentChangeError.retiredBatch }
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
    return AgentBatch(id: batch.id, createdAt: batch.createdAt, entries: entries, projects: projects,
                      categories: batch.categories, status: status)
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
