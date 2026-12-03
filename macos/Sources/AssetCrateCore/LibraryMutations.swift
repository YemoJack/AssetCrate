import Darwin
import Foundation
import GRDB

public struct ProjectPlacement: Hashable, Sendable {
    public let projectID: String
    public let categoryID: String?
    public init(_ projectID: String, _ categoryID: String? = nil) {
        self.projectID = projectID
        self.categoryID = categoryID
    }
}

public enum ProjectChange: Sendable {
    case create(name: String, defaults: Bool)
    case rename(project: String, name: String)
    case archive(project: String, archived: Bool)
    case delete(project: String)
    case createCategory(project: String, parent: String?, name: String)
    case editCategory(project: String, category: String, parent: String?, name: String)
    case deleteCategory(project: String, category: String)
    case assign(assets: Set<String>, to: [ProjectPlacement])
    case unassign(assets: Set<String>, project: String)
}

public enum AssetReview: String, CaseIterable, Identifiable, Codable, Sendable {
    case inbox, approved, archived
    public var id: Self { self }
    public var label: String {
        switch self {
        case .inbox: return "待筛选"
        case .approved: return "已采纳"
        case .archived: return "已归档"
        }
    }
}

public enum AssetChange: Sendable {
    case favorite(Bool), review(AssetReview), rating(Int), notes(String), tags([String])
    case addTags([String]), removeTag(String)
}

enum MutationError: LocalizedError {
    case invalidName, duplicateName, invalidCategory, invalidAssets, invalidRating, noExport, unsafeDirectory
    case invalidArchivedProject, deletionRequiresConfirmation

    var errorDescription: String? {
        switch self {
        case .invalidName: return "请使用 1–80 个字符的名称，避免路径符号、末尾句点和系统保留名。"
        case .duplicateName: return "已有同名项目或同层分类。"
        case .invalidCategory: return "分类不存在，或不能移入自身及其子分类。"
        case .invalidAssets: return "请选择仍在素材库中的素材。"
        case .invalidRating: return "评分应在 0 到 5 之间。"
        case .noExport: return "当前范围没有可导出的素材。"
        case .unsafeDirectory: return "目标目录已被文件或链接占用。"
        case .invalidArchivedProject: return "该项目已恢复或不存在。"
        case .deletionRequiresConfirmation: return "项目或分类已有内容，请重新选择删除并确认。"
        }
    }
}

private enum AssetRenameError: LocalizedError {
    case invalidName, nameInUse, rollbackFailed(URL)

    var errorDescription: String? {
        switch self {
        case .invalidName: return "请输入有效的文件名。请避免路径符号、控制字符、开头或结尾的句点。"
        case .nameInUse: return "目标位置已有同名文件，请换一个名称。"
        case .rollbackFailed(let url): return "无法还原文件名。请检查文件是否仍在 \(url.path)。"
        }
    }
}

extension LibraryStore {
    // Encodes (schemaEpoch << 20) | (PRAGMA schema_version & 0xFFFFF) in PRAGMA user_version.
    // Any external DDL change bumps SQLite's schema_version, automatically invalidating the stamp.
    static let schemaEpoch = 3

    static func schemaStamp(schemaVersion: Int) -> Int {
        (schemaEpoch << 20) | (schemaVersion & 0xF_FFFF)
    }

