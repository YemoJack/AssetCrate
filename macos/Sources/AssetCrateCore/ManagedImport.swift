import CryptoKit
import Darwin
import Foundation
import GRDB
import os

public enum ImportMode: Equatable, Sendable { case copy, move }

public struct ImportResult: Sendable {
    public fileprivate(set) var imported = 0
    public fileprivate(set) var linked = 0
    public fileprivate(set) var skipped = 0
    public fileprivate(set) var failed = 0
    public fileprivate(set) var missing = 0
    public fileprivate(set) var cancelled = false
    public fileprivate(set) var messages: [String] = []
}

enum ImportError: LocalizedError {
    case libraryInUse, unsupportedImage, unsupportedAsset, externalModelResources, thumbnailWrite, sourceChanged, invalidTarget, recoveryRequired

    var errorDescription: String? {
        switch self {
        case .libraryInUse: return "素材库正在使用。请等待其他写入操作结束后重试。"
        case .unsupportedImage: return "无法读取这张图片。"
        case .unsupportedAsset: return "无法读取该素材，或文件格式与扩展名不符。"
        case .externalModelResources: return "GLB 含外部资源引用。请导出包含资源的独立 GLB 文件。"
        case .thumbnailWrite: return "无法写入缩略图。"
        case .sourceChanged: return "源文件在导入时发生变化。"
        case .invalidTarget: return "所选项目或分类已不存在，或项目已经归档。"
        case .recoveryRequired: return "存在待恢复的原生导入。请检查托管库和缩略图目录的写入权限后重试。"
        }
    }
}

extension LibraryStore {
    public static func importFiles(_ sources: [URL], into location: URL, mode: ImportMode = .copy,
                                   scope: LibraryScope = .all) async throws -> ImportResult {
        try await importFiles(sources, into: location, mode: mode, scope: scope) {
            try FileManager.default.trashItem(at: $0, resultingItemURL: nil)
        }
    }

    static func importFiles(_ sources: [URL], into location: URL, mode: ImportMode, scope: LibraryScope,
                            prepare: ((URL, String, FileState) async throws -> PreparedFile)? = nil,
                            trash: (URL) throws -> Void) async throws -> ImportResult {
        var result = ImportResult()
        if Task.isCancelled {
            result.cancelled = true
            return result
        }
        let context = try withImportWriter(location) { index, writer in
            _ = try writer.queue.read { try ImportTarget(scope: scope, db: $0) }
            guard let info = try statIfPresent(index) else { throw LibraryError.invalidIndex }
            return (assets: writer.assets, thumbnails: writer.thumbnails, indexIdentity: FileState(info).identity)
        }

        struct ImportCandidate: Sendable {
            let input: URL
            let source: URL
            let mime: String
            let state: FileState
        }

        enum PreparedItem {
            case ready(ImportCandidate, PreparedFile)
            case unsupported(URL)
            case failed(URL, Error)
        }

        // Expand directories and filter inputs in exact traversal order.
        var pending = sources.reversed().map { ($0, true) }
        var seen: Set<String> = []
        var candidates: [ImportCandidate] = []
        while let (input, explicit) = pending.popLast() {
            do {
                try Task.checkCancellation()
                guard input.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
                guard let info = try statIfPresent(input) else { throw CocoaError(.fileNoSuchFile) }
                if isType(info, S_IFLNK) { continue }
                guard let source = canonicalFileURL(input) else { throw CocoaError(.fileNoSuchFile) }
                guard !inside(source, directory: context.assets), !inside(source, directory: context.thumbnails) else {
                    if explicit {
                        result.skipped += 1
                        result.messages.append("\(input.lastPathComponent) · 位于托管原件或缩略图目录，已跳过。")
                    }
                    continue
                }
                guard seen.insert(source.path).inserted else { continue }
                if isType(info, S_IFDIR) {
                    let children = try FileManager.default.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)
                    pending.append(contentsOf: children.reversed().map { ($0, false) })
                    continue
                }
                guard isType(info, S_IFREG), let mime = mimeType(for: source) else {
                    if explicit { result.skipped += 1 }
                    continue
                }
                candidates.append(ImportCandidate(input: input, source: source, mime: mime, state: FileState(info)))
            } catch is CancellationError {
                result.cancelled = true
                return result
            } catch {
                result.failed += 1
                result.messages.append("\(input.lastPathComponent) · \(error.localizedDescription)")
            }
        }

        guard !candidates.isEmpty else { return result }

