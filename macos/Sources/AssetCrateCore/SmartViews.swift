import Foundation
import GRDB

public struct SmartViewFilter: Codable, Equatable, Hashable, Sendable {
    public var mediaKind: AssetMediaKind?
    public var format: String?
    public var tag: String?
    public var minRating: Int
    public var favoritesOnly: Bool

    public init(mediaKind: AssetMediaKind? = nil, format: String? = nil, tag: String? = nil,
                minRating: Int = 0, favoritesOnly: Bool = false) {
        self.mediaKind = mediaKind
        self.format = format
        self.tag = tag
        self.minRating = minRating
        self.favoritesOnly = favoritesOnly
    }

    private enum CodingKeys: String, CodingKey {
        case mediaKind, format, tag, minRating, favoritesOnly
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        mediaKind = try container.decodeIfPresent(AssetMediaKind.self, forKey: .mediaKind)
        format = try container.decodeIfPresent(String.self, forKey: .format)
        tag = try container.decodeIfPresent(String.self, forKey: .tag)
        minRating = try container.decodeIfPresent(Int.self, forKey: .minRating) ?? 0
        favoritesOnly = try container.decodeIfPresent(Bool.self, forKey: .favoritesOnly) ?? false
    }

    public var isEmpty: Bool {
        let clean = normalized()
        return clean.mediaKind == nil && clean.format == nil && clean.tag == nil
            && clean.minRating == 0 && !clean.favoritesOnly
    }

    public func normalized() -> SmartViewFilter {
        let cleanFormat = format?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTag = tag?.trimmingCharacters(in: .whitespacesAndNewlines)
        return SmartViewFilter(
            mediaKind: mediaKind,
            format: cleanFormat?.isEmpty == true ? nil : cleanFormat,
            tag: cleanTag?.isEmpty == true ? nil : cleanTag,
            minRating: min(5, max(0, minRating)),
            favoritesOnly: favoritesOnly
        )
    }

    public func matches(_ asset: LibraryAsset) -> Bool {
        CompiledSmartViewFilter(self).matches(asset, assetIndex: nil, textIndex: nil)
    }
}

struct CompiledSmartViewFilter: Sendable {
    let mediaKind: AssetMediaKind?
    let foldedFormat: String?
    let foldedTag: String?
    let minRating: Int
    let favoritesOnly: Bool

    init(_ filter: SmartViewFilter) {
        let clean = filter.normalized()
        self.mediaKind = clean.mediaKind
        self.foldedFormat = clean.format?.lowercased()
        self.foldedTag = clean.tag.map { foldNormalizedLower($0) }
        self.minRating = clean.minRating
        self.favoritesOnly = clean.favoritesOnly
    }

    var needsSearchText: Bool { foldedTag != nil }

    func matches(_ asset: LibraryAsset, assetIndex: Int?, textIndex: LibraryIndexCache.SearchTextIndex?) -> Bool {
        if favoritesOnly, !asset.favorite { return false }
        if minRating > 0, asset.rating < minRating { return false }
        if let kind = mediaKind, asset.mediaKind != kind { return false }
        if let mime = foldedFormat, asset.mimeType.lowercased() != mime { return false }
        if let requiredTag = foldedTag {
            if let assetIndex, let textIndex {
                guard textIndex.foldedTags[assetIndex].contains(requiredTag) else { return false }
            } else {
                guard asset.tags.contains(where: { foldNormalizedLower($0) == requiredTag }) else { return false }
            }
        }
        return true
    }
}

struct CompiledSmartView: Sendable {
    let filter: CompiledSmartViewFilter
    let query: CompiledSearchQuery

    init(_ view: SmartView) {
        self.filter = CompiledSmartViewFilter(view.filter)
        self.query = AssetSearchQuery.parse(view.query).compiled
    }

    var needsSearchText: Bool { filter.needsSearchText || query.needsSearchText }
    var needsAssigned: Bool { query.needsAssignmentSet }

