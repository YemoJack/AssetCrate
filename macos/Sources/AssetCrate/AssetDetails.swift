import AppKit
import AssetCrateCore
import SwiftUI

struct AssetInspector: View {
    let snapshot: LibrarySnapshot
    let asset: LibraryAsset
    let loader: ImageLoader
    @ObservedObject var workspace: Workspace
    let onPreview: () -> Void
    let onAssign: () -> Void
    @State private var image: CGImage?
    @State private var original: URL?
    @State private var tags = ""
    @State private var notes = ""
    @State private var copying = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 15) {
                Button(action: onPreview) {
                    Group {
                        if let image {
                            Image(decorative: image, scale: 1).resizable().scaledToFit()
                        } else {
                            Image(systemName: asset.mediaKind.symbol).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 170)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("预览 \(asset.name)")
                .disabled(original == nil)
                Text(asset.name).font(.headline).textSelection(.enabled)
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                    if asset.mediaKind == .image { field("尺寸", "\(asset.width) × \(asset.height)") }
                    if let duration = asset.durationMS { field("时长", playbackTime(Double(duration) / 1000)) }
                    field("大小", ByteCountFormatter.string(fromByteCount: asset.size, countStyle: .file))
                    field("格式", asset.mimeType)
                }
                .font(.callout)
                if let generation = asset.generation {
                    DisclosureGroup("AI 生图参数") {
                        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                            if let model = generation.model { field("Model", model) }
                            if let seed = generation.seed { field("Seed", seed) }
                            if let sampler = generation.sampler { field("Sampler", sampler) }
                            if let steps = generation.steps { field("Steps", steps) }
                            if let prompt = generation.prompt { field("Prompt", prompt) }
                            if let negative = generation.negativePrompt { field("Negative", negative) }
                        }
                        .font(.callout)
                        .padding(.vertical, 6)
                    }
                }
                metadata
                memberships
                if let original {
                    Menu("文件操作") {
                        if asset.mediaKind == .image {
                            Button("复制透明 PNG") { copyPNG(original) }.disabled(copying)
                        }
                        Button("复制绝对路径") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(original.path, forType: .string)
                        }
                        Button("在 Finder 中显示") { NSWorkspace.shared.activateFileViewerSelecting([original]) }
                        Button("导出…") { workspace.export([asset.id], scope: .all) }
                        Button("移到废纸篓…", role: .destructive) { workspace.delete([asset.id]) }
                    }
                } else {
                    Text("原图不可用").font(.callout).foregroundStyle(.secondary)
                }
                if asset.storageMode == "legacy_external" {
                    HStack {
                        if original == nil { Button("定位旧原图") { workspace.locateLegacyOriginal(asset) } }
                        Button("重新关联…") { workspace.relinkLegacyOriginal(asset) }
                    }
                    .disabled(workspace.loading)
                }
            }
            .padding(16)
        }
        .task(id: SourceKey(path: asset.path, loader: ObjectIdentifier(loader))) {
            let url = await Task.detached { snapshot.originalURL(for: asset) }.value
            let thumbnail = await loader.thumbnail(for: asset, in: snapshot)
            if !Task.isCancelled {
                original = url
                image = thumbnail
            }
        }
        .onAppear { resetText() }
        .onChange(of: asset.tags) { resetText() }
        .onChange(of: asset.notes) { resetText() }
    }

    private struct SourceKey: Hashable {
        let path: String
        let loader: ObjectIdentifier
    }

    private var metadata: some View {
        VStack(alignment: .leading, spacing: 9) {
            Toggle("收藏", isOn: Binding(get: { asset.favorite }, set: { edit(.favorite($0)) }))
            Toggle("共享素材", isOn: Binding(get: { asset.shared }, set: { edit(.shared($0)) }))
            Picker("审核", selection: Binding(get: { AssetReview(rawValue: asset.reviewStatus) ?? .inbox },
                                              set: { edit(.review($0)) })) {
                ForEach(AssetReview.allCases) { Text($0.label).tag($0) }
            }
            HStack {
                Text("评分")
                ForEach(1...5, id: \.self) { score in
                    Button {
                        edit(.rating(asset.rating == score ? 0 : score))
                    } label: {
                        Image(systemName: score <= asset.rating ? "star.fill" : "star")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("\(score) 星")
                }
            }
            TextField("标签，使用逗号分隔", text: $tags)
            TextField("备注", text: $notes, axis: .vertical).lineLimit(2...5)
            Button("保存标签和备注") {
                let values = tags.components(separatedBy: CharacterSet(charactersIn: ",，、"))
                workspace.edit([.tags(values), .notes(notes)], ids: [asset.id])
            }
            .disabled(tags == asset.tags.joined(separator: "，") && notes == asset.notes)
        }
        .disabled(workspace.loading)
    }

    private var memberships: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("项目归属").font(.headline)
                Spacer()
                Button(action: onAssign) { Image(systemName: "plus") }
                    .accessibilityLabel("编辑项目归属")
                    .disabled(workspace.loading)
            }
            ForEach(snapshot.memberships.filter { $0.assetID == asset.id }, id: \.projectID) { membership in
                if let project = snapshot.projects.first(where: { $0.id == membership.projectID }) {
                    let category = snapshot.categories.first { $0.id == membership.categoryID && $0.projectID == project.id }
                    let path = category.map(snapshot.categoryPath) ?? "未分类"
                    HStack(spacing: 8) {
                        Button("\(project.name) / \(path)") {
                            workspace.scope = membership.categoryID.map { .category(project.id, $0) }
                                ?? .uncategorized(project.id)
                        }
                        .lineLimit(1)
                        Button {
                            workspace.change(.unassign(assets: [asset.id], project: project.id))
                        } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("从 \(project.name) 移除")
                        .disabled(workspace.loading || project.archived)
                    }
                    .buttonStyle(.borderless)
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .background(.quaternary, in: Capsule())
                }
            }
        }
    }

    private func edit(_ change: AssetChange) { workspace.edit([change], ids: [asset.id]) }

    private func resetText() {
        tags = asset.tags.joined(separator: "，")
        notes = asset.notes
    }

    private func copyPNG(_ original: URL) {
        copying = true
        Task {
            let png = await Task.detached(priority: .userInitiated) { AssetImageIO.pngData(original) }.value
            copying = false
            if let png {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setData(png, forType: .png)
            } else {
                workspace.feedback = .init(title: "无法复制图片", message: "无法将原图解码为 PNG。")
            }
        }
    }

    private func field(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value).textSelection(.enabled)
        }
    }
}

