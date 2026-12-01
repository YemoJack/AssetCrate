import Darwin
import Foundation
import GRDB

public struct ProjectSyncPreference: Sendable {
    public let destination: String
    public let manifest: ResourceManifestFormat?
}

public struct ProjectSyncPreview: Encodable, Sendable {
    public enum Status: String, CaseIterable, Codable, Sendable {
        case added, updated, unchanged, conflict, removed
    }

    public struct Entry: Encodable, Equatable, Identifiable, Sendable {
        public let assetId: String
        public let name: String
        public let path: String
        public let status: Status
        public let sourceSha256: String?
        public let targetSha256: String?
        public let deliveredSha256: String?
        public let sourceVersion: Int?
        public let targetVersion: Int?
        public let deliveredVersion: Int?
        public let detail: String?
        public let canOverwrite: Bool
        fileprivate let targetIdentity: String?
        fileprivate var canReleasePath = false

        public var id: String { assetId }

        private enum CodingKeys: String, CodingKey {
            case assetId, name, path, status, sourceSha256, targetSha256, deliveredSha256, sourceVersion, targetVersion, deliveredVersion, detail, canOverwrite
        }
    }

    public let request: ProjectSyncRequest
    public let entries: [Entry]
    public let hasDeliveryRecords: Bool
    fileprivate let rootIdentity: String
    fileprivate let index: URL

    private enum CodingKeys: String, CodingKey { case request, entries, hasDeliveryRecords }
}

public struct IncrementalProjectSyncResult: Encodable, Sendable {
    public fileprivate(set) var resources: [ProjectSyncResult.Resource] = []
    public fileprivate(set) var added = 0
    public fileprivate(set) var updated = 0
    public fileprivate(set) var unchanged = 0
    public fileprivate(set) var removed = 0
    public fileprivate(set) var skipped = 0
    public fileprivate(set) var problems: [String] = []
    public fileprivate(set) var manifestPath: String?
}

extension LibraryStore {
    public static func projectSyncPreference(projectId: String, categoryId: String?, in location: URL) throws -> ProjectSyncPreference? {
        let index = try existingIndex(location)
        return try reader(index).read { db in
            guard try db.tableExists("assetcrate_sync_preferences"),
                  let row = try Row.fetchOne(db, sql: """
                    SELECT destination, manifest FROM assetcrate_sync_preferences WHERE project_id = ? AND category_id = ?
                    """, arguments: [projectId, categoryId ?? ""])
            else { return nil }
            let format: String? = row["manifest"]
            return ProjectSyncPreference(destination: row["destination"], manifest: format.flatMap(ResourceManifestFormat.init))
        }
    }

    public static func previewProjectSync(_ request: ProjectSyncRequest, in location: URL) throws -> ProjectSyncPreview {
        let index = try existingIndex(location)
        let (context, history) = try reader(index).read { db in
            guard try !OriginalUpdate.needsRecovery(in: db), try !VersionStorage.needsRecovery(in: db) else { throw ProjectSyncError.libraryRecovery }
            let context = try ProjectSyncContext(request, library: snapshot(db: db, index: index))
            return (context, try SyncHistory.load(for: context.request, db: db))
        }
        let plan = try context.plan(using: history)
        return ProjectSyncPreview(request: context.request, entries: plan.map(\.entry), hasDeliveryRecords: !history.isEmpty,
                                  rootIdentity: context.rootIdentity, index: index)
    }

    public static func syncProjectIncrementally(_ request: ProjectSyncRequest, in location: URL) throws -> IncrementalProjectSyncResult {
        try executeIncrementalSync(request, preview: nil, overwriting: [], in: location)
    }

    public static func rememberProjectSyncPreference(_ preview: ProjectSyncPreview, in location: URL) throws {
        try withIncrementalSync(preview.request, in: location) { context, queue in
            try context.validate(preview)
            try queue.write { try SyncHistory.remember(context.request, db: $0) }
        }
    }

    public static func applyProjectSync(_ preview: ProjectSyncPreview, overwriting assetIDs: Set<String>,
                                        in location: URL) throws -> IncrementalProjectSyncResult {
        guard assetIDs.isSubset(of: Set(preview.entries.lazy.filter(\.canOverwrite).map(\.id))) else {
            throw ProjectSyncError.changed
        }
        return try executeIncrementalSync(preview.request, preview: preview, overwriting: assetIDs, in: location)
    }