        let chunkSize = mode == .copy ? 64 : 16
        var offset = 0
        while offset < candidates.count {
            if Task.isCancelled {
                result.cancelled = true
                return result
            }
            let end = min(offset + chunkSize, candidates.count)
            let chunk = Array(candidates[offset..<end])
            offset = end

            let hasLargeMedia = chunk.contains { item in
                if AssetImageIO.isHeavyMedia(mime: item.mime, fileSize: item.state.size) { return true }
                if AssetMedia.canCopyPNG(mimeType: item.mime),
                   let dims = AssetImageIO.pixelDimensions(item.source),
                   max(dims.width, dims.height) > 3_000 {
                    return true
                }
                return false
            }
            let concurrencyLimit = AssetImageIO.recommendedDecodeConcurrency(
                itemCount: chunk.count,
                hasLargeMedia: hasLargeMedia
            )

            // Stage 1: Prepare media (SHA-256 + ImageIO/AVFoundation/PNGGeneration) outside write lease.
            let preparedItems: [PreparedItem]
            do {
                if let customPrepare = prepare {
                    var list: [PreparedItem] = []
                    list.reserveCapacity(chunk.count)
                    for item in chunk {
                        try Task.checkCancellation()
                        do {
                            let prepared = try await customPrepare(item.source, item.mime, item.state)
                            list.append(.ready(item, prepared))
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch ImportError.unsupportedImage {
                            list.append(.unsupported(item.input))
                        } catch {
                            list.append(.failed(item.input, error))
                        }
                    }
                    preparedItems = list
                } else if chunk.count == 1 {
                    let item = chunk[0]
                    try Task.checkCancellation()
                    do {
                        let prepared = try await prepareFile(item.source, mime: item.mime, state: item.state)
                        preparedItems = [.ready(item, prepared)]
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch ImportError.unsupportedImage {
                        preparedItems = [.unsupported(item.input)]
                    } catch {
                        preparedItems = [.failed(item.input, error)]
                    }
                } else {
                    preparedItems = try await withThrowingTaskGroup(of: (Int, PreparedItem).self) { group in
                        var indexed: [(Int, PreparedItem)] = []
                        indexed.reserveCapacity(chunk.count)
                        var next = 0
                        func enqueue(_ idx: Int) {
                            let item = chunk[idx]
                            group.addTask {
                                try Task.checkCancellation()
                                do {
                                    let prepared = try await prepareFile(item.source, mime: item.mime, state: item.state)
                                    return (idx, .ready(item, prepared))
                                } catch is CancellationError {
                                    throw CancellationError()
                                } catch ImportError.unsupportedImage {
                                    return (idx, .unsupported(item.input))
                                } catch {
                                    return (idx, .failed(item.input, error))
                                }
                            }
                        }
                        while next < min(concurrencyLimit, chunk.count) {
                            enqueue(next)
                            next += 1
                        }
                        while let pair = try await group.next() {
                            indexed.append(pair)
                            if next < chunk.count {
                                try Task.checkCancellation()
                                enqueue(next)
                                next += 1
                            }
                        }
                        return indexed.sorted { $0.0 < $1.0 }.map(\.1)
                    }
                }
            } catch is CancellationError {
                result.cancelled = true
                return result
            }

            // Collect ready items and record preparation-stage skips/failures in exact order.
            var readyBatch: [(input: URL, source: URL, prepared: PreparedFile)] = []
            readyBatch.reserveCapacity(preparedItems.count)
            for item in preparedItems {
                switch item {
                case .ready(let candidate, let prepared):
                    readyBatch.append((candidate.input, candidate.source, prepared))
                case .unsupported(let input):
                    result.skipped += 1
                    result.messages.append("\(input.lastPathComponent) 无法解码。")
                case .failed(let input, let error):
                    result.failed += 1
                    result.messages.append("\(input.lastPathComponent) · \(error.localizedDescription)")
                }
            }
            if readyBatch.isEmpty { continue }

            // Stage 2: Commit under write lease.
            // Copy mode commits in batched transactions (splitting on intra-batch hash duplicates for exact semantics).
            // Move mode commits + trashes item-by-item so cancellation inside trash() stops before subsequent commits.
            if mode == .copy && readyBatch.count > 1 {
                var subStart = 0
                while subStart < readyBatch.count {
                    if Task.isCancelled {
                        result.cancelled = true
                        return result
                    }
                    var seenHashes = Set<String>()
                    var subEnd = subStart
                    while subEnd < readyBatch.count {
                        let h = readyBatch[subEnd].prepared.hash
                        if subEnd > subStart && !seenHashes.insert(h).inserted { break }
                        seenHashes.insert(h)
                        subEnd += 1
                    }
                    let subBatch = Array(readyBatch[subStart..<subEnd])
                    subStart = subEnd

                    do {
                        let outcomes = try withImportWriter(location) { index, writer -> [Result<ImportOutcome, Error>] in
                            try Task.checkCancellation()
                            guard let info = try statIfPresent(index), FileState(info).identity == context.indexIdentity else {
                                throw LibraryError.invalidIndex
                            }
                            let target = try writer.queue.read { try ImportTarget(scope: scope, db: $0) }
                            return try writer.importBatch(subBatch.map { ($0.source, $0.prepared) }, target: target)
                        }
                        for (idx, outcome) in outcomes.enumerated() {
                            let input = subBatch[idx].input
                            switch outcome {
                            case .success(.imported): result.imported += 1
                            case .success(.linked): result.linked += 1
                            case .success(.skipped): result.skipped += 1
                            case .failure(let error):
                                if error is CancellationError {
                                    result.cancelled = true
                                    return result
                                }
                                result.failed += 1
                                result.messages.append("\(input.lastPathComponent) · \(error.localizedDescription)")
                            }
                        }
                    } catch is CancellationError {
                        result.cancelled = true
                        return result
                    } catch {
                        for item in subBatch {
                            result.failed += 1
                            result.messages.append("\(item.input.lastPathComponent) · \(error.localizedDescription)")
                        }
                    }
                }
            } else {
                for (input, source, prepared) in readyBatch {
                    do {
                        try Task.checkCancellation()
                        let outcome = try withImportWriter(location) { index, writer in
                            try Task.checkCancellation()
                            guard let info = try statIfPresent(index), FileState(info).identity == context.indexIdentity else {
                                throw LibraryError.invalidIndex
                            }
                            guard !inside(source, directory: writer.assets), !inside(source, directory: writer.thumbnails) else {
                                throw ImportError.sourceChanged
                            }
                            let target = try writer.queue.read { try ImportTarget(scope: scope, db: $0) }
                            if let duplicate = try writer.findDuplicate(prepared.hash, target: target) {
                                guard try prepared.state.revalidateSource(source, hash: prepared.hash, verifyHash: true) != nil else {
                                    throw ImportError.sourceChanged
                                }
                                let linked = try target.map { target in
                                    try writer.queue.write { try target.attach(duplicate, db: $0) }
                                } ?? false
                                return linked ? ImportOutcome.linked : .skipped
                            }
                            try writer.importOne(source, prepared: prepared, target: target)
                            return ImportOutcome.imported
                        }
                        switch outcome {
                        case .linked: result.linked += 1
                        case .skipped: result.skipped += 1
                        case .imported:
                            result.imported += 1
                            if mode == .move {
                                do {
                                    guard try prepared.state.revalidateSource(source, hash: prepared.hash) != nil else {
                                        throw ImportError.sourceChanged
                                    }
                                    try trash(source)
                                } catch {
                                    result.messages.append("\(source.lastPathComponent) 已入库，源文件未移到废纸篓。\(error.localizedDescription)")
                                }
                            }
                        }
                    } catch is CancellationError {
                        result.cancelled = true
                        return result
                    } catch ImportError.unsupportedImage {
                        result.skipped += 1
                        result.messages.append("\(input.lastPathComponent) 无法解码。")
                    } catch {
                        result.failed += 1
                        result.messages.append("\(input.lastPathComponent) · \(error.localizedDescription)")
                    }
                }
            }
        }
        return result
    }

    public static func migrateLegacyAssets(in location: URL) async throws -> ImportResult {
        let library = try withImportWriter(location) { index, writer in
            try writer.queue.read { try snapshot(db: $0, index: index) }
        }
        var result = ImportResult()
        for asset in library.assets where asset.storageMode == "legacy_external" {
            do {
                try Task.checkCancellation()
                guard let source = library.originalURL(for: asset) ?? searchLegacyOriginal(asset, in: library) else {
                    try withImportWriter(location) { _, writer in
                        try writer.queue.write { db in
                            try db.execute(sql: "UPDATE assets SET file_status = 'missing' WHERE id = ? AND storage_mode = 'legacy_external' AND file_path = ?",
                                           arguments: [asset.id, asset.path])
                        }
                    }
                    result.missing += 1
                    continue
                }
                let (state, mime) = try pickedAsset(source)
                let prepared = try await prepareFile(source, mime: mime, state: state)
                try withImportWriter(location) { _, writer in
                    try Task.checkCancellation()
                    guard try writer.queue.read({ db in
                        try Bool.fetchOne(db, sql: "SELECT 1 FROM assets WHERE id = ? AND storage_mode = 'legacy_external' AND file_path = ?",
                                          arguments: [asset.id, asset.path])
                    }) == true else { throw MutationError.invalidAssets }
                    try writer.importOne(source, prepared: prepared, target: nil, legacyID: asset.id)
                    do { try removeUnusedThumbnail(for: asset, in: library, queue: writer.queue) }
                    catch { result.messages.append("\(asset.name) · 旧缩略图仍在索引目录。\(error.localizedDescription)") }
                }
                result.imported += 1
            } catch is CancellationError {
                result.cancelled = true
                return result
            } catch {
                result.failed += 1
                result.messages.append("\(asset.name) · \(error.localizedDescription)")
            }
        }
        return result
    }

    static func withImportWriter<T>(_ location: URL, perform: (URL, ManagedImporter) throws -> T) throws -> T {
        try withWritableIndex(location) { index, queue in
            let profile = index.deletingLastPathComponent()
            let (vault, assets) = try queue.read { try vaultLocation(db: $0, profile: profile) }
            let thumbnails = profile.appendingPathComponent("thumbnails", isDirectory: true)
            try requireDirectory(vault, create: vault.path == profile.appendingPathComponent("vault").path)
            try requireDirectory(assets, create: true)
            try requireDirectory(thumbnails, create: true)
            let writer = ManagedImporter(queue: queue, assets: assets, thumbnails: thumbnails)
            try writer.recover()
            let result = try perform(index, writer)
            try VersionStorage.recover(in: queue, index: index)
            return result
        }
    }

    public static func locateLegacyOriginal(_ id: String, in location: URL) throws -> URL? {
        let library = try open(location)
        guard let asset = library.assets.first(where: { $0.id == id && $0.storageMode == "legacy_external" }) else {
            return nil
        }
        return library.originalURL(for: asset) ?? searchLegacyOriginal(asset, in: library)
    }

    public static func relinkLegacyOriginal(_ id: String, to input: URL, in location: URL) async throws {
        guard let source = canonicalFileURL(input) else { throw MutationError.invalidAssets }
        let (state, mime) = try pickedAsset(source)
        let prepared = try await prepareFile(source, mime: mime, state: state)
        try withWritableIndex(location) { index, queue in
            let library = try queue.read { try snapshot(db: $0, index: index) }
            guard let asset = library.assets.first(where: { $0.id == id && $0.storageMode == "legacy_external" }),
                  !inside(source, directory: library.vaultURL) else {
                throw MutationError.invalidAssets
            }
            guard !library.assets.contains(where: { $0.id != id && ($0.path == source.path || library.originalURL(for: $0) == source) }) else {
                throw CocoaError(.fileWriteFileExists)
            }
            try Task.checkCancellation()
            let thumbnails = index.deletingLastPathComponent().appendingPathComponent("thumbnails", isDirectory: true)
            try requireDirectory(thumbnails, create: true)
            let thumbnail = thumbnails.appendingPathComponent(newIdentifier()).appendingPathExtension(AssetMedia.thumbnailExtension(for: mime))
            var committed = false
            defer { if !committed { try? removeStagedFile(thumbnail) } }
            guard try prepared.state.revalidateSource(source, hash: prepared.hash, verifyHash: true) != nil else {
                throw ImportError.sourceChanged
            }
            let dimensions = prepared.media
            let thumbnailPath = try AssetMedia.writeThumbnail(dimensions, to: thumbnail)
            let hasAlphaValue: Int? = dimensions.hasAlpha.map { $0 ? 1 : 0 }
            try queue.write { db in
                try db.execute(sql: """
                    UPDATE assets SET name = ?, file_path = ?, size = ?, mime_type = ?, thumbnail_path = ?,
                        width = ?, height = ?, file_identity = ?, sha256 = NULL, file_status = 'ok',
                        generation_json = ?, duration_ms = ?, has_alpha = ? WHERE id = ?
                    """, arguments: [source.lastPathComponent, source.path, state.size, mime, thumbnailPath,
                                      dimensions.width, dimensions.height, state.identity, prepared.generation,
                                      dimensions.durationMS, hasAlphaValue, id])
            }
            committed = true
            try? removeUnusedThumbnail(for: asset, in: library, queue: queue)
        }
    }

    static func prepareImportSchema(_ db: Database, vault: URL, assets: URL) throws {
        let columns = Set(try db.columns(in: "assets").map(\.name))
        let additions = [
            ("file_identity", "TEXT"), ("sha256", "TEXT"),
            ("storage_mode", "TEXT NOT NULL DEFAULT 'legacy_external'"),
            ("original_source_path", "TEXT"), ("file_status", "TEXT NOT NULL DEFAULT 'ok'"),
            ("generation_json", "TEXT"),
            ("duration_ms", "INTEGER"), ("file_modified", "TEXT"), ("file_changed", "TEXT"), ("current_version", "INTEGER"),
            ("has_alpha", "INTEGER"),
        ]
        for (name, type) in additions where !columns.contains(name) {
            try db.execute(sql: "ALTER TABLE assets ADD COLUMN \(name) \(type)")
        }
        try db.execute(sql: """
            CREATE INDEX IF NOT EXISTS assets_sha256 ON assets(sha256);
            CREATE INDEX IF NOT EXISTS assets_imported_at ON assets(imported_at DESC, id DESC);
            CREATE TABLE IF NOT EXISTS vault_location (
                id INTEGER PRIMARY KEY CHECK (id = 1), root_path TEXT NOT NULL, assets_path TEXT NOT NULL
            );
            INSERT OR IGNORE INTO vault_location VALUES (1, ?, ?);
            CREATE TABLE IF NOT EXISTS assetcrate_pending_imports (
                id TEXT PRIMARY KEY, filename TEXT NOT NULL, suffix TEXT NOT NULL
            );
            """, arguments: [vault.path, assets.path])
        try prepareSearchFTS(db)
    }

    static func prepareSearchFTS(_ db: Database) throws {
        let ftsExisted = try db.tableExists("assets_fts")
        try db.execute(sql: """
            CREATE VIRTUAL TABLE IF NOT EXISTS assets_fts USING fts5(
                name, notes, tags_json, generation_json,
                content='assets', content_rowid='rowid',
                tokenize='trigram'
            );
            CREATE TRIGGER IF NOT EXISTS assetcrate_fts_ai AFTER INSERT ON assets BEGIN
                INSERT INTO assets_fts(rowid, name, notes, tags_json, generation_json)
                VALUES (new.rowid, new.name, new.notes, new.tags_json, COALESCE(new.generation_json, ''));
            END;
            CREATE TRIGGER IF NOT EXISTS assetcrate_fts_ad AFTER DELETE ON assets BEGIN
                INSERT INTO assets_fts(assets_fts, rowid, name, notes, tags_json, generation_json)
                VALUES ('delete', old.rowid, old.name, old.notes, old.tags_json, COALESCE(old.generation_json, ''));
            END;
            CREATE TRIGGER IF NOT EXISTS assetcrate_fts_au AFTER UPDATE OF name, notes, tags_json, generation_json ON assets BEGIN
                INSERT INTO assets_fts(assets_fts, rowid, name, notes, tags_json, generation_json)
                VALUES ('delete', old.rowid, old.name, old.notes, old.tags_json, COALESCE(old.generation_json, ''));
                INSERT INTO assets_fts(rowid, name, notes, tags_json, generation_json)
                VALUES (new.rowid, new.name, new.notes, new.tags_json, COALESCE(new.generation_json, ''));
            END;
            """)
        if !ftsExisted {
            try db.execute(sql: "INSERT INTO assets_fts(assets_fts) VALUES('rebuild')")
        }
    }
}

struct ImportTarget {
    let project: String
    let category: String?

