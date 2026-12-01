@testable import AssetCrateCore
import Darwin
import Foundation
import GRDB
import ImageIO
import UniformTypeIdentifiers
import XCTest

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

    private func makeDirectory(_ name: String, in root: URL) throws -> URL {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }
}
