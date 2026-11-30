import CoreGraphics
import Foundation

func preparePDF(_ source: URL) throws -> PreparedMedia {
    guard let document = CGPDFDocument(source as CFURL) else { throw ImportError.unsupportedAsset }
    if document.isEncrypted && !document.isUnlocked { return PreparedMedia() }
    guard let page = document.page(at: 1) else { throw ImportError.unsupportedAsset }
    let bounds = page.getBoxRect(.cropBox).standardized
    let rotated = abs(page.rotationAngle % 180) == 90
    let width = rotated ? bounds.height : bounds.width
    let height = rotated ? bounds.width : bounds.height
    guard width.isFinite, height.isFinite, width > 0, height > 0,
          max(width, height) <= CGFloat(Int32.max) else { return PreparedMedia() }
    let scale = min(1, 400 / max(width, height))
    let pixels = CGSize(width: max(1, (width * scale).rounded()), height: max(1, (height * scale).rounded()))
    let context = CGContext(data: nil, width: Int(pixels.width), height: Int(pixels.height),
                            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    let frame = CGRect(origin: .zero, size: pixels)
    context?.setFillColor(gray: 1, alpha: 1)
    context?.fill(frame)
    context?.concatenate(page.getDrawingTransform(.cropBox, rect: frame, rotate: 0, preserveAspectRatio: true))
    context?.drawPDFPage(page)
    return PreparedMedia(width: Int(width.rounded()), height: Int(height.rounded()),
                         thumbnail: context?.makeImage().flatMap { AssetImageIO.encoded($0) })
}