struct AssetPreview: View {
    let snapshot: LibrarySnapshot
    let assets: [LibraryAsset]
    let loader: ImageLoader
    @State private var current: LibraryAsset
    @State private var decoded: CGImage?
    @State private var decodedAssetID: String?
    @State private var unavailable = false
    @State private var background = PreviewBackground.checkerboard
    @State private var magnification = 1.0
    @State private var actualSize = false
    @Environment(\.displayScale) private var scale
    @Environment(\.dismiss) private var dismiss

    init(snapshot: LibrarySnapshot, placeholder: LibraryAsset, assets: [LibraryAsset], loader: ImageLoader) {
        self.snapshot = snapshot
        self.assets = assets
        self.loader = loader
        _current = State(initialValue: placeholder)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(current.name).font(.headline).lineLimit(1)
                    .accessibilityIdentifier(decoded != nil && decodedAssetID == current.id
                                             ? "AssetCrate.Preview.\(current.name)" : "AssetCrate.Preview.Loading")
                Spacer()
                Picker("背景", selection: $background) {
                    ForEach(PreviewBackground.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .fixedSize()
                Button("适应窗口") {
                    actualSize = false
                    magnification = 1
                }
                Button("100%") { actualSize = true }.help("按原图像素显示")
                Slider(value: Binding(get: { magnification }, set: {
                    actualSize = false
                    magnification = $0
                }), in: 1...4)
                .frame(width: 64)
                .accessibilityLabel("预览缩放")
                .help("滚轮缩放，按住 Shift 滚动可平移")
                Button { step(-1) } label: { Image(systemName: "chevron.left") }
                    .accessibilityLabel("上一张").keyboardShortcut(.leftArrow, modifiers: [])
                    .disabled(assets.count < 2)
                Button { step(1) } label: { Image(systemName: "chevron.right") }
                    .accessibilityLabel("下一张").keyboardShortcut(.rightArrow, modifiers: [])
                    .disabled(assets.count < 2)
                Button("关闭", action: { dismiss() }).keyboardShortcut(.cancelAction)
            }
            .padding(12)
            GeometryReader { geometry in
                let size = displaySize(in: geometry.size)
                let pixels = targetSize(for: size)
                ZStack {
                    background.surface
                    if let decoded, decodedAssetID == current.id {
                        if size.width + 24 > geometry.size.width || size.height + 24 > geometry.size.height {
                            ScrollView([.horizontal, .vertical]) {
                                picture(decoded, size: size).padding(12)
                            }
                            .defaultScrollAnchor(.center)
                        } else {
                            picture(decoded, size: size)
                        }
                    } else if unavailable {
                        ContentUnavailableView("原图不可用", systemImage: "photo")
                    } else {
                        ProgressView()
                    }
                }
                .overlay {
                    PreviewWheel { delta in
                        actualSize = false
                        magnification = max(1, min(4, magnification * exp(delta * 0.017)))
                    }
                    .allowsHitTesting(false)
                }
                .task(id: Request(assetID: current.id, pixels: pixels)) {
                    let asset = current
                    if decodedAssetID != asset.id { decoded = nil }
                    unavailable = false
                    try? await Task.sleep(for: .milliseconds(65))
                    guard !Task.isCancelled else { return }
                    let url = await Task.detached { snapshot.originalURL(for: asset) }.value
                    let image: CGImage?
                    if let url { image = await loader.preview(url, maxPixels: pixels) }
                    else { image = nil }
                    guard !Task.isCancelled else { return }
                    decoded = image
                    decodedAssetID = asset.id
                    unavailable = image == nil
                }
            }
        }
        .frame(minWidth: 760, minHeight: 520)
    }