    @discardableResult
    public static func resetProjectSync(_ request: ProjectSyncRequest, in location: URL) throws -> Int {
        try withIncrementalSync(request, in: location) { context, queue in
            try queue.write { db in
                try db.execute(sql: """
                    DELETE FROM assetcrate_sync_deliveries WHERE project_id = ? AND category_id = ? AND destination = ?
                    """, arguments: SyncHistory.key(context.request))
                return db.changesCount
            }
        }
    }

    @discardableResult
    public static func clearRemovedProjectSyncRecords(_ preview: ProjectSyncPreview, in location: URL) throws -> Int {
        try withIncrementalSync(preview.request, in: location) { context, queue in
            try context.validate(preview)
            let active = Set(context.candidates.map(\.id))
            let reviewed = preview.entries.filter { $0.status == .removed && !active.contains($0.id) }
            return try queue.write { db in
                try SyncHistory.remove(reviewed, for: context.request, db: db)
            }
        }
    }

    private static func withIncrementalSync<T>(_ request: ProjectSyncRequest, in location: URL,
                                                operation: (ProjectSyncContext, DatabaseQueue) throws -> T) throws -> T {
        guard let requested = absoluteFileURL(request.destination), let root = canonicalFileURL(requested) else {
            throw ProjectSyncError.destinationUnavailable
        }
        return try withProjectSyncDestination(root) { identity in
            try withWritableIndex(location, mirror: false) { index, queue in
                let context = try queue.read { db in
                    try ProjectSyncContext(request, library: snapshot(db: db, index: index))
                }
                guard context.root.path == root.path, context.rootIdentity == identity else { throw ProjectSyncError.changed }
                try queue.write { try SyncHistory.createSchema(in: $0) }
                return try operation(context, queue)
            }
        }
    }

    private static func executeIncrementalSync(_ request: ProjectSyncRequest, preview: ProjectSyncPreview?,
                                                overwriting assetIDs: Set<String>, in location: URL) throws -> IncrementalProjectSyncResult {
        try withIncrementalSync(request, in: location) { context, queue in
            if let preview { try context.validate(preview) }
            let history = try queue.read { try SyncHistory.load(for: context.request, db: $0) }
            let plan = try context.plan(using: history)
            let expected = preview.map { Dictionary(uniqueKeysWithValues: $0.entries.map { ($0.id, $0) }) }
            let released = plan.map(\.entry).filter(\.canReleasePath)
            try queue.write { db in
                // Release the old reservation before publishing any file that reuses its path.
                for entry in released {
                    try Task.checkCancellation()
                    if let expected, expected[entry.id] != entry { throw ProjectSyncError.changed }
                    guard try context.deliveryIsMissing(at: entry.path) else { throw ProjectSyncError.changed }
                }
                try SyncHistory.remove(released, for: context.request, db: db)
                try SyncHistory.remember(context.request, db: db)
            }
            var result = IncrementalProjectSyncResult()
            var verified: [DeliveredSyncFile] = []
            for candidate in plan {
                try Task.checkCancellation()
                let entry = candidate.entry
                do {
                    if let expected, expected[entry.id] != entry { throw ProjectSyncError.changed }
                    if entry.status == .removed {
                        result.removed += 1
                        continue
                    }
                    if entry.status == .conflict && !assetIDs.contains(entry.id) {
                        result.skipped += 1
                        if let detail = entry.detail { result.problems.append("\(entry.name) · \(entry.path) · \(detail)") }
                        continue
                    }

                    let delivery = try context.deliver(candidate)
                    try queue.write { try SyncHistory.record(delivery.resource, for: context.request, db: $0) }
                    verified.append(delivery)
                    result.resources.append(delivery.resource)
                    switch entry.status {
                    case .added: result.added += 1
                    case .unchanged: result.unchanged += 1
                    case .updated, .conflict: result.updated += 1
                    case .removed: break
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    result.skipped += 1
                    result.problems.append("\(entry.name) · \(entry.path) · \(error.localizedDescription)")
                }
            }

            if let preview {
                let plannedIDs = Set(plan.map { $0.entry.id })
                for entry in preview.entries where !plannedIDs.contains(entry.id) {
                    result.skipped += 1
                    result.problems.append("\(entry.name) · \(entry.path) · \(ProjectSyncError.changed.localizedDescription)")
                }
            }
            guard context.request.manifest != nil else { return result }
            do {
                var manifestResources: [ProjectSyncResult.Resource] = []
                for delivery in verified {
                    try Task.checkCancellation()
                    do {
                        guard try delivery.source.state.revalidateSource(delivery.source.url, hash: delivery.source.hash) != nil,
                              try context.targetURL(for: delivery.resource.path, createParent: false).path == delivery.url.path,
                              try delivery.state.revalidateSource(delivery.url, hash: delivery.resource.sha256) != nil
                        else { throw ProjectSyncError.changed }
                        manifestResources.append(delivery.resource)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        result.problems.append("资源清单 · \(delivery.resource.path) · \(error.localizedDescription)")
                    }
                }
                result.manifestPath = try context.writeManifest(for: manifestResources)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                result.problems.append("资源清单 · \(error.localizedDescription)")
            }
            return result
        }
    }
}

private enum SyncHistory {
    static func key(_ request: ProjectSyncRequest) -> StatementArguments {
        [request.projectId, request.categoryId ?? "", request.destination]
    }

