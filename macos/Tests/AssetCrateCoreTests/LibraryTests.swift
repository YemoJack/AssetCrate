@testable import AssetCrateCore
import AVFoundation
import Darwin
import Foundation
import GRDB
import ImageIO
import Metal
import UniformTypeIdentifiers
import XCTest
import zlib

final class LibraryTests: XCTestCase {
    func testThumbnailTransparencyRequiresNonOpaquePixels() throws {
        let canvas = try XCTUnwrap(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let bounds = CGRect(x: 0, y: 0, width: 8, height: 8)
        canvas.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        canvas.fill(bounds)
        XCTAssertFalse(AssetImageIO.containsTransparency(try XCTUnwrap(canvas.makeImage())))
        canvas.clear(CGRect(x: 0, y: 0, width: 1, height: 1))
        XCTAssertTrue(AssetImageIO.containsTransparency(try XCTUnwrap(canvas.makeImage())))
        canvas.setBlendMode(.copy)
        canvas.setFillColor(red: 1, green: 0, blue: 0, alpha: 0.5)
        canvas.fill(bounds)
        XCTAssertTrue(AssetImageIO.containsTransparency(try XCTUnwrap(canvas.makeImage())))
    }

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

    func testOpeningPolicyUsesFormatAndTIFFPageCount() throws {
        let pdf = AssetMedia.previewPolicy(for: "APPLICATION/PDF")
        XCTAssertEqual(pdf.quickPreview, .quickLook)
        XCTAssertEqual(pdf.open, .systemPreview)
        for mime in ["image/vnd.adobe.photoshop", "model/vnd.usdz+zip"] {
            let policy = AssetMedia.previewPolicy(for: mime)
            XCTAssertEqual(policy.quickPreview, .quickLook)
            XCTAssertEqual(policy.open, .defaultApp)
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try XCTUnwrap(CGImageSourceCreateWithData(Self.png as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        for pages in [1, 2] {
            let url = root.appendingPathComponent("\(pages).tiff")
            let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.tiff.identifier as CFString, pages, nil))
            for _ in 0..<pages { CGImageDestinationAddImage(destination, image, nil) }
            XCTAssertTrue(CGImageDestinationFinalize(destination))
            let count = try XCTUnwrap(AssetImageIO.imageCount(url))
            XCTAssertEqual(count, pages)
            let policy = AssetMedia.previewPolicy(for: "image/tiff", isMultipageTIFF: count > 1)
            XCTAssertEqual(policy.quickPreview, pages == 1 ? .inApp : .quickLook)
            XCTAssertEqual(policy.open, pages == 1 ? .inApp : .defaultApp)
        }
    }

    func testExtendedRasterAndPDFImportDeliveryAndRebuild() async throws {
        let root = try profile()
        let index = try LibraryStore.create(in: root)
        let project = try XCTUnwrap(LibraryStore.changeProject(.create(name: "Documents & Images", defaults: false), in: index)?.projectID)
        let imageSource = try XCTUnwrap(CGImageSourceCreateWithData(Self.png as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(imageSource, 0, nil))
        func raster(_ name: String, type: UTType) throws -> URL {
            let url = root.appendingPathComponent(name)
            let output = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
            let context = try XCTUnwrap(CGContext(data: nil, width: 64, height: 40, bitsPerComponent: 8, bytesPerRow: 0,
                                                   space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: 64, height: 40))
            CGImageDestinationAddImage(output, try XCTUnwrap(context.makeImage()), nil)
            XCTAssertTrue(CGImageDestinationFinalize(output))
            return url
        }
        func pdf(_ name: String, locked: Bool) throws -> URL {
            let url = root.appendingPathComponent(name)
            var page = CGRect(x: 0, y: 0, width: 720, height: 360)
            let options: [CFString: Any] = locked ? [
                kCGPDFContextUserPassword: "local-fixture", kCGPDFContextOwnerPassword: "local-fixture-owner",
            ] : [:]
            let context = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &page, options as CFDictionary))
            for _ in 0..<2 {
                context.beginPDFPage(nil)
                context.fill(CGRect(x: 20, y: 20, width: 40, height: 30))
                context.endPDFPage()
            }
            context.closePDF()
            return url
        }
        let tiff = try raster("transparent.tiff", type: .tiff)
        let heic = try raster("camera.heic", type: .heic)
        let heif = root.appendingPathComponent("camera.heif")
        try FileManager.default.copyItem(at: heic, to: heif)
        let document = try pdf("instructions.pdf", locked: false)
        let locked = try pdf("restricted.pdf", locked: true)
        let corrupt = root.appendingPathComponent("corrupt.pdf")
        try Data("%PDF-1.7 incomplete".utf8).write(to: corrupt)
        let fakeTiff = root.appendingPathComponent("not-a-tiff.tiff")
        try Self.png.write(to: fakeTiff)
        let result = try await LibraryStore.importFiles([tiff, heif, heic, document, locked, corrupt, fakeTiff],
                                                         into: index, scope: .project(project))
        XCTAssertEqual(result.imported, 4)
        XCTAssertEqual(result.skipped, 2)
        XCTAssertEqual(result.failed, 1)
        let before = try LibraryStore.open(index)
        XCTAssertEqual(before.memberships.count, 4)
        let protected = try XCTUnwrap(before.assets.first { $0.name == locked.lastPathComponent })
        XCTAssertEqual(protected.mediaKind, .document)
        XCTAssertTrue(protected.thumbnailPath.isEmpty)
        XCTAssertNotNil(before.originalURL(for: protected))
        let page = try XCTUnwrap(before.assets.first { $0.name == document.lastPathComponent })
        XCTAssertEqual(page.width, 720)
        XCTAssertEqual(page.height, 360)
        let pageThumb = try XCTUnwrap(before.thumbnailURL(for: page))
        XCTAssertEqual(AssetImageIO.thumbnail(pageThumb, maxPixels: 500)?.width, 400)
        let transparent = try XCTUnwrap(before.assets.first { $0.name == tiff.lastPathComponent })
        let thumbURL = try XCTUnwrap(before.thumbnailURL(for: transparent))
        let thumb = try XCTUnwrap(AssetImageIO.thumbnail(thumbURL, maxPixels: 400))
        XCTAssertTrue([.first, .last, .premultipliedFirst, .premultipliedLast].contains(thumb.alphaInfo))
        let ids = Set(before.assets.map(\.id))
        try LibraryStore.changeAssets([.review(.approved), .tags(["phase5"])], ids: ids, in: index)
        let delivery = root.appendingPathComponent("delivery", isDirectory: true)
        try FileManager.default.createDirectory(at: delivery, withIntermediateDirectories: false)
        let synced = try LibraryStore.syncProject(.init(projectId: project, destination: delivery.path, manifest: .typescript), in: index)
        XCTAssertEqual(synced.copied, 4)
        for resource in synced.resources {
            let original = try XCTUnwrap(before.assets.first { $0.id == resource.assetId })
            XCTAssertEqual(try Data(contentsOf: delivery.appendingPathComponent(resource.path)),
                           try Data(contentsOf: XCTUnwrap(before.originalURL(for: original))))
        }
        try FileManager.default.removeItem(at: index)
        try FileManager.default.removeItem(at: root.appendingPathComponent("thumbnails"))
        let resultAfterLoss = try await LibraryStore.rebuildIndex(from: before.vaultURL, to: index)
        XCTAssertEqual(resultAfterLoss.assets, 4)
        let after = try LibraryStore.open(index)
        XCTAssertEqual(Set(after.assets.map(\.id)), ids)
        XCTAssertEqual(after.memberships.count, 4)
        XCTAssertEqual(after.assets.filter { after.thumbnailURL(for: $0) != nil }.count, 3)
        XCTAssertTrue(after.assets.allSatisfy { $0.tags == ["phase5"] && $0.reviewStatus == "approved" })
    }

    func testRotatedShortVideoImportAndRebuild() async throws {
        let root = try profile()
        let index = try LibraryStore.create(in: root)
        let url = root.appendingPathComponent("portrait.mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: 64, AVVideoHeightKey: 32,
        ])
        input.transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 32, ty: 0)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 64, kCVPixelBufferHeightKey as String: 32,
        ])
        XCTAssertTrue(writer.canAdd(input))
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        let pool = try XCTUnwrap(adaptor.pixelBufferPool)
        for time in [CMTime.zero, CMTime(value: 1, timescale: 10)] {
            for _ in 0..<100 where !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(input.isReadyForMoreMediaData)
            var buffer: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer), kCVReturnSuccess)
            let pixels = try XCTUnwrap(buffer)
            CVPixelBufferLockBaseAddress(pixels, [])
            if let address = CVPixelBufferGetBaseAddress(pixels) {
                memset(address, 0x80, CVPixelBufferGetBytesPerRow(pixels) * CVPixelBufferGetHeight(pixels))
            }
            CVPixelBufferUnlockBaseAddress(pixels, [])
            XCTAssertTrue(adaptor.append(pixels, withPresentationTime: time))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed, writer.error?.localizedDescription ?? "")
        let invalid = root.appendingPathComponent("broken.m4v")
        try Data("not a video".utf8).write(to: invalid)
        let result = try await LibraryStore.importFiles([url, invalid], into: index)
        XCTAssertEqual(result.imported, 1)
        XCTAssertEqual(result.failed, 1)
        let library = try LibraryStore.open(index)
        let asset = try XCTUnwrap(library.assets.first)
        XCTAssertEqual(asset.mediaKind, .video)
        XCTAssertEqual(asset.width, 32)
        XCTAssertEqual(asset.height, 64)
        let duration = try XCTUnwrap(asset.durationMS)
        XCTAssertTrue((1..<1_000).contains(duration))
        let thumbnail = try XCTUnwrap(library.thumbnailURL(for: asset))
        let poster = try XCTUnwrap(AssetImageIO.thumbnail(thumbnail, maxPixels: 400))
        XCTAssertEqual(poster.width, 32)
        XCTAssertEqual(poster.height, 64)
        let rebuiltPath = root.appendingPathComponent("rebuilt.sqlite")
        let rebuilt = try await LibraryStore.rebuildIndex(from: library.vaultURL, to: rebuiltPath)
        XCTAssertEqual(rebuilt.assets, 1)
        let after = try LibraryStore.open(rebuiltPath)
        XCTAssertEqual(after.assets.first?.id, asset.id)
        XCTAssertEqual(after.assets.first?.durationMS, duration)
        XCTAssertNotNil(after.thumbnailURL(for: try XCTUnwrap(after.assets.first)))
    }

    func testStaticSVGAndFontImportWithInertFallback() async throws {
        let root = try profile()
        let index = try LibraryStore.create(in: root)
        let vector = root.appendingPathComponent("icon.svg")
        try """
        <svg xmlns="http://www.w3.org/2000/svg" width="96" height="48" viewBox="0 0 96 48">
          <g transform="translate(8,4) rotate(5)" fill="#24a8cf">
            <rect x="1" width="22" height="14" rx="2"/>
            <path d="M28 8h8 v10 l-4 5 q-3 3-4-1 T27 17 A4 4 0 0 1 28 8Z" stroke="red" stroke-width="2"/>
          </g>
        </svg>
        """.write(to: vector, atomically: true, encoding: .utf8)
        let external = root.appendingPathComponent("external.svg")
        try """
        <svg xmlns="http://www.w3.org/2000/svg" width="40" height="40">
          <image href="file:///assetcrate-local-fixture.png" width="40" height="40"/>
        </svg>
        """.write(to: external, atomically: true, encoding: .utf8)
        let unsafe = root.appendingPathComponent("active.svg")
        try """
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 10 10">
          <script>/* ignored */</script><rect width="8" height="8" fill="url(https://example.invalid/fill)"/>
        </svg>
        """.write(to: unsafe, atomically: true, encoding: .utf8)
        let malformed = root.appendingPathComponent("invalid.svg")
        try "<svg><rect></svg>".write(to: malformed, atomically: true, encoding: .utf8)
        let fontSources = [
            "/System/Library/Fonts/Supplemental/Arial.ttf",
            "/System/Library/Fonts/Avenir Next.ttc",
            "/System/Library/Fonts/LastResort.otf",
        ]
        let fontFiles = try fontSources.map { path in
            let original = URL(fileURLWithPath: path)
            let file = root.appendingPathComponent(original.lastPathComponent)
            try FileManager.default.copyItem(at: original, to: file)
            return file
        }
        let corruptFont = root.appendingPathComponent("invalid.ttf")
        try Data(repeating: 0, count: 20).write(to: corruptFont)
        let result = try await LibraryStore.importFiles([vector, external, unsafe, malformed, corruptFont] + fontFiles, into: index)
        XCTAssertEqual(result.imported, 6, result.messages.joined(separator: "\n"))
        XCTAssertEqual(result.failed, 2)
        let before = try LibraryStore.open(index)
        let icon = try XCTUnwrap(before.assets.first(where: { $0.name == vector.lastPathComponent }))
        let rendered = try XCTUnwrap(AssetMedia.svgPreview(vector, maxPixels: 192))
        XCTAssertEqual(rendered.width, 192)
        XCTAssertEqual(rendered.height, 96)
        let pixels = try XCTUnwrap(rendered.dataProvider?.data as Data?)
        XCTAssertTrue(pixels.contains { $0 != 0 })
        XCTAssertTrue([.first, .last, .premultipliedFirst, .premultipliedLast].contains(rendered.alphaInfo))
        XCTAssertNotNil(before.thumbnailURL(for: icon))
        XCTAssertFalse(AssetMedia.canCopyPNG(mimeType: icon.mimeType))
        for url in [external, unsafe] {
            let asset = try XCTUnwrap(before.assets.first(where: { $0.name == url.lastPathComponent }))
            XCTAssertNil(before.thumbnailURL(for: asset))
            XCTAssertNil(AssetMedia.svgPreview(url, maxPixels: 400))
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(before.originalURL(for: asset))), try Data(contentsOf: url))
        }
        XCTAssertEqual(before.assets.filter { $0.mediaKind == .font }.count, 3)
        for asset in before.assets where asset.mediaKind == .font {
            let original = try XCTUnwrap(before.originalURL(for: asset))
            let face = try XCTUnwrap(AssetMedia.fontFace(original))
            XCTAssertFalse(face.family.isEmpty)
            XCTAssertNotNil(AssetMedia.fontSample(original, text: "Hello", size: 48))
            XCTAssertNotNil(before.thumbnailURL(for: asset))
        }
        let restoredIndex = root.appendingPathComponent("restored.sqlite")
        let resultAfterLoss = try await LibraryStore.rebuildIndex(from: before.vaultURL, to: restoredIndex)
        XCTAssertEqual(resultAfterLoss.assets, 6)
        let after = try LibraryStore.open(restoredIndex)
        XCTAssertEqual(Set(after.assets.map(\.id)), Set(before.assets.map(\.id)))
        XCTAssertEqual(after.assets.filter { after.thumbnailURL(for: $0) != nil }.count, 4)
        XCTAssertNil(AssetMedia.mimeType(forExtension: "woff2"))
    }

    func testImportCancellationKeepsCommittedFileAndRebuildDoesNotPublish() async throws {
        let root = try profile()
        let index = try LibraryStore.create(in: root)
        let first = root.appendingPathComponent("first.png")
        let second = root.appendingPathComponent("second.png")
        try Self.png.write(to: first)
        try Self.png.write(to: second)
        let importing = Task {
            try await LibraryStore.importFiles([first, second], into: index, mode: .move, scope: .all) { original in
                XCTAssertEqual(original, first)
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        let imported = try await importing.value
        XCTAssertEqual(imported.imported, 1)
        XCTAssertTrue(imported.cancelled)
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
        let library = try LibraryStore.open(index)
        XCTAssertEqual(library.assets.map(\.name), ["first.png"])
        let destination = root.appendingPathComponent("cancelled.sqlite")
        let rebuilding = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await LibraryStore.rebuildIndex(from: library.vaultURL, to: destination)
        }
        do {
            _ = try await rebuilding.value
            XCTFail("Cancelled rebuild cannot publish")
        } catch is CancellationError {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        let entries = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertFalse(entries.contains { $0.hasPrefix(".assetcrate-prepare-") })
    }

    func testNewFormatPreparationReleasesLeaseAndRevalidatesDestination() async throws {
        let root = try profile()
        let index = try LibraryStore.create(in: root)
        let project = try XCTUnwrap(LibraryStore.changeProject(.create(name: "Prepared", defaults: false), in: index)?.projectID)
        let url = root.appendingPathComponent("shape.svg")
        try "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 32 16\"><circle cx=\"10\" cy=\"8\" r=\"5\"/></svg>"
            .write(to: url, atomically: true, encoding: .utf8)
        let result = try await LibraryStore.importFiles([url], into: index, mode: .move, scope: .project(project)) { source, mime, state in
            let prepared = try await prepareFile(source, mime: mime, state: state)
            try LibraryStore.changeProject(.archive(project: project, archived: true), in: index)
            return prepared
        } trash: { _ in XCTFail("A file rejected during commit must remain in place") }
        XCTAssertEqual(result.failed, 1)
        XCTAssertEqual(result.imported, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        let library = try LibraryStore.open(index)
        XCTAssertTrue(library.assets.isEmpty)
        XCTAssertEqual(library.projects.first?.archived, true)
    }

    func testAdditionalRasterFormatsUseStoredOriginalAndThumbnail() async throws {
        let root = try profile()
        let index = try LibraryStore.create(in: root)
        let bitmap = Data([
            0x42, 0x4d, 58, 0, 0, 0, 0, 0, 0, 0, 54, 0, 0, 0,
            40, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 24, 0,
            0, 0, 0, 0, 4, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
            0, 0, 255, 0,
        ])
        let context = try XCTUnwrap(CGContext(data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
                                                   space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: 0.6, green: 0.1, blue: 0.3, alpha: 1)
        context.fill(CGRect(x: 3, y: 3, width: 26, height: 26))
        let iconPNG = try XCTUnwrap(AssetImageIO.encoded(try XCTUnwrap(context.makeImage())))
        var icon = Data([0, 0, 1, 0, 1, 0, 32, 32, 0, 0, 1, 0, 32, 0])
        var length = UInt32(iconPNG.count).littleEndian
        withUnsafeBytes(of: &length) { icon.append(contentsOf: $0) }
        icon.append(contentsOf: [22, 0, 0, 0])
        icon.append(iconPNG)
        let photoshop = Data([
            0x38, 0x42, 0x50, 0x53, 0, 1, 0, 0, 0, 0, 0, 0, 0, 3,
            0, 0, 0, 1, 0, 0, 0, 1, 0, 8, 0, 3,
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 255, 0, 0,
        ])
        let samples = ["color.bmp": bitmap, "icon.ico": icon, "composite.psd": photoshop]
        let files = try samples.map { name, bytes in
            let file = root.appendingPathComponent(name)
            try bytes.write(to: file)
            return file
        }
        let result = try await LibraryStore.importFiles(files, into: index)
        XCTAssertEqual(result.imported, 3, result.messages.joined(separator: "\n"))
        let library = try LibraryStore.open(index)
        for asset in library.assets {
            let original = try XCTUnwrap(library.originalURL(for: asset))
            XCTAssertEqual(try Data(contentsOf: original), samples[asset.name])
            XCTAssertNotNil(library.thumbnailURL(for: asset))
        }
    }

    func testImportsSiblingFoldersWithoutReimportingManagedFiles() async throws {
        let root = try profile()
        let index = try LibraryStore.create(in: root)
        let vault = try LibraryStore.open(index).vaultURL
        let incoming = vault.appendingPathComponent("Incoming", isDirectory: true)
        try FileManager.default.createDirectory(at: incoming, withIntermediateDirectories: true)
        let source = incoming.appendingPathComponent("cover.png")
        try Self.png.write(to: source)

        let imported = try await LibraryStore.importFiles([source], into: index)
        XCTAssertEqual(imported.imported, 1)
        let library = try LibraryStore.open(index)
        let asset = try XCTUnwrap(library.assets.first)
        let original = try XCTUnwrap(library.originalURL(for: asset))
        let thumbnail = try XCTUnwrap(library.thumbnailURL(for: asset))
        XCTAssertEqual(try Data(contentsOf: original), try Data(contentsOf: source))

        let internalFiles = try await LibraryStore.importFiles([original, thumbnail], into: index, mode: .move, scope: .all) { _ in
            XCTFail("Managed originals and thumbnails must not be moved on import")
        }
        XCTAssertEqual(internalFiles.skipped, 2)
        XCTAssertEqual(internalFiles.imported, 0)
        XCTAssertEqual(internalFiles.failed, 0)

        let rescan = try await LibraryStore.importFiles([vault], into: index)
        XCTAssertEqual(rescan.skipped, 1)
        XCTAssertEqual(rescan.imported, 0)
        XCTAssertEqual(try LibraryStore.open(index).assets.map(\.id), [asset.id])
        XCTAssertTrue(FileManager.default.fileExists(atPath: original.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: thumbnail.path))
    }

    func testManagedImportDecodesFormatsDeduplicatesAndPreservesAlpha() async throws {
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

        let result = try await LibraryStore.importFiles([incoming], into: index)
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
        try await read.read { db in
            XCTAssertEqual(try String.fetchOne(db, sql: "PRAGMA journal_mode"), "wal")
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM assetcrate_pending_imports"), 0)
        }
    }

    func testProjectImportRollsBackOnLinkFailureAndRecoversInterruptedFiles() async throws {
        let root = try profile()
        let (index, queue) = try createIndex(in: root)
        try await queue.write { db in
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
        let failed = try await LibraryStore.importFiles([source], into: index, scope: .category("p", "c"))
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
        try await writer.write { db in
            try db.execute(sql: """
                DROP TRIGGER fail_link;
                INSERT INTO assetcrate_pending_imports VALUES (?, 'orphan.png', 'png');
                """, arguments: [pending])
        }
        try writer.close()
        let importResult = try await LibraryStore.importFiles([source], into: index, scope: .category("p", "c"))
        XCTAssertEqual(importResult.imported, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: abandoned.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanThumb.path))
        let saved = try LibraryStore.open(index)
        XCTAssertEqual(saved.matching(.category("p", "c"), query: "").count, 1)
        let duplicateResult = try await LibraryStore.importFiles([source], into: index, scope: .project("p"))
        XCTAssertEqual(duplicateResult.skipped, 1)
        XCTAssertEqual(try LibraryStore.open(index).memberships.first?.categoryID, "c")
    }

    func testWriteLeaseBlocksAnotherImportAndMovePreservesSourceOnTrashFailure() async throws {
        let root = try profile()
        let (index, queue) = try createIndex(in: root)
        try queue.close()
        let source = root.appendingPathComponent("test.png")
        try Self.png.write(to: source)
        var config = Configuration()
        config.allowsUnsafeTransactions = true
        let lease = try DatabaseQueue(path: root.appendingPathComponent(LibraryWriteLease.filename).path, configuration: config)
        try await lease.writeWithoutTransaction { try $0.execute(sql: "BEGIN EXCLUSIVE") }
        do {
            _ = try await LibraryStore.importFiles([source], into: index)
            XCTFail("Import must respect the active write lease")
        } catch {
            XCTAssertEqual(error as? ImportError, .libraryInUse)
        }
        XCTAssertTrue(try LibraryStore.open(index).assets.isEmpty)
        try lease.close()
        let result = try await LibraryStore.importFiles([source], into: index, mode: .move, scope: .all) { file in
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

    func testProjectChangesAndExportSurviveClosingAndReopeningIndex() async throws {
        let root = try profile()
        let index = try LibraryStore.create(in: root)
        XCTAssertThrowsError(try LibraryStore.create(in: root))
        let one = root.appendingPathComponent("first.png")
        let two = root.appendingPathComponent("second.png")
        try Self.png.write(to: one)
        try (Self.png + Data([0])).write(to: two)
        let importResult = try await LibraryStore.importFiles([one, two], into: index)
        XCTAssertEqual(importResult.imported, 2)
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

    func testReopenLegacyFileAfterRenameAndMigrateWithoutReplacingRecord() async throws {
        let root = try profile()
        let (index, queue) = try createIndex(in: root)
        let source = root.appendingPathComponent("legacy.png")
        let moved = root.appendingPathComponent("renamed.png")
        let replacement = root.appendingPathComponent("replacement.png")
        try Self.png.write(to: source)
        try (Self.png + Data([0])).write(to: replacement)
        let state = FileState(try XCTUnwrap(statIfPresent(source)))
        try await queue.write { db in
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
        let migration = try await LibraryStore.migrateLegacyAssets(in: index)
        XCTAssertEqual(migration.imported, 1)
        XCTAssertEqual(migration.missing, 1)
        XCTAssertEqual(migration.failed, 0)
        try await LibraryStore.relinkLegacyOriginal("missing", to: replacement, in: index)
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

    func testUnconfirmedProjectAndCategoryDeletionRequiresAnEmptyTarget() async throws {
        let root = try profile()
        let index = try LibraryStore.create(in: root)
        let project = try XCTUnwrap(LibraryStore.changeProject(.create(name: "项目", defaults: false), in: index)?.projectID)
        guard case .category(_, let parent) = try LibraryStore.changeProject(
            .createCategory(project: project, parent: nil, name: "父分类"), in: index
        ), case .category(_, let child) = try LibraryStore.changeProject(
            .createCategory(project: project, parent: parent, name: "子分类"), in: index
        ) else { return XCTFail("Expected nested categories") }

        let deleteProject = ProjectChange.delete(project: project)
        let deleteParent = ProjectChange.deleteCategory(project: project, category: parent)
        XCTAssertThrowsError(try LibraryStore.changeProject(deleteProject, in: index, onlyIfEmpty: true))
        XCTAssertThrowsError(try LibraryStore.changeProject(deleteParent, in: index, onlyIfEmpty: true))
        try LibraryStore.changeProject(.deleteCategory(project: project, category: child), in: index, onlyIfEmpty: true)

        let source = root.appendingPathComponent("asset.png")
        try Self.png.write(to: source)
        let imported = try await LibraryStore.importFiles([source], into: index, scope: .category(project, parent))
        XCTAssertEqual(imported.imported, 1)
        XCTAssertThrowsError(try LibraryStore.changeProject(deleteParent, in: index, onlyIfEmpty: true))
        let queue = try DatabaseQueue(path: index.path)
        try await queue.write { db in
            try db.execute(sql: """
                INSERT OR IGNORE INTO assetcrate_mirror_dirty SELECT id FROM assets;
                DROP TRIGGER assetcrate_mirror_membership_UPDATE;
                CREATE TRIGGER assetcrate_mirror_membership_UPDATE AFTER UPDATE ON project_assets BEGIN
                    INSERT OR REPLACE INTO assetcrate_mirror_dirty SELECT id FROM assets
                        WHERE id = NEW.asset_id AND storage_mode = 'managed';
                END;
                """)
        }
        try queue.close()
        try LibraryStore.changeProject(deleteParent, in: index)
        let library = try LibraryStore.open(index)
        let asset = try XCTUnwrap(library.assets.first)
        XCTAssertEqual(library.matching(.uncategorized(project), query: "").map(\.id), [asset.id])
        XCTAssertThrowsError(try LibraryStore.changeProject(deleteProject, in: index, onlyIfEmpty: true))

        try LibraryStore.changeProject(.archive(project: project, archived: true), in: index)
        XCTAssertThrowsError(try LibraryStore.deleteArchivedProject(project, in: index, onlyIfEmpty: true) { _ in
            XCTFail("An unconfirmed deletion must not trash any files")
        })
        let emptyArchive = try XCTUnwrap(LibraryStore.changeProject(.create(name: "空归档", defaults: false), in: index)?.projectID)
        try LibraryStore.changeProject(.archive(project: emptyArchive, archived: true), in: index)
        XCTAssertEqual(try LibraryStore.deleteArchivedProject(emptyArchive, in: index, onlyIfEmpty: true).completed, 0)
        let emptyProject = try XCTUnwrap(LibraryStore.changeProject(.create(name: "空项目", defaults: false), in: index)?.projectID)
        XCTAssertEqual(try LibraryStore.changeProject(.delete(project: emptyProject), in: index, onlyIfEmpty: true), .all)
        XCTAssertEqual(try LibraryStore.open(index).projects.map(\.id), [project])
    }

    func testVaultMoveRollsBackFilesOnSQLiteFailureAndKeepsUnrelatedFiles() async throws {
        let root = try profile()
        let index = try LibraryStore.create(in: root)
        let source = root.appendingPathComponent("picture.png")
        try Self.png.write(to: source)
        let importResult = try await LibraryStore.importFiles([source], into: index)
        XCTAssertEqual(importResult.imported, 1)
        let library = try LibraryStore.open(index)
        let asset = try XCTUnwrap(library.assets.first)
        let unrelated = library.assetsURL.appendingPathComponent("keep")
        try Data([0]).write(to: unrelated)
        let destination = root.appendingPathComponent("new-vault")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let db = try DatabaseQueue(path: index.path)
        try await db.write { try $0.execute(sql: """
            CREATE TRIGGER fail_move BEFORE UPDATE OF file_path ON assets BEGIN SELECT RAISE(ABORT, 'fixture failure'); END;
            """) }
        XCTAssertThrowsError(try LibraryStore.relocateVault(in: index, to: destination))
        XCTAssertEqual(try LibraryStore.open(index).assets.first?.path, asset.path)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
        XCTAssertFalse(try LibraryStore.open(index).hasPendingVaultMove)
        try await db.write { try $0.execute(sql: "DROP TRIGGER fail_move") }
        let marker = ".assetcrate-move-\(UUID().uuidString)"
        let stagedAssets = destination.appendingPathComponent("assets", isDirectory: true)
        let abandoned = stagedAssets.appendingPathComponent(asset.id, isDirectory: true)
        try FileManager.default.createDirectory(at: abandoned, withIntermediateDirectories: true)
        try Self.png.write(to: abandoned.appendingPathComponent(asset.name))
        try Data(marker.utf8).write(to: stagedAssets.appendingPathComponent(marker))
        try await db.write { database in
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

    func testCrossVolumeMoveAndRemount() async throws {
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
        let importResult = try await LibraryStore.importFiles([first], into: index)
        XCTAssertEqual(importResult.imported, 1)
        let old = try XCTUnwrap(LibraryStore.open(index).assets.first)
        XCTAssertEqual(try LibraryStore.relocateVault(in: index, to: target).copied, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        var trash: NSURL?
        defer { if let trash { try? FileManager.default.removeItem(at: trash as URL) } }
        let move = try await LibraryStore.importFiles([second], into: index, mode: .move, scope: .all) { source in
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

    func testDeleteKeepsManagedRecordOnTrashFailureAndPNGCopyKeepsAlpha() async throws {
        let root = try profile()
        let index = try LibraryStore.create(in: root)
        let source = root.appendingPathComponent("picture.png")
        try Self.png.write(to: source)
        let project = try XCTUnwrap(LibraryStore.changeProject(.create(name: "项目", defaults: false), in: index)?.projectID)
        let scope = LibraryScope.project(project)
        let importResult = try await LibraryStore.importFiles([source], into: index, scope: scope)
        XCTAssertEqual(importResult.imported, 1)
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

    func testDeletingArchivedProjectTrashesOnlyExclusiveAssetsAndCanRetry() async throws {
        let root = try profile()
        let index = try LibraryStore.create(in: root)
        let project = try XCTUnwrap(LibraryStore.changeProject(.create(name: "归档项目", defaults: true), in: index)?.projectID)
        let other = try XCTUnwrap(LibraryStore.changeProject(.create(name: "共享项目", defaults: false), in: index)?.projectID)
        let category = try XCTUnwrap(try LibraryStore.open(index).categories.first)
        let paths = ["unique.png", "shared.png", "unassigned.png"].map { root.appendingPathComponent($0) }
        for (offset, path) in paths.enumerated() { try (Self.png + Data([UInt8(offset)])).write(to: path) }
        let importResult = try await LibraryStore.importFiles(paths, into: index)
        XCTAssertEqual(importResult.imported, 3)
        let before = try LibraryStore.open(index)
        let unique = try XCTUnwrap(before.assets.first { $0.name == "unique.png" })
        let shared = try XCTUnwrap(before.assets.first { $0.name == "shared.png" })
        let uniqueFile = try XCTUnwrap(before.originalURL(for: unique))
        let sharedFile = try XCTUnwrap(before.originalURL(for: shared))

        let legacyFile = root.appendingPathComponent("legacy.png")
        try Self.png.write(to: legacyFile)
        let queue = try DatabaseQueue(path: index.path)
        try await queue.write { db in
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

    func testAgentBatchRequiresHumanApprovalAndUndoesOnlyItsChanges() async throws {
        let root = try profile()
        let index = try LibraryStore.create(in: root)
        let project = try XCTUnwrap(LibraryStore.changeProject(.create(name: "游戏", defaults: true), in: index)?.projectID)
        let category = try XCTUnwrap(try LibraryStore.open(index).categories.first)
        let originals = [root.appendingPathComponent("first.png"), root.appendingPathComponent("second.png")]
        for (offset, original) in originals.enumerated() { try (Self.png + Data([UInt8(offset)])).write(to: original) }
        let importResult = try await LibraryStore.importFiles(originals, into: index)
        XCTAssertEqual(importResult.imported, 2)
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
        do { _ = try await LibraryStore.executeAgentBatch(pending.id, undo: false, in: index); XCTFail("Expected approval error") } catch {}
        try LibraryStore.reviewAgentBatch(pending, approve: true, in: index)
        try LibraryStore.changeAssets([.tags(["changed while awaiting apply"])], ids: [ids[1]], in: index)
        do { _ = try await LibraryStore.executeAgentBatch(pending.id, undo: false, in: index); XCTFail("Expected conflict error") } catch {}
        let conflicted = try LibraryStore.open(index)
        XCTAssertEqual(conflicted.assets.first { $0.id == ids[0] }?.tags, ["existing"])
        XCTAssertTrue(conflicted.memberships.isEmpty)

        let batch = try LibraryStore.proposeAgentChanges(request, in: index)
        try LibraryStore.reviewAgentBatch(batch, approve: true, in: index)
        let applied = try await LibraryStore.executeAgentBatch(batch.id, undo: false, in: index)
        XCTAssertEqual(applied.status, .applied)
        let appliedAgain = try await LibraryStore.executeAgentBatch(batch.id, undo: false, in: index)
        XCTAssertEqual(appliedAgain.status, .applied)
        let changed = try LibraryStore.open(index)
        XCTAssertTrue(changed.assets.allSatisfy { $0.tags.contains("woodland") && $0.reviewStatus == "approved" })
        XCTAssertEqual(changed.memberships.map(\.categoryID), [category.id, category.id])
        for asset in changed.assets {
            let metadata = URL(fileURLWithPath: asset.path).deletingLastPathComponent().appendingPathComponent("metadata.json")
            XCTAssertTrue(try String(contentsOf: metadata, encoding: .utf8).contains("woodland"))
        }

        try LibraryStore.changeAssets([.notes("later native edit")], ids: [ids[0]], in: index)
        do { _ = try await LibraryStore.executeAgentBatch(batch.id, undo: true, in: index); XCTFail("Expected undo approval error") } catch {}
        try LibraryStore.reviewAgentBatch(applied, approve: true, in: index)
        let undone1 = try await LibraryStore.executeAgentBatch(batch.id, undo: true, in: index)
        XCTAssertEqual(undone1.status, .undone)
        let undone2 = try await LibraryStore.executeAgentBatch(batch.id, undo: true, in: index)
        XCTAssertEqual(undone2.status, .undone)
        let restored = try LibraryStore.open(index)
        XCTAssertTrue(restored.memberships.isEmpty)
        XCTAssertEqual(restored.assets.first { $0.id == ids[0] }?.notes, "later native edit")
        XCTAssertEqual(restored.assets.first { $0.id == ids[1] }?.tags, ["changed while awaiting apply"])
        let verify = try DatabaseQueue(path: index.path)
        let stored = try await verify.read { try String.fetchOne($0, sql: "PRAGMA integrity_check") }
        XCTAssertEqual(stored, "ok")
    }

    func testLegacyAgentBatchesRetainOnlyActionableChanges() async throws {
        let root = try profile()
        let index = try LibraryStore.create(in: root)
        let image = root.appendingPathComponent("asset.png")
        try Self.png.write(to: image)
        let importResult = try await LibraryStore.importFiles([image], into: index)
        XCTAssertEqual(importResult.imported, 1)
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
        let mixedData = try JSONSerialization.data(withJSONObject: mixed)
        let retiredData = try JSONSerialization.data(withJSONObject: retired)
        let writer = try DatabaseQueue(path: index.path)
        try await writer.write { db in
            try db.execute(sql: "ALTER TABLE assets ADD COLUMN shared INTEGER NOT NULL DEFAULT 0")
            try db.execute(sql: "UPDATE assetcrate_agent_batches SET proposal = ? WHERE id = ?",
                           arguments: [mixedData, batch.id])
            try db.execute(sql: "INSERT INTO assetcrate_agent_batches(id, created_at, proposal, status) VALUES (?, ?, ?, 'approved')",
                           arguments: [retiredID, batch.createdAt, retiredData])
        }
        let reviewable = try LibraryStore.reviewableAgentBatches(in: index)
        XCTAssertEqual(reviewable.map(\.id), [batch.id])
        do { _ = try await LibraryStore.executeAgentBatch(retiredID, undo: false, in: index); XCTFail("Expected retired batch error") } catch {}
        try LibraryStore.reviewAgentBatch(try XCTUnwrap(reviewable.first), approve: true, in: index)
        let applied = try await LibraryStore.executeAgentBatch(batch.id, undo: false, in: index)
        XCTAssertEqual(try LibraryStore.open(index).assets.first?.rating, 4)
        try LibraryStore.reviewAgentBatch(applied, approve: true, in: index)
        _ = try await LibraryStore.executeAgentBatch(batch.id, undo: true, in: index)
        XCTAssertEqual(try LibraryStore.open(index).assets.first?.rating, 0)
        let shared = try await writer.read { try Int.fetchOne($0, sql: "SELECT shared FROM assets") }
        XCTAssertEqual(shared, 0)
    }

    func testRenamesManagedAssetAndKeepsFileIndexAndSidecarConsistent() async throws {
        let root = try profile()
        let index = try LibraryStore.create(in: root)
        let project = try XCTUnwrap(LibraryStore.changeProject(.create(name: "Game", defaults: false), in: index)?.projectID)
        let source = root.appendingPathComponent("Tone.png")
        try Self.png.write(to: source)
        let imported = try await LibraryStore.importFiles([source], into: index, scope: .project(project))
        XCTAssertEqual(imported.imported, 1)
        let initial = try LibraryStore.open(index)
        let asset = try XCTUnwrap(initial.assets.first)
        try LibraryStore.changeAssets([.tags(["音效"])], ids: [asset.id], in: index)

        try LibraryStore.renameAsset(asset.id, to: "tone", in: index)
        let caseChanged = try LibraryStore.open(index)
        let renamed = try XCTUnwrap(caseChanged.assets.first)
        let original = try XCTUnwrap(caseChanged.originalURL(for: renamed))
        XCTAssertEqual(renamed.name, "tone.png")
        XCTAssertEqual(original.lastPathComponent, "tone.png")
        let occupied = original.deletingLastPathComponent().appendingPathComponent("占用.png")
        try Data("Existing file".utf8).write(to: occupied)
        XCTAssertThrowsError(try LibraryStore.renameAsset(asset.id, to: "占用", in: index))
        XCTAssertEqual(try String(contentsOf: occupied, encoding: .utf8), "Existing file")
        XCTAssertThrowsError(try LibraryStore.renameAsset(asset.id, to: "../上一级", in: index))

        let queue = try DatabaseQueue(path: index.path)
        try await queue.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fail_asset_rename BEFORE UPDATE OF name ON assets
                WHEN NEW.name = '失败.png' BEGIN SELECT RAISE(ABORT, 'rename rejected'); END;
                """)
        }
        try queue.close()
        XCTAssertThrowsError(try LibraryStore.renameAsset(asset.id, to: "失败", in: index))
        XCTAssertEqual(try Data(contentsOf: original), Self.png)
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.deletingLastPathComponent().appendingPathComponent("失败.png").path))
        XCTAssertEqual(try LibraryStore.open(index).assets.first?.name, "tone.png")

        try LibraryStore.renameAsset(asset.id, to: "  新素材  ", in: index)
        let library = try LibraryStore.open(index)
        let updated = try XCTUnwrap(library.assets.first)
        let newURL = try XCTUnwrap(library.originalURL(for: updated))
        XCTAssertEqual(updated.id, asset.id)
        XCTAssertEqual(updated.name, "新素材.png")
        XCTAssertEqual(newURL.lastPathComponent, "新素材.png")
        XCTAssertEqual(updated.thumbnailPath, asset.thumbnailPath)
        XCTAssertEqual(updated.tags, ["音效"])
        XCTAssertEqual(library.matching(.project(project), query: "新素材").map(\.id), [asset.id])
        XCTAssertEqual(try Data(contentsOf: newURL), Self.png)
        XCTAssertEqual(try Data(contentsOf: source), Self.png)
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))

        let recoveredIndex = root.appendingPathComponent("renamed-recovery.sqlite")
        let recovery = try await LibraryStore.rebuildIndex(from: library.vaultURL, to: recoveredIndex)
        XCTAssertTrue(recovery.problems.isEmpty, recovery.problems.joined(separator: "\n"))
        let recovered = try LibraryStore.open(recoveredIndex)
        XCTAssertEqual(recovered.assets.first?.id, asset.id)
        XCTAssertEqual(recovered.assets.first?.name, "新素材.png")
        XCTAssertEqual(recovered.assets.first?.path, newURL.path)
    }

    func testRenamesLegacyAssetInIndex() throws {
        let root = try profile()
        let (index, queue) = try createIndex(in: root)
        let file = root.appendingPathComponent("original.png")
        try Self.png.write(to: file)
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO assets (id, name, file_path, mime_type, size, width, height, thumbnail_path, review_status, imported_at)
                VALUES ('legacy', 'original.png', ?, 'image/png', 0, 0, 0, '', 'inbox', 100)
                """, arguments: [file.path])
        }
        try queue.close()

        try LibraryStore.renameAsset("legacy", to: "旧素材", in: index)
        let library = try LibraryStore.open(index)
        let asset = try XCTUnwrap(library.assets.first)
        XCTAssertEqual(asset.name, "旧素材.png")
        XCTAssertEqual(library.originalURL(for: asset), file)
        XCTAssertEqual(try Data(contentsOf: file), Self.png)
    }

    func testSyncProjectAndCategoryAssetsAndRecoverFromPortableMetadataAfterIndexLoss() async throws {
        let root = try profile()
        let destination = root.appendingPathComponent("game/public/assets", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let index = try LibraryStore.create(in: root)
        let project = try XCTUnwrap(LibraryStore.changeProject(.create(name: "游戏", defaults: false), in: index)?.projectID)
        try LibraryStore.changeProject(.createCategory(project: project, parent: nil, name: "角色"), in: index)
        let parent = try XCTUnwrap(try LibraryStore.open(index).categories.first)
        try LibraryStore.changeProject(.createCategory(project: project, parent: parent.id, name: "大将"), in: index)
        let subcategory = try XCTUnwrap(try LibraryStore.open(index).categories.first { $0.parentID == parent.id })
        let originals = try (0..<4).map { item in
            let directory = root.appendingPathComponent("source-\(item)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            let source = directory.appendingPathComponent("关羽.png")
            try (Self.png + Data([UInt8(item)])).write(to: source)
            return source
        }
        let importResult = try await LibraryStore.importFiles(Array(originals.prefix(3)), into: index, scope: .category(project, subcategory.id))
        XCTAssertEqual(importResult.imported, 3)
        let all = try LibraryStore.open(index)
        let assets = all.assets.sorted { $0.id < $1.id }
        try LibraryStore.changeAssets([.review(.approved)], ids: [assets[0].id], in: index)
        try LibraryStore.changeAssets([.review(.archived), .favorite(true), .tags(["角色"]), .rating(4), .notes("用作原型")],
                                      ids: [assets[1].id], in: index)
        let rootImport = try await LibraryStore.importFiles([originals[3]], into: index, scope: .project(project))
        XCTAssertEqual(rootImport.imported, 1)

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
        XCTAssertEqual(first.resources.count, 3)
        XCTAssertEqual(first.copied, 3)
        XCTAssertTrue(first.problems.isEmpty)
        XCTAssertEqual(Set(first.resources.map(\.path)), ["\(scope)/关羽 (1).png", "\(scope)/关羽 (2).png", "\(scope)/关羽 (3).png"])
        XCTAssertEqual(try String(contentsOf: handEdited, encoding: .utf8), "manual file")
        XCTAssertEqual(try sync(.json).reused, 3)
        let typescript = try sync(.typescript)
        XCTAssertEqual(Set(typescript.resources.map(\.assetId)), Set(assets.map(\.id)))
        let swift = try sync(.swift)
        for manifest in [first, typescript, swift] {
            let url = destination.appendingPathComponent(try XCTUnwrap(manifest.manifestPath))
            XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).contains(assets[0].id))
        }

        let beforeLoss = try LibraryStore.open(index)
        let projectSync = try LibraryStore.syncProject(.init(projectId: project, destination: destination.path), in: index)
        XCTAssertEqual(Set(projectSync.resources.map(\.assetId)), Set(beforeLoss.assets.map(\.id)))
        XCTAssertEqual(projectSync.copied, 1)
        XCTAssertEqual(projectSync.reused, 3)
        XCTAssertTrue(projectSync.problems.isEmpty)
        let legacySidecar = URL(fileURLWithPath: assets[1].path).deletingLastPathComponent().appendingPathComponent("metadata.json")
        var metadata = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: legacySidecar)) as? [String: Any])
        XCTAssertNil(metadata["shared"])
        metadata["shared"] = true
        try JSONSerialization.data(withJSONObject: metadata).write(to: legacySidecar)
        try FileManager.default.removeItem(at: index)
        let thumbnails = root.appendingPathComponent("thumbnails", isDirectory: true)
        try FileManager.default.removeItem(at: thumbnails)
        let recovery = try await LibraryStore.rebuildIndex(from: beforeLoss.vaultURL, to: index)
        XCTAssertEqual(recovery.assets, 4)
        XCTAssertTrue(recovery.problems.isEmpty, recovery.problems.joined(separator: "\n"))
        let restored = try LibraryStore.open(index)
        XCTAssertEqual(restored.projects, beforeLoss.projects)
        XCTAssertEqual(restored.categories, beforeLoss.categories)
        XCTAssertEqual(restored.assets.map(\.id), beforeLoss.assets.map(\.id))
        XCTAssertTrue(restored.assets.allSatisfy { restored.thumbnailURL(for: $0) != nil })
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: restored.memberships.map { ($0.assetID, $0.categoryID) }),
                       Dictionary(uniqueKeysWithValues: beforeLoss.memberships.map { ($0.assetID, $0.categoryID) }))
        let favorited = try XCTUnwrap(restored.assets.first { $0.id == assets[1].id })
        XCTAssertEqual(favorited.rating, 4)
        XCTAssertEqual(favorited.notes, "用作原型")
        XCTAssertEqual(favorited.tags, ["角色"])
        XCTAssertTrue(favorited.favorite)
        do {
            _ = try await LibraryStore.rebuildIndex(from: beforeLoss.vaultURL, to: index)
            XCTFail("Rebuild must preserve an existing index")
        } catch let error as CocoaError {
            XCTAssertEqual(error.code, .fileWriteFileExists)
        }
    }

    func testPNGGenerationReadsLatin1AndCompressedInternationalTextAndIndexesExistingFiles() async throws {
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
        let importResult = try await LibraryStore.importFiles([image], into: index)
        XCTAssertEqual(importResult.imported, 1)
        let first = try LibraryStore.open(index)
        XCTAssertEqual(first.matching(.all, query: "动漫模型").first?.generation, parsed)
        do {
            let writer = try DatabaseQueue(path: index.path)
            try await writer.write { try $0.execute(sql: "UPDATE assets SET generation_json = NULL") }
            try writer.close()
        }
        XCTAssertEqual(try LibraryStore.indexPNGGeneration(in: index).assets, 1)
        XCTAssertEqual(try LibraryStore.indexPNGGeneration(in: index).assets, 0)
        XCTAssertEqual(try LibraryStore.open(index).matching(.all, query: "9223372036854775821").count, 1)
    }

    func testModelImportDistinguishesMetadataUpdatesFromContentChanges() async throws {
        let root = try profile()
        let index = try LibraryStore.create(in: root)
        let metadataOnly = root.appendingPathComponent("metadata.obj")
        let contentChanged = root.appendingPathComponent("changed.obj")
        let original = Data("v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 3\n".utf8)
        try original.write(to: metadataOnly)
        try original.write(to: contentChanged)

        func setAttribute(_ name: String, on url: URL) throws {
            var value: UInt8 = 1
            guard setxattr(url.path, name, &value, 1, 0, 0) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }

        let result = try await LibraryStore.importFiles([metadataOnly, contentChanged], into: index, mode: .copy, scope: .all) {
            source, mime, state in
            if source == metadataOnly { try setAttribute("com.assetcrate.test.selected", on: source) }
            let prepared = try await prepareFile(source, mime: mime, state: state)
            if source == metadataOnly {
                try setAttribute("com.assetcrate.test.accessed", on: source)
            } else {
                let before = try XCTUnwrap(statIfPresent(source))
                let file = try FileHandle(forWritingTo: source)
                try file.seek(toOffset: 2)
                try file.write(contentsOf: Data("2".utf8))
                try file.close()
                var times = [before.st_atimespec, before.st_mtimespec]
                XCTAssertEqual(utimensat(AT_FDCWD, source.path, &times, 0), 0)
                let after = try XCTUnwrap(statIfPresent(source))
                XCTAssertEqual(after.st_ino, before.st_ino)
                XCTAssertEqual(after.st_size, before.st_size)
                XCTAssertEqual(after.st_mtimespec.tv_sec, before.st_mtimespec.tv_sec)
                XCTAssertEqual(after.st_mtimespec.tv_nsec, before.st_mtimespec.tv_nsec)
                XCTAssertNotEqual(try sha256(source), prepared.hash)
            }
            return prepared
        } trash: { _ in XCTFail("Copy import must keep the source file") }

        XCTAssertEqual(result.imported, 1, result.messages.joined(separator: "\n"))
        XCTAssertEqual(result.failed, 1, result.messages.joined(separator: "\n"))
        let library = try LibraryStore.open(index)
        XCTAssertEqual(library.assets.map(\.name), [metadataOnly.lastPathComponent])
        let imported = try XCTUnwrap(library.assets.first.flatMap(library.originalURL))
        XCTAssertEqual(try Data(contentsOf: imported), original)
    }

    func testMixedMediaImportWaveformDeliveryAndRebuild() async throws {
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
        let importResult = try await LibraryStore.importFiles([image, sound, model], into: index, scope: .project(project))
        XCTAssertEqual(importResult.imported, 3)
        let library = try LibraryStore.open(index)
        XCTAssertEqual(Set(library.assets.map(\.mediaKind)), Set([.image, .audio, .model]))
        let audio = try XCTUnwrap(library.assets.first { $0.mediaKind == .audio })
        XCTAssertEqual(audio.durationMS, 1000)
        let waveform = try XCTUnwrap(library.thumbnailURL(for: audio))
        let decoded = try XCTUnwrap(AssetImageIO.thumbnail(waveform, maxPixels: 400))
        XCTAssertEqual(decoded.width, 384)
        XCTAssertEqual(decoded.height, 144)
        let rendererInput = try XCTUnwrap(library.assets.first { $0.mediaKind == .model })
        if MTLCreateSystemDefaultDevice() != nil {
            let thumbnail = try XCTUnwrap(library.thumbnailURL(for: rendererInput))
            XCTAssertEqual(AssetImageIO.thumbnail(thumbnail, maxPixels: 400)?.width, 360)
        }
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(library.originalURL(for: rendererInput))), try Data(contentsOf: model))

        try LibraryStore.changeAssets([.review(.approved)], ids: Set(library.assets.map(\.id)), in: index)
        let destination = root.appendingPathComponent("asset output", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let synced = try LibraryStore.syncProject(.init(projectId: project, destination: destination.path, manifest: .json), in: index)
        XCTAssertEqual(synced.resources.count, 3)
        XCTAssertEqual(synced.resources.first { $0.assetId == audio.id }?.path, "Game/tone.wav")

        let newIndex = root.appendingPathComponent("recovery.sqlite")
        let rebuilt = try await LibraryStore.rebuildIndex(from: library.vaultURL, to: newIndex)
        XCTAssertEqual(rebuilt.assets, 3)
        XCTAssertTrue(rebuilt.problems.isEmpty, rebuilt.problems.joined(separator: "\n"))
        let recovered = try LibraryStore.open(newIndex)
        let recoveredAudio = try XCTUnwrap(recovered.assets.first { $0.mediaKind == .audio })
        XCTAssertEqual(recoveredAudio.durationMS, 1000)
        XCTAssertNotNil(recovered.thumbnailURL(for: recoveredAudio))
        if MTLCreateSystemDefaultDevice() != nil {
            let recoveredModel = try XCTUnwrap(recovered.assets.first { $0.mediaKind == .model })
            XCTAssertNotNil(recovered.thumbnailURL(for: recoveredModel))
        }
    }

    func testImportsOggVorbisAndOpusWithWaveforms() async throws {
        let root = try profile()
        let index = try LibraryStore.create(in: root)
        let vorbis = try XCTUnwrap(Bundle.module.url(forResource: "tone", withExtension: "ogg", subdirectory: "Fixtures"))
        let opus = try XCTUnwrap(Bundle.module.url(forResource: "tone", withExtension: "opus", subdirectory: "Fixtures"))
        let alias = root.appendingPathComponent("same-tone.oga")
        try FileManager.default.copyItem(at: vorbis, to: alias)
        let corrupt = root.appendingPathComponent("corrupt.ogg")
        try Data("not audio".utf8).write(to: corrupt)

        let result = try await LibraryStore.importFiles([vorbis, opus, alias, corrupt], into: index)
        XCTAssertEqual(result.imported, 2, result.messages.joined(separator: "\n"))
        XCTAssertEqual(result.skipped, 1)
        XCTAssertEqual(result.failed, 1)
        let library = try LibraryStore.open(index)
        XCTAssertEqual(library.assets.count, 2)
        for asset in library.assets {
            XCTAssertEqual(asset.mediaKind, .audio)
            XCTAssertEqual(asset.mimeType, "audio/ogg")
            XCTAssertEqual(Double(try XCTUnwrap(asset.durationMS)), 500, accuracy: 25)
            let thumb = try XCTUnwrap(library.thumbnailURL(for: asset))
            XCTAssertEqual(AssetImageIO.thumbnail(thumb, maxPixels: 400)?.width, 384)
            let original = try XCTUnwrap(library.originalURL(for: asset))
            let expected = original.pathExtension == "opus" ? opus : vorbis
            XCTAssertEqual(try Data(contentsOf: original), try Data(contentsOf: expected))
        }

        let recoveredIndex = root.appendingPathComponent("ogg-recovery.sqlite")
        let rebuilt = try await LibraryStore.rebuildIndex(from: library.vaultURL, to: recoveredIndex)
        XCTAssertEqual(rebuilt.assets, 2)
        XCTAssertTrue(rebuilt.problems.isEmpty, rebuilt.problems.joined(separator: "\n"))
        let recovered = try LibraryStore.open(recoveredIndex)
        XCTAssertEqual(Set(recovered.assets.map(\.id)), Set(library.assets.map(\.id)))
        XCTAssertTrue(recovered.assets.allSatisfy { recovered.thumbnailURL(for: $0) != nil })
    }

    func testBackfillsExistingModelThumbnail() async throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Model thumbnails require a Metal device.") }
        let root = try profile()
        let index = try LibraryStore.create(in: root)
        let model = root.appendingPathComponent("triangle.obj")
        try "v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 3\n".write(to: model, atomically: false, encoding: .utf8)
        let imported = try await LibraryStore.importFiles([model], into: index)
        XCTAssertEqual(imported.imported, 1)
        let original = try XCTUnwrap(LibraryStore.open(index).assets.first)
        let queue = try DatabaseQueue(path: index.path)
        try await queue.write { db in try db.execute(sql: "UPDATE assets SET thumbnail_path = '' WHERE id = ?", arguments: [original.id]) }
        try queue.close()

        let updated = try await LibraryStore.backfillModelThumbnails(in: index)
        XCTAssertEqual(updated, 1)
        let library = try LibraryStore.open(index)
        let asset = try XCTUnwrap(library.assets.first)
        XCTAssertEqual(asset.id, original.id)
        XCTAssertEqual(asset.path, original.path)
        XCTAssertNotNil(library.thumbnailURL(for: asset))
        let secondPass = try await LibraryStore.backfillModelThumbnails(in: index)
        XCTAssertEqual(secondPass, 0)
    }

    func testAgentImportProposalApprovalApplyAndSafeUndo() async throws {
        let root = try profile()
        let index = try LibraryStore.create(in: root)
        let project = try XCTUnwrap(LibraryStore.changeProject(.create(name: "游戏", defaults: true), in: index)?.projectID)
        let category = try XCTUnwrap(try LibraryStore.open(index).categories.first)

        // Pre-seed one existing managed asset to verify SHA-256 deduplication during Agent import.
        let existingSource = root.appendingPathComponent("existing.png")
        try Self.png.write(to: existingSource)
        let seed = try await LibraryStore.importFiles([existingSource], into: index)
        XCTAssertEqual(seed.imported, 1)
        let existingAsset = try XCTUnwrap(LibraryStore.open(index).assets.first)

        let newHero = root.appendingPathComponent("new_hero.png")
        let heroPayload = Self.png + Data([1, 2, 3])
        try heroPayload.write(to: newHero)
        let dupCopy = root.appendingPathComponent("dup_copy.png")
        try Self.png.write(to: dupCopy)
        let badFile = root.appendingPathComponent("notes.txt")
        try Data("not an asset".utf8).write(to: badFile)
        let symlinkFile = root.appendingPathComponent("link_hero.png")
        try FileManager.default.createSymbolicLink(at: symlinkFile, withDestinationURL: newHero)

        // Reject unsupported format, symlinks, and vault-internal files.
        do { _ = try await LibraryStore.proposeAgentImport(.init(files: [badFile.path]), in: index); XCTFail("Expected unsupported error") } catch {}
        do { _ = try await LibraryStore.proposeAgentImport(.init(files: [symlinkFile.path]), in: index); XCTFail("Expected symlink error") } catch {}
        do { _ = try await LibraryStore.proposeAgentImport(.init(files: [existingAsset.path]), in: index); XCTFail("Expected vault file error") } catch {}

        let request = AgentImportRequest(
            files: [newHero.path, dupCopy.path],
            placement: .init(projectId: project, categoryId: category.id),
            tags: ["AI", "主角"],
            reviewStatus: .approved,
            favorite: true,
            rating: 4,
            notes: "首版入库"
        )
        let staleBatch = try await LibraryStore.proposeAgentImport(request, in: index)
        XCTAssertEqual(staleBatch.batchKind, .importAssets)
        XCTAssertEqual(staleBatch.assetCount, 2)
        XCTAssertEqual(staleBatch.imports?.count, 2)
        XCTAssertNil(staleBatch.imports?[0].duplicateAssetId)
        XCTAssertEqual(staleBatch.imports?[1].duplicateAssetId, existingAsset.id)
        XCTAssertTrue(staleBatch.approvalDetails(undo: false).contains("new_hero.png"))
        XCTAssertTrue(staleBatch.approvalDetails(undo: false).contains("重复提示"))

        // Unapproved execution must fail.
        do { _ = try await LibraryStore.executeAgentBatch(staleBatch.id, undo: false, in: index); XCTFail("Expected approval required") } catch {}

        // Tampering with source after approval must abort the whole batch without mutating the library.
        try LibraryStore.reviewAgentBatch(staleBatch, approve: true, in: index)
        try (Self.png + Data([9, 9, 9])).write(to: newHero)
        do { _ = try await LibraryStore.executeAgentBatch(staleBatch.id, undo: false, in: index); XCTFail("Expected source tamper conflict") } catch {}
        XCTAssertEqual(try LibraryStore.open(index).assets.count, 1)
        XCTAssertTrue(try LibraryStore.open(index).memberships.isEmpty)

        // Restore source, re-propose, approve, and apply.
        try heroPayload.write(to: newHero)
        let batch = try await LibraryStore.proposeAgentImport(request, in: index)
        try LibraryStore.reviewAgentBatch(batch, approve: true, in: index)
        let applied = try await LibraryStore.executeAgentBatch(batch.id, undo: false, in: index)
        XCTAssertEqual(applied.status, .applied)
        XCTAssertEqual(applied.imports?[0].appliedAction, "imported")
        XCTAssertEqual(applied.imports?[1].appliedAction, "linked")
        XCTAssertEqual(applied.imports?[1].appliedAssetId, existingAsset.id)
        let appliedAssetId = try XCTUnwrap(applied.imports?[0].appliedAssetId)

        // Idempotent apply returns the already-applied batch.
        let idempotentApply = try await LibraryStore.executeAgentBatch(batch.id, undo: false, in: index)
        XCTAssertEqual(idempotentApply.status, .applied)
        XCTAssertEqual(idempotentApply.imports?[0].appliedAssetId, appliedAssetId)

        let afterApply = try LibraryStore.open(index)
        XCTAssertEqual(afterApply.assets.count, 2)
        let importedAsset = try XCTUnwrap(afterApply.assets.first { $0.id == appliedAssetId })
        XCTAssertEqual(importedAsset.currentVersion, 1)
        XCTAssertEqual(importedAsset.tags, ["AI", "主角"])
        XCTAssertEqual(importedAsset.reviewStatus, "approved")
        XCTAssertEqual(importedAsset.rating, 4)
        XCTAssertTrue(importedAsset.favorite)
        XCTAssertEqual(importedAsset.notes, "首版入库")
        XCTAssertNotNil(afterApply.thumbnailURL(for: importedAsset))
        let sidecar = URL(fileURLWithPath: importedAsset.path).deletingLastPathComponent().appendingPathComponent("metadata.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: sidecar.path))
        XCTAssertEqual(afterApply.memberships.count, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: newHero.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dupCopy.path))

        // Undo requires approval and refuses if the user manually edited the newly imported asset.
        do { _ = try await LibraryStore.executeAgentBatch(batch.id, undo: true, in: index); XCTFail("Expected undo approval error") } catch {}
        try LibraryStore.reviewAgentBatch(applied, approve: true, in: index)
        try LibraryStore.changeAssets([.notes("人工补充备注")], ids: [appliedAssetId], in: index)
        var trashed: [URL] = []
        do {
            _ = try await LibraryStore.executeAgentBatch(batch.id, undo: true, in: index) { trashed.append($0) }
            XCTFail("Expected undo conflict after manual edit")
        } catch {}
        XCTAssertTrue(trashed.isEmpty)
        XCTAssertEqual(try LibraryStore.open(index).assets.count, 2)

        // Restore initial notes and run safe undo.
        try LibraryStore.changeAssets([.notes("首版入库")], ids: [appliedAssetId], in: index)
        let undone = try await LibraryStore.executeAgentBatch(batch.id, undo: true, in: index) { url in
            trashed.append(url)
            try FileManager.default.removeItem(at: url)
        }
        XCTAssertEqual(undone.status, .undone)
        XCTAssertEqual(trashed.count, 1)
        let afterUndo = try LibraryStore.open(index)
        XCTAssertEqual(afterUndo.assets.map(\.id), [existingAsset.id])
        XCTAssertTrue(afterUndo.memberships.isEmpty)
        let idempotentUndo = try await LibraryStore.executeAgentBatch(batch.id, undo: true, in: index) { trashed.append($0) }
        XCTAssertEqual(idempotentUndo.status, .undone)
        XCTAssertEqual(trashed.count, 1)
    }

    func testAgentOriginalUpdateProposalApprovalConflictApplyAndUndo() async throws {
        let root = try profile()
        let index = try LibraryStore.create(in: root)
        let project = try XCTUnwrap(LibraryStore.changeProject(.create(name: "游戏", defaults: true), in: index)?.projectID)
        let v1Source = root.appendingPathComponent("hero.png")
        try Self.png.write(to: v1Source)
        let imported = try await LibraryStore.importFiles([v1Source], into: index, scope: .project(project))
        XCTAssertEqual(imported.imported, 1)
        let hero = try XCTUnwrap(LibraryStore.open(index).assets.first)
        try LibraryStore.changeAssets([.tags(["主角"]), .rating(5)], ids: [hero.id], in: index)

        // Sync v1 into an engineering directory so we can verify sync detects v2 after Agent update.
        let engDir = root.appendingPathComponent("eng", isDirectory: true)
        try FileManager.default.createDirectory(at: engDir, withIntermediateDirectories: true)
        let syncReq = ProjectSyncRequest(projectId: project, categoryId: nil, destination: engDir.path, manifest: .json, mode: .incremental)
        let initialSync = try LibraryStore.syncProjectIncrementally(syncReq, in: index)
        XCTAssertEqual(initialSync.added, 1)

        let v2Source = root.appendingPathComponent("hero_v2.png")
        let v2Data = Self.png + Data([7, 8, 9])
        try v2Data.write(to: v2Source)
        let wrongFormat = root.appendingPathComponent("hero.pdf")
        try Data("%PDF-1.4\n%%EOF\n".utf8).write(to: wrongFormat)

        // Reject format mismatch and identical content.
        do { _ = try await LibraryStore.proposeAgentOriginalUpdate(.init(assetId: hero.id, sourcePath: wrongFormat.path), in: index); XCTFail("Expected format mismatch") } catch {}
        do { _ = try await LibraryStore.proposeAgentOriginalUpdate(.init(assetId: hero.id, sourcePath: v1Source.path), in: index); XCTFail("Expected noChanges") } catch {}

        // Propose, approve, tamper source before apply -> must fail cleanly.
        let tamperedBatch = try await LibraryStore.proposeAgentOriginalUpdate(.init(assetId: hero.id, sourcePath: v2Source.path, note: "初版重绘"), in: index)
        XCTAssertEqual(tamperedBatch.batchKind, .updateOriginal)
        XCTAssertTrue(tamperedBatch.approvalDetails(undo: false).contains("v1 → v2"))
        try LibraryStore.reviewAgentBatch(tamperedBatch, approve: true, in: index)
        try (Self.png + Data([4, 5, 6])).write(to: v2Source)
        do { _ = try await LibraryStore.executeAgentBatch(tamperedBatch.id, undo: false, in: index); XCTFail("Expected tamper conflict") } catch {}
        XCTAssertEqual(try LibraryStore.open(index).assets.first?.currentVersion, 1)

        // Re-propose, approve, apply -> registers v2 and marks engineering target outdated.
        try v2Data.write(to: v2Source)
        let batch = try await LibraryStore.proposeAgentOriginalUpdate(.init(assetId: hero.id, sourcePath: v2Source.path, note: "AI 重绘高光"), in: index)
        try LibraryStore.reviewAgentBatch(batch, approve: true, in: index)
        var trashed: [URL] = []
        let applied = try await LibraryStore.executeAgentBatch(batch.id, undo: false, in: index) { url in
            trashed.append(url)
            try FileManager.default.removeItem(at: url)
        }
        XCTAssertEqual(applied.status, .applied)
        XCTAssertEqual(applied.originalUpdate?.baselineVersion, 1)
        XCTAssertEqual(applied.originalUpdate?.appliedVersion, 2)
        let idempotentApply = try await LibraryStore.executeAgentBatch(batch.id, undo: false, in: index) { trashed.append($0) }
        XCTAssertEqual(idempotentApply.status, .applied)

        let updatedLibrary = try LibraryStore.open(index)
        let updatedHero = try XCTUnwrap(updatedLibrary.assets.first)
        XCTAssertEqual(updatedHero.id, hero.id)
        XCTAssertEqual(updatedHero.path, hero.path)
        XCTAssertEqual(updatedHero.currentVersion, 2)
        XCTAssertEqual(updatedHero.tags, ["主角"])
        XCTAssertEqual(updatedHero.rating, 5)
        let history = try XCTUnwrap(LibraryStore.versionHistory(for: hero.id, in: index))
        XCTAssertEqual(history.versions.map(\.number), [1, 2])
        XCTAssertEqual(history.versions.last?.note, "AI 重绘高光")

        let preview = try LibraryStore.previewProjectSync(syncReq, in: index)
        XCTAssertEqual(preview.entries.first?.status, .updated)
        XCTAssertEqual(preview.entries.first?.sourceVersion, 2)
        XCTAssertEqual(preview.entries.first?.deliveredVersion, 1)

        // Approve undo -> restores v1 as v3 while keeping v1 and v2 snapshots intact.
        try LibraryStore.reviewAgentBatch(applied, approve: true, in: index)
        let undone = try await LibraryStore.executeAgentBatch(batch.id, undo: true, in: index) { url in
            trashed.append(url)
            try FileManager.default.removeItem(at: url)
        }
        XCTAssertEqual(undone.status, .undone)
        XCTAssertEqual(undone.originalUpdate?.restoredVersion, 3)
        let restoredHero = try XCTUnwrap(LibraryStore.open(index).assets.first)
        XCTAssertEqual(restoredHero.currentVersion, 3)
        XCTAssertEqual(restoredHero.contentHash, hero.contentHash)
        let restoredHistory = try XCTUnwrap(LibraryStore.versionHistory(for: hero.id, in: index))
        XCTAssertEqual(restoredHistory.versions.map(\.number), [1, 2, 3])
        XCTAssertEqual(restoredHistory.versions.last?.source, .restored)
        XCTAssertEqual(restoredHistory.versions.last?.restoredFrom, 1)
    }
}