    private struct Request: Hashable {
        let assetID: String
        let pixels: Int
    }

    private func picture(_ image: CGImage, size: CGSize) -> some View {
        Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fit)
            .frame(width: size.width, height: size.height)
            .accessibilityLabel("原图 \(current.name)")
    }

    private func displaySize(in size: CGSize) -> CGSize {
        let width = CGFloat(max(1, current.width))
        let height = CGFloat(max(1, current.height))
        if actualSize { return CGSize(width: width / scale, height: height / scale) }
        let fit = min(max(1, size.width - 24) / width, max(1, size.height - 24) / height)
        return CGSize(width: width * fit * magnification, height: height * fit * magnification)
    }

    private func targetSize(for size: CGSize) -> Int {
        let longestEdge = max(current.width, current.height)
        if actualSize { return max(1, longestEdge) }
        let resolution = ceil(max(size.width, size.height) * scale / 128) * 128
        return max(1, min(max(1, longestEdge), 4096, Int(resolution)))
    }

    private func step(_ direction: Int) {
        guard !assets.isEmpty, let index = assets.firstIndex(where: { $0.id == current.id }) else { return }
        actualSize = false
        magnification = 1
        current = assets[(index + direction + assets.count) % assets.count]
    }
}

private struct PreviewWheel: NSViewRepresentable {
    let scroll: (CGFloat) -> Void

    func makeNSView(context: Context) -> MonitorView { MonitorView() }
    func updateNSView(_ view: MonitorView, context: Context) { view.scroll = scroll }

    final class MonitorView: NSView {
        var scroll: ((CGFloat) -> Void)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self, event.window == self.window,
                      self.bounds.contains(self.convert(event.locationInWindow, from: nil)),
                      !event.modifierFlags.contains(.shift),
                      event.momentumPhase.isEmpty, event.scrollingDeltaY != 0 else { return event }
                self.scroll?(event.scrollingDeltaY)
                return nil
            }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }
    }
}

private enum PreviewBackground: String, CaseIterable {
    case checkerboard = "棋盘格"
    case black = "黑色"
    case white = "白色"

    @ViewBuilder var surface: some View {
        switch self {
        case .black: Color.black
        case .white: Color.white
        case .checkerboard:
            Canvas { context, size in
                let unit = 12.0
                let rows = Int(ceil(size.height / unit))
                let columns = Int(ceil(size.width / unit))
                var tiles = Path()
                for row in 0..<rows {
                    for column in stride(from: row % 2, to: columns, by: 2) {
                        tiles.addRect(CGRect(x: Double(column) * unit, y: Double(row) * unit,
                                             width: unit, height: unit))
                    }
                }
                context.fill(tiles, with: .color(.gray.opacity(0.24)))
            }
            .background(Color(nsColor: .windowBackgroundColor))
        }
    }
}