    init?(scope: LibraryScope, db: Database) throws {
        switch scope {
        case .project(let id), .uncategorized(let id): (project, category) = (id, nil)
        case .category(let id, let categoryID): (project, category) = (id, categoryID)
        default: return nil
        }
        try Self.validate(project: project, category: category, db: db)
    }

    init(project: String, category: String?, db: Database) throws {
        self.project = project
        self.category = category
        try Self.validate(project: project, category: category, db: db)
    }

    private static func validate(project: String, category: String?, db: Database) throws {
        guard try db.tableExists("projects"),
              try Bool.fetchOne(db, sql: "SELECT archived = 0 FROM projects WHERE id = ?", arguments: [project]) == true else {
            throw ImportError.invalidTarget
        }
        if let category {
            guard try db.tableExists("project_categories"),
                  try Bool.fetchOne(db, sql: "SELECT 1 FROM project_categories WHERE id = ? AND project_id = ?",
                                    arguments: [category, project]) == true else { throw ImportError.invalidTarget }
        }
    }

    func attach(_ id: String, db: Database) throws -> Bool {
        try db.execute(sql: """
            INSERT INTO project_assets (project_id, asset_id, category_id, added_at) VALUES (?, ?, ?, ?)
            ON CONFLICT(project_id, asset_id) DO NOTHING
            """, arguments: [project, id, category, nowMilliseconds()])
        return db.changesCount == 1
    }
}

struct ManagedImporter {
    let queue: DatabaseQueue
    let assets: URL
    let thumbnails: URL

