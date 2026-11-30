import AppKit
import Foundation
import GLTFKit2
import Metal
import SceneKit

extension AssetMedia {
    public static func modelScene(_ url: URL, mimeType: String) throws -> SCNScene {
        try validateModel(url, mimeType: mimeType)
        return try readModelScene(url, mimeType: mimeType)
    }
}

func modelThumbnail(_ url: URL, mimeType: String) -> Data? {
    autoreleasepool { () -> Data? in
        guard !Task.isCancelled, let device = MTLCreateSystemDefaultDevice(),
              let scene = try? readModelScene(url, mimeType: mimeType) else { return nil }
        let (localCenter, localRadius) = scene.rootNode.boundingSphere
        guard localRadius.isFinite, localRadius > 0 else { return nil }
        let center = scene.rootNode.convertPosition(localCenter, to: nil)
        guard center.x.isFinite, center.y.isFinite, center.z.isFinite else { return nil }

        let pointOfView = SCNNode()
        let camera = SCNCamera()
        camera.fieldOfView = 42
        camera.zNear = Double(localRadius) / 100
        camera.zFar = Double(localRadius) * 10
        pointOfView.camera = camera
        let offset = CGFloat(localRadius)
        pointOfView.position = SCNVector3(center.x + offset * 2.2, center.y + offset * 1.5, center.z + offset * 2.2)
        scene.rootNode.addChildNode(pointOfView)
        pointOfView.look(at: center)

        scene.background.contents = NSColor(white: 0.89, alpha: 1)
        let renderer = SCNRenderer(device: device, options: nil)
        renderer.scene = scene
        renderer.pointOfView = pointOfView
        renderer.autoenablesDefaultLighting = true
        let image = renderer.snapshot(atTime: 0, with: CGSize(width: 360, height: 360), antialiasingMode: .multisampling2X)
        var rect = CGRect(origin: .zero, size: image.size)
        guard let pixels = image.cgImage(forProposedRect: &rect, context: nil, hints: nil),
              let raster = CGContext(data: nil, width: pixels.width, height: pixels.height,
                                     bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        raster.draw(pixels, in: CGRect(x: 0, y: 0, width: pixels.width, height: pixels.height))
        return raster.makeImage().flatMap { AssetImageIO.encoded($0) }
    }
}

private func readModelScene(_ url: URL, mimeType: String) throws -> SCNScene {
    let scene: SCNScene
    switch mimeType {
    case "model/gltf-binary":
        let asset = try GLTFAsset(url: url, options: [:])
        let source = GLTFSCNSceneSource(asset: asset)
        guard let model = source.defaultScene ?? source.scenes.first else { throw CocoaError(.fileReadCorruptFile) }
        scene = model
    case "model/obj":
        // A managed OBJ is a single file. Keep its geometry and ignore external material libraries.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("assetcrate-model-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 128 * 1024 * 1024
        else { throw CocoaError(.fileReadTooLarge) }
        let text = try String(contentsOf: url, encoding: .utf8)
        let contents = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .filter { line in line.split(whereSeparator: \.isWhitespace).first?.lowercased() != "mtllib" }
            .joined(separator: "\n")
        let copy = dir.appendingPathComponent("geometry.obj")
        try contents.write(to: copy, atomically: true, encoding: .utf8)
        scene = try SCNScene(url: copy)
    default:
        scene = try SCNScene(url: url)
    }
    guard scene.rootNode.geometry != nil || !scene.rootNode.childNodes(passingTest: { node, _ in node.geometry != nil }).isEmpty
    else { throw CocoaError(.fileReadCorruptFile) }
    return scene
}
