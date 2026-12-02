import Foundation
import GRDB

public struct VersionStorageSummary: Equatable, Sendable {
    public let versionedAssets: Int
    public let totalVersions: Int
    public let historyVersions: Int
    public let uniqueObjects: Int
    public let totalBytes: Int64
    public let currentBytes: Int64
    public let reclaimableBytes: Int64
}

public struct VersionCleanupPolicy: Codable, Equatable, Sendable {
    public var keepLatest: Int?
    public var olderThanDays: Int?

    public init(keepLatest: Int? = nil, olderThanDays: Int? = nil) {
        self.keepLatest = keepLatest
        self.olderThanDays = olderThanDays
    }

    public var isEmpty: Bool {
        normalized().keepLatest == nil && normalized().olderThanDays == nil
    }

    public func normalized() -> VersionCleanupPolicy {
        VersionCleanupPolicy(
            keepLatest: keepLatest.flatMap { $0 >= 1 ? $0 : nil },
            olderThanDays: olderThanDays.flatMap { $0 >= 1 ? $0 : nil }
        )
    }
}

public struct VersionCleanupPreview: Equatable, Sendable {
    public let policy: VersionCleanupPolicy
    public let assetID: String?
    public let affectedAssets: Int
    public let removedVersions: Int
    public let reclaimedObjects: Int
    public let reclaimedBytes: Int64

    public init(policy: VersionCleanupPolicy, assetID: String?, affectedAssets: Int,
                removedVersions: Int, reclaimedObjects: Int, reclaimedBytes: Int64) {
        self.policy = policy
        self.assetID = assetID
        self.affectedAssets = affectedAssets
        self.removedVersions = removedVersions
        self.reclaimedObjects = reclaimedObjects
        self.reclaimedBytes = reclaimedBytes
    }
}

public struct VersionCleanupResult: Equatable, Sendable {
    public let affectedAssets: Int
    public let removedVersions: Int
    public let reclaimedObjects: Int
    public let reclaimedBytes: Int64
}

extension LibraryStore {
    public static func versionStorageSummary(for assetID: String? = nil, in location: URL) throws -> VersionStorageSummary {
        let index = try existingIndex(location)
        return try reader(index).read { db in
            guard try !OriginalUpdate.needsRecovery(in: db), try !VersionStorage.needsRecovery(in: db) else {
                throw OriginalUpdateError.recoveryRequired(index)
            }
            let histories = try VersionStorage.allHistories(for: assetID, db: db)
            return summarizeVersionHistories(histories)
        }
    }

    public static func previewVersionCleanup(_ policy: VersionCleanupPolicy, for assetID: String? = nil,
                                             in location: URL, now: Date = Date()) throws -> VersionCleanupPreview {
        let clean = policy.normalized()
        let index = try existingIndex(location)
        return try reader(index).read { db in
            guard try !OriginalUpdate.needsRecovery(in: db), try !VersionStorage.needsRecovery(in: db) else {
                throw OriginalUpdateError.recoveryRequired(index)
            }
            let histories = try VersionStorage.allHistories(for: assetID, db: db)
            let plan = planVersionCleanup(histories, policy: clean, nowMS: Int64(now.timeIntervalSince1970 * 1000))
            return VersionCleanupPreview(
                policy: clean,
                assetID: assetID,
                affectedAssets: plan.affectedAssets,
                removedVersions: plan.removedVersions,
                reclaimedObjects: plan.reclaimedObjects,
                reclaimedBytes: plan.reclaimedBytes
            )
        }
    }

    public static func cleanupVersions(_ policy: VersionCleanupPolicy, for assetID: String? = nil,
                                       in location: URL, now: Date = Date()) throws -> VersionCleanupResult {
        let clean = policy.normalized()
        guard !clean.isEmpty else {
            return VersionCleanupResult(affectedAssets: 0, removedVersions: 0, reclaimedObjects: 0, reclaimedBytes: 0)
        }
        return try withWritableIndex(location, mirror: false) { index, queue in
            let plan = try queue.write { db -> VersionCleanupPlan in
                guard try !OriginalUpdate.needsRecovery(in: db), try !VersionStorage.needsRecovery(in: db) else {
                    throw OriginalUpdateError.recoveryRequired(index)
                }
                let histories = try VersionStorage.allHistories(for: assetID, db: db)
                let computed = planVersionCleanup(histories, policy: clean, nowMS: Int64(now.timeIntervalSince1970 * 1000))
                for item in computed.removals {
                    for number in item.removedNumbers {
                        try db.execute(sql: "DELETE FROM asset_versions WHERE asset_id = ? AND version = ?",
                                       arguments: [item.assetID, number])
                    }
                }
                return computed
            }
            if !plan.removals.isEmpty {
                try VersionStorage.recover(in: queue, index: index, assetID: assetID)
            }
            return VersionCleanupResult(
                affectedAssets: plan.affectedAssets,
                removedVersions: plan.removedVersions,
                reclaimedObjects: plan.reclaimedObjects,
                reclaimedBytes: plan.reclaimedBytes
            )
        }
    }
}

