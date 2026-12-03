import Darwin
import Foundation
import GRDB
import os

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
        public let variant: String?
        public let deliveryMode: ProjectSyncDeliveryMode?
        public let outputWidth: Int?
        public let outputHeight: Int?
        fileprivate let targetIdentity: String?
        fileprivate var canReleasePath = false

        public var id: String { variant.map { "\(assetId)#\($0)" } ?? assetId }

        private enum CodingKeys: String, CodingKey {
            case assetId, name, path, status, sourceSha256, targetSha256, deliveredSha256,
                 sourceVersion, targetVersion, deliveredVersion, detail, canOverwrite,
                 variant, deliveryMode, outputWidth, outputHeight
        }

        fileprivate func matchesPreview(_ expected: Entry) -> Bool {
            guard assetId == expected.assetId,
                  name == expected.name,
                  path == expected.path,
                  sourceSha256 == expected.sourceSha256,
                  targetSha256 == expected.targetSha256,
                  deliveredSha256 == expected.deliveredSha256,
                  sourceVersion == expected.sourceVersion,
                  deliveredVersion == expected.deliveredVersion,
                  detail == expected.detail,
                  canOverwrite == expected.canOverwrite,
                  variant == expected.variant,
                  deliveryMode == expected.deliveryMode,
                  targetIdentity == expected.targetIdentity,
                  canReleasePath == expected.canReleasePath else {
                return false
            }
            if status == expected.status && targetVersion == expected.targetVersion {
                return true
            }
            // Analytical preview for transformed outputs with an unmodified prior target predicts `.updated`.
            // If the newly rendered payload happens to match the target bytes identically, `.unchanged` is strictly safe.
            if deliveryMode == .transformed, expected.status == .updated, status == .unchanged,
               targetSha256 != nil, targetSha256 == deliveredSha256 {
                return true
            }
            return false
        }
    }

    public let request: ProjectSyncRequest
    public let entries: [Entry]
    public let hasDeliveryRecords: Bool
    fileprivate let rootIdentity: String
    fileprivate let index: URL
    fileprivate let cachedPayloads: [CachedPayloadKey: RenderedSyncPayload]

    private enum CodingKeys: String, CodingKey { case request, entries, hasDeliveryRecords }
}

private struct CachedPayloadKey: Hashable, Sendable {
    let assetId: String
    let variantKey: String
    let sourceSha256: String
    let transformSignature: String
}

