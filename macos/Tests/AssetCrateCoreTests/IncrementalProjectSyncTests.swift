@testable import AssetCrateCore
import Darwin
import Foundation
import GRDB
import ImageIO
import UniformTypeIdentifiers
import XCTest
import zlib

final class IncrementalProjectSyncTests: XCTestCase {
    func testPreviewAndRepeatDeliveryKeepPathsAndScopeRecords() async throws {
        let fixture = try await makeFixture()
        let request = fixture.request(manifest: .json)
        let requestCategory = fixture.request(category: fixture.parent)
        let preview = try LibraryStore.previewProjectSync(request, in: fixture.index)
        XCTAssertEqual(preview.entries.map(\.status), [.added, .added])
        XCTAssertFalse(preview.hasDeliveryRecords)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.destination.path), [])
        XCTAssertNil(try LibraryStore.projectSyncPreference(projectId: fixture.project, categoryId: nil, in: fixture.index))

        let initial = try LibraryStore.applyProjectSync(preview, overwriting: [], in: fixture.index)
        XCTAssertEqual(initial.added, 2, initial.problems.joined(separator: "\n"))
        XCTAssertTrue(initial.problems.isEmpty)
        let paths = Dictionary(uniqueKeysWithValues: initial.resources.map { ($0.assetId, $0.path) })
        let firstPath = try XCTUnwrap(paths[fixture.first.id])
        let secondPath = try XCTUnwrap(paths[fixture.second.id])
        XCTAssertEqual(firstPath, "Game/Art/UI/hero.png")
        let firstTarget = fixture.destination.appendingPathComponent(firstPath)
        let secondTarget = fixture.destination.appendingPathComponent(secondPath)
        let priorSecondIdentity = try XCTUnwrap(statIfPresent(secondTarget)).st_ino
        let preference = try XCTUnwrap(LibraryStore.projectSyncPreference(projectId: fixture.project, categoryId: nil, in: fixture.index))
        XCTAssertEqual(preference.destination, fixture.destination.path)
        XCTAssertEqual(preference.manifest, .json)

        let repeated = try LibraryStore.syncProjectIncrementally(request, in: fixture.index)
        XCTAssertEqual(repeated.unchanged, 2)
        XCTAssertEqual(repeated.added, 0)
        XCTAssertEqual(try XCTUnwrap(statIfPresent(secondTarget)).st_ino, priorSecondIdentity)
        XCTAssertEqual(try LibraryStore.syncProjectIncrementally(requestCategory, in: fixture.index).unchanged, 2)

        let revised = try png("revision.png", width: 52, in: fixture.root)
        _ = try await LibraryStore.updateOriginal(fixture.first.id, input: revised, in: fixture.index) { backup in
            try FileManager.default.removeItem(at: backup)
        }
        try LibraryStore.renameAsset(fixture.first.id, to: "hero-redrawn", in: fixture.index)
        let nextCategory = try category("Revised", project: fixture.project, in: fixture.index)
        try LibraryStore.changeProject(.assign(assets: [fixture.first.id], to: [ProjectPlacement(fixture.project, nextCategory)]),
                                       in: fixture.index)
        let changed = try LibraryStore.previewProjectSync(request, in: fixture.index)
        let entry = try XCTUnwrap(changed.entries.first { $0.id == fixture.first.id })
        XCTAssertEqual(entry.path, firstPath)
        XCTAssertEqual(entry.status, .updated)
        let applied = try LibraryStore.applyProjectSync(changed, overwriting: [], in: fixture.index)
        XCTAssertEqual(applied.updated, 1, applied.problems.joined(separator: "\n"))
        XCTAssertEqual(applied.unchanged, 1)
        XCTAssertEqual(try Data(contentsOf: firstTarget), try Data(contentsOf: revised))
        XCTAssertEqual(try XCTUnwrap(statIfPresent(secondTarget)).st_ino, priorSecondIdentity)

        try FileManager.default.removeItem(at: secondTarget)
        let repaired = try LibraryStore.syncProjectIncrementally(request, in: fixture.index)
        XCTAssertEqual(repaired.updated, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: secondTarget.path))

        let alternate = try makeDirectory("alternate", in: fixture.root)
        XCTAssertFalse(try LibraryStore.previewProjectSync(fixture.request(destination: alternate), in: fixture.index).hasDeliveryRecords)
        XCTAssertEqual(try LibraryStore.resetProjectSync(request, in: fixture.index), 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: firstTarget.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.destination.appendingPathComponent("Game/assetcrate-assets.json").path))
        XCTAssertEqual(try LibraryStore.projectSyncPreference(projectId: fixture.project, categoryId: nil, in: fixture.index)?.manifest, .json)
        let afterReset = try LibraryStore.previewProjectSync(request, in: fixture.index)
        XCTAssertEqual(afterReset.entries.first { $0.id == fixture.first.id }?.path, "Game/Revised/hero-redrawn.png")
        XCTAssertTrue(try LibraryStore.previewProjectSync(requestCategory, in: fixture.index).hasDeliveryRecords)
        XCTAssertEqual(try LibraryStore.syncProjectIncrementally(request, in: fixture.index).added, 1)

        let rebuilt = fixture.root.appendingPathComponent("recovered.sqlite")
        let vault = try LibraryStore.open(fixture.index).vaultURL
        let recovery = try await LibraryStore.rebuildIndex(from: vault, to: rebuilt)
        XCTAssertTrue(recovery.problems.isEmpty)
        let rebuiltPreview = try LibraryStore.previewProjectSync(request, in: rebuilt)
        XCTAssertFalse(rebuiltPreview.hasDeliveryRecords)
        XCTAssertEqual(rebuiltPreview.entries.map(\.status), [.unchanged, .unchanged])
        XCTAssertEqual(try LibraryStore.syncProjectIncrementally(request, in: rebuilt).unchanged, 2)
    }

    func testConflictsPreserveUnselectedChangedAndUnsafeTargets() async throws {
        let fixture = try await makeFixture()
        let request = fixture.request()
        let planned = try LibraryStore.previewProjectSync(request, in: fixture.index)
        let paths = Dictionary(uniqueKeysWithValues: planned.entries.map { ($0.id, fixture.destination.appendingPathComponent($0.path)) })
        let first = try XCTUnwrap(paths[fixture.first.id])
        let second = try XCTUnwrap(paths[fixture.second.id])
        try FileManager.default.createDirectory(at: first.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("engineering hero".utf8).write(to: first)
        try Data("engineering icon".utf8).write(to: second)
        let skipped = try LibraryStore.syncProjectIncrementally(request, in: fixture.index)
        XCTAssertEqual(skipped.skipped, 2)
        XCTAssertFalse(try LibraryStore.previewProjectSync(request, in: fixture.index).hasDeliveryRecords)

        let preview = try LibraryStore.previewProjectSync(request, in: fixture.index)
        XCTAssertTrue(preview.entries.allSatisfy { $0.status == .conflict && $0.canOverwrite })
        try Data("new engineering edit".utf8).write(to: first, options: .atomic)
        let stale = try LibraryStore.applyProjectSync(preview, overwriting: [fixture.first.id], in: fixture.index)
        XCTAssertEqual(stale.skipped, 2)
        XCTAssertEqual(try String(contentsOf: first, encoding: .utf8), "new engineering edit")
        let fresh = try LibraryStore.previewProjectSync(request, in: fixture.index)
        let applied = try LibraryStore.applyProjectSync(fresh, overwriting: [fixture.first.id], in: fixture.index)
        XCTAssertEqual(applied.updated, 1, applied.problems.joined(separator: "\n"))
        XCTAssertEqual(applied.skipped, 1)
        XCTAssertEqual(try sha256(first), fixture.first.contentHash)
        XCTAssertEqual(try String(contentsOf: second, encoding: .utf8), "engineering icon")

        try Data("local change after delivery".utf8).write(to: first)
        var check = try LibraryStore.previewProjectSync(request, in: fixture.index)
        XCTAssertEqual(check.entries.first { $0.id == fixture.first.id }?.status, .conflict)
        try FileManager.default.removeItem(at: second)
        let outside = fixture.root.appendingPathComponent("outside.png")
        try Data("outside file".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: second, withDestinationURL: outside)
        let live = try LibraryStore.open(fixture.index)
        let original = try XCTUnwrap(live.originalURL(for: fixture.first))
        try Data(contentsOf: png("external.png", width: 72, in: fixture.root)).write(to: original)
        check = try LibraryStore.previewProjectSync(request, in: fixture.index)
        XCTAssertTrue(check.entries.allSatisfy { $0.status == .conflict })
        let firstEntry = try XCTUnwrap(check.entries.first { $0.id == fixture.first.id })
        XCTAssertTrue(firstEntry.canOverwrite)
        XCTAssertEqual(firstEntry.sourceVersion, 1)
        XCTAssertEqual(firstEntry.sourceSha256, fixture.first.contentHash)
        XCTAssertFalse(try XCTUnwrap(check.entries.first { $0.id == fixture.second.id }).canOverwrite)
        XCTAssertEqual(try LibraryStore.syncProjectIncrementally(request, in: fixture.index).skipped, 2)
        XCTAssertEqual(try String(contentsOf: outside, encoding: .utf8), "outside file")

        try withProjectSyncDestination(fixture.destination) { _ in
            XCTAssertThrowsError(try LibraryStore.syncProjectIncrementally(request, in: fixture.index)) { error in
                guard case ProjectSyncError.busy = error else { return XCTFail("Unexpected error: \(error)") }
            }
        }
    }

    func testRetriesRecordingFailureAndDropsRemovedAssetsFromEveryManifest() async throws {
        let fixture = try await makeFixture()
        let categoryRequest = fixture.request(category: fixture.parent, manifest: .json)
        _ = try LibraryStore.resetProjectSync(categoryRequest, in: fixture.index)
        let queue = try DatabaseQueue(path: fixture.index.path)
        try await queue.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fail_first_delivery BEFORE INSERT ON assetcrate_sync_deliveries
                WHEN NEW.asset_id = '\(fixture.first.id)'
                BEGIN SELECT RAISE(ABORT, 'interrupted before recording'); END
                """)
        }
        let partial = try LibraryStore.syncProjectIncrementally(categoryRequest, in: fixture.index)
        XCTAssertEqual(partial.added, 1)
        XCTAssertEqual(partial.skipped, 1)
        XCTAssertTrue(partial.problems.contains { $0.contains("interrupted before recording") })
        let first = fixture.destination.appendingPathComponent("Game/Art/UI/hero.png")
        XCTAssertEqual(try sha256(first), fixture.first.contentHash)
        try await queue.write { db in try db.execute(sql: "DROP TRIGGER fail_first_delivery") }
        try queue.close()
        XCTAssertEqual(try LibraryStore.syncProjectIncrementally(categoryRequest, in: fixture.index).unchanged, 2)

        for format in ResourceManifestFormat.allCases {
            let full = try LibraryStore.syncProjectIncrementally(fixture.request(category: fixture.parent, manifest: format), in: fixture.index)
            let manifest = fixture.destination.appendingPathComponent(try XCTUnwrap(full.manifestPath))
            XCTAssertTrue(try String(contentsOf: manifest, encoding: .utf8).contains(fixture.first.id))
        }
        try LibraryStore.changeProject(.assign(assets: [fixture.first.id], to: [ProjectPlacement(fixture.project)]), in: fixture.index)
        let preview = try LibraryStore.previewProjectSync(categoryRequest, in: fixture.index)
        XCTAssertEqual(preview.entries.first { $0.id == fixture.first.id }?.status, .removed)
        let oldManifest = fixture.destination.appendingPathComponent("Game/Art/assetcrate-assets.json")
        let oldManifestBytes = try Data(contentsOf: oldManifest)
        let manifestDirectory = oldManifest.deletingLastPathComponent()
        do {
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: manifestDirectory.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: manifestDirectory.path) }
            if access(manifestDirectory.path, W_OK) != 0 {
                let failedManifest = try LibraryStore.syncProjectIncrementally(categoryRequest, in: fixture.index)
                XCTAssertNil(failedManifest.manifestPath)
                XCTAssertTrue(failedManifest.problems.contains { $0.hasPrefix("资源清单") })
                XCTAssertEqual(try Data(contentsOf: oldManifest), oldManifestBytes)
            }
        }
        for format in ResourceManifestFormat.allCases {
            let result = try LibraryStore.syncProjectIncrementally(fixture.request(category: fixture.parent, manifest: format), in: fixture.index)
            let manifest = fixture.destination.appendingPathComponent(try XCTUnwrap(result.manifestPath))
            let contents = try String(contentsOf: manifest, encoding: .utf8)
            XCTAssertEqual(result.removed, 1)
            XCTAssertEqual(result.resources.map(\.assetId), [fixture.second.id])
            XCTAssertFalse(contents.contains(fixture.first.id))
            XCTAssertTrue(contents.contains(fixture.second.id))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))

        let readonly = try makeDirectory("readonly", in: fixture.root)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: readonly.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: readonly.path) }
        if access(readonly.path, W_OK) != 0 {
            let result = try LibraryStore.syncProjectIncrementally(fixture.request(destination: readonly, manifest: .json), in: fixture.index)
            XCTAssertEqual(result.skipped, 2)
            XCTAssertNil(result.manifestPath)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: readonly.path), [])
        }
    }

    func testMissingRemovedDeliveryReleasesNameInTheSameSync() async throws {
        let fixture = try await makeFixture()
        let request = fixture.request(category: fixture.parent)
        XCTAssertEqual(try LibraryStore.syncProjectIncrementally(request, in: fixture.index).added, 2)
        try LibraryStore.changeProject(.assign(assets: [fixture.first.id], to: [ProjectPlacement(fixture.project)]), in: fixture.index)
        let incoming = try makeDirectory("incoming", in: fixture.root)
        let replacement = try png("hero.png", width: 48, in: incoming)
        let imported = try await LibraryStore.importFiles([replacement], into: fixture.index,
                                                          scope: .category(fixture.project, fixture.child))
        XCTAssertEqual(imported.imported, 1)

        let oldPath = "Game/Art/UI/hero.png"
        let oldTarget = fixture.destination.appendingPathComponent(oldPath)
        let occupied = try LibraryStore.previewProjectSync(request, in: fixture.index)
        let incomingID = try XCTUnwrap(occupied.entries.first { $0.status == .added }?.id)
        XCTAssertEqual(occupied.entries.first { $0.id == incomingID }?.path, "Game/Art/UI/hero (1).png")

        try FileManager.default.removeItem(at: oldTarget)
        let missing = try LibraryStore.previewProjectSync(request, in: fixture.index)
        XCTAssertEqual(missing.entries.first { $0.id == incomingID }?.path, oldPath)
        XCTAssertEqual(missing.entries.first { $0.id == fixture.first.id }?.status, .removed)
        try Data("recreated engineering file".utf8).write(to: oldTarget)
        let stale = try LibraryStore.applyProjectSync(missing, overwriting: [], in: fixture.index)
        XCTAssertEqual(stale.skipped, 2)
        XCTAssertEqual(try String(contentsOf: oldTarget, encoding: .utf8), "recreated engineering file")
        XCTAssertTrue(try LibraryStore.previewProjectSync(request, in: fixture.index).entries.contains { $0.id == fixture.first.id })

        try FileManager.default.removeItem(at: oldTarget)
        let fresh = try LibraryStore.previewProjectSync(request, in: fixture.index)
        let applied = try LibraryStore.applyProjectSync(fresh, overwriting: [], in: fixture.index)
        XCTAssertEqual(applied.removed, 1)
        XCTAssertEqual(applied.added, 1, applied.problems.joined(separator: "\n"))
        XCTAssertEqual(try sha256(oldTarget), try sha256(replacement))
        let repeated = try LibraryStore.previewProjectSync(request, in: fixture.index)
        XCTAssertEqual(repeated.entries.map(\.status), [.unchanged, .unchanged])
        XCTAssertEqual(repeated.entries.first { $0.id == incomingID }?.path, oldPath)
    }

    func testClearingReviewedRemovedDeliveryKeepsFilesAndOtherScopes() async throws {
        let fixture = try await makeFixture()
        let request = fixture.request(category: fixture.parent, manifest: .json)
        let projectRequest = fixture.request()
        _ = try LibraryStore.syncProjectIncrementally(request, in: fixture.index)
        _ = try LibraryStore.syncProjectIncrementally(projectRequest, in: fixture.index)
        let target = fixture.destination.appendingPathComponent("Game/Art/UI/hero.png")
        let manifest = fixture.destination.appendingPathComponent("Game/Art/assetcrate-assets.json")
        let oldManifest = try Data(contentsOf: manifest)

        try LibraryStore.changeProject(.assign(assets: [fixture.first.id], to: [ProjectPlacement(fixture.project)]), in: fixture.index)
        let removed = try LibraryStore.previewProjectSync(request, in: fixture.index)
        XCTAssertEqual(removed.entries.first { $0.id == fixture.first.id }?.status, .removed)
        try LibraryStore.changeProject(.assign(assets: [fixture.first.id], to: [ProjectPlacement(fixture.project, fixture.child)]),
                                       in: fixture.index)
        XCTAssertEqual(try LibraryStore.clearRemovedProjectSyncRecords(removed, in: fixture.index), 0)

        try LibraryStore.changeProject(.assign(assets: [fixture.first.id], to: [ProjectPlacement(fixture.project)]), in: fixture.index)
        let fresh = try LibraryStore.previewProjectSync(request, in: fixture.index)
        XCTAssertEqual(try LibraryStore.clearRemovedProjectSyncRecords(fresh, in: fixture.index), 1)
        XCTAssertEqual(try sha256(target), fixture.first.contentHash)
        XCTAssertEqual(try Data(contentsOf: manifest), oldManifest)
        XCTAssertEqual(try LibraryStore.previewProjectSync(request, in: fixture.index).entries.map(\.id), [fixture.second.id])
        XCTAssertEqual(try LibraryStore.previewProjectSync(projectRequest, in: fixture.index)
            .entries.first { $0.id == fixture.first.id }?.path, "Game/Art/UI/hero.png")
    }

    func testRememberingSuccessfulPreviewWritesOnlyScopedPreferences() async throws {
        let fixture = try await makeFixture()
        let request = fixture.request(category: fixture.parent, manifest: .swift)
        let preview = try LibraryStore.previewProjectSync(request, in: fixture.index)
        try LibraryStore.rememberProjectSyncPreference(preview, in: fixture.index)
        let preference = try LibraryStore.projectSyncPreference(projectId: fixture.project, categoryId: fixture.parent, in: fixture.index)
        XCTAssertEqual(preference?.destination, fixture.destination.path)
        XCTAssertEqual(preference?.manifest, .swift)
        XCTAssertNil(try LibraryStore.projectSyncPreference(projectId: fixture.project, categoryId: nil, in: fixture.index))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.destination.path), [])
        XCTAssertFalse(try LibraryStore.previewProjectSync(request, in: fixture.index).hasDeliveryRecords)

        let noManifest = try LibraryStore.previewProjectSync(fixture.request(category: fixture.parent), in: fixture.index)
        try LibraryStore.rememberProjectSyncPreference(noManifest, in: fixture.index)
        XCTAssertNil(try LibraryStore.projectSyncPreference(projectId: fixture.project, categoryId: fixture.parent, in: fixture.index)?.manifest)
    }

    func testMultipleTargetsIsolateDeliveriesAndRuleExclusionUpdatesManifests() async throws {
        let fixture = try await makeFixture()
        let draftFile = try png("draft.png", width: 20, in: fixture.root)
        let bannerFile = try jpeg("banner.jpeg", width: 36, in: fixture.root)
        let audioFile = try wav("click.wav", in: fixture.root)
        let extra = try await LibraryStore.importFiles([draftFile, bannerFile, audioFile], into: fixture.index,
                                                       scope: .category(fixture.project, fixture.child))
        XCTAssertEqual(extra.imported, 3)

        let assets = try LibraryStore.open(fixture.index).assets
        let draft = try XCTUnwrap(assets.first { $0.name == "draft.png" })
        let banner = try XCTUnwrap(assets.first { $0.name == "banner.jpeg" })
        let audio = try XCTUnwrap(assets.first { $0.name == "click.wav" })

        try LibraryStore.changeAssets([.tags(["ui"]), .favorite(true), .rating(5)], ids: [fixture.first.id], in: fixture.index)
        try LibraryStore.changeAssets([.tags(["wip", "ui"])], ids: [draft.id], in: fixture.index)
        try LibraryStore.changeAssets([.tags(["ui"]), .rating(4)], ids: [banner.id], in: fixture.index)
        try LibraryStore.changeAssets([.tags(["sfx"])], ids: [audio.id], in: fixture.index)

        let dirA = try makeDirectory("target-web", in: fixture.root)
        let dirB = try makeDirectory("target-favs", in: fixture.root)

        let targetA = try LibraryStore.saveProjectSyncTarget(
            ProjectSyncTargetInput(
                projectId: fixture.project,
                name: "Web 交付",
                destination: dirA.path,
                manifest: .json,
                filters: ProjectSyncFilters(excludeTags: ["WIP"], excludeFormats: ["wav"])
            ),
            in: fixture.index
        )
        let targetB = try LibraryStore.saveProjectSyncTarget(
            ProjectSyncTargetInput(
                projectId: fixture.project,
                name: "精选图片",
                destination: dirB.path,
                manifest: .swift,
                filters: ProjectSyncFilters(mediaKinds: [.image], favoritesOnly: true, minRating: 4)
            ),
            in: fixture.index
        )

        XCTAssertThrowsError(try LibraryStore.saveProjectSyncTarget(
            ProjectSyncTargetInput(projectId: fixture.project, name: "Duplicate", destination: dirA.path),
            in: fixture.index
        )) { error in
            guard case ProjectSyncError.duplicateTargetDestination = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }

        let listed = try LibraryStore.projectSyncTargets(projectId: fixture.project, categoryId: nil, in: fixture.index)
        XCTAssertEqual(Set(listed.map(\.id)), [targetA.id, targetB.id])

        let syncA = try LibraryStore.syncProjectIncrementally(
            ProjectSyncRequest(projectId: fixture.project, destination: "", targetId: targetA.id),
            in: fixture.index
        )
        XCTAssertEqual(syncA.added, 3, syncA.problems.joined(separator: "\n"))
        XCTAssertEqual(Set(syncA.resources.map(\.assetId)), [fixture.first.id, fixture.second.id, banner.id])

        let syncB = try LibraryStore.syncProjectIncrementally(
            ProjectSyncRequest(projectId: fixture.project, destination: "", targetId: targetB.id),
            in: fixture.index
        )
        XCTAssertEqual(syncB.added, 1, syncB.problems.joined(separator: "\n"))
        XCTAssertEqual(syncB.resources.map(\.assetId), [fixture.first.id])

        // Tighten Target A filters to exclude jpg (matching banner.jpeg via alias) and icon.png via includeTags.
        let narrowedA = try LibraryStore.saveProjectSyncTarget(
            ProjectSyncTargetInput(
                id: targetA.id,
                projectId: fixture.project,
                name: "Web 交付",
                destination: dirA.path,
                manifest: .json,
                filters: ProjectSyncFilters(includeTags: ["ui"], excludeTags: ["wip"], excludeFormats: ["wav", ".jpg"])
            ),
            in: fixture.index
        )
        let excludedPreview = try LibraryStore.previewProjectSync(narrowedA.request(), in: fixture.index)
        let bannerRemoved = try XCTUnwrap(excludedPreview.entries.first { $0.id == banner.id })
        XCTAssertEqual(bannerRemoved.status, .removed)
        XCTAssertTrue(bannerRemoved.detail?.contains("已被当前过滤规则排除") == true)

        for format in ResourceManifestFormat.allCases {
            let result = try LibraryStore.syncProjectIncrementally(
                ProjectSyncRequest(projectId: fixture.project, destination: "", manifest: format, targetId: narrowedA.id),
                in: fixture.index
            )
            XCTAssertEqual(result.removed, 2)
            XCTAssertEqual(result.resources.map(\.assetId), [fixture.first.id])
            let manifestPath = try XCTUnwrap(result.manifestPath)
            let content = try String(contentsOf: dirA.appendingPathComponent(manifestPath), encoding: .utf8)
            XCTAssertTrue(content.contains(fixture.first.id))
            XCTAssertFalse(content.contains(banner.id))
        }
        let bannerDeliveredFile = dirA.appendingPathComponent("Game/Art/UI/banner.jpeg")
        XCTAssertTrue(FileManager.default.fileExists(atPath: bannerDeliveredFile.path))

        // Target B remains untouched and unchanged.
        XCTAssertEqual(try LibraryStore.syncProjectIncrementally(targetB.request(), in: fixture.index).unchanged, 1)

        // Restoring Target A filter reuses the existing engineering banner file cleanly.
        let restoredA = try LibraryStore.saveProjectSyncTarget(
            ProjectSyncTargetInput(
                id: targetA.id,
                projectId: fixture.project,
                name: "Web 交付",
                destination: dirA.path,
                manifest: .json,
                filters: ProjectSyncFilters(excludeTags: ["wip"], excludeFormats: ["wav"])
            ),
            in: fixture.index
        )
        let reused = try LibraryStore.syncProjectIncrementally(restoredA.request(), in: fixture.index)
        XCTAssertEqual(reused.unchanged, 3)
        XCTAssertEqual(reused.added, 0)

        // Deleting targets preserves engineering files while honoring clearDeliveries.
        try LibraryStore.deleteProjectSyncTarget(id: targetB.id, clearDeliveries: false, in: fixture.index)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dirB.appendingPathComponent("Game/Art/UI/hero.png").path))
        XCTAssertTrue(try LibraryStore.previewProjectSync(
            ProjectSyncRequest(projectId: fixture.project, destination: dirB.path),
            in: fixture.index
        ).hasDeliveryRecords)

        try LibraryStore.deleteProjectSyncTarget(id: targetA.id, clearDeliveries: true, in: fixture.index)
        XCTAssertTrue(FileManager.default.fileExists(atPath: bannerDeliveredFile.path))
        XCTAssertFalse(try LibraryStore.previewProjectSync(
            ProjectSyncRequest(projectId: fixture.project, destination: dirA.path),
            in: fixture.index
        ).hasDeliveryRecords)
        XCTAssertTrue(try LibraryStore.projectSyncTargets(projectId: fixture.project, categoryId: nil, in: fixture.index).isEmpty)
    }

    func testLayoutsNamingNormalizationCollisionAndUnsafeDestinationProtection() async throws {
        let fixture = try await makeFixture()
        let cjkFile = try png("英雄 头像.png", width: 28, in: fixture.root)
        let camelFile = try png("HeroIcon (2).png", width: 30, in: fixture.root)
        let duplicateFile = try png("hero_icon_2.png", width: 34, in: fixture.root)
        _ = try await LibraryStore.importFiles([cjkFile, camelFile, duplicateFile], into: fixture.index,
                                               scope: .category(fixture.project, fixture.child))
        let assets = try LibraryStore.open(fixture.index).assets
        let cjk = try XCTUnwrap(assets.first { $0.name == "英雄 头像.png" })
        let camel = try XCTUnwrap(assets.first { $0.name == "HeroIcon (2).png" })
        let duplicate = try XCTUnwrap(assets.first { $0.name == "hero_icon_2.png" })

        let dirCategory = try makeDirectory("layout-category", in: fixture.root)
        let catSync = try LibraryStore.syncProjectIncrementally(
            ProjectSyncRequest(projectId: fixture.project, destination: dirCategory.path, manifest: .json,
                               layout: .categoryTree, naming: .snakeCase),
            in: fixture.index
        )
        XCTAssertEqual(catSync.added, 5, catSync.problems.joined(separator: "\n"))
        XCTAssertEqual(catSync.manifestPath, "assetcrate-assets.json")
        let catPaths = Dictionary(uniqueKeysWithValues: catSync.resources.map { ($0.assetId, $0.path) })
        XCTAssertEqual(catPaths[cjk.id], "Art/UI/英雄_头像.png")
        let snakeCollisions = Set([catPaths[camel.id], catPaths[duplicate.id]].compactMap { $0 })
        XCTAssertEqual(snakeCollisions, ["Art/UI/hero_icon_2.png", "Art/UI/hero_icon_2_1.png"])

        let dirFlat = try makeDirectory("layout-flat", in: fixture.root)
        let flatSync = try LibraryStore.syncProjectIncrementally(
            ProjectSyncRequest(projectId: fixture.project, destination: dirFlat.path, manifest: .typescript,
                               layout: .flat, naming: .lowerASCII),
            in: fixture.index
        )
        XCTAssertEqual(flatSync.added, 5, flatSync.problems.joined(separator: "\n"))
        XCTAssertEqual(flatSync.manifestPath, "assetcrate-assets.ts")
        let flatPaths = Dictionary(uniqueKeysWithValues: flatSync.resources.map { ($0.assetId, $0.path) })
        let cjkASCII = try XCTUnwrap(flatPaths[cjk.id])
        XCTAssertFalse(cjkASCII.contains("/"))
        XCTAssertTrue(cjkASCII.range(of: #"^[a-z0-9-]+\.png$"#, options: .regularExpression) != nil, cjkASCII)
        let asciiCollisions = Set([flatPaths[camel.id], flatPaths[duplicate.id]].compactMap { $0 })
        XCTAssertEqual(asciiCollisions, ["hero-icon-2.png", "hero-icon-2-1.png"])

        // Switching an already-delivered target from projectTree+preserve to flat+kebabCase plans new paths and keeps old files.
        let dirSwitch = try makeDirectory("layout-switch", in: fixture.root)
        let initial = try LibraryStore.syncProjectIncrementally(
            ProjectSyncRequest(projectId: fixture.project, destination: dirSwitch.path, manifest: .json),
            in: fixture.index
        )
        XCTAssertEqual(initial.added, 5)
        let oldHero = dirSwitch.appendingPathComponent("Game/Art/UI/HeroIcon (2).png")
        XCTAssertTrue(FileManager.default.fileExists(atPath: oldHero.path))

        let switchedPreview = try LibraryStore.previewProjectSync(
            ProjectSyncRequest(projectId: fixture.project, destination: dirSwitch.path, manifest: .json,
                               layout: .flat, naming: .kebabCase),
            in: fixture.index
        )
        let camelSwitched = try XCTUnwrap(switchedPreview.entries.first { $0.id == camel.id })
        XCTAssertTrue(camelSwitched.path == "hero-icon-2.png" || camelSwitched.path == "hero-icon-2-1.png")
        XCTAssertTrue(camelSwitched.detail?.contains("保留在工程中") == true)
        let switchedResult = try LibraryStore.applyProjectSync(switchedPreview, overwriting: [], in: fixture.index)
        XCTAssertEqual(switchedResult.added, 5, switchedResult.problems.joined(separator: "\n"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: oldHero.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dirSwitch.appendingPathComponent(camelSwitched.path).path))

        // Unsafe destinations: flat into profile root (overlaps vault/index) and .git directory must be rejected.
        XCTAssertThrowsError(try LibraryStore.previewProjectSync(
            ProjectSyncRequest(projectId: fixture.project, destination: fixture.root.path, layout: .flat),
            in: fixture.index
        )) { error in
            guard case MutationError.unsafeDirectory = error else { return XCTFail("Unexpected error: \(error)") }
        }
        let gitDir = try makeDirectory(".git", in: fixture.root)
        XCTAssertThrowsError(try LibraryStore.previewProjectSync(
            ProjectSyncRequest(projectId: fixture.project, destination: gitDir.path, layout: .flat),
            in: fixture.index
        )) { error in
            guard case MutationError.unsafeDirectory = error else { return XCTFail("Unexpected error: \(error)") }
        }
    }

    func testLegacyPreferencesAndDeliveriesMigrateSeamlessly() async throws {
        let fixture = try await makeFixture()
        let firstPath = "Game/Art/UI/hero.png"
        let firstTarget = fixture.destination.appendingPathComponent(firstPath)
        try FileManager.default.createDirectory(at: firstTarget.deletingLastPathComponent(), withIntermediateDirectories: true)
        let live = try LibraryStore.open(fixture.index)
        try FileManager.default.copyItem(at: try XCTUnwrap(live.originalURL(for: fixture.first)), to: firstTarget)

        let queue = try DatabaseQueue(path: fixture.index.path)
        try await queue.write { db in
            try db.execute(sql: """
                CREATE TABLE assetcrate_sync_preferences (
                    project_id TEXT NOT NULL, category_id TEXT NOT NULL, destination TEXT NOT NULL, manifest TEXT,
                    PRIMARY KEY (project_id, category_id)
                );
                CREATE TABLE assetcrate_sync_deliveries (
                    project_id TEXT NOT NULL, category_id TEXT NOT NULL, destination TEXT NOT NULL,
                    asset_id TEXT NOT NULL, name TEXT NOT NULL, path TEXT NOT NULL, sha256 TEXT NOT NULL, version INTEGER,
                    PRIMARY KEY (project_id, category_id, destination, asset_id)
                );
                INSERT INTO assetcrate_sync_preferences (project_id, category_id, destination, manifest)
                VALUES (?, '', ?, 'json');
                INSERT INTO assetcrate_sync_deliveries (project_id, category_id, destination, asset_id, name, path, sha256, version)
                VALUES (?, '', ?, ?, 'hero.png', ?, ?, 1);
                """, arguments: [fixture.project, fixture.destination.path,
                                 fixture.project, fixture.destination.path,
                                 fixture.first.id, firstPath, fixture.first.contentHash])
        }
        try queue.close()

        let legacyTargets = try LibraryStore.projectSyncTargets(projectId: fixture.project, categoryId: nil, in: fixture.index)
        XCTAssertEqual(legacyTargets.count, 1)
        let legacyTarget = try XCTUnwrap(legacyTargets.first)
        XCTAssertEqual(legacyTarget.destination, fixture.destination.path)
        XCTAssertEqual(legacyTarget.manifest, .json)

        // Preview via legacy targetId without repeating destination.
        let preview = try LibraryStore.previewProjectSync(
            ProjectSyncRequest(projectId: fixture.project, destination: "", targetId: legacyTarget.id),
            in: fixture.index
        )
        XCTAssertTrue(preview.hasDeliveryRecords)
        XCTAssertEqual(preview.entries.first { $0.id == fixture.first.id }?.status, .unchanged)
        XCTAssertEqual(preview.entries.first { $0.id == fixture.second.id }?.status, .added)

        // Incremental sync migrates tables cleanly.
        let synced = try LibraryStore.syncProjectIncrementally(
            ProjectSyncRequest(projectId: fixture.project, destination: "", targetId: legacyTarget.id),
            in: fixture.index
        )
        XCTAssertEqual(synced.unchanged, 1)
        XCTAssertEqual(synced.added, 1)

        let migratedTargets = try LibraryStore.projectSyncTargets(projectId: fixture.project, categoryId: nil, in: fixture.index)
        XCTAssertEqual(migratedTargets.count, 1)
        XCTAssertFalse(migratedTargets[0].id.hasPrefix("legacy:"))
        XCTAssertEqual(migratedTargets[0].destination, fixture.destination.path)
    }

    func testImageTransformFormatsResizingRetinaVariantsAndMetadataStripping() async throws {
        let fixture = try await makeFixture()
        let aiPNG = try pngWithGenerationAndExif("portrait.png", width: 64, height: 32, in: fixture.root)
        let svgFile = try staticSVG("badge.svg", width: 64, height: 64, in: fixture.root)
        let gifFile = try animatedGIF("spinner.gif", in: fixture.root)
        let wavFile = try wav("hit.wav", in: fixture.root)
        let imported = try await LibraryStore.importFiles([aiPNG, svgFile, gifFile, wavFile], into: fixture.index,
                                                          scope: .category(fixture.project, fixture.child))
        XCTAssertEqual(imported.imported, 4)

        let assets = try LibraryStore.open(fixture.index).assets
        let portrait = try XCTUnwrap(assets.first { $0.name == "portrait.png" })
        let badge = try XCTUnwrap(assets.first { $0.name == "badge.svg" })
        let spinner = try XCTUnwrap(assets.first { $0.name == "spinner.gif" })
        let hit = try XCTUnwrap(assets.first { $0.name == "hit.wav" })
        XCTAssertEqual(portrait.generation?.prompt, "cyberpunk knight")
        XCTAssertEqual(portrait.generation?.seed, "42")

        // 1. Keep original PNG format but strip EXIF & AI generation chunks + verify passthrough boundaries.
        let stripDir = try makeDirectory("transform-strip", in: fixture.root)
        let stripRequest = ProjectSyncRequest(
            projectId: fixture.project,
            destination: stripDir.path,
            manifest: .json,
            transform: ProjectSyncTransform(imageFormat: .original, stripMetadata: true)
        )
        let stripPreview = try LibraryStore.previewProjectSync(stripRequest, in: fixture.index)
        XCTAssertEqual(stripPreview.entries.first { $0.assetId == portrait.id }?.deliveryMode, .transformed)
        XCTAssertEqual(stripPreview.entries.first { $0.assetId == badge.id }?.deliveryMode, .passthrough)
        XCTAssertEqual(stripPreview.entries.first { $0.assetId == spinner.id }?.deliveryMode, .passthrough)
        XCTAssertEqual(stripPreview.entries.first { $0.assetId == hit.id }?.deliveryMode, .passthrough)

        let stripResult = try LibraryStore.applyProjectSync(stripPreview, overwriting: [], in: fixture.index)
        XCTAssertTrue(stripResult.problems.isEmpty, stripResult.problems.joined(separator: "\n"))
        let strippedPortraitPath = try XCTUnwrap(stripResult.resources.first { $0.assetId == portrait.id }?.path)
        let strippedPortraitURL = stripDir.appendingPathComponent(strippedPortraitPath)
        XCTAssertNil(PNGGeneration.read(strippedPortraitURL))
        let strippedExif = imageProperties(at: strippedPortraitURL)?[kCGImagePropertyExifDictionary] as? [CFString: Any]
        XCTAssertNil(strippedExif?[kCGImagePropertyExifUserComment])
        // Vault master retains its AI generation metadata and EXIF comment untouched.
        let vaultMasterURL = try XCTUnwrap(LibraryStore.open(fixture.index).originalURL(for: portrait))
        XCTAssertEqual(PNGGeneration.read(vaultMasterURL)?.prompt, "cyberpunk knight")
        let masterExif = imageProperties(at: vaultMasterURL)?[kCGImagePropertyExifDictionary] as? [CFString: Any]
        XCTAssertEqual(masterExif?[kCGImagePropertyExifUserComment] as? String, "secret-camera-exif")
        // Animated GIF and WAV audio are byte-for-byte identical passthrough copies.
        let deliveredGifPath = try XCTUnwrap(stripResult.resources.first { $0.assetId == spinner.id }?.path)
        let deliveredWavPath = try XCTUnwrap(stripResult.resources.first { $0.assetId == hit.id }?.path)
        XCTAssertEqual(try sha256(stripDir.appendingPathComponent(deliveredGifPath)), spinner.contentHash)
        XCTAssertEqual(try sha256(stripDir.appendingPathComponent(deliveredWavPath)), hit.contentHash)

        // 2. Convert formats (JPEG, HEIC, AVIF) + maxDimension shrinkOnly & upscale + SVG rasterization.
        for (format, expectedExt, expectedMime) in [
            (ProjectSyncImageFormat.jpeg, "jpg", "image/jpeg"),
            (ProjectSyncImageFormat.heic, "heic", "image/heic"),
            (ProjectSyncImageFormat.avif, "avif", "image/avif"),
        ] {
            let dir = try makeDirectory("transform-\(format.rawValue)", in: fixture.root)
            let req = ProjectSyncRequest(
                projectId: fixture.project,
                destination: dir.path,
                manifest: .json,
                filters: ProjectSyncFilters(mediaKinds: [.image]),
                layout: .flat,
                naming: .kebabCase,
                transform: ProjectSyncTransform(imageFormat: format, quality: 0.80, maxDimension: 32,
                                                shrinkOnly: true, stripMetadata: true)
            )
            let synced = try LibraryStore.syncProjectIncrementally(req, in: fixture.index)
            XCTAssertTrue(synced.problems.isEmpty, "\(format): \(synced.problems.joined(separator: "\n"))")
            let portraitRes = try XCTUnwrap(synced.resources.first { $0.assetId == portrait.id })
            XCTAssertEqual(portraitRes.path, "portrait.\(expectedExt)")
            XCTAssertEqual(portraitRes.mimeType, expectedMime)
            XCTAssertEqual(portraitRes.width, 32)
            XCTAssertEqual(portraitRes.height, 16)
            XCTAssertEqual(portraitRes.sourceSha256, portrait.contentHash)
            XCTAssertNotEqual(portraitRes.sha256, portrait.contentHash)
            let badgeRes = try XCTUnwrap(synced.resources.first { $0.assetId == badge.id })
            XCTAssertEqual(badgeRes.path, "badge.\(expectedExt)")
            XCTAssertEqual(badgeRes.width, 32)
            XCTAssertEqual(badgeRes.height, 32)
            // Small image (icon.png 24x8) is NOT upscaled when shrinkOnly == true.
            let iconRes = try XCTUnwrap(synced.resources.first { $0.assetId == fixture.second.id })
            XCTAssertEqual(iconRes.width, 24)
            XCTAssertEqual(iconRes.height, 8)
        }

        // Upscaling works when shrinkOnly == false.
        let upscaleDir = try makeDirectory("transform-upscale", in: fixture.root)
        let upscaleResult = try LibraryStore.syncProjectIncrementally(
            ProjectSyncRequest(
                projectId: fixture.project,
                destination: upscaleDir.path,
                filters: ProjectSyncFilters(includeFormats: ["png"]),
                transform: ProjectSyncTransform(imageFormat: .png, maxDimension: 64, shrinkOnly: false, stripMetadata: true)
            ),
            in: fixture.index
        )
        let upscaledIcon = try XCTUnwrap(upscaleResult.resources.first { $0.assetId == fixture.second.id })
        XCTAssertEqual(upscaledIcon.width, 64)
        XCTAssertEqual(upscaledIcon.height, 21)

        // 3. Retina @2x/@1x multi-scale variants + valid Swift and TypeScript manifests.
        let retinaDir = try makeDirectory("transform-retina", in: fixture.root)
        let retinaBase = ProjectSyncRequest(
            projectId: fixture.project,
            destination: retinaDir.path,
            manifest: .swift,
            filters: ProjectSyncFilters(includeFormats: ["png"]),
            layout: .categoryTree,
            transform: ProjectSyncTransform(imageFormat: .png, stripMetadata: true, scaleSet: .retina2x)
        )
        let retinaResult = try LibraryStore.syncProjectIncrementally(retinaBase, in: fixture.index)
        XCTAssertTrue(retinaResult.problems.isEmpty, retinaResult.problems.joined(separator: "\n"))
        let portrait2x = try XCTUnwrap(retinaResult.resources.first { $0.assetId == portrait.id && $0.variant == "@2x" })
        let portrait1x = try XCTUnwrap(retinaResult.resources.first { $0.assetId == portrait.id && $0.variant == "@1x" })
        XCTAssertEqual(portrait2x.path, "Art/UI/portrait@2x.png")
        XCTAssertEqual(portrait1x.path, "Art/UI/portrait.png")
        XCTAssertEqual(portrait2x.width, 64)
        XCTAssertEqual(portrait2x.height, 32)
        XCTAssertEqual(portrait1x.width, 32)
        XCTAssertEqual(portrait1x.height, 16)

        // Verify generated Swift manifest typechecks with swiftc (duplicate-key safe for multi-variant outputs!).
        let swiftManifestURL = retinaDir.appendingPathComponent(try XCTUnwrap(retinaResult.manifestPath))
        let swiftCheck = Process()
        swiftCheck.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        swiftCheck.arguments = ["swiftc", "-typecheck", swiftManifestURL.path]
        try swiftCheck.run()
        swiftCheck.waitUntilExit()
        XCTAssertEqual(swiftCheck.terminationStatus, 0)
    }

    func testTransformedSyncIncrementalUpdatesConflictsFormatSwitchAndSourceRevision() async throws {
        let fixture = try await makeFixture()
        let audioFile = try wav("bgm.wav", in: fixture.root)
        _ = try await LibraryStore.importFiles([audioFile], into: fixture.index,
                                               scope: .category(fixture.project, fixture.child))
        let audio = try XCTUnwrap(LibraryStore.open(fixture.index).assets.first { $0.name == "bgm.wav" })

        let webDir = try makeDirectory("end2end-web", in: fixture.root)
        let xcodeDir = try makeDirectory("end2end-xcode", in: fixture.root)

        let webTarget = try LibraryStore.saveProjectSyncTarget(
            ProjectSyncTargetInput(
                projectId: fixture.project,
                name: "Web",
                destination: webDir.path,
                manifest: .typescript,
                layout: .categoryTree,
                naming: .kebabCase,
                transform: ProjectSyncTransform(imageFormat: .jpeg, quality: 0.85, stripMetadata: true)
            ),
            in: fixture.index
        )
        let xcodeTarget = try LibraryStore.saveProjectSyncTarget(
            ProjectSyncTargetInput(
                projectId: fixture.project,
                name: "Xcode",
                destination: xcodeDir.path,
                manifest: .swift,
                layout: .categoryTree,
                transform: ProjectSyncTransform(imageFormat: .png, stripMetadata: true, scaleSet: .retina2x)
            ),
            in: fixture.index
        )

        let initialWeb = try LibraryStore.syncProjectIncrementally(webTarget.request(), in: fixture.index)
        XCTAssertEqual(initialWeb.added, 3, initialWeb.problems.joined(separator: "\n"))
        let initialXcode = try LibraryStore.syncProjectIncrementally(xcodeTarget.request(), in: fixture.index)
        XCTAssertEqual(initialXcode.added, 5, initialXcode.problems.joined(separator: "\n")) // 2 images * 2 scales + 1 wav

        // Repeat sync is unchanged (fast path without rewriting files).
        let heroWebURL = webDir.appendingPathComponent("Art/UI/hero.jpg")
        let audioWebURL = webDir.appendingPathComponent("Art/UI/bgm.wav")
        let heroInodeBefore = try XCTUnwrap(statIfPresent(heroWebURL)).st_ino
        let audioInodeBefore = try XCTUnwrap(statIfPresent(audioWebURL)).st_ino
        let repeatedWeb = try LibraryStore.syncProjectIncrementally(webTarget.request(), in: fixture.index)
        XCTAssertEqual(repeatedWeb.unchanged, 3)
        XCTAssertEqual(try XCTUnwrap(statIfPresent(heroWebURL)).st_ino, heroInodeBefore)

        // Changing JPEG quality updates ONLY images in place; passthrough WAV remains unchanged!
        let lowerQualityWeb = try LibraryStore.saveProjectSyncTarget(
            ProjectSyncTargetInput(
                id: webTarget.id,
                projectId: fixture.project,
                name: "Web",
                destination: webDir.path,
                manifest: .typescript,
                layout: .categoryTree,
                naming: .kebabCase,
                transform: ProjectSyncTransform(imageFormat: .jpeg, quality: 0.45, stripMetadata: true)
            ),
            in: fixture.index
        )
        let qualityPreview = try LibraryStore.previewProjectSync(lowerQualityWeb.request(), in: fixture.index)
        XCTAssertEqual(qualityPreview.entries.first { $0.assetId == fixture.first.id }?.status, .updated)
        XCTAssertEqual(qualityPreview.entries.first { $0.assetId == fixture.first.id }?.path, "Art/UI/hero.jpg")
        XCTAssertEqual(qualityPreview.entries.first { $0.assetId == audio.id }?.status, .unchanged)
        let qualityApplied = try LibraryStore.applyProjectSync(qualityPreview, overwriting: [], in: fixture.index)
        XCTAssertEqual(qualityApplied.updated, 2)
        XCTAssertEqual(qualityApplied.unchanged, 1)
        XCTAssertEqual(try XCTUnwrap(statIfPresent(audioWebURL)).st_ino, audioInodeBefore)

        // Editing ONLY @2x variant in Xcode engineering folder causes conflict ONLY on @2x, leaving @1x unchanged.
        let hero2xURL = xcodeDir.appendingPathComponent("Art/UI/hero@2x.png")
        let hero1xURL = xcodeDir.appendingPathComponent("Art/UI/hero.png")
        try Data("hand-edited-2x".utf8).write(to: hero2xURL)
        let conflictPreview = try LibraryStore.previewProjectSync(xcodeTarget.request(), in: fixture.index)
        let entry2x = try XCTUnwrap(conflictPreview.entries.first { $0.assetId == fixture.first.id && $0.variant == "@2x" })
        let entry1x = try XCTUnwrap(conflictPreview.entries.first { $0.assetId == fixture.first.id && $0.variant == "@1x" })
        XCTAssertEqual(entry2x.status, .conflict)
        XCTAssertTrue(entry2x.canOverwrite)
        XCTAssertEqual(entry1x.status, .unchanged)

        // Default incremental sync skips the conflicted @2x file; explicit overwrite replaces ONLY @2x.
        XCTAssertEqual(try LibraryStore.syncProjectIncrementally(xcodeTarget.request(), in: fixture.index).skipped, 1)
        XCTAssertEqual(try String(contentsOf: hero2xURL, encoding: .utf8), "hand-edited-2x")
        let overwritten = try LibraryStore.applyProjectSync(conflictPreview, overwriting: [entry2x.id], in: fixture.index)
        XCTAssertEqual(overwritten.updated, 1)
        XCTAssertEqual(overwritten.unchanged, 4)
        XCTAssertNotEqual(try Data(contentsOf: hero2xURL), Data("hand-edited-2x".utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: hero1xURL.path))

        // Phase 7 source revision: update vault hero.png to v2 while hero@2x is locally edited in Xcode target.
        try Data("local-xcode-tweak".utf8).write(to: hero2xURL)
        let revisedHero = try png("hero-v2.png", width: 48, in: fixture.root)
        _ = try await LibraryStore.updateOriginal(fixture.first.id, input: revisedHero, in: fixture.index) { backup in
            try FileManager.default.removeItem(at: backup)
        }
        let webV2 = try LibraryStore.syncProjectIncrementally(lowerQualityWeb.request(), in: fixture.index)
        XCTAssertEqual(webV2.updated, 1)
        XCTAssertEqual(webV2.resources.first { $0.assetId == fixture.first.id }?.version, 2)
        let xcodeV2 = try LibraryStore.syncProjectIncrementally(xcodeTarget.request(), in: fixture.index)
        XCTAssertEqual(xcodeV2.updated, 1) // @1x updated cleanly to v2
        XCTAssertEqual(xcodeV2.skipped, 1) // @2x protected as conflict
        XCTAssertEqual(try String(contentsOf: hero2xURL, encoding: .utf8), "local-xcode-tweak")

        // Format switch on Web target (JPEG -> PNG) writes hero.png and preserves old hero.jpg on disk!
        let pngWeb = try LibraryStore.saveProjectSyncTarget(
            ProjectSyncTargetInput(
                id: webTarget.id,
                projectId: fixture.project,
                name: "Web",
                destination: webDir.path,
                manifest: .typescript,
                layout: .categoryTree,
                naming: .kebabCase,
                transform: ProjectSyncTransform(imageFormat: .png, stripMetadata: true)
            ),
            in: fixture.index
        )
        let formatSwitchPreview = try LibraryStore.previewProjectSync(pngWeb.request(), in: fixture.index)
        let switchedHero = try XCTUnwrap(formatSwitchPreview.entries.first { $0.assetId == fixture.first.id })
        XCTAssertEqual(switchedHero.path, "Art/UI/hero.png")
        XCTAssertTrue(switchedHero.detail?.contains("保留在工程中") == true)
        let formatSwitchApplied = try LibraryStore.applyProjectSync(formatSwitchPreview, overwriting: [], in: fixture.index)
        XCTAssertEqual(formatSwitchApplied.added, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: heroWebURL.path)) // old .jpg preserved!
        XCTAssertTrue(FileManager.default.fileExists(atPath: webDir.appendingPathComponent("Art/UI/hero.png").path))
        let tsManifest = try String(contentsOf: webDir.appendingPathComponent(try XCTUnwrap(formatSwitchApplied.manifestPath)), encoding: .utf8)
        XCTAssertTrue(tsManifest.contains("Art/UI/hero.png"))
        XCTAssertFalse(tsManifest.contains("Art/UI/hero.jpg"))
    }

    private struct Fixture {
        let root: URL
        let index: URL
        let project: String
        let parent: String
        let child: String
        let destination: URL
        let first: LibraryAsset
        let second: LibraryAsset

        func request(category: String? = nil, destination: URL? = nil, manifest: ResourceManifestFormat? = nil) -> ProjectSyncRequest {
            .init(projectId: project, categoryId: category, destination: (destination ?? self.destination).path, manifest: manifest)
        }
    }

    private func makeFixture() async throws -> Fixture {
        let temporary = try XCTUnwrap(canonicalFileURL(FileManager.default.temporaryDirectory))
        let root = try makeDirectory(newIdentifier(), in: temporary)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let index = try LibraryStore.create(in: root)
        let destination = try makeDirectory("engineering", in: root)
        let project = try XCTUnwrap(LibraryStore.changeProject(.create(name: "Game", defaults: false), in: index)?.projectID)
        let parent = try category("Art", project: project, in: index)
        let child = try category("UI", project: project, parent: parent, in: index)
        let first = try png("hero.png", width: 32, in: root)
        let second = try png("icon.png", width: 24, in: root)
        let imported = try await LibraryStore.importFiles([first, second], into: index, scope: .category(project, child))
        XCTAssertEqual(imported.imported, 2)
        let assets = try LibraryStore.open(index).assets
        return Fixture(root: root, index: index, project: project, parent: parent, child: child, destination: destination,
                       first: try XCTUnwrap(assets.first { $0.name == "hero.png" }),
                       second: try XCTUnwrap(assets.first { $0.name == "icon.png" }))
    }

    private func category(_ name: String, project: String, parent: String? = nil, in index: URL) throws -> String {
        guard case let .category(_, id) = try LibraryStore.changeProject(.createCategory(project: project, parent: parent, name: name), in: index)
        else { throw CocoaError(.fileNoSuchFile) }
        return id
    }

    private func png(_ name: String, width: Int, in root: URL) throws -> URL {
        let url = root.appendingPathComponent(name)
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.fill(CGRect(x: 0, y: 0, width: width, height: 8))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }

    private func jpeg(_ name: String, width: Int, in root: URL) throws -> URL {
        let url = root.appendingPathComponent(name)
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.fill(CGRect(x: 0, y: 0, width: width, height: 8))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }

    private func wav(_ name: String, in root: URL) throws -> URL {
        let url = root.appendingPathComponent(name)
        let sampleRate: UInt32 = 8000
        let sampleCount: UInt32 = 400
        let dataSize = sampleCount * 2
        var data = Data()
        data.append(contentsOf: "RIFF".utf8)
        var chunkSize = (36 + dataSize).littleEndian
        data.append(Data(bytes: &chunkSize, count: 4))
        data.append(contentsOf: "WAVEfmt ".utf8)
        var subchunk1 = UInt32(16).littleEndian
        data.append(Data(bytes: &subchunk1, count: 4))
        var audioFormat = UInt16(1).littleEndian
        var channels = UInt16(1).littleEndian
        var rate = sampleRate.littleEndian
        var byteRate = (sampleRate * 2).littleEndian
        var blockAlign = UInt16(2).littleEndian
        var bitsPerSample = UInt16(16).littleEndian
        data.append(Data(bytes: &audioFormat, count: 2))
        data.append(Data(bytes: &channels, count: 2))
        data.append(Data(bytes: &rate, count: 4))
        data.append(Data(bytes: &byteRate, count: 4))
        data.append(Data(bytes: &blockAlign, count: 2))
        data.append(Data(bytes: &bitsPerSample, count: 2))
        data.append(contentsOf: "data".utf8)
        var subchunk2 = dataSize.littleEndian
        data.append(Data(bytes: &subchunk2, count: 4))
        data.append(Data(count: Int(dataSize)))
        try data.write(to: url)
        return url
    }

    private func makeDirectory(_ name: String, in root: URL) throws -> URL {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private func pngWithGenerationAndExif(_ name: String, width: Int, height: Int, in root: URL) throws -> URL {
        let url = root.appendingPathComponent(name)
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
        context.setFillColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 0.8)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let encoded = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(encoded, UTType.png.identifier as CFString, 1, nil))
        let props: [CFString: Any] = [
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifUserComment: "secret-camera-exif"],
        ]
        CGImageDestinationAddImage(dest, try XCTUnwrap(context.makeImage()), props as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        let raw = encoded as Data
        let params = Data("parameters\0cyberpunk knight\nSteps: 28, Sampler: Euler, Seed: 42, Model: Flux".utf8)
        let tagged = raw.dropLast(12) + pngChunk("tEXt", params) + raw.suffix(12)
        try Data(tagged).write(to: url)
        return url
    }

    private func pngChunk(_ type: String, _ payload: Data) -> Data {
        let typeData = Data(type.utf8)
        var length = UInt32(payload.count).bigEndian
        var crcInput = typeData
        crcInput.append(payload)
        let checksum = crcInput.withUnsafeBytes { ptr -> UInt32 in
            UInt32(crc32(0, ptr.bindMemory(to: Bytef.self).baseAddress, uInt(crcInput.count)))
        }
        var crcBig = checksum.bigEndian
        var chunk = Data(bytes: &length, count: 4)
        chunk.append(typeData)
        chunk.append(payload)
        chunk.append(Data(bytes: &crcBig, count: 4))
        return chunk
    }

    private func staticSVG(_ name: String, width: Int, height: Int, in root: URL) throws -> URL {
        let url = root.appendingPathComponent(name)
        let xml = """
        <svg xmlns="http://www.w3.org/2000/svg" width="\(width)" height="\(height)" viewBox="0 0 \(width) \(height)">
          <rect x="4" y="4" width="\(width - 8)" height="\(height - 8)" fill="#2288ee"/>
        </svg>
        """
        try Data(xml.utf8).write(to: url)
        return url
    }

    private func animatedGIF(_ name: String, in root: URL) throws -> URL {
        let url = root.appendingPathComponent(name)
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.gif.identifier as CFString, 2, nil))
        let gifProps = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary
        CGImageDestinationSetProperties(dest, gifProps)
        let frameProps = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.1]] as CFDictionary
        for red in [CGFloat(0.9), CGFloat(0.2)] {
            let ctx = try XCTUnwrap(CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            ctx.setFillColor(red: red, green: 0.3, blue: 0.4, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
            CGImageDestinationAddImage(dest, try XCTUnwrap(ctx.makeImage()), frameProps)
        }
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return url
    }

    private func imageProperties(at url: URL) -> [CFString: Any]? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        return CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
    }
}
