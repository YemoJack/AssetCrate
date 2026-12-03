import CryptoKit
import Darwin
import Foundation
import GRDB
import os

public struct AssetVersion: Codable, Equatable, Identifiable, Sendable {
    public enum Source: String, Codable, Sendable {
        case imported, baseline, file, clipboard, reread, external, restored
    }

    public var id: Int { number }
    public let number: Int
    public let objectPath: String
    public let sha256: String
    public let size: Int64
    public let width: Int
    public let height: Int
    public let durationMS: Int64?
    public let source: Source
    public let createdAt: Int64
    public let note: String?
    public let restoredFrom: Int?

    init(number: Int, original: URL, prepared: PreparedFile, source: Source, restoredFrom: Int? = nil, note: String? = nil) {
        self.number = number
        sha256 = prepared.hash
        objectPath = "objects/\(prepared.hash).\(original.pathExtension.lowercased())"
        size = prepared.state.size
        width = prepared.media.width
        height = prepared.media.height
        durationMS = prepared.media.durationMS
        self.source = source
        createdAt = nowMilliseconds()
        self.note = note
        self.restoredFrom = restoredFrom
    }

    init(row: Row) {
        number = row["version"]
        objectPath = row["object_path"]
        sha256 = row["sha256"]
        size = row["size"]
        width = row["width"]
        height = row["height"]
        durationMS = row["duration_ms"]
        source = Source(rawValue: row["source"]) ?? .baseline
        createdAt = row["created_at"]
        note = row["note"]
        restoredFrom = row["restored_from"]
    }

