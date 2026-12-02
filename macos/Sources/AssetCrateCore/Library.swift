import Darwin
import Foundation
import GRDB
import SQLite3

public struct LibraryAsset: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let path: String
    public let thumbnailPath: String
    public let mimeType: String
    public let width: Int
    public let height: Int
    public let size: Int64
    public let importedAt: Int64
    public let rating: Int
    public let reviewStatus: String
    public let favorite: Bool
    public let tags: [String]
    public let notes: String
    public let storageMode: String
    public let generation: ImageGenerationMetadata?
    public let durationMS: Int64?
    public let currentVersion: Int?
    public let versionCount: Int
    public let hasUnconfirmedOriginal: Bool
    let fileIdentity: String?
    let contentHash: String?
    let fileModified: String?
    let fileChanged: String?

    public var mediaKind: AssetMediaKind { AssetMediaKind(mimeType: mimeType) }

    init(row: Row) {
        id = row["id"]
        name = row["name"]
        path = row["file_path"]
        thumbnailPath = row["thumbnail_path"]
        mimeType = row["mime_type"]
        width = row["width"]
        height = row["height"]
        size = row["size"]
        importedAt = row["imported_at"]
        rating = row["rating"]
        reviewStatus = row["review_status"]
        favorite = row["favorite"]
        notes = row["notes"]
        storageMode = row["storage_mode"]
        durationMS = row["duration_ms"]
        if let generationJSON: String = row["generation_json"], !generationJSON.isEmpty {
            generation = try? JSONDecoder().decode(ImageGenerationMetadata.self, from: Data(generationJSON.utf8))
        } else { generation = nil }
        fileIdentity = row["file_identity"]
        contentHash = row["sha256"]
        fileModified = row["file_modified"]
        fileChanged = row["file_changed"]
        currentVersion = row["current_version"]
        versionCount = (row["version_count"] as Int?) ?? (currentVersion == nil ? 0 : 1)
        hasUnconfirmedOriginal = (row["file_status"] as String?) == "pending_version"
        let tagsJSON: String = row["tags_json"]
        tags = (try? JSONDecoder().decode([String].self, from: Data(tagsJSON.utf8))) ?? []
    }
}

public struct LibraryProject: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let archived: Bool
}

public struct LibraryCategory: Identifiable, Equatable, Sendable {
    public let id: String
    public let projectID: String
    public let parentID: String?
    public let name: String
}

public struct LibraryMembership: Sendable {
    public let projectID: String
    public let categoryID: String?
    public let assetID: String
}

public enum LibraryScope: Hashable, Sendable {
    case all, unassigned, favorites
    case smartView(String)
    case project(String), uncategorized(String), category(String, String)
}

public struct LibrarySnapshot: Sendable {
    public let indexURL: URL
    public let vaultURL: URL
    public let assetsURL: URL
    public let assets: [LibraryAsset]
    public let projects: [LibraryProject]
    public let categories: [LibraryCategory]
    public let memberships: [LibraryMembership]
    public let smartViews: [SmartView]
    public let projectCountByAsset: [String: Int]
    public let hasPendingVaultMove: Bool
    public let originalBackups: [OriginalBackup]