    func findDuplicate(_ hash: String, target: ImportTarget?) throws -> String? {
        try queue.read { db in
            let order = target == nil ? "" : """
                EXISTS (SELECT 1 FROM project_assets WHERE project_id = ? AND asset_id = assets.id) DESC,
                """
            let arguments: StatementArguments = target.map { [hash, $0.project] } ?? [hash]
            let rows = try Row.fetchAll(db, sql: """
                SELECT id, file_path FROM assets WHERE sha256 = ? AND storage_mode = 'managed'
                ORDER BY \(order) imported_at, id
                """, arguments: arguments)
            for row in rows {
                let id: String = row["id"]
                let path: String = row["file_path"]
                let file = URL(fileURLWithPath: path)
                let parent = file.deletingLastPathComponent()
                if safeChild(id), parent.path == assets.appendingPathComponent(id).path, canonicalFileURL(file)?.path == path,
                   let info = try? statIfPresent(file), isType(info, S_IFREG) { return id }
            }
            return nil
        }
    }

    @discardableResult
    func importOne(_ source: URL, prepared: PreparedFile, target: ImportTarget?, legacyID: String? = nil,
                   initialFields: AgentBatch.Fields? = nil) throws -> String {
        let hash = prepared.hash
        let mime = prepared.mime
        guard let state = try prepared.state.revalidateSource(source, hash: hash) else { throw ImportError.sourceChanged }
        let extensionName = AssetMedia.thumbnailExtension(for: mime)
        let file = StagedAsset(id: legacyID ?? newIdentifier(), filename: source.lastPathComponent,
                               suffix: legacyID == nil ? extensionName : "managed.\(extensionName)")
        guard safeChild(file.id) else { throw MutationError.invalidAssets }
        let directory = file.directory(in: assets)
        let destination = directory.appendingPathComponent(file.filename)
        let thumbnail = file.thumbnail(in: thumbnails)
        guard try statIfPresent(directory) == nil, try statIfPresent(thumbnail) == nil else {
            throw CocoaError(.fileWriteFileExists)
        }
        _ = try queue.write { db in
            try db.execute(sql: "INSERT INTO assetcrate_pending_imports VALUES (?, ?, ?)",
                           arguments: [file.id, file.filename, file.suffix])
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            _ = try cloneOrCopyWithHashCheck(source, to: destination, expectedHash: hash, ensureWritable: true)
            guard let copied = try statIfPresent(destination), isType(copied, S_IFREG),
                  copied.st_size == state.size,
                  try state.revalidateSource(source, hash: hash) != nil else {
                throw ImportError.sourceChanged
            }
            let dimensions = prepared.media
            let thumbnailPath = try AssetMedia.writeThumbnail(dimensions, to: thumbnail)
            let generation = prepared.generation
            let version = AssetVersion(number: 1, original: destination, prepared: prepared, source: .imported)
            try VersionStorage(original: destination).save(version, from: destination, state: FileState(copied))
            try queue.write { db in
                let hasAlphaValue: Int? = dimensions.hasAlpha.map { $0 ? 1 : 0 }
                if legacyID != nil {
                    try db.execute(sql: """
                        UPDATE assets SET name = ?, file_path = ?, mime_type = ?, size = ?, width = ?, height = ?,
                            thumbnail_path = ?, file_identity = ?, sha256 = ?, storage_mode = 'managed',
                            original_source_path = COALESCE(original_source_path, ?), file_status = 'ok', generation_json = ?, duration_ms = ?, file_modified = ?, file_changed = ?, has_alpha = ?
                        WHERE id = ? AND storage_mode = 'legacy_external'
                        """, arguments: [file.filename, destination.path, mime, state.size, dimensions.width,
                                          dimensions.height, thumbnailPath, FileState(copied).identity, hash, source.path,
                                          generation, dimensions.durationMS, FileState(copied).modification, FileState(copied).change, hasAlphaValue, file.id])
                    guard db.changesCount == 1 else { throw MutationError.invalidAssets }
                } else {
                    let encodedTags = try initialFields?.tags.map {
                        String(decoding: try JSONEncoder().encode(normalizedAssetTags($0)), as: UTF8.self)
                    } ?? "[]"
                    let reviewStatus = initialFields?.reviewStatus ?? "inbox"
                    let rating = initialFields?.rating ?? 0
                    let favorite = initialFields?.favorite ?? false
                    let notes = initialFields?.notes ?? ""
                    try db.execute(sql: """
                        INSERT INTO assets (
                            id, name, file_path, mime_type, size, width, height, thumbnail_path, review_status,
                            rating, favorite, notes, tags_json, imported_at,
                            file_identity, sha256, storage_mode, original_source_path, file_status, generation_json, duration_ms, file_modified, file_changed, has_alpha
                        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'managed', ?, 'ok', ?, ?, ?, ?, ?)
                        """, arguments: [
                            file.id, file.filename, destination.path, mime, state.size, dimensions.width, dimensions.height,
                            thumbnailPath, reviewStatus, rating, favorite, notes, encodedTags, nowMilliseconds(),
                            FileState(copied).identity, hash, source.path,
                            generation, dimensions.durationMS, FileState(copied).modification, FileState(copied).change, hasAlphaValue,
                        ])
                }
                try version.confirm(for: file.id, db: db)
                _ = try target?.attach(file.id, db: db)
                try db.execute(sql: "DELETE FROM assetcrate_pending_imports WHERE id = ?", arguments: [file.id])
            }
            return file.id
        } catch {
            do { try recover(file) }
            catch { throw ImportError.recoveryRequired }
            throw error
        }
    }