    func insert(for id: String, db: Database) throws {
        try db.execute(sql: """
            INSERT INTO asset_versions
                (asset_id, version, object_path, sha256, size, width, height, duration_ms, source, created_at, note, restored_from)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, arguments: [id, number, objectPath, sha256, size, width, height, durationMS,
                              source.rawValue, createdAt, note, restoredFrom])
    }

    func confirm(for id: String, db: Database) throws {
        try insert(for: id, db: db)
        try db.execute(sql: "UPDATE assets SET current_version = ? WHERE id = ?", arguments: [number, id])
    }
}

public struct AssetVersionHistory: Codable, Equatable, Sendable {
    var schemaVersion = 1
    let assetID: String
    public let current: Int
    public let versions: [AssetVersion]
}

enum AssetVersionError: LocalizedError {
    case baselineRequired, invalidManifest, unavailable(Int), removeCurrent

    var errorDescription: String? {
        switch self {
        case .baselineRequired: return "工作文件与原索引不一致，无法建立版本基线。请确认可用内容，再重新读取原件或选择文件更新。"
        case .invalidManifest: return "版本清单格式无效，请检查托管目录中的 versions/index.json。"
        case .unavailable(let number): return "v\(number) 的快照缺失、大小不符或 SHA-256 校验失败。"
        case .removeCurrent: return "请先恢复其他版本，再移除这条记录。"
        }
    }
}

extension LibraryStore {
    public static func versionHistory(for id: String, in location: URL) throws -> AssetVersionHistory? {
        let index = try existingIndex(location)
        return try reader(index).read { db in
            guard try !OriginalUpdate.needsRecovery(in: db), try !VersionStorage.needsRecovery(in: db)
            else { throw OriginalUpdateError.recoveryRequired(index) }
            return try VersionStorage.history(for: id, db: db)
        }
    }

    public static func versionPreviewURL(for id: String, version: Int, in location: URL) throws -> URL {
        let library = try open(location)
        guard let asset = library.assets.first(where: { $0.id == id && $0.storageMode == "managed" }),
              let storage = VersionStorage(asset: asset, assets: library.assetsURL),
              let item = try versionHistory(for: id, in: library.indexURL)?.versions.first(where: { $0.number == version })
        else { throw AssetVersionError.unavailable(version) }
        return try storage.verifiedObject(item).url
    }

    public static func restoreVersion(_ version: Int, for id: String, in location: URL) async throws -> OriginalUpdateResult {
        let input = try versionPreviewURL(for: id, version: version, in: location)
        return try await updateOriginal(id, input: input, in: location, sourceKind: .restored, restoredFrom: version,
                                        trash: trashOriginal)
    }

    public static func removeVersion(_ version: Int, for id: String, in location: URL) throws {
        try withWritableIndex(location, mirror: false) { index, queue in
            try queue.write { db in
                guard let history = try VersionStorage.history(for: id, db: db) else {
                    throw AssetVersionError.unavailable(version)
                }
                guard version != history.current else { throw AssetVersionError.removeCurrent }
                try db.execute(sql: "DELETE FROM asset_versions WHERE asset_id = ? AND version = ?", arguments: [id, version])
            }
            try VersionStorage.recover(in: queue, index: index)
        }
    }

    @discardableResult
    public static func ensureVersionBaseline(for id: String, in location: URL) async throws -> Bool {
        let library = try open(location)
        guard let asset = library.assets.first(where: { $0.id == id && $0.storageMode == "managed" })
        else { throw MutationError.invalidAssets }
        guard asset.currentVersion == nil else { return false }
        guard let original = library.originalURL(for: asset), let state = try originalFileState(original),
              let expected = asset.contentHash, let mime = mimeType(for: original),
              try sha256(original) == expected else { throw AssetVersionError.baselineRequired }
        let prepared = try await prepareFile(original, mime: mime, state: state)
        guard prepared.hash == expected else { throw AssetVersionError.baselineRequired }
        return try withWritableIndex(library.indexURL, mirror: false) { index, queue in
            guard let row = try queue.read({ try Row.fetchOne($0, sql: "SELECT * FROM assets WHERE id = ?", arguments: [id]) })
            else { throw MutationError.invalidAssets }
            let latest = LibraryAsset(row: row)
            guard latest.currentVersion == nil else { return false }
            guard latest.storageMode == "managed", latest.path == asset.path, latest.contentHash == expected,
                  let verified = try prepared.state.revalidateSource(original, hash: expected, verifyHash: true)
            else { throw OriginalUpdateError.changed }
            let version = AssetVersion(number: 1, original: original, prepared: prepared, source: .baseline)
            let storage = VersionStorage(original: original)
            try validatePortableAsset(id, beside: original)
            try storage.save(version, from: original, state: verified)
            try queue.write { db in
                try db.execute(sql: "UPDATE assets SET file_identity = ?, file_modified = ?, file_changed = ?, file_status = 'ok' WHERE id = ?",
                               arguments: [verified.identity, verified.modification, verified.change, id])
                try version.confirm(for: id, db: db)
            }
            try VersionStorage.recover(in: queue, index: index)
            return true
        }
    }
}

struct VersionStorage {
    let original: URL
    var root: URL { original.deletingLastPathComponent().appendingPathComponent("versions", isDirectory: true) }
    var manifest: URL { root.appendingPathComponent("index.json") }
    private var objects: URL { root.appendingPathComponent("objects", isDirectory: true) }

    init(original: URL) { self.original = original }

    init?(asset: LibraryAsset, assets: URL) {
        guard safeChild(asset.id), let original = absoluteFileURL(asset.path), safeChild(original.lastPathComponent),
              original.deletingLastPathComponent().path == assets.appendingPathComponent(asset.id).path else { return nil }
        self.original = original
    }

    static func createSchema(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS asset_versions (
                asset_id TEXT NOT NULL REFERENCES assets(id) ON DELETE CASCADE, version INTEGER NOT NULL,
                object_path TEXT NOT NULL, sha256 TEXT NOT NULL, size INTEGER NOT NULL, width INTEGER NOT NULL,
                height INTEGER NOT NULL, duration_ms INTEGER, source TEXT NOT NULL, created_at INTEGER NOT NULL,
                note TEXT, restored_from INTEGER, PRIMARY KEY (asset_id, version)
            );
            CREATE TABLE IF NOT EXISTS assetcrate_version_dirty (
                asset_id TEXT PRIMARY KEY REFERENCES assets(id) ON DELETE CASCADE
            );
            CREATE TRIGGER IF NOT EXISTS assetcrate_version_added AFTER INSERT ON asset_versions BEGIN
                INSERT INTO assetcrate_version_dirty VALUES (NEW.asset_id) ON CONFLICT DO NOTHING;
            END;
            CREATE TRIGGER IF NOT EXISTS assetcrate_version_removed AFTER DELETE ON asset_versions
            WHEN EXISTS (SELECT 1 FROM assets WHERE id = OLD.asset_id) BEGIN
                INSERT INTO assetcrate_version_dirty VALUES (OLD.asset_id) ON CONFLICT DO NOTHING;
            END;
            """)
    }