    public func matching(_ scope: LibraryScope, query: String) -> [LibraryAsset] {
        let allowedIDs: Set<String>?
        var activeSmartView: SmartView?
        switch scope {
        case .all, .favorites, .unassigned:
            allowedIDs = nil
        case .smartView(let id):
            allowedIDs = nil
            activeSmartView = smartViews.first { $0.id == id }
        case .project(let projectID):
            allowedIDs = Set(memberships.filter { $0.projectID == projectID }.map(\.assetID))
        case .uncategorized(let projectID):
            allowedIDs = Set(memberships.filter { $0.projectID == projectID && $0.categoryID == nil }.map(\.assetID))
        case .category(let projectID, let categoryID):
            let children = Dictionary(grouping: categories.filter { $0.projectID == projectID }, by: \.parentID)
            var categoryIDs: Set<String> = [categoryID]
            var remaining = [categoryID]
            while let parent = remaining.popLast() {
                for child in children[parent] ?? [] where categoryIDs.insert(child.id).inserted {
                    remaining.append(child.id)
                }
            }
            allowedIDs = Set(memberships.filter { member in
                member.projectID == projectID && member.categoryID.map(categoryIDs.contains) == true
            }.map(\.assetID))
        }
        if case .smartView = scope, activeSmartView == nil { return [] }
        let parsedQuery = AssetSearchQuery.parse(query)
        let smartViewParsed = activeSmartView.map { AssetSearchQuery.parse($0.query) }
        let needsAssigned = scope == .unassigned || parsedQuery.needsAssignmentSet || (smartViewParsed?.needsAssignmentSet == true)
        let assigned = needsAssigned ? Set(memberships.map(\.assetID)) : []
        return assets.filter { asset in
            guard allowedIDs?.contains(asset.id) ?? true else { return false }
            switch scope {
            case .unassigned where assigned.contains(asset.id),
                 .favorites where !asset.favorite:
                return false
            case .smartView:
                guard let view = activeSmartView,
                      view.filter.matches(asset),
                      smartViewParsed?.matches(asset, assignedAssetIDs: assigned) != false else { return false }
            default:
                break
            }
            return parsedQuery.matches(asset, assignedAssetIDs: assigned)
        }
    }

    public func originalURL(for asset: LibraryAsset) -> URL? {
        resolveOriginal(id: asset.id, path: asset.path, managed: asset.storageMode == "managed",
                        identity: asset.fileIdentity, assets: assetsURL)
    }

    public func thumbnailURL(for asset: LibraryAsset) -> URL? {
        guard let url = absoluteFileURL(asset.thumbnailPath), let resolved = canonicalFileURL(url) else { return nil }
        let root = indexURL.deletingLastPathComponent().appendingPathComponent("thumbnails", isDirectory: true)
        guard resolved.path.hasPrefix(root.path + "/"),
              (try? resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return nil }
        return resolved
    }
}

public enum LibraryError: LocalizedError {
    case invalidIndex, invalidVault

    public var errorDescription: String? {
        switch self {
        case .invalidIndex: return "所选文件不是可读取的 AssetCrate 索引。"
        case .invalidVault: return "索引或配置中的托管库路径无效。"
        }
    }
}

public enum LibraryStore {
    public static let indexName = "dev-asset-vault.sqlite"

