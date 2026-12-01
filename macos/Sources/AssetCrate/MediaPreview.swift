import AppKit
import AssetCrateCore
import AVFoundation
import AVKit
import QuickLookUI
import SceneKit
import SwiftUI

extension AssetMediaKind {
    var symbol: String {
        switch self {
        case .image: "photo"
        case .audio: "waveform"
        case .model: "cube"
        case .video: "film"
        case .document: "doc.richtext"
        case .font: "textformat"
        }
    }
    var label: String {
        switch self {
        case .image: "图片"
        case .audio: "音频"
        case .model: "3D 模型"
        case .video: "视频"
        case .document: "文档"
        case .font: "字体"
        }
    }
}

func playbackTime(_ seconds: TimeInterval) -> String {
    let total = max(0, Int(seconds.rounded(.down)))
    return String(format: "%d:%02d", total / 60, total % 60)
}

func assetDuration(_ milliseconds: Int64) -> String {
    if (1..<1_000).contains(milliseconds) {
        return (Double(milliseconds) / 1_000).formatted(.number.precision(.fractionLength(1...3))) + " 秒"
    }
    return playbackTime(Double(milliseconds) / 1_000)
}

struct MediaPreview: View {
    let snapshot: LibrarySnapshot
    let asset: LibraryAsset
    let loader: ImageLoader
    var version: VersionPreviewSource?
    @Environment(\.dismiss) private var dismiss
    @State private var original: URL?
    @State private var loaded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(version.map { "\(asset.name) · v\($0.number)" } ?? asset.name).font(.headline).lineLimit(1)
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if let original {
                switch asset.mediaKind {
                case .image where version != nil, .document where version != nil:
                    VersionQuickLook(url: original)
                case .audio: AudioPreview(asset: asset, snapshot: snapshot, url: original, loader: loader, usesCurrentThumbnail: version == nil)
                case .model: ModelPreview(asset: asset, url: original)
                case .video: VideoPreview(url: original)
                case .font: FontPreview(url: original)
                default: ContentUnavailableView("当前系统无法预览此素材", systemImage: asset.mediaKind.symbol)
                }
            } else if loaded {
                ContentUnavailableView("原文件不可用", systemImage: asset.mediaKind.symbol)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding()
        .frame(minWidth: 550, minHeight: asset.mediaKind == .audio ? 280 : 500)
        .task {
            if let version {
                original = version.url
            } else {
                original = await Task.detached { snapshot.originalURL(for: asset) }.value
            }
            loaded = true
        }
    }
}

private struct VersionQuickLook: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> QLPreviewView {
        QLPreviewView(frame: .zero, style: .normal)
    }

    func updateNSView(_ view: QLPreviewView, context: Context) {
        if view.previewItem?.previewItemURL != url {
            view.previewItem = url as NSURL
        }
    }

    static func dismantleNSView(_ view: QLPreviewView, coordinator: Void) {
        view.close()
    }
}

private struct VideoPreview: View {
    let url: URL
    @State private var player: AVPlayer?
    @State private var problem: String?
    @State private var muted = false

    var body: some View {
        Group {
            if let problem {
                ContentUnavailableView("当前系统无法预览此视频", systemImage: "film", description: Text(problem))
            } else if let player, let item = player.currentItem {
                VStack(alignment: .trailing, spacing: 10) {
                    PlayerSurface(player: player)
                        .accessibilityLabel("视频播放器")
                        .accessibilityIdentifier("AssetCrate.Video.Player")
                    Button(muted ? "取消静音" : "静音") {
                        muted.toggle()
                        player.isMuted = muted
                    }
                    .accessibilityIdentifier("AssetCrate.Video.Mute")
                }
                .onReceive(item.publisher(for: \.status).receive(on: DispatchQueue.main)) { status in
                    guard status == .failed else { return }
                    problem = item.error?.localizedDescription ?? "视频编码不受支持。"
                    stopPlayback()
                }
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: url) {
            let asset = AssetMedia.localVideo(url)
            do {
                let playable = try await asset.load(.isPlayable)
                guard !Task.isCancelled else { return }
                if playable { player = AVPlayer(playerItem: AVPlayerItem(asset: asset)) }
                else { problem = "原件已保留，可导出到兼容的播放器。" }
            } catch {
                if !Task.isCancelled { problem = error.localizedDescription }
            }
        }
        .onDisappear { stopPlayback() }
    }

    private struct PlayerSurface: NSViewRepresentable {
        let player: AVPlayer

        func makeNSView(context: Context) -> AVPlayerView {
            let view = AVPlayerView()
            view.controlsStyle = .inline
            view.player = player
            return view
        }

        func updateNSView(_ view: AVPlayerView, context: Context) {
            if view.player !== player { view.player = player }
        }

        static func dismantleNSView(_ view: AVPlayerView, coordinator: Void) {
            view.player = nil
        }
    }

    private func stopPlayback() {
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
    }
}

private struct FontPreview: View {
    let url: URL
    @State private var text = "Aa 永 123"
    @State private var size = 96.0
    @State private var image: CGImage?
    @State private var face: AssetMedia.FontFace?
    @State private var loaded = false

