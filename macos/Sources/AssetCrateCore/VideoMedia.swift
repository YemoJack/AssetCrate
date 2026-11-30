import AVFoundation
import Foundation

extension AssetMedia {
    public static func localVideo(_ url: URL) -> AVURLAsset {
        AVURLAsset(url: url, options: [
            AVURLAssetReferenceRestrictionsKey: NSNumber(value: AVAssetReferenceRestrictions.forbidAll.rawValue),
            AVURLAssetPreferPreciseDurationAndTimingKey: true,
        ])
    }
}

func prepareVideo(_ source: URL) async throws -> PreparedMedia {
    let asset = AssetMedia.localVideo(source)
    return try await withTaskCancellationHandler {
        let track: AVAssetTrack
        let duration: CMTime
        do {
            guard let first = try await asset.loadTracks(withMediaType: .video).first else {
                throw ImportError.unsupportedAsset
            }
            track = first
            duration = try await asset.load(.duration)
        } catch {
            try Task.checkCancellation()
            throw ImportError.unsupportedAsset
        }

        let seconds = duration.seconds
        guard seconds.isFinite, seconds > 0, seconds < Double(Int64.max) / 2_000 else {
            throw ImportError.unsupportedAsset
        }
        var result = PreparedMedia(durationMS: max(1, Int64((seconds * 1_000).rounded())))
        if let (size, transform) = try? await track.load(.naturalSize, .preferredTransform) {
            let bounds = CGRect(origin: .zero, size: size).applying(transform).standardized
            if bounds.width.isFinite, bounds.height.isFinite, bounds.width > 0, bounds.height > 0,
               max(bounds.width, bounds.height) <= CGFloat(Int32.max) {
                result.width = Int(bounds.width.rounded())
                result.height = Int(bounds.height.rounded())
            }
        }

        try Task.checkCancellation()
        guard (try? await asset.load(.isPlayable)) == true else { return result }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 400, height: 400)
        let first = CMTime(seconds: min(1, seconds / 4), preferredTimescale: 600)
        let poster = await withTaskCancellationHandler {
            for time in [first, .zero] {
                if Task.isCancelled { return nil as Data? }
                if let frame = try? await generator.image(at: time).image, let encoded = AssetImageIO.encoded(frame) {
                    return encoded
                }
            }
            return nil
        } onCancel: {
            generator.cancelAllCGImageGeneration()
        }
        try Task.checkCancellation()
        result.thumbnail = poster
        return result
    } onCancel: {
        asset.cancelLoading()
    }
}
