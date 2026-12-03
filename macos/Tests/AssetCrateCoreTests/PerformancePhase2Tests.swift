@testable import AssetCrateCore
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest

final class PerformancePhase2Tests: XCTestCase {
    func testFastJSONStringArrayMatchesFoundation() {
        let samples = [
            "",
            "[]",
            " [ ] ",
            #"["ui","icon","角色"]"#,
            #"["a\"b","c\\d","e\/f","line\nbreak\t\r\b\f"]"#,
            #"["emoji \uD83D\uDE00", "caf\u00e9"]"#,
            #"["", "single"]"#,
            #"not-json"#,
            #"[1, 2, 3]"#,
            #"["unterminated"#,
            #"["a",] "#,
            #"["a"] trailing"#,
        ]
        for sample in samples {
            let expected = (try? JSONDecoder().decode([String].self, from: Data(sample.utf8))) ?? []
            let actual = FastJSON.decodeStringArray(sample)
            XCTAssertEqual(actual, expected, "Mismatch for sample: \(sample)")
        }
    }

    func testFastJSONGenerationMetadataMatchesFoundation() {
        let samples = [
            "",
            "{}",
            #"{"prompt":"cyberpunk city","model":"flux-dev","steps":"28","seed":"42","sampler":"euler","negativePrompt":"blurry"}"#,
            #"{"prompt":"line 1\n\"quoted\"\\slash","model":null,"steps":"30"}"#,
            #"{"prompt":"caf\u00e9 \uD83C\uDFA8","model":"sdxl"}"#,
            #"{"prompt":"ok","extraNested":{"a":[1,2]}}"#,
            #"{"steps":20}"#,
            #"invalid"#,
        ]
        for sample in samples {
            let expected: ImageGenerationMetadata? = sample.isEmpty
                ? nil
                : (try? JSONDecoder().decode(ImageGenerationMetadata.self, from: Data(sample.utf8)))
            let actual = FastJSON.decodeGenerationMetadata(sample)
            XCTAssertEqual(actual, expected, "Mismatch for generation sample: \(sample)")
        }
    }

    func testContainsTransparencyAcrossPixelLayouts() throws {
        let layouts: [(name: String, bitmapInfo: UInt32, alphaOffset: Int)] = [
            ("RGBA_big", CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue, 3),
            ("RGBA_default", CGImageAlphaInfo.premultipliedLast.rawValue, 3),
            ("ARGB_big", CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Big.rawValue, 0),
            ("BGRA_little", CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue, 3),
            ("ABGR_little", CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Little.rawValue, 0),
        ]
        // Use odd width (13) so both SIMD4 chunks and scalar tail loop are exercised.
        let width = 13
        let height = 7
        let bpr = width * 4
        let colorSpace = CGColorSpaceCreateDeviceRGB()

        for layout in layouts {
            var opaque = [UInt8](repeating: 0, count: bpr * height)
            for i in 0..<(width * height) {
                opaque[i * 4 + layout.alphaOffset] = 255
            }
            let opaqueProvider = try XCTUnwrap(CGDataProvider(data: Data(opaque) as CFData))
            let opaqueImage = try XCTUnwrap(CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: bpr, space: colorSpace,
                bitmapInfo: CGBitmapInfo(rawValue: layout.bitmapInfo),
                provider: opaqueProvider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
            ))
            XCTAssertFalse(AssetImageIO.containsTransparency(opaqueImage), "Opaque \(layout.name) must be false")

            // Put single semi-transparent pixel in the very last pixel (tests tail loop).
            var transparentTail = opaque
            transparentTail[(height - 1) * bpr + (width - 1) * 4 + layout.alphaOffset] = 254
            let tailProvider = try XCTUnwrap(CGDataProvider(data: Data(transparentTail) as CFData))
            let tailImage = try XCTUnwrap(CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: bpr, space: colorSpace,
                bitmapInfo: CGBitmapInfo(rawValue: layout.bitmapInfo),
                provider: tailProvider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
            ))
            XCTAssertTrue(AssetImageIO.containsTransparency(tailImage), "Tail alpha \(layout.name) must be true")

