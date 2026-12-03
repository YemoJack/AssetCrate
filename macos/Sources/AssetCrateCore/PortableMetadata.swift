import Darwin
import Foundation
import GRDB
import os

public struct PortableMetadataResult: Codable, Sendable {
    public internal(set) var assets = 0
    public internal(set) var problems: [String] = []
    public internal(set) var preservedIndexFiles: [String] = []
}

private struct PortableMembership: Codable, Sendable {
    let projectId: String
    let categoryId: String?
    let addedAt: Int64
}

private struct PortableAsset: Codable, Sendable {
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
    let smartViews: [SmartView]?

    func restore(db: Database) throws {
        guard schemaVersion == 1, Set(projects.map(\.id)).count == projects.count,
              Set(categories.map(\.id)).count == categories.count else { throw PortableMetadataError.invalid }
        if let smartViews {
            guard Set(smartViews.map(\.id)).count == smartViews.count else { throw PortableMetadataError.invalid }
        }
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
        if let smartViews, !smartViews.isEmpty {
            try SmartViewStore.restore(smartViews, in: db)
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
    if try db.tableExists("assetcrate_smart_views") {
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
                let smartViews = try SmartViewStore.loadAll(db: db)
                return PortableCatalog(projects: projects, categories: categories,
                                       smartViews: smartViews.isEmpty ? nil : smartViews)
            }
            let url = vault.appendingPathComponent(catalogName)
            if try statIfPresent(url) != nil {
                guard try readPortable(PortableCatalog.self, from: url).schemaVersion == 1 else { throw PortableMetadataError.invalid }
            }
            try encoder.encode(catalog).write(to: url, options: .atomic)
            try queue.write { try $0.execute(sql: "UPDATE assetcrate_mirror_state SET catalog_dirty = 0 WHERE id = 1") }
        } catch { result.problems.append("\(catalogName) · \(error.localizedDescription)") }
    }

    if !dirty.isEmpty {
        let flushed = try flushPortableAssets(dirty, in: assets, queue: queue, alsoClearVersionDirty: false)
        result.assets += flushed.flushed
        result.problems.append(contentsOf: flushed.problems)
    }
    return result
}