    func findDuplicates(_ hashes: [String], target: ImportTarget?) throws -> [String: String] {
        guard !hashes.isEmpty else { return [:] }
        return try queue.read { db in
            let order = target == nil ? "" : """
                EXISTS (SELECT 1 FROM project_assets WHERE project_id = ? AND asset_id = assets.id) DESC,
                """
            let uniqueHashes = Array(Set(hashes))
            let placeholders = Array(repeating: "?", count: uniqueHashes.count).joined(separator: ", ")
            var args: StatementArguments = StatementArguments(uniqueHashes)
            if let target {
                args = StatementArguments(uniqueHashes) + [target.project]
            }
            let rows = try Row.fetchAll(db, sql: """
                SELECT id, file_path, sha256 FROM assets
                WHERE sha256 IN (\(placeholders)) AND storage_mode = 'managed'
                ORDER BY \(order) imported_at, id
                """, arguments: args)
            var found: [String: String] = [:]
            for row in rows {
                let hash: String = row["sha256"]
                if found[hash] != nil { continue }
                let id: String = row["id"]
                let path: String = row["file_path"]
                let file = URL(fileURLWithPath: path)
                let parent = file.deletingLastPathComponent()
                if safeChild(id), parent.path == assets.appendingPathComponent(id).path, canonicalFileURL(file)?.path == path,
                   let info = try? statIfPresent(file), isType(info, S_IFREG) {
                    found[hash] = id
                }
            }
            return found
        }
    }

