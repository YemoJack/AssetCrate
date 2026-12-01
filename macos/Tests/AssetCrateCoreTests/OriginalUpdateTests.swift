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