            // Put single transparent pixel in SIMD4 lane.
            var transparentSIMD = opaque
            transparentSIMD[2 * bpr + 2 * 4 + layout.alphaOffset] = 0
            let simdProvider = try XCTUnwrap(CGDataProvider(data: Data(transparentSIMD) as CFData))
            let simdImage = try XCTUnwrap(CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: bpr, space: colorSpace,
                bitmapInfo: CGBitmapInfo(rawValue: layout.bitmapInfo),
                provider: simdProvider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
            ))
            XCTAssertTrue(AssetImageIO.containsTransparency(simdImage), "SIMD alpha \(layout.name) must be true")
        }
    }

    func testHasAlphaPersistenceAndSnapshotPatching() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("assetcrate-phase2-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let index = try LibraryStore.create(in: root)
        let opaquePNG = root.appendingPathComponent("opaque.png")
        let alphaPNG = root.appendingPathComponent("alpha.png")
        try makePNG(width: 16, height: 16, alpha: 1.0).write(to: opaquePNG)
        try makePNG(width: 16, height: 16, alpha: 0.5).write(to: alphaPNG)

        let imported = try await LibraryStore.importFiles([opaquePNG, alphaPNG], into: index)
        XCTAssertEqual(imported.imported, 2)

        let snapshot = try LibraryStore.open(index)
        let opaqueAsset = try XCTUnwrap(snapshot.assets.first(where: { $0.name == "opaque.png" }))
        let alphaAsset = try XCTUnwrap(snapshot.assets.first(where: { $0.name == "alpha.png" }))
        XCTAssertEqual(opaqueAsset.hasAlpha, false)
        XCTAssertEqual(alphaAsset.hasAlpha, true)

        try LibraryStore.changeAssets([.favorite(true), .rating(4), .tags(["hero", "ui"])], ids: [opaqueAsset.id], in: index)
        let fetched = try LibraryStore.fetchAssets(ids: [opaqueAsset.id], in: index)
        XCTAssertEqual(fetched.count, 1)
        XCTAssertTrue(fetched[0].favorite)
        XCTAssertEqual(fetched[0].rating, 4)
        XCTAssertEqual(fetched[0].tags, ["hero", "ui"])

        let patched = try XCTUnwrap(snapshot.patching(updatedAssets: fetched))
        XCTAssertNotEqual(patched.revision, snapshot.revision)
        XCTAssertEqual(patched.assets.map(\.id), snapshot.assets.map(\.id))
        XCTAssertEqual(patched.favoriteCount, 1)
        XCTAssertEqual(patched.asset(withID: opaqueAsset.id)?.rating, 4)
        XCTAssertEqual(patched.matching(.all, query: "tag:hero rating:>=4").map(\.id), [opaqueAsset.id])
    }

    func testRecommendedDecodeConcurrencyBoundsLargeMedia() {
        XCTAssertEqual(AssetImageIO.recommendedDecodeConcurrency(itemCount: 1, hasLargeMedia: false, processorCount: 16), 1)
        XCTAssertEqual(AssetImageIO.recommendedDecodeConcurrency(itemCount: 32, hasLargeMedia: false, processorCount: 16), 4)
        XCTAssertEqual(AssetImageIO.recommendedDecodeConcurrency(itemCount: 32, hasLargeMedia: true, processorCount: 16), 2)
        XCTAssertEqual(AssetImageIO.recommendedDecodeConcurrency(itemCount: 3, hasLargeMedia: false, processorCount: 16), 3)
        XCTAssertEqual(AssetImageIO.recommendedDecodeConcurrency(itemCount: 32, hasLargeMedia: false, processorCount: 2), 2)

        XCTAssertFalse(AssetImageIO.isHeavyMedia(mime: "image/png", fileSize: 500_000, maxDimension: 1024))
        XCTAssertTrue(AssetImageIO.isHeavyMedia(mime: "image/png", fileSize: 500_000, maxDimension: 4000))
        XCTAssertTrue(AssetImageIO.isHeavyMedia(mime: "image/jpeg", fileSize: 5_000_000, maxDimension: 1200))
        XCTAssertTrue(AssetImageIO.isHeavyMedia(mime: "image/vnd.adobe.photoshop", fileSize: 100_000, maxDimension: 512))
        XCTAssertTrue(AssetImageIO.isHeavyMedia(mime: "video/mp4", fileSize: 100_000))
    }

    func testPixelDimensionsHeaderProbe() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("assetcrate-dims-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let url = root.appendingPathComponent("sample.png")
        try makePNG(width: 32, height: 20, alpha: 1.0).write(to: url)
        let dims = try XCTUnwrap(AssetImageIO.pixelDimensions(url))
        XCTAssertEqual(dims.width, 32)
        XCTAssertEqual(dims.height, 20)
    }

    func testSnapshotEvictTransientCachesPreservesResults() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("assetcrate-evict-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let index = try LibraryStore.create(in: root)
        let aURL = root.appendingPathComponent("beta.png")
        let bURL = root.appendingPathComponent("alpha.png")
        try makePNG(width: 16, height: 16, alpha: 1.0).write(to: aURL)
        try makePNG(width: 16, height: 16, alpha: 0.5).write(to: bURL)
        _ = try await LibraryStore.importFiles([aURL, bURL], into: index)

        let snapshot = try LibraryStore.open(index)
        XCTAssertFalse(snapshot.indexCache.hasTransientCachesLoaded)

        let beforeSearch = snapshot.matching(.all, query: "alpha").map(\.id)
        let beforeSorted = snapshot.sortedByName(snapshot.assets, ascending: true).map(\.name)
        XCTAssertTrue(snapshot.indexCache.hasTransientCachesLoaded)

        snapshot.evictTransientCaches()
        XCTAssertFalse(snapshot.indexCache.hasTransientCachesLoaded)

        // Structural lookup remains intact and transient caches rebuild identically on demand.
        XCTAssertEqual(snapshot.assets.count, 2)
        XCTAssertEqual(snapshot.matching(.all, query: "alpha").map(\.id), beforeSearch)
        XCTAssertEqual(snapshot.sortedByName(snapshot.assets, ascending: true).map(\.name), beforeSorted)
        XCTAssertTrue(snapshot.indexCache.hasTransientCachesLoaded)
    }

    private func makePNG(width: Int, height: Int, alpha: CGFloat) throws -> Data {
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setBlendMode(.copy)
        ctx.setFillColor(red: 0.2, green: 0.5, blue: 0.8, alpha: alpha)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let img = try XCTUnwrap(ctx.makeImage())
        let data = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, img, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return data as Data
    }
}