    static func createSchema(in db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS assetcrate_sync_deliveries (
                project_id TEXT NOT NULL, category_id TEXT NOT NULL, destination TEXT NOT NULL,
                asset_id TEXT NOT NULL, name TEXT NOT NULL, path TEXT NOT NULL, sha256 TEXT NOT NULL, version INTEGER,
                PRIMARY KEY (project_id, category_id, destination, asset_id)
            );
            CREATE TABLE IF NOT EXISTS assetcrate_sync_preferences (
                project_id TEXT NOT NULL, category_id TEXT NOT NULL, destination TEXT NOT NULL, manifest TEXT,
                PRIMARY KEY (project_id, category_id)
            );
            """)
        if try !db.columns(in: "assetcrate_sync_deliveries").contains(where: { $0.name == "version" }) {
            try db.execute(sql: "ALTER TABLE assetcrate_sync_deliveries ADD COLUMN version INTEGER")
        }
    }

    static func load(for request: ProjectSyncRequest, db: Database) throws -> [String: Delivery] {
        guard try db.tableExists("assetcrate_sync_deliveries") else { return [:] }
        let version = try db.columns(in: "assetcrate_sync_deliveries").contains { $0.name == "version" }
        let rows = try Row.fetchAll(db, sql: """
            SELECT asset_id, name, path, sha256, \(version ? "version" : "NULL AS version") FROM assetcrate_sync_deliveries
            WHERE project_id = ? AND category_id = ? AND destination = ?
            """, arguments: key(request))
        return Dictionary(uniqueKeysWithValues: rows.map { row in
            (row["asset_id"], Delivery(name: row["name"], path: row["path"], hash: row["sha256"], version: row["version"]))
        })
    }

    static func remember(_ request: ProjectSyncRequest, db: Database) throws {
        try db.execute(sql: """
            INSERT INTO assetcrate_sync_preferences (project_id, category_id, destination, manifest) VALUES (?, ?, ?, ?)
            ON CONFLICT (project_id, category_id) DO UPDATE SET destination = excluded.destination, manifest = excluded.manifest
            """, arguments: key(request) + [request.manifest?.rawValue])
    }

    static func record(_ resource: ProjectSyncResult.Resource, for request: ProjectSyncRequest, db: Database) throws {
        try db.execute(sql: """
            INSERT INTO assetcrate_sync_deliveries (project_id, category_id, destination, asset_id, name, path, sha256, version)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT (project_id, category_id, destination, asset_id)
                DO UPDATE SET name = excluded.name, path = excluded.path, sha256 = excluded.sha256, version = excluded.version
            """, arguments: key(request) + [resource.assetId, resource.name, resource.path, resource.sha256, resource.version])
    }

    @discardableResult
    static func remove(_ entries: [ProjectSyncPreview.Entry], for request: ProjectSyncRequest, db: Database) throws -> Int {
        var count = 0
        for entry in entries {
            try db.execute(sql: """
                DELETE FROM assetcrate_sync_deliveries
                WHERE project_id = ? AND category_id = ? AND destination = ? AND asset_id = ? AND path = ? AND sha256 = ?
                """, arguments: key(request) + [entry.id, entry.path, entry.deliveredSha256])
            count += db.changesCount
        }
        return count
    }

    struct Delivery {
        let name: String
        let path: String
        let hash: String
        let version: Int?
    }
}

struct SyncFileContents {
    let url: URL
    let state: FileState
    let hash: String

    static func read(_ url: URL) throws -> SyncFileContents? {
        guard let info = try statIfPresent(url) else { return nil }
        guard isType(info, S_IFREG), canonicalFileURL(url)?.path == url.path else { throw MutationError.unsafeDirectory }
        let state = FileState(info)
        let hash = try sha256(url)
        guard try state.matches(url) else { throw ProjectSyncError.changed }
        return SyncFileContents(url: url, state: state, hash: hash)
    }
}

private struct SyncCandidate {
    let entry: ProjectSyncPreview.Entry
    var source: SyncFileContents?
    var target: SyncFileContents?
    var mimeType: String?
}

private struct DeliveredSyncFile {
    let resource: ProjectSyncResult.Resource
    let url: URL
    let state: FileState
    let source: SyncFileContents
}

private extension ProjectSyncContext {
    func validate(_ preview: ProjectSyncPreview) throws {
        guard preview.rootIdentity == rootIdentity, preview.index == library.indexURL else {
            throw ProjectSyncError.changed
        }
    }

    func deliveryIsMissing(at path: String) throws -> Bool {
        let url = try targetURL(for: path, createParent: false)
        return try statIfPresent(url) == nil
    }

    func plan(using history: [String: SyncHistory.Delivery]) throws -> [SyncCandidate] {
        try checkRoot()
        let active = Set(candidates.map(\.id))
        var removed: [SyncCandidate] = []
        var usedPaths: Set<String> = []
        for (id, record) in history.sorted(by: { $0.key < $1.key }) {
            try Task.checkCancellation()
            let inScope = active.contains(id)
            let missing = !inScope && (try? deliveryIsMissing(at: record.path)) == true
            if !missing { usedPaths.insert(pathKey(record.path)) }
            if !inScope {
                removed.append(.init(entry: .init(assetId: id, name: record.name, path: record.path, status: .removed,
                                                  sourceSha256: nil, targetSha256: nil, deliveredSha256: record.hash,
                                                  sourceVersion: nil, targetVersion: nil, deliveredVersion: record.version,
                                                  detail: missing ? "工程文件已不存在，同步时将清理交付记录。" : nil,
                                                  canOverwrite: false, targetIdentity: nil, canReleasePath: missing)))
            }
        }
        var output: [SyncCandidate] = []

        for asset in candidates {
            try Task.checkCancellation()
            let prior = history[asset.id]
            var path = prior?.path ?? ""
            var source: SyncFileContents?
            do {
                if prior == nil {
                    let folder = try folder(for: asset).joined(separator: "/")
                    path = try nextPath(folder: folder, name: filename(asset.name), usedPaths: &usedPaths)
                }
                let targetURL = try targetURL(for: path, createParent: false)
                let contents = try confirmedSyncSource(asset, in: library)
                source = contents
                let target = try SyncFileContents.read(targetURL)
                let targetVersion = target.flatMap { file -> Int? in
                    if file.hash == prior?.hash, let delivered = prior?.version { return delivered }
                    return file.hash == contents.hash ? asset.currentVersion : nil
                }
                let status: ProjectSyncPreview.Status
                if let target {
                    if target.hash == contents.hash { status = .unchanged }
                    else if target.hash == prior?.hash { status = .updated }
                    else { status = .conflict }
                } else {
                    status = prior == nil ? .added : .updated
                }
                let detail = status == .conflict ? (prior == nil ? "目标已有同名文件，且内容不同。" : "工程文件与上次交付内容不同。") : nil
                output.append(.init(entry: .init(assetId: asset.id, name: asset.name, path: path, status: status,
                                                 sourceSha256: contents.hash, targetSha256: target?.hash,
                                                 deliveredSha256: prior?.hash,
                                                 sourceVersion: asset.currentVersion, targetVersion: targetVersion,
                                                 deliveredVersion: prior?.version, detail: detail, canOverwrite: status == .conflict,
                                                 targetIdentity: target?.state.identity),
                                    source: contents, target: target, mimeType: asset.mimeType))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                output.append(.init(entry: .init(assetId: asset.id, name: asset.name, path: path, status: .conflict,
                                                 sourceSha256: source?.hash, targetSha256: nil, deliveredSha256: prior?.hash,
                                                 sourceVersion: asset.currentVersion, targetVersion: nil, deliveredVersion: prior?.version,
                                                 detail: error.localizedDescription, canOverwrite: false, targetIdentity: nil)))
            }
        }
        return output + removed
    }

    func targetURL(for path: String, createParent: Bool) throws -> URL {
        try checkRoot()
        let components = path.components(separatedBy: "/")
        guard components.count >= 2, let name = components.last else { throw MutationError.unsafeDirectory }
        try checkPath(components)
        let folders = Array(components.dropLast())
        if createParent { return try makeDeliveryDirectory(folders, in: root).appendingPathComponent(name) }
        var parent = root
        for component in folders {
            parent.appendPathComponent(component, isDirectory: true)
            if try statIfPresent(parent) != nil { try requireDirectory(parent, create: false) }
        }
        return parent.appendingPathComponent(name)
    }

    func deliver(_ candidate: SyncCandidate) throws -> DeliveredSyncFile {
        let entry = candidate.entry
        guard let source = candidate.source, let mimeType = candidate.mimeType else { throw ProjectSyncError.changed }
        let target = try targetURL(for: entry.path, createParent: entry.status != .unchanged)
        guard try source.state.matches(source.url), try matchesTarget(candidate.target, at: target) else {
            throw ProjectSyncError.changed
        }
        let state: FileState
        if entry.status == .unchanged, let existing = candidate.target {
            state = existing.state
        } else {
            state = try stageAndPublish(source, to: target, expected: candidate.target, path: entry.path)
        }
        let resource = ProjectSyncResult.Resource(assetId: entry.id, name: entry.name, path: entry.path,
                                                  mimeType: mimeType, sha256: source.hash, version: entry.sourceVersion)
        return DeliveredSyncFile(resource: resource, url: target, state: state, source: source)
    }

    func stageAndPublish(_ source: SyncFileContents, to target: URL, expected: SyncFileContents?, path: String) throws -> FileState {
        let manager = FileManager.default
        let parent = target.deletingLastPathComponent()
        let temporary = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: parent, create: true)
        var keepScratch = false
        defer { if !keepScratch { try? manager.removeItem(at: temporary) } }
        guard let scratch = canonicalFileURL(temporary) else { throw MutationError.unsafeDirectory }
        let staged = scratch.appendingPathComponent(target.lastPathComponent)
        try copyWorkingFile(source.url, to: staged)
        guard let stagedContents = try SyncFileContents.read(staged), stagedContents.hash == source.hash,
              try source.state.matches(source.url), try targetURL(for: path, createParent: false).path == target.path,
              try matchesTarget(expected, at: target)
        else { throw ProjectSyncError.changed }

        if let expected {
            guard renamex_np(staged.path, target.path, UInt32(RENAME_SWAP)) == 0 else {
                let code = errno
                if code == ENOENT { throw ProjectSyncError.changed }
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
            // Swap keeps the displaced file available until its identity and content are verified.
            do {
                guard try expected.state.revalidateSource(staged, hash: expected.hash, verifyHash: true) != nil else {
                    throw ProjectSyncError.changed
                }
            } catch {
                if (try? stagedContents.state.revalidateSource(target, hash: source.hash, verifyHash: true)) != nil,
                   renamex_np(staged.path, target.path, UInt32(RENAME_SWAP)) == 0 {
                    throw ProjectSyncError.changed
                }
                keepScratch = true
                throw ProjectSyncError.retained(staged)
            }
        } else if renamex_np(staged.path, target.path, UInt32(RENAME_EXCL)) != 0 {
            let code = errno
            if code == EEXIST { throw ProjectSyncError.changed }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        guard let published = try stagedContents.state.revalidateSource(target, hash: source.hash) else {
            throw ProjectSyncError.changed
        }
        return published
    }
}

private func matchesTarget(_ expected: SyncFileContents?, at url: URL) throws -> Bool {
    if let expected { return try expected.state.matches(url) }
    return try statIfPresent(url) == nil
}

private func nextPath(folder: String, name: String, usedPaths: inout Set<String>) throws -> String {
    for number in 0..<10_000 {
        let path = folder + "/" + numberedSyncFilename(name, number: number)
        if usedPaths.insert(pathKey(path)).inserted { return path }
    }
    throw CocoaError(.fileWriteFileExists)
}

private func pathKey(_ path: String) -> String { path.precomposedStringWithCanonicalMapping.lowercased() }

func confirmedSyncSource(_ asset: LibraryAsset, in library: LibrarySnapshot) throws -> SyncFileContents {
    if let version = asset.currentVersion {
        guard let storage = VersionStorage(asset: asset, assets: library.assetsURL), let hash = asset.contentHash else {
            throw AssetVersionError.unavailable(version)
        }
        let confirmed = try storage.verifiedObject(hash: hash, size: asset.size, version: version)
        return SyncFileContents(url: confirmed.url, state: confirmed.state, hash: hash)
    }
    guard let url = library.originalURL(for: asset), let contents = try SyncFileContents.read(url) else {
        throw CocoaError(.fileNoSuchFile)
    }
    if asset.storageMode == "managed", contents.hash != asset.contentHash { throw ProjectSyncError.originalChanged }
    return contents
}