    static func withWritableIndex<T>(_ location: URL, mirror: Bool = true,
                                     perform: (URL, DatabaseQueue) throws -> T) throws -> T {
        let index = try existingIndex(location)
        return try LibraryWriteLease.withExclusiveAccess(to: index) {
            var config = Configuration()
            config.busyMode = .timeout(2)
            let queue = try DatabaseQueue(path: index.path, configuration: config)
            defer { try? queue.close() }
            let profile = index.deletingLastPathComponent()
            let state = try queue.read { db -> (vault: URL, assets: URL, journalMode: String, needsDDL: Bool,
                                                needsOriginalRecovery: Bool, needsVersionRecovery: Bool) in
                let tables = try existingTables(in: db)
                guard tables.contains("assets") else { throw LibraryError.invalidIndex }
                let (vault, assets) = try vaultLocation(db: db, profile: profile, hasVaultTable: tables.contains("vault_location"))
                let journalMode = (try String.fetchOne(db, sql: "PRAGMA journal_mode") ?? "").lowercased()
                let userVersion = try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0
                let schemaVersion = try Int.fetchOne(db, sql: "PRAGMA schema_version") ?? 0
                let needsDDL = userVersion != schemaStamp(schemaVersion: schemaVersion)
                let needsOriginal = try tables.contains("assetcrate_original_updates")
                    && Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM assetcrate_original_updates WHERE phase < 2)") == true
                let needsVersion = try tables.contains("assetcrate_version_dirty")
                    && Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM assetcrate_version_dirty)") == true
                return (vault, assets, journalMode, needsDDL, needsOriginal, needsVersion)
            }
            try queue.writeWithoutTransaction { db in
                if state.journalMode != "wal" {
                    guard try String.fetchOne(db, sql: "PRAGMA journal_mode = WAL") == "wal" else {
                        throw LibraryError.invalidIndex
                    }
                }
                try db.execute(sql: "PRAGMA synchronous = FULL")
            }
            if state.needsDDL {
                try queue.write { db in
                    try prepareImportSchema(db, vault: state.vault, assets: state.assets)
                    try prepareProjects(db)
                    try preparePortableMetadata(db)
                    try OriginalUpdate.createSchema(in: db)
                    try VersionStorage.createSchema(db)
                    let currentSV = try Int.fetchOne(db, sql: "PRAGMA schema_version") ?? 0
                    try db.execute(sql: "PRAGMA user_version = \(schemaStamp(schemaVersion: currentSV))")
                }
            }
            if state.needsOriginalRecovery {
                try OriginalUpdate.recover(in: queue, index: index)
            }
            if state.needsVersionRecovery {
                try VersionStorage.recover(in: queue, index: index)
            }
            defer {
                if mirror { _ = try? flushPortableMetadata(in: index, queue: queue) }
            }
            return try perform(index, queue)
        }
    }

    @discardableResult
    public static func changeProject(_ change: ProjectChange, in location: URL, onlyIfEmpty: Bool = false) throws -> LibraryScope? {
        try withWritableIndex(location) { _, queue in
            try queue.write { db in
                switch change {
                case let .create(name, defaults):
                    let id = newIdentifier()
                    try storeProject(id, value: name, db: db)
                    if defaults {
                        for name in ["角色", "场景", "UI", "参考"] {
                            try storeCategory(newIdentifier(), project: id, parent: nil, value: name, db: db)
                        }
                    }
                    return .project(id)
                case let .rename(id, name):
                    try checkProject(id, active: false, db: db)
                    try storeProject(id, value: name, db: db)
                case let .archive(id, archived):
                    try checkProject(id, active: false, db: db)
                    try db.execute(sql: "UPDATE projects SET archived = ? WHERE id = ?", arguments: [archived, id])
                case let .delete(id):
                    try checkProject(id, active: false, db: db)
                    if onlyIfEmpty { try checkEmptyForDeletion(project: id, db: db) }
                    try db.execute(sql: "DELETE FROM projects WHERE id = ?", arguments: [id])
                    return .all
                case let .createCategory(project, parent, name):
                    let id = newIdentifier()
                    try storeCategory(id, project: project, parent: parent, value: name, db: db)
                    return .category(project, id)
                case let .editCategory(project, id, parent, name):
                    try checkCategory(id, project: project, db: db)
                    try storeCategory(id, project: project, parent: parent, value: name, db: db)
                case let .deleteCategory(project, id):
                    try checkProject(project, active: true, db: db)
                    try checkCategory(id, project: project, db: db)
                    if onlyIfEmpty { try checkEmptyForDeletion(project: project, category: id, db: db) }
                    try db.execute(sql: "DELETE FROM project_categories WHERE id = ?", arguments: [id])
                    return .project(project)
                case let .assign(ids, destinations):
                    guard !destinations.isEmpty, Set(destinations.map(\.projectID)).count == destinations.count else {
                        throw ImportError.invalidTarget
                    }
                    try checkAssets(ids, db: db)
                    for destination in destinations {
                        try checkProject(destination.projectID, active: true, db: db)
                        if let category = destination.categoryID { try checkCategory(category, project: destination.projectID, db: db) }
                        for id in ids {
                            try db.execute(sql: """
                                INSERT INTO project_assets (project_id, asset_id, category_id, added_at) VALUES (?, ?, ?, ?)
                                ON CONFLICT(project_id, asset_id) DO UPDATE SET category_id = excluded.category_id
                                """, arguments: [destination.projectID, id, destination.categoryID, nowMilliseconds()])
                        }
                    }
                case let .unassign(ids, project):
                    try checkProject(project, active: true, db: db)
                    try checkAssets(ids, db: db)
                    for id in ids {
                        try db.execute(sql: "DELETE FROM project_assets WHERE project_id = ? AND asset_id = ?", arguments: [project, id])
                    }
                }
                return nil
            }
        }
    }

    public static func changeAssets(_ changes: [AssetChange], ids: Set<String>, in location: URL) throws {
        try withWritableIndex(location) { _, queue in
            try queue.write { db in
                try checkAssets(ids, db: db)
                for change in changes {
                    let (column, value): (String, DatabaseValue)
                    switch change {
                    case .favorite(let on): (column, value) = ("favorite", on.databaseValue)
                    case .review(let review): (column, value) = ("review_status", review.rawValue.databaseValue)
                    case .rating(let rating):
                        guard (0...5).contains(rating) else { throw MutationError.invalidRating }
                        (column, value) = ("rating", rating.databaseValue)
                    case .notes(let notes): (column, value) = ("notes", notes.databaseValue)
                    case .tags(let tags):
                        (column, value) = ("tags_json", try encodeAssetTags(tags).databaseValue)
                    case .addTags(let tags):
                        try modifyAssetTags(ids, db: db) { $0 + tags }
                        continue
                    case .removeTag(let tag):
                        try modifyAssetTags(ids, db: db) { $0.filter { $0 != tag } }
                        continue
                    }
                    for id in ids {
                        try db.execute(sql: "UPDATE assets SET \(column) = ? WHERE id = ?", arguments: [value, id.databaseValue])
                    }
                }
            }
        }
    }

    public static func renameAsset(_ id: String, to stem: String, in location: URL) throws {
        try withWritableIndex(location) { index, queue in
            var moved: (from: URL, to: URL, identity: String)?
            do {
                try queue.write { db in
                    guard let row = try Row.fetchOne(db, sql: "SELECT * FROM assets WHERE id = ?", arguments: [id]) else {
                        throw MutationError.invalidAssets
                    }
                    let asset = LibraryAsset(row: row)
                    let ext = (asset.path as NSString).pathExtension
                    let base = stem.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
                    let name = ext.isEmpty ? base : base + "." + ext
                    guard !base.isEmpty, !base.hasPrefix("."), !base.hasSuffix("."),
                          name.utf8.count <= 255, filename(name) == name,
                          base.rangeOfCharacter(from: .controlCharacters) == nil,
                          name.caseInsensitiveCompare("metadata.json") != .orderedSame else { throw AssetRenameError.invalidName }

                    if asset.storageMode == "legacy_external" {
                        try db.execute(sql: "UPDATE assets SET name = ? WHERE id = ?", arguments: [name, id])
                        return
                    }
                    guard asset.storageMode == "managed" else { throw MutationError.invalidAssets }
                    let profile = index.deletingLastPathComponent()
                    let (_, assets) = try vaultLocation(db: db, profile: profile)
                    guard let original = resolveOriginal(id: id, path: asset.path, managed: true, identity: nil, assets: assets),
                          let state = try statIfPresent(original), isType(state, S_IFREG) else { throw CocoaError(.fileNoSuchFile) }
                    let target = original.deletingLastPathComponent().appendingPathComponent(name)
                    if target.path != original.path {
                        guard renamex_np(original.path, target.path, UInt32(RENAME_EXCL)) == 0 else {
                            let code = errno
                            if code == EEXIST { throw AssetRenameError.nameInUse }
                            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
                        }
                        moved = (original, target, FileState(state).identity)
                    }
                    let updatedPath = moved?.to.path ?? original.path
                    try db.execute(sql: "UPDATE assets SET name = ?, file_path = ? WHERE id = ?", arguments: [name, updatedPath, id])
                }
            } catch {
                if let moved {
                    guard let info = try? statIfPresent(moved.to), isType(info, S_IFREG),
                          FileState(info).identity == moved.identity,
                          renamex_np(moved.to.path, moved.from.path, UInt32(RENAME_EXCL)) == 0 else {
                        throw AssetRenameError.rollbackFailed(moved.to)
                    }
                }
                throw error
            }
        }
    }
}