    private struct Sample: Hashable {
        let url: URL
        let text: String
        let size: Double
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let face {
                Text([face.family, face.style].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.headline)
                TextField("示例文字", text: $text)
                    .textFieldStyle(.roundedBorder)
                HStack {
                    Text("字号")
                    Slider(value: $size, in: 12...150, step: 1).accessibilityLabel("字号")
                    Text("\(Int(size)) pt").monospacedDigit()
                }
                if let image {
                    Image(decorative: image, scale: 1).resizable().scaledToFit()
                        .accessibilityLabel("字体样张")
                } else {
                    Image(systemName: "textformat").accessibilityLabel("字体样张不可用")
                }
            } else if loaded {
                ContentUnavailableView("当前系统无法预览此字体", systemImage: "textformat")
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: url) {
            let opened = await Task.detached { AssetMedia.fontFace(url) }.value
            guard !Task.isCancelled else { return }
            face = opened
            loaded = true
        }
        .task(id: Sample(url: url, text: text, size: size)) {
            try? await Task.sleep(for: .milliseconds(75))
            guard !Task.isCancelled else { return }
            let sample = String(text.prefix(480))
            let points = size
            let rendered = await Task.detached { AssetMedia.fontSample(url, text: sample, size: points) }.value
            if !Task.isCancelled { image = rendered }
        }
    }
}

private struct AudioPreview: View {
    let asset: LibraryAsset
    let snapshot: LibrarySnapshot
    let url: URL
    let loader: ImageLoader
    let usesCurrentThumbnail: Bool
    @State private var player: AVAudioPlayer?
    @State private var decodedAudio: DecodedAudioPreview?
    @State private var wave: CGImage?
    @State private var position = 0.0
    @State private var playing = false
    @State private var seeking = false
    @State private var error: String?

    var body: some View {
        VStack(spacing: 12) {
            if let wave {
                Image(decorative: wave, scale: 1).resizable().scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            } else {
                Image(systemName: "waveform").font(.largeTitle).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 130)
            }
            if let player {
                HStack {
                    Button(action: togglePlayback) {
                        Image(systemName: playing ? "pause.fill" : "play.fill")
                    }
                    .accessibilityLabel(playing ? "暂停" : "播放")
                    .accessibilityIdentifier(playing ? "AssetCrate.Audio.Pause" : "AssetCrate.Audio.Play")
                    Slider(value: $position, in: 0...max(0.001, player.duration), onEditingChanged: { editing in
                        seeking = editing
                        if !editing { player.currentTime = position }
                    })
                    .accessibilityLabel("播放进度")
                    Text("\(playbackTime(position)) / \(playbackTime(player.duration))").monospacedDigit()
                }
                .onReceive(Timer.publish(every: 0.2, on: .main, in: .common).autoconnect()) { _ in
                    playing = player.isPlaying
                    if !seeking { position = player.currentTime }
                }
            } else if let error {
                Text(error).foregroundStyle(.secondary)
            } else {
                ProgressView()
            }
        }
        .task {
            let thumbnail = usesCurrentThumbnail ? await loader.thumbnail(for: asset, in: snapshot) : nil
            do {
                try Task.checkCancellation()
                wave = thumbnail?.image
                let audio = try AVAudioPlayer(contentsOf: url)
                if audio.prepareToPlay() || asset.mimeType != "audio/ogg" {
                    player = audio
                } else {
                    let decoded = try await DecodedAudioPreview.convert(url)
                    try Task.checkCancellation()
                    let pcmPlayer = try AVAudioPlayer(contentsOf: decoded.url)
                    guard pcmPlayer.prepareToPlay() else {
                        error = "当前系统无法预览此音频。"
                        return
                    }
                    decodedAudio = decoded
                    player = pcmPlayer
                }
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
        .onDisappear {
            player?.stop()
            player = nil
            decodedAudio = nil
        }
    }

    private func togglePlayback() {
        guard let player else { return }
        if player.isPlaying { player.pause() } else { player.play() }
        playing = player.isPlaying
    }
}

private final class DecodedAudioPreview: Sendable {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("assetcrate-audio-\(UUID()).caf")

    deinit { try? FileManager.default.removeItem(at: url) }

    static func convert(_ url: URL) async throws -> DecodedAudioPreview {
        try Task.checkCancellation()
        let input = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: true)
        let format = input.processingFormat
        var remainingFrames = input.length
        guard remainingFrames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let decoded = DecodedAudioPreview()
        let output = try AVAudioFile(forWriting: decoded.url, settings: format.settings,
                                     commonFormat: .pcmFormatInt16, interleaved: true)
        // Core Audio can decode Ogg Opus even when AVAudioPlayer cannot prepare the original.
        while remainingFrames > 0 {
            try Task.checkCancellation()
            let frames = AVAudioFrameCount(min(remainingFrames, Int64(buffer.frameCapacity)))
            try input.read(into: buffer, frameCount: frames)
            guard buffer.frameLength > 0 else { throw CocoaError(.fileReadCorruptFile) }
            try output.write(from: buffer)
            remainingFrames -= Int64(buffer.frameLength)
        }
        return decoded
    }
}

private struct ModelPreview: View {
    let asset: LibraryAsset
    let url: URL
    @State private var scene: SCNScene?
    @State private var error: String?

    var body: some View {
        Group {
            if let scene {
                SceneView(scene: scene, options: [.allowsCameraControl, .autoenablesDefaultLighting])
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(asset.name) 3D 预览")
                    .accessibilityIdentifier("AssetCrate.Model.Ready.\(asset.name)")
            } else if let error {
                ContentUnavailableView("无法预览模型", systemImage: "cube", description: Text(error))
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: url) {
            do {
                let mime = asset.mimeType
                let loaded = try await Task.detached(priority: .userInitiated) {
                    try AssetMedia.modelScene(url, mimeType: mime)
                }.value
                if !Task.isCancelled { scene = loaded }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
