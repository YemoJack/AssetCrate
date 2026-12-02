@testable import AssetCrateCore
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
import zlib

final class SmartViewsAndSearchTests: XCTestCase {
    func testStructuredSearchQuerySyntaxAndFaultTolerance() async throws {
        let (root, index) = try makeLibrary()
        let projectID = try XCTUnwrap(LibraryStore.changeProject(.create(name: "Game", defaults: false), in: index)?.projectID)

        let heroV1 = try pngWithPrompt("hero.png", width: 128, height: 64,
                                       prompt: "watercolor dragon", model: "FluxPro", in: root)
        let heroV2 = try pngWithPrompt("hero-v2.png", width: 132, height: 64,
                                       prompt: "watercolor dragon", model: "FluxPro", in: root)
        let draftJPG = try jpeg("draft_banner.jpeg", width: 32, height: 16, in: root)
        let audioFile = try wav("click.wav", in: root)

        _ = try await LibraryStore.importFiles([heroV1, draftJPG], into: index, scope: .project(projectID))
        _ = try await LibraryStore.importFiles([audioFile], into: index, scope: .unassigned)

        var snapshot = try LibraryStore.open(index)
        let hero = try XCTUnwrap(snapshot.assets.first { $0.name == "hero.png" })
        let draft = try XCTUnwrap(snapshot.assets.first { $0.name == "draft_banner.jpeg" })
        let audio = try XCTUnwrap(snapshot.assets.first { $0.name == "click.wav" })

        try LibraryStore.changeAssets([.tags(["UI Icon", "精选"]), .favorite(true), .rating(5), .notes("主页头图")],
                                      ids: [hero.id], in: index)
        try LibraryStore.changeAssets([.tags(["draft", "banner"]), .rating(2)], ids: [draft.id], in: index)
        try LibraryStore.changeAssets([.tags(["sfx"]), .rating(4)], ids: [audio.id], in: index)

        // Update hero to v2 so versionCount == 2.
        _ = try await LibraryStore.updateOriginal(hero.id, input: heroV2, in: index) { try removeStagedFile($0) }
        snapshot = try LibraryStore.open(index)

        XCTAssertEqual(snapshot.matching(.all, query: #"tag:"UI Icon" rating:>=4 -tag:draft"#).map(\.id), [hero.id])
        XCTAssertEqual(snapshot.matching(.all, query: "format:jpg").map(\.id), [draft.id])
        XCTAssertEqual(snapshot.matching(.all, query: "kind:image -format:jpg").map(\.id), [hero.id])
        XCTAssertEqual(snapshot.matching(.all, query: "kind:音频").map(\.id), [audio.id])
        XCTAssertEqual(snapshot.matching(.all, query: "is:favorite").map(\.id), [hero.id])
        XCTAssertEqual(snapshot.matching(.all, query: "favorite:false rating:>=4").map(\.id), [audio.id])
        XCTAssertEqual(snapshot.matching(.all, query: "has:versions").map(\.id), [hero.id])
        XCTAssertEqual(snapshot.matching(.all, query: "versions:>=2").map(\.id), [hero.id])
        XCTAssertEqual(snapshot.matching(.all, query: "-has:versions kind:image").map(\.id), [draft.id])
        XCTAssertEqual(snapshot.matching(.all, query: "width:>=100 height:<=64").map(\.id), [hero.id])
        XCTAssertEqual(snapshot.matching(.all, query: "size:>0.1kb size:<1mb format:png").map(\.id), [hero.id])
        XCTAssertEqual(snapshot.matching(.all, query: "unassigned:true").map(\.id), [audio.id])
        XCTAssertEqual(snapshot.matching(.all, query: "-unassigned:true format:jpg").map(\.id), [draft.id])
        XCTAssertEqual(snapshot.matching(.all, query: "prompt:watercolor model:flux").map(\.id), [hero.id])
        XCTAssertEqual(snapshot.matching(.all, query: "kind:image -banner").map(\.id), [hero.id])
        // Fault tolerance: unknown keys or incomplete syntax fall back to plain text without crashing.
        XCTAssertEqual(snapshot.matching(.all, query: "unknown:xyz").count, 0)
        XCTAssertEqual(snapshot.matching(.all, query: "rating:").count, 0)
    }

    func testSmartViewCRUDDynamicCountsAndPortableRebuildRecovery() async throws {
        let (root, index) = try makeLibrary()
        let first = try jpeg("a.jpg", width: 40, height: 20, in: root)
        let second = try jpeg("b.jpg", width: 80, height: 40, in: root)
        _ = try await LibraryStore.importFiles([first, second], into: index)

        var snapshot = try LibraryStore.open(index)
        let assetA = try XCTUnwrap(snapshot.assets.first { $0.name == "a.jpg" })
        let assetB = try XCTUnwrap(snapshot.assets.first { $0.name == "b.jpg" })

        XCTAssertThrowsError(try LibraryStore.saveSmartView(SmartViewInput(name: "  ", query: "rating:>=4"), in: index))
        XCTAssertThrowsError(try LibraryStore.saveSmartView(SmartViewInput(name: "Empty", query: "  "), in: index))

        let highRated = try LibraryStore.saveSmartView(
            SmartViewInput(name: "高分图片", symbol: "sparkles", query: "rating:>=4 width:>=50",
                           filter: SmartViewFilter(mediaKind: .image)),
            in: index
        )
        let favDrafts = try LibraryStore.saveSmartView(
            SmartViewInput(name: "收藏素材", symbol: "star.circle", query: "",
                           filter: SmartViewFilter(favoritesOnly: true)),
            in: index
        )

        snapshot = try LibraryStore.open(index)
        XCTAssertEqual(snapshot.smartViews.map(\.id), [highRated.id, favDrafts.id])
        XCTAssertTrue(snapshot.matching(.smartView(highRated.id), query: "").isEmpty)

        // Mutating assets dynamically updates Smart View match results.
        try LibraryStore.changeAssets([.rating(5), .favorite(true)], ids: [assetB.id], in: index)
        try LibraryStore.changeAssets([.rating(5)], ids: [assetA.id], in: index)
        snapshot = try LibraryStore.open(index)
        XCTAssertEqual(snapshot.matching(.smartView(highRated.id), query: "").map(\.id), [assetB.id])
        XCTAssertEqual(snapshot.matching(.smartView(favDrafts.id), query: "").map(\.id), [assetB.id])

        // Edit smart view to lower width threshold so both assets match.
        let edited = try LibraryStore.saveSmartView(
            SmartViewInput(id: highRated.id, name: "全部高分图", symbol: "photo.stack",
                           query: "rating:>=4 width:>=30", filter: SmartViewFilter(mediaKind: .image)),
            in: index
        )
        XCTAssertEqual(edited.name, "全部高分图")
        snapshot = try LibraryStore.open(index)
        XCTAssertEqual(Set(snapshot.matching(.smartView(highRated.id), query: "").map(\.id)), [assetA.id, assetB.id])

        // Rebuild index from vault and verify Smart Views are restored from .assetcrate-projects.json!
        let rebuilt = root.appendingPathComponent("rebuilt-smart-views.sqlite")
        let recovery = try await LibraryStore.rebuildIndex(from: snapshot.vaultURL, to: rebuilt)
        XCTAssertTrue(recovery.problems.isEmpty, recovery.problems.joined(separator: "\n"))
        let rebuiltSnapshot = try LibraryStore.open(rebuilt)
        XCTAssertEqual(rebuiltSnapshot.smartViews.map(\.name), ["全部高分图", "收藏素材"])
        XCTAssertEqual(rebuiltSnapshot.smartViews.first?.query, "rating:>=4 width:>=30")
        XCTAssertEqual(rebuiltSnapshot.smartViews.first?.filter.mediaKind, .image)
        XCTAssertEqual(Set(rebuiltSnapshot.matching(.smartView(highRated.id), query: "").map(\.id)), [assetA.id, assetB.id])

        // Delete smart view preserves assets cleanly.
        try LibraryStore.deleteSmartView(id: favDrafts.id, in: index)
        let afterDelete = try LibraryStore.open(index)
        XCTAssertEqual(afterDelete.smartViews.map(\.id), [highRated.id])
        XCTAssertEqual(afterDelete.assets.count, 2)
    }

    private func makeLibrary() throws -> (URL, URL) {
        let temporary = try XCTUnwrap(canonicalFileURL(FileManager.default.temporaryDirectory))
        let root = temporary.appendingPathComponent(newIdentifier(), isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return (root, try LibraryStore.create(in: root))
    }

    private func pngWithPrompt(_ name: String, width: Int, height: Int, prompt: String, model: String, in root: URL) throws -> URL {
        let url = root.appendingPathComponent(name)
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
        context.setFillColor(red: 0.3, green: 0.6, blue: 0.9, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let encoded = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(encoded, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        let raw = encoded as Data
        let payload = Data("parameters\0\(prompt)\nSteps: 20, Model: \(model)".utf8)
        let typeData = Data("tEXt".utf8)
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
        try Data(raw.dropLast(12) + chunk + raw.suffix(12)).write(to: url)
        return url
    }

    private func jpeg(_ name: String, width: Int, height: Int, in root: URL) throws -> URL {
        let url = root.appendingPathComponent(name)
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 0.7, green: 0.3, blue: 0.2, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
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
}
