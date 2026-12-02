import AppKit
import AssetCrateCore
import SwiftUI

struct VersionCompareRequest: Identifiable, Equatable {
    let leftVersion: Int
    let rightVersion: Int
    var id: String { "\(leftVersion)-\(rightVersion)" }
}

struct AssetVersionCompareSheet: View {
    let asset: LibraryAsset
    let snapshot: LibrarySnapshot
    let history: AssetVersionHistory
    let loader: ImageLoader
    let initial: VersionCompareRequest

    @Environment(\.dismiss) private var dismiss
    @State private var leftNumber: Int
    @State private var rightNumber: Int
    @State private var mode: CompareMode = .slider
    @State private var background: CanvasBackground = .auto
    @State private var fitToWindow = true
    @State private var zoomScale: CGFloat = 1.0
    @State private var panOffset: CGSize = .zero
    @State private var dragStartOffset: CGSize = .zero
    @State private var splitRatio: CGFloat = 0.5
    @State private var leftRendered: ImageLoader.RenderedImage?
    @State private var rightRendered: ImageLoader.RenderedImage?
    @State private var loading = false
    @State private var errorMessage: String?

    private enum CompareMode: String, CaseIterable, Identifiable {
        case slider, sideBySide
        var id: Self { self }
        var title: String {
            switch self {
            case .slider: "滑块对比"
            case .sideBySide: "并排对比"
            }
        }
    }

    private enum CanvasBackground: String, CaseIterable, Identifiable {
        case auto, checkerboard, light, dark
        var id: Self { self }
        var title: String {
            switch self {
            case .auto: "自动"
            case .checkerboard: "棋盘格"
            case .light: "浅色"
            case .dark: "深色"
            }
        }
    }

    init(asset: LibraryAsset, snapshot: LibrarySnapshot, history: AssetVersionHistory,
         loader: ImageLoader, initial: VersionCompareRequest) {
        self.asset = asset
        self.snapshot = snapshot
        self.history = history
        self.loader = loader
        self.initial = initial
        _leftNumber = State(initialValue: initial.leftVersion)
        _rightNumber = State(initialValue: initial.rightVersion)
    }

    private var versionsDescending: [AssetVersion] {
        history.versions.sorted { $0.number > $1.number }
    }

    private var leftVersion: AssetVersion? {
        history.versions.first { $0.number == leftNumber }
    }

    private var rightVersion: AssetVersion? {
        history.versions.first { $0.number == rightNumber }
    }

