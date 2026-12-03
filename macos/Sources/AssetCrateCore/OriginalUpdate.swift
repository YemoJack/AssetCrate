import Darwin
import Foundation
import GRDB

public struct OriginalBackup: Identifiable, Sendable {
    public let id: String
    public let assetID: String
    public let url: URL
}

public enum OriginalUpdateResult: Sendable {
    case unchanged, duplicate(String), updated(OriginalBackup?)
}

enum OriginalUpdateError: LocalizedError {
    case formatMismatch, changed, recoveryRequired(URL)

    var errorDescription: String? {
        switch self {
        case .formatMismatch: return "请选择与托管原件 MIME 类型相同的文件。"
        case .changed: return "原件、索引或所选文件已变化。请重新查看素材后重试。"
        case .recoveryRequired(let url): return "原件更新有待恢复的数据。请检查文件及目录权限后重新打开素材库。\n\(url.path)"
        }
    }
}

enum OriginalUpdateCheckpoint {
    case prepared, filePublished, indexCommitted
}

extension LibraryStore {
    public static func replaceOriginal(_ id: String, with input: URL, in index: URL,
                                       fromClipboard: Bool = false, acceptingNewBaseline: Bool = false) async throws -> OriginalUpdateResult {
        try await updateOriginal(id, input: input, in: index, sourceKind: fromClipboard ? .clipboard : .file,
                                 acceptingNewBaseline: acceptingNewBaseline, trash: trashOriginal)
    }

    public static func rereadOriginal(_ id: String, in index: URL) async throws -> OriginalUpdateResult {
        try await updateOriginal(id, input: nil, in: index, sourceKind: .reread, trash: trashOriginal)
    }

    public static func retryTrashingOriginal(_ backupID: String, in location: URL) throws {
        try retryTrashingOriginal(backupID, in: location, trash: trashOriginal)
    }

    static func retryTrashingOriginal(_ backupID: String, in location: URL, trash: (URL) throws -> Void) throws {
        try withWritableIndex(location, mirror: false) { _, queue in
            guard let update = try queue.read({ try OriginalUpdate.fetch(in: $0, id: backupID, phase: .trash) }).first
            else { return }
            try update.trash(in: queue, using: trash)
        }
    }

    public static func originalWasModified(_ asset: LibraryAsset, in library: LibrarySnapshot) throws -> Bool {
        guard asset.storageMode == "managed" else { return false }
        guard let original = library.originalURL(for: asset), let state = try originalFileState(original) else { return true }
        if asset.hasUnconfirmedOriginal { return true }
        if asset.size != state.size || (asset.fileIdentity.map { $0 != state.identity } ?? false) { return true }
        if let modified = asset.fileModified {
            return state.modification != modified || asset.fileChanged.map { $0 != state.change } == true
        }
        guard let hash = asset.contentHash else { return false }
        let saved = try reader(library.indexURL).read { db -> String? in
            guard try db.columns(in: "assets").contains(where: { $0.name == "file_modified" }) else { return nil }
            return try String.fetchOne(db, sql: """
                SELECT file_modified FROM assets WHERE id = ? AND file_path = ? AND sha256 = ?
                """, arguments: [asset.id, original.path, hash])
        }
        if let saved { return state.modification != saved }
        guard try sha256(original) == hash, try state.matches(original) else { return true }

        // Older managed rows only acquire a baseline after their bytes have been checked.
        try? withWritableIndex(library.indexURL) { _, queue in
            guard try state.matches(original) else { return }
            try queue.write { db in
                try db.execute(sql: """
                    UPDATE assets SET file_modified = ? WHERE id = ? AND file_path = ? AND sha256 = ?
                    AND file_modified IS NULL AND storage_mode = 'managed'
                    """, arguments: [state.modification, asset.id, original.path, hash])
            }
        }
        return false
    }