    fileprivate func importBatch(_ items: [(source: URL, prepared: PreparedFile)], target: ImportTarget?) throws -> [Result<ImportOutcome, Error>] {
        var outcomes: [Result<ImportOutcome, Error>?] = Array(repeating: nil, count: items.count)
        let duplicatesByHash = try findDuplicates(items.map(\.prepared.hash), target: target)

        struct StagedWork {
            let index: Int
            let source: URL
            let prepared: PreparedFile
            let state: FileState
            let file: StagedAsset
            let directory: URL
            let destination: URL
            let thumbnail: URL
        }

        var duplicateAttachments: [(index: Int, assetID: String)] = []
        var workList: [StagedWork] = []
        workList.reserveCapacity(items.count)

        for (idx, item) in items.enumerated() {
            do {
                guard !inside(item.source, directory: assets), !inside(item.source, directory: thumbnails) else {
                    throw ImportError.sourceChanged
                }
                if let duplicate = duplicatesByHash[item.prepared.hash] {
                    guard try item.prepared.state.revalidateSource(item.source, hash: item.prepared.hash, verifyHash: true) != nil else {
                        throw ImportError.sourceChanged
                    }
                    if target != nil {
                        duplicateAttachments.append((idx, duplicate))
                    } else {
                        outcomes[idx] = .success(.skipped)
                    }
                    continue
                }
                guard let state = try item.prepared.state.revalidateSource(item.source, hash: item.prepared.hash) else {
                    throw ImportError.sourceChanged
                }
                let extensionName = AssetMedia.thumbnailExtension(for: item.prepared.mime)
                let file = StagedAsset(id: newIdentifier(), filename: item.source.lastPathComponent, suffix: extensionName)
                guard safeChild(file.id) else { throw MutationError.invalidAssets }
                let directory = file.directory(in: assets)
                let destination = directory.appendingPathComponent(file.filename)
                let thumbnail = file.thumbnail(in: thumbnails)
                guard try statIfPresent(directory) == nil, try statIfPresent(thumbnail) == nil else {
                    throw CocoaError(.fileWriteFileExists)
                }
                workList.append(StagedWork(
                    index: idx, source: item.source, prepared: item.prepared, state: state,
                    file: file, directory: directory, destination: destination, thumbnail: thumbnail
                ))
            } catch {
                outcomes[idx] = .failure(error)
            }
        }

        // Attach duplicates to target in a single transaction if needed.
        if let target, !duplicateAttachments.isEmpty {
            let linkedFlags: [Bool] = try queue.write { db in
                try duplicateAttachments.map { try target.attach($0.assetID, db: db) }
            }
            for (pair, linked) in zip(duplicateAttachments, linkedFlags) {
                outcomes[pair.index] = .success(linked ? .linked : .skipped)
            }
        }

        if workList.isEmpty {
            return outcomes.map { $0 ?? .failure(ImportError.sourceChanged) }
        }

        // 1. Record all staged assets in assetcrate_pending_imports in ONE WAL transaction.
        try queue.write { db in
            for work in workList {
                try db.execute(sql: "INSERT INTO assetcrate_pending_imports VALUES (?, ?, ?)",
                               arguments: [work.file.id, work.file.filename, work.file.suffix])
            }
        }

        // 2. Perform disk staging (clonefile original + write thumbnail + clonefile v1 object) in parallel.
        struct StagedResult {
            let work: StagedWork
            let copiedState: FileState
            let thumbnailPath: String
            let version: AssetVersion
        }

        enum StageOutcome {
            case ready(StagedResult)
            case failed(StagedWork, Error)
        }

        var stageOutcomes: [StageOutcome?] = Array(repeating: nil, count: workList.count)
        let workerCount = min(4, workList.count)
        let nextJob = OSAllocatedUnfairLock<Int>(initialState: 0)
        let resultsLock = OSAllocatedUnfairLock<[StageOutcome?]>(initialState: stageOutcomes)
        DispatchQueue.concurrentPerform(iterations: workerCount) { _ in
            while true {
                let jobIdx = nextJob.withLock { i -> Int in
                    let cur = i; i += 1; return cur
                }
                guard jobIdx < workList.count else { return }
                let work = workList[jobIdx]
                autoreleasepool {
                    do {
                        try FileManager.default.createDirectory(at: work.directory, withIntermediateDirectories: false)
                        _ = try cloneOrCopyWithHashCheck(work.source, to: work.destination, expectedHash: work.prepared.hash, ensureWritable: true)
                        guard let copied = try statIfPresent(work.destination), isType(copied, S_IFREG),
                              copied.st_size == work.state.size,
                              try work.state.revalidateSource(work.source, hash: work.prepared.hash) != nil else {
                            throw ImportError.sourceChanged
                        }
                        let copiedState = FileState(copied)
                        let thumbnailPath = try AssetMedia.writeThumbnail(work.prepared.media, to: work.thumbnail)
                        let version = AssetVersion(number: 1, original: work.destination, prepared: work.prepared, source: .imported)
                        try VersionStorage(original: work.destination).save(version, from: work.destination, state: copiedState)
                        let staged = StagedResult(work: work, copiedState: copiedState, thumbnailPath: thumbnailPath, version: version)
                        resultsLock.withLock { $0[jobIdx] = .ready(staged) }
                    } catch {
                        resultsLock.withLock { $0[jobIdx] = .failed(work, error) }
                    }
                }
            }
        }
        stageOutcomes = resultsLock.withLock { $0 }

        var readyToCommit: [StagedResult] = []
        readyToCommit.reserveCapacity(workList.count)
        for item in stageOutcomes.compactMap({ $0 }) {
            switch item {
            case .ready(let staged):
                readyToCommit.append(staged)
            case .failed(let work, let error):
                do { try recover(work.file) }
                catch { outcomes[work.index] = .failure(ImportError.recoveryRequired); continue }
                outcomes[work.index] = .failure(error)
            }
        }

        // 3. Commit all ready assets, v1 versions, project attachments, and pending cleanup in ONE WAL transaction.
        if !readyToCommit.isEmpty {
            do {
                let baseTime = nowMilliseconds()
                try queue.write { db in
                    for (offset, staged) in readyToCommit.enumerated() {
                        let work = staged.work
                        let dimensions = work.prepared.media
                        let hasAlphaValue: Int? = dimensions.hasAlpha.map { $0 ? 1 : 0 }
                        try db.execute(sql: """
                            INSERT INTO assets (
                                id, name, file_path, mime_type, size, width, height, thumbnail_path, review_status,
                                rating, favorite, notes, tags_json, imported_at,
                                file_identity, sha256, storage_mode, original_source_path, file_status, generation_json, duration_ms, file_modified, file_changed, has_alpha
                            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'inbox', 0, 0, '', '[]', ?, ?, ?, 'managed', ?, 'ok', ?, ?, ?, ?, ?)
                            """, arguments: [
                                work.file.id, work.file.filename, work.destination.path, work.prepared.mime,
                                work.state.size, dimensions.width, dimensions.height, staged.thumbnailPath,
                                baseTime + Int64(offset), staged.copiedState.identity, work.prepared.hash,
                                work.source.path, work.prepared.generation, dimensions.durationMS,
                                staged.copiedState.modification, staged.copiedState.change, hasAlphaValue,
                            ])
                        try staged.version.confirm(for: work.file.id, db: db)
                        _ = try target?.attach(work.file.id, db: db)
                        try db.execute(sql: "DELETE FROM assetcrate_pending_imports WHERE id = ?", arguments: [work.file.id])
                    }
                }
                for staged in readyToCommit {
                    outcomes[staged.work.index] = .success(.imported)
                }
            } catch {
                for staged in readyToCommit {
                    do { try recover(staged.work.file) }
                    catch { outcomes[staged.work.index] = .failure(ImportError.recoveryRequired); continue }
                    outcomes[staged.work.index] = .failure(error)
                }
            }
        }

        return outcomes.map { $0 ?? .failure(ImportError.sourceChanged) }
    }