private struct VersionCleanupPlan {
    struct AssetRemoval {
        let assetID: String
        let removedNumbers: [Int]
    }

    let removals: [AssetRemoval]
    let affectedAssets: Int
    let removedVersions: Int
    let reclaimedObjects: Int
    let reclaimedBytes: Int64
}

private extension VersionStorage {
    static func allHistories(for assetID: String?, db: Database) throws -> [AssetVersionHistory] {
        guard try db.tableExists("asset_versions") else { return [] }
        let assetRows = try Row.fetchAll(db, sql: """
            SELECT id, current_version FROM assets
            WHERE storage_mode = 'managed' AND current_version IS NOT NULL AND (? IS NULL OR id = ?)
            ORDER BY id
            """, arguments: [assetID, assetID])
        guard !assetRows.isEmpty else { return [] }

        let versionRows = try Row.fetchAll(db, sql: """
            SELECT * FROM asset_versions
            WHERE (? IS NULL OR asset_id = ?)
            ORDER BY asset_id, version
            """, arguments: [assetID, assetID])
        var grouped: [String: [AssetVersion]] = [:]
        for row in versionRows {
            let id: String = row["asset_id"]
            grouped[id, default: []].append(AssetVersion(row: row))
        }

        return assetRows.compactMap { row -> AssetVersionHistory? in
            let id: String = row["id"]
            guard let current: Int = row["current_version"], let versions = grouped[id], !versions.isEmpty else {
                return nil
            }
            return AssetVersionHistory(assetID: id, current: current, versions: versions)
        }
    }
}

private func summarizeVersionHistories(_ histories: [AssetVersionHistory]) -> VersionStorageSummary {
    var versionedAssets = 0
    var totalVersions = 0
    var historyVersions = 0
    var uniqueObjects = 0
    var totalBytes: Int64 = 0
    var currentBytes: Int64 = 0
    var reclaimableBytes: Int64 = 0

    for history in histories where !history.versions.isEmpty {
        versionedAssets += 1
        totalVersions += history.versions.count
        let current = history.versions.first { $0.number == history.current }
        historyVersions += history.versions.filter { $0.number != history.current }.count

        var objects: [String: Int64] = [:]
        for version in history.versions {
            objects[version.objectPath] = max(objects[version.objectPath] ?? 0, version.size)
        }
        uniqueObjects += objects.count
        for (path, size) in objects {
            totalBytes += size
            if path == current?.objectPath {
                currentBytes += size
            } else {
                reclaimableBytes += size
            }
        }
    }

    return VersionStorageSummary(
        versionedAssets: versionedAssets,
        totalVersions: totalVersions,
        historyVersions: historyVersions,
        uniqueObjects: uniqueObjects,
        totalBytes: totalBytes,
        currentBytes: currentBytes,
        reclaimableBytes: reclaimableBytes
    )
}

private func planVersionCleanup(_ histories: [AssetVersionHistory], policy: VersionCleanupPolicy,
                                nowMS: Int64) -> VersionCleanupPlan {
    guard !policy.isEmpty else {
        return VersionCleanupPlan(removals: [], affectedAssets: 0, removedVersions: 0, reclaimedObjects: 0, reclaimedBytes: 0)
    }
    let cutoffMS: Int64? = policy.olderThanDays.map { nowMS - Int64($0) * 86_400_000 }
    var removals: [VersionCleanupPlan.AssetRemoval] = []
    var removedVersions = 0
    var reclaimedObjects = 0
    var reclaimedBytes: Int64 = 0

    for history in histories {
        let sorted = history.versions.sorted { $0.number < $1.number }
        let nonCurrent = sorted.filter { $0.number != history.current }
        guard !nonCurrent.isEmpty else { continue }

        var toRemove: Set<Int> = []
        if let keepLatest = policy.keepLatest {
            let allowedOthers = max(0, keepLatest - 1)
            if nonCurrent.count > allowedOthers {
                for version in nonCurrent.dropLast(allowedOthers) {
                    toRemove.insert(version.number)
                }
            }
        }
        if let cutoffMS {
            for version in nonCurrent where version.createdAt < cutoffMS {
                toRemove.insert(version.number)
            }
        }
        guard !toRemove.isEmpty else { continue }

        let keptPaths = Set(sorted.filter { !toRemove.contains($0.number) }.map(\.objectPath))
        var droppedObjects: [String: Int64] = [:]
        for version in sorted where !keptPaths.contains(version.objectPath) {
            droppedObjects[version.objectPath] = max(droppedObjects[version.objectPath] ?? 0, version.size)
        }

        removals.append(.init(assetID: history.assetID, removedNumbers: toRemove.sorted()))
        removedVersions += toRemove.count
        reclaimedObjects += droppedObjects.count
        reclaimedBytes += droppedObjects.values.reduce(0, +)
    }

    return VersionCleanupPlan(
        removals: removals,
        affectedAssets: removals.count,
        removedVersions: removedVersions,
        reclaimedObjects: reclaimedObjects,
        reclaimedBytes: reclaimedBytes
    )
}