func normalizedAssetTags(_ tags: [String]) -> [String] {
    var seen = Set<String>()
    return tags.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty && seen.insert($0).inserted }
}

private func encodeAssetTags(_ tags: [String]) throws -> String {
    String(decoding: try JSONEncoder().encode(normalizedAssetTags(tags)), as: UTF8.self)
}

private func modifyAssetTags(_ ids: Set<String>, db: Database, transform: ([String]) -> [String]) throws {
    let encoder = JSONEncoder()
    for id in ids {
        let json = try String.fetchOne(db, sql: "SELECT tags_json FROM assets WHERE id = ?", arguments: [id]) ?? "[]"
        let current = FastJSON.decodeStringArray(json)
        let updated = normalizedAssetTags(transform(current))
        if current != updated {
            let encoded = String(decoding: try encoder.encode(updated), as: UTF8.self)
            try db.execute(sql: "UPDATE assets SET tags_json = ? WHERE id = ?", arguments: [encoded, id])
        }
    }
}

func prepareProjects(_ db: Database) throws {
    try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS projects (
            id TEXT PRIMARY KEY, name TEXT NOT NULL, name_key TEXT NOT NULL UNIQUE,
            archived INTEGER NOT NULL DEFAULT 0, created_at INTEGER NOT NULL
        );
        CREATE TABLE IF NOT EXISTS project_categories (
            id TEXT PRIMARY KEY, project_id TEXT NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
            parent_id TEXT REFERENCES project_categories(id) ON DELETE CASCADE,
            name TEXT NOT NULL, name_key TEXT NOT NULL
        );
        CREATE UNIQUE INDEX IF NOT EXISTS project_category_name
            ON project_categories(project_id, COALESCE(parent_id, ''), name_key);
        CREATE TABLE IF NOT EXISTS project_assets (
            project_id TEXT NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
            asset_id TEXT NOT NULL REFERENCES assets(id) ON DELETE CASCADE,
            category_id TEXT REFERENCES project_categories(id) ON DELETE SET NULL,
            added_at INTEGER NOT NULL, PRIMARY KEY(project_id, asset_id)
        );
        CREATE INDEX IF NOT EXISTS project_assets_by_asset ON project_assets(asset_id);
        CREATE UNIQUE INDEX IF NOT EXISTS project_assets_by_project_and_asset ON project_assets(project_id, asset_id);
        """)
    if try !db.columns(in: "projects").contains(where: { $0.name == "created_at" }) {
        try db.execute(sql: "ALTER TABLE projects ADD COLUMN created_at INTEGER NOT NULL DEFAULT 0")
    }
    if try !db.columns(in: "project_assets").contains(where: { $0.name == "added_at" }) {
        try db.execute(sql: "ALTER TABLE project_assets ADD COLUMN added_at INTEGER NOT NULL DEFAULT 0")
    }
}

func checkProject(_ id: String, active: Bool, db: Database) throws {
    guard let archived = try Bool.fetchOne(db, sql: "SELECT archived FROM projects WHERE id = ?", arguments: [id]),
          !active || !archived else { throw ImportError.invalidTarget }
}

func checkCategory(_ id: String, project: String, db: Database) throws {
    guard try db.exists(sql: "SELECT 1 FROM project_categories WHERE id = ? AND project_id = ?", arguments: [id, project]) else {
        throw MutationError.invalidCategory
    }
}

func checkEmptyForDeletion(project: String, category: String? = nil, db: Database) throws {
    let hasChildren: Bool
    let hasMembers: Bool
    if let category {
        hasChildren = try db.exists(sql: "SELECT 1 FROM project_categories WHERE parent_id = ?", arguments: [category])
        hasMembers = try db.exists(sql: "SELECT 1 FROM project_assets WHERE project_id = ? AND category_id = ?",
                                   arguments: [project, category])
    } else {
        hasChildren = try db.exists(sql: "SELECT 1 FROM project_categories WHERE project_id = ?", arguments: [project])
        hasMembers = try db.exists(sql: "SELECT 1 FROM project_assets WHERE project_id = ?", arguments: [project])
    }
    guard !hasChildren, !hasMembers else { throw MutationError.deletionRequiresConfirmation }
}

func checkAssets(_ ids: Set<String>, db: Database) throws {
    guard !ids.isEmpty else { throw MutationError.invalidAssets }
    for id in ids {
        guard try db.exists(sql: "SELECT 1 FROM assets WHERE id = ?", arguments: [id]) else { throw MutationError.invalidAssets }
    }
}

func newIdentifier() -> String { UUID().uuidString.lowercased() }

private func checkedName(_ value: String) throws -> String {
    let name = value.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
    guard !name.isEmpty, name.utf16.count <= 80,
          !name.hasSuffix("."), name.range(of: #"[<>:"/\\|?*\x00-\x1f]"#, options: .regularExpression) == nil,
          name.range(of: #"^(con|prn|aux|nul|com[1-9]|lpt[1-9])(?:\.|$)"#, options: [.regularExpression, .caseInsensitive]) == nil else {
        throw MutationError.invalidName
    }
    return name
}

private func storeProject(_ id: String, value: String, db: Database) throws {
    let name = try checkedName(value)
    let key = name.lowercased()
    guard try !db.exists(sql: "SELECT 1 FROM projects WHERE name_key = ? AND id != ?", arguments: [key, id]) else {
        throw MutationError.duplicateName
    }
    try db.execute(sql: """
        INSERT INTO projects (id, name, name_key, created_at) VALUES (?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET name = excluded.name, name_key = excluded.name_key
        """, arguments: [id, name, key, nowMilliseconds()])
}

private func storeCategory(_ id: String, project: String, parent: String?, value: String, db: Database) throws {
    try checkProject(project, active: true, db: db)
    let name = try checkedName(value)
    let key = name.lowercased()
    var seen: Set<String> = [id]
    var next = parent
    while let ancestor = next {
        guard seen.insert(ancestor).inserted,
              let row = try Row.fetchOne(db, sql: "SELECT parent_id FROM project_categories WHERE project_id = ? AND id = ?",
                                         arguments: [project, ancestor]) else { throw MutationError.invalidCategory }
        next = row["parent_id"]
    }
    guard try !db.exists(sql: """
        SELECT 1 FROM project_categories WHERE project_id = ? AND parent_id IS ? AND name_key = ? AND id != ?
        """, arguments: [project, parent, key, id]) else { throw MutationError.duplicateName }
    try db.execute(sql: """
        INSERT INTO project_categories (id, project_id, parent_id, name, name_key) VALUES (?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET parent_id = excluded.parent_id, name = excluded.name, name_key = excluded.name_key
        """, arguments: [id, project, parent, name, key])
}

private extension Database {
    func exists(sql: String, arguments: StatementArguments) throws -> Bool {
        try Int.fetchOne(self, sql: sql, arguments: arguments) != nil
    }
}
