import Darwin
import Foundation
import GRDB
import os
import SQLite3

private let snapshotRevisionCounter = OSAllocatedUnfairLock<UInt64>(initialState: 0)

func nextSnapshotRevision() -> UInt64 {
    snapshotRevisionCounter.withLock { value in
        value &+= 1
        return value
    }
}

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
    public let hasAlpha: Bool?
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
            generation = FastJSON.decodeGenerationMetadata(generationJSON)
        } else { generation = nil }
        fileIdentity = row["file_identity"]
        contentHash = row["sha256"]
        fileModified = row["file_modified"]
        fileChanged = row["file_changed"]
        currentVersion = row["current_version"]
        versionCount = (row["version_count"] as Int?) ?? (currentVersion == nil ? 0 : 1)
        hasUnconfirmedOriginal = (row["file_status"] as String?) == "pending_version"
        hasAlpha = (row["has_alpha"] as Int?).map { $0 != 0 }
        let tagsJSON: String = row["tags_json"]
        tags = FastJSON.decodeStringArray(tagsJSON)
    }

    init(
        id: String, name: String, path: String, thumbnailPath: String, mimeType: String,
        width: Int, height: Int, size: Int64, importedAt: Int64, rating: Int,
        reviewStatus: String, favorite: Bool, tags: [String], notes: String,
        storageMode: String, generation: ImageGenerationMetadata?, durationMS: Int64?,
        currentVersion: Int?, versionCount: Int, hasUnconfirmedOriginal: Bool,
        hasAlpha: Bool?, fileIdentity: String?, contentHash: String?,
        fileModified: String?, fileChanged: String?
    ) {
        self.id = id
        self.name = name
        self.path = path
        self.thumbnailPath = thumbnailPath
        self.mimeType = mimeType
        self.width = width
        self.height = height
        self.size = size
        self.importedAt = importedAt
        self.rating = rating
        self.reviewStatus = reviewStatus
        self.favorite = favorite
        self.tags = tags
        self.notes = notes
        self.storageMode = storageMode
        self.generation = generation
        self.durationMS = durationMS
        self.currentVersion = currentVersion
        self.versionCount = versionCount
        self.hasUnconfirmedOriginal = hasUnconfirmedOriginal
        self.hasAlpha = hasAlpha
        self.fileIdentity = fileIdentity
        self.contentHash = contentHash
        self.fileModified = fileModified
        self.fileChanged = fileChanged
    }

    static func fromIndexedRow(_ row: Row) -> LibraryAsset {
        LibraryAsset(indexed: row)
    }

    private init(indexed row: Row) {
        id = row[0]
        name = row[1]
        path = row[2]
        thumbnailPath = row[3]
        mimeType = row[4]
        width = row[5]
        height = row[6]
        size = row[7]
        importedAt = row[8]
        rating = row[9]
        reviewStatus = row[10]
        favorite = row[11]
        notes = row[12]
        let tagsJSON: String = row[13]
        tags = FastJSON.decodeStringArray(tagsJSON)
        fileIdentity = row[14]
        storageMode = row[15]
        if let generationJSON: String = row[16], !generationJSON.isEmpty {
            generation = FastJSON.decodeGenerationMetadata(generationJSON)
        } else { generation = nil }
        durationMS = row[17]
        contentHash = row[18]
        fileModified = row[19]
        currentVersion = row[20]
        hasUnconfirmedOriginal = (row[21] as String?) == "pending_version"
        fileChanged = row[22]
        hasAlpha = (row[23] as Int?).map { $0 != 0 }
        versionCount = (row[24] as Int?) ?? (currentVersion == nil ? 0 : 1)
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
    public let revision: UInt64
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

    let indexCache: LibraryIndexCache
    let thumbnailsURL: URL
    let assetsPath: String
    let thumbnailsPath: String
    let assetsIsCanonical: Bool
    let thumbnailsIsCanonical: Bool

    init(
        indexURL: URL,
        vaultURL: URL,
        assetsURL: URL,
        assets: [LibraryAsset],
        projects: [LibraryProject],
        categories: [LibraryCategory],
        memberships: [LibraryMembership],
        smartViews: [SmartView],
        projectCountByAsset: [String: Int],
        hasPendingVaultMove: Bool,
        originalBackups: [OriginalBackup],
        revision: UInt64 = nextSnapshotRevision()
    ) {
        self.revision = revision
        self.indexURL = indexURL
        self.vaultURL = vaultURL
        self.assetsURL = assetsURL
        self.assets = assets
        self.projects = projects
        self.categories = categories
        self.memberships = memberships
        self.smartViews = smartViews
        self.projectCountByAsset = projectCountByAsset
        self.hasPendingVaultMove = hasPendingVaultMove
        self.originalBackups = originalBackups
        self.indexCache = LibraryIndexCache()
        let thumbs = indexURL.deletingLastPathComponent().appendingPathComponent("thumbnails", isDirectory: true)
        self.thumbnailsURL = thumbs
        self.assetsPath = assetsURL.path
        self.thumbnailsPath = thumbs.path
        self.assetsIsCanonical = canonicalFileURL(assetsURL)?.path == self.assetsPath
        self.thumbnailsIsCanonical = canonicalFileURL(thumbs)?.path == self.thumbnailsPath
    }

    private init(
        replacingAssets nextAssets: [LibraryAsset],
        from base: LibrarySnapshot
    ) {
        self.revision = nextSnapshotRevision()
        self.indexURL = base.indexURL
        self.vaultURL = base.vaultURL
        self.assetsURL = base.assetsURL
        self.assets = nextAssets
        self.projects = base.projects
        self.categories = base.categories
        self.memberships = base.memberships
        self.smartViews = base.smartViews
        self.projectCountByAsset = base.projectCountByAsset
        self.hasPendingVaultMove = base.hasPendingVaultMove
        self.originalBackups = base.originalBackups
        self.indexCache = LibraryIndexCache()
        self.thumbnailsURL = base.thumbnailsURL
        self.assetsPath = base.assetsPath
        self.thumbnailsPath = base.thumbnailsPath
        self.assetsIsCanonical = base.assetsIsCanonical
        self.thumbnailsIsCanonical = base.thumbnailsIsCanonical
    }

    /// Returns a new snapshot with modified assets replaced in-place, preserving order and
    /// bumping `revision`. Returns `nil` if any updated asset ID does not exist in `self`.
    public func patching(updatedAssets: [LibraryAsset]) -> LibrarySnapshot? {
        guard !updatedAssets.isEmpty else { return self }
        let structIdx = indexCache.structural(for: self)
        var nextAssets = assets
        for updated in updatedAssets {
            guard let position = structIdx.assetIndexByID[updated.id] else { return nil }
            nextAssets[position] = updated
        }
        return LibrarySnapshot(replacingAssets: nextAssets, from: self)
    }

    public func asset(withID id: String) -> LibraryAsset? {
        guard let idx = indexCache.structural(for: self).assetIndexByID[id] else { return nil }
        return assets[idx]
    }

    public func memberships(forAsset id: String) -> [LibraryMembership] {
        indexCache.structural(for: self).membershipsByAsset[id] ?? []
    }

    public func memberships(forProject id: String) -> [LibraryMembership] {
        indexCache.structural(for: self).membershipsByProject[id] ?? []
    }

    public func categories(forProject id: String) -> [LibraryCategory] {
        indexCache.structural(for: self).categoriesByProject[id] ?? []
    }

    public func categoriesByParent(forProject id: String) -> [String?: [LibraryCategory]] {
        indexCache.structural(for: self).categoriesByParentByProject[id] ?? [:]
    }

    public func categorySubtreeCount(for categoryID: String) -> Int {
        indexCache.structural(for: self).categorySubtreeCounts[categoryID] ?? 0
    }

    public func project(withID id: String) -> LibraryProject? {
        indexCache.structural(for: self).projectByID[id]
    }

    public func category(withID id: String) -> LibraryCategory? {
        indexCache.structural(for: self).categoryByID[id]
    }

    public var unassignedCount: Int { indexCache.structural(for: self).unassignedCount }
    public var favoriteCount: Int { indexCache.structural(for: self).favoriteCount }
    public var legacyExternalCount: Int { indexCache.structural(for: self).legacyExternalCount }
    public var allKnownTags: [String] { indexCache.structural(for: self).allKnownTags }
    public var allKnownFormats: [(mime: String, label: String)] { indexCache.structural(for: self).allKnownFormats }

    public func smartViewCounts() -> [String: Int] {
        indexCache.smartViewCounts(for: self)
    }

    /// Releases rebuildable search/sort/category caches while keeping lightweight structural counts intact.
    public func evictTransientCaches() {
        indexCache.evictTransientCaches()
    }

    public func sortedByName(_ subset: [LibraryAsset], ascending: Bool) -> [LibraryAsset] {
        guard subset.count > 1 else { return subset }
        let sortData = indexCache.nameSortData(for: self)
        // Fast O(N) path when sorting the full snapshot without re-hashing or re-sorting.
        if subset.count == assets.count {
            var result: [LibraryAsset] = []
            result.reserveCapacity(assets.count)
            if ascending {
                for idx in sortData.order { result.append(assets[idx]) }
            } else {
                for idx in sortData.order.reversed() { result.append(assets[idx]) }
            }
            return result
        }
        let structIdx = indexCache.structural(for: self)
        let rank = sortData.rank
        var keyed: [(rank: Int, offset: Int)] = []
        keyed.reserveCapacity(subset.count)
        for offset in subset.indices {
            guard let assetIdx = structIdx.assetIndexByID[subset[offset].id] else {
                return subset.sorted {
                    let cmp = $0.name.localizedStandardCompare($1.name)
                    return ascending ? cmp == .orderedAscending : cmp == .orderedDescending
                }
            }
            keyed.append((rank: rank[assetIdx], offset: offset))
        }
        if ascending {
            keyed.sort { $0.rank < $1.rank }
        } else {
            keyed.sort { $0.rank > $1.rank }
        }
        var result: [LibraryAsset] = []
        result.reserveCapacity(subset.count)
        for item in keyed {
            result.append(subset[item.offset])
        }
        return result
    }

    public func matching(_ scope: LibraryScope, query: String) -> [LibraryAsset] {
        let parsedQuery = AssetSearchQuery.parse(query)
        let compiledQuery = parsedQuery.compiled

        if case .all = scope, compiledQuery.isEmpty {
            return assets
        }

        let allowedIDs: Set<String>?
        var compiledSmartView: CompiledSmartView?
        switch scope {
        case .all, .favorites, .unassigned:
            allowedIDs = nil
        case .smartView(let id):
            allowedIDs = nil
            guard let view = smartViews.first(where: { $0.id == id }) else { return [] }
            compiledSmartView = CompiledSmartView(view)
        case .project(let projectID):
            allowedIDs = indexCache.structural(for: self).assetIDsByProject[projectID] ?? []
        case .uncategorized(let projectID):
            allowedIDs = indexCache.structural(for: self).uncategorizedIDsByProject[projectID] ?? []
        case .category(let projectID, let categoryID):
            allowedIDs = indexCache.categoryAssetIDs(projectID: projectID, categoryID: categoryID, snapshot: self)
        }
        if let allowedIDs, allowedIDs.isEmpty { return [] }

        let needsAssigned = scope == .unassigned || compiledQuery.needsAssignmentSet || (compiledSmartView?.needsAssigned == true)
        let assigned = needsAssigned ? indexCache.structural(for: self).assignedAssetIDs : []
        let needsText = compiledQuery.needsSearchText || (compiledSmartView?.needsSearchText == true)
        let textIdx = needsText ? indexCache.searchText(for: self) : nil

        var matched: [LibraryAsset] = []
        matched.reserveCapacity(min(assets.count, allowedIDs?.count ?? assets.count))

        for i in assets.indices {
            let asset = assets[i]
            if let allowedIDs, !allowedIDs.contains(asset.id) { continue }
            switch scope {
            case .unassigned:
                if assigned.contains(asset.id) { continue }
            case .favorites:
                if !asset.favorite { continue }
            case .smartView:
                guard let view = compiledSmartView,
                      view.matches(asset, assetIndex: i, assigned: assigned, textIndex: textIdx) else { continue }
            default:
                break
            }
            if compiledQuery.matches(asset, assetIndex: i, assignedAssetIDs: assigned, textIndex: textIdx) {
                matched.append(asset)
            }
        }
        return matched
    }

    public func originalURL(for asset: LibraryAsset) -> URL? {
        if asset.storageMode == "managed", assetsIsCanonical {
            return resolveCanonicalManagedOriginal(id: asset.id, path: asset.path, assetsPath: assetsPath)
        }
        return resolveOriginal(id: asset.id, path: asset.path, managed: asset.storageMode == "managed",
                               identity: asset.fileIdentity, assets: assetsURL)
    }

    public func thumbnailURL(for asset: LibraryAsset) -> URL? {
        let path = asset.thumbnailPath
        guard path.hasPrefix("/"), !path.contains("\0") else { return nil }
        if thumbnailsIsCanonical {
            let rootPath = thumbnailsPath
            let rootLen = rootPath.utf8.count
            if path.utf8.count > rootLen + 1, path.hasPrefix(rootPath),
               path.utf8[path.utf8.index(path.utf8.startIndex, offsetBy: rootLen)] == 0x2F {
                let childStart = path.utf8.index(path.utf8.startIndex, offsetBy: rootLen + 1)
                let child = path[childStart...]
                if !child.isEmpty && child != "." && child != ".." && !child.utf8.contains(0x2F) {
                    guard let rootInfo = try? statIfPresentPath(rootPath), isType(rootInfo, S_IFDIR),
                          let fileInfo = try? statIfPresentPath(path), isType(fileInfo, S_IFREG) else { return nil }
                    return URL(fileURLWithPath: path, isDirectory: false)
                }
            }
        }
        guard let url = absoluteFileURL(path), let resolved = canonicalFileURL(url) else { return nil }
        guard resolved.path.hasPrefix(thumbnailsPath + "/"),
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
        if let opened = try queue.read({ db -> LibrarySnapshot? in
            let tables = try existingTables(in: db)
            let needsOriginal = try tables.contains("assetcrate_original_updates")
                && Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM assetcrate_original_updates WHERE phase < 2)") == true
            let needsVersion = try tables.contains("assetcrate_version_dirty")
                && Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM assetcrate_version_dirty)") == true
            if needsOriginal || needsVersion { return nil }
            return try snapshot(db: db, index: index, tables: tables)
        }) { return opened }
        try withWritableIndex(index, mirror: false) { _, _ in }
        return try queue.read { try snapshot(db: $0, index: index) }
    }

    public static func fetchAssets(ids: Set<String>, in url: URL) throws -> [LibraryAsset] {
        guard !ids.isEmpty else { return [] }
        let index = try existingIndex(url)
        return try reader(index).read { db in
            let tables = try existingTables(in: db)
            guard tables.contains("assets") else { throw LibraryError.invalidIndex }
            let columns = Set(try db.columns(in: "assets").map(\.name))
            let selectList = assetSelectColumns(columns: columns, hasVersions: tables.contains("asset_versions"))
            let idArray = Array(ids)
            var result: [LibraryAsset] = []
            result.reserveCapacity(idArray.count)
            let chunkSize = 500
            var offset = 0
            while offset < idArray.count {
                let end = min(offset + chunkSize, idArray.count)
                let slice = Array(idArray[offset..<end])
                let placeholders = Array(repeating: "?", count: slice.count).joined(separator: ", ")
                let batch = try fetchAssetRows(
                    db: db,
                    sql: "SELECT \(selectList) FROM assets WHERE id IN (\(placeholders))",
                    stringArgs: slice
                )
                result.append(contentsOf: batch)
                offset = end
            }
            return result
        }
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

    static func existingTables(in db: Database) throws -> Set<String> {
        Set(try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table'"))
    }

    private static func assetSelectColumns(columns: Set<String>, hasVersions: Bool) -> String {
        let optional = [
            ("file_identity", "NULL"), ("storage_mode", "'legacy_external'"),
            ("generation_json", "NULL"), ("duration_ms", "NULL"),
            ("sha256", "NULL"), ("file_modified", "NULL"),
            ("current_version", "NULL"), ("file_status", "NULL"), ("file_changed", "NULL"),
            ("has_alpha", "NULL"),
        ].map { name, fallback in columns.contains(name) ? name : "\(fallback) AS \(name)" }.joined(separator: ", ")
        let versionCountColumn = hasVersions
            ? "(SELECT COUNT(*) FROM asset_versions av WHERE av.asset_id = assets.id) AS version_count"
            : "0 AS version_count"
        return """
            id, name, file_path, thumbnail_path, mime_type, width, height, size,
            imported_at, rating, review_status, favorite, notes, tags_json,
            \(optional), \(versionCountColumn)
            """
    }

    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private static func fetchAssetRows(db: Database, sql: String, stringArgs: [String] = [], expectedCount: Int? = nil) throws -> [LibraryAsset] {
        guard let conn = db.sqliteConnection else {
            let cursor = try Row.fetchCursor(db, sql: sql, arguments: StatementArguments(stringArgs))
            var rows: [LibraryAsset] = []
            if let expectedCount, expectedCount > 0 { rows.reserveCapacity(expectedCount) }
            while let row = try cursor.next() { rows.append(.fromIndexedRow(row)) }
            return rows
        }
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(conn, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let stmt else {
            throw DatabaseError(resultCode: ResultCode(rawValue: rc), message: String(cString: sqlite3_errmsg(conn)), sql: sql)
        }
        defer { sqlite3_finalize(stmt) }
        for (idx, arg) in stringArgs.enumerated() {
            let bindRC = arg.withCString { cstr in
                sqlite3_bind_text(stmt, Int32(idx + 1), cstr, -1, sqliteTransient)
            }
            guard bindRC == SQLITE_OK else {
                throw DatabaseError(resultCode: ResultCode(rawValue: bindRC), message: String(cString: sqlite3_errmsg(conn)), sql: sql)
            }
        }

        @inline(__always)
        func colString(_ col: Int32) -> String {
            guard let ptr = sqlite3_column_text(stmt, col) else { return "" }
            let len = Int(sqlite3_column_bytes(stmt, col))
            if len == 0 { return "" }
            return String(decoding: UnsafeBufferPointer(start: ptr, count: len), as: UTF8.self)
        }

        @inline(__always)
        func colOptString(_ col: Int32) -> String? {
            if sqlite3_column_type(stmt, col) == SQLITE_NULL { return nil }
            guard let ptr = sqlite3_column_text(stmt, col) else { return nil }
            let len = Int(sqlite3_column_bytes(stmt, col))
            if len == 0 { return "" }
            return String(decoding: UnsafeBufferPointer(start: ptr, count: len), as: UTF8.self)
        }

        @inline(__always)
        func colOptInt(_ col: Int32) -> Int? {
            sqlite3_column_type(stmt, col) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(stmt, col))
        }

        @inline(__always)
        func colOptInt64(_ col: Int32) -> Int64? {
            sqlite3_column_type(stmt, col) == SQLITE_NULL ? nil : sqlite3_column_int64(stmt, col)
        }

        var assets: [LibraryAsset] = []
        let initialCapacity = expectedCount ?? (stringArgs.isEmpty ? 256 : stringArgs.count)
        if initialCapacity > 0 { assets.reserveCapacity(initialCapacity) }
        while true {
            let step = sqlite3_step(stmt)
            if step == SQLITE_ROW {
                let currentVersion = colOptInt(20)
                let fileStatus = colOptString(21)
                let hasAlphaInt = colOptInt(23)
                let versionCount = colOptInt(24) ?? (currentVersion == nil ? 0 : 1)
                let genRaw = colOptString(16)
                let generation: ImageGenerationMetadata?
                if let genRaw, !genRaw.isEmpty {
                    generation = FastJSON.decodeGenerationMetadata(genRaw)
                } else {
                    generation = nil
                }
                let tags = FastJSON.decodeStringArray(colString(13))
                assets.append(LibraryAsset(
                    id: colString(0),
                    name: colString(1),
                    path: colString(2),
                    thumbnailPath: colString(3),
                    mimeType: colString(4),
                    width: Int(sqlite3_column_int64(stmt, 5)),
                    height: Int(sqlite3_column_int64(stmt, 6)),
                    size: sqlite3_column_int64(stmt, 7),
                    importedAt: sqlite3_column_int64(stmt, 8),
                    rating: Int(sqlite3_column_int64(stmt, 9)),
                    reviewStatus: colString(10),
                    favorite: sqlite3_column_int64(stmt, 11) != 0,
                    tags: tags,
                    notes: colString(12),
                    storageMode: colString(15),
                    generation: generation,
                    durationMS: colOptInt64(17),
                    currentVersion: currentVersion,
                    versionCount: versionCount,
                    hasUnconfirmedOriginal: fileStatus == "pending_version",
                    hasAlpha: hasAlphaInt.map { $0 != 0 },
                    fileIdentity: colOptString(14),
                    contentHash: colOptString(18),
                    fileModified: colOptString(19),
                    fileChanged: colOptString(22)
                ))
            } else if step == SQLITE_DONE {
                break
            } else {
                throw DatabaseError(resultCode: ResultCode(rawValue: step), message: String(cString: sqlite3_errmsg(conn)), sql: sql)
            }
        }
        return assets
    }

    static func snapshot(db: Database, index: URL, tables providedTables: Set<String>? = nil) throws -> LibrarySnapshot {
        let tables = try providedTables ?? existingTables(in: db)
        guard tables.contains("assets") else { throw LibraryError.invalidIndex }
        let columns = Set(try db.columns(in: "assets").map(\.name))
        let selectList = assetSelectColumns(columns: columns, hasVersions: tables.contains("asset_versions"))

        let assetCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM assets") ?? 0
        let assets = try fetchAssetRows(db: db, sql: """
            SELECT \(selectList)
            FROM assets ORDER BY imported_at DESC, id DESC
            """, expectedCount: assetCount)

        var projects: [LibraryProject] = []
        if tables.contains("projects") {
            let cursor = try Row.fetchCursor(db, sql: "SELECT id, name, archived FROM projects ORDER BY archived, name_key, id")
            while let row = try cursor.next() {
                projects.append(LibraryProject(id: row[0], name: row[1], archived: row[2]))
            }
        }

        var categories: [LibraryCategory] = []
        if tables.contains("project_categories") {
            let cursor = try Row.fetchCursor(db, sql: "SELECT id, project_id, parent_id, name FROM project_categories ORDER BY name_key, id")
            while let row = try cursor.next() {
                categories.append(LibraryCategory(id: row[0], projectID: row[1], parentID: row[2], name: row[3]))
            }
        }

        var memberships: [LibraryMembership] = []
        var counts: [String: Int] = [:]
        if tables.contains("project_assets") {
            let memberCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM project_assets") ?? 0
            if memberCount > 0 {
                memberships.reserveCapacity(memberCount)
                counts.reserveCapacity(min(assetCount, memberCount))
            }
            let cursor = try Row.fetchCursor(db, sql: "SELECT project_id, category_id, asset_id FROM project_assets")
            while let row = try cursor.next() {
                let assetID: String = row[2]
                memberships.append(LibraryMembership(projectID: row[0], categoryID: row[1], assetID: assetID))
                counts[assetID, default: 0] += 1
            }
        }

        let smartViews = tables.contains("assetcrate_smart_views") ? try SmartViewStore.loadAll(db: db) : []
        let (vault, managed) = try vaultLocation(db: db, profile: index.deletingLastPathComponent(),
                                                 hasVaultTable: tables.contains("vault_location"))
        let pendingMove = try tables.contains("assetcrate_vault_move") &&
            Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM assetcrate_vault_move WHERE id = 1)") == true
        let backups = tables.contains("assetcrate_original_updates") ? try OriginalUpdate.backups(in: db) : []
        return LibrarySnapshot(indexURL: index, vaultURL: vault, assetsURL: managed, assets: assets,
                               projects: projects, categories: categories, memberships: memberships,
                               smartViews: smartViews,
                               projectCountByAsset: counts, hasPendingVaultMove: pendingMove,
                               originalBackups: backups)
    }

    static func vaultLocation(db: Database, profile: URL, hasVaultTable: Bool? = nil) throws -> (URL, URL) {
        let vaultTableExists = try hasVaultTable ?? db.tableExists("vault_location")
        if vaultTableExists,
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

func statIfPresentPath(_ path: String) throws -> stat? {
    var info = stat()
    if lstat(path, &info) == 0 { return info }
    if errno == ENOENT { return nil }
    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
}

func resolveCanonicalManagedOriginal(id: String, path: String, assetsPath: String) -> URL? {
    guard safeChild(id), path.hasPrefix("/"), !path.contains("\0") else { return nil }
    let assetDirPath = assetsPath + "/" + id
    let dirLen = assetDirPath.utf8.count
    guard path.utf8.count > dirLen + 1, path.hasPrefix(assetDirPath),
          path.utf8[path.utf8.index(path.utf8.startIndex, offsetBy: dirLen)] == 0x2F else { return nil }
    let fileStart = path.utf8.index(path.utf8.startIndex, offsetBy: dirLen + 1)
    let filename = path[fileStart...]
    guard !filename.isEmpty, filename != ".", filename != "..", !filename.utf8.contains(0x2F) else { return nil }
    guard let assetsInfo = try? statIfPresentPath(assetsPath), isType(assetsInfo, S_IFDIR),
          let dirInfo = try? statIfPresentPath(assetDirPath), isType(dirInfo, S_IFDIR),
          let fileInfo = try? statIfPresentPath(path), isType(fileInfo, S_IFREG) else { return nil }
    return URL(fileURLWithPath: path, isDirectory: false)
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