    private var effectiveCheckerboard: Bool {
        switch background {
        case .checkerboard: return true
        case .light, .dark: return false
        case .auto: return leftRendered?.hasTransparency == true || rightRendered?.hasTransparency == true
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerBar
            controlsBar
            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .textSelection(.enabled)
            }
            ZStack {
                canvasBackdrop
                if loading && (leftRendered == nil || rightRendered == nil) {
                    ProgressView("正在加载版本快照…")
                } else if let leftRendered, let rightRendered {
                    switch mode {
                    case .slider:
                        sliderCanvas(left: leftRendered.image, right: rightRendered.image)
                    case .sideBySide:
                        sideBySideCanvas(left: leftRendered.image, right: rightRendered.image)
                    }
                } else {
                    ContentUnavailableView("无法预览对比版本", systemImage: "photo")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.primary.opacity(0.12), lineWidth: 1))
            metadataBar
        }
        .padding(18)
        .frame(minWidth: 820, idealWidth: 920, minHeight: 600, idealHeight: 680)
        .task(id: "\(leftNumber)-\(rightNumber)") {
            await loadImages()
        }
        .onKeyPress(.leftArrow) {
            guard mode == .slider else { return .ignored }
            splitRatio = max(0, splitRatio - 0.02)
            return .handled
        }
        .onKeyPress(.rightArrow) {
            guard mode == .slider else { return .ignored }
            splitRatio = min(1, splitRatio + 0.02)
            return .handled
        }
    }

    private var headerBar: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("版本对比").font(.title3.weight(.semibold))
                Text(asset.name).font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Picker("对比模式", selection: $mode) {
                ForEach(CompareMode.allCases) { item in
                    Text(item.title).tag(item)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(width: 176)
            Button("完成") { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
    }

    private var controlsBar: some View {
        HStack(spacing: 10) {
            Picker("左侧", selection: $leftNumber) {
                ForEach(versionsDescending) { version in
                    Text(versionOptionTitle(version)).tag(version.number)
                }
            }
            .frame(maxWidth: 185)

            Button {
                let oldLeft = leftNumber
                leftNumber = rightNumber
                rightNumber = oldLeft
            } label: {
                Image(systemName: "arrow.left.arrow.right")
            }
            .help("交换左右版本")

            Picker("右侧", selection: $rightNumber) {
                ForEach(versionsDescending) { version in
                    Text(versionOptionTitle(version)).tag(version.number)
                }
            }
            .frame(maxWidth: 185)

            Spacer()

            Picker("背景", selection: $background) {
                ForEach(CanvasBackground.allCases) { choice in
                    Text(choice.title).tag(choice)
                }
            }
            .frame(maxWidth: 120)

            Button(fitToWindow ? "100%" : "适窗") {
                fitToWindow.toggle()
                zoomScale = 1.0
                panOffset = .zero
                dragStartOffset = .zero
            }
            .help(fitToWindow ? "切换到 100% 原尺寸" : "切换到适应窗口")

            if !fitToWindow {
                HStack(spacing: 4) {
                    Button { zoomScale = max(0.25, zoomScale - 0.25) } label: { Image(systemName: "minus.magnifyingglass") }
                    Text("\(Int((zoomScale * 100).rounded()))%")
                        .font(.caption.monospacedDigit())
                        .frame(width: 40)
                    Button { zoomScale = min(4.0, zoomScale + 0.25) } label: { Image(systemName: "plus.magnifyingglass") }
                }
                .buttonStyle(.borderless)
            }
        }
    }

    @ViewBuilder
    private var canvasBackdrop: some View {
        if effectiveCheckerboard {
            CompareCheckerboard()
        } else if background == .light {
            Color(white: 0.96)
        } else if background == .dark {
            Color(white: 0.12)
        } else {
            Color(nsColor: .controlBackgroundColor)
        }
    }

    private func sliderCanvas(left: CGImage, right: CGImage) -> some View {
        GeometryReader { proxy in
            let size = proxy.size
            let dividerX = size.width * splitRatio
            ZStack {
                renderedLayer(right, in: size)
                    .mask(alignment: .trailing) {
                        Rectangle().frame(width: max(0, size.width - dividerX), height: size.height)
                    }
                renderedLayer(left, in: size)
                    .mask(alignment: .leading) {
                        Rectangle().frame(width: max(0, dividerX), height: size.height)
                    }

                // Vertical divider & handle
                Rectangle()
                    .fill(Color.white.opacity(0.92))
                    .frame(width: 2, height: size.height)
                    .shadow(color: .black.opacity(0.45), radius: 2)
                    .position(x: dividerX, y: size.height / 2)

                Circle()
                    .fill(Color(nsColor: .windowBackgroundColor))
                    .frame(width: 30, height: 30)
                    .overlay(Circle().strokeBorder(Color.accentColor, lineWidth: 1.5))
                    .overlay(
                        Image(systemName: "chevron.left.chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.primary)
                    )
                    .shadow(color: .black.opacity(0.25), radius: 4, y: 1)
                    .position(x: dividerX, y: size.height / 2)

                HStack {
                    versionBadge(leftVersion, prefix: "左")
                    Spacer()
                    versionBadge(rightVersion, prefix: "右")
                }
                .padding(12)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard size.width > 1 else { return }
                        splitRatio = min(1, max(0, value.location.x / size.width))
                    }
            )
        }
    }

    private func sideBySideCanvas(left: CGImage, right: CGImage) -> some View {
        HStack(spacing: 1) {
            sidePane(image: left, version: leftVersion, prefix: "左")
            Rectangle()
                .fill(Color.primary.opacity(0.14))
                .frame(width: 1)
            sidePane(image: right, version: rightVersion, prefix: "右")
        }
    }

    private func sidePane(image: CGImage, version: AssetVersion?, prefix: String) -> some View {
        GeometryReader { proxy in
            ZStack(alignment: .topLeading) {
                renderedLayer(image, in: proxy.size)
                    .clipped()
                versionBadge(version, prefix: prefix)
                    .padding(10)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture()
                    .onChanged { value in
                        guard !fitToWindow else { return }
                        panOffset = CGSize(width: dragStartOffset.width + value.translation.width,
                                           height: dragStartOffset.height + value.translation.height)
                    }
                    .onEnded { _ in
                        dragStartOffset = panOffset
                    }
            )
        }
    }

    @ViewBuilder
    private func renderedLayer(_ image: CGImage, in size: CGSize) -> some View {
        if fitToWindow {
            Image(decorative: image, scale: 1)
                .resizable()
                .scaledToFit()
                .frame(width: size.width, height: size.height)
        } else {
            Image(decorative: image, scale: 1)
                .resizable()
                .frame(width: CGFloat(image.width) * zoomScale, height: CGFloat(image.height) * zoomScale)
                .offset(panOffset)
                .frame(width: size.width, height: size.height)
        }
    }

    private func versionBadge(_ version: AssetVersion?, prefix: String) -> some View {
        let label = version.map {
            let currentMark = $0.number == history.current ? "（当前）" : ""
            return "\(prefix) · v\($0.number)\(currentMark)"
        } ?? prefix
        return Text(label)
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
    }

    private var metadataBar: some View {
        HStack(spacing: 16) {
            if let leftVersion {
                versionMetaText("左侧", leftVersion)
            }
            Spacer()
            if let leftVersion, let rightVersion {
                deltaSummary(left: leftVersion, right: rightVersion)
            }
            Spacer()
            if let rightVersion {
                versionMetaText("右侧", rightVersion)
            }
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(.secondary)
    }

    private func versionMetaText(_ title: String, _ version: AssetVersion) -> some View {
        let size = ByteCountFormatter.string(fromByteCount: version.size, countStyle: .file)
        let dims = version.width > 0 && version.height > 0 ? "\(version.width)×\(version.height) · " : ""
        return Text("\(title) v\(version.number)：\(dims)\(size)")
    }

    private func deltaSummary(left: AssetVersion, right: AssetVersion) -> some View {
        var parts: [String] = []
        if left.sha256 == right.sha256 {
            parts.append("内容字节完全一致")
        } else {
            if left.width != right.width || left.height != right.height {
                parts.append("尺寸变更")
            }
            let diff = right.size - left.size
            if diff != 0 {
                let sign = diff > 0 ? "+" : "-"
                parts.append("体积 \(sign)\(ByteCountFormatter.string(fromByteCount: abs(diff), countStyle: .file))")
            }
        }
        return Text(parts.joined(separator: " · "))
            .foregroundStyle(left.sha256 == right.sha256 ? Color.secondary : Color.accentColor)
    }

    private func versionOptionTitle(_ version: AssetVersion) -> String {
        version.number == history.current ? "v\(version.number)（当前）" : "v\(version.number)"
    }

    private func loadImages() async {
        loading = true
        errorMessage = nil
        let id = asset.id
        let index = snapshot.indexURL
        let mime = asset.mimeType
        let left = leftNumber
        let right = rightNumber
        let urls = await Task.detached(priority: .userInitiated) {
            Result {
                (try LibraryStore.versionPreviewURL(for: id, version: left, in: index),
                 try LibraryStore.versionPreviewURL(for: id, version: right, in: index))
            }
        }.value
        guard !Task.isCancelled else { return }
        switch urls {
        case .failure(let error):
            loading = false
            errorMessage = error.localizedDescription
        case .success(let (leftURL, rightURL)):
            async let leftImg = loader.preview(leftURL, mime: mime, maxPixels: 2400)
            async let rightImg = loader.preview(rightURL, mime: mime, maxPixels: 2400)
            let (l, r) = await (leftImg, rightImg)
            guard !Task.isCancelled else { return }
            leftRendered = l
            rightRendered = r
            loading = false
            if l == nil || r == nil {
                errorMessage = "当前系统无法渲染该图片的本地对比视图。"
            }
        }
    }
}

struct VersionCleanupSheet: View {
    let index: URL
    let assetID: String?
    let title: String
    let onCompleted: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var enableKeepLatest = true
    @State private var keepLatest = 5
    @State private var enableOlderThanDays = false
    @State private var olderThanDays = 30
    @State private var preview: VersionCleanupPreview?
    @State private var result: VersionCleanupResult?
    @State private var busy = false
    @State private var errorMessage: String?
    @State private var confirmCleanup = false

    private var policy: VersionCleanupPolicy {
        VersionCleanupPolicy(
            keepLatest: enableKeepLatest ? keepLatest : nil,
            olderThanDays: enableOlderThanDays ? olderThanDays : nil
        ).normalized()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("清理历史版本").font(.title3.weight(.semibold))
                Text(title).font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
            Divider()

            GroupBox("清理策略") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Toggle("每个素材最多保留最近", isOn: $enableKeepLatest)
                            .toggleStyle(.checkbox)
                        Stepper(value: $keepLatest, in: 1...50) {
                            Text("\(keepLatest) 个版本").monospacedDigit()
                        }
                        .disabled(!enableKeepLatest)
                        Spacer()
                    }
                    HStack {
                        Toggle("移除早于", isOn: $enableOlderThanDays)
                            .toggleStyle(.checkbox)
                        Picker("保留天数", selection: $olderThanDays) {
                            ForEach([7, 14, 30, 90, 180, 365], id: \.self) { days in
                                Text("\(days) 天").tag(days)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 96)
                        .disabled(!enableOlderThanDays)
                        Text("的历史记录")
                        Spacer()
                    }
                }
                .padding(8)
            }
            .disabled(busy || result != nil)

            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .textSelection(.enabled)
            }

            if let result {
                GroupBox("清理完成") {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("已移除 \(result.removedVersions) 条历史记录（涉及 \(result.affectedAssets) 项素材），删除 \(result.reclaimedObjects) 个未引用快照，释放 \(ByteCountFormatter.string(fromByteCount: result.reclaimedBytes, countStyle: .file))。")
                            .font(.callout)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                }
            } else if let preview {
                GroupBox("清理预览") {
                    VStack(alignment: .leading, spacing: 6) {
                        if preview.removedVersions == 0 {
                            Text("当前策略下没有可清理的历史记录。")
                                .foregroundStyle(.secondary)
                        } else {
                            if assetID == nil {
                                LabeledContent("受影响素材", value: "\(preview.affectedAssets) 项")
                            }
                            LabeledContent("将移除历史记录", value: "\(preview.removedVersions) 条")
                            LabeledContent("将删除未引用快照", value: "\(preview.reclaimedObjects) 个")
                            LabeledContent("预计释放空间",
                                           value: ByteCountFormatter.string(fromByteCount: preview.reclaimedBytes, countStyle: .file))
                        }
                    }
                    .font(.callout.monospacedDigit())
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                }
            } else if busy {
                ProgressView("正在计算可清理的历史版本…")
                    .frame(maxWidth: .infinity)
            }

            Text("当前版本以及仍被其他保留版本引用的快照对象始终受到保护，不会改动工作原件。")
                .font(.caption)
                .foregroundStyle(.secondary)

            Spacer(minLength: 0)
            Divider()
            HStack {
                Spacer()
                Button(result == nil ? "取消" : "完成") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(busy)
                if result == nil {
                    Button("清理历史版本…", role: .destructive) { confirmCleanup = true }
                        .disabled(busy || policy.isEmpty || (preview?.removedVersions ?? 0) == 0)
                }
            }
        }
        .padding(20)
        .frame(width: 470, height: 390)
        .interactiveDismissDisabled(busy)
        .task(id: policy) {
            await refreshPreview()
        }
        .alert("确认清理历史版本？", isPresented: $confirmCleanup) {
            Button("取消", role: .cancel) {}
            Button("确认清理", role: .destructive) { executeCleanup() }
        } message: {
            if let preview {
                Text("将永久移除 \(preview.removedVersions) 条历史记录并删除 \(preview.reclaimedObjects) 个未引用快照，预计释放 \(ByteCountFormatter.string(fromByteCount: preview.reclaimedBytes, countStyle: .file))。")
            }
        }
    }

    private func refreshPreview() async {
        guard result == nil else { return }
        let currentPolicy = policy
        guard !currentPolicy.isEmpty else {
            preview = VersionCleanupPreview(policy: currentPolicy, assetID: assetID,
                                            affectedAssets: 0, removedVersions: 0, reclaimedObjects: 0, reclaimedBytes: 0)
            return
        }
        busy = true
        errorMessage = nil
        let targetIndex = index
        let targetAsset = assetID
        let outcome = await Task.detached(priority: .userInitiated) {
            Result { try LibraryStore.previewVersionCleanup(currentPolicy, for: targetAsset, in: targetIndex) }
        }.value
        guard !Task.isCancelled else { return }
        busy = false
        switch outcome {
        case .success(let value): preview = value
        case .failure(let error): errorMessage = error.localizedDescription
        }
    }

    private func executeCleanup() {
        let currentPolicy = policy
        guard !busy, !currentPolicy.isEmpty else { return }
        busy = true
        errorMessage = nil
        let targetIndex = index
        let targetAsset = assetID
        Task {
            let outcome = await Task.detached(priority: .userInitiated) {
                Result { try LibraryStore.cleanupVersions(currentPolicy, for: targetAsset, in: targetIndex) }
            }.value
            busy = false
            switch outcome {
            case .success(let cleaned):
                result = cleaned
                onCompleted()
            case .failure(let error):
                errorMessage = error.localizedDescription
            }
        }
    }
}

private struct CompareCheckerboard: View {
    var body: some View {
        Canvas { context, size in
            let unit = 10.0
            let rows = Int(ceil(size.height / unit))
            let columns = Int(ceil(size.width / unit))
            var tiles = Path()
            for row in 0..<rows {
                for column in stride(from: row % 2, to: columns, by: 2) {
                    tiles.addRect(CGRect(x: Double(column) * unit, y: Double(row) * unit, width: unit, height: unit))
                }
            }
            context.fill(tiles, with: .color(.gray.opacity(0.22)))
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }
}