    func matches(_ asset: LibraryAsset, assetIndex: Int, assigned: Set<String>,
                 textIndex: LibraryIndexCache.SearchTextIndex?) -> Bool {
        guard filter.matches(asset, assetIndex: assetIndex, textIndex: textIndex) else { return false }
        return query.matches(asset, assetIndex: assetIndex, assignedAssetIDs: assigned, textIndex: textIndex)
    }
}

public struct SmartView: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public var name: String
    public var symbol: String
    public var query: String
    public var filter: SmartViewFilter
    public var sortOrder: Int
    public let createdAt: Int64
    public let updatedAt: Int64

    public static let defaultSymbol = "line.3.horizontal.decrease.circle"

    public init(id: String, name: String, symbol: String = SmartView.defaultSymbol, query: String = "",
                filter: SmartViewFilter = .init(), sortOrder: Int = 0, createdAt: Int64, updatedAt: Int64) {
        self.id = id
        self.name = name
        self.symbol = symbol
        self.query = query
        self.filter = filter.normalized()
        self.sortOrder = sortOrder
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public func matches(_ asset: LibraryAsset, assignedAssetIDs: Set<String>) -> Bool {
        guard filter.matches(asset) else { return false }
        let parsed = AssetSearchQuery.parse(query)
        return parsed.matches(asset, assignedAssetIDs: assignedAssetIDs)
    }
}

public struct SmartViewInput: Equatable, Sendable {
    public var id: String?
    public var name: String
    public var symbol: String
    public var query: String
    public var filter: SmartViewFilter
    public var sortOrder: Int?

    public init(id: String? = nil, name: String, symbol: String = SmartView.defaultSymbol,
                query: String = "", filter: SmartViewFilter = .init(), sortOrder: Int? = nil) {
        self.id = id
        self.name = name
        self.symbol = symbol
        self.query = query
        self.filter = filter
        self.sortOrder = sortOrder
    }
}

enum SmartViewError: LocalizedError {
    case invalidName, emptyCriteria, notFound

    var errorDescription: String? {
        switch self {
        case .invalidName: "智能视图名称不能为空。"
        case .emptyCriteria: "请至少设置搜索词或一项筛选条件。"
        case .notFound: "未找到指定的智能视图。"
        }
    }
}

extension LibraryStore {
    public static func smartViews(in location: URL) throws -> [SmartView] {
        let index = try existingIndex(location)
        return try reader(index).read { db in
            try SmartViewStore.loadAll(db: db)
        }
    }

    @discardableResult
    public static func saveSmartView(_ input: SmartViewInput, in location: URL) throws -> SmartView {
        let name = input.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw SmartViewError.invalidName }
        let query = input.query.trimmingCharacters(in: .whitespacesAndNewlines)
        let filter = input.filter.normalized()
        guard !query.isEmpty || !filter.isEmpty else { throw SmartViewError.emptyCriteria }
        let symbol = input.symbol.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? SmartView.defaultSymbol
            : input.symbol.trimmingCharacters(in: .whitespacesAndNewlines)

