import Darwin
import Foundation
import GRDB

public struct VaultMoveResult: Sendable {
    public let copied: Int
    public let problems: [String]
}

private enum VaultMoveError: LocalizedError {
    case overlapping, occupied, missing(String), pending

    var errorDescription: String? {
        switch self {
        case .overlapping: return "请选择当前托管库之外的文件夹。"
        case .occupied: return "目标文件夹中的 assets 已被占用。请选择新的文件夹。"
        case .missing(let name): return "找不到可验证的托管原图「\(name)」。请恢复原图后重试。"
        case .pending: return "上一次搬迁仍有文件待恢复或清理。请在设置中重试。"
        }
    }
}

extension LibraryStore {
    public static func relocateVault(in location: URL, to directory: URL) throws -> VaultMoveResult {
        try withWritableIndex(location) { index, queue in
            try queue.write { try VaultMove.createSchema($0) }
            if let pending = try queue.read({ try VaultMove.read($0) }) {
                let problems = try pending.finish(queue, index: index)
                guard problems.isEmpty else { return VaultMoveResult(copied: 0, problems: problems) }
            }
            let library = try queue.read { try snapshot(db: $0, index: index) }
            guard let root = canonicalFileURL(directory), root.path != "/" else { throw LibraryError.invalidVault }
            try requireDirectory(root, create: false)
            if root.path == library.vaultURL.path { return VaultMoveResult(copied: 0, problems: []) }
            let target = root.appendingPathComponent("assets", isDirectory: true)
            let profile = index.deletingLastPathComponent()
            guard !root.path.hasPrefix(library.vaultURL.path + "/"),
                  !library.vaultURL.path.hasPrefix(target.path + "/"), library.vaultURL.path != target.path,
                  profile.path != target.path, !profile.path.hasPrefix(target.path + "/"),
                  target.path != profile.appendingPathComponent("thumbnails").path else { throw VaultMoveError.overlapping }
            if try statIfPresent(target) != nil {
                try requireDirectory(target, create: false)
                guard try FileManager.default.contentsOfDirectory(atPath: target.path).isEmpty else {
                    throw VaultMoveError.occupied
                }
            }
            guard try queue.read({ try Int.fetchOne($0, sql: "SELECT count(*) FROM assetcrate_pending_imports") ?? 0 }) == 0
            else { throw ImportError.recoveryRequired }

            let move = VaultMove(marker: ".assetcrate-move-\(newIdentifier())", oldAssets: library.assetsURL,
                                 root: root, target: target, committed: false)
            let sources = try library.assets.filter { $0.storageMode == "managed" }.map { asset in
                guard safeChild(asset.id), let source = library.originalURL(for: asset),
                      let info = try statIfPresent(source) else { throw VaultMoveError.missing(asset.name) }
                let versions = try queue.read { try VersionStorage.history(for: asset.id, db: $0) }
                return SourceFile(id: asset.id, url: source, state: FileState(info), versions: versions)
            }
            try queue.write { db in
                try db.execute(sql: "INSERT INTO assetcrate_vault_move VALUES (1, ?, ?, ?, 0)",
                               arguments: [move.marker, move.oldAssets.path, move.root.path])
                for source in sources {
                    try db.execute(sql: """
                        INSERT INTO assetcrate_vault_move_entries (asset_id, filename, source_state)
                        VALUES (?, ?, ?)
                        """, arguments: [source.id, source.url.lastPathComponent, source.state.fingerprint])
                }
            }
            do {
                try requireDirectory(target, create: true)
                try Data(move.marker.utf8).write(to: move.markerURL, options: .withoutOverwriting)
                for source in sources {
                    let subdirectory = target.appendingPathComponent(source.id, isDirectory: true)
                    try FileManager.default.createDirectory(at: subdirectory, withIntermediateDirectories: false)
                    let output = subdirectory.appendingPathComponent(source.url.lastPathComponent)
                    try cloneOrCopy(source.url, to: output)
                    let from = VersionStorage(original: source.url)
                    let to = VersionStorage(original: output)
                    let portable = try from.readHistory(for: source.id)
                    guard portable?.0 == source.versions else { throw AssetVersionError.invalidManifest }
                    if let (history, state) = portable {
                        var copiedObjects: Set<String> = []
                        for version in history.versions where copiedObjects.insert(version.objectPath).inserted {
                            let verified = try from.verifiedObject(version)
                            try to.save(version, from: verified.url, state: verified.state)
                        }
                        guard try state.matches(from.manifest) else { throw ImportError.sourceChanged }
                        try to.write(history)
                    }
                    let hash = try sha256(source.url)
                    guard let copied = try statIfPresent(output), isType(copied, S_IFREG),
                          copied.st_size == source.state.size, try sha256(output) == hash,
                          try source.state.matches(source.url) else { throw ImportError.sourceChanged }
                    try queue.write { db in
                        try db.execute(sql: """
                            UPDATE assetcrate_vault_move_entries SET target_state = ?, sha256 = ? WHERE asset_id = ?
                            """, arguments: [FileState(copied).fingerprint, hash, source.id])
                    }
                }
                for source in sources {
                    guard try source.state.matches(source.url) else { throw ImportError.sourceChanged }
                }
                try queue.write { db in
                    for entry in try VaultMove.entries(db) {
                        let output = entry.file(in: target)
                        guard canonicalFileURL(output)?.path == output.path, let info = try statIfPresent(output),
                              isType(info, S_IFREG), FileState(info).fingerprint == entry.targetState else {
                            throw ImportError.sourceChanged
                        }
                        try db.execute(sql: """
                            UPDATE assets SET file_path = ?,
                                file_identity = CASE WHEN sha256 IS ? THEN ? ELSE NULL END,
                                file_modified = CASE WHEN sha256 IS ? THEN ? ELSE NULL END,
                                file_changed = CASE WHEN sha256 IS ? THEN ? ELSE NULL END,
                                file_status = CASE WHEN sha256 IS ? THEN 'ok' ELSE 'pending_version' END
                            WHERE id = ? AND file_path = ? AND storage_mode = 'managed'
                            """, arguments: [output.path, entry.hash, FileState(info).identity, entry.hash, FileState(info).modification, entry.hash, FileState(info).change,
                                              entry.hash, entry.id, entry.file(in: move.oldAssets).path])
                        guard db.changesCount == 1 else { throw ImportError.sourceChanged }
                    }
                    try db.execute(sql: "UPDATE vault_location SET root_path = ?, assets_path = ? WHERE id = 1",
                                   arguments: [root.path, target.path])
                    try db.execute(sql: "UPDATE assetcrate_vault_move SET committed = 1 WHERE id = 1")
                }
            } catch {
                do {
                    guard try move.finish(queue, index: index).isEmpty else { throw VaultMoveError.pending }
                } catch { throw VaultMoveError.pending }
                throw error
            }
            let committed = VaultMove(marker: move.marker, oldAssets: move.oldAssets, root: move.root,
                                      target: move.target, committed: true)
            do { return VaultMoveResult(copied: sources.count, problems: try committed.finish(queue, index: index)) }
            catch { return VaultMoveResult(copied: sources.count, problems: [error.localizedDescription]) }
        }
    }