public struct BatchProjectSyncPreviewItem: Encodable, Sendable {
    public let preview: ProjectSyncPreview?
    public let error: String?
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
        let targets = try projectSyncTargets(projectId: projectId, categoryId: categoryId, in: location)
        guard let first = targets.first else { return nil }
        return ProjectSyncPreference(destination: first.destination, manifest: first.manifest)
    }

    public static func projectSyncTargets(projectId: String, categoryId: String?, in location: URL) throws -> [ProjectSyncTarget] {
        let index = try existingIndex(location)
        return try reader(index).read { db in
            try SyncHistory.loadTargets(projectId: projectId, categoryId: categoryId, allCategories: false, db: db)
        }
    }

    public static func allProjectSyncTargets(projectId: String, in location: URL) throws -> [ProjectSyncTarget] {
        let index = try existingIndex(location)
        return try reader(index).read { db in
            try SyncHistory.loadTargets(projectId: projectId, categoryId: nil, allCategories: true, db: db)
        }
    }

    @discardableResult
    public static func saveProjectSyncTarget(_ input: ProjectSyncTargetInput, in location: URL) throws -> ProjectSyncTarget {
        try withWritableIndex(location, mirror: false) { index, queue in
            let library = try queue.read { try snapshot(db: $0, index: index) }
            let previewRequest = ProjectSyncRequest(
                projectId: input.projectId,
                categoryId: input.categoryId,
                destination: input.destination,
                manifest: input.manifest,
                targetId: input.id,
                targetName: input.name,
                filters: input.filters,
                layout: input.layout,
                naming: input.naming,
                transform: input.transform
            )
            let context = try ProjectSyncContext(previewRequest, library: library)
            return try queue.write { db in
                try SyncHistory.createSchema(in: db)
                return try SyncHistory.saveTarget(input, canonicalDestination: context.root.path, db: db)
            }
        }
    }

    public static func deleteProjectSyncTarget(id: String, clearDeliveries: Bool = false, in location: URL) throws {
        try withWritableIndex(location, mirror: false) { _, queue in
            try queue.write { db in
                try SyncHistory.createSchema(in: db)
                try SyncHistory.deleteTarget(id: id, clearDeliveries: clearDeliveries, db: db)
            }
        }
    }

    public static func previewProjectSync(_ request: ProjectSyncRequest, in location: URL) throws -> ProjectSyncPreview {
        let index = try existingIndex(location)
        let (context, history) = try reader(index).read { db in
            guard try !OriginalUpdate.needsRecovery(in: db), try !VersionStorage.needsRecovery(in: db) else { throw ProjectSyncError.libraryRecovery }
            let resolved = try resolveProjectSyncRequest(request, db: db)
            let context = try ProjectSyncContext(resolved, library: snapshot(db: db, index: index))
            return (context, try SyncHistory.load(for: context.request, db: db))
        }
        let plan = try context.plan(using: history, keepPayload: false, cachedPayloads: [:])
        var cachedPayloads: [CachedPayloadKey: RenderedSyncPayload] = [:]
        var cachedBytes = 0
        let maxCacheBytes = 64 * 1024 * 1024
        for candidate in plan {
            guard let data = candidate.renderedData,
                  let sourceHash = candidate.source?.hash,
                  let hash = candidate.outputHash,
                  let mime = candidate.mimeType,
                  let width = candidate.outputWidth,
                  let height = candidate.outputHeight,
                  cachedBytes + data.count <= maxCacheBytes else { continue }
            let key = CachedPayloadKey(
                assetId: candidate.entry.assetId,
                variantKey: candidate.entry.variant ?? "",
                sourceSha256: sourceHash,
                transformSignature: candidate.transformSignature
            )
            cachedPayloads[key] = RenderedSyncPayload(data: data, sha256: hash, mimeType: mime, width: width, height: height)
            cachedBytes += data.count
        }
        return ProjectSyncPreview(request: context.request, entries: plan.map(\.entry), hasDeliveryRecords: !history.isEmpty,
                                  rootIdentity: context.rootIdentity, index: index, cachedPayloads: cachedPayloads)
    }

    public static func previewProjectSyncBatch(_ requests: [ProjectSyncRequest], in location: URL) throws -> [BatchProjectSyncPreviewItem] {
        guard !requests.isEmpty else { return [] }
        let index = try existingIndex(location)
        let (library, preparedInputs): (LibrarySnapshot, [Result<(ProjectSyncRequest, [SyncHistory.DeliveryKey: SyncHistory.Delivery]), Error>]) = try reader(index).read { db in
            guard try !OriginalUpdate.needsRecovery(in: db), try !VersionStorage.needsRecovery(in: db) else {
                throw ProjectSyncError.libraryRecovery
            }
            let snap = try snapshot(db: db, index: index)
            let items = requests.map { req -> Result<(ProjectSyncRequest, [SyncHistory.DeliveryKey: SyncHistory.Delivery]), Error> in
                do {
                    let resolved = try resolveProjectSyncRequest(req, db: db)
                    let context = try ProjectSyncContext(resolved, library: snap)
                    let history = try SyncHistory.load(for: context.request, db: db)
                    return .success((resolved, history))
                } catch {
                    return .failure(error)
                }
            }
            return (snap, items)
        }

        func buildPreview(_ idx: Int) -> BatchProjectSyncPreviewItem {
            switch preparedInputs[idx] {
            case .failure(let error):
                return BatchProjectSyncPreviewItem(preview: nil, error: error.localizedDescription)
            case .success(let (resolved, history)):
                do {
                    let context = try ProjectSyncContext(resolved, library: library)
                    let plan = try context.plan(using: history, keepPayload: false, cachedPayloads: [:])
                    let preview = ProjectSyncPreview(
                        request: context.request,
                        entries: plan.map(\.entry),
                        hasDeliveryRecords: !history.isEmpty,
                        rootIdentity: context.rootIdentity,
                        index: index,
                        cachedPayloads: [:]
                    )
                    return BatchProjectSyncPreviewItem(preview: preview, error: nil)
                } catch {
                    return BatchProjectSyncPreviewItem(preview: nil, error: error.localizedDescription)
                }
            }
        }

        if requests.count == 1 {
            return [buildPreview(0)]
        }

        var results: [BatchProjectSyncPreviewItem?] = Array(repeating: nil, count: requests.count)
        let resultsLock = OSAllocatedUnfairLock<[BatchProjectSyncPreviewItem?]>(initialState: results)
        let workerCount = min(4, requests.count)
        let nextIdx = OSAllocatedUnfairLock<Int>(initialState: 0)
        DispatchQueue.concurrentPerform(iterations: workerCount) { _ in
            while true {
                let idx = nextIdx.withLock { i -> Int in
                    let cur = i; i += 1; return cur
                }
                guard idx < requests.count else { return }
                let item = buildPreview(idx)
                resultsLock.withLock { $0[idx] = item }
            }
        }
        results = resultsLock.withLock { $0 }
        return results.map { $0 ?? BatchProjectSyncPreviewItem(preview: nil, error: ProjectSyncError.changed.localizedDescription) }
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
            let activeKeys = context.activeDeliveryKeys()
            let reviewed = preview.entries.filter { entry in
                entry.status == .removed && !activeKeys.contains(.init(assetId: entry.assetId, variantKey: entry.variant ?? ""))
            }
            return try queue.write { db in
                try SyncHistory.remove(reviewed, for: context.request, db: db)
            }
        }
    }

    private static func withIncrementalSync<T>(_ request: ProjectSyncRequest, in location: URL,
                                                operation: (ProjectSyncContext, DatabaseQueue) throws -> T) throws -> T {
        let destinationPath: String
        if request.destination.isEmpty, request.targetId != nil {
            let index = try existingIndex(location)
            let resolved = try reader(index).read { db in try resolveProjectSyncRequest(request, db: db) }
            destinationPath = resolved.destination
        } else {
            destinationPath = request.destination
        }
        guard !destinationPath.isEmpty,
              let requested = absoluteFileURL(destinationPath),
              let root = canonicalFileURL(requested) else {
            throw ProjectSyncError.destinationUnavailable
        }
        return try withProjectSyncDestination(root) { identity in
            try withWritableIndex(location, mirror: false) { index, queue in
                let needsSyncSchema = try queue.read { db -> Bool in
                    let tables = try existingTables(in: db)
                    guard tables.contains("assetcrate_sync_preferences"),
                          tables.contains("assetcrate_sync_targets"),
                          tables.contains("assetcrate_sync_deliveries") else { return true }
                    let cols = Set(try db.columns(in: "assetcrate_sync_deliveries").map(\.name))
                    guard cols.contains("variant_key") else { return true }
                    return try Bool.fetchOne(db, sql: """
                        SELECT EXISTS (
                            SELECT 1 FROM assetcrate_sync_preferences p
                            WHERE NOT EXISTS (
                                SELECT 1 FROM assetcrate_sync_targets t
                                WHERE t.project_id = p.project_id AND t.category_id = p.category_id AND t.destination = p.destination
                            )
                        )
                        """) == true
                }
                if needsSyncSchema {
                    try queue.write { try SyncHistory.createSchema(in: $0) }
                }
                let context = try queue.read { db in
                    let resolved = try resolveProjectSyncRequest(request, db: db)
                    return try ProjectSyncContext(resolved, library: snapshot(db: db, index: index))
                }
                guard context.root.path == root.path, context.rootIdentity == identity else { throw ProjectSyncError.changed }
                return try operation(context, queue)
            }
        }
    }

    private static func executeIncrementalSync(_ request: ProjectSyncRequest, preview: ProjectSyncPreview?,
                                                overwriting assetIDs: Set<String>, in location: URL) throws -> IncrementalProjectSyncResult {
        try withIncrementalSync(request, in: location) { context, queue in
            if let preview { try context.validate(preview) }
            let history = try queue.read { try SyncHistory.load(for: context.request, db: $0) }
            let plan = try context.plan(using: history, keepPayload: true, cachedPayloads: preview?.cachedPayloads ?? [:])
            let expected = preview.map { Dictionary(uniqueKeysWithValues: $0.entries.map { ($0.id, $0) }) }
            let released = plan.map(\.entry).filter(\.canReleasePath)
            try queue.write { db in
                // Release the old reservation before publishing any file that reuses its path.
                for entry in released {
                    try Task.checkCancellation()
                    if let expected, let expectedEntry = expected[entry.id] {
                        guard entry.matchesPreview(expectedEntry) else { throw ProjectSyncError.changed }
                    } else if expected != nil {
                        throw ProjectSyncError.changed
                    }
                    guard try context.deliveryIsMissing(at: entry.path) else { throw ProjectSyncError.changed }
                }
                try SyncHistory.remove(released, for: context.request, db: db)
                try SyncHistory.remember(context.request, db: db)
            }
            var result = IncrementalProjectSyncResult()
            let stagingPool = SyncStagingPool()
            defer { stagingPool.cleanup() }

            enum PlanDisposition {
                case deliver(SyncCandidate)
                case removed
                case skipped(String?)
                case failed(String)
            }

            var dispositions: [PlanDisposition] = []
            dispositions.reserveCapacity(plan.count)
            var deliverIndices: [Int] = []
            deliverIndices.reserveCapacity(plan.count)

            for candidate in plan {
                try Task.checkCancellation()
                let entry = candidate.entry
                if let expected {
                    guard let expectedEntry = expected[entry.id], entry.matchesPreview(expectedEntry) else {
                        dispositions.append(.failed("\(entry.name) · \(entry.path) · \(ProjectSyncError.changed.localizedDescription)"))
                        continue
                    }
                }
                if entry.status == .removed {
                    dispositions.append(.removed)
                    continue
                }
                if entry.status == .conflict && !assetIDs.contains(entry.id) {
                    let message = entry.detail.map { "\(entry.name) · \(entry.path) · \($0)" }
                    dispositions.append(.skipped(message))
                    continue
                }
                deliverIndices.append(dispositions.count)
                dispositions.append(.deliver(candidate))
            }

            // Deliver files concurrently across disjoint target paths.
            var deliveryOutcomes: [Result<DeliveredSyncFile, Error>?] = Array(repeating: nil, count: plan.count)
            if deliverIndices.count == 1 {
                let idx = deliverIndices[0]
                if case .deliver(let candidate) = dispositions[idx] {
                    do {
                        try Task.checkCancellation()
                        deliveryOutcomes[idx] = .success(try context.deliver(candidate, stagingPool: stagingPool))
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        deliveryOutcomes[idx] = .failure(error)
                    }
                }
            } else if deliverIndices.count > 1 {
                let workerCount = min(4, deliverIndices.count)
                let nextJob = OSAllocatedUnfairLock<Int>(initialState: 0)
                let outcomesLock = OSAllocatedUnfairLock<[Result<DeliveredSyncFile, Error>?]>(initialState: deliveryOutcomes)
                let cancelledFlag = OSAllocatedUnfairLock<Bool>(initialState: false)
                DispatchQueue.concurrentPerform(iterations: workerCount) { _ in
                    while true {
                        if cancelledFlag.withLock({ $0 }) || Task.isCancelled {
                            cancelledFlag.withLock { $0 = true }
                            return
                        }
                        let job = nextJob.withLock { i -> Int in
                            let cur = i; i += 1; return cur
                        }
                        guard job < deliverIndices.count else { return }
                        let idx = deliverIndices[job]
                        guard case .deliver(let candidate) = dispositions[idx] else { continue }
                        autoreleasepool {
                            do {
                                let delivered = try context.deliver(candidate, stagingPool: stagingPool)
                                outcomesLock.withLock { $0[idx] = .success(delivered) }
                            } catch is CancellationError {
                                cancelledFlag.withLock { $0 = true }
                            } catch {
                                outcomesLock.withLock { $0[idx] = .failure(error) }
                            }
                        }
                        if cancelledFlag.withLock({ $0 }) { return }
                    }
                }
                if cancelledFlag.withLock({ $0 }) || Task.isCancelled { throw CancellationError() }
                deliveryOutcomes = outcomesLock.withLock { $0 }
            }

            // Record all successful deliveries into SQLite in ONE batched WAL commit (with per-item SAVEPOINT fallback).
            var pendingRecords: [(index: Int, candidate: SyncCandidate, delivery: DeliveredSyncFile)] = []
            pendingRecords.reserveCapacity(deliverIndices.count)
            for idx in deliverIndices {
                guard case .deliver(let candidate) = dispositions[idx],
                      case .success(let delivery) = deliveryOutcomes[idx] else { continue }
                pendingRecords.append((idx, candidate, delivery))
            }

            var recordErrors: [Int: Error] = [:]
            if !pendingRecords.isEmpty {
                do {
                    try queue.write { db in
                        for item in pendingRecords {
                            try SyncHistory.record(item.delivery.resource, sourceHash: item.delivery.source.hash,
                                                   transformSignature: item.candidate.transformSignature,
                                                   for: context.request, db: db)
                        }
                    }
                } catch {
                    // Fallback: isolate per-item failures via SQLite savepoints in one transaction.
                    try queue.write { db in
                        for item in pendingRecords {
                            do {
                                try db.inSavepoint {
                                    try SyncHistory.record(item.delivery.resource, sourceHash: item.delivery.source.hash,
                                                           transformSignature: item.candidate.transformSignature,
                                                           for: context.request, db: db)
                                    return .commit
                                }
                            } catch {
                                recordErrors[item.index] = error
                            }
                        }
                    }
                }
            }

            var verified: [DeliveredSyncFile] = []
            verified.reserveCapacity(pendingRecords.count)
            for (idx, disposition) in dispositions.enumerated() {
                switch disposition {
                case .removed:
                    result.removed += 1
                case .skipped(let message):
                    result.skipped += 1
                    if let message { result.problems.append(message) }
                case .failed(let message):
                    result.skipped += 1
                    result.problems.append(message)
                case .deliver(let candidate):
                    let entry = candidate.entry
                    if let recordError = recordErrors[idx] {
                        result.skipped += 1
                        result.problems.append("\(entry.name) · \(entry.path) · \(recordError.localizedDescription)")
                        continue
                    }
                    switch deliveryOutcomes[idx] {
                    case .success(let delivery):
                        verified.append(delivery)
                        result.resources.append(delivery.resource)
                        switch entry.status {
                        case .added: result.added += 1
                        case .unchanged: result.unchanged += 1
                        case .updated, .conflict: result.updated += 1
                        case .removed: break
                        }
                    case .failure(let error):
                        result.skipped += 1
                        result.problems.append("\(entry.name) · \(entry.path) · \(error.localizedDescription)")
                    case nil:
                        result.skipped += 1
                        result.problems.append("\(entry.name) · \(entry.path) · \(ProjectSyncError.changed.localizedDescription)")
                    }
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
                manifestResources.reserveCapacity(verified.count)
                if verified.count <= 4 {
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
                } else {
                    var checkResults: [Result<ProjectSyncResult.Resource, Error>?] = Array(repeating: nil, count: verified.count)
                    let workerCount = min(4, verified.count)
                    let nextJob = OSAllocatedUnfairLock<Int>(initialState: 0)
                    let resultsLock = OSAllocatedUnfairLock<[Result<ProjectSyncResult.Resource, Error>?]>(initialState: checkResults)
                    let cancelledFlag = OSAllocatedUnfairLock<Bool>(initialState: false)
                    DispatchQueue.concurrentPerform(iterations: workerCount) { _ in
                        while true {
                            if cancelledFlag.withLock({ $0 }) || Task.isCancelled {
                                cancelledFlag.withLock { $0 = true }
                                return
                            }
                            let idx = nextJob.withLock { i -> Int in
                                let cur = i; i += 1; return cur
                            }
                            guard idx < verified.count else { return }
                            let delivery = verified[idx]
                            autoreleasepool {
                                do {
                                    guard try delivery.source.state.revalidateSource(delivery.source.url, hash: delivery.source.hash) != nil,
                                          try context.targetURL(for: delivery.resource.path, createParent: false).path == delivery.url.path,
                                          try delivery.state.revalidateSource(delivery.url, hash: delivery.resource.sha256) != nil
                                    else { throw ProjectSyncError.changed }
                                    resultsLock.withLock { $0[idx] = .success(delivery.resource) }
                                } catch is CancellationError {
                                    cancelledFlag.withLock { $0 = true }
                                } catch {
                                    resultsLock.withLock { $0[idx] = .failure(error) }
                                }
                            }
                            if cancelledFlag.withLock({ $0 }) { return }
                        }
                    }
                    if cancelledFlag.withLock({ $0 }) || Task.isCancelled { throw CancellationError() }
                    checkResults = resultsLock.withLock { $0 }
                    for (idx, check) in checkResults.enumerated() {
                        switch check {
                        case .success(let res): manifestResources.append(res)
                        case .failure(let error):
                            result.problems.append("资源清单 · \(verified[idx].resource.path) · \(error.localizedDescription)")
                        case nil: break
                        }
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

func resolveProjectSyncRequest(_ request: ProjectSyncRequest, db: Database) throws -> ProjectSyncRequest {
    guard let targetId = request.targetId else { return request }
    guard let target = try SyncHistory.loadTarget(id: targetId, db: db) else { throw ImportError.invalidTarget }
    guard target.projectId == request.projectId else { throw ImportError.invalidTarget }
    if let requestedCategory = request.categoryId, requestedCategory != target.categoryId {
        throw ImportError.invalidTarget
    }
    let resolvedDestination: String
    if request.destination.isEmpty {
        resolvedDestination = target.destination
    } else {
        let canonicalRequested = absoluteFileURL(request.destination).flatMap(canonicalFileURL)?.path ?? request.destination
        let canonicalTarget = absoluteFileURL(target.destination).flatMap(canonicalFileURL)?.path ?? target.destination
        guard canonicalRequested == canonicalTarget else { throw ImportError.invalidTarget }
        resolvedDestination = canonicalTarget
    }
    return ProjectSyncRequest(
        projectId: target.projectId,
        categoryId: target.categoryId,
        destination: resolvedDestination,
        manifest: request.manifest ?? target.manifest,
        mode: request.mode,
        targetId: target.id,
        targetName: request.targetName ?? target.name,
        filters: request.filters ?? (target.filters.isEmpty ? nil : target.filters),
        layout: request.layout ?? (target.layout == .projectTree ? nil : target.layout),
        naming: request.naming ?? (target.naming == .preserve ? nil : target.naming),
        transform: request.transform ?? (target.transform.isIdentity ? nil : target.transform)
    )
}

private enum SyncHistory {
    private static let legacyPrefix = "legacy:"

    static func key(_ request: ProjectSyncRequest) -> StatementArguments {
        [request.projectId, request.categoryId ?? "", request.destination]
    }

    static func createSchema(in db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS assetcrate_sync_preferences (
                project_id TEXT NOT NULL, category_id TEXT NOT NULL, destination TEXT NOT NULL, manifest TEXT,
                PRIMARY KEY (project_id, category_id)
            );
            CREATE TABLE IF NOT EXISTS assetcrate_sync_targets (
                id TEXT PRIMARY KEY,
                project_id TEXT NOT NULL,
                category_id TEXT NOT NULL,
                name TEXT NOT NULL,
                destination TEXT NOT NULL,
                manifest TEXT,
                rules_json TEXT NOT NULL DEFAULT '{}',
                layout_json TEXT NOT NULL DEFAULT '{}',
                transform_json TEXT NOT NULL DEFAULT '{}',
                updated_at INTEGER NOT NULL,
                UNIQUE (project_id, category_id, destination)
            );
            """)
        try migrateLegacyPreferences(in: db)

        if try !db.tableExists("assetcrate_sync_deliveries") {
            try db.execute(sql: """
                CREATE TABLE assetcrate_sync_deliveries (
                    project_id TEXT NOT NULL, category_id TEXT NOT NULL, destination TEXT NOT NULL,
                    asset_id TEXT NOT NULL, variant_key TEXT NOT NULL DEFAULT '',
                    name TEXT NOT NULL, path TEXT NOT NULL, sha256 TEXT NOT NULL,
                    source_sha256 TEXT NOT NULL, version INTEGER,
                    transform_signature TEXT NOT NULL DEFAULT '',
                    PRIMARY KEY (project_id, category_id, destination, asset_id, variant_key)
                );
                """)
            return
        }

        let columns = Set(try db.columns(in: "assetcrate_sync_deliveries").map(\.name))
        if !columns.contains("variant_key") {
            let versionSelect = columns.contains("version") ? "version" : "NULL"
            try db.execute(sql: """
                CREATE TABLE assetcrate_sync_deliveries_v8 (
                    project_id TEXT NOT NULL, category_id TEXT NOT NULL, destination TEXT NOT NULL,
                    asset_id TEXT NOT NULL, variant_key TEXT NOT NULL DEFAULT '',
                    name TEXT NOT NULL, path TEXT NOT NULL, sha256 TEXT NOT NULL,
                    source_sha256 TEXT NOT NULL, version INTEGER,
                    transform_signature TEXT NOT NULL DEFAULT '',
                    PRIMARY KEY (project_id, category_id, destination, asset_id, variant_key)
                );
                INSERT INTO assetcrate_sync_deliveries_v8 (
                    project_id, category_id, destination, asset_id, variant_key,
                    name, path, sha256, source_sha256, version, transform_signature
                )
                SELECT project_id, category_id, destination, asset_id, '',
                       name, path, sha256, sha256, \(versionSelect), ''
                FROM assetcrate_sync_deliveries;
                DROP TABLE assetcrate_sync_deliveries;
                ALTER TABLE assetcrate_sync_deliveries_v8 RENAME TO assetcrate_sync_deliveries;
                """)
        }
    }

    private static func migrateLegacyPreferences(in db: Database) throws {
        guard try db.tableExists("assetcrate_sync_preferences") else { return }
        let rows = try Row.fetchAll(db, sql: """
            SELECT project_id, category_id, destination, manifest FROM assetcrate_sync_preferences
            """)
        let timestamp = Int64(Date().timeIntervalSince1970 * 1000)
        for row in rows {
            let projectId: String = row["project_id"]
            let categoryId: String = row["category_id"]
            let destination: String = row["destination"]
            let manifest: String? = row["manifest"]
            let exists = try Int.fetchOne(db, sql: """
                SELECT 1 FROM assetcrate_sync_targets WHERE project_id = ? AND category_id = ? AND destination = ?
                """, arguments: [projectId, categoryId, destination]) != nil
            guard !exists else { continue }
            try db.execute(sql: """
                INSERT INTO assetcrate_sync_targets (
                    id, project_id, category_id, name, destination, manifest, rules_json, layout_json, transform_json, updated_at
                ) VALUES (?, ?, ?, ?, ?, ?, '{}', '{}', '{}', ?)
                """, arguments: [newIdentifier(), projectId, categoryId, defaultSyncTargetName(for: destination),
                                 destination, manifest, timestamp])
        }
    }

    static func loadTargets(projectId: String, categoryId: String?, allCategories: Bool, db: Database) throws -> [ProjectSyncTarget] {
        var targets: [ProjectSyncTarget] = []
        var seenScopes: Set<String> = []
        if try db.tableExists("assetcrate_sync_targets") {
            let rows: [Row]
            if allCategories {
                rows = try Row.fetchAll(db, sql: """
                    SELECT id, project_id, category_id, name, destination, manifest, rules_json, layout_json, transform_json, updated_at
                    FROM assetcrate_sync_targets
                    WHERE project_id = ?
                    ORDER BY CASE WHEN category_id = '' THEN 0 ELSE 1 END, updated_at DESC, name COLLATE NOCASE ASC, id ASC
                    """, arguments: [projectId])
            } else {
                rows = try Row.fetchAll(db, sql: """
                    SELECT id, project_id, category_id, name, destination, manifest, rules_json, layout_json, transform_json, updated_at
                    FROM assetcrate_sync_targets
                    WHERE project_id = ? AND category_id = ?
                    ORDER BY updated_at DESC, name COLLATE NOCASE ASC, id ASC
                    """, arguments: [projectId, categoryId ?? ""])
            }
            for row in rows {
                let target = decodeTarget(row)
                targets.append(target)
                seenScopes.insert("\(target.projectId)\0\(target.categoryId ?? "")\0\(target.destination)")
            }
        }
        if try db.tableExists("assetcrate_sync_preferences") {
            let rows: [Row]
            if allCategories {
                rows = try Row.fetchAll(db, sql: """
                    SELECT project_id, category_id, destination, manifest FROM assetcrate_sync_preferences
                    WHERE project_id = ?
                    """, arguments: [projectId])
            } else {
                rows = try Row.fetchAll(db, sql: """
                    SELECT project_id, category_id, destination, manifest FROM assetcrate_sync_preferences
                    WHERE project_id = ? AND category_id = ?
                    """, arguments: [projectId, categoryId ?? ""])
            }
            for row in rows {
                let pId: String = row["project_id"]
                let rawCategory: String = row["category_id"]
                let cId = rawCategory.isEmpty ? nil : rawCategory
                let destination: String = row["destination"]
                let scopeKey = "\(pId)\0\(rawCategory)\0\(destination)"
                guard !seenScopes.contains(scopeKey) else { continue }
                let manifest: String? = row["manifest"]
                targets.append(ProjectSyncTarget(
                    id: legacyTargetID(projectId: pId, categoryId: cId),
                    projectId: pId,
                    categoryId: cId,
                    name: defaultSyncTargetName(for: destination),
                    destination: destination,
                    manifest: manifest.flatMap(ResourceManifestFormat.init),
                    updatedAt: 0
                ))
            }
        }
        return targets
    }

    static func loadTarget(id: String, db: Database) throws -> ProjectSyncTarget? {
        if try db.tableExists("assetcrate_sync_targets"),
           let row = try Row.fetchOne(db, sql: """
                SELECT id, project_id, category_id, name, destination, manifest, rules_json, layout_json, transform_json, updated_at
                FROM assetcrate_sync_targets WHERE id = ?
                """, arguments: [id]) {
            return decodeTarget(row)
        }
        if let legacy = parseLegacyTargetID(id) {
            return try loadTargets(projectId: legacy.projectId, categoryId: legacy.categoryId, allCategories: false, db: db).first
        }
        return nil
    }

    static func saveTarget(_ input: ProjectSyncTargetInput, canonicalDestination: String, db: Database) throws -> ProjectSyncTarget {
        let rawCategory = input.categoryId ?? ""
        let filters = input.filters.normalized()
        let layoutConfig = SyncLayoutConfiguration(layout: input.layout, naming: input.naming)
        let transform = input.transform.normalized()
        let rulesJSON = try encodeJSON(filters)
        let layoutJSON = try encodeJSON(layoutConfig)
        let transformJSON = try encodeJSON(transform)
        let timestamp = Int64(Date().timeIntervalSince1970 * 1000)
        let name = normalizedSyncTargetName(input.name, fallback: canonicalDestination)

        let resolvedExistingID: String?
        if let providedID = input.id {
            if let existing = try loadTarget(id: providedID, db: db) {
                guard existing.projectId == input.projectId, existing.categoryId == input.categoryId else {
                    throw ImportError.invalidTarget
                }
                resolvedExistingID = existing.id
            } else {
                throw ImportError.invalidTarget
            }
        } else {
            resolvedExistingID = nil
        }

        if let existingID = resolvedExistingID {
            let duplicate = try String.fetchOne(db, sql: """
                SELECT id FROM assetcrate_sync_targets
                WHERE project_id = ? AND category_id = ? AND destination = ? AND id <> ?
                """, arguments: [input.projectId, rawCategory, canonicalDestination, existingID])
            guard duplicate == nil else { throw ProjectSyncError.duplicateTargetDestination }
            try db.execute(sql: """
                UPDATE assetcrate_sync_targets
                SET name = ?, destination = ?, manifest = ?, rules_json = ?, layout_json = ?, transform_json = ?, updated_at = ?
                WHERE id = ?
                """, arguments: [name, canonicalDestination, input.manifest?.rawValue, rulesJSON, layoutJSON, transformJSON, timestamp, existingID])
            try syncPreferenceRow(projectId: input.projectId, categoryId: rawCategory,
                                  destination: canonicalDestination, manifest: input.manifest, db: db)
            return ProjectSyncTarget(id: existingID, projectId: input.projectId, categoryId: input.categoryId,
                                     name: name, destination: canonicalDestination, manifest: input.manifest,
                                     filters: filters, layout: input.layout, naming: input.naming,
                                     transform: transform, updatedAt: timestamp)
        } else {
            let duplicate = try String.fetchOne(db, sql: """
                SELECT id FROM assetcrate_sync_targets
                WHERE project_id = ? AND category_id = ? AND destination = ?
                """, arguments: [input.projectId, rawCategory, canonicalDestination])
            guard duplicate == nil else { throw ProjectSyncError.duplicateTargetDestination }
            let id = newIdentifier()
            try db.execute(sql: """
                INSERT INTO assetcrate_sync_targets (
                    id, project_id, category_id, name, destination, manifest, rules_json, layout_json, transform_json, updated_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [id, input.projectId, rawCategory, name, canonicalDestination,
                                 input.manifest?.rawValue, rulesJSON, layoutJSON, transformJSON, timestamp])
            try syncPreferenceRow(projectId: input.projectId, categoryId: rawCategory,
                                  destination: canonicalDestination, manifest: input.manifest, db: db)
            return ProjectSyncTarget(id: id, projectId: input.projectId, categoryId: input.categoryId,
                                     name: name, destination: canonicalDestination, manifest: input.manifest,
                                     filters: filters, layout: input.layout, naming: input.naming,
                                     transform: transform, updatedAt: timestamp)
        }
    }

    static func deleteTarget(id: String, clearDeliveries: Bool, db: Database) throws {
        guard let target = try loadTarget(id: id, db: db) else { throw ImportError.invalidTarget }
        let rawCategory = target.categoryId ?? ""
        try db.execute(sql: "DELETE FROM assetcrate_sync_targets WHERE id = ?", arguments: [target.id])
        if clearDeliveries {
            try db.execute(sql: """
                DELETE FROM assetcrate_sync_deliveries WHERE project_id = ? AND category_id = ? AND destination = ?
                """, arguments: [target.projectId, rawCategory, target.destination])
        }
        if let replacement = try Row.fetchOne(db, sql: """
            SELECT destination, manifest FROM assetcrate_sync_targets
            WHERE project_id = ? AND category_id = ?
            ORDER BY updated_at DESC, name COLLATE NOCASE ASC, id ASC LIMIT 1
            """, arguments: [target.projectId, rawCategory]) {
            let format: String? = replacement["manifest"]
            try syncPreferenceRow(projectId: target.projectId, categoryId: rawCategory,
                                  destination: replacement["destination"],
                                  manifest: format.flatMap(ResourceManifestFormat.init), db: db)
        } else {
            try db.execute(sql: """
                DELETE FROM assetcrate_sync_preferences WHERE project_id = ? AND category_id = ?
                """, arguments: [target.projectId, rawCategory])
        }
    }

    struct DeliveryKey: Hashable, Comparable {
        let assetId: String
        let variantKey: String

        static func < (lhs: DeliveryKey, rhs: DeliveryKey) -> Bool {
            if lhs.assetId != rhs.assetId { return lhs.assetId < rhs.assetId }
            return lhs.variantKey < rhs.variantKey
        }
    }

    static func load(for request: ProjectSyncRequest, db: Database) throws -> [DeliveryKey: Delivery] {
        guard try db.tableExists("assetcrate_sync_deliveries") else { return [:] }
        let columns = Set(try db.columns(in: "assetcrate_sync_deliveries").map(\.name))
        let version = columns.contains("version") ? "version" : "NULL AS version"
        let sourceHash = columns.contains("source_sha256") ? "source_sha256" : "sha256 AS source_sha256"
        let signature = columns.contains("transform_signature") ? "transform_signature" : "'' AS transform_signature"
        let variantColumn = columns.contains("variant_key") ? "variant_key" : "'' AS variant_key"
        let rows = try Row.fetchAll(db, sql: """
            SELECT asset_id, \(variantColumn), name, path, sha256, \(sourceHash), \(version), \(signature)
            FROM assetcrate_sync_deliveries
            WHERE project_id = ? AND category_id = ? AND destination = ?
            """, arguments: key(request))
        return Dictionary(uniqueKeysWithValues: rows.map { row in
            let deliveryKey = DeliveryKey(assetId: row["asset_id"], variantKey: row["variant_key"])
            return (deliveryKey, Delivery(name: row["name"], path: row["path"], hash: row["sha256"],
                                          sourceHash: row["source_sha256"], version: row["version"],
                                          transformSignature: row["transform_signature"]))
        })
    }

    static func remember(_ request: ProjectSyncRequest, db: Database) throws {
        let rawCategory = request.categoryId ?? ""
        let rulesJSON = try encodeJSON(request.effectiveFilters)
        let layoutJSON = try encodeJSON(SyncLayoutConfiguration(layout: request.effectiveLayout, naming: request.effectiveNaming))
        let transformJSON = try encodeJSON(request.effectiveTransform)
        let timestamp = Int64(Date().timeIntervalSince1970 * 1000)

        if let existing = try Row.fetchOne(db, sql: """
            SELECT id, name FROM assetcrate_sync_targets WHERE project_id = ? AND category_id = ? AND destination = ?
            """, arguments: [request.projectId, rawCategory, request.destination]) {
            let existingID: String = existing["id"]
            let existingName: String = existing["name"]
            let updatedName = request.targetName.map { normalizedSyncTargetName($0, fallback: request.destination) } ?? existingName
            try db.execute(sql: """
                UPDATE assetcrate_sync_targets
                SET name = ?, manifest = ?, rules_json = ?, layout_json = ?, transform_json = ?, updated_at = ?
                WHERE id = ?
                """, arguments: [updatedName, request.manifest?.rawValue, rulesJSON, layoutJSON, transformJSON, timestamp, existingID])
        } else {
            let id = request.targetId.flatMap { $0.hasPrefix(legacyPrefix) ? nil : $0 } ?? newIdentifier()
            let name = normalizedSyncTargetName(request.targetName, fallback: request.destination)
            try db.execute(sql: """
                INSERT INTO assetcrate_sync_targets (
                    id, project_id, category_id, name, destination, manifest, rules_json, layout_json, transform_json, updated_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [id, request.projectId, rawCategory, name, request.destination,
                                 request.manifest?.rawValue, rulesJSON, layoutJSON, transformJSON, timestamp])
        }
        try syncPreferenceRow(projectId: request.projectId, categoryId: rawCategory,
                              destination: request.destination, manifest: request.manifest, db: db)
    }

    static func record(_ resource: ProjectSyncResult.Resource, sourceHash: String, transformSignature: String,
                       for request: ProjectSyncRequest, db: Database) throws {
        let variantKey = resource.variant ?? ""
        try db.execute(sql: """
            INSERT INTO assetcrate_sync_deliveries (
                project_id, category_id, destination, asset_id, variant_key,
                name, path, sha256, source_sha256, version, transform_signature
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT (project_id, category_id, destination, asset_id, variant_key)
                DO UPDATE SET name = excluded.name, path = excluded.path, sha256 = excluded.sha256,
                              source_sha256 = excluded.source_sha256, version = excluded.version,
                              transform_signature = excluded.transform_signature
            """, arguments: key(request) + [resource.assetId, variantKey, resource.name, resource.path, resource.sha256,
                                            sourceHash, resource.version, transformSignature])
    }

    @discardableResult
    static func remove(_ entries: [ProjectSyncPreview.Entry], for request: ProjectSyncRequest, db: Database) throws -> Int {
        var count = 0
        for entry in entries {
            try db.execute(sql: """
                DELETE FROM assetcrate_sync_deliveries
                WHERE project_id = ? AND category_id = ? AND destination = ? AND asset_id = ? AND variant_key = ?
                  AND path = ? AND sha256 = ?
                """, arguments: key(request) + [entry.assetId, entry.variant ?? "", entry.path, entry.deliveredSha256])
            count += db.changesCount
        }
        return count
    }

    private static func syncPreferenceRow(projectId: String, categoryId: String, destination: String,
                                          manifest: ResourceManifestFormat?, db: Database) throws {
        try db.execute(sql: """
            INSERT INTO assetcrate_sync_preferences (project_id, category_id, destination, manifest) VALUES (?, ?, ?, ?)
            ON CONFLICT (project_id, category_id) DO UPDATE SET destination = excluded.destination, manifest = excluded.manifest
            """, arguments: [projectId, categoryId, destination, manifest?.rawValue])
    }

    private static func decodeTarget(_ row: Row) -> ProjectSyncTarget {
        let rawCategory: String = row["category_id"]
        let format: String? = row["manifest"]
        let rulesRaw: String = row["rules_json"]
        let layoutRaw: String = row["layout_json"]
        let transformRaw: String = row["transform_json"] ?? "{}"
        let filters = (try? JSONDecoder().decode(ProjectSyncFilters.self, from: Data(rulesRaw.utf8))) ?? ProjectSyncFilters()
        let layoutConfig = (try? JSONDecoder().decode(SyncLayoutConfiguration.self, from: Data(layoutRaw.utf8))) ?? SyncLayoutConfiguration()
        let transform = (try? JSONDecoder().decode(ProjectSyncTransform.self, from: Data(transformRaw.utf8))) ?? ProjectSyncTransform()
        return ProjectSyncTarget(
            id: row["id"],
            projectId: row["project_id"],
            categoryId: rawCategory.isEmpty ? nil : rawCategory,
            name: row["name"],
            destination: row["destination"],
            manifest: format.flatMap(ResourceManifestFormat.init),
            filters: filters,
            layout: layoutConfig.layout,
            naming: layoutConfig.naming,
            transform: transform,
            updatedAt: row["updated_at"]
        )
    }

    private static func encodeJSON<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    private static func legacyTargetID(projectId: String, categoryId: String?) -> String {
        let payload = "\(projectId)\0\(categoryId ?? "")"
        return legacyPrefix + Data(payload.utf8).base64EncodedString()
    }

    private static func parseLegacyTargetID(_ id: String) -> (projectId: String, categoryId: String?)? {
        guard id.hasPrefix(legacyPrefix),
              let data = Data(base64Encoded: String(id.dropFirst(legacyPrefix.count))),
              let payload = String(data: data, encoding: .utf8) else { return nil }
        let parts = payload.split(separator: "\0", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let category = String(parts[1])
        return (String(parts[0]), category.isEmpty ? nil : category)
    }

    struct Delivery {
        let name: String
        let path: String
        let hash: String
        let sourceHash: String
        let version: Int?
        let transformSignature: String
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
    var outputHash: String?
    var outputWidth: Int?
    var outputHeight: Int?
    var renderedData: Data?
    var transformSignature: String = ""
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

    func activeDeliveryKeys() -> Set<SyncHistory.DeliveryKey> {
        let transform = request.effectiveTransform
        var keys: Set<SyncHistory.DeliveryKey> = []
        for asset in candidates {
            if let source = try? confirmedSyncSource(asset, in: library) {
                for variant in SyncImageTransformer.planVariants(for: asset, sourceURL: source.url, transform: transform) {
                    keys.insert(.init(assetId: asset.id, variantKey: variant.variantKey))
                }
            } else {
                keys.insert(.init(assetId: asset.id, variantKey: ""))
            }
        }
        return keys
    }

    func canKeepPriorPath(_ prior: SyncHistory.Delivery, asset: LibraryAsset, variant: PlannedDeliveryVariant) -> Bool {
        let priorRule = pathRuleFromSignature(prior.transformSignature)
        guard priorRule.layout == request.effectiveLayout, priorRule.naming == request.effectiveNaming else {
            return false
        }
        let priorExt = canonicalSyncExtension((prior.path as NSString).pathExtension)
        let expectedExt = canonicalSyncExtension(variant.outputExtension ?? (asset.name as NSString).pathExtension)
        return priorExt == expectedExt
    }

    func plan(using history: [SyncHistory.DeliveryKey: SyncHistory.Delivery], keepPayload: Bool,
              cachedPayloads: [CachedPayloadKey: RenderedSyncPayload] = [:]) throws -> [SyncCandidate] {
        try checkRoot()
        let transform = request.effectiveTransform
        let activeAssetIDs = Set(candidates.map(\.id))

        struct AssetPlanPrep {
            let asset: LibraryAsset
            let source: SyncFileContents?
            let sourceError: Error?
            let variants: [PlannedDeliveryVariant]
        }

        // Step 1: Confirm sync sources (verifying object hashes) & plan variants in parallel.
        var preps: [AssetPlanPrep] = []
        if candidates.count <= 2 {
            preps.reserveCapacity(candidates.count)
            for asset in candidates {
                try Task.checkCancellation()
                do {
                    let source = try confirmedSyncSource(asset, in: library)
                    let variants = SyncImageTransformer.planVariants(for: asset, sourceURL: source.url, transform: transform)
                    preps.append(.init(asset: asset, source: source, sourceError: nil, variants: variants))
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    preps.append(.init(asset: asset, source: nil, sourceError: error, variants: [
                        .init(variantKey: "", filenameSuffix: "", factor: 1.0, mode: .original,
                              outputExtension: nil, outputMimeType: asset.mimeType, passthroughReason: nil)
                    ]))
                }
            }
        } else {
            let workerCount = min(4, candidates.count)
            let nextIdx = OSAllocatedUnfairLock<Int>(initialState: 0)
            let prepResults = OSAllocatedUnfairLock<[AssetPlanPrep?]>(initialState: Array(repeating: nil, count: candidates.count))
            let cancelledFlag = OSAllocatedUnfairLock<Bool>(initialState: false)
            DispatchQueue.concurrentPerform(iterations: workerCount) { _ in
                while true {
                    if cancelledFlag.withLock({ $0 }) || Task.isCancelled {
                        cancelledFlag.withLock { $0 = true }
                        return
                    }
                    let idx = nextIdx.withLock { i -> Int in
                        let cur = i; i += 1; return cur
                    }
                    guard idx < candidates.count else { return }
                    let asset = candidates[idx]
                    autoreleasepool {
                        do {
                            let source = try confirmedSyncSource(asset, in: library)
                            let variants = SyncImageTransformer.planVariants(for: asset, sourceURL: source.url, transform: transform)
                            let prep = AssetPlanPrep(asset: asset, source: source, sourceError: nil, variants: variants)
                            prepResults.withLock { $0[idx] = prep }
                        } catch is CancellationError {
                            cancelledFlag.withLock { $0 = true }
                        } catch {
                            let prep = AssetPlanPrep(asset: asset, source: nil, sourceError: error, variants: [
                                .init(variantKey: "", filenameSuffix: "", factor: 1.0, mode: .original,
                                      outputExtension: nil, outputMimeType: asset.mimeType, passthroughReason: nil)
                            ])
                            prepResults.withLock { $0[idx] = prep }
                        }
                    }
                    if cancelledFlag.withLock({ $0 }) { return }
                }
            }
            if cancelledFlag.withLock({ $0 }) || Task.isCancelled { throw CancellationError() }
            preps = prepResults.withLock { $0.compactMap { $0 } }
        }

        var activeKeys: Set<SyncHistory.DeliveryKey> = []
        var keepPriorKeys: Set<SyncHistory.DeliveryKey> = []
        for prep in preps {
            if prep.sourceError != nil {
                let key = SyncHistory.DeliveryKey(assetId: prep.asset.id, variantKey: "")
                activeKeys.insert(key)
                if history[key] != nil { keepPriorKeys.insert(key) }
            } else {
                for variant in prep.variants {
                    let key = SyncHistory.DeliveryKey(assetId: prep.asset.id, variantKey: variant.variantKey)
                    activeKeys.insert(key)
                    if let prior = history[key], canKeepPriorPath(prior, asset: prep.asset, variant: variant) {
                        keepPriorKeys.insert(key)
                    }
                }
            }
        }

        // Step 2: Deterministic sequential path reservation & removed entry detection.
        var removed: [SyncCandidate] = []
        var usedPaths: Set<String> = []
        for (key, record) in history.sorted(by: { $0.key < $1.key }) {
            try Task.checkCancellation()
            if activeKeys.contains(key) {
                if keepPriorKeys.contains(key) {
                    usedPaths.insert(pathKey(record.path))
                }
                continue
            }
            let missing = (try? deliveryIsMissing(at: record.path)) == true
            if !missing { usedPaths.insert(pathKey(record.path)) }
            let detail: String?
            if activeAssetIDs.contains(key.assetId) {
                let label = key.variantKey.isEmpty ? "原件" : key.variantKey
                detail = missing
                    ? "交付变体（\(label)）已不在当前配置中，且工程文件已不存在，同步时将清理交付记录。"
                    : "交付变体（\(label)）已不在当前配置中，工程文件将保留并从资源清单移出。"
            } else if scopeAssetIDs.contains(key.assetId) {
                detail = missing
                    ? "已被当前过滤规则排除，且工程文件已不存在，同步时将清理交付记录。"
                    : "已被当前过滤规则排除，工程文件将保留并从资源清单移出。"
            } else {
                detail = missing ? "工程文件已不存在，同步时将清理交付记录。" : nil
            }
            removed.append(.init(entry: .init(
                assetId: key.assetId, name: record.name, path: record.path, status: .removed,
                sourceSha256: nil, targetSha256: nil, deliveredSha256: record.hash,
                sourceVersion: nil, targetVersion: nil, deliveredVersion: record.version,
                detail: detail, canOverwrite: false,
                variant: key.variantKey.isEmpty ? nil : key.variantKey,
                deliveryMode: nil, outputWidth: nil, outputHeight: nil,
                targetIdentity: nil, canReleasePath: missing
            )))
        }

        struct PlannedVariantJob {
            let variant: PlannedDeliveryVariant
            let prior: SyncHistory.Delivery?
            let signature: String
            let variantTag: String?
            let path: String
            let pathError: Error?
        }

        struct PlannedAssetJob {
            let prep: AssetPlanPrep
            let variants: [PlannedVariantJob]
        }

        var assetJobs: [PlannedAssetJob] = []
        assetJobs.reserveCapacity(preps.count)
        for prep in preps {
            let asset = prep.asset
            var variantJobs: [PlannedVariantJob] = []
            variantJobs.reserveCapacity(prep.variants.count)
            for variant in prep.variants {
                try Task.checkCancellation()
                let key = SyncHistory.DeliveryKey(assetId: asset.id, variantKey: variant.variantKey)
                let prior = history[key]
                let keepPath = keepPriorKeys.contains(key)
                let signature = transform.signature(layout: request.effectiveLayout, naming: request.effectiveNaming,
                                                    variantKey: variant.variantKey,
                                                    transformed: variant.mode == .transformed)
                let variantTag = variant.variantKey.isEmpty ? nil : variant.variantKey
                if prep.sourceError != nil || prep.source == nil {
                    variantJobs.append(.init(variant: variant, prior: prior, signature: signature,
                                             variantTag: variantTag, path: keepPath ? (prior?.path ?? "") : "", pathError: nil))
                    continue
                }
                if keepPath {
                    variantJobs.append(.init(variant: variant, prior: prior, signature: signature,
                                             variantTag: variantTag, path: prior?.path ?? "", pathError: nil))
                } else {
                    do {
                        let folderPath = try folder(for: asset).joined(separator: "/")
                        let baseName = filename(for: asset, outputExtension: variant.outputExtension)
                        let path = try nextPath(folder: folderPath, name: baseName, naming: request.effectiveNaming,
                                                variantSuffix: variant.filenameSuffix, usedPaths: &usedPaths)
                        variantJobs.append(.init(variant: variant, prior: prior, signature: signature,
                                                 variantTag: variantTag, path: path, pathError: nil))
                    } catch {
                        variantJobs.append(.init(variant: variant, prior: prior, signature: signature,
                                                 variantTag: variantTag, path: "", pathError: error))
                    }
                }
            }
            assetJobs.append(PlannedAssetJob(prep: prep, variants: variantJobs))
        }

        // Step 3: Parallel target inspection + zero-waste preview / single-decode multi-scale rendering.
        func evaluateAssetJob(_ job: PlannedAssetJob) throws -> [SyncCandidate] {
            let asset = job.prep.asset
            guard job.prep.sourceError == nil, let contents = job.prep.source else {
                let err = job.prep.sourceError ?? ProjectSyncError.changed
                return job.variants.map { vj in
                    SyncCandidate(entry: .init(
                        assetId: asset.id, name: asset.name, path: vj.path, status: .conflict,
                        sourceSha256: job.prep.source?.hash, targetSha256: nil, deliveredSha256: vj.prior?.hash,
                        sourceVersion: asset.currentVersion, targetVersion: nil, deliveredVersion: vj.prior?.version,
                        detail: err.localizedDescription, canOverwrite: false,
                        variant: vj.variantTag, deliveryMode: vj.variant.mode,
                        outputWidth: nil, outputHeight: nil, targetIdentity: nil
                    ))
                }
            }

            // First inspect target files on disk for all variants of this asset.
            struct VariantInspection {
                let job: PlannedVariantJob
                let targetURL: URL?
                let target: SyncFileContents?
                let inspectError: Error?
                let samePathAsPrior: Bool
                let baselineHash: String?
                let baselineVersion: Int?
                let fastUnchanged: Bool
                let analyticalPreviewOnly: Bool
                let cachedPayload: RenderedSyncPayload?
                let needsRender: Bool
            }

            var inspections: [VariantInspection] = []
            inspections.reserveCapacity(job.variants.count)
            var variantsToRender: [PlannedDeliveryVariant] = []

            for vj in job.variants {
                if let pathError = vj.pathError {
                    inspections.append(.init(job: vj, targetURL: nil, target: nil, inspectError: pathError,
                                             samePathAsPrior: false, baselineHash: nil, baselineVersion: nil,
                                             fastUnchanged: false, analyticalPreviewOnly: false, cachedPayload: nil, needsRender: false))
                    continue
                }
                do {
                    let tURL = try targetURL(for: vj.path, createParent: false)
                    let target = try SyncFileContents.read(tURL)
                    let samePathAsPrior = vj.prior?.path == vj.path
                    let baselineHash = samePathAsPrior ? vj.prior?.hash : nil
                    let baselineVersion = samePathAsPrior ? vj.prior?.version : nil

                    if vj.variant.mode == .transformed {
                        let fastUnchanged = samePathAsPrior
                            && vj.prior?.sourceHash == contents.hash
                            && vj.prior?.transformSignature == vj.signature
                            && target != nil
                            && target?.hash == vj.prior?.hash
                        let cacheKey = CachedPayloadKey(
                            assetId: asset.id, variantKey: vj.variant.variantKey,
                            sourceSha256: contents.hash, transformSignature: vj.signature
                        )
                        let cached = cachedPayloads[cacheKey]
                        // In preview mode (keepPayload == false), skip rendering when target is absent
                        // or still matches our unmodified baseline (status is deterministically added/updated).
                        let analyticalOnly = !keepPayload && !fastUnchanged && cached == nil
                            && (target == nil || (samePathAsPrior && target?.hash == baselineHash))
                        let needsRender = !fastUnchanged && cached == nil && !analyticalOnly
                        if needsRender {
                            variantsToRender.append(vj.variant)
                        }
                        inspections.append(.init(
                            job: vj, targetURL: tURL, target: target, inspectError: nil,
                            samePathAsPrior: samePathAsPrior, baselineHash: baselineHash,
                            baselineVersion: baselineVersion, fastUnchanged: fastUnchanged,
                            analyticalPreviewOnly: analyticalOnly, cachedPayload: cached, needsRender: needsRender
                        ))
                    } else {
                        inspections.append(.init(
                            job: vj, targetURL: tURL, target: target, inspectError: nil,
                            samePathAsPrior: samePathAsPrior, baselineHash: baselineHash,
                            baselineVersion: baselineVersion, fastUnchanged: false,
                            analyticalPreviewOnly: false, cachedPayload: nil, needsRender: false
                        ))
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    inspections.append(.init(job: vj, targetURL: nil, target: nil, inspectError: error,
                                             samePathAsPrior: false, baselineHash: nil, baselineVersion: nil,
                                             fastUnchanged: false, analyticalPreviewOnly: false, cachedPayload: nil, needsRender: false))
                }
            }

            // Decode source ONCE for all transformed variants of this asset that need rendering.
            var renderedByKey: [String: RenderedSyncPayload] = [:]
            var batchRenderError: Error?
            if !variantsToRender.isEmpty {
                do {
                    renderedByKey = try SyncImageTransformer.renderVariants(
                        asset: asset, sourceURL: contents.url, variants: variantsToRender, transform: transform
                    )
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    batchRenderError = error
                }
            }

            var results: [SyncCandidate] = []
            results.reserveCapacity(inspections.count)
            for insp in inspections {
                let vj = insp.job
                do {
                    if let inspectError = insp.inspectError { throw inspectError }
                    guard let tURL = insp.targetURL else { throw ProjectSyncError.changed }

                    let expectedHash: String?
                    let outputMime: String
                    let outputWidth: Int?
                    let outputHeight: Int?
                    var payloadData: Data?

                    if vj.variant.mode == .transformed {
                        if insp.fastUnchanged, let prior = vj.prior {
                            expectedHash = prior.hash
                            outputMime = vj.variant.outputMimeType
                            let dims = SyncImageTransformer.imageDimensions(at: tURL)
                            outputWidth = dims?.width
                            outputHeight = dims?.height
                        } else if let cached = insp.cachedPayload {
                            expectedHash = cached.sha256
                            outputMime = cached.mimeType
                            outputWidth = cached.width
                            outputHeight = cached.height
                            payloadData = cached.data
                        } else if insp.analyticalPreviewOnly {
                            let dims = try SyncImageTransformer.expectedOutputDimensions(
                                asset: asset, sourceURL: contents.url, variant: vj.variant, transform: transform
                            )
                            expectedHash = nil
                            outputMime = vj.variant.outputMimeType
                            outputWidth = dims.width
                            outputHeight = dims.height
                        } else {
                            if let batchRenderError { throw batchRenderError }
                            guard let rendered = renderedByKey[vj.variant.variantKey] else { throw SyncTransformError.encodeFailed }
                            expectedHash = rendered.sha256
                            outputMime = rendered.mimeType
                            outputWidth = rendered.width
                            outputHeight = rendered.height
                            payloadData = rendered.data
                        }
                    } else {
                        expectedHash = contents.hash
                        outputMime = asset.mimeType
                        outputWidth = asset.width > 0 ? asset.width : nil
                        outputHeight = asset.height > 0 ? asset.height : nil
                    }

                    let targetVersion = insp.target.flatMap { file -> Int? in
                        if file.hash == insp.baselineHash, let delivered = insp.baselineVersion { return delivered }
                        if let expectedHash, file.hash == expectedHash { return asset.currentVersion }
                        return nil
                    }
                    let status: ProjectSyncPreview.Status
                    if let target = insp.target {
                        if let expectedHash, target.hash == expectedHash { status = .unchanged }
                        else if target.hash == insp.baselineHash { status = .updated }
                        else { status = .conflict }
                    } else {
                        status = insp.samePathAsPrior ? .updated : .added
                    }
                    var notes: [String] = []
                    if status == .conflict {
                        notes.append(insp.samePathAsPrior ? "工程文件与上次交付内容不同。" : "目标已有同名文件，且内容不同。")
                    } else if let prior = vj.prior, !insp.samePathAsPrior {
                        notes.append("交付规则或输出格式已变更，将写入新路径；旧文件（\(prior.path)）保留在工程中。")
                    }
                    if let reason = vj.variant.passthroughReason {
                        notes.append(reason)
                    }
                    let detail = notes.isEmpty ? nil : notes.joined(separator: " ")

                    results.append(.init(
                        entry: .init(
                            assetId: asset.id, name: asset.name, path: vj.path, status: status,
                            sourceSha256: contents.hash, targetSha256: insp.target?.hash,
                            deliveredSha256: vj.prior?.hash,
                            sourceVersion: asset.currentVersion, targetVersion: targetVersion,
                            deliveredVersion: vj.prior?.version, detail: detail,
                            canOverwrite: status == .conflict,
                            variant: vj.variantTag, deliveryMode: vj.variant.mode,
                            outputWidth: outputWidth, outputHeight: outputHeight,
                            targetIdentity: insp.target?.state.identity
                        ),
                        source: contents, target: insp.target, mimeType: outputMime,
                        outputHash: expectedHash, outputWidth: outputWidth, outputHeight: outputHeight,
                        renderedData: status == .unchanged ? nil : payloadData,
                        transformSignature: vj.signature
                    ))
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    results.append(.init(entry: .init(
                        assetId: asset.id, name: asset.name, path: vj.path, status: .conflict,
                        sourceSha256: contents.hash, targetSha256: nil, deliveredSha256: vj.prior?.hash,
                        sourceVersion: asset.currentVersion, targetVersion: nil, deliveredVersion: vj.prior?.version,
                        detail: error.localizedDescription, canOverwrite: false,
                        variant: vj.variantTag, deliveryMode: vj.variant.mode,
                        outputWidth: nil, outputHeight: nil, targetIdentity: nil
                    )))
                }
            }
            return results
        }

        var output: [SyncCandidate] = []
        if assetJobs.count <= 1 {
            for job in assetJobs {
                try Task.checkCancellation()
                output.append(contentsOf: try evaluateAssetJob(job))
            }
        } else {
            let isHeavyHardwareCodec = transform.imageFormat == .avif || transform.imageFormat == .heic
            let hasHeavyTransform = assetJobs.contains { job in
                guard job.variants.contains(where: { $0.variant.mode == .transformed }) else { return false }
                if isHeavyHardwareCodec { return true }
                let asset = job.prep.asset
                return AssetImageIO.isHeavyMedia(mime: asset.mimeType, fileSize: asset.size,
                                                 maxDimension: max(asset.width, asset.height))
            }
            let workerCount = AssetImageIO.recommendedDecodeConcurrency(
                itemCount: assetJobs.count,
                hasLargeMedia: keepPayload && hasHeavyTransform
            )
            let nextIdx = OSAllocatedUnfairLock<Int>(initialState: 0)
            let assetResults = OSAllocatedUnfairLock<[[SyncCandidate]?]>(initialState: Array(repeating: nil, count: assetJobs.count))
            let cancelledFlag = OSAllocatedUnfairLock<Bool>(initialState: false)
            DispatchQueue.concurrentPerform(iterations: workerCount) { _ in
                while true {
                    if cancelledFlag.withLock({ $0 }) || Task.isCancelled {
                        cancelledFlag.withLock { $0 = true }
                        return
                    }
                    let idx = nextIdx.withLock { i -> Int in
                        let cur = i; i += 1; return cur
                    }
                    guard idx < assetJobs.count else { return }
                    autoreleasepool {
                        do {
                            let evaluated = try evaluateAssetJob(assetJobs[idx])
                            assetResults.withLock { $0[idx] = evaluated }
                        } catch is CancellationError {
                            cancelledFlag.withLock { $0 = true }
                        } catch {
                            // evaluateAssetJob catches all per-variant non-cancellation errors internally.
                        }
                    }
                    if cancelledFlag.withLock({ $0 }) { return }
                }
            }
            if cancelledFlag.withLock({ $0 }) || Task.isCancelled { throw CancellationError() }
            let flattened = assetResults.withLock { $0 }
            output.reserveCapacity(flattened.reduce(0) { $0 + ($1?.count ?? 0) })
            for list in flattened {
                if let list { output.append(contentsOf: list) }
            }
        }
        return output + removed
    }

    func targetURL(for path: String, createParent: Bool) throws -> URL {
        try checkRoot()
        let components = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !path.isEmpty, components.count >= 1, let name = components.last else { throw MutationError.unsafeDirectory }
        try checkPath(components)
        let folders = Array(components.dropLast())
        if folders.isEmpty { return root.appendingPathComponent(name) }
        if createParent { return try makeDeliveryDirectory(folders, in: root).appendingPathComponent(name) }
        var parent = root
        for component in folders {
            parent.appendPathComponent(component, isDirectory: true)
            if try statIfPresent(parent) != nil { try requireDirectory(parent, create: false) }
        }
        return parent.appendingPathComponent(name)
    }

    func deliver(_ candidate: SyncCandidate, stagingPool: SyncStagingPool) throws -> DeliveredSyncFile {
        let entry = candidate.entry
        guard let source = candidate.source, let mimeType = candidate.mimeType,
              let expectedHash = candidate.outputHash else { throw ProjectSyncError.changed }
        let target = try targetURL(for: entry.path, createParent: entry.status != .unchanged)
        guard try source.state.matches(source.url), try matchesTarget(candidate.target, at: target) else {
            throw ProjectSyncError.changed
        }
        let state: FileState
        if entry.status == .unchanged, let existing = candidate.target {
            state = existing.state
        } else if entry.deliveryMode == .transformed {
            guard let payload = candidate.renderedData else { throw ProjectSyncError.changed }
            state = try stageAndPublish(expectedHash: expectedHash, source: source, to: target,
                                        expected: candidate.target, path: entry.path,
                                        stagingPool: stagingPool) { staged in
                try payload.write(to: staged, options: .withoutOverwriting)
                guard let info = try statIfPresent(staged), isType(info, S_IFREG),
                      info.st_size == Int64(payload.count) else { throw ProjectSyncError.changed }
                return SyncFileContents(url: staged, state: FileState(info), hash: expectedHash)
            }
        } else {
            state = try stageAndPublish(expectedHash: source.hash, source: source, to: target,
                                        expected: candidate.target, path: entry.path,
                                        stagingPool: stagingPool) { staged in
                _ = try cloneOrCopyWithHashCheck(source.url, to: staged, expectedHash: source.hash, ensureWritable: true)
                guard let info = try statIfPresent(staged), isType(info, S_IFREG),
                      info.st_size == source.state.size,
                      try source.state.matches(source.url) else { throw ProjectSyncError.changed }
                return SyncFileContents(url: staged, state: FileState(info), hash: source.hash)
            }
        }
        let resource = ProjectSyncResult.Resource(
            assetId: entry.assetId,
            name: entry.name,
            path: entry.path,
            mimeType: mimeType,
            sha256: expectedHash,
            version: entry.sourceVersion,
            sourceSha256: entry.deliveryMode == .transformed ? source.hash : nil,
            width: candidate.outputWidth,
            height: candidate.outputHeight,
            variant: entry.variant
        )
        return DeliveredSyncFile(resource: resource, url: target, state: state, source: source)
    }

    func stageAndPublish(expectedHash: String, source: SyncFileContents, to target: URL,
                         expected: SyncFileContents?, path: String,
                         stagingPool: SyncStagingPool,
                         writeStaged: (URL) throws -> SyncFileContents) throws -> FileState {
        let parent = target.deletingLastPathComponent()
        let scratch = try stagingPool.scratchDirectory(for: parent)
        let staged = scratch.appendingPathComponent("\(newIdentifier())-\(target.lastPathComponent)")
        var retainStaged = false
        defer { if !retainStaged { try? removeStagedFile(staged) } }
        let stagedContents = try writeStaged(staged)
        guard stagedContents.hash == expectedHash,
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
                if (try? stagedContents.state.revalidateSource(target, hash: expectedHash, verifyHash: true)) != nil,
                   renamex_np(staged.path, target.path, UInt32(RENAME_SWAP)) == 0 {
                    throw ProjectSyncError.changed
                }
                retainStaged = true
                stagingPool.retain(for: parent)
                throw ProjectSyncError.retained(staged)
            }
        } else if renamex_np(staged.path, target.path, UInt32(RENAME_EXCL)) != 0 {
            let code = errno
            if code == EEXIST { throw ProjectSyncError.changed }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        guard let published = try stagedContents.state.revalidateSource(target, hash: expectedHash) else {
            throw ProjectSyncError.changed
        }
        return published
    }
}

private final class SyncStagingPool: @unchecked Sendable {
    private struct Slot {
        let temporary: URL
        let canonical: URL
        var retain = false
    }

    private let state = OSAllocatedUnfairLock<[String: Slot]>(initialState: [:])

    func scratchDirectory(for parent: URL) throws -> URL {
        let key = parent.path
        if let existing = state.withLock({ $0[key]?.canonical }) {
            return existing
        }
        let temporary = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                    appropriateFor: parent, create: true)
        guard let canonical = canonicalFileURL(temporary) else {
            try? FileManager.default.removeItem(at: temporary)
            throw MutationError.unsafeDirectory
        }
        let winner: URL? = state.withLock { map in
            if let existing = map[key] {
                return existing.canonical
            }
            map[key] = Slot(temporary: temporary, canonical: canonical)
            return nil
        }
        if let winner {
            try? FileManager.default.removeItem(at: temporary)
            return winner
        }
        return canonical
    }

    func retain(for parent: URL) {
        state.withLock { $0[parent.path]?.retain = true }
    }

    func cleanup() {
        let slots = state.withLock { map -> [Slot] in
            let all = Array(map.values)
            map.removeAll()
            return all
        }
        for slot in slots where !slot.retain {
            try? FileManager.default.removeItem(at: slot.temporary)
        }
    }
}

private func matchesTarget(_ expected: SyncFileContents?, at url: URL) throws -> Bool {
    if let expected { return try expected.state.matches(url) }
    return try statIfPresent(url) == nil
}

private func nextPath(folder: String, name: String, naming: ProjectSyncNaming,
                      variantSuffix: String = "", usedPaths: inout Set<String>) throws -> String {
    for number in 0..<10_000 {
        let numbered = numberedSyncFilename(name, number: number, naming: naming, variantSuffix: variantSuffix)
        let path = folder.isEmpty ? numbered : folder + "/" + numbered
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
