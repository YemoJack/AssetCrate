import Darwin
import Foundation
import GRDB

public struct DeliveryResult: Sendable {
    public fileprivate(set) var completed = 0
    public fileprivate(set) var problems: [String] = []
}

extension LibraryStore {
    public static func exportAssets(_ ids: Set<String>?, scope: LibraryScope = .all,
                                    in location: URL, to destination: URL) throws -> DeliveryResult {
        let library = try open(location)
        guard let root = canonicalFileURL(destination),
              (try? root.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            throw MutationError.unsafeDirectory
        }
        let project = scope.projectID.flatMap { id in library.projects.first { $0.id == id } }
        if scope.projectID != nil && project == nil { throw ImportError.invalidTarget }
        let categories = Dictionary(library.categories.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let placements = Dictionary(
            library.memberships.filter { $0.projectID == project?.id }.map { ($0.assetID, $0) },
            uniquingKeysWith: { first, _ in first })
        let assets = library.matching(scope, query: "").filter {
            ids?.contains($0.id) ?? true
        }
        guard !assets.isEmpty else { throw MutationError.noExport }
        var result = DeliveryResult()
        for asset in assets {
            do {
                guard let source = library.originalURL(for: asset) else { throw CocoaError(.fileNoSuchFile) }
                var directory = root
                if let project {
                    let path = try deliveryPath(project, categoryID: placements[asset.id]?.categoryID, categories: categories)
                    directory = try makeDeliveryDirectory(path, in: root)
                }
                try copyWithoutReplacing(source, name: filename(asset.name), into: directory)
                result.completed += 1
            } catch {
                result.problems.append("\(asset.name) · \(error.localizedDescription)")
            }
        }
        return result
    }

    public static func deleteAssets(_ ids: Set<String>, in location: URL) throws -> DeliveryResult {
        try deleteAssets(ids, in: location) { url in
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        }
    }

    static func deleteAssets(_ ids: Set<String>, in location: URL, trash: (URL) throws -> Void) throws -> DeliveryResult {
        try withWritableIndex(location) { index, queue in
            try queue.read { try checkAssets(ids, db: $0) }
            let library = try queue.read { try snapshot(db: $0, index: index) }
            let selected = library.assets.filter { ids.contains($0.id) }
            guard !selected.isEmpty else { throw MutationError.invalidAssets }
            return deleteAssets(selected, library: library, queue: queue, trash: trash)
        }
    }

    public static func deleteArchivedProject(_ project: String, in location: URL, onlyIfEmpty: Bool = false) throws -> DeliveryResult {
        try deleteArchivedProject(project, in: location, onlyIfEmpty: onlyIfEmpty) { url in
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        }
    }

    static func deleteArchivedProject(_ project: String, in location: URL, onlyIfEmpty: Bool = false,
                                      trash: (URL) throws -> Void) throws -> DeliveryResult {
        try withWritableIndex(location) { index, queue in
            let library = try queue.read { try snapshot(db: $0, index: index) }
            guard library.projects.contains(where: { $0.id == project && $0.archived }) else {
                throw MutationError.invalidArchivedProject
            }
            if onlyIfEmpty { try queue.read { try checkEmptyForDeletion(project: project, db: $0) } }
            let exclusive = library.matching(.project(project), query: "").filter { library.projectCountByAsset[$0.id] == 1 }
            let result = deleteAssets(exclusive, library: library, queue: queue, trashLegacyOriginals: true, trash: trash)
            // Keep the project and any failed memberships available for retry.
            if result.completed == exclusive.count {
                try queue.write { db in
                    try db.execute(sql: "DELETE FROM projects WHERE id = ?", arguments: [project])
                }
            }
            return result
        }
    }

    private static func deleteAssets(_ selected: [LibraryAsset], library: LibrarySnapshot, queue: DatabaseQueue,
                                     trashLegacyOriginals: Bool = false, trash: (URL) throws -> Void) -> DeliveryResult {
        guard !selected.isEmpty else { return DeliveryResult() }
        let originals = Dictionary(uniqueKeysWithValues: selected.compactMap { asset -> (String, URL)? in
            guard trashLegacyOriginals || asset.storageMode == "managed", let url = library.originalURL(for: asset)
            else { return nil }
            return (asset.id, url)
        })
        var retainedPaths: Set<URL> = []
        if trashLegacyOriginals {
            let ids = Set(selected.map(\.id))
            for asset in library.assets where !ids.contains(asset.id) {
                if let path = absoluteFileURL(asset.path).flatMap(canonicalFileURL) { retainedPaths.insert(path) }
            }
        }
        var trashedPaths: Set<URL> = []
        var result = DeliveryResult()
        for asset in selected {
            do {
                let managed = asset.storageMode == "managed"
                let removeOriginal = managed || trashLegacyOriginals
                let candidate = originals[asset.id]
                if removeOriginal, candidate == nil { throw CocoaError(.fileNoSuchFile) }
                let original = candidate.flatMap { retainedPaths.contains($0) || trashedPaths.contains($0) ? nil : $0 }
                var verifiedState: FileState?
                if let original {
                    guard let stat = try statIfPresent(original) else { throw CocoaError(.fileNoSuchFile) }
                    let state = FileState(stat)
                    let expectedHash = try sha256(original)
                    let staging = original.deletingLastPathComponent()
                        .appendingPathComponent(".assetcrate-trash-\(newIdentifier())", isDirectory: true)
                    try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
                    defer { _ = rmdir(staging.path) }
                    let staged = staging.appendingPathComponent(original.lastPathComponent)
                    defer { try? removeStagedFile(staged) }
                    try FileManager.default.copyItem(at: original, to: staged)
                    guard try sha256(staged) == expectedHash, try state.matches(original) else {
                        throw ImportError.sourceChanged
                    }
                    // Preserve the indexed original until the verified trash copy has been accepted.
                    try trash(staged)
                    verifiedState = state
                }
                try queue.write { db in
                    try db.execute(sql: "DELETE FROM assets WHERE id = ?", arguments: [asset.id])
                }
                result.completed += 1
                if let original, let verifiedState {
                    do {
                        guard try verifiedState.matches(original) else { throw ImportError.sourceChanged }
                        try removeStagedFile(original)
                        trashedPaths.insert(original)
                        if managed {
                            try VersionStorage(original: original).removeFiles()
                            try removePortableMetadata(beside: original, assetId: asset.id)
                            _ = rmdir(original.deletingLastPathComponent().path)
                        }
                    } catch {
                        result.problems.append("\(asset.name) 已从索引移除，原文件需要手动清理。\(error.localizedDescription)")
                    }
                }
                try removeUnusedThumbnail(for: asset, in: library, queue: queue)
            } catch {
                result.problems.append("\(asset.name) · \(error.localizedDescription)")
            }
        }
        return result
    }
}

func removeUnusedThumbnail(for asset: LibraryAsset, in library: LibrarySnapshot, queue: DatabaseQueue) throws {
    guard let thumbnail = library.thumbnailURL(for: asset), thumbnail.path == asset.thumbnailPath else { return }
    try removeUnusedThumbnail(at: thumbnail, in: library.indexURL, queue: queue)
}

func removeUnusedThumbnail(at thumbnail: URL, in index: URL, queue: DatabaseQueue) throws {
    let root = index.deletingLastPathComponent().appendingPathComponent("thumbnails", isDirectory: true)
    guard thumbnail.path.hasPrefix(root.path + "/"), canonicalFileURL(thumbnail)?.path == thumbnail.path else { return }
    let referenced = try queue.read { db in
        try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM assets WHERE thumbnail_path = ?)",
                          arguments: [thumbnail.path]) == true
    }
    if !referenced { try removeStagedFile(thumbnail) }
}