    func recover() throws {
        let pending = try queue.read { db in
            try Row.fetchAll(db, sql: "SELECT id, filename, suffix FROM assetcrate_pending_imports").map {
                StagedAsset(id: $0["id"], filename: $0["filename"], suffix: $0["suffix"])
            }
        }
        for file in pending { try recover(file) }
    }

    private func recover(_ file: StagedAsset) throws {
        guard safeChild(file.id), safeChild(file.filename),
              ["jpg", "png", "managed.jpg", "managed.png"].contains(file.suffix),
              file.suffix.hasPrefix("managed.") || UUID(uuidString: file.id) != nil else { throw ImportError.recoveryRequired }
        let directory = file.directory(in: assets)
        let destination = directory.appendingPathComponent(file.filename)
        let saved = try queue.read { db in
            try Bool.fetchOne(db, sql: """
                SELECT EXISTS (SELECT 1 FROM assets WHERE id = ? AND file_path = ? AND storage_mode = 'managed')
                """, arguments: [file.id, destination.path]) == true
        }
        if !saved {
            if let info = try statIfPresent(directory) {
                guard isType(info, S_IFDIR), canonicalFileURL(directory)?.path == directory.path else {
                    throw ImportError.recoveryRequired
                }
                let original = directory.appendingPathComponent(file.filename)
                try VersionStorage(original: original).removeFiles()
                try removeStagedFile(original)
                let status = rmdir(directory.path)
                if status != 0, errno != ENOENT, errno != ENOTEMPTY { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            }
            try removeStagedFile(file.thumbnail(in: thumbnails))
        }
        try queue.write { db in
            try db.execute(sql: "DELETE FROM assetcrate_pending_imports WHERE id = ?", arguments: [file.id])
        }
    }
}

private struct StagedAsset {
    let id: String
    let filename: String
    let suffix: String