        return try withWritableIndex(location) { _, queue in
            try queue.write { db in
                try SmartViewStore.createSchema(in: db)
                let now = nowMilliseconds()
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                let filterJSON = String(decoding: try encoder.encode(filter), as: UTF8.self)

                if let existingID = input.id {
                    guard let existing = try Row.fetchOne(db, sql: """
                        SELECT sort_order, created_at FROM assetcrate_smart_views WHERE id = ?
                        """, arguments: [existingID]) else { throw SmartViewError.notFound }
                    let sortOrder = input.sortOrder ?? (existing["sort_order"] as Int)
                    let createdAt: Int64 = existing["created_at"]
                    try db.execute(sql: """
                        UPDATE assetcrate_smart_views
                        SET name = ?, symbol = ?, query = ?, filter_json = ?, sort_order = ?, updated_at = ?
                        WHERE id = ?
                        """, arguments: [name, symbol, query, filterJSON, sortOrder, now, existingID])
                    return SmartView(id: existingID, name: name, symbol: symbol, query: query,
                                     filter: filter, sortOrder: sortOrder, createdAt: createdAt, updatedAt: now)
                }

                let nextOrder: Int
                if let explicit = input.sortOrder {
                    nextOrder = explicit
                } else {
                    nextOrder = try Int.fetchOne(db, sql: """
                        SELECT COALESCE(MAX(sort_order) + 1, 0) FROM assetcrate_smart_views
                        """) ?? 0
                }
                let id = newIdentifier()
                try db.execute(sql: """
                    INSERT INTO assetcrate_smart_views (
                        id, name, symbol, query, filter_json, sort_order, created_at, updated_at
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                    """, arguments: [id, name, symbol, query, filterJSON, nextOrder, now, now])
                return SmartView(id: id, name: name, symbol: symbol, query: query,
                                 filter: filter, sortOrder: nextOrder, createdAt: now, updatedAt: now)
            }
        }
    }

    public static func deleteSmartView(id: String, in location: URL) throws {
        try withWritableIndex(location) { _, queue in
            try queue.write { db in
                try SmartViewStore.createSchema(in: db)
                try db.execute(sql: "DELETE FROM assetcrate_smart_views WHERE id = ?", arguments: [id])
                guard db.changesCount > 0 else { throw SmartViewError.notFound }
            }
        }
    }
}

enum SmartViewStore {
    static func createSchema(in db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS assetcrate_smart_views (
                id TEXT PRIMARY KEY,
                name TEXT NOT NULL,
                symbol TEXT NOT NULL DEFAULT 'line.3.horizontal.decrease.circle',
                query TEXT NOT NULL DEFAULT '',
                filter_json TEXT NOT NULL DEFAULT '{}',
                sort_order INTEGER NOT NULL DEFAULT 0,
                created_at INTEGER NOT NULL,
                updated_at INTEGER NOT NULL
            );
            """)
        if try db.tableExists("assetcrate_mirror_state") {
            for operation in ["INSERT", "UPDATE", "DELETE"] {
                try db.execute(sql: """
                    CREATE TRIGGER IF NOT EXISTS assetcrate_mirror_smart_views_\(operation)
                    AFTER \(operation) ON assetcrate_smart_views BEGIN
                        UPDATE assetcrate_mirror_state SET catalog_dirty = 1 WHERE id = 1;
                    END;
                    """)
            }
        }
    }

    static func loadAll(db: Database) throws -> [SmartView] {
        guard try db.tableExists("assetcrate_smart_views") else { return [] }
        return try Row.fetchAll(db, sql: """
            SELECT id, name, symbol, query, filter_json, sort_order, created_at, updated_at
            FROM assetcrate_smart_views
            ORDER BY sort_order ASC, created_at ASC, id ASC
            """).map(decodeRow)
    }

    static func restore(_ views: [SmartView], in db: Database) throws {
        guard !views.isEmpty else { return }
        try createSchema(in: db)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        for view in views {
            let filterJSON = String(decoding: try encoder.encode(view.filter.normalized()), as: UTF8.self)
            try db.execute(sql: """
                INSERT INTO assetcrate_smart_views (
                    id, name, symbol, query, filter_json, sort_order, created_at, updated_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [view.id, view.name, view.symbol, view.query, filterJSON,
                                 view.sortOrder, view.createdAt, view.updatedAt])
        }
    }

    private static func decodeRow(_ row: Row) -> SmartView {
        let filterRaw: String = row["filter_json"]
        let filter = (try? JSONDecoder().decode(SmartViewFilter.self, from: Data(filterRaw.utf8))) ?? SmartViewFilter()
        return SmartView(
            id: row["id"],
            name: row["name"],
            symbol: row["symbol"],
            query: row["query"],
            filter: filter,
            sortOrder: row["sort_order"],
            createdAt: row["created_at"],
            updatedAt: row["updated_at"]
        )
    }
}
