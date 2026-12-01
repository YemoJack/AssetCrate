import Darwin
import Foundation
import GRDB

public struct PortableMetadataResult: Codable, Sendable {
    public internal(set) var assets = 0
    public internal(set) var problems: [String] = []
    public internal(set) var preservedIndexFiles: [String] = []
}

private struct PortableMembership: Codable {
    let projectId: String
    let categoryId: String?
    let addedAt: Int64
}

private struct PortableAsset: Codable {
    var schemaVersion = 1
    let assetId: String
    let filename: String
    let name: String
    let sha256: String?
    let originalSourcePath: String?
    let importedAt: Int64
    let tags: [String]
    let reviewStatus: String
    let rating: Int
    let favorite: Bool
    let notes: String
    let memberships: [PortableMembership]
}

private struct PortableCatalog: Codable {
    struct Project: Codable {
        let id: String
        let name: String
        let archived: Bool
        let createdAt: Int64
    }

    struct Category: Codable {
        let id: String
        let projectId: String
        let parentId: String?
        let name: String
    }

    var schemaVersion = 1
    let projects: [Project]
    let categories: [Category]

    func restore(db: Database) throws {
        guard schemaVersion == 1, Set(projects.map(\.id)).count == projects.count,
              Set(categories.map(\.id)).count == categories.count else { throw PortableMetadataError.invalid }
        let byID = Dictionary(uniqueKeysWithValues: categories.map { ($0.id, $0) })
        let projectIDs = Set(projects.map(\.id))
        for category in categories {
            guard projectIDs.contains(category.projectId) else { throw PortableMetadataError.invalid }
            var seen: Set<String> = [category.id]
            var next = category.parentId
            while let parentID = next {
                guard seen.insert(parentID).inserted, let parent = byID[parentID], parent.projectId == category.projectId
                else { throw PortableMetadataError.invalid }
                next = parent.parentId
            }
        }
        try db.execute(sql: "PRAGMA defer_foreign_keys = ON")
        for project in projects {
            try db.execute(sql: "INSERT INTO projects VALUES (?, ?, ?, ?, ?)",
                           arguments: [project.id, project.name, project.name.lowercased(), project.archived, project.createdAt])
        }
        for category in categories {
            try db.execute(sql: "INSERT INTO project_categories VALUES (?, ?, ?, ?, ?)",
                           arguments: [category.id, category.projectId, category.parentId, category.name, category.name.lowercased()])
        }
    }
}

private enum PortableMetadataError: LocalizedError {
    case invalid

    var errorDescription: String? { "旁置元数据缺失、格式无效，或不是 AssetCrate 写入的版本。" }
}

private let metadataName = "metadata.json"
private let catalogName = ".assetcrate-projects.json"

