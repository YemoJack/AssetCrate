@testable import AssetCrateCore
import Foundation
import GRDB
import ImageIO
import UniformTypeIdentifiers
import XCTest

final class OriginalUpdateTests: XCTestCase {
    private enum Interrupted: Error { case update }

    func testReplacesMIMEAliasesAndPreservesProjectsAndRecoveryMetadata() async throws {
        let (root, index) = try makeLibrary()
        let first = try makeCategory("Game", in: index)
        let second = try makeCategory("Website", in: index)
        let jpg = try image("icon.jpg", width: 8, type: .jpeg, in: root)
        let jpeg = try image("next.jpeg", width: 16, type: .jpeg, in: root)
        let tif = try image("banner.tif", width: 8, type: .tiff, in: root)
        let tiff = try image("next.tiff", width: 24, type: .tiff, in: root)
        let imported = try await LibraryStore.importFiles([jpg, tif], into: index)
        XCTAssertEqual(imported.imported, 2)
        let initial = try LibraryStore.open(index)
        let icon = try XCTUnwrap(initial.assets.first { $0.name == "icon.jpg" })
        let banner = try XCTUnwrap(initial.assets.first { $0.name == "banner.tif" })
        let original = try XCTUnwrap(initial.originalURL(for: icon))
        try LibraryStore.changeAssets([.tags(["UI"]), .rating(4), .notes("Pinned"), .favorite(true), .review(.approved)],
                                      ids: [icon.id], in: index)
        try LibraryStore.changeProject(.assign(assets: [icon.id], to: [first, second]), in: index)

        let discarded = root.appendingPathComponent("discarded")
        try FileManager.default.createDirectory(at: discarded, withIntermediateDirectories: false)
        for (asset, source) in [(icon, jpeg), (banner, tiff)] {
            let result = try await LibraryStore.updateOriginal(asset.id, input: source, in: index) {
                try FileManager.default.moveItem(at: $0, to: discarded.appendingPathComponent($0.lastPathComponent))
            }
            guard case .updated(nil) = result else { return XCTFail("Expected replacement and cleanup") }
        }

        let library = try LibraryStore.open(index)
        let updated = try XCTUnwrap(library.assets.first { $0.id == icon.id })
        XCTAssertEqual(updated.path, icon.path)
        XCTAssertEqual(updated.name, icon.name)
        XCTAssertEqual(updated.importedAt, icon.importedAt)
        XCTAssertEqual(updated.tags, ["UI"])
        XCTAssertEqual(updated.notes, "Pinned")
        XCTAssertEqual(updated.rating, 4)
        XCTAssertTrue(updated.favorite)
        XCTAssertEqual(updated.reviewStatus, "approved")
        XCTAssertEqual(updated.contentHash, try sha256(jpeg))
        XCTAssertEqual(updated.width, 16)
        XCTAssertNotEqual(updated.thumbnailPath, icon.thumbnailPath)
        XCTAssertNotNil(library.thumbnailURL(for: updated))
        XCTAssertFalse(FileManager.default.fileExists(atPath: icon.thumbnailPath))
        XCTAssertFalse(try LibraryStore.originalWasModified(updated, in: library))
        XCTAssertEqual(try Data(contentsOf: original), try Data(contentsOf: jpeg))
        XCTAssertEqual(try Data(contentsOf: discarded.appendingPathComponent("icon.jpg")), try Data(contentsOf: jpg))
        XCTAssertEqual(library.assets.first { $0.id == banner.id }?.width, 24)
        XCTAssertEqual(library.assets.first { $0.id == banner.id }?.path, banner.path)
        for placement in [first, second] {
            let category = try XCTUnwrap(placement.categoryID)
            XCTAssertEqual(library.matching(.category(placement.projectID, category), query: "").map(\.id), [icon.id])
        }

        let restoredIndex = root.appendingPathComponent("restored.sqlite")
        let restored = try await LibraryStore.rebuildIndex(from: library.vaultURL, to: restoredIndex)
        XCTAssertTrue(restored.problems.isEmpty, restored.problems.joined(separator: "\n"))
        let rebuilt = try LibraryStore.open(restoredIndex)
        XCTAssertEqual(rebuilt.assets.first { $0.id == icon.id }?.contentHash, updated.contentHash)
        XCTAssertEqual(rebuilt.projectCountByAsset[icon.id], 2)
        XCTAssertEqual(rebuilt.assets.first { $0.id == icon.id }?.tags, ["UI"])
    }