    static func updateOriginal(_ id: String, input: URL?, in location: URL,
                               sourceKind: AssetVersion.Source? = nil, restoredFrom: Int? = nil,
                               note: String? = nil,
                               expectedFingerprint: String? = nil, acceptingNewBaseline: Bool = false,
                               verifyInLock: ((Database, LibraryAsset, FileState, String, String) throws -> Void)? = nil,
                               onCommit: ((Database, Int?) throws -> Void)? = nil,
                               checkpoint: (OriginalUpdateCheckpoint) throws -> Void = { _ in },
                               trash: (URL) throws -> Void) async throws -> OriginalUpdateResult {
        try Task.checkCancellation()
        let versionSource = sourceKind ?? (input == nil ? .reread : .file)
        if input != nil, restoredFrom == nil {
            let library = try open(location)
            if let asset = library.assets.first(where: { $0.id == id && $0.storageMode == "managed" }),
               asset.currentVersion == nil, let storage = VersionStorage(asset: asset, assets: library.assetsURL),
               try statIfPresent(storage.original) != nil {
                do {
                    try await ensureVersionBaseline(for: id, in: location)
                } catch AssetVersionError.baselineRequired where acceptingNewBaseline {
                    // The user selected usable content for the first version.
                }
            }
        }
        let (library, indexIdentity) = try withWritableIndex(location, mirror: false) { index, queue in
            guard let state = try originalFileState(index) else { throw LibraryError.invalidIndex }
            let library = try queue.read { try snapshot(db: $0, index: index) }
            return (library, state.identity)
        }
        guard safeChild(id), let asset = library.assets.first(where: { $0.id == id && $0.storageMode == "managed" }),
              let storage = VersionStorage(asset: asset, assets: library.assetsURL),
              let mime = mimeType(for: storage.original) else { throw MutationError.invalidAssets }
        let original = storage.original
        try requireDirectory(original.deletingLastPathComponent(), create: false)
        let previous = try originalFileState(original)
        if previous == nil, input == nil { throw CocoaError(.fileNoSuchFile) }
        if let expectedFingerprint {
            guard let previous, previous.originalFingerprint == expectedFingerprint else { throw OriginalUpdateError.changed }
            guard asset.currentVersion != nil else { throw AssetVersionError.baselineRequired }
        }
        let source: URL
        if let input {
            guard try originalFileState(input) != nil, let resolved = canonicalFileURL(input) else {
                throw CocoaError(.fileNoSuchFile)
            }
            guard mimeType(for: resolved) == mime else { throw OriginalUpdateError.formatMismatch }
            source = resolved
        } else {
            source = original
        }
        guard let sourceState = try originalFileState(source) else { throw CocoaError(.fileNoSuchFile) }
        let prepared = try await prepareFile(source, mime: mime, state: sourceState)
        let oldHash = source == original ? prepared.hash : try previous.map { _ in try sha256(original) } ?? ""
        guard try originalMatches(previous, url: original, hash: oldHash) else { throw OriginalUpdateError.changed }
        try checkpoint(.prepared)
        try Task.checkCancellation()

        return try withWritableIndex(library.indexURL, mirror: false) { index, queue in
            try Task.checkCancellation()
            let current = try queue.read { db -> LibraryAsset? in
                guard let row = try Row.fetchOne(db, sql: "SELECT * FROM assets WHERE id = ?", arguments: [id]) else { return nil }
                return LibraryAsset(row: row)
            }
            guard try originalFileState(index)?.identity == indexIdentity,
                  let current, current.storageMode == "managed", current.path == asset.path,
                  current.contentHash == asset.contentHash, current.mimeType == asset.mimeType,
                  current.currentVersion == asset.currentVersion,
                  try originalMatches(previous, url: original, hash: oldHash),
                  let verified = try prepared.state.revalidateSource(source, hash: prepared.hash, verifyHash: true)
            else { throw OriginalUpdateError.changed }

            if let verifyInLock {
                try queue.read { db in try verifyInLock(db, current, verified, oldHash, prepared.hash) }
            }

            if let restoredFrom {
                let history = try queue.read { try VersionStorage.history(for: id, db: $0) }
                guard history?.versions.contains(where: { $0.number == restoredFrom && $0.sha256 == prepared.hash }) == true
                else { throw AssetVersionError.unavailable(restoredFrom) }
            }
            let sameConfirmedContent = current.currentVersion != nil && current.contentHash == prepared.hash
            if sameConfirmedContent, let previous, oldHash == prepared.hash,
               current.fileModified == previous.modification, current.fileIdentity == previous.identity,
               current.size == previous.size, current.fileChanged == previous.change, !current.hasUnconfirmedOriginal, restoredFrom == nil { return .unchanged }

            if restoredFrom == nil, current.contentHash != prepared.hash {
                let duplicates = try queue.read { db in
                    try Row.fetchAll(db, sql: """
                        SELECT * FROM assets WHERE sha256 = ? AND storage_mode = 'managed' AND id != ?
                        ORDER BY imported_at, id
                        """, arguments: [prepared.hash, id]).map(LibraryAsset.init)
                }
                for candidate in duplicates {
                    do {
                        _ = try confirmedSyncSource(candidate, in: library)
                        return .duplicate(candidate.id)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch { continue }
                }
            }

            try validatePortableAsset(id, beside: original)
            let token = newIdentifier()
            let thumbnails = index.deletingLastPathComponent().appendingPathComponent("thumbnails", isDirectory: true)
            try requireDirectory(thumbnails, create: true)
            let thumbnail = thumbnails.appendingPathComponent(token).appendingPathExtension(AssetMedia.thumbnailExtension(for: mime))
            let appendVersion = !sameConfirmedContent || restoredFrom != nil
            let (nextVersion, overflow) = (current.currentVersion ?? 0).addingReportingOverflow(1)
            guard !appendVersion || !overflow else { throw AssetVersionError.invalidManifest }
            let version = appendVersion
                ? AssetVersion(number: nextVersion, original: original, prepared: prepared,
                               source: versionSource, restoredFrom: restoredFrom, note: note)
                : nil
            var update = OriginalUpdate(id: token, assetID: id, original: original, oldThumbnail: current.thumbnailPath,
                                        newThumbnail: thumbnail.lastPathComponent, oldIdentity: previous?.identity ?? "",
                                        oldHash: oldHash, newHash: prepared.hash,
                                        swapsFiles: source != original && oldHash != prepared.hash,
                                        createsFile: previous == nil)
            try update.validateLocation(in: queue, index: index)
            guard try statIfPresent(thumbnail) == nil, try update.canStage() else {
                throw CocoaError(.fileWriteFileExists)
            }
            try update.save(in: queue, phase: .preparing)
            if let version { try storage.save(version, from: source, state: verified) }
            if update.swapsFiles {
                try update.stage(source, verified: verified, in: queue)
            }
            let thumbnailPath = try AssetMedia.writeThumbnail(prepared.media, to: thumbnail)
            try Task.checkCancellation()
            guard try originalMatches(previous, url: original, hash: oldHash) else { throw OriginalUpdateError.changed }
            if update.swapsFiles { try update.publish() }
            try checkpoint(.filePublished)
            guard let published = try originalFileState(original),
                  published.identity == (update.stagedIdentity ?? previous?.identity ?? verified.identity),
                  try sha256(original) == prepared.hash, try published.matches(original)
            else { throw OriginalUpdateError.changed }

            do {
                let hasAlphaValue: Int? = prepared.media.hasAlpha.map { $0 ? 1 : 0 }
                try queue.write { db in
                    try db.execute(sql: """
                        UPDATE assets SET size = ?, width = ?, height = ?, thumbnail_path = ?, file_identity = ?,
                            sha256 = ?, file_status = 'ok', generation_json = ?, duration_ms = ?, file_modified = ?, file_changed = ?, has_alpha = ?
                        WHERE id = ?
                        """, arguments: [published.size, prepared.media.width, prepared.media.height, thumbnailPath,
                                          published.identity, prepared.hash, prepared.generation, prepared.media.durationMS,
                                          published.modification, published.change, hasAlphaValue, id])
                    try version?.confirm(for: id, db: db)
                    try onCommit?(db, version?.number)
                    try update.setPhase(.committed, db: db)
                }
            } catch {
                try update.rollBack(in: queue, index: index)
                throw error
            }
            try checkpoint(.indexCommitted)
            return .updated(try update.finish(in: queue, index: index, published: published, trash: trash))
        }
    }
}

struct OriginalUpdate: Codable {
    enum Phase: Int { case preparing, committed, trash }

