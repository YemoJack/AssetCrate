@testable import AssetCrateCore
import AVFoundation
import Foundation
import GRDB
import ImageIO
import UniformTypeIdentifiers
import XCTest
import zlib

final class LibraryTests: XCTestCase {
    private func profile() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("assetcrate-native-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return try XCTUnwrap(canonicalFileURL(root))
    }

    private func createIndex(in profile: URL) throws -> (URL, DatabaseQueue) {
        let index = profile.appendingPathComponent(LibraryStore.indexName)
        let queue = try DatabaseQueue(path: index.path)
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE assets (
                    id TEXT PRIMARY KEY, name TEXT NOT NULL, file_path TEXT NOT NULL, mime_type TEXT NOT NULL,
                    size INTEGER NOT NULL, width INTEGER NOT NULL, height INTEGER NOT NULL, thumbnail_path TEXT NOT NULL,
                    review_status TEXT NOT NULL, rating INTEGER NOT NULL DEFAULT 0, favorite INTEGER NOT NULL DEFAULT 0,
                    notes TEXT NOT NULL DEFAULT '', tags_json TEXT NOT NULL DEFAULT '[]', imported_at INTEGER NOT NULL
                )
                """)
        }
        return (index, queue)
    }

    func testReadsLegacyIndexAndConfigWithoutModifyingEither() throws {
        let root = try profile()
        let (index, queue) = try createIndex(in: root)
        let original = root.appendingPathComponent("original.png")
        try Data([1]).write(to: original)
        let vault = root.appendingPathComponent("custom", isDirectory: true)
        let config = root.appendingPathComponent("config.json")
        try JSONEncoder().encode(["vaultPath": vault.path]).write(to: config)
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO assets (id, name, file_path, mime_type, size, width, height, thumbnail_path, review_status, tags_json, imported_at)
                VALUES ('old', '旧图', ?, 'image/png', 1, 10, 20, '', 'inbox', '["角色"]', 1000)
                """, arguments: [original.path])
        }
        let originalIndex = try Data(contentsOf: index)
        let originalConfig = try Data(contentsOf: config)

        let snapshot = try LibraryStore.open(index)
        let asset = try XCTUnwrap(snapshot.assets.first)
        XCTAssertEqual(snapshot.vaultURL.path, vault.path)
        XCTAssertEqual(asset.storageMode, "legacy_external")
        XCTAssertEqual(snapshot.matching(.unassigned, query: "角色").map(\.id), ["old"])
        XCTAssertEqual(snapshot.originalURL(for: asset)?.path, original.path)
        XCTAssertEqual(try LibraryStore.originalURL(for: asset.id, in: index)?.path, original.path)
        XCTAssertEqual(try Data(contentsOf: index), originalIndex)
        XCTAssertEqual(try Data(contentsOf: config), originalConfig)
        XCTAssertFalse(FileManager.default.fileExists(atPath: index.path + "-wal"))
    }

    func testReopensExistingElectronLibraryReadOnly() throws {
        guard let path = ProcessInfo.processInfo.environment["ASSETCRATE_VERIFY_ELECTRON_INDEX"] else {
            throw XCTSkip("Set ASSETCRATE_VERIFY_ELECTRON_INDEX to a populated Electron library index.")
        }
        let index = URL(fileURLWithPath: path)
        let before = try Data(contentsOf: index)
        let first = try LibraryStore.open(index)
        XCTAssertFalse(first.assets.isEmpty)
        let managed = first.assets.filter { $0.storageMode == "managed" }
        XCTAssertFalse(managed.isEmpty)
        for asset in managed {
            let original = try XCTUnwrap(first.originalURL(for: asset))
            XCTAssertNotNil(AssetImageIO.thumbnail(original, maxPixels: 128))
        }
        let reopened = try LibraryStore.open(index)
        XCTAssertEqual(reopened.assets, first.assets)
        XCTAssertEqual(reopened.projects, first.projects)
        XCTAssertEqual(reopened.categories, first.categories)
        XCTAssertEqual(reopened.projectCountByAsset, first.projectCountByAsset)
        XCTAssertEqual(try Data(contentsOf: index), before)
    }

    func testReadsCurrentProjectsAndRejectsFilesThatEscapeTheVault() throws {
        let root = try profile()
        let (index, queue) = try createIndex(in: root)
        let vault = root.appendingPathComponent("vault", isDirectory: true)
        let assets = vault.appendingPathComponent("assets", isDirectory: true)
        let directory = assets.appendingPathComponent("one", isDirectory: true)
        let thumbnails = root.appendingPathComponent("thumbnails", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: thumbnails, withIntermediateDirectories: true)
        let original = directory.appendingPathComponent("a.jpg")
        let thumbnail = thumbnails.appendingPathComponent("one.jpg")
        try Data([1]).write(to: original)
        try Data([1]).write(to: thumbnail)
        try queue.write { db in
            try db.execute(sql: """
                ALTER TABLE assets ADD COLUMN file_identity TEXT;
                ALTER TABLE assets ADD COLUMN shared INTEGER NOT NULL DEFAULT 0;
                ALTER TABLE assets ADD COLUMN storage_mode TEXT NOT NULL DEFAULT 'legacy_external';
                CREATE TABLE vault_location(id INTEGER PRIMARY KEY, root_path TEXT NOT NULL, assets_path TEXT NOT NULL);
                CREATE TABLE projects(id TEXT PRIMARY KEY, name TEXT NOT NULL, name_key TEXT NOT NULL, archived INTEGER NOT NULL);
                CREATE TABLE project_categories(id TEXT PRIMARY KEY, project_id TEXT NOT NULL, parent_id TEXT,
                    name TEXT NOT NULL, name_key TEXT NOT NULL);
                CREATE TABLE project_assets(project_id TEXT NOT NULL, asset_id TEXT NOT NULL, category_id TEXT);
                INSERT INTO projects VALUES ('p', '项目', '项目', 0);
                INSERT INTO project_categories VALUES ('parent', 'p', NULL, '角色', '角色'),
                    ('child', 'p', 'parent', '武将', '武将');
                INSERT INTO project_assets VALUES ('p', 'one', 'child');
                """)
            try db.execute(sql: "INSERT INTO vault_location VALUES (1, ?, ?)", arguments: [vault.path, assets.path])
            try db.execute(sql: """
                INSERT INTO assets (id, name, file_path, mime_type, size, width, height, thumbnail_path, review_status, shared, storage_mode, imported_at)
                VALUES ('one', 'a.jpg', ?, 'image/jpeg', 1, 10, 20, ?, 'approved', 1, 'managed', 1000)
                """, arguments: [original.path, thumbnail.path])
        }
        let snapshot = try LibraryStore.open(index)
        let asset = try XCTUnwrap(snapshot.assets.first)
        XCTAssertEqual(snapshot.projects.map(\.id), ["p"])
        XCTAssertEqual(snapshot.matching(.category("p", "parent"), query: "").map(\.id), ["one"])
        XCTAssertEqual(snapshot.matching(.all, query: "A.JPG").map(\.id), ["one"])
        XCTAssertTrue(snapshot.matching(.uncategorized("p"), query: "").isEmpty)
        XCTAssertEqual(snapshot.originalURL(for: asset)?.path, original.path)
        XCTAssertEqual(snapshot.thumbnailURL(for: asset)?.path, thumbnail.path)
        let external = root.appendingPathComponent("external.jpg")
        try Data([1]).write(to: external)
        for path in [original, thumbnail] {
            try FileManager.default.removeItem(at: path)
            try FileManager.default.createSymbolicLink(at: path, withDestinationURL: external)
        }
        XCTAssertNil(snapshot.originalURL(for: asset))
        XCTAssertNil(try LibraryStore.originalURL(for: asset.id, in: index))
        XCTAssertNil(snapshot.thumbnailURL(for: asset))
    }

    func testDiscoveryPrefersCurrentProfileAndMissingIndexIsNotCreated() throws {
        let root = try profile()
        let current = root.appendingPathComponent("AssetCrate")
        let legacy = root.appendingPathComponent("Electron")
        for candidate in [current, legacy] {
            try FileManager.default.createDirectory(at: candidate, withIntermediateDirectories: false)
        }
        let missing = current.appendingPathComponent(LibraryStore.indexName)
        XCTAssertNil(LibraryStore.discover(in: root))
        XCTAssertThrowsError(try LibraryStore.open(missing))
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
        let (oldIndex, _) = try createIndex(in: legacy)
        XCTAssertEqual(LibraryStore.discover(in: root)?.path, oldIndex.path)
        let (newIndex, _) = try createIndex(in: current)
        XCTAssertEqual(LibraryStore.discover(in: root)?.path, newIndex.path)
    }

    private static let png = Data(base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAAAwAAAAHCAYAAAA8sqwkAAAAFklEQVR4nGN0KDlRy0ACYCJF8YjVAACqAQIHwW30SQAAAABJRU5ErkJggg==")!

    func testManagedImportDecodesFormatsDeduplicatesAndPreservesAlpha() throws {
        let root = try profile()
        let (index, queue) = try createIndex(in: root)
        try queue.close()
        let incoming = root.appendingPathComponent("incoming")
        try FileManager.default.createDirectory(at: incoming, withIntermediateDirectories: false)
        let png = incoming.appendingPathComponent("one.png")
        try Self.png.write(to: png)
        try Self.png.write(to: incoming.appendingPathComponent("duplicate.png"))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(Self.png as CFData, nil))
        let jpegURL = incoming.appendingPathComponent("one.JPEG")
        let jpeg = try XCTUnwrap(CGImageDestinationCreateWithURL(jpegURL as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImageFromSource(jpeg, source, 0, nil)
        XCTAssertTrue(CGImageDestinationFinalize(jpeg))
        let webp = try XCTUnwrap(Data(base64Encoded: "UklGRl4AAABXRUJQVlA4WAoAAAAQAAAACwAABgAAQUxQSAoAAAABB9C+iAhERP8DVlA4IC4AAADQAQCdASoMAAcAAUAmJaACdLoB+AADsAD+6Wkf+hJ+CT8En7p//xZyMR2XgAAA"))
        let gif = try XCTUnwrap(Data(base64Encoded: "R0lGODdhDAAHAIEAAEB0yAAAAAAAAAAAACwAAAAADAAHAAAIEQABCBxIsKDBgwgTKlzI0GBAADs="))
        try webp.write(to: incoming.appendingPathComponent("one.webp"))
        try gif.write(to: incoming.appendingPathComponent("one.gif"))
        try Data("not an image".utf8).write(to: incoming.appendingPathComponent("broken.png"))

        let result = try LibraryStore.importFiles([incoming], into: index)
        XCTAssertEqual(result.imported, 4)
        XCTAssertEqual(result.skipped, 2)
        XCTAssertEqual(result.failed, 0)
        let snapshot = try LibraryStore.open(index)
        XCTAssertEqual(Set(snapshot.assets.map(\.mimeType)), ["image/png", "image/jpeg", "image/webp", "image/gif"])
        XCTAssertTrue(snapshot.assets.allSatisfy { $0.width == 12 && $0.height == 7 })
        XCTAssertTrue(snapshot.assets.allSatisfy { snapshot.originalURL(for: $0) != nil && snapshot.thumbnailURL(for: $0) != nil })
        XCTAssertTrue(snapshot.assets.allSatisfy { asset in
            asset.path.hasPrefix(root.path + "/vault/assets/")
                && canonicalFileURL(URL(fileURLWithPath: asset.path))?.path == asset.path
        })
        let pngAsset = try XCTUnwrap(snapshot.assets.first { $0.mimeType == "image/png" })
        let thumbURL = try XCTUnwrap(snapshot.thumbnailURL(for: pngAsset))
        let thumbnail = try XCTUnwrap(AssetImageIO.thumbnail(thumbURL, maxPixels: 400))
        XCTAssertTrue([.first, .last, .premultipliedFirst, .premultipliedLast].contains(thumbnail.alphaInfo))
        XCTAssertTrue(FileManager.default.fileExists(atPath: png.path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: snapshot.assetsURL.path).count, 4)
        let read = try DatabaseQueue(path: index.path)
        try read.read { db in
            XCTAssertEqual(try String.fetchOne(db, sql: "PRAGMA journal_mode"), "wal")
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM assetcrate_pending_imports"), 0)
        }
    }

    func testProjectImportRollsBackOnLinkFailureAndRecoversInterruptedFiles() throws {
        let root = try profile()
        let (index, queue) = try createIndex(in: root)
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE projects(id TEXT PRIMARY KEY, name TEXT, name_key TEXT, archived INTEGER);
                CREATE TABLE project_categories(id TEXT PRIMARY KEY, project_id TEXT, parent_id TEXT,
                    name TEXT, name_key TEXT);
                CREATE TABLE project_assets(project_id TEXT, asset_id TEXT, category_id TEXT, added_at INTEGER,
                    PRIMARY KEY(project_id, asset_id));
                INSERT INTO projects VALUES ('p', '项目', '项目', 0);
                INSERT INTO project_categories VALUES ('c', 'p', NULL, '分类', '分类');
                CREATE TRIGGER fail_link BEFORE INSERT ON project_assets BEGIN SELECT RAISE(ABORT, 'fixture failure'); END;
                """)
        }
        try queue.close()
        let source = root.appendingPathComponent("test.png")
        try Self.png.write(to: source)
        let failed = try LibraryStore.importFiles([source], into: index, scope: .category("p", "c"))
        XCTAssertEqual(failed.failed, 1)
        let empty = try LibraryStore.open(index)
        XCTAssertTrue(empty.assets.isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: empty.assetsURL.path), [])
        let thumbnails = root.appendingPathComponent("thumbnails")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: thumbnails.path), [])

        let pending = UUID().uuidString.lowercased()
        let abandoned = empty.assetsURL.appendingPathComponent(pending)
        let orphanThumb = thumbnails.appendingPathComponent(pending + ".png")
        try FileManager.default.createDirectory(at: abandoned, withIntermediateDirectories: false)
        try Self.png.write(to: abandoned.appendingPathComponent("orphan.png"))
        try Self.png.write(to: orphanThumb)
        let writer = try DatabaseQueue(path: index.path)
        try writer.write { db in
            try db.execute(sql: """
                DROP TRIGGER fail_link;
                INSERT INTO assetcrate_pending_imports VALUES (?, 'orphan.png', 'png');
                """, arguments: [pending])
        }
        try writer.close()
        XCTAssertEqual(try LibraryStore.importFiles([source], into: index, scope: .category("p", "c")).imported, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: abandoned.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanThumb.path))
        let saved = try LibraryStore.open(index)
        XCTAssertEqual(saved.matching(.category("p", "c"), query: "").count, 1)
        XCTAssertEqual(try LibraryStore.importFiles([source], into: index, scope: .project("p")).skipped, 1)
        XCTAssertEqual(try LibraryStore.open(index).memberships.first?.categoryID, "c")
    }

    func testWriteLeaseBlocksAnotherImportAndMovePreservesSourceOnTrashFailure() throws {
        let root = try profile()
        let (index, queue) = try createIndex(in: root)
        try queue.close()
        let source = root.appendingPathComponent("test.png")
        try Self.png.write(to: source)
        try LibraryWriteLease.withExclusiveAccess(to: index) {
            XCTAssertThrowsError(try LibraryStore.importFiles([source], into: index)) { error in
                XCTAssertEqual(error as? ImportError, .libraryInUse)
            }
            XCTAssertTrue(try LibraryStore.open(index).assets.isEmpty)
        }
        let result = try LibraryStore.importFiles([source], into: index, mode: .move, scope: .all) { file in
            XCTAssertEqual(file.path, source.path)
            let saved = try LibraryStore.open(index)
            XCTAssertEqual(saved.assets.count, 1)
            XCTAssertNotNil(saved.originalURL(for: saved.assets[0]))
            throw CocoaError(.fileWriteNoPermission)
        }
        XCTAssertEqual(result.imported, 1)
        XCTAssertEqual(result.failed, 0)
        XCTAssertEqual(result.messages.count, 1)
        XCTAssertEqual(try Data(contentsOf: source), Self.png)
    }

    func testProjectChangesAndExportSurviveClosingAndReopeningIndex() throws {
        let root = try profile()
        let index = try LibraryStore.create(in: root)
        XCTAssertThrowsError(try LibraryStore.create(in: root))
        let one = root.appendingPathComponent("first.png")
        let two = root.appendingPathComponent("second.png")
        try Self.png.write(to: one)
        try (Self.png + Data([0])).write(to: two)
        XCTAssertEqual(try LibraryStore.importFiles([one, two], into: index).imported, 2)
        let original = try LibraryStore.open(index)
        let first = try XCTUnwrap(original.assets.first { $0.name == "first.png" })
        let second = try XCTUnwrap(original.assets.first { $0.name == "second.png" })
        let project = try XCTUnwrap(LibraryStore.changeProject(.create(name: "游戏", defaults: false), in: index)?.projectID)
        let other = try XCTUnwrap(LibraryStore.changeProject(.create(name: "图库", defaults: true), in: index)?.projectID)
        try LibraryStore.changeProject(.rename(project: other, name: "参考"), in: index)
        guard case .category(_, let parent) = try LibraryStore.changeProject(
            .createCategory(project: project, parent: nil, name: "角色"), in: index
        ), case .category(_, let child) = try LibraryStore.changeProject(
            .createCategory(project: project, parent: parent, name: "主角"), in: index
        ) else { return XCTFail("Expected nested categories") }
        XCTAssertThrowsError(try LibraryStore.changeProject(
            .editCategory(project: project, category: parent, parent: child, name: "角色"), in: index
        ))
        try LibraryStore.changeProject(.assign(assets: [first.id, second.id], to: [
            ProjectPlacement(project, child), ProjectPlacement(other),
        ]), in: index)
        try LibraryStore.changeProject(.archive(project: other, archived: true), in: index)
        XCTAssertThrowsError(try LibraryStore.changeProject(
            .assign(assets: [first.id], to: [ProjectPlacement(other)]), in: index
        ))
        try LibraryStore.changeProject(.archive(project: other, archived: false), in: index)
        try LibraryStore.changeAssets([.rating(4), .favorite(true), .review(.approved), .notes("备注内容"),
                                       .tags([" 透明 ", "透明", ""])], ids: [first.id], in: index)
        XCTAssertThrowsError(try LibraryStore.changeAssets([.favorite(false), .rating(6)], ids: [first.id], in: index))
        let loaded = try LibraryStore.open(index)
        XCTAssertEqual(loaded.projects.first { $0.id == other }?.name, "参考")
        XCTAssertEqual(loaded.categories.filter { $0.projectID == other }.count, 4)
        XCTAssertEqual(Set(loaded.matching(.category(project, parent), query: "").map(\.id)), [first.id, second.id])
        let updated = try XCTUnwrap(loaded.matching(.favorites, query: "备注内容").first)
        XCTAssertEqual(updated.rating, 4)
        XCTAssertEqual(updated.reviewStatus, "approved")
        XCTAssertEqual(updated.tags, ["透明"])
        XCTAssertEqual(loaded.projectCountByAsset[first.id], 2)
        try LibraryStore.changeAssets([.addTags(["  新标签 ", "透明", "", "新标签"]), .removeTag("透明"), .addTags([])],
                                      ids: [first.id], in: index)
        let editedTags = try XCTUnwrap(LibraryStore.open(index).assets.first { $0.id == first.id })
        XCTAssertEqual(editedTags.tags, ["新标签"])
        XCTAssertEqual(editedTags.notes, "备注内容")
        let output = root.appendingPathComponent("deliveries")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        XCTAssertEqual(try LibraryStore.exportAssets([first.id], scope: .project(project),
                                                      in: index, to: output).completed, 1)
        XCTAssertEqual(try LibraryStore.exportAssets(nil, scope: .project(project), in: index, to: output).completed, 2)
        let nested = output.appendingPathComponent("游戏/角色/主角")
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: nested.path)),
                       ["first.png", "first (1).png", "second.png"])
        try LibraryStore.changeProject(.deleteCategory(project: project, category: parent), in: index)
        var edited = try LibraryStore.open(index)
        XCTAssertEqual(edited.matching(.uncategorized(project), query: "").count, 2)
        try LibraryStore.changeProject(.unassign(assets: [first.id], project: project), in: index)
        try LibraryStore.changeProject(.delete(project: project), in: index)
        edited = try LibraryStore.open(index)
        XCTAssertEqual(edited.matching(.project(other), query: "").count, 2)
        XCTAssertEqual(edited.projects.map(\.id), [other])
    }

    func testReopenLegacyFileAfterRenameAndMigrateWithoutReplacingRecord() throws {
        let root = try profile()
        let (index, queue) = try createIndex(in: root)
        let source = root.appendingPathComponent("legacy.png")
        let moved = root.appendingPathComponent("renamed.png")
        let replacement = root.appendingPathComponent("replacement.png")
        try Self.png.write(to: source)
        try (Self.png + Data([0])).write(to: replacement)
        let state = FileState(try XCTUnwrap(statIfPresent(source)))
        try queue.write { db in
            try db.execute(sql: "ALTER TABLE assets ADD COLUMN file_identity TEXT")
            try db.execute(sql: """
                INSERT INTO assets(id, name, file_path, mime_type, size, width, height, thumbnail_path, review_status,
                                   rating, notes, tags_json, imported_at, file_identity)
                VALUES ('legacy', 'legacy.png', ?, 'image/png', 0, 12, 7, '', 'approved', 5, 'imported in Electron', '["tag"]', 1, ?),
                       ('missing', 'missing.png', ?, 'image/png', 0, 0, 0, '', 'inbox', 0, '', '[]', 2, NULL)
                """, arguments: [source.path, state.identity, root.appendingPathComponent("missing.png").path])
        }
        try queue.close()
        try FileManager.default.moveItem(at: source, to: moved)
        XCTAssertEqual(try LibraryStore.locateLegacyOriginal("legacy", in: index)?.path, moved.path)
        XCTAssertNil(try LibraryStore.locateLegacyOriginal("missing", in: index))
        let project = try XCTUnwrap(LibraryStore.changeProject(.create(name: "旧项目", defaults: false), in: index)?.projectID)
        try LibraryStore.changeProject(.assign(assets: ["legacy"], to: [ProjectPlacement(project)]), in: index)
        let migration = try LibraryStore.migrateLegacyAssets(in: index)
        XCTAssertEqual(migration.imported, 1)
        XCTAssertEqual(migration.missing, 1)
        XCTAssertEqual(migration.failed, 0)
        try LibraryStore.relinkLegacyOriginal("missing", to: replacement, in: index)
        let library = try LibraryStore.open(index)
        let old = try XCTUnwrap(library.matching(.project(project), query: "tag").first)
        XCTAssertEqual(old.id, "legacy")
        XCTAssertEqual(old.storageMode, "managed")
        XCTAssertEqual(old.rating, 5)
        XCTAssertEqual(old.notes, "imported in Electron")
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(library.originalURL(for: old))), Self.png)
        XCTAssertEqual(try Data(contentsOf: moved), Self.png)
        let linked = try XCTUnwrap(library.assets.first { $0.id == "missing" })
        XCTAssertEqual(linked.path, replacement.path)
        XCTAssertEqual(linked.storageMode, "legacy_external")
        XCTAssertNotNil(library.thumbnailURL(for: linked))
    }

    func testVaultMoveRollsBackFilesOnSQLiteFailureAndKeepsUnrelatedFiles() throws {
        let root = try profile()
        let index = try LibraryStore.create(in: root)
        let source = root.appendingPathComponent("picture.png")
        try Self.png.write(to: source)
        XCTAssertEqual(try LibraryStore.importFiles([source], into: index).imported, 1)
        let library = try LibraryStore.open(index)
        let asset = try XCTUnwrap(library.assets.first)
        let unrelated = library.assetsURL.appendingPathComponent("keep")
        try Data([0]).write(to: unrelated)
        let destination = root.appendingPathComponent("new-vault")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let db = try DatabaseQueue(path: index.path)
        try db.write { try $0.execute(sql: """
            CREATE TRIGGER fail_move BEFORE UPDATE OF file_path ON assets BEGIN SELECT RAISE(ABORT, 'fixture failure'); END;
            """) }
        XCTAssertThrowsError(try LibraryStore.relocateVault(in: index, to: destination))
        XCTAssertEqual(try LibraryStore.open(index).assets.first?.path, asset.path)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
        XCTAssertFalse(try LibraryStore.open(index).hasPendingVaultMove)
        try db.write { try $0.execute(sql: "DROP TRIGGER fail_move") }
        let marker = ".assetcrate-move-\(UUID().uuidString)"
        let stagedAssets = destination.appendingPathComponent("assets", isDirectory: true)
        let abandoned = stagedAssets.appendingPathComponent(asset.id, isDirectory: true)
        try FileManager.default.createDirectory(at: abandoned, withIntermediateDirectories: true)
        try Self.png.write(to: abandoned.appendingPathComponent(asset.name))
        try Data(marker.utf8).write(to: stagedAssets.appendingPathComponent(marker))
        try db.write { database in
            try database.execute(sql: "INSERT INTO assetcrate_vault_move VALUES (1, ?, ?, ?, 0)",
                                 arguments: [marker, library.assetsURL.path, destination.path])
            try database.execute(sql: """
                INSERT INTO assetcrate_vault_move_entries (asset_id, filename, source_state) VALUES (?, ?, 'test')
                """, arguments: [asset.id, asset.name])
        }
        try db.close()
        XCTAssertTrue(try LibraryStore.open(index).hasPendingVaultMove)
        XCTAssertTrue(try LibraryStore.finishVaultMove(in: index).problems.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagedAssets.path))
        let result = try LibraryStore.relocateVault(in: index, to: destination)
        XCTAssertEqual(result.copied, 1)
        XCTAssertTrue(result.problems.isEmpty)
        let relocated = try LibraryStore.open(index)
        let original = try XCTUnwrap(relocated.assets.first)
        XCTAssertEqual(original.id, asset.id)
        XCTAssertEqual(relocated.vaultURL.path, destination.path)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(relocated.originalURL(for: original))), Self.png)
        XCTAssertFalse(FileManager.default.fileExists(atPath: asset.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path))
        XCTAssertFalse(relocated.hasPendingVaultMove)
    }

    func testCrossVolumeMoveAndRemount() throws {
        guard ProcessInfo.processInfo.environment["ASSETCRATE_VERIFY_DISK_IMAGE"] == "1" else {
            throw XCTSkip("Set ASSETCRATE_VERIFY_DISK_IMAGE=1 to mount a temporary APFS image.")
        }
        let root = try profile()
        let index = try LibraryStore.create(in: root)
        let disk = root.appendingPathComponent("fixture.dmg")
        let mount = root.appendingPathComponent("mounted", isDirectory: true)
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: false)
        func hdiutil(_ arguments: [String]) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
            process.arguments = arguments
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw CocoaError(.fileReadUnknown) }
        }
        try hdiutil(["create", "-size", "128m", "-fs", "APFS", "-volname", "AssetCrate QA", disk.path])
        let attach = ["attach", "-nobrowse", "-mountpoint", mount.path, disk.path]
        try hdiutil(attach)
        defer { try? hdiutil(["detach", mount.path]) }
        let target = mount.appendingPathComponent("asset-vault", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        let first = root.appendingPathComponent("first.png")
        let second = root.appendingPathComponent("second.png")
        try Self.png.write(to: first)
        try (Self.png + Data([0])).write(to: second)
        XCTAssertEqual(try LibraryStore.importFiles([first], into: index).imported, 1)
        let old = try XCTUnwrap(LibraryStore.open(index).assets.first)
        XCTAssertEqual(try LibraryStore.relocateVault(in: index, to: target).copied, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        var trash: NSURL?
        defer { if let trash { try? FileManager.default.removeItem(at: trash as URL) } }
        let move = try LibraryStore.importFiles([second], into: index, mode: .move, scope: .all) { source in
            try FileManager.default.trashItem(at: source, resultingItemURL: &trash)
        }
        XCTAssertEqual(move.imported, 1)
        XCTAssertTrue(move.messages.isEmpty, move.messages.joined(separator: "\n"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.path))
        let relocated = try LibraryStore.open(index)
        XCTAssertNotEqual(try XCTUnwrap(statIfPresent(root)).st_dev, try XCTUnwrap(statIfPresent(target)).st_dev)
        XCTAssertEqual(relocated.assets.count, 2)
        XCTAssertTrue(relocated.assets.allSatisfy { relocated.originalURL(for: $0) != nil })
        try hdiutil(["detach", mount.path])
        let offline = try LibraryStore.open(index)
        XCTAssertTrue(offline.assets.allSatisfy { offline.originalURL(for: $0) == nil })
        let unavailable = try LibraryStore.deleteAssets([old.id], in: index)
        XCTAssertEqual(unavailable.completed, 0)
        try hdiutil(attach)
        let reopened = try LibraryStore.open(index)
        XCTAssertEqual(reopened.vaultURL.path, target.path)
        XCTAssertEqual(Set(reopened.assets.map(\.id)), Set(relocated.assets.map(\.id)))
        XCTAssertTrue(reopened.assets.allSatisfy { reopened.originalURL(for: $0) != nil })
    }

    func testDeleteKeepsManagedRecordOnTrashFailureAndPNGCopyKeepsAlpha() throws {
        let root = try profile()
        let index = try LibraryStore.create(in: root)
        let source = root.appendingPathComponent("picture.png")
        try Self.png.write(to: source)
        let project = try XCTUnwrap(LibraryStore.changeProject(.create(name: "项目", defaults: false), in: index)?.projectID)
        let scope = LibraryScope.project(project)
        XCTAssertEqual(try LibraryStore.importFiles([source], into: index, scope: scope).imported, 1)
        let library = try LibraryStore.open(index)
        let asset = try XCTUnwrap(library.assets.first)
        let file = try XCTUnwrap(library.originalURL(for: asset))
        let png = try XCTUnwrap(AssetImageIO.pngData(file))
        let decoded = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(decoded, 0, nil))
        XCTAssertEqual(image.width, 12)
        XCTAssertEqual(image.height, 7)
        XCTAssertTrue([.first, .last, .premultipliedFirst, .premultipliedLast].contains(image.alphaInfo))
        let failed = try LibraryStore.deleteAssets([asset.id], in: index) { _ in throw CocoaError(.fileWriteNoPermission) }
        XCTAssertEqual(failed.completed, 0)
        XCTAssertEqual(try LibraryStore.open(index).matching(scope, query: "").first?.id, asset.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        let success = try LibraryStore.deleteAssets([asset.id], in: index) { staged in
            XCTAssertEqual(try Data(contentsOf: staged), Self.png)
            try FileManager.default.removeItem(at: staged)
        }
        XCTAssertEqual(success.completed, 1)
        let after = try LibraryStore.open(index)
        XCTAssertTrue(after.assets.isEmpty)
        XCTAssertTrue(after.memberships.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.deletingLastPathComponent().appendingPathComponent("metadata.json").path))
    }

    func testDeletingArchivedProjectTrashesOnlyExclusiveAssetsAndCanRetry() throws {
        let root = try profile()
        let index = try LibraryStore.create(in: root)
        let project = try XCTUnwrap(LibraryStore.changeProject(.create(name: "归档项目", defaults: true), in: index)?.projectID)
        let other = try XCTUnwrap(LibraryStore.changeProject(.create(name: "共享项目", defaults: false), in: index)?.projectID)
        let category = try XCTUnwrap(try LibraryStore.open(index).categories.first)
        let paths = ["unique.png", "shared.png", "unassigned.png"].map { root.appendingPathComponent($0) }
        for (offset, path) in paths.enumerated() { try (Self.png + Data([UInt8(offset)])).write(to: path) }
        XCTAssertEqual(try LibraryStore.importFiles(paths, into: index).imported, 3)
        let before = try LibraryStore.open(index)
        let unique = try XCTUnwrap(before.assets.first { $0.name == "unique.png" })
        let shared = try XCTUnwrap(before.assets.first { $0.name == "shared.png" })
        let uniqueFile = try XCTUnwrap(before.originalURL(for: unique))
        let sharedFile = try XCTUnwrap(before.originalURL(for: shared))

        let legacyFile = root.appendingPathComponent("legacy.png")
        try Self.png.write(to: legacyFile)
        let queue = try DatabaseQueue(path: index.path)
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO assets (id, name, file_path, mime_type, size, width, height, thumbnail_path, review_status,
                                    rating, notes, tags_json, imported_at, storage_mode)
                VALUES ('legacy', 'legacy.png', ?, 'image/png', 0, 12, 7, '', 'inbox', 0, '', '[]', 0, 'legacy_external')
                """, arguments: [legacyFile.path])
        }
        try queue.close()
        try LibraryStore.changeProject(.assign(assets: [unique.id, shared.id, "legacy"], to: [ProjectPlacement(project, category.id)]), in: index)
        try LibraryStore.changeProject(.assign(assets: [shared.id], to: [ProjectPlacement(other)]), in: index)
        XCTAssertThrowsError(try LibraryStore.deleteArchivedProject(project, in: index) { _ in XCTFail("Active project should stay intact") })
        try LibraryStore.changeProject(.archive(project: project, archived: true), in: index)
        try LibraryStore.changeProject(.archive(project: other, archived: true), in: index)

        let failed = try LibraryStore.deleteArchivedProject(project, in: index) { staged in
            if staged.lastPathComponent == "unique.png" { throw CocoaError(.fileWriteNoPermission) }
            XCTAssertEqual(staged.lastPathComponent, "legacy.png")
            try FileManager.default.removeItem(at: staged)
        }
        XCTAssertEqual(failed.completed, 1)
        XCTAssertEqual(failed.problems.count, 1)
        let remaining = try LibraryStore.open(index)
        XCTAssertEqual(remaining.projects.first { $0.id == project }?.archived, true)
        XCTAssertEqual(Set(remaining.matching(.project(project), query: "").map(\.id)), [unique.id, shared.id])
        XCTAssertTrue(FileManager.default.fileExists(atPath: uniqueFile.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyFile.path))

        let success = try LibraryStore.deleteArchivedProject(project, in: index) { staged in
            XCTAssertEqual(staged.lastPathComponent, "unique.png")
            try FileManager.default.removeItem(at: staged)
        }
        XCTAssertEqual(success.completed, 1)
        XCTAssertTrue(success.problems.isEmpty)
        let after = try LibraryStore.open(index)
        XCTAssertFalse(after.projects.contains { $0.id == project })
        XCTAssertFalse(after.categories.contains { $0.projectID == project })
        XCTAssertEqual(after.matching(.project(other), query: "").map(\.id), [shared.id])
        XCTAssertEqual(Set(after.assets.map(\.name)), ["shared.png", "unassigned.png"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: sharedFile.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: uniqueFile.path))
    }

    func testAgentBatchRequiresHumanApprovalAndUndoesOnlyItsChanges() throws {
        let root = try profile()
        let index = try LibraryStore.create(in: root)
        let project = try XCTUnwrap(LibraryStore.changeProject(.create(name: "游戏", defaults: true), in: index)?.projectID)
        let category = try XCTUnwrap(try LibraryStore.open(index).categories.first)
        let originals = [root.appendingPathComponent("first.png"), root.appendingPathComponent("second.png")]
        for (offset, original) in originals.enumerated() { try (Self.png + Data([UInt8(offset)])).write(to: original) }
        XCTAssertEqual(try LibraryStore.importFiles(originals, into: index).imported, 2)
        let initial = try LibraryStore.open(index)
        let ids = initial.assets.map(\.id).sorted()
        try LibraryStore.changeAssets([.tags(["existing"])], ids: Set(ids), in: index)

        let data = try JSONSerialization.data(withJSONObject: [
            "assetIds": ids, "addTags": ["woodland"], "reviewStatus": "approved",
            "placement": ["projectId": project, "categoryId": category.id],
        ])
        let request = try JSONDecoder().decode(AgentChangeRequest.self, from: data)
        let pending = try LibraryStore.proposeAgentChanges(request, in: index)
        XCTAssertEqual(pending.assetCount, 2)
        XCTAssertEqual(pending.projects.map(\.id), [project])
        XCTAssertTrue(pending.approvalDetails(undo: false).contains("woodland"))
        XCTAssertTrue(try LibraryStore.open(index).memberships.isEmpty)
        XCTAssertThrowsError(try LibraryStore.executeAgentBatch(pending.id, undo: false, in: index))
        try LibraryStore.reviewAgentBatch(pending, approve: true, in: index)
        try LibraryStore.changeAssets([.tags(["changed while awaiting apply"])], ids: [ids[1]], in: index)
        XCTAssertThrowsError(try LibraryStore.executeAgentBatch(pending.id, undo: false, in: index))
        let conflicted = try LibraryStore.open(index)
        XCTAssertEqual(conflicted.assets.first { $0.id == ids[0] }?.tags, ["existing"])
        XCTAssertTrue(conflicted.memberships.isEmpty)

        let batch = try LibraryStore.proposeAgentChanges(request, in: index)
        try LibraryStore.reviewAgentBatch(batch, approve: true, in: index)
        let applied = try LibraryStore.executeAgentBatch(batch.id, undo: false, in: index)
        XCTAssertEqual(applied.status, .applied)
        XCTAssertEqual(try LibraryStore.executeAgentBatch(batch.id, undo: false, in: index).status, .applied)
        let changed = try LibraryStore.open(index)
        XCTAssertTrue(changed.assets.allSatisfy { $0.tags.contains("woodland") && $0.reviewStatus == "approved" })
        XCTAssertEqual(changed.memberships.map(\.categoryID), [category.id, category.id])
        for asset in changed.assets {
            let metadata = URL(fileURLWithPath: asset.path).deletingLastPathComponent().appendingPathComponent("metadata.json")
            XCTAssertTrue(try String(contentsOf: metadata, encoding: .utf8).contains("woodland"))
        }

        try LibraryStore.changeAssets([.notes("later native edit")], ids: [ids[0]], in: index)
        XCTAssertThrowsError(try LibraryStore.executeAgentBatch(batch.id, undo: true, in: index))
        try LibraryStore.reviewAgentBatch(applied, approve: true, in: index)
        XCTAssertEqual(try LibraryStore.executeAgentBatch(batch.id, undo: true, in: index).status, .undone)
        XCTAssertEqual(try LibraryStore.executeAgentBatch(batch.id, undo: true, in: index).status, .undone)
        let restored = try LibraryStore.open(index)
        XCTAssertTrue(restored.memberships.isEmpty)
        XCTAssertEqual(restored.assets.first { $0.id == ids[0] }?.notes, "later native edit")
        XCTAssertEqual(restored.assets.first { $0.id == ids[1] }?.tags, ["changed while awaiting apply"])
        let verify = try DatabaseQueue(path: index.path)
        XCTAssertEqual(try verify.read { try String.fetchOne($0, sql: "PRAGMA integrity_check") }, "ok")
    }

    func testLegacyAgentBatchesRetainOnlyActionableChanges() throws {
        let root = try profile()
        let index = try LibraryStore.create(in: root)
        let image = root.appendingPathComponent("asset.png")
        try Self.png.write(to: image)
        XCTAssertEqual(try LibraryStore.importFiles([image], into: index).imported, 1)
        let asset = try XCTUnwrap(LibraryStore.open(index).assets.first)
        let request = try JSONDecoder().decode(AgentChangeRequest.self, from: JSONSerialization.data(withJSONObject: [
            "assetIds": [asset.id], "rating": 4,
        ]))
        let batch = try LibraryStore.proposeAgentChanges(request, in: index)
        let retiredID = newIdentifier()
        var mixed = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(batch)) as? [String: Any])
        var entry = try XCTUnwrap((mixed["entries"] as? [[String: Any]])?.first)
        entry["before"] = ["shared": false, "rating": 0]
        entry["after"] = ["shared": true, "rating": 4]
        mixed["entries"] = [entry]
        var retired = mixed
        retired["id"] = retiredID
        entry["before"] = ["shared": false]
        entry["after"] = ["shared": true]
        retired["entries"] = [entry]
        let writer = try DatabaseQueue(path: index.path)
        try writer.write { db in
            try db.execute(sql: "ALTER TABLE assets ADD COLUMN shared INTEGER NOT NULL DEFAULT 0")
            try db.execute(sql: "UPDATE assetcrate_agent_batches SET proposal = ? WHERE id = ?",
                           arguments: [try JSONSerialization.data(withJSONObject: mixed), batch.id])
            try db.execute(sql: "INSERT INTO assetcrate_agent_batches(id, created_at, proposal, status) VALUES (?, ?, ?, 'approved')",
                           arguments: [retiredID, batch.createdAt, try JSONSerialization.data(withJSONObject: retired)])
        }
        let reviewable = try LibraryStore.reviewableAgentBatches(in: index)
        XCTAssertEqual(reviewable.map(\.id), [batch.id])
        XCTAssertThrowsError(try LibraryStore.executeAgentBatch(retiredID, undo: false, in: index))
        try LibraryStore.reviewAgentBatch(try XCTUnwrap(reviewable.first), approve: true, in: index)
        let applied = try LibraryStore.executeAgentBatch(batch.id, undo: false, in: index)
        XCTAssertEqual(try LibraryStore.open(index).assets.first?.rating, 4)
        try LibraryStore.reviewAgentBatch(applied, approve: true, in: index)
        _ = try LibraryStore.executeAgentBatch(batch.id, undo: true, in: index)
        XCTAssertEqual(try LibraryStore.open(index).assets.first?.rating, 0)
        XCTAssertEqual(try writer.read { try Int.fetchOne($0, sql: "SELECT shared FROM assets") }, 0)
    }

    func testSyncApprovedAssetsAndRecoverFromPortableMetadataAfterIndexLoss() throws {
        let root = try profile()
        let destination = root.appendingPathComponent("game/public/assets", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let index = try LibraryStore.create(in: root)
        let project = try XCTUnwrap(LibraryStore.changeProject(.create(name: "游戏", defaults: false), in: index)?.projectID)
        try LibraryStore.changeProject(.createCategory(project: project, parent: nil, name: "角色"), in: index)
        let parent = try XCTUnwrap(try LibraryStore.open(index).categories.first)
        try LibraryStore.changeProject(.createCategory(project: project, parent: parent.id, name: "大将"), in: index)
        let subcategory = try XCTUnwrap(try LibraryStore.open(index).categories.first { $0.parentID == parent.id })
        let originals = try (0..<3).map { item in
            let directory = root.appendingPathComponent("source-\(item)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            let source = directory.appendingPathComponent("关羽.png")
            try (Self.png + Data([UInt8(item)])).write(to: source)
            return source
        }
        XCTAssertEqual(try LibraryStore.importFiles(originals, into: index, scope: .category(project, subcategory.id)).imported, 3)
        let all = try LibraryStore.open(index)
        let assets = all.assets.sorted { $0.id < $1.id }
        let accepted = Set([assets[0].id, assets[1].id])
        try LibraryStore.changeAssets([.review(.approved), .tags(["角色"]), .rating(4), .notes("用作原型")], ids: accepted, in: index)
        try LibraryStore.changeAssets([.favorite(true)], ids: [assets[1].id], in: index)

        let scope = "游戏/角色/大将"
        let occupied = destination.appendingPathComponent(scope, isDirectory: true)
        try FileManager.default.createDirectory(at: occupied, withIntermediateDirectories: true)
        let handEdited = occupied.appendingPathComponent("关羽.png")
        try Data("manual file".utf8).write(to: handEdited)
        func sync(_ format: ResourceManifestFormat) throws -> ProjectSyncResult {
            try LibraryStore.syncProject(.init(projectId: project, categoryId: parent.id, destination: destination.path,
                                               manifest: format), in: index)
        }
        let first = try sync(.json)
        XCTAssertEqual(first.resources.count, 2)
        XCTAssertEqual(first.copied, 2)
        XCTAssertTrue(first.problems.isEmpty)
        XCTAssertEqual(Set(first.resources.map(\.path)), ["\(scope)/关羽 (1).png", "\(scope)/关羽 (2).png"])
        XCTAssertEqual(try String(contentsOf: handEdited, encoding: .utf8), "manual file")
        XCTAssertEqual(try sync(.json).reused, 2)
        let typescript = try sync(.typescript)
        XCTAssertEqual(Set(typescript.resources.map(\.assetId)), accepted)
        let swift = try sync(.swift)
        for manifest in [first, typescript, swift] {
            let url = destination.appendingPathComponent(try XCTUnwrap(manifest.manifestPath))
            XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).contains(assets[0].id))
        }

        let beforeLoss = try LibraryStore.open(index)
        let legacySidecar = URL(fileURLWithPath: assets[1].path).deletingLastPathComponent().appendingPathComponent("metadata.json")
        var metadata = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: legacySidecar)) as? [String: Any])
        XCTAssertNil(metadata["shared"])
        metadata["shared"] = true
        try JSONSerialization.data(withJSONObject: metadata).write(to: legacySidecar)
        try FileManager.default.removeItem(at: index)
        let thumbnails = root.appendingPathComponent("thumbnails", isDirectory: true)
        try FileManager.default.removeItem(at: thumbnails)
        let recovery = try LibraryStore.rebuildIndex(from: beforeLoss.vaultURL, to: index)
        XCTAssertEqual(recovery.assets, 3)
        XCTAssertTrue(recovery.problems.isEmpty, recovery.problems.joined(separator: "\n"))
        let restored = try LibraryStore.open(index)
        XCTAssertEqual(restored.projects, beforeLoss.projects)
        XCTAssertEqual(restored.categories, beforeLoss.categories)
        XCTAssertEqual(restored.assets.map(\.id), beforeLoss.assets.map(\.id))
        XCTAssertTrue(restored.assets.allSatisfy { restored.thumbnailURL(for: $0) != nil })
        XCTAssertEqual(restored.memberships.map(\.categoryID), [subcategory.id, subcategory.id, subcategory.id])
        let favorited = try XCTUnwrap(restored.assets.first { $0.id == assets[1].id })
        XCTAssertEqual(favorited.rating, 4)
        XCTAssertEqual(favorited.notes, "用作原型")
        XCTAssertEqual(favorited.tags, ["角色"])
        XCTAssertTrue(favorited.favorite)
        XCTAssertThrowsError(try LibraryStore.rebuildIndex(from: beforeLoss.vaultURL, to: index))
    }

    func testPNGGenerationReadsLatin1AndCompressedInternationalTextAndIndexesExistingFiles() throws {
        func chunk(_ kind: String, _ contents: Data, corruptChecksum: Bool = false) -> Data {
            func bytes(_ value: UInt32) -> Data {
                var word = value.bigEndian
                return withUnsafeBytes(of: &word) { Data($0) }
            }
            let body = Data(kind.utf8) + contents
            let crc = body.withUnsafeBytes { raw in
                UInt32(crc32(0, raw.bindMemory(to: UInt8.self).baseAddress, uInt(raw.count)))
            }
            return bytes(UInt32(contents.count)) + body + bytes(corruptChecksum ? crc ^ 1 : crc)
        }

        let root = try profile()
        let image = root.appendingPathComponent("generated.png")
        let parameters = Data("parameters\0Un café en forêt\nNegative prompt: fog\nSteps: 28, Sampler: Euler, Seed: 9223372036854775821".unicodeScalars.map {
            UInt8($0.value)
        })
        let model = Data("动漫模型".utf8)
        var compressed = Data(count: 128)
        var length = uLongf(compressed.count)
        let status = compressed.withUnsafeMutableBytes { output in
            model.withUnsafeBytes { source in
                compress(output.bindMemory(to: UInt8.self).baseAddress, &length,
                         source.bindMemory(to: UInt8.self).baseAddress, uLong(model.count))
            }
        }
        XCTAssertEqual(status, Z_OK)
        let international = Data("Model\0".utf8) + Data([1, 0, 0, 0]) + compressed.prefix(Int(length))
        let tagged = Self.png.dropLast(12) + chunk("tEXt", parameters) + chunk("iTXt", international)
            + chunk("tEXt", Data("Seed\0wrong".utf8), corruptChecksum: true) + Self.png.suffix(12)
        try Data(tagged).write(to: image)
        let parsed = try XCTUnwrap(PNGGeneration.read(image))
        XCTAssertEqual(parsed.prompt, "Un café en forêt")
        XCTAssertEqual(parsed.negativePrompt, "fog")
        XCTAssertEqual(parsed.model, "动漫模型")
        XCTAssertEqual(parsed.seed, "9223372036854775821")
        XCTAssertEqual(parsed.steps, "28")

        let index = try LibraryStore.create(in: root)
        XCTAssertEqual(try LibraryStore.importFiles([image], into: index).imported, 1)
        let first = try LibraryStore.open(index)
        XCTAssertEqual(first.matching(.all, query: "动漫模型").first?.generation, parsed)
        do {
            let writer = try DatabaseQueue(path: index.path)
            try writer.write { try $0.execute(sql: "UPDATE assets SET generation_json = NULL") }
            try writer.close()
        }
        XCTAssertEqual(try LibraryStore.indexPNGGeneration(in: index).assets, 1)
        XCTAssertEqual(try LibraryStore.indexPNGGeneration(in: index).assets, 0)
        XCTAssertEqual(try LibraryStore.open(index).matching(.all, query: "9223372036854775821").count, 1)
    }

    func testMixedMediaImportWaveformDeliveryAndRebuild() throws {
        let root = try profile()
        let index = try LibraryStore.create(in: root)
        let project = try XCTUnwrap(LibraryStore.changeProject(.create(name: "Game", defaults: false), in: index)?.projectID)
        let image = root.appendingPathComponent("image.png")
        let sound = root.appendingPathComponent("tone.wav")
        let model = root.appendingPathComponent("triangle.obj")
        try Self.png.write(to: image)
        try "v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 3\n".write(to: model, atomically: false, encoding: .utf8)
        do {
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1))
            let samples = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16000))
            samples.frameLength = 16000
            let mono = try XCTUnwrap(samples.floatChannelData)[0]
            for frame in 0..<Int(samples.frameLength) {
                mono[frame] = 0.1 * sin(Float(frame) * 2 * .pi * 220 / 16000)
            }
            let writer = try AVAudioFile(forWriting: sound, settings: format.settings)
            try writer.write(from: samples)
        }
        XCTAssertEqual(try LibraryStore.importFiles([image, sound, model], into: index, scope: .project(project)).imported, 3)
        let library = try LibraryStore.open(index)
        XCTAssertEqual(Set(library.assets.map(\.mediaKind)), Set([.image, .audio, .model]))
        let audio = try XCTUnwrap(library.assets.first { $0.mediaKind == .audio })
        XCTAssertEqual(audio.durationMS, 1000)
        let waveform = try XCTUnwrap(library.thumbnailURL(for: audio))
        let decoded = try XCTUnwrap(AssetImageIO.thumbnail(waveform, maxPixels: 400))
        XCTAssertEqual(decoded.width, 384)
        XCTAssertEqual(decoded.height, 144)
        let rendererInput = try XCTUnwrap(library.assets.first { $0.mediaKind == .model })
        XCTAssertNil(library.thumbnailURL(for: rendererInput))
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(library.originalURL(for: rendererInput))), try Data(contentsOf: model))

        try LibraryStore.changeAssets([.review(.approved)], ids: Set(library.assets.map(\.id)), in: index)
        let destination = root.appendingPathComponent("asset output", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let synced = try LibraryStore.syncProject(.init(projectId: project, destination: destination.path, manifest: .json), in: index)
        XCTAssertEqual(synced.resources.count, 3)
        XCTAssertEqual(synced.resources.first { $0.assetId == audio.id }?.path, "Game/tone.wav")

        let newIndex = root.appendingPathComponent("recovery.sqlite")
        let rebuilt = try LibraryStore.rebuildIndex(from: library.vaultURL, to: newIndex)
        XCTAssertEqual(rebuilt.assets, 3)
        XCTAssertTrue(rebuilt.problems.isEmpty, rebuilt.problems.joined(separator: "\n"))
        let recovered = try LibraryStore.open(newIndex)
        let recoveredAudio = try XCTUnwrap(recovered.assets.first { $0.mediaKind == .audio })
        XCTAssertEqual(recoveredAudio.durationMS, 1000)
        XCTAssertNotNil(recovered.thumbnailURL(for: recoveredAudio))
    }
}