    func testExternalEditsAndMissingBaselineAreDetectedAndReread() async throws {
        let (root, index) = try makeLibrary()
        let old = try image("old.png", width: 8, type: .png, in: root)
        let revised = try image("revised.png", width: 16, type: .png, in: root)
        _ = try await LibraryStore.importFiles([old], into: index)
        let initial = try LibraryStore.open(index)
        let asset = try XCTUnwrap(initial.assets.first)
        let original = try XCTUnwrap(initial.originalURL(for: asset))
        let queue = try DatabaseQueue(path: index.path)
        try await queue.write { db in try db.execute(sql: "UPDATE assets SET file_modified = NULL") }

        let withoutBaseline = try LibraryStore.open(index)
        let legacy = try XCTUnwrap(withoutBaseline.assets.first)
        XCTAssertNil(legacy.fileModified)
        XCTAssertFalse(try LibraryStore.originalWasModified(legacy, in: withoutBaseline))
        let library = try LibraryStore.open(index)
        let stamped = try XCTUnwrap(library.assets.first)
        XCTAssertNotNil(stamped.fileModified)

        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)],
                                              ofItemAtPath: original.path)
        XCTAssertTrue(try LibraryStore.originalWasModified(stamped, in: library))
        try Data(contentsOf: revised).write(to: original, options: .atomic)
        XCTAssertTrue(try LibraryStore.originalWasModified(stamped, in: library))
        do {
            _ = try await LibraryStore.updateOriginal(asset.id, input: nil, in: index, checkpoint: {
                if $0 == .indexCommitted { throw Interrupted.update }
            }, trash: { _ in XCTFail("Rereading must preserve the existing original") })
            XCTFail("Expected an interruption after the index commit")
        } catch Interrupted.update {}

        let recovered = try LibraryStore.open(index)
        let updated = try XCTUnwrap(recovered.assets.first)
        XCTAssertEqual(updated.id, asset.id)
        XCTAssertEqual(updated.path, asset.path)
        XCTAssertEqual(updated.contentHash, try sha256(revised))
        XCTAssertEqual(updated.width, 16)
        XCTAssertFalse(try LibraryStore.originalWasModified(updated, in: recovered))
        XCTAssertTrue(recovered.originalBackups.isEmpty)
        let restored = try await LibraryStore.rebuildIndex(from: recovered.vaultURL, to: root.appendingPathComponent("re-read.sqlite"))
        XCTAssertTrue(restored.problems.isEmpty)
        XCTAssertEqual(restored.assets, 1)
    }

    func testRollbackAfterPublishingFileAndPreserveBackupWhenTrashFails() async throws {
        let (root, index) = try makeLibrary()
        let old = try image("old.png", width: 8, type: .png, in: root)
        let revised = try image("revised.png", width: 16, type: .png, in: root)
        _ = try await LibraryStore.importFiles([old], into: index)
        let library = try LibraryStore.open(index)
        let asset = try XCTUnwrap(library.assets.first)
        let original = try XCTUnwrap(library.originalURL(for: asset))

        do {
            _ = try await LibraryStore.updateOriginal(asset.id, input: revised, in: index, checkpoint: {
                if $0 == .filePublished { throw Interrupted.update }
            }, trash: { _ in XCTFail("Rollback must preserve the old original") })
            XCTFail("Expected an interruption after the file swap")
        } catch Interrupted.update {}
        XCTAssertEqual(try Data(contentsOf: original), try Data(contentsOf: revised))

        let recovered = try LibraryStore.open(index)
        XCTAssertEqual(recovered.assets.first, asset)
        XCTAssertEqual(try Data(contentsOf: original), try Data(contentsOf: old))
        XCTAssertTrue(recovered.originalBackups.isEmpty)
        let originalsAfterRecovery = try FileManager.default.contentsOfDirectory(atPath: recovered.assetsURL.path)
        XCTAssertEqual(originalsAfterRecovery, [asset.id])
        let thumbnails = root.appendingPathComponent("thumbnails")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: thumbnails.path).count, 1)

        let result = try await LibraryStore.updateOriginal(asset.id, input: revised, in: index) { _ in
            throw CocoaError(.fileWriteNoPermission)
        }
        guard case let .updated(backup?) = result else { return XCTFail("Expected a recoverable copy of the old original") }
        XCTAssertEqual(try Data(contentsOf: backup.url), try Data(contentsOf: old))
        XCTAssertEqual(try Data(contentsOf: original), try Data(contentsOf: revised))
        XCTAssertEqual(try LibraryStore.open(index).originalBackups.map(\.id), [backup.id])
        let discarded = root.appendingPathComponent("retried.png")
        try LibraryStore.retryTrashingOriginal(backup.id, in: index) {
            try FileManager.default.moveItem(at: $0, to: discarded)
        }
        XCTAssertEqual(try Data(contentsOf: discarded), try Data(contentsOf: old))
        XCTAssertTrue(try LibraryStore.open(index).originalBackups.isEmpty)
    }

    func testRejectsInvalidDuplicateAndChangedSourcesAndHonorsCancellation() async throws {
        let (root, index) = try makeLibrary()
        let old = try image("old.jpg", width: 8, type: .jpeg, in: root)
        let revised = try image("new.jpeg", width: 16, type: .jpeg, in: root)
        let duplicate = try image("other.jpeg", width: 24, type: .jpeg, in: root)
        let tiff = try image("other.tif", width: 8, type: .tiff, in: root)
        let disguised = root.appendingPathComponent("disguised.jpg")
        try Data(contentsOf: tiff).write(to: disguised)
        let broken = root.appendingPathComponent("broken.jpeg")
        try Data([0, 1, 2]).write(to: broken)
        _ = try await LibraryStore.importFiles([old, duplicate], into: index)
        let library = try LibraryStore.open(index)
        let asset = try XCTUnwrap(library.assets.first { $0.name == "old.jpg" })
        let other = try XCTUnwrap(library.assets.first { $0.name == "other.jpeg" })
        let original = try XCTUnwrap(library.originalURL(for: asset))
        let dontTrash: (URL) throws -> Void = { _ in XCTFail("No replacement was committed") }

        let same = try await LibraryStore.updateOriginal(asset.id, input: old, in: index, trash: dontTrash)
        guard case .unchanged = same else { return XCTFail("Expected byte-identical no-op") }
        let result = try await LibraryStore.updateOriginal(asset.id, input: duplicate, in: index, trash: dontTrash)
        guard case .duplicate(other.id) = result else { return XCTFail("Expected the existing duplicate's ID") }
        do {
            _ = try await LibraryStore.updateOriginal(asset.id, input: tiff, in: index, trash: dontTrash)
            XCTFail("Different MIME accepted")
        } catch OriginalUpdateError.formatMismatch {}
        for source in [disguised, broken] {
            do {
                _ = try await LibraryStore.updateOriginal(asset.id, input: source, in: index, trash: dontTrash)
                XCTFail("Invalid bytes accepted")
            } catch ImportError.unsupportedImage {}
        }
        do {
            _ = try await LibraryStore.updateOriginal(asset.id, input: revised, in: index, checkpoint: {
                if $0 == .prepared { try Data(contentsOf: duplicate).write(to: revised, options: .atomic) }
            }, trash: dontTrash)
            XCTFail("Changed source was accepted")
        } catch OriginalUpdateError.changed {}

        let cancelled = Task {
            try await LibraryStore.updateOriginal(asset.id, input: duplicate, in: index, checkpoint: {
                if $0 == .prepared { withUnsafeCurrentTask { $0?.cancel() } }
            }, trash: dontTrash)
        }
        do {
            _ = try await cancelled.value
            XCTFail("Cancelled preparation was committed")
        } catch is CancellationError {}
        XCTAssertEqual(try Data(contentsOf: original), try Data(contentsOf: old))
        XCTAssertEqual(try LibraryStore.open(index).assets.first { $0.id == asset.id }, asset)
    }

    func testHistorySharesObjectsAndSurvivesVaultMoveAndRebuild() async throws {
        let (root, index) = try makeLibrary()
        let first = try makeCategory("Game", in: index)
        let second = try makeCategory("Website", in: index)
        let originalFile = try image("tile.png", width: 8, type: .png, in: root)
        let replacement = try image("replacement.png", width: 16, type: .png, in: root)
        let clipboard = try image("clipboard.png", width: 24, type: .png, in: root)
        _ = try await LibraryStore.importFiles([originalFile], into: index)
        let initial = try XCTUnwrap(LibraryStore.open(index).assets.first)
        try LibraryStore.changeAssets([.tags(["Tile"]), .notes("Shared")], ids: [initial.id], in: index)
        try LibraryStore.changeProject(.assign(assets: [initial.id], to: [first, second]), in: index)
        let discard: (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) }

        _ = try await LibraryStore.updateOriginal(initial.id, input: replacement, in: index, trash: discard)
        _ = try await LibraryStore.updateOriginal(initial.id, input: clipboard, in: index, sourceKind: .clipboard, trash: discard)
        let same = try await LibraryStore.updateOriginal(initial.id, input: clipboard, in: index, sourceKind: .clipboard, trash: discard)
        guard case .unchanged = same else { return XCTFail("Unchanged content created a version") }

        let currentURL = URL(fileURLWithPath: initial.path)
        let archivedV1 = try LibraryStore.versionPreviewURL(for: initial.id, version: 1, in: index)
        XCTAssertEqual(try sha256(archivedV1), try sha256(originalFile))
        XCTAssertNotEqual(try originalFileState(currentURL)?.identity, try originalFileState(archivedV1)?.identity)
        let mode = try XCTUnwrap(statIfPresent(archivedV1)).st_mode
        XCTAssertEqual(mode & 0o222, 0)
        _ = try await LibraryStore.updateOriginal(initial.id, input: archivedV1, in: index, sourceKind: .restored, restoredFrom: 1,
                                                   trash: discard)
        let restored = try XCTUnwrap(LibraryStore.versionHistory(for: initial.id, in: index))
        XCTAssertEqual(restored.current, 4)
        XCTAssertEqual(restored.versions.map(\.source), [.imported, .file, .clipboard, .restored])
        XCTAssertEqual(restored.versions.last?.restoredFrom, 1)
        XCTAssertEqual(restored.versions.last?.objectPath, restored.versions.first?.objectPath)
        XCTAssertEqual(try sha256(currentURL), try sha256(originalFile))
        XCTAssertThrowsError(try LibraryStore.removeVersion(4, for: initial.id, in: index))
        try LibraryStore.removeVersion(1, for: initial.id, in: index)
        XCTAssertEqual(try LibraryStore.versionPreviewURL(for: initial.id, version: 4, in: index), archivedV1)
        let archivedV3 = try LibraryStore.versionPreviewURL(for: initial.id, version: 3, in: index)
        _ = try await LibraryStore.updateOriginal(initial.id, input: archivedV3, in: index, sourceKind: .restored, restoredFrom: 3,
                                                   trash: discard)
        let archivedV2 = try LibraryStore.versionPreviewURL(for: initial.id, version: 2, in: index)
        try LibraryStore.removeVersion(2, for: initial.id, in: index)
        XCTAssertNil(try statIfPresent(archivedV2))
        XCTAssertEqual(try sha256(currentURL), try sha256(clipboard))

        let moved = root.appendingPathComponent("moved", isDirectory: true)
        try FileManager.default.createDirectory(at: moved, withIntermediateDirectories: false)
        XCTAssertEqual(try LibraryStore.relocateVault(in: index, to: moved).problems, [])
        XCTAssertNil(try statIfPresent(archivedV1))
        let movedSnapshot = try LibraryStore.open(index)
        let movedAsset = try XCTUnwrap(movedSnapshot.assets.first)
        let movedV3 = try LibraryStore.versionPreviewURL(for: initial.id, version: 3, in: index)
        let movedV4 = try LibraryStore.versionPreviewURL(for: initial.id, version: 4, in: index)
        try removeStagedFile(movedV3) // v3 and current v5 share this object.
        try Data(contentsOf: replacement).write(to: URL(fileURLWithPath: movedAsset.path), options: .atomic)
        let rebuiltIndex = root.appendingPathComponent("rebuilt.sqlite")
        let rebuilt = try await LibraryStore.rebuildIndex(from: moved, to: rebuiltIndex)
        XCTAssertEqual(rebuilt.assets, 1)
        XCTAssertTrue(rebuilt.problems.contains { $0.contains("v3") })
        XCTAssertTrue(rebuilt.problems.contains { $0.contains("v5") })
        let reopened = try LibraryStore.open(rebuiltIndex)
        let reopenedAsset = try XCTUnwrap(reopened.assets.first)
        XCTAssertEqual(reopened.projectCountByAsset[initial.id], 2)
        XCTAssertEqual(reopenedAsset.currentVersion, 5)
        XCTAssertEqual(reopenedAsset.contentHash, try sha256(clipboard))
        XCTAssertTrue(reopenedAsset.hasUnconfirmedOriginal)
        XCTAssertEqual(reopenedAsset.notes, "Shared")
        XCTAssertEqual(reopenedAsset.tags, ["Tile"])
        XCTAssertEqual(try sha256(URL(fileURLWithPath: reopenedAsset.path)), try sha256(replacement))
        XCTAssertEqual(try LibraryStore.versionPreviewURL(for: initial.id, version: 4, in: rebuiltIndex), movedV4)
        _ = try await LibraryStore.updateOriginal(initial.id, input: movedV4, in: rebuiltIndex,
            sourceKind: .restored, restoredFrom: 4, trash: discard)
        XCTAssertEqual(try LibraryStore.open(rebuiltIndex).assets.first?.currentVersion, 6)
        XCTAssertEqual(try sha256(URL(fileURLWithPath: reopenedAsset.path)), try sha256(originalFile))
    }

    func testLegacyBaselineAndMissingWorkingFileRestoreRecoverAfterInterruption() async throws {
        let (root, index) = try makeLibrary()
        let old = try image("old.png", width: 8, type: .png, in: root)
        let next = try image("next.png", width: 16, type: .png, in: root)
        _ = try await LibraryStore.importFiles([old], into: index)
        let asset = try XCTUnwrap(LibraryStore.open(index).assets.first)
        let original = URL(fileURLWithPath: asset.path)
        let queue = try DatabaseQueue(path: index.path)
        try await queue.write { db in
            try db.execute(sql: """
                DELETE FROM asset_versions;
                DELETE FROM assetcrate_version_dirty;
                UPDATE assets SET current_version = NULL, file_modified = NULL, file_changed = NULL;
                """)
        }
        try queue.close()
        try VersionStorage(original: original).removeFiles()
        try Data(contentsOf: next).write(to: original, options: .atomic)
        do {
            _ = try await LibraryStore.ensureVersionBaseline(for: asset.id, in: index)
            XCTFail("Legacy changes require confirmation")
        } catch AssetVersionError.baselineRequired {}
        XCTAssertNil(try LibraryStore.versionHistory(for: asset.id, in: index))
        _ = try await LibraryStore.rereadOriginal(asset.id, in: index)
        let version = try XCTUnwrap(LibraryStore.versionHistory(for: asset.id, in: index)?.versions.first)
        XCTAssertEqual(version.source, .reread)
        XCTAssertEqual(version.sha256, try sha256(next))

        let v1 = try LibraryStore.versionPreviewURL(for: asset.id, version: 1, in: index)
        try removeStagedFile(original)
        do {
            _ = try await LibraryStore.updateOriginal(asset.id, input: v1, in: index, sourceKind: .restored, restoredFrom: 1,
                checkpoint: { if $0 == .filePublished { throw Interrupted.update } },
                trash: { _ in XCTFail("There was no original to discard") })
            XCTFail("Expected interruption")
        } catch Interrupted.update {}
        let rolledBack = try LibraryStore.open(index)
        XCTAssertNil(try statIfPresent(original))
        XCTAssertEqual(rolledBack.assets.first?.currentVersion, 1)

        _ = try await LibraryStore.restoreVersion(1, for: asset.id, in: index)
        XCTAssertEqual(try sha256(original), try sha256(next))
        XCTAssertEqual(try LibraryStore.versionHistory(for: asset.id, in: index)?.current, 2)
    }

    func testExternalConfirmationAndIncrementalDeliveryUseStableVersions() async throws {
        let (root, index) = try makeLibrary()
        let project = try makeCategory("Game", in: index)
        let first = try image("tile.png", width: 8, type: .png, in: root)
        let next = try image("next.png", width: 16, type: .png, in: root)
        let third = try image("third.png", width: 24, type: .png, in: root)
        _ = try await LibraryStore.importFiles([first], into: index, scope: .project(project.projectID))
        let originalLibrary = try LibraryStore.open(index)
        let asset = try XCTUnwrap(originalLibrary.assets.first)
        let original = try XCTUnwrap(originalLibrary.originalURL(for: asset))
        let target = root.appendingPathComponent("delivery", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        let request = ProjectSyncRequest(projectId: project.projectID, destination: target.path, manifest: .json)
        let firstDelivery = try XCTUnwrap(LibraryStore.syncProjectIncrementally(request, in: index).resources.first)
        XCTAssertEqual(firstDelivery.version, 1)
        XCTAssertEqual(firstDelivery.sha256, try sha256(first))
        let deliveredURL = target.appendingPathComponent(firstDelivery.path)

        try Data(contentsOf: next).write(to: original)
        let originalObservation = LibraryStore.observeManagedOriginal(asset, in: originalLibrary)
        XCTAssertTrue(originalObservation.requiresConfirmation)
        try Data("partial file".utf8).write(to: original, options: .atomic)
        do {
            _ = try await LibraryStore.confirmExternalOriginal(asset.id, observed: originalObservation, in: index)
            XCTFail("An observation from before a new save was accepted")
        } catch OriginalUpdateError.changed {}
        let partial = LibraryStore.observeManagedOriginal(asset, in: originalLibrary)
        do {
            _ = try await LibraryStore.confirmExternalOriginal(asset.id, observed: partial, in: index)
            XCTFail("A partial file was accepted")
        } catch ImportError.unsupportedImage {}
        XCTAssertEqual(try LibraryStore.syncProjectIncrementally(request, in: index).resources.first?.version, 1)
        XCTAssertEqual(try sha256(deliveredURL), try sha256(first))

        try Data(contentsOf: third).write(to: original, options: .atomic)
        let reopened = try LibraryStore.open(index)
        let stable = LibraryStore.observeManagedOriginal(try XCTUnwrap(reopened.assets.first), in: reopened)
        _ = try await LibraryStore.confirmExternalOriginal(asset.id, observed: stable, in: index)
        let secondPreview = try XCTUnwrap(LibraryStore.previewProjectSync(request, in: index).entries.first)
        XCTAssertEqual(secondPreview.status, .updated)
        XCTAssertEqual(secondPreview.sourceVersion, 2)
        XCTAssertEqual(secondPreview.targetVersion, 1)
        XCTAssertEqual(secondPreview.deliveredVersion, 1)
        let secondDelivery = try XCTUnwrap(LibraryStore.syncProjectIncrementally(request, in: index).resources.first)
        XCTAssertEqual(secondDelivery.path, firstDelivery.path)
        XCTAssertEqual(secondDelivery.version, 2)
        XCTAssertEqual(try sha256(deliveredURL), try sha256(third))
        XCTAssertEqual(try LibraryStore.versionHistory(for: asset.id, in: index)?.versions.map(\.source), [.imported, .external])

        let v1 = try LibraryStore.versionPreviewURL(for: asset.id, version: 1, in: index)
        _ = try await LibraryStore.updateOriginal(asset.id, input: v1, in: index, sourceKind: .restored, restoredFrom: 1,
            trash: { try removeStagedFile($0) })
        let restoredDelivery = try XCTUnwrap(LibraryStore.syncProjectIncrementally(request, in: index).resources.first)
        XCTAssertEqual(restoredDelivery.path, firstDelivery.path)
        XCTAssertEqual(restoredDelivery.version, 3)
        XCTAssertEqual(try sha256(deliveredURL), try sha256(first))
        try Data("engineering workspace".utf8).write(to: deliveredURL)
        let conflict = try XCTUnwrap(LibraryStore.previewProjectSync(request, in: index).entries.first)
        XCTAssertEqual(conflict.status, .conflict)
        XCTAssertNil(conflict.targetVersion)
        XCTAssertEqual(conflict.deliveredVersion, 3)
        XCTAssertTrue(conflict.canOverwrite)
    }

    func testVersionStorageSummaryAndPolicyCleanupProtectSharedAndCurrentObjects() async throws {
        let (root, index) = try makeLibrary()
        let firstV1 = try image("hero.png", width: 24, type: .png, in: root)
        let firstV2 = try image("hero-v2.png", width: 48, type: .png, in: root)
        let secondV1 = try image("icon.png", width: 16, type: .png, in: root)
        let secondV2 = try image("icon-v2.png", width: 36, type: .png, in: root)
        let secondV3 = try image("icon-v3.png", width: 52, type: .png, in: root)

        _ = try await LibraryStore.importFiles([firstV1, secondV1], into: index)
        let initialAssets = try LibraryStore.open(index).assets
        let hero = try XCTUnwrap(initialAssets.first { $0.name == "hero.png" })
        let icon = try XCTUnwrap(initialAssets.first { $0.name == "icon.png" })

        // Hero: v1 -> v2 -> v3 (restored from v1, sharing v1's object!).
        _ = try await LibraryStore.updateOriginal(hero.id, input: firstV2, in: index) { try removeStagedFile($0) }
        let heroV1URL = try LibraryStore.versionPreviewURL(for: hero.id, version: 1, in: index)
        _ = try await LibraryStore.updateOriginal(hero.id, input: heroV1URL, in: index, sourceKind: .restored, restoredFrom: 1) {
            try removeStagedFile($0)
        }
        // Icon: v1 -> v2 -> v3 (3 distinct objects).
        _ = try await LibraryStore.updateOriginal(icon.id, input: secondV2, in: index) { try removeStagedFile($0) }
        _ = try await LibraryStore.updateOriginal(icon.id, input: secondV3, in: index) { try removeStagedFile($0) }

        let heroHistory = try XCTUnwrap(LibraryStore.versionHistory(for: hero.id, in: index))
        XCTAssertEqual(heroHistory.versions.map(\.number), [1, 2, 3])
        XCTAssertEqual(heroHistory.current, 3)
        let heroV1Size = heroHistory.versions[0].size
        let heroV2Size = heroHistory.versions[1].size

        // Deduplicated stats for hero: 2 unique objects (v1/v3 shared + v2), reclaimable = only v2!
        let heroStats = try LibraryStore.versionStorageSummary(for: hero.id, in: index)
        XCTAssertEqual(heroStats.versionedAssets, 1)
        XCTAssertEqual(heroStats.totalVersions, 3)
        XCTAssertEqual(heroStats.historyVersions, 2)
        XCTAssertEqual(heroStats.uniqueObjects, 2)
        XCTAssertEqual(heroStats.totalBytes, heroV1Size + heroV2Size)
        XCTAssertEqual(heroStats.currentBytes, heroV1Size)
        XCTAssertEqual(heroStats.reclaimableBytes, heroV2Size)

        // Keeping latest 2 on hero removes v1 record, but reclaims 0 objects/bytes because current v3 still shares v1's object!
        let keep2Preview = try LibraryStore.previewVersionCleanup(VersionCleanupPolicy(keepLatest: 2), for: hero.id, in: index)
        XCTAssertEqual(keep2Preview.affectedAssets, 1)
        XCTAssertEqual(keep2Preview.removedVersions, 1)
        XCTAssertEqual(keep2Preview.reclaimedObjects, 0)
        XCTAssertEqual(keep2Preview.reclaimedBytes, 0)

        let keep2Result = try LibraryStore.cleanupVersions(VersionCleanupPolicy(keepLatest: 2), for: hero.id, in: index)
        XCTAssertEqual(keep2Result.removedVersions, 1)
        XCTAssertEqual(keep2Result.reclaimedObjects, 0)
        XCTAssertEqual(try LibraryStore.versionHistory(for: hero.id, in: index)?.versions.map(\.number), [2, 3])
        let heroV3Preview = try LibraryStore.versionPreviewURL(for: hero.id, version: 3, in: index)
        XCTAssertEqual(try sha256(heroV3Preview), try sha256(firstV1))

        // Age-based + keepLatest cleanup across whole library:
        // Backdate hero v2 (40 days old), icon v1 (50 days old), icon v2 (10 days old), and hero v3 (60 days old, CURRENT!).
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let nowMS = Int64(now.timeIntervalSince1970 * 1000)
        let dayMS: Int64 = 86_400_000
        let queue = try DatabaseQueue(path: index.path)
        try await queue.write { db in
            try db.execute(sql: "UPDATE asset_versions SET created_at = ? WHERE asset_id = ? AND version = 2",
                           arguments: [nowMS - 40 * dayMS, hero.id])
            try db.execute(sql: "UPDATE asset_versions SET created_at = ? WHERE asset_id = ? AND version = 3",
                           arguments: [nowMS - 60 * dayMS, hero.id])
            try db.execute(sql: "UPDATE asset_versions SET created_at = ? WHERE asset_id = ? AND version = 1",
                           arguments: [nowMS - 50 * dayMS, icon.id])
            try db.execute(sql: "UPDATE asset_versions SET created_at = ? WHERE asset_id = ? AND version = 2",
                           arguments: [nowMS - 10 * dayMS, icon.id])
            try db.execute(sql: "UPDATE asset_versions SET created_at = ? WHERE asset_id = ? AND version = 3",
                           arguments: [nowMS - 1 * dayMS, icon.id])
        }
        try queue.close()

        let iconHistoryBefore = try XCTUnwrap(LibraryStore.versionHistory(for: icon.id, in: index))
        let iconV1Size = iconHistoryBefore.versions[0].size
        let policy = VersionCleanupPolicy(keepLatest: 2, olderThanDays: 30)
        let libraryPreview = try LibraryStore.previewVersionCleanup(policy, in: index, now: now)
        XCTAssertEqual(libraryPreview.affectedAssets, 2)
        XCTAssertEqual(libraryPreview.removedVersions, 2) // hero v2 + icon v1; hero v3 is current so protected!
        XCTAssertEqual(libraryPreview.reclaimedObjects, 2)
        XCTAssertEqual(libraryPreview.reclaimedBytes, heroV2Size + iconV1Size)

        let heroV2ObjectURL = try LibraryStore.versionPreviewURL(for: hero.id, version: 2, in: index)
        let iconV1ObjectURL = try LibraryStore.versionPreviewURL(for: icon.id, version: 1, in: index)

        let cleaned = try LibraryStore.cleanupVersions(policy, in: index, now: now)
        XCTAssertEqual(cleaned.affectedAssets, libraryPreview.affectedAssets)
        XCTAssertEqual(cleaned.removedVersions, libraryPreview.removedVersions)
        XCTAssertEqual(cleaned.reclaimedObjects, libraryPreview.reclaimedObjects)
        XCTAssertEqual(cleaned.reclaimedBytes, libraryPreview.reclaimedBytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: heroV2ObjectURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: iconV1ObjectURL.path))
        XCTAssertEqual(try LibraryStore.versionHistory(for: hero.id, in: index)?.versions.map(\.number), [3])
        XCTAssertEqual(try LibraryStore.versionHistory(for: icon.id, in: index)?.versions.map(\.number), [2, 3])

        // Rebuild index from vault after cleanup to ensure versions/index.json and remaining objects are 100% consistent.
        let rebuilt = root.appendingPathComponent("rebuilt-after-cleanup.sqlite")
        let vault = try LibraryStore.open(index).vaultURL
        let recovery = try await LibraryStore.rebuildIndex(from: vault, to: rebuilt)
        XCTAssertTrue(recovery.problems.isEmpty, recovery.problems.joined(separator: "\n"))
        XCTAssertEqual(try LibraryStore.versionHistory(for: hero.id, in: rebuilt)?.versions.map(\.number), [3])
        XCTAssertEqual(try LibraryStore.versionHistory(for: icon.id, in: rebuilt)?.versions.map(\.number), [2, 3])
        XCTAssertEqual(try sha256(LibraryStore.versionPreviewURL(for: hero.id, version: 3, in: rebuilt)), try sha256(firstV1))
    }

    private func makeLibrary() throws -> (URL, URL) {
        let temporary = try XCTUnwrap(canonicalFileURL(FileManager.default.temporaryDirectory))
        let root = temporary.appendingPathComponent(newIdentifier(), isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return (root, try LibraryStore.create(in: root))
    }

    private func makeCategory(_ name: String, in index: URL) throws -> ProjectPlacement {
        let project = try XCTUnwrap(LibraryStore.changeProject(.create(name: name, defaults: false), in: index)?.projectID)
        guard case let .category(_, category) = try LibraryStore.changeProject(.createCategory(project: project, parent: nil, name: "UI"), in: index)
        else { throw CocoaError(.fileNoSuchFile) }
        return ProjectPlacement(project, category)
    }

    private func image(_ name: String, width: Int, type: UTType, in root: URL) throws -> URL {
        let output = root.appendingPathComponent(name)
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: 8, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: 8))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(output as CFURL, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return output
    }
}