    static func history(for id: String, db: Database) throws -> AssetVersionHistory? {
        guard try db.tableExists("asset_versions"),
              let current = try Int.fetchOne(db, sql: "SELECT current_version FROM assets WHERE id = ?", arguments: [id])
        else { return nil }
        let versions = try Row.fetchAll(db, sql: "SELECT * FROM asset_versions WHERE asset_id = ? ORDER BY version",
                                        arguments: [id]).map(AssetVersion.init)
        return AssetVersionHistory(assetID: id, current: current, versions: versions)
    }

    static func needsRecovery(in db: Database) throws -> Bool {
        try db.tableExists("assetcrate_version_dirty")
            && Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM assetcrate_version_dirty)") == true
    }

    static func recover(in queue: DatabaseQueue, index: URL, assetID: String? = nil) throws {
        let (_, assets) = try queue.read { try LibraryStore.vaultLocation(db: $0, profile: index.deletingLastPathComponent()) }
        let work: [(asset: LibraryAsset, storage: VersionStorage, history: AssetVersionHistory)] = try queue.read { db in
            let dirtyAssets = try Row.fetchAll(db, sql: """
                SELECT assets.* FROM assets JOIN assetcrate_version_dirty ON assetcrate_version_dirty.asset_id = assets.id
                WHERE (? IS NULL OR assets.id = ?) ORDER BY assets.id
                """, arguments: [assetID, assetID]).map(LibraryAsset.init)
            guard !dirtyAssets.isEmpty else { return [] }
            let ids = dirtyAssets.map(\.id)
            var versionsByAsset: [String: [AssetVersion]] = [:]
            versionsByAsset.reserveCapacity(ids.count)
            let chunkSize = 500
            var offset = 0
            while offset < ids.count {
                let end = min(offset + chunkSize, ids.count)
                let slice = ids[offset..<end]
                let placeholders = Array(repeating: "?", count: slice.count).joined(separator: ", ")
                let cursor = try Row.fetchCursor(db, sql: """
                    SELECT asset_id, version, object_path, sha256, size, width, height, duration_ms, source, created_at, note, restored_from
                    FROM asset_versions WHERE asset_id IN (\(placeholders)) ORDER BY asset_id, version
                    """, arguments: StatementArguments(slice))
                while let row = try cursor.next() {
                    let aid: String = row[0]
                    versionsByAsset[aid, default: []].append(AssetVersion(row: row))
                }
                offset = end
            }
            return try dirtyAssets.map { asset in
                guard let storage = VersionStorage(asset: asset, assets: assets),
                      let current = asset.currentVersion else { throw AssetVersionError.invalidManifest }
                let history = AssetVersionHistory(assetID: asset.id, current: current,
                                                  versions: versionsByAsset[asset.id] ?? [])
                return (asset, storage, history)
            }
        }
        guard !work.isEmpty else { return }

        if work.count == 1 {
            let item = work[0]
            try item.storage.write(item.history)
            try item.storage.prune(keeping: Set(item.history.versions.map(\.objectPath)))
        } else {
            let workerCount = min(4, work.count)
            let nextIdx = OSAllocatedUnfairLock<Int>(initialState: 0)
            let firstError = OSAllocatedUnfairLock<Error?>(initialState: nil)
            DispatchQueue.concurrentPerform(iterations: workerCount) { _ in
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                while true {
                    if firstError.withLock({ $0 != nil }) { return }
                    let idx = nextIdx.withLock { i -> Int in
                        let cur = i; i += 1; return cur
                    }
                    guard idx < work.count else { return }
                    let item = work[idx]
                    autoreleasepool {
                        do {
                            try item.storage.write(item.history, encoder: encoder)
                            try item.storage.prune(keeping: Set(item.history.versions.map(\.objectPath)))
                        } catch {
                            firstError.withLock { if $0 == nil { $0 = error } }
                        }
                    }
                    if firstError.withLock({ $0 != nil }) { return }
                }
            }
            if let error = firstError.withLock({ $0 }) { throw error }
        }

        let ids = work.map(\.asset.id)
        let flushResult = try flushPortableAssets(ids, in: assets, queue: queue, alsoClearVersionDirty: true)
        if let firstError = flushResult.firstError { throw firstError }
    }

    func readHistory(for id: String) throws -> (AssetVersionHistory, FileState)? {
        guard try statIfPresent(root) != nil else { return nil }
        try requireDirectory(root, create: false)
        guard let info = try statIfPresent(manifest) else { return nil }
        guard isType(info, S_IFREG), info.st_size <= 32 * 1024 * 1024,
              canonicalFileURL(manifest)?.path == manifest.path else { throw AssetVersionError.invalidManifest }
        let state = FileState(info)
        let data = try Data(contentsOf: manifest)
        let history = try JSONDecoder().decode(AssetVersionHistory.self, from: data)
        guard try state.matches(manifest), history.schemaVersion == 1, history.assetID == id,
              history.current > 0, history.versions.last?.number == history.current,
              history.versions.map(\.number) == Array(Set(history.versions.map(\.number))).sorted(),
              history.versions.allSatisfy({ valid($0) }) else { throw AssetVersionError.invalidManifest }
        return (history, state)
    }

    func verifiedObject(_ version: AssetVersion) throws -> (url: URL, state: FileState) {
        guard valid(version) else { throw AssetVersionError.invalidManifest }
        return try verifiedObject(hash: version.sha256, size: version.size, version: version.number)
    }

    func verifiedObject(hash: String, size: Int64, version: Int) throws -> (url: URL, state: FileState) {
        let path = "objects/\(hash).\(original.pathExtension.lowercased())"
        guard isObjectPath(path) else { throw AssetVersionError.invalidManifest }
        let url = root.appendingPathComponent(path)
        guard canonicalFileURL(url)?.path == url.path, let info = try statIfPresent(url), isType(info, S_IFREG),
              info.st_size == size, info.st_mode & 0o222 == 0 else { throw AssetVersionError.unavailable(version) }
        let state = FileState(info)
        guard try sha256(url) == hash, try state.matches(url) else { throw AssetVersionError.unavailable(version) }
        return (url, state)
    }

    func save(_ version: AssetVersion, from source: URL, state: FileState) throws {
        guard valid(version) else { throw AssetVersionError.invalidManifest }
        try requireDirectory(root.deletingLastPathComponent(), create: false)
        try requireDirectory(root, create: true)
        try requireDirectory(objects, create: true)
        let object = root.appendingPathComponent(version.objectPath)
        if try statIfPresent(object) != nil {
            _ = try verifiedObject(version)
            return
        }
        let staged = objects.appendingPathComponent(".assetcrate-\(newIdentifier())")
        defer { try? removeStagedFile(staged) }
        let cloned = try cloneOrCopyWithHashCheck(source, to: staged, expectedHash: version.sha256, mode: 0o444)
        if cloned {
            guard chmod(staged.path, 0o444) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        guard let copied = try originalFileState(staged), copied.size == version.size,
              try state.revalidateSource(source, hash: version.sha256) != nil
        else { throw OriginalUpdateError.changed }
        guard renamex_np(staged.path, object.path, UInt32(RENAME_EXCL)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    func write(_ history: AssetVersionHistory, encoder providedEncoder: JSONEncoder? = nil) throws {
        try requireDirectory(root, create: false)
        if let info = try statIfPresent(manifest), !isType(info, S_IFREG) { throw AssetVersionError.invalidManifest }
        let encoder: JSONEncoder
        if let providedEncoder {
            encoder = providedEncoder
        } else {
            let created = JSONEncoder()
            created.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            encoder = created
        }
        try encoder.encode(history).write(to: manifest, options: .atomic)
    }

    func prune(keeping paths: Set<String>) throws {
        guard try statIfPresent(objects) != nil else { return }
        try requireDirectory(objects, create: false)
        for url in try FileManager.default.contentsOfDirectory(at: objects, includingPropertiesForKeys: nil) {
            let name = url.lastPathComponent
            let isStaged = name.hasPrefix(".assetcrate-") && UUID(uuidString: String(name.dropFirst(".assetcrate-".count))) != nil
            let objectPath = "objects/\(name)"
            if isStaged || (isObjectPath(objectPath) && !paths.contains(objectPath)) { try removeStagedFile(url) }
        }
    }

    func removeFiles() throws {
        guard try statIfPresent(root) != nil else { return }
        try requireDirectory(root, create: false)
        try prune(keeping: [])
        try removeStagedFile(manifest)
        _ = rmdir(objects.path)
        _ = rmdir(root.path)
    }

    private func valid(_ version: AssetVersion) -> Bool {
        version.number > 0 && version.size >= 0 && version.width >= 0 && version.height >= 0
            && isObjectPath(version.objectPath)
            && version.objectPath == "objects/\(version.sha256).\(original.pathExtension.lowercased())"
            && (version.restoredFrom.map { $0 > 0 && $0 < version.number } ?? true)
    }

    private func isObjectPath(_ path: String) -> Bool {
        let prefix = "objects/"
        let suffix = "." + original.pathExtension.lowercased()
        guard path.hasPrefix(prefix), path.hasSuffix(suffix), path.utf8.count == prefix.utf8.count + 64 + suffix.utf8.count
        else { return false }
        return path.dropFirst(prefix.count).dropLast(suffix.count).utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }
}

func hexDigest(_ digest: SHA256.Digest) -> String {
    let hexChars: [UInt8] = Array("0123456789abcdef".utf8)
    var bytes = [UInt8](repeating: 0, count: 64)
    var offset = 0
    for byte in digest {
        bytes[offset] = hexChars[Int(byte >> 4)]
        bytes[offset + 1] = hexChars[Int(byte & 0x0F)]
        offset += 2
    }
    return String(decoding: bytes, as: UTF8.self)
}

/// Copies `source` to `destination` in a single streaming pass while computing its SHA-256 digest.
func copyAndHash(_ source: URL, to destination: URL, mode: mode_t? = nil, ensureWritable: Bool = false) throws -> String {
    let srcFD = Darwin.open(source.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard srcFD >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer { Darwin.close(srcFD) }
    var srcInfo = stat()
    guard fstat(srcFD, &srcInfo) == 0, isType(srcInfo, S_IFREG) else { throw ImportError.sourceChanged }

    let createMode: mode_t
    if let mode {
        createMode = mode
    } else {
        let base = srcInfo.st_mode & 0o777
        createMode = ensureWritable ? (base | 0o200) : base
    }
    let dstFD = Darwin.open(destination.path, O_CREAT | O_EXCL | O_NOFOLLOW | O_WRONLY | O_CLOEXEC, createMode)
    guard dstFD >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    var completed = false
    defer {
        Darwin.close(dstFD)
        if !completed { _ = unlink(destination.path) }
    }

    var buffer = [UInt8](repeating: 0, count: 256 * 1024)
    var hasher = SHA256()
    while true {
        try Task.checkCancellation()
        let readCount = buffer.withUnsafeMutableBytes { ptr in
            Darwin.read(srcFD, ptr.baseAddress, ptr.count)
        }
        if readCount < 0 {
            if errno == EINTR { continue }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        if readCount == 0 { break }
        buffer.withUnsafeBytes { ptr in
            hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: ptr.prefix(readCount)))
        }
        var writtenTotal = 0
        while writtenTotal < readCount {
            let written = buffer.withUnsafeBytes { ptr in
                Darwin.write(dstFD, ptr.baseAddress!.advanced(by: writtenTotal), readCount - writtenTotal)
            }
            if written < 0 {
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            writtenTotal += written
        }
    }
    if let mode, fchmod(dstFD, mode) != 0 {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    } else if ensureWritable, (srcInfo.st_mode & 0o200) == 0, fchmod(dstFD, createMode) != 0 {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    completed = true
    return hexDigest(hasher.finalize())
}

/// Attempts an atomic APFS `clonefile`; on cross-volume/non-APFS fallback performs a single-pass
/// copy+SHA-256 and verifies the copied bytes match `expectedHash`. Returns `true` if cloned via APFS.
func cloneOrCopyWithHashCheck(_ source: URL, to destination: URL, expectedHash: String,
                              mode: mode_t? = nil, ensureWritable: Bool = false) throws -> Bool {
    if clonefile(source.path, destination.path, UInt32(CLONE_NOFOLLOW)) == 0 {
        if ensureWritable, let info = try statIfPresent(destination), info.st_mode & 0o200 == 0,
           chmod(destination.path, (info.st_mode & 0o777) | 0o200) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return true
    }
    let code = errno
    guard code == EXDEV || code == ENOTSUP || code == ENOSYS || code == EINVAL else {
        throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
    let copiedHash = try copyAndHash(source, to: destination, mode: mode, ensureWritable: ensureWritable)
    guard copiedHash == expectedHash else { throw ImportError.sourceChanged }
    return false
}

func cloneOrCopy(_ source: URL, to destination: URL) throws {
    if clonefile(source.path, destination.path, UInt32(CLONE_NOFOLLOW)) == 0 { return }
    let code = errno
    guard code == EXDEV || code == ENOTSUP || code == ENOSYS || code == EINVAL else {
        throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
    try FileManager.default.copyItem(at: source, to: destination)
}

func copyWorkingFile(_ source: URL, to destination: URL) throws {
    try cloneOrCopy(source, to: destination)
    if let info = try statIfPresent(destination), info.st_mode & 0o200 == 0,
       chmod(destination.path, (info.st_mode & 0o777) | 0o200) != 0 {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