extension LibraryScope {
    public var projectID: String? {
        switch self {
        case .project(let id), .uncategorized(let id), .category(let id, _): return id
        default: return nil
        }
    }
}

func deliveryPath(_ project: LibraryProject, categoryID: String?, categories: [String: LibraryCategory]) throws -> [String] {
    var path: [String] = []
    var search = categoryID
    var seen = Set<String>()
    while let id = search {
        guard seen.insert(id).inserted, let category = categories[id], category.projectID == project.id
        else { throw MutationError.invalidCategory }
        path.append(filename(category.name))
        search = category.parentID
    }
    return [filename(project.name)] + path.reversed()
}

func makeDeliveryDirectory(_ path: [String], in root: URL) throws -> URL {
    var directory = root
    for component in path {
        directory.appendPathComponent(component, isDirectory: true)
        if try statIfPresent(directory) == nil {
            do { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false) }
            catch let error as CocoaError where error.code == .fileWriteFileExists {}
        }
        try requireDirectory(directory, create: false)
    }
    return directory
}

func filename(_ name: String) -> String {
    let safe = name.replacingOccurrences(of: #"[<>:"/\\|?*\x00-\x1f]"#, with: "_", options: .regularExpression)
        .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
    if safe.range(of: #"^(con|prn|aux|nul|com[1-9]|lpt[1-9])(?:\.|$)"#, options: [.regularExpression, .caseInsensitive]) != nil {
        return "_" + safe
    }
    return safe.isEmpty ? "素材" : safe
}

private func copyWithoutReplacing(_ source: URL, name: String, into directory: URL) throws {
    let extensionName = (name as NSString).pathExtension
    let stem = (name as NSString).deletingPathExtension
    for number in 0..<10_000 {
        let suffix = number == 0 ? "" : " (\(number))"
        let candidate = stem + suffix + (extensionName.isEmpty ? "" : "." + extensionName)
        let target = directory.appendingPathComponent(candidate)
        do {
            try FileManager.default.copyItem(at: source, to: target)
            return
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileWriteFileExistsError {
            continue
        }
    }
    throw CocoaError(.fileWriteFileExists)
}