func flushPortableAssets(_ ids: [String], in assets: URL, queue: DatabaseQueue,
                         alsoClearVersionDirty: Bool = false) throws -> (flushed: Int, problems: [String], firstError: Error?) {
    guard !ids.isEmpty else { return (0, [], nil) }

    enum FlushWork {
        case clearOnly(String)
        case write(id: String, metadata: PortableAsset, original: URL)
        case preFailed(id: String, error: Error)
    }

    let workItems: [FlushWork] = try queue.read { db in
        var rowsByID: [String: (asset: LibraryAsset, sha256: String?, sourcePath: String?)] = [:]
        rowsByID.reserveCapacity(ids.count)
        var membershipsByID: [String: [PortableMembership]] = [:]
        membershipsByID.reserveCapacity(ids.count)

        let chunkSize = 500
        var offset = 0
        while offset < ids.count {
            let end = min(offset + chunkSize, ids.count)
            let slice = ids[offset..<end]
            let placeholders = Array(repeating: "?", count: slice.count).joined(separator: ", ")
            let args = StatementArguments(slice)

            let assetCursor = try Row.fetchCursor(
                db,
                sql: "SELECT * FROM assets WHERE id IN (\(placeholders)) AND storage_mode = 'managed'",
                arguments: args
            )
            while let row = try assetCursor.next() {
                let asset = LibraryAsset(row: row)
                rowsByID[asset.id] = (asset, row["sha256"], row["original_source_path"])
            }

            let memberCursor = try Row.fetchCursor(
                db,
                sql: "SELECT asset_id, project_id, category_id, added_at FROM project_assets WHERE asset_id IN (\(placeholders)) ORDER BY asset_id, project_id",
                arguments: args
            )
            while let row = try memberCursor.next() {
                let assetID: String = row[0]
                membershipsByID[assetID, default: []].append(
                    PortableMembership(projectId: row[1], categoryId: row[2], addedAt: row[3])
                )
            }
            offset = end
        }

        return ids.map { id in
            guard let found = rowsByID[id] else { return .clearOnly(id) }
            let asset = found.asset
            guard let storage = VersionStorage(asset: asset, assets: assets) else {
                return .preFailed(id: id, error: CocoaError(.fileNoSuchFile))
            }
            let original = storage.original
            let metadata = PortableAsset(
                assetId: id,
                filename: original.lastPathComponent,
                name: asset.name,
                sha256: found.sha256,
                originalSourcePath: found.sourcePath,
                importedAt: asset.importedAt,
                tags: asset.tags,
                reviewStatus: asset.reviewStatus,
                rating: asset.rating,
                favorite: asset.favorite,
                notes: asset.notes,
                memberships: membershipsByID[id] ?? []
            )
            return .write(id: id, metadata: metadata, original: original)
        }
    }

    enum ItemOutcome {
        case cleared(String)
        case written(String)
        case failed(id: String, error: Error)
    }

    var outcomes = [ItemOutcome?](repeating: nil, count: workItems.count)
    var writeIndices: [Int] = []
    writeIndices.reserveCapacity(workItems.count)
    for (idx, item) in workItems.enumerated() {
        switch item {
        case .clearOnly(let id):
            outcomes[idx] = .cleared(id)
        case .preFailed(let id, let error):
            outcomes[idx] = .failed(id: id, error: error)
        case .write:
            writeIndices.append(idx)
        }
    }

    func performWrite(index: Int, encoder: JSONEncoder) -> ItemOutcome {
        guard case let .write(id, metadata, original) = workItems[index] else {
            return outcomes[index]!
        }
        do {
            try requireDirectory(original.deletingLastPathComponent(), create: false)
            try validatePortableAsset(id, beside: original)
            let output = original.deletingLastPathComponent().appendingPathComponent(metadataName)
            try encoder.encode(metadata).write(to: output, options: .atomic)
            return .written(id)
        } catch {
            return .failed(id: id, error: error)
        }
    }

    if writeIndices.count == 1 {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let idx = writeIndices[0]
        outcomes[idx] = performWrite(index: idx, encoder: encoder)
    } else if writeIndices.count > 1 {
        let workerCount = min(4, writeIndices.count)
        let nextJob = OSAllocatedUnfairLock<Int>(initialState: 0)
        let resultsLock = OSAllocatedUnfairLock<[ItemOutcome?]>(initialState: outcomes)
        DispatchQueue.concurrentPerform(iterations: workerCount) { _ in
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            while true {
                let jobIdx = nextJob.withLock { i -> Int in
                    let cur = i; i += 1; return cur
                }
                guard jobIdx < writeIndices.count else { return }
                let itemIdx = writeIndices[jobIdx]
                autoreleasepool {
                    let outcome = performWrite(index: itemIdx, encoder: encoder)
                    resultsLock.withLock { $0[itemIdx] = outcome }
                }
            }
        }
        outcomes = resultsLock.withLock { $0 }
    }

    var succeededIDs: [String] = []
    succeededIDs.reserveCapacity(workItems.count)
    var flushedCount = 0
    var problems: [String] = []
    var firstError: Error?

    for outcome in outcomes.compactMap({ $0 }) {
        switch outcome {
        case .cleared(let id):
            succeededIDs.append(id)
        case .written(let id):
            succeededIDs.append(id)
            flushedCount += 1
        case .failed(let id, let error):
            if firstError == nil { firstError = error }
            problems.append("\(id) · \(error.localizedDescription)")
        }
    }

    if !succeededIDs.isEmpty {
        try queue.write { db in
            let chunkSize = 500
            var offset = 0
            while offset < succeededIDs.count {
                let end = min(offset + chunkSize, succeededIDs.count)
                let slice = succeededIDs[offset..<end]
                let placeholders = Array(repeating: "?", count: slice.count).joined(separator: ", ")
                let args = StatementArguments(slice)
                try db.execute(sql: "DELETE FROM assetcrate_mirror_dirty WHERE asset_id IN (\(placeholders))", arguments: args)
                if alsoClearVersionDirty {
                    try db.execute(sql: "DELETE FROM assetcrate_version_dirty WHERE asset_id IN (\(placeholders))", arguments: args)
                }
                offset = end
            }
        }
    }

    return (flushedCount, problems, firstError)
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
        guard let storage = VersionStorage(asset: asset, assets: assets) else { throw CocoaError(.fileNoSuchFile) }
        let original = storage.original
        try requireDirectory(original.deletingLastPathComponent(), create: false)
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
        var absentOriginals: [URL] = []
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
            try VersionStorage.createSchema(db)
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
        let sortedDirectories = directories.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })

        struct RebuiltDirectoryOutcome: Sendable {
            let index: Int
            let id: String
            let result: Result
            enum Result: Sendable {
                case skip
                case error(String)
                case restored(
                    item: PortableAsset,
                    original: URL,
                    mime: String,
                    derived: PreparedMedia,
                    thumbnailPath: String,
                    stagedThumbnail: URL?,
                    state: FileState?,
                    hash: String,
                    generation: String,
                    size: Int64,
                    currentVersion: Int?,
                    history: AssetVersionHistory?,
                    checks: [(URL, FileState, String)],
                    absentOriginal: URL?,
                    sidecars: [(URL, FileState)],
                    problems: [String]
                )
            }
        }

        let concurrencyLimit = AssetImageIO.recommendedDecodeConcurrency(
            itemCount: sortedDirectories.count,
            hasLargeMedia: false
        )
        let rebuiltEntries: [RebuiltDirectoryOutcome] = try await withThrowingTaskGroup(of: RebuiltDirectoryOutcome.self) { group in
            var collected: [RebuiltDirectoryOutcome] = []
            collected.reserveCapacity(sortedDirectories.count)
            var nextIdx = 0

            func enqueue(_ idx: Int) {
                let dir = sortedDirectories[idx]
                group.addTask {
                    try Task.checkCancellation()
                    let id = dir.lastPathComponent
                    guard safeChild(id), let info = try statIfPresent(dir), isType(info, S_IFDIR) else {
                        return RebuiltDirectoryOutcome(index: idx, id: id, result: .skip)
                    }
                    do {
                        try requireDirectory(dir, create: false)
                        let metadataPath = dir.appendingPathComponent(metadataName)
                        let (item, metadataState) = try readStablePortable(PortableAsset.self, from: metadataPath)
                        guard item.schemaVersion == 1, item.assetId == id, safeChild(item.filename), item.filename != metadataName,
                              AssetReview(rawValue: item.reviewStatus) != nil, (0...5).contains(item.rating)
                        else { throw PortableMetadataError.invalid }
                        let original = dir.appendingPathComponent(item.filename)
                        guard let mime = mimeType(for: original) else { throw PortableMetadataError.invalid }
                        let state = try originalFileState(original)
                        let storage = VersionStorage(original: original)
                        var checks: [(URL, FileState, String)] = []
                        var localProblems: [String] = []
                        var history: AssetVersionHistory?
                        var manifestState: FileState?
                        var currentObject: (url: URL, state: FileState)?
                        var verifiedObjects: [String: (url: URL, state: FileState)] = [:]
                        var invalidObjects: Set<String> = []
                        if let (manifest, fileState) = try storage.readHistory(for: id) {
                            history = manifest
                            manifestState = fileState
                            for version in manifest.versions {
                                if verifiedObjects[version.objectPath] == nil, !invalidObjects.contains(version.objectPath) {
                                    do {
                                        let object = try storage.verifiedObject(version)
                                        checks.append((object.url, object.state, version.sha256))
                                        verifiedObjects[version.objectPath] = object
                                    } catch is CancellationError {
                                        throw CancellationError()
                                    } catch { invalidObjects.insert(version.objectPath) }
                                }
                                if let object = verifiedObjects[version.objectPath], object.state.size == version.size {
                                    if version.number == manifest.current { currentObject = object }
                                } else {
                                    localProblems.append("\(id) · \(AssetVersionError.unavailable(version.number).localizedDescription)")
                                }
                            }
                        }

                        let current = history?.versions.last
                        let workingHash: String?
                        if let state {
                            let observedHash = try sha256(original)
                            guard try state.matches(original) else { throw ImportError.sourceChanged }
                            workingHash = observedHash
                            checks.append((original, state, observedHash))
                        } else {
                            workingHash = nil
                        }
                        let hash: String
                        let derived: PreparedMedia
                        let generation: String
                        if let current {
                            hash = current.sha256
                            if let currentObject {
                                let prepared = try await prepareFile(currentObject.url, mime: mime,
                                                                     state: currentObject.state, precomputedHash: hash)
                                guard prepared.hash == hash else { throw ImportError.sourceChanged }
                                derived = prepared.media
                                generation = prepared.generation
                            } else if workingHash == hash, let state {
                                let prepared = try await prepareFile(original, mime: mime, state: state, precomputedHash: hash)
                                guard prepared.hash == hash else { throw ImportError.sourceChanged }
                                derived = prepared.media
                                generation = prepared.generation
                            } else {
                                derived = PreparedMedia(width: current.width, height: current.height, durationMS: current.durationMS)
                                generation = ""
                            }
                            if workingHash != hash { localProblems.append("\(id) · 工作文件有待确认，已保留磁盘内容。") }
                        } else if let indexedHash = item.sha256, indexedHash != workingHash {
                            hash = indexedHash
                            derived = PreparedMedia()
                            generation = ""
                            localProblems.append("\(id) · 工作文件与旧索引不一致，正等待确认首个版本。")
                        } else {
                            guard let state, let workingHash else { throw CocoaError(.fileNoSuchFile) }
                            let prepared = try await prepareFile(original, mime: mime, state: state, precomputedHash: workingHash)
                            guard prepared.hash == workingHash else { throw ImportError.sourceChanged }
                            hash = workingHash
                            derived = prepared.media
                            generation = prepared.generation
                        }

                        let basename = newIdentifier() + "." + AssetMedia.thumbnailExtension(for: mime)
                        let stagedThumbnail = scratch.appendingPathComponent(basename)
                        let produced = try AssetMedia.writeThumbnail(derived, to: stagedThumbnail)
                        let thumbnailPath = produced.isEmpty ? "" : thumbnails.appendingPathComponent(basename).path
                        var itemSidecars: [(URL, FileState)] = [(metadataPath, metadataState)]
                        if let manifestState { itemSidecars.append((storage.manifest, manifestState)) }

                        return RebuiltDirectoryOutcome(
                            index: idx,
                            id: id,
                            result: .restored(
                                item: item,
                                original: original,
                                mime: mime,
                                derived: derived,
                                thumbnailPath: thumbnailPath,
                                stagedThumbnail: produced.isEmpty ? nil : stagedThumbnail,
                                state: workingHash == hash ? state : nil,
                                hash: hash,
                                generation: generation,
                                size: current?.size ?? state?.size ?? 0,
                                currentVersion: current?.number,
                                history: history,
                                checks: checks,
                                absentOriginal: state == nil ? original : nil,
                                sidecars: itemSidecars,
                                problems: localProblems
                            )
                        )
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        return RebuiltDirectoryOutcome(index: idx, id: id, result: .error("\(id) · \(error.localizedDescription)"))
                    }
                }
            }

            while nextIdx < min(concurrencyLimit, sortedDirectories.count) {
                enqueue(nextIdx)
                nextIdx += 1
            }
            while let entry = try await group.next() {
                collected.append(entry)
                if nextIdx < sortedDirectories.count {
                    try Task.checkCancellation()
                    enqueue(nextIdx)
                    nextIdx += 1
                }
            }
            return collected.sorted { $0.index < $1.index }
        }

        // Insert all restored assets and versions into staging DB in ONE transaction.
        let batchSummary = try await queue.write { db -> (
            preparedThumbnails: [URL],
            sources: [(URL, FileState, String)],
            absentOriginals: [URL],
            sidecars: [(URL, FileState)],
            restoredCount: Int,
            problems: [String]
        ) in
            let encoder = JSONEncoder()
            var localThumbnails: [URL] = []
            var localSources: [(URL, FileState, String)] = []
            var localAbsent: [URL] = []
            var localSidecars: [(URL, FileState)] = []
            var restoredCount = 0
            var batchProblems: [String] = []

            for entry in rebuiltEntries {
                try Task.checkCancellation()
                switch entry.result {
                case .skip:
                    continue
                case .error(let message):
                    batchProblems.append(message)
                case let .restored(item, original, mime, derived, thumbnailPath, stagedThumbnail,
                                   state, hash, generation, size, currentVersion, rebuiltHistory,
                                   checks, absentOriginal, itemSidecars, localProblems):
                    do {
                        let missing = try restorePortableAsset(
                            item, original: original, mime: mime, derived: derived,
                            thumbnailPath: thumbnailPath, state: state, hash: hash,
                            generation: generation, size: size, currentVersion: currentVersion,
                            db: db, encoder: encoder
                        )
                        if let rebuiltHistory {
                            for version in rebuiltHistory.versions { try version.insert(for: entry.id, db: db) }
                            // The source manifest is already authoritative and may document unavailable objects.
                            try db.execute(sql: "DELETE FROM assetcrate_version_dirty WHERE asset_id = ?", arguments: [entry.id])
                        }
                        if let stagedThumbnail { localThumbnails.append(stagedThumbnail) }
                        localSources.append(contentsOf: checks)
                        if let absentOriginal { localAbsent.append(absentOriginal) }
                        localSidecars.append(contentsOf: itemSidecars)
                        restoredCount += 1
                        batchProblems.append(contentsOf: localProblems)
                        batchProblems.append(contentsOf: missing.map { "\(entry.id) · 无法恢复项目归属 \($0)" })
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        if let stagedThumbnail { try? removeStagedFile(stagedThumbnail) }
                        batchProblems.append("\(entry.id) · \(error.localizedDescription)")
                    }
                }
            }
            return (localThumbnails, localSources, localAbsent, localSidecars, restoredCount, batchProblems)
        }
        preparedThumbnails.append(contentsOf: batchSummary.preparedThumbnails)
        sources.append(contentsOf: batchSummary.sources)
        absentOriginals.append(contentsOf: batchSummary.absentOriginals)
        sidecars.append(contentsOf: batchSummary.sidecars)
        result.assets += batchSummary.restoredCount
        result.problems.append(contentsOf: batchSummary.problems)

        try queue.close()
        return try LibraryWriteLease.withExclusiveAccess(to: index) {
            try Task.checkCancellation()
            guard try statIfPresent(index) == nil else { throw CocoaError(.fileWriteFileExists) }
            if sources.count <= 1 {
                for (original, state, hash) in sources {
                    try Task.checkCancellation()
                    guard try state.matches(original), try sha256(original) == hash, try state.matches(original) else {
                        throw ImportError.sourceChanged
                    }
                }
            } else {
                let workerCount = min(4, sources.count)
                let nextIdx = OSAllocatedUnfairLock<Int>(initialState: 0)
                let verifyError = OSAllocatedUnfairLock<Error?>(initialState: nil)
                let parentTaskCancelled = Task.isCancelled
                if parentTaskCancelled { throw CancellationError() }
                DispatchQueue.concurrentPerform(iterations: workerCount) { _ in
                    while true {
                        if verifyError.withLock({ $0 != nil }) { return }
                        let idx = nextIdx.withLock { i -> Int in
                            let cur = i; i += 1; return cur
                        }
                        guard idx < sources.count else { return }
                        let (original, state, hash) = sources[idx]
                        autoreleasepool {
                            do {
                                guard try state.matches(original), try sha256(original) == hash, try state.matches(original) else {
                                    verifyError.withLock { if $0 == nil { $0 = ImportError.sourceChanged } }
                                    return
                                }
                            } catch {
                                verifyError.withLock { if $0 == nil { $0 = error } }
                            }
                        }
                        if verifyError.withLock({ $0 != nil }) { return }
                    }
                }
                if let err = verifyError.withLock({ $0 }) { throw err }
                try Task.checkCancellation()
            }
            for original in absentOriginals {
                guard try statIfPresent(original) == nil else { throw ImportError.sourceChanged }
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
                                  thumbnailPath: String, state: FileState?, hash: String, generation: String,
                                  size: Int64, currentVersion: Int?, db: Database,
                                  encoder: JSONEncoder = JSONEncoder()) throws -> [String] {
    let labels = String(decoding: try encoder.encode(item.tags), as: UTF8.self)
    let hasAlphaValue: Int? = derived.hasAlpha.map { $0 ? 1 : 0 }
    try db.execute(sql: """
        INSERT INTO assets (id, name, file_path, mime_type, size, width, height, thumbnail_path, review_status, imported_at,
            file_identity, sha256, storage_mode, original_source_path, file_status, favorite, rating, notes, tags_json,
            generation_json, duration_ms, file_modified, file_changed, current_version, has_alpha)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'managed', ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """, arguments: [item.assetId, item.name, original.path, mime, size, derived.width, derived.height, thumbnailPath,
                          item.reviewStatus, item.importedAt, state?.identity, hash, item.originalSourcePath,
                          state == nil ? "pending_version" : "ok", item.favorite, item.rating, item.notes, labels,
                          generation, derived.durationMS, state?.modification, state?.change, currentVersion, hasAlphaValue])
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