    public static func finishVaultMove(in location: URL) throws -> VaultMoveResult {
        try withWritableIndex(location) { index, queue in
            let move = try queue.read { try VaultMove.read($0) }
            return VaultMoveResult(copied: 0, problems: try move?.finish(queue, index: index) ?? [])
        }
    }

}

private struct SourceFile {
    let id: String
    let url: URL
    let state: FileState
    let versions: AssetVersionHistory?
}

private struct MoveEntry {
    let id: String
    let filename: String
    let sourceState: String
    let targetState: String?
    let hash: String?

    func file(in directory: URL) -> URL {
        directory.appendingPathComponent(id, isDirectory: true).appendingPathComponent(filename)
    }
}

private struct VaultMove {
    let marker: String
    let oldAssets: URL
    let root: URL
    let target: URL
    let committed: Bool
    var markerURL: URL { target.appendingPathComponent(marker) }

    static func createSchema(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS assetcrate_vault_move (
                id INTEGER PRIMARY KEY CHECK (id = 1), marker TEXT NOT NULL,
                old_assets TEXT NOT NULL, new_root TEXT NOT NULL, committed INTEGER NOT NULL
            );
            CREATE TABLE IF NOT EXISTS assetcrate_vault_move_entries (
                asset_id TEXT PRIMARY KEY, filename TEXT NOT NULL, source_state TEXT NOT NULL,
                target_state TEXT, sha256 TEXT
            );
            """)
    }

    static func read(_ db: Database) throws -> Self? {
        guard try db.tableExists("assetcrate_vault_move"),
              let row = try Row.fetchOne(db, sql: "SELECT * FROM assetcrate_vault_move WHERE id = 1") else { return nil }
        let marker: String = row["marker"]
        let prefix = ".assetcrate-move-"
        guard marker.hasPrefix(prefix), UUID(uuidString: String(marker.dropFirst(prefix.count))) != nil,
              let source = absoluteFileURL(row["old_assets"]), let root = absoluteFileURL(row["new_root"]),
              source.path != "/", root.path != "/" else { throw LibraryError.invalidVault }
        let target = root.appendingPathComponent("assets", isDirectory: true)
        guard source.path != target.path, !target.path.hasPrefix(source.path + "/"),
              !source.path.hasPrefix(target.path + "/") else { throw LibraryError.invalidVault }
        return Self(marker: marker, oldAssets: source, root: root, target: target, committed: row["committed"])
    }

    static func entries(_ db: Database) throws -> [MoveEntry] {
        try Row.fetchAll(db, sql: "SELECT * FROM assetcrate_vault_move_entries ORDER BY asset_id").map { row in
            let id: String = row["asset_id"]
            let filename: String = row["filename"]
            guard safeChild(id), safeChild(filename) else { throw LibraryError.invalidVault }
            return MoveEntry(id: id, filename: filename, sourceState: row["source_state"],
                             targetState: row["target_state"], hash: row["sha256"])
        }
    }

    func finish(_ queue: DatabaseQueue, index: URL) throws -> [String] {
        // Refuse to interpret a missing mount as a missing staged file.
        try requireDirectory(root, create: false)
        let (entries, allReferences, managedPaths, indexedAssets) = try queue.read { db in
            let assets = try String.fetchOne(db, sql: "SELECT assets_path FROM vault_location WHERE id = 1")
            let files = try Row.fetchAll(db, sql: "SELECT id, file_path, storage_mode FROM assets")
            var references: Set<String> = []
            var paths: [String: String] = [:]
            for row in files {
                let path: String = row["file_path"]
                references.insert(path)
                if (row["storage_mode"] as String) == "managed" { paths[row["id"]] = path }
                else if let url = absoluteFileURL(path), let canonical = canonicalFileURL(url) {
                    references.insert(canonical.path)
                }
            }
            return (try Self.entries(db), references, paths, assets)
        }
        guard indexedAssets == (committed ? target.path : oldAssets.path) else { throw VaultMoveError.pending }
        var problems: [String] = []
        var preserved: [String] = []
        let markerPresent = try statIfPresent(markerURL) != nil
        if committed {
            let mirror = try flushPortableMetadata(in: index, queue: queue)
            guard mirror.problems.isEmpty else { return mirror.problems }
            for entry in entries {
                let source = entry.file(in: oldAssets)
                let output = entry.file(in: target)
                do {
                    // A cleanup attempt can resume after the original or some objects have been removed.
                    try requireDirectory(oldAssets.deletingLastPathComponent(), create: false)
                    guard try statIfPresent(source.deletingLastPathComponent()) != nil else { continue }
                    try requireDirectory(source.deletingLastPathComponent(), create: false)
                    if allReferences.contains(source.path) || managedPaths[entry.id] != output.path {
                        preserved.append("「\(entry.filename)」仍被引用或已不在新库中，旧副本已保留。")
                        continue
                    }
                    let versioned = VersionStorage(original: output)
                    let history = try queue.read { try VersionStorage.history(for: entry.id, db: $0) }
                    guard try versioned.readHistory(for: entry.id)?.0 == history else { throw AssetVersionError.invalidManifest }
                    var checkedObjects: Set<String> = []
                    for version in history?.versions ?? [] where checkedObjects.insert(version.objectPath).inserted {
                        _ = try versioned.verifiedObject(version)
                    }
                    if let sourceInfo = try statIfPresent(source) {
                        guard canonicalFileURL(source)?.path == source.path, canonicalFileURL(output)?.path == output.path,
                              let copyInfo = try statIfPresent(output), isType(sourceInfo, S_IFREG), isType(copyInfo, S_IFREG),
                              FileState(sourceInfo).fingerprint == entry.sourceState,
                              FileState(copyInfo).fingerprint == entry.targetState,
                              let hash = entry.hash, try sha256(output) == hash else { throw ImportError.sourceChanged }
                        try removeStagedFile(source)
                    }
                    try VersionStorage(original: source).removeFiles()
                    try removePortableMetadata(beside: source, assetId: entry.id)
                    _ = rmdir(source.deletingLastPathComponent().path)
                } catch {
                    problems.append("「\(entry.filename)」的旧副本仍保留。\(error.localizedDescription)")
                }
            }
            if problems.isEmpty, canonicalFileURL(oldAssets)?.path == oldAssets.path { _ = rmdir(oldAssets.path) }
        } else if markerPresent {
            try requireDirectory(target, create: false)
            guard canonicalFileURL(markerURL)?.path == markerURL.path,
                  try Data(contentsOf: markerURL) == Data(marker.utf8) else { throw VaultMoveError.pending }
            for entry in entries {
                let output = entry.file(in: target)
                do {
                    if let info = try statIfPresent(output) {
                        guard canonicalFileURL(output)?.path == output.path, isType(info, S_IFREG),
                              entry.targetState == nil || FileState(info).fingerprint == entry.targetState else {
                            throw ImportError.sourceChanged
                        }
                        try removeStagedFile(output)
                    }
                    let parent = output.deletingLastPathComponent()
                    if canonicalFileURL(parent)?.path == parent.path {
                        try VersionStorage(original: output).removeFiles()
                        _ = rmdir(parent.path)
                    }
                } catch {
                    problems.append("「\(entry.filename)」的搬迁临时副本未清理。\(error.localizedDescription)")
                }
            }
        }
        guard problems.isEmpty else { return problems }
        if markerPresent {
            guard canonicalFileURL(markerURL)?.path == markerURL.path,
                  try Data(contentsOf: markerURL) == Data(marker.utf8) else { throw VaultMoveError.pending }
            try removeStagedFile(markerURL)
        }
        if !committed, markerPresent, canonicalFileURL(target)?.path == target.path { _ = rmdir(target.path) }
        try queue.write { try $0.execute(sql: "DELETE FROM assetcrate_vault_move_entries; DELETE FROM assetcrate_vault_move;") }
        return preserved
    }
}

private extension FileState {
    var fingerprint: String {
        "\(identity):\(size):\(modified.tv_sec):\(modified.tv_nsec):\(changed.tv_sec):\(changed.tv_nsec)"
    }
}