    func directory(in assets: URL) -> URL { assets.appendingPathComponent(id, isDirectory: true) }
    func thumbnail(in thumbnails: URL) -> URL { thumbnails.appendingPathComponent("\(id).\(suffix)") }
}

private enum ImportOutcome { case imported, linked, skipped }

func inside(_ file: URL, directory: URL) -> Bool {
    file.path == directory.path || file.path.hasPrefix(directory.path + "/")
}

struct PreparedFile: Sendable {
    let state: FileState
    let hash: String
    let mime: String
    let media: PreparedMedia
    let generation: String
}

func prepareFile(_ url: URL, mime: String, state: FileState, precomputedHash: String? = nil) async throws -> PreparedFile {
    try Task.checkCancellation()
    let hash: String
    if let precomputedHash {
        hash = precomputedHash
    } else {
        hash = try sha256(url)
    }
    guard var preparedState = try state.revalidateSource(url, hash: hash) else { throw ImportError.sourceChanged }
    for attempt in 0..<2 {
        let media = try await AssetMedia.prepare(url, mime: mime)
        let generation = try PNGGeneration.encoded(for: url, mimeType: mime)
        if try preparedState.matches(url) {
            return PreparedFile(state: preparedState, hash: hash, mime: mime, media: media, generation: generation)
        }
        guard attempt == 0, let refreshed = try preparedState.revalidateSource(url, hash: hash) else { break }
        preparedState = refreshed
    }
    throw ImportError.sourceChanged
}

struct FileState: Sendable {
    let identity: String
    let size: Int64
    let modified: timespec
    let changed: timespec

    init(_ info: stat) {
        let birth = Int64(info.st_birthtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_birthtimespec.tv_nsec)
        identity = "\(info.st_dev):\(info.st_ino):\(birth)"
        size = info.st_size
        modified = info.st_mtimespec
        changed = info.st_ctimespec
    }

    var modification: String { "\(modified.tv_sec):\(modified.tv_nsec)" }
    var change: String { "\(changed.tv_sec):\(changed.tv_nsec)" }

    func matches(_ url: URL) throws -> Bool {
        guard let info = try statIfPresent(url), isType(info, S_IFREG) else { return false }
        let current = FileState(info)
        return sameContentState(as: current) && sameChangeTime(as: current)
    }

    func revalidateSource(_ url: URL, hash: String, verifyHash: Bool = false) throws -> FileState? {
        guard let info = try statIfPresent(url), isType(info, S_IFREG) else { return nil }
        let current = FileState(info)
        guard sameContentState(as: current) else { return nil }
        if !verifyHash && sameChangeTime(as: current) { return current }

        // Finder and other system services can update extended attributes without changing the bytes.
        guard try sha256(url) == hash, try current.matches(url) else { return nil }
        return current
    }

    private func sameContentState(as other: FileState) -> Bool {
        identity == other.identity && size == other.size
            && modified.tv_sec == other.modified.tv_sec && modified.tv_nsec == other.modified.tv_nsec
    }

    private func sameChangeTime(as other: FileState) -> Bool {
        changed.tv_sec == other.changed.tv_sec && changed.tv_nsec == other.changed.tv_nsec
    }
}

func requireDirectory(_ url: URL, create: Bool) throws {
    if try statIfPresent(url) == nil, create {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    }
    guard let info = try statIfPresent(url), isType(info, S_IFDIR),
          canonicalFileURL(url)?.path == url.path else { throw LibraryError.invalidVault }
}

func statIfPresent(_ url: URL) throws -> stat? {
    var info = stat()
    if lstat(url.path, &info) == 0 { return info }
    if errno == ENOENT { return nil }
    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
}

func isType(_ info: stat, _ type: mode_t) -> Bool {
    info.st_mode & S_IFMT == type
}

func safeChild(_ name: String) -> Bool {
    !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\0")
}

func removeStagedFile(_ url: URL) throws {
    guard let info = try statIfPresent(url) else { return }
    guard isType(info, S_IFREG) || isType(info, S_IFLNK), unlink(url.path) == 0 else {
        throw ImportError.recoveryRequired
    }
}

func sha256(_ url: URL) throws -> String {
    let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? file.close() }
    var info = stat()
    guard fstat(fd, &info) == 0, isType(info, S_IFREG) else { throw ImportError.sourceChanged }
    var hash = SHA256()
    while let block = try file.read(upToCount: 256 * 1024), !block.isEmpty {
        try Task.checkCancellation()
        hash.update(data: block)
    }
    return hexDigest(hash.finalize())
}

func nowMilliseconds() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

func mimeType(for url: URL) -> String? {
    AssetMedia.mimeType(forExtension: url.pathExtension)
}

private func pickedAsset(_ source: URL) throws -> (FileState, String) {
    guard let info = try statIfPresent(source), isType(info, S_IFREG) else { throw CocoaError(.fileNoSuchFile) }
    guard let mime = mimeType(for: source) else { throw ImportError.unsupportedAsset }
    return (FileState(info), mime)
}

private func searchLegacyOriginal(_ asset: LibraryAsset, in library: LibrarySnapshot) -> URL? {
    guard let identity = asset.fileIdentity, asset.path.hasPrefix("/") else { return nil }
    let parent = URL(fileURLWithPath: asset.path).deletingLastPathComponent()
    let occupied = Set(library.assets.filter { $0.id != asset.id }.map(\.path))
    let otherParents = Set(library.assets.filter { $0.storageMode == "legacy_external" && $0.path.hasPrefix("/") }
        .map { URL(fileURLWithPath: $0.path).deletingLastPathComponent() })
    var directories = otherParents.filter { $0 != parent }.map { ($0, 0) } + [(parent, 2)]
    var seen: Set<URL> = []
    var remaining = 50_000
    while remaining > 0, let (url, depth) = directories.popLast() {
        guard let directory = canonicalFileURL(url), seen.insert(directory).inserted,
              directory.path != library.vaultURL.path, !directory.path.hasPrefix(library.vaultURL.path + "/"),
              let children = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
            continue
        }
        for file in children.prefix(remaining) {
            remaining -= 1
            guard let info = try? statIfPresent(file) else { continue }
            if depth > 0, isType(info, S_IFDIR) { directories.append((file, depth - 1)) }
            if isType(info, S_IFREG), !occupied.contains(file.path), mimeType(for: file) != nil,
               FileState(info).identity == identity { return file }
        }
    }
    return nil
}