    let id: String
    let assetID: String
    let original: URL
    let oldThumbnail: String
    let newThumbnail: String
    let oldIdentity: String
    let oldHash: String
    let newHash: String
    let swapsFiles: Bool
    var stagedIdentity: String?
    var createsFile: Bool?

    private var assets: URL { original.deletingLastPathComponent().deletingLastPathComponent() }
    private var directory: URL { assets.appendingPathComponent(".assetcrate-original-\(id)", isDirectory: true) }
    private var staged: URL { directory.appendingPathComponent(original.lastPathComponent) }
    private var backup: OriginalBackup { OriginalBackup(id: id, assetID: assetID, url: staged) }

    static func createSchema(in db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS assetcrate_original_updates (
                id TEXT PRIMARY KEY NOT NULL, journal BLOB NOT NULL, phase INTEGER NOT NULL
            )
            """)
    }

    static func needsRecovery(in db: Database) throws -> Bool {
        try db.tableExists("assetcrate_original_updates")
            && Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM assetcrate_original_updates WHERE phase < 2)") == true
    }

    static func backups(in db: Database) throws -> [OriginalBackup] {
        try fetch(in: db, phase: .trash).map(\.backup)
    }

    static func fetch(in db: Database, id: String? = nil, phase: Phase) throws -> [OriginalUpdate] {
        guard try db.tableExists("assetcrate_original_updates") else { return [] }
        let rows = try Row.fetchAll(db, sql: """
            SELECT id, journal FROM assetcrate_original_updates WHERE phase = ? AND (? IS NULL OR id = ?) ORDER BY id
            """, arguments: [phase.rawValue, id, id])
        return try rows.map { row in
            let update = try JSONDecoder().decode(OriginalUpdate.self, from: row["journal"])
            guard update.id == (row["id"] as String), UUID(uuidString: update.id) != nil,
                  safeChild(update.assetID), update.original.isFileURL, update.original.path.hasPrefix("/"),
                  safeChild(update.original.lastPathComponent),
                  update.original.deletingLastPathComponent().lastPathComponent == update.assetID,
                  safeChild(update.newThumbnail), update.newThumbnail.hasPrefix(update.id + ".")
            else { throw LibraryError.invalidVault }
            return update
        }
    }

    static func recover(in queue: DatabaseQueue, index: URL) throws {
        for update in try queue.read({ try fetch(in: $0, phase: .preparing) }) {
            try update.rollBack(in: queue, index: index)
        }
        for update in try queue.read({ try fetch(in: $0, phase: .committed) }) {
            _ = try update.finish(in: queue, index: index, trash: trashOriginal)
        }
    }

    func save(in queue: DatabaseQueue, phase: Phase) throws {
        let encoded = try JSONEncoder().encode(self)
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO assetcrate_original_updates (id, journal, phase) VALUES (?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET journal = excluded.journal, phase = excluded.phase
                """, arguments: [id, encoded, phase.rawValue])
        }
    }

    func setPhase(_ phase: Phase, db: Database) throws {
        try db.execute(sql: "UPDATE assetcrate_original_updates SET phase = ? WHERE id = ?", arguments: [phase.rawValue, id])
    }

    func canStage() throws -> Bool {
        try !swapsFiles || statIfPresent(directory) == nil
    }

    mutating func stage(_ source: URL, verified: FileState, in queue: DatabaseQueue) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        try copyWorkingFile(source, to: staged)
        guard let copied = try originalFileState(staged), copied.size == verified.size,
              try sha256(staged) == newHash, try copied.matches(staged),
              try verified.revalidateSource(source, hash: newHash) != nil else { throw OriginalUpdateError.changed }
        stagedIdentity = copied.identity
        try save(in: queue, phase: .preparing)
    }

    func publish() throws {
        guard createsFile == true else { return try swap() }
        guard renamex_np(staged.path, original.path, UInt32(RENAME_EXCL)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private func swap() throws {
        guard renamex_np(original.path, staged.path, UInt32(RENAME_SWAP)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    func validateLocation(in queue: DatabaseQueue, index: URL) throws {
        let current = try queue.read { db -> URL in
            let (_, currentAssets) = try LibraryStore.vaultLocation(db: db, profile: index.deletingLastPathComponent())
            return currentAssets
        }
        guard current.path == assets.path, canonicalFileURL(original.deletingLastPathComponent())?.path
                == original.deletingLastPathComponent().path else { throw OriginalUpdateError.recoveryRequired(original) }
    }

    func rollBack(in queue: DatabaseQueue, index: URL) throws {
        try validateLocation(in: queue, index: index)
        if createsFile == true, let stagedIdentity, let state = try originalFileState(original),
           state.identity == stagedIdentity {
            guard try sha256(original) == newHash, try state.matches(original) else {
                throw OriginalUpdateError.recoveryRequired(original)
            }
            try removeStagedFile(original)
        }
        if swapsFiles, try statIfPresent(directory) != nil {
            try requireDirectory(directory, create: false)
            if let stagedState = try originalFileState(staged), let stagedIdentity {
                if stagedState.identity == oldIdentity {
                    guard let live = try originalFileState(original), live.identity == stagedIdentity,
                          try sha256(original) == newHash, try live.matches(original),
                          try sha256(staged) == oldHash, try stagedState.matches(staged)
                    else { throw OriginalUpdateError.recoveryRequired(staged) }
                    try swap()
                } else if stagedState.identity != stagedIdentity {
                    throw OriginalUpdateError.recoveryRequired(staged)
                }
            }
            try removeStagedFile(staged)
            try removeDirectory()
        }
        if let stagedIdentity, try originalFileState(original)?.identity == stagedIdentity {
            throw OriginalUpdateError.recoveryRequired(staged)
        }
        let thumbnails = index.deletingLastPathComponent().appendingPathComponent("thumbnails", isDirectory: true)
        if try statIfPresent(thumbnails) != nil {
            try requireDirectory(thumbnails, create: false)
            try removeStagedFile(thumbnails.appendingPathComponent(newThumbnail))
        }
        let history = try queue.read { try VersionStorage.history(for: assetID, db: $0) }
        try VersionStorage(original: original).prune(keeping: Set((history?.versions ?? []).map(\.objectPath)))
        try delete(in: queue)
    }

    func finish(in queue: DatabaseQueue, index: URL, published: FileState? = nil,
                trash: (URL) throws -> Void) throws -> OriginalBackup? {
        try validateLocation(in: queue, index: index)
        let sharesCommittedContent: Bool
        if let published, try published.matches(original) {
            sharesCommittedContent = true
        } else if let state = try originalFileState(original) {
            sharesCommittedContent = try sha256(original) == newHash && state.matches(original)
        } else {
            sharesCommittedContent = false
        }
        try VersionStorage.recover(in: queue, index: index, assetID: assetID)
        guard try flushPortableAsset(assetID, in: assets, queue: queue) else {
            throw OriginalUpdateError.recoveryRequired(original)
        }
        if let thumbnail = absoluteFileURL(oldThumbnail) {
            try? removeUnusedThumbnail(at: thumbnail, in: index, queue: queue)
        }
        guard swapsFiles else {
            try delete(in: queue)
            return nil
        }
        if createsFile == true {
            try removeDirectory()
            try delete(in: queue)
            return nil
        }
        try queue.write { try setPhase(.trash, db: $0) }
        // An external editor may save again before recovery runs. Retain the old copy in that case.
        guard sharesCommittedContent else { return backup }
        do {
            try self.trash(in: queue, using: trash)
            return nil
        } catch {
            return backup
        }
    }

    func trash(in queue: DatabaseQueue, using trashFile: (URL) throws -> Void) throws {
        if try statIfPresent(directory) != nil {
            try requireDirectory(directory, create: false)
            if let state = try originalFileState(staged) {
                guard state.identity == oldIdentity, try sha256(staged) == oldHash, try state.matches(staged) else {
                    throw OriginalUpdateError.recoveryRequired(staged)
                }
                try trashFile(staged)
            }
            try removeDirectory()
        }
        try delete(in: queue)
    }

    private func removeDirectory() throws {
        guard rmdir(directory.path) == 0 || errno == ENOENT else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private func delete(in queue: DatabaseQueue) throws {
        try queue.write { db in
            try db.execute(sql: "DELETE FROM assetcrate_original_updates WHERE id = ?", arguments: [id])
        }
    }
}

func originalFileState(_ url: URL) throws -> FileState? {
    guard url.isFileURL, let info = try statIfPresent(url) else { return nil }
    guard isType(info, S_IFREG) else { throw OriginalUpdateError.changed }
    return FileState(info)
}

private func originalMatches(_ state: FileState?, url: URL, hash: String) throws -> Bool {
    if let state {
        guard canonicalFileURL(url)?.path == url.path else { return false }
        return try state.revalidateSource(url, hash: hash) != nil
    }
    return try statIfPresent(url) == nil
}

func trashOriginal(_ url: URL) throws {
    try FileManager.default.trashItem(at: url, resultingItemURL: nil)
}
