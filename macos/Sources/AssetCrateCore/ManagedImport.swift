import CryptoKit
import Darwin
import Foundation
import GRDB

public enum ImportMode: Equatable, Sendable { case copy, move }

public struct ImportResult: Sendable {
    public fileprivate(set) var imported = 0
    public fileprivate(set) var linked = 0
    public fileprivate(set) var skipped = 0
    public fileprivate(set) var failed = 0
    public fileprivate(set) var missing = 0
    public fileprivate(set) var messages: [String] = []
}

enum ImportError: LocalizedError {
    case libraryInUse, unsupportedImage, unsupportedAsset, externalModelResources, thumbnailWrite, sourceChanged, invalidTarget, recoveryRequired

    var errorDescription: String? {
        switch self {
        case .libraryInUse: return "素材库正在使用。请完全退出 Electron 或等待另一轮导入结束后重试。"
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
                                   scope: LibraryScope = .all) throws -> ImportResult {
        try importFiles(sources, into: location, mode: mode, scope: scope) {
            try FileManager.default.trashItem(at: $0, resultingItemURL: nil)
        }
    }

    static func importFiles(_ sources: [URL], into location: URL, mode: ImportMode, scope: LibraryScope,
                            trash: (URL) throws -> Void) throws -> ImportResult {
        try withWritableIndex(location) { index, queue in
            let profile = index.deletingLastPathComponent()
            let (vault, assets) = try queue.read { try vaultLocation(db: $0, profile: profile) }
            let thumbnails = profile.appendingPathComponent("thumbnails", isDirectory: true)
            try requireDirectory(vault, create: vault.path == profile.appendingPathComponent("vault").path)
            try requireDirectory(assets, create: true)
            try requireDirectory(thumbnails, create: true)
            let importer = ManagedImporter(queue: queue, vault: vault, assets: assets, thumbnails: thumbnails)
            try importer.recover()
            let target = try queue.read { try ImportTarget(scope: scope, db: $0) }
            return importer.run(sources, mode: mode, target: target, shared: scope == .shared, trash: trash)
        }
    }

    public static func migrateLegacyAssets(in location: URL) throws -> ImportResult {
        try withWritableIndex(location) { index, queue in
            let library = try queue.read { try snapshot(db: $0, index: index) }
            let profile = index.deletingLastPathComponent()
            let thumbnails = profile.appendingPathComponent("thumbnails", isDirectory: true)
            try requireDirectory(library.vaultURL, create: library.vaultURL.path == profile.appendingPathComponent("vault").path)
            try requireDirectory(library.assetsURL, create: true)
            try requireDirectory(thumbnails, create: true)
            let importer = ManagedImporter(queue: queue, vault: library.vaultURL, assets: library.assetsURL, thumbnails: thumbnails)
            try importer.recover()
            var result = ImportResult()
            for asset in library.assets where asset.storageMode == "legacy_external" {
                do {
                    guard let source = library.originalURL(for: asset) ?? searchLegacyOriginal(asset, in: library) else {
                        result.missing += 1
                        try queue.write { db in
                            try db.execute(sql: "UPDATE assets SET file_status = 'missing' WHERE id = ?", arguments: [asset.id])
                        }
                        continue
                    }
                    let (state, mime) = try pickedAsset(source)
                    let hash = try sha256(source)
                    guard try state.matches(source) else { throw ImportError.sourceChanged }
                    try importer.importOne(source, state: state, hash: hash, mime: mime,
                                           target: nil, shared: asset.shared, legacyID: asset.id)
                    result.imported += 1
                    do { try removeUnusedThumbnail(for: asset, in: library, queue: queue) }
                    catch { result.messages.append("\(asset.name) · 旧缩略图仍在索引目录。\(error.localizedDescription)") }
                } catch {
                    result.failed += 1
                    result.messages.append("\(asset.name) · \(error.localizedDescription)")
                }
            }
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

    public static func relinkLegacyOriginal(_ id: String, to input: URL, in location: URL) throws {
        try withWritableIndex(location) { index, queue in
            let library = try queue.read { try snapshot(db: $0, index: index) }
            guard let asset = library.assets.first(where: { $0.id == id && $0.storageMode == "legacy_external" }),
                  let source = canonicalFileURL(input), !source.path.hasPrefix(library.vaultURL.path + "/") else {
                throw MutationError.invalidAssets
            }
            guard !library.assets.contains(where: { $0.id != id && ($0.path == source.path || library.originalURL(for: $0) == source) }) else {
                throw CocoaError(.fileWriteFileExists)
            }
            let (state, mime) = try pickedAsset(source)
            let thumbnails = index.deletingLastPathComponent().appendingPathComponent("thumbnails", isDirectory: true)
            try requireDirectory(thumbnails, create: true)
            let jpeg = mime == "image/jpeg"
            let thumbnail = thumbnails.appendingPathComponent(newIdentifier() + (jpeg ? ".jpg" : ".png"))
            var committed = false
            defer { if !committed { try? removeStagedFile(thumbnail) } }
            let dimensions = try AssetMedia.derive(from: source, mimeType: mime, thumbnail: thumbnail)
            let thumbnailPath = AssetMediaKind(mimeType: mime) == .model ? "" : thumbnail.path
            let generation = try PNGGeneration.encoded(for: source, mimeType: mime)
            guard try state.matches(source) else { throw ImportError.sourceChanged }
            try queue.write { db in
                try db.execute(sql: """
                    UPDATE assets SET name = ?, file_path = ?, size = ?, mime_type = ?, thumbnail_path = ?,
                        width = ?, height = ?, file_identity = ?, sha256 = NULL, file_status = 'ok',
                        generation_json = ?, duration_ms = ? WHERE id = ?
                    """, arguments: [source.lastPathComponent, source.path, state.size, mime, thumbnailPath,
                                      dimensions.width, dimensions.height, state.identity, generation, dimensions.durationMS, id])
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
            ("shared", "INTEGER NOT NULL DEFAULT 0"),
            ("generation_json", "TEXT"),
            ("duration_ms", "INTEGER"),
        ]
        for (name, type) in additions where !columns.contains(name) {
            try db.execute(sql: "ALTER TABLE assets ADD COLUMN \(name) \(type)")
        }
        try db.execute(sql: """
            CREATE INDEX IF NOT EXISTS assets_sha256 ON assets(sha256);
            CREATE TABLE IF NOT EXISTS vault_location (
                id INTEGER PRIMARY KEY CHECK (id = 1), root_path TEXT NOT NULL, assets_path TEXT NOT NULL
            );
            INSERT OR IGNORE INTO vault_location VALUES (1, ?, ?);
            CREATE TABLE IF NOT EXISTS assetcrate_pending_imports (
                id TEXT PRIMARY KEY, filename TEXT NOT NULL, suffix TEXT NOT NULL
            );
            """, arguments: [vault.path, assets.path])
    }
}

private struct ImportTarget {
    let project: String
    let category: String?

    init?(scope: LibraryScope, db: Database) throws {
        switch scope {
        case .project(let id), .uncategorized(let id): (project, category) = (id, nil)
        case .category(let id, let categoryID): (project, category) = (id, categoryID)
        default: return nil
        }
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

private struct ManagedImporter {
    let queue: DatabaseQueue
    let vault: URL
    let assets: URL
    let thumbnails: URL

    func run(_ sources: [URL], mode: ImportMode, target: ImportTarget?, shared: Bool, trash: (URL) throws -> Void) -> ImportResult {
        var result = ImportResult()
        var seen: Set<String> = []
        func visit(_ input: URL, explicit: Bool) {
            let url = input
            do {
                guard url.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
                guard let info = try statIfPresent(url) else { throw CocoaError(.fileNoSuchFile) }
                if isType(info, S_IFLNK) { return }
                guard let canonical = canonicalFileURL(url) else { throw CocoaError(.fileNoSuchFile) }
                guard canonical.path != vault.path, !canonical.path.hasPrefix(vault.path + "/"),
                      !canonical.path.hasPrefix(thumbnails.path + "/"), seen.insert(canonical.path).inserted else { return }
                if isType(info, S_IFDIR) {
                    for child in try FileManager.default.contentsOfDirectory(at: canonical, includingPropertiesForKeys: nil) {
                        visit(child, explicit: false)
                    }
                    return
                }
                guard isType(info, S_IFREG), let mime = mimeType(for: canonical) else {
                    if explicit { result.skipped += 1 }
                    return
                }
                let state = FileState(info)
                let hash = try sha256(canonical)
                guard try state.matches(canonical) else { throw ImportError.sourceChanged }
                if let duplicate = try findDuplicate(hash, target: target) {
                    let linked = try queue.write { db in
                        if shared { try db.execute(sql: "UPDATE assets SET shared = 1 WHERE id = ?", arguments: [duplicate]) }
                        return try target?.attach(duplicate, db: db) ?? false
                    }
                    if linked { result.linked += 1 }
                    else { result.skipped += 1 }
                    return
                }
                try importOne(canonical, state: state, hash: hash, mime: mime, target: target, shared: shared)
                result.imported += 1
                if mode == .move {
                    do {
                        guard try state.matches(canonical) else { throw ImportError.sourceChanged }
                        try trash(canonical)
                    } catch {
                        result.messages.append("\(canonical.lastPathComponent) 已入库，源文件未移到废纸篓。\(error.localizedDescription)")
                    }
                }
            } catch ImportError.unsupportedImage {
                result.skipped += 1
                result.messages.append("\(url.lastPathComponent) 无法解码。")
            } catch {
                result.failed += 1
                result.messages.append("\(url.lastPathComponent) · \(error.localizedDescription)")
            }
        }
        for source in sources { visit(source, explicit: true) }
        return result
    }

    private func findDuplicate(_ hash: String, target: ImportTarget?) throws -> String? {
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

    func importOne(_ source: URL, state: FileState, hash: String, mime: String,
                   target: ImportTarget?, shared: Bool, legacyID: String? = nil) throws {
        let extensionName = mime == "image/jpeg" ? "jpg" : "png"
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
            try FileManager.default.copyItem(at: source, to: destination)
            guard let copied = try statIfPresent(destination), isType(copied, S_IFREG),
                  copied.st_size == state.size, try sha256(destination) == hash, try state.matches(source) else {
                throw ImportError.sourceChanged
            }
            let dimensions = try AssetMedia.derive(from: destination, mimeType: mime, thumbnail: thumbnail)
            let thumbnailPath = AssetMediaKind(mimeType: mime) == .model ? "" : thumbnail.path
            let generation = try PNGGeneration.encoded(for: destination, mimeType: mime)
            try queue.write { db in
                if legacyID != nil {
                    try db.execute(sql: """
                        UPDATE assets SET name = ?, file_path = ?, mime_type = ?, size = ?, width = ?, height = ?,
                            thumbnail_path = ?, file_identity = ?, sha256 = ?, storage_mode = 'managed',
                            original_source_path = COALESCE(original_source_path, ?), file_status = 'ok', generation_json = ?, duration_ms = ?
                        WHERE id = ? AND storage_mode = 'legacy_external'
                        """, arguments: [file.filename, destination.path, mime, state.size, dimensions.width,
                                          dimensions.height, thumbnailPath, FileState(copied).identity, hash, source.path,
                                          generation, dimensions.durationMS, file.id])
                    guard db.changesCount == 1 else { throw MutationError.invalidAssets }
                } else {
                    try db.execute(sql: """
                        INSERT INTO assets (
                            id, name, file_path, mime_type, size, width, height, thumbnail_path, review_status, imported_at,
                            file_identity, sha256, storage_mode, original_source_path, file_status, shared, generation_json, duration_ms
                        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'inbox', ?, ?, ?, 'managed', ?, 'ok', ?, ?, ?)
                        """, arguments: [
                            file.id, file.filename, destination.path, mime, state.size, dimensions.width, dimensions.height,
                            thumbnailPath, nowMilliseconds(), FileState(copied).identity, hash, source.path, shared,
                            generation, dimensions.durationMS,
                        ])
                }
                _ = try target?.attach(file.id, db: db)
                try db.execute(sql: "DELETE FROM assetcrate_pending_imports WHERE id = ?", arguments: [file.id])
            }
        } catch {
            do { try recover(file) }
            catch { throw ImportError.recoveryRequired }
            throw error
        }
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
                try removeStagedFile(directory.appendingPathComponent(file.filename))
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

struct FileState {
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

    func matches(_ url: URL) throws -> Bool {
        guard let info = try statIfPresent(url), isType(info, S_IFREG) else { return false }
        let actual = FileState(info)
        return actual.identity == identity && actual.size == size
            && actual.modified.tv_sec == modified.tv_sec && actual.modified.tv_nsec == modified.tv_nsec
            && actual.changed.tv_sec == changed.tv_sec && actual.changed.tv_nsec == changed.tv_nsec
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
        hash.update(data: block)
    }
    return hash.finalize().map { String(format: "%02x", $0) }.joined()
}

func nowMilliseconds() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

func mimeType(for url: URL) -> String? {
    AssetMedia.formats[url.pathExtension.lowercased()]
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