func preparePortableMetadata(_ db: Database) throws {
    try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS assetcrate_mirror_dirty (asset_id TEXT PRIMARY KEY NOT NULL);
        CREATE TABLE IF NOT EXISTS assetcrate_mirror_state (id INTEGER PRIMARY KEY CHECK(id = 1), catalog_dirty INTEGER NOT NULL);
        """)
    _ = try db.execute(sql: "INSERT OR IGNORE INTO assetcrate_mirror_state VALUES (1, 1)")
    if db.changesCount == 1 {
        try db.execute(sql: "INSERT OR IGNORE INTO assetcrate_mirror_dirty SELECT id FROM assets WHERE storage_mode = 'managed'")
    }
    try db.execute(sql: """
        CREATE TRIGGER IF NOT EXISTS assetcrate_mirror_asset_added AFTER INSERT ON assets
        WHEN NEW.storage_mode = 'managed' BEGIN
            INSERT OR REPLACE INTO assetcrate_mirror_dirty VALUES (NEW.id);
        END;
        CREATE TRIGGER IF NOT EXISTS assetcrate_mirror_asset_changed AFTER UPDATE ON assets
        WHEN NEW.storage_mode = 'managed' BEGIN
            INSERT OR REPLACE INTO assetcrate_mirror_dirty VALUES (NEW.id);
        END;
        CREATE TRIGGER IF NOT EXISTS assetcrate_mirror_asset_removed AFTER DELETE ON assets BEGIN
            DELETE FROM assetcrate_mirror_dirty WHERE asset_id = OLD.id;
        END;
        CREATE TRIGGER IF NOT EXISTS assetcrate_mirror_vault_changed AFTER UPDATE ON vault_location BEGIN
            UPDATE assetcrate_mirror_state SET catalog_dirty = 1 WHERE id = 1;
        END;
        """)
    for (operation, asset) in [("INSERT", "NEW"), ("UPDATE", "NEW"), ("DELETE", "OLD")] {
        let trigger = "assetcrate_mirror_membership_\(operation)"
        let legacyTrigger = try Int.fetchOne(db, sql: """
            SELECT 1 FROM sqlite_master WHERE type = 'trigger' AND name = ? AND instr(sql, 'INSERT OR REPLACE') > 0
            """, arguments: [trigger]) != nil
        if legacyTrigger { try db.execute(sql: "DROP TRIGGER \(trigger)") }
        // Foreign-key actions can override INSERT OR REPLACE in a trigger. Handle duplicates with UPSERT.
        try db.execute(sql: """
            CREATE TRIGGER IF NOT EXISTS \(trigger) AFTER \(operation) ON project_assets BEGIN
                INSERT INTO assetcrate_mirror_dirty SELECT id FROM assets
                    WHERE id = \(asset).asset_id AND storage_mode = 'managed'
                    ON CONFLICT(asset_id) DO NOTHING;
            END;
            """)
        for table in ["projects", "project_categories"] {
            try db.execute(sql: """
                CREATE TRIGGER IF NOT EXISTS assetcrate_mirror_\(table)_\(operation) AFTER \(operation) ON \(table) BEGIN
                    UPDATE assetcrate_mirror_state SET catalog_dirty = 1 WHERE id = 1;
                END;
                """)
        }
    }
}

func flushPortableMetadata(in index: URL, queue: DatabaseQueue) throws -> PortableMetadataResult {
    let profile = index.deletingLastPathComponent()
    let (vault, assets) = try queue.read { try LibraryStore.vaultLocation(db: $0, profile: profile) }
    let (dirty, catalogDirty) = try queue.read { db in
        (try String.fetchAll(db, sql: "SELECT asset_id FROM assetcrate_mirror_dirty ORDER BY asset_id"),
         try Bool.fetchOne(db, sql: "SELECT catalog_dirty FROM assetcrate_mirror_state WHERE id = 1") == true)
    }
    guard catalogDirty || !dirty.isEmpty else { return PortableMetadataResult() }
    try requireDirectory(vault, create: vault.path == profile.appendingPathComponent("vault").path)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    var result = PortableMetadataResult()
    if catalogDirty {
        do {
            let catalog = try queue.read { db in
                let projects = try Row.fetchAll(db, sql: "SELECT * FROM projects ORDER BY id").map {
                    PortableCatalog.Project(id: $0["id"], name: $0["name"], archived: $0["archived"], createdAt: $0["created_at"])
                }
                let categories = try Row.fetchAll(db, sql: "SELECT * FROM project_categories ORDER BY id").map {
                    PortableCatalog.Category(id: $0["id"], projectId: $0["project_id"], parentId: $0["parent_id"], name: $0["name"])
                }
                return PortableCatalog(projects: projects, categories: categories)
            }
            let url = vault.appendingPathComponent(catalogName)
            if try statIfPresent(url) != nil {
                guard try readPortable(PortableCatalog.self, from: url).schemaVersion == 1 else { throw PortableMetadataError.invalid }
            }
            try encoder.encode(catalog).write(to: url, options: .atomic)
            try queue.write { try $0.execute(sql: "UPDATE assetcrate_mirror_state SET catalog_dirty = 0 WHERE id = 1") }
        } catch { result.problems.append("\(catalogName) · \(error.localizedDescription)") }
    }

    for id in dirty {
        do {
            if try flushPortableAsset(id, in: assets, queue: queue) { result.assets += 1 }
        } catch { result.problems.append("\(id) · \(error.localizedDescription)") }
    }
    return result
}

func validatePortableAsset(_ id: String, beside original: URL) throws {
    let output = original.deletingLastPathComponent().appendingPathComponent(metadataName)
    if try statIfPresent(output) != nil {
        let current = try readPortable(PortableAsset.self, from: output)
        guard current.schemaVersion == 1, current.assetId == id else { throw PortableMetadataError.invalid }
    }
}

@discardableResult
func flushPortableAsset(_ id: String, in assets: URL, queue: DatabaseQueue) throws -> Bool {
    let item = try queue.read { db -> (PortableAsset, URL)? in
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM assets WHERE id = ? AND storage_mode = 'managed'", arguments: [id])
        else { return nil }
        let asset = LibraryAsset(row: row)
        guard safeChild(id), let original = absoluteFileURL(asset.path), canonicalFileURL(original)?.path == original.path,
              original.deletingLastPathComponent().path == assets.appendingPathComponent(id).path,
              let info = try statIfPresent(original), isType(info, S_IFREG) else { throw CocoaError(.fileNoSuchFile) }
        let memberships = try Row.fetchAll(db, sql: "SELECT * FROM project_assets WHERE asset_id = ? ORDER BY project_id",
                                           arguments: [id]).map {
            PortableMembership(projectId: $0["project_id"], categoryId: $0["category_id"], addedAt: $0["added_at"])
        }
        return (PortableAsset(assetId: id, filename: original.lastPathComponent, name: asset.name,
                              sha256: row["sha256"], originalSourcePath: row["original_source_path"], importedAt: asset.importedAt,
                              tags: asset.tags, reviewStatus: asset.reviewStatus, rating: asset.rating, favorite: asset.favorite,
                              notes: asset.notes, memberships: memberships), original)
    }
    if let (metadata, original) = item {
        try validatePortableAsset(id, beside: original)
        let output = original.deletingLastPathComponent().appendingPathComponent(metadataName)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(metadata).write(to: output, options: .atomic)
    }
    try queue.write { try $0.execute(sql: "DELETE FROM assetcrate_mirror_dirty WHERE asset_id = ?", arguments: [id]) }
    return item != nil
}

func removePortableMetadata(beside original: URL, assetId: String) throws {
    let output = original.deletingLastPathComponent().appendingPathComponent(metadataName)
    guard let metadata = try? readPortable(PortableAsset.self, from: output),
          metadata.schemaVersion == 1, metadata.assetId == assetId, metadata.filename == original.lastPathComponent else { return }
    try removeStagedFile(output)
}

private func readPortable<T: Decodable>(_ type: T.Type, from url: URL) throws -> T {
    guard let info = try statIfPresent(url), isType(info, S_IFREG), info.st_size <= 32 * 1024 * 1024,
          canonicalFileURL(url)?.path == url.path else { throw PortableMetadataError.invalid }
    return try JSONDecoder().decode(type, from: Data(contentsOf: url))
}

extension LibraryStore {
    public static func refreshPortableMetadata(in location: URL) throws -> PortableMetadataResult {
        try withWritableIndex(location, mirror: false) { index, queue in
            try queue.write { db in
                try db.execute(sql: """
                    INSERT OR IGNORE INTO assetcrate_mirror_dirty SELECT id FROM assets WHERE storage_mode = 'managed';
                    UPDATE assetcrate_mirror_state SET catalog_dirty = 1 WHERE id = 1;
                    """)
            }
            return try flushPortableMetadata(in: index, queue: queue)
        }
    }

    public static func rebuildIndex(from vaultDirectory: URL, to destination: URL) async throws -> PortableMetadataResult {
        try Task.checkCancellation()
        guard let vault = canonicalFileURL(vaultDirectory), let profile = canonicalFileURL(destination.deletingLastPathComponent()),
              safeChild(destination.lastPathComponent) else { throw LibraryError.invalidVault }
        let assets = vault.appendingPathComponent("assets", isDirectory: true)
        try requireDirectory(assets, create: false)
        let index = profile.appendingPathComponent(destination.lastPathComponent)
        let thumbnails = profile.appendingPathComponent("thumbnails", isDirectory: true)
        guard try statIfPresent(index) == nil else { throw CocoaError(.fileWriteFileExists) }
        let scratch = profile.appendingPathComponent(".assetcrate-prepare-\(newIdentifier())", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: scratch) }
        let staging = scratch.appendingPathComponent(".assetcrate-rebuild-\(newIdentifier()).sqlite")
        let fd = Darwin.open(staging.path, O_CREAT | O_EXCL | O_NOFOLLOW | O_WRONLY | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        Darwin.close(fd)
        var generated: [URL] = []
        var preparedThumbnails: [URL] = []
        var sources: [(URL, FileState, String)] = []
        var sidecars: [(URL, FileState)] = []
        var published = false
        defer {
            try? removeStagedFile(staging)
            if !published { for thumbnail in generated { try? removeStagedFile(thumbnail) } }
        }
        let queue = try DatabaseQueue(path: staging.path)
        defer { try? queue.close() }
        try await queue.write { db in
            try createAssetsTable(db)
            try prepareImportSchema(db, vault: vault, assets: assets)
            try prepareProjects(db)
        }
        var result = PortableMetadataResult()
        do {
            let catalogPath = vault.appendingPathComponent(catalogName)
            let (catalog, state) = try readStablePortable(PortableCatalog.self, from: catalogPath)
            try await queue.write { try catalog.restore(db: $0) }
            sidecars.append((catalogPath, state))
        } catch { result.problems.append("项目与分类 · \(error.localizedDescription)") }
        let directories = try FileManager.default.contentsOfDirectory(at: assets, includingPropertiesForKeys: nil,
                                                                      options: .skipsHiddenFiles)
        for dir in directories.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            try Task.checkCancellation()
            let id = dir.lastPathComponent
            guard safeChild(id), let info = try statIfPresent(dir), isType(info, S_IFDIR) else { continue }
            do {
                try requireDirectory(dir, create: false)
                let metadataPath = dir.appendingPathComponent(metadataName)
                let (item, metadataState) = try readStablePortable(PortableAsset.self, from: metadataPath)
                guard item.schemaVersion == 1, item.assetId == id, safeChild(item.filename), item.filename != metadataName,
                      AssetReview(rawValue: item.reviewStatus) != nil, (0...5).contains(item.rating)
                else { throw PortableMetadataError.invalid }
                let original = dir.appendingPathComponent(item.filename)
                guard let mime = mimeType(for: original), canonicalFileURL(original)?.path == original.path,
                      let info = try statIfPresent(original), isType(info, S_IFREG) else { throw CocoaError(.fileNoSuchFile) }
                let state = FileState(info)
                let prepared = try await prepareFile(original, mime: mime, state: state)
                guard item.sha256 == nil || item.sha256 == prepared.hash else { throw ImportError.sourceChanged }
                let basename = newIdentifier() + "." + AssetMedia.thumbnailExtension(for: mime)
                let stagedThumbnail = scratch.appendingPathComponent(basename)
                var saved = false
                defer { if !saved { try? removeStagedFile(stagedThumbnail) } }
                let produced = try AssetMedia.writeThumbnail(prepared.media, to: stagedThumbnail)
                let thumbnailPath = produced.isEmpty ? "" : thumbnails.appendingPathComponent(basename).path
                let missing = try await queue.write { db in
                    try restorePortableAsset(item, original: original, mime: mime, derived: prepared.media,
                                             thumbnailPath: thumbnailPath, state: state, hash: prepared.hash,
                                             generation: prepared.generation, db: db)
                }
                if !produced.isEmpty { preparedThumbnails.append(stagedThumbnail) }
                sources.append((original, state, prepared.hash))
                sidecars.append((metadataPath, metadataState))
                saved = true
                result.assets += 1
                result.problems.append(contentsOf: missing.map { "\(id) · 无法恢复项目归属 \($0)" })
            } catch is CancellationError {
                throw CancellationError()
            } catch { result.problems.append("\(id) · \(error.localizedDescription)") }
        }
        try queue.close()
        return try LibraryWriteLease.withExclusiveAccess(to: index) {
            try Task.checkCancellation()
            guard try statIfPresent(index) == nil else { throw CocoaError(.fileWriteFileExists) }
            for (original, state, hash) in sources {
                try Task.checkCancellation()
                guard try state.matches(original), try sha256(original) == hash, try state.matches(original) else {
                    throw ImportError.sourceChanged
                }
            }
            let currentDirectories = try FileManager.default.contentsOfDirectory(at: assets, includingPropertiesForKeys: nil,
                                                                                 options: .skipsHiddenFiles)
            guard Set(currentDirectories) == Set(directories) else { throw ImportError.sourceChanged }
            for (sidecar, state) in sidecars {
                guard try state.matches(sidecar) else { throw ImportError.sourceChanged }
            }
            try requireDirectory(thumbnails, create: true)
            for staged in preparedThumbnails {
                try Task.checkCancellation()
                let output = thumbnails.appendingPathComponent(staged.lastPathComponent)
                guard link(staged.path, output.path) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                generated.append(output)
            }
            try Task.checkCancellation()
            var preserved: [(original: URL, backup: URL)] = []
            defer {
                if !published {
                    for (original, backup) in preserved.reversed() { _ = renamex_np(backup.path, original.path, UInt32(RENAME_EXCL)) }
                }
            }
            for suffix in ["-wal", "-shm", "-journal"] {
                let orphan = URL(fileURLWithPath: index.path + suffix)
                guard let info = try statIfPresent(orphan) else { continue }
                guard isType(info, S_IFREG) else { throw MutationError.unsafeDirectory }
                let backup = profile.appendingPathComponent(".assetcrate-recovery-\(newIdentifier())\(suffix)")
                guard renamex_np(orphan.path, backup.path, UInt32(RENAME_EXCL)) == 0
                else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                preserved.append((orphan, backup))
            }
            try Task.checkCancellation()
            guard link(staging.path, index.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            published = true
            result.preservedIndexFiles = preserved.map { $0.backup.path }
            return result
        }
    }
}

private func readStablePortable<T: Decodable>(_ type: T.Type, from url: URL) throws -> (T, FileState) {
    guard let info = try statIfPresent(url), isType(info, S_IFREG) else { throw PortableMetadataError.invalid }
    let state = FileState(info)
    let result = try readPortable(type, from: url)
    guard try state.matches(url) else { throw ImportError.sourceChanged }
    return (result, state)
}

private func restorePortableAsset(_ item: PortableAsset, original: URL, mime: String, derived: PreparedMedia,
                                  thumbnailPath: String, state: FileState, hash: String, generation: String, db: Database) throws -> [String] {
    let labels = String(decoding: try JSONEncoder().encode(item.tags), as: UTF8.self)
    try db.execute(sql: """
        INSERT INTO assets (id, name, file_path, mime_type, size, width, height, thumbnail_path, review_status, imported_at,
            file_identity, sha256, storage_mode, original_source_path, file_status, favorite, rating, notes, tags_json,
            generation_json, duration_ms, file_modified)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'managed', ?, 'ok', ?, ?, ?, ?, ?, ?, ?)
        """, arguments: [item.assetId, item.name, original.path, mime, state.size, derived.width, derived.height, thumbnailPath,
                          item.reviewStatus, item.importedAt, state.identity, hash, item.originalSourcePath,
                          item.favorite, item.rating, item.notes, labels, generation, derived.durationMS, state.modification])
    var missing: [String] = []
    for membership in item.memberships {
        do {
            try checkProject(membership.projectId, active: false, db: db)
            if let category = membership.categoryId { try checkCategory(category, project: membership.projectId, db: db) }
        } catch {
            missing.append(membership.projectId)
            continue
        }
        try db.execute(sql: "INSERT OR IGNORE INTO project_assets VALUES (?, ?, ?, ?)",
                       arguments: [membership.projectId, item.assetId, membership.categoryId, membership.addedAt])
    }
    return missing
}