    public static func discover(in applicationSupport: URL) -> URL? {
        ["AssetCrate", "dev-asset-vault", "Electron"]
            .map { applicationSupport.appendingPathComponent($0, isDirectory: true).appendingPathComponent(indexName) }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    public static func open(_ url: URL) throws -> LibrarySnapshot {
        let index = try existingIndex(url)
        let queue = try reader(index)
        if let opened = try queue.read({ db in
            try OriginalUpdate.needsRecovery(in: db) || VersionStorage.needsRecovery(in: db) ? nil : snapshot(db: db, index: index)
        }) { return opened }
        try withWritableIndex(index, mirror: false) { _, _ in }
        return try queue.read { try snapshot(db: $0, index: index) }
    }

    public static func originalURL(for id: String, in url: URL) throws -> URL? {
        let index = try existingIndex(url)
        return try reader(index).read { db in
            let columns = Set(try db.columns(in: "assets").map(\.name))
            let storage = columns.contains("storage_mode") ? "storage_mode" : "'legacy_external' AS storage_mode"
            let identity = columns.contains("file_identity") ? "file_identity" : "NULL AS file_identity"
            guard let row = try Row.fetchOne(
                db, sql: "SELECT file_path, \(storage), \(identity) FROM assets WHERE id = ?", arguments: [id]
            ) else { return nil }
            let (_, assets) = try vaultLocation(db: db, profile: index.deletingLastPathComponent())
            return resolveOriginal(id: id, path: row["file_path"], managed: (row["storage_mode"] as String) == "managed",
                                   identity: row["file_identity"], assets: assets)
        }
    }

    static func reader(_ index: URL) throws -> DatabaseQueue {
        var configuration = Configuration()
        configuration.readonly = true
        configuration.busyMode = .timeout(2)
        do {
            return try DatabaseQueue(path: index.path, configuration: configuration)
        } catch let error as DatabaseError where error.resultCode == .SQLITE_CANTOPEN {
            // Some WAL indexes need a writable connection to initialize their sidecars after the last writer closes.
            // This temporary connection opens the existing database and only runs a schema query.
            var connection: OpaquePointer?
            let result = sqlite3_open_v2(index.path, &connection, SQLITE_OPEN_READWRITE, nil)
            defer { if let connection { sqlite3_close(connection) } }
            guard result == SQLITE_OK, let connection else { throw error }
            sqlite3_busy_timeout(connection, 2_000)
            guard sqlite3_exec(connection, "SELECT name FROM sqlite_master LIMIT 1", nil, nil, nil) == SQLITE_OK
            else { throw error }
            return try DatabaseQueue(path: index.path, configuration: configuration)
        }
    }

    public static func create(in directory: URL) throws -> URL {
        guard let profile = canonicalFileURL(directory) else { throw LibraryError.invalidIndex }
        try requireDirectory(profile, create: false)
        let index = profile.appendingPathComponent(indexName)
        return try LibraryWriteLease.withExclusiveAccess(to: index) {
            let fd = Darwin.open(index.path, O_CREAT | O_EXCL | O_NOFOLLOW | O_WRONLY | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            Darwin.close(fd)
            do {
                let queue = try DatabaseQueue(path: index.path)
                defer { try? queue.close() }
                try queue.write { try createAssetsTable($0) }
                return index
            } catch {
                try? removeStagedFile(index)
                throw error
            }
        }
    }

    static func createAssetsTable(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE assets (
                id TEXT PRIMARY KEY, name TEXT NOT NULL, file_path TEXT NOT NULL, mime_type TEXT NOT NULL,
                size INTEGER NOT NULL, width INTEGER NOT NULL, height INTEGER NOT NULL, thumbnail_path TEXT NOT NULL,
                review_status TEXT NOT NULL, rating INTEGER NOT NULL DEFAULT 0, favorite INTEGER NOT NULL DEFAULT 0,
                notes TEXT NOT NULL DEFAULT '', tags_json TEXT NOT NULL DEFAULT '[]', imported_at INTEGER NOT NULL
            )
            """)
    }

    static func existingIndex(_ url: URL) throws -> URL {
        guard let index = canonicalFileURL(url),
              (try? index.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
            throw LibraryError.invalidIndex
        }
        return index
    }

    static func snapshot(db: Database, index: URL) throws -> LibrarySnapshot {
        guard try db.tableExists("assets") else { throw LibraryError.invalidIndex }
        let columns = Set(try db.columns(in: "assets").map(\.name))
        let optional = [
            ("file_identity", "NULL"), ("storage_mode", "'legacy_external'"),
            ("generation_json", "NULL"), ("duration_ms", "NULL"),
            ("sha256", "NULL"), ("file_modified", "NULL"),
            ("current_version", "NULL"), ("file_status", "NULL"), ("file_changed", "NULL"),
        ].map { name, fallback in columns.contains(name) ? name : "\(fallback) AS \(name)" }.joined(separator: ", ")
        let versionCountColumn = try db.tableExists("asset_versions")
            ? "(SELECT COUNT(*) FROM asset_versions av WHERE av.asset_id = assets.id) AS version_count"
            : "0 AS version_count"
        let assets = try Row.fetchAll(db, sql: """
            SELECT id, name, file_path, thumbnail_path, mime_type, width, height, size,
                   imported_at, rating, review_status, favorite, notes, tags_json, \(optional), \(versionCountColumn)
            FROM assets ORDER BY imported_at DESC, id DESC
            """).map(LibraryAsset.init)
        let projects: [LibraryProject] = try db.tableExists("projects")
            ? Row.fetchAll(db, sql: "SELECT id, name, archived FROM projects ORDER BY archived, name_key, id")
                .map { LibraryProject(id: $0["id"], name: $0["name"], archived: $0["archived"]) }
            : []
        let categories: [LibraryCategory] = try db.tableExists("project_categories")
            ? Row.fetchAll(db, sql: "SELECT id, project_id, parent_id, name FROM project_categories ORDER BY name_key, id")
                .map { LibraryCategory(id: $0["id"], projectID: $0["project_id"], parentID: $0["parent_id"], name: $0["name"]) }
            : []
        let memberships: [LibraryMembership] = try db.tableExists("project_assets")
            ? Row.fetchAll(db, sql: "SELECT project_id, category_id, asset_id FROM project_assets")
                .map { LibraryMembership(projectID: $0["project_id"], categoryID: $0["category_id"], assetID: $0["asset_id"]) }
            : []
        let smartViews = try SmartViewStore.loadAll(db: db)
        let (vault, managed) = try vaultLocation(db: db, profile: index.deletingLastPathComponent())
        let pendingMove = try db.tableExists("assetcrate_vault_move") &&
            Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM assetcrate_vault_move WHERE id = 1)") == true
        let counts = memberships.reduce(into: [String: Int]()) { $0[$1.assetID, default: 0] += 1 }
        return LibrarySnapshot(indexURL: index, vaultURL: vault, assetsURL: managed, assets: assets,
                               projects: projects, categories: categories, memberships: memberships,
                               smartViews: smartViews,
                               projectCountByAsset: counts, hasPendingVaultMove: pendingMove,
                               originalBackups: try OriginalUpdate.backups(in: db))
    }

    static func vaultLocation(db: Database, profile: URL) throws -> (URL, URL) {
        if try db.tableExists("vault_location"),
           let row = try Row.fetchOne(db, sql: "SELECT root_path, assets_path FROM vault_location WHERE id = 1") {
            let rootPath: String = row["root_path"]
            let assetsPath: String = row["assets_path"]
            guard let root = absoluteFileURL(rootPath), let managed = absoluteFileURL(assetsPath),
                  managed.path.hasPrefix(root.path + "/") else { throw LibraryError.invalidVault }
            return (root, managed)
        }
        let configURL = profile.appendingPathComponent("config.json")
        guard FileManager.default.fileExists(atPath: configURL.path) else {
            let root = profile.appendingPathComponent("vault", isDirectory: true)
            return (root, root.appendingPathComponent("assets", isDirectory: true))
        }
        struct Config: Decodable { let vaultPath: String? }
        let config = try JSONDecoder().decode(Config.self, from: Data(contentsOf: configURL))
        let path = config.vaultPath ?? profile.appendingPathComponent("vault", isDirectory: true).path
        guard let root = absoluteFileURL(path) else { throw LibraryError.invalidVault }
        let resolved = canonicalFileURL(root) ?? root
        return (resolved, resolved.appendingPathComponent("assets", isDirectory: true))
    }
}

func resolveOriginal(id: String, path: String, managed: Bool, identity: String?, assets: URL) -> URL? {
    guard let url = absoluteFileURL(path), let resolved = canonicalFileURL(url) else { return nil }
    if managed {
        let directory = url.deletingLastPathComponent()
        guard directory.lastPathComponent == id, directory.deletingLastPathComponent().path == assets.path,
              resolved.path == url.path else { return nil }
    }
    guard let info = try? statIfPresent(resolved), isType(info, S_IFREG) else { return nil }
    if !managed, let identity, identity != FileState(info).identity { return nil }
    return resolved
}

func absoluteFileURL(_ path: String) -> URL? {
    guard path.hasPrefix("/"), !path.contains("\0") else { return nil }
    return URL(fileURLWithPath: path)
}

// Use canonical POSIX paths for the shared SQLite index. Foundation can
// shorten /private/tmp and /private/var even after resolving symlinks.
func canonicalFileURL(_ url: URL) -> URL? {
    guard url.isFileURL, let resolved = realpath(url.path, nil) else { return nil }
    defer { free(resolved) }
    return URL(fileURLWithPath: String(cString: resolved))
}
