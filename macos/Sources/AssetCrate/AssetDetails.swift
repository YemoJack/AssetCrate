import AppKit
import CoreGraphics
import AssetCrateCore
import SwiftUI

struct AssetInspector: View {
    let snapshot: LibrarySnapshot
    let asset: LibraryAsset
    let loader: ImageLoader
    @ObservedObject var workspace: Workspace
    let onPreview: () -> Void
    let onAssign: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @State private var image: ImageLoader.RenderedImage?
    @State private var original: URL?
    @State private var tagDraft = ""
    @State private var addingTags = false
    @FocusState private var tagEntryFocused: Bool
    @State private var notes = ""
    @State private var copying = false
    @State private var mediaDetail: String?
    @State private var originalModified = false
    @State private var activation = 0

    private var fieldSurface: Color {
        colorScheme == .dark ? Color.white.opacity(0.06) : Color.white
    }

    private var borderStroke: Color {
        Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.08)
    }

    private var previewSurface: Color {
        colorScheme == .dark ? Color.white.opacity(0.05) : Color.black.opacity(0.035)
    }

    private var specLine: String {
        var parts: [String] = []
        parts.append(AssetMedia.formatLabels[asset.mimeType] ?? asset.mimeType.uppercased())
        if [.image, .video].contains(asset.mediaKind), asset.width > 0, asset.height > 0 {
            parts.append("\(asset.width) × \(asset.height)")
        }
        if let mediaDetail { parts.append(mediaDetail) }
        if let duration = asset.durationMS {
            parts.append(assetDuration(duration))
        }
        parts.append(ByteCountFormatter.string(fromByteCount: asset.size, countStyle: .file))
        return parts.joined(separator: " · ")
    }

    private var tagsToAdd: [String] {
        var existing = Set(asset.tags)
        return tagDraft.components(separatedBy: CharacterSet(charactersIn: ",，、").union(.newlines))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && existing.insert($0).inserted }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                previewCard
                headerSummary
                actionRow
                if originalModified { originalChangedNotice }
                ForEach(snapshot.originalBackups.filter { $0.assetID == asset.id }) { backup in
                    originalBackupNotice(backup)
                }
                tagsSection
                membershipsSection
                notesSection
                if let generation = asset.generation {
                    generationSection(generation)
                }
                if original == nil || asset.storageMode == "legacy_external" {
                    legacyStatusSection
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 20)
        }
        .task(id: SourceKey(path: asset.path, thumbnailPath: asset.thumbnailPath, loader: ObjectIdentifier(loader))) {
            let url = await Task.detached { snapshot.originalURL(for: asset) }.value
            let thumbnail = await loader.thumbnail(for: asset, in: snapshot)
            let kind = asset.mediaKind
            let detail = await Task.detached { () -> String? in
                guard let url else { return nil }
                if kind == .document, let pdf = CGPDFDocument(url as CFURL) {
                    return pdf.isEncrypted && !pdf.isUnlocked ? "密码保护" : "\(pdf.numberOfPages) 页"
                }
                if kind == .font, let face = AssetMedia.fontFace(url) {
                    return [face.family, face.style].filter { !$0.isEmpty }.joined(separator: " ")
                }
                return nil
            }.value
            if !Task.isCancelled {
                mediaDetail = detail
                original = url
                image = thumbnail
            }
        }
        .task(id: OriginalCheck(index: snapshot.indexURL, asset: asset, activation: activation, loading: workspace.loading)) {
            guard asset.storageMode == "managed", !workspace.loading else { return }
            let changed = await Task.detached { (try? LibraryStore.originalWasModified(asset, in: snapshot)) == true }.value
            if !Task.isCancelled { originalModified = changed }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            activation += 1
        }
        .onAppear { notes = asset.notes }
        .onChange(of: asset.notes) { notes = asset.notes }
    }

    private struct SourceKey: Hashable {
        let path: String
        let thumbnailPath: String
        let loader: ObjectIdentifier
    }

    private struct OriginalCheck: Equatable {
        let index: URL
        let asset: LibraryAsset
        let activation: Int
        let loading: Bool
    }

    private var originalChangedNotice: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("原件可能已被外部修改", systemImage: "exclamationmark.triangle")
            Button("重新读取原件") { workspace.rereadOriginal(asset) }
                .controlSize(.small)
                .disabled(workspace.loading)
        }
        .font(.system(size: 12))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(fieldSurface, in: RoundedRectangle(cornerRadius: 8))
    }

    private func originalBackupNotice(_ backup: OriginalBackup) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("旧原件待移入废纸篓", systemImage: "exclamationmark.triangle")
            Text(backup.url.path)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            Button("在 Finder 中显示") { NSWorkspace.shared.activateFileViewerSelecting([backup.url]) }
            Button("重试移入废纸篓") { workspace.retryTrashing(backup) }
                .disabled(workspace.loading)
        }
        .controlSize(.small)
        .font(.system(size: 12))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(fieldSurface, in: RoundedRectangle(cornerRadius: 8))
    }

    private var previewCard: some View {
        Button(action: onPreview) {
            ZStack {
                if image?.hasTransparency == true {
                    PreviewBackground.checkerboard.surface()
                } else {
                    previewSurface
                }
                if let image {
                    Image(decorative: image.image, scale: 1)
                        .resizable()
                        .scaledToFit()
                        .padding(6)
                } else {
                    Image(systemName: asset.mediaKind.symbol)
                        .font(.system(size: 28))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 196)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(borderStroke, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(asset.mediaKind == .document ? "打开 \(asset.name)" : "预览 \(asset.name)")
        .help("按设置中的打开方式查看素材")
        .disabled(original == nil)
    }

    private var headerSummary: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text((asset.name as NSString).deletingPathExtension)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .textSelection(.enabled)
                Spacer(minLength: 0)
                Button {
                    workspace.performFileAction(.rename, for: asset)
                } label: {
                    Image(systemName: "pencil")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("重命名素材")
                .help("重命名素材")
                .disabled(workspace.loading)
            }
            Text(specLine)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .textSelection(.enabled)
        }
    }

    private var actionRow: some View {
        HStack(spacing: 4) {
            HStack(spacing: 3) {
                ForEach(1...5, id: \.self) { score in
                    Button {
                        edit(.rating(asset.rating == score ? 0 : score))
                    } label: {
                        Image(systemName: score <= asset.rating ? "star.fill" : "star")
                            .font(.system(size: 13))
                            .foregroundStyle(score <= asset.rating ? Color.accentColor : Color.secondary.opacity(0.55))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(score) 星")
                }
            }
            .disabled(workspace.loading)

            Spacer()

            HStack(spacing: 6) {
                Button {
                    edit(.favorite(!asset.favorite))
                } label: {
                    Image(systemName: asset.favorite ? "heart.fill" : "heart")
                        .font(.system(size: 13))
                        .foregroundStyle(asset.favorite ? Color.pink : Color.secondary)
                        .frame(width: 26, height: 26)
                        .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .help(asset.favorite ? "取消收藏" : "加入收藏")
                .accessibilityLabel(asset.favorite ? "取消收藏" : "收藏")
                .disabled(workspace.loading)

                if let original {
                    inspectorFileButton(.copyFile, icon: "doc.on.doc")
                    inspectorFileButton(.reveal, icon: "folder")

                    Menu {
                        if asset.storageMode == "managed" {
                            Menu(AssetFileAction.updateTitle) {
                                ForEach(AssetFileAction.updateSources, id: \.rawValue) { action in
                                    Button(action.title) { workspace.performFileAction(action, for: asset) }
                                }
                            }
                            .disabled(workspace.loading)
                            Button(AssetFileAction.rereadOriginal.title) {
                                workspace.performFileAction(.rereadOriginal, for: asset)
                            }
                            .disabled(workspace.loading)
                            Divider()
                        }

                        Button(AssetFileAction.openDefault.title) { workspace.performFileAction(.openDefault, for: asset) }
                        Button(AssetFileAction.copyPath.title) { workspace.performFileAction(.copyPath, for: asset) }
                        if AssetMedia.canCopyPNG(mimeType: asset.mimeType) {
                            Button("复制透明 PNG") { copyPNG(original) }.disabled(copying)
                        }
                        Divider()
                        Button(AssetFileAction.export.title) { workspace.performFileAction(.export, for: asset) }
                        Divider()
                        Button(AssetFileAction.delete.title, role: .destructive) {
                            workspace.performFileAction(.delete, for: asset)
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                            .frame(width: 26, height: 26)
                            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("更多文件操作")
                    .accessibilityLabel("更多文件操作")
                }
            }
        }
    }

    private func inspectorFileButton(_ action: AssetFileAction, icon: String) -> some View {
        Button {
            workspace.performFileAction(action, for: asset)
        } label: {
            Image(systemName: icon)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .frame(width: 26, height: 26)
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(action.title)
        .accessibilityLabel(action.title)
    }

    private var tagsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                sectionTitle("标签")
                Spacer()
                Button {
                    tagDraft = ""
                    addingTags = true
                } label: {
                    Label("添加标签", systemImage: "plus").labelStyle(.iconOnly)
                        .font(.system(size: 12, weight: .medium))
                        .frame(width: 22, height: 20)
                }
                .buttonStyle(.plain)
                .help("添加标签")
                .accessibilityLabel("添加标签")
                .disabled(workspace.loading)
                .popover(isPresented: $addingTags, arrowEdge: .trailing) { tagEntry }
            }
            if !asset.tags.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(asset.tags, id: \.self) { tag in
                            HStack(spacing: 4) {
                                Text(tag)
                                    .font(.system(size: 11.5))
                                    .lineLimit(1)
                                Button {
                                    edit(.removeTag(tag))
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 8.5, weight: .bold))
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("移除标签 \(tag)")
                                .disabled(workspace.loading)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.primary.opacity(colorScheme == .dark ? 0.1 : 0.06),
                                        in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                    }
                }
            }
        }
    }

    private var tagEntry: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("标签名，多个用逗号分隔", text: $tagDraft)
                .textFieldStyle(.roundedBorder)
                .focused($tagEntryFocused)
                .onSubmit(addTags)
                .disabled(workspace.loading)
            HStack {
                Spacer()
                Button("取消") { addingTags = false }
                    .keyboardShortcut(.cancelAction)
                Button("添加", action: addTags)
                    .keyboardShortcut(.defaultAction)
                    .disabled(tagsToAdd.isEmpty || workspace.loading)
            }
        }
        .padding(12)
        .frame(width: 242)
        .defaultFocus($tagEntryFocused, true)
    }

    private var membershipsSection: some View {
        let items = snapshot.memberships.filter { $0.assetID == asset.id }
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                sectionTitle("项目归属")
                Spacer()
                Button(action: onAssign) {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("编辑项目归属")
                .accessibilityLabel("编辑项目归属")
                .disabled(workspace.loading)
            }
            if items.isEmpty {
                Button(action: onAssign) {
                    HStack(spacing: 6) {
                        Image(systemName: "folder.badge.plus")
                            .font(.system(size: 12))
                        Text("归属到项目或分类…")
                            .font(.system(size: 12))
                    }
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(fieldSurface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(borderStroke, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .disabled(workspace.loading)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(items, id: \.projectID) { membership in
                        if let project = snapshot.projects.first(where: { $0.id == membership.projectID }) {
                            let category = snapshot.categories.first { $0.id == membership.categoryID && $0.projectID == project.id }
                            let path = category.map(snapshot.categoryPath) ?? "未分类"
                            HStack(spacing: 6) {
                                Button {
                                    workspace.scope = membership.categoryID.map { .category(project.id, $0) }
                                        ?? .uncategorized(project.id)
                                } label: {
                                    HStack(spacing: 5) {
                                        Image(systemName: "folder")
                                            .font(.system(size: 11))
                                            .foregroundStyle(.secondary)
                                        Text("\(project.name) / \(path)")
                                            .font(.system(size: 12))
                                            .lineLimit(1)
                                    }
                                }
                                .buttonStyle(.plain)
                                Spacer(minLength: 4)
                                Button {
                                    workspace.change(.unassign(assets: [asset.id], project: project.id))
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 9, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("从 \(project.name) 移除")
                                .disabled(workspace.loading || project.archived)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(fieldSurface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(borderStroke, lineWidth: 1)
                            )
                        }
                    }
                }
            }
        }
    }

    private var notesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                sectionTitle("备注")
                Spacer()
                if notes != asset.notes {
                    Button("保存备注") { edit(.notes(notes)) }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                        .disabled(workspace.loading)
                }
            }
            TextField("添加备注…", text: $notes, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .lineLimit(3...6)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(fieldSurface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(borderStroke, lineWidth: 1)
                )
                .disabled(workspace.loading)
        }
    }

    private func generationSection(_ generation: ImageGenerationMetadata) -> some View {
        DisclosureGroup {
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 6) {
                if let model = generation.model { field("Model", model) }
                if let seed = generation.seed { field("Seed", seed) }
                if let sampler = generation.sampler { field("Sampler", sampler) }
                if let steps = generation.steps { field("Steps", steps) }
                if let prompt = generation.prompt { field("Prompt", prompt) }
                if let negative = generation.negativePrompt { field("Negative", negative) }
            }
            .font(.system(size: 12))
            .padding(.top, 8)
        } label: {
            Text("AI 生图参数")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(fieldSurface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(borderStroke, lineWidth: 1)
        )
    }

    private var legacyStatusSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            if original == nil {
                Label("原图不可用", systemImage: "exclamationmark.triangle")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            if asset.storageMode == "legacy_external" {
                HStack(spacing: 8) {
                    if original == nil {
                        Button("定位旧原图") { workspace.locateLegacyOriginal(asset) }
                    }
                    Button("重新关联…") { workspace.relinkLegacyOriginal(asset) }
                }
                .controlSize(.small)
                .disabled(workspace.loading)
            }
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.secondary)
    }

    private func edit(_ change: AssetChange) { workspace.edit([change], ids: [asset.id]) }

    private func addTags() {
        let additions = tagsToAdd
        guard !additions.isEmpty, !workspace.loading else { return }
        workspace.edit([.addTags(additions)], ids: [asset.id]) {
            addingTags = false
            tagDraft = ""
        }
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
    let canPreview: (LibraryAsset) async -> Bool
    @State private var current: LibraryAsset
    @State private var decoded: ImageLoader.RenderedImage?
    @State private var decodedAssetID: String?
    @State private var unavailable = false
    @State private var background = PreviewBackground.automatic
    @State private var magnification = 1.0
    @State private var actualSize = false
    @State private var changingAsset = false
    @Environment(\.displayScale) private var scale
    @Environment(\.dismiss) private var dismiss

    init(snapshot: LibrarySnapshot, placeholder: LibraryAsset, assets: [LibraryAsset], loader: ImageLoader,
         canPreview: @escaping (LibraryAsset) async -> Bool) {
        self.snapshot = snapshot
        self.assets = assets
        self.loader = loader
        self.canPreview = canPreview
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
                .help("滚轮缩放，放大后可拖动图片")
                Button { step(-1) } label: { Image(systemName: "chevron.left") }
                    .accessibilityLabel("上一张").keyboardShortcut(.leftArrow, modifiers: [])
                    .disabled(assets.count < 2 || changingAsset)
                Button { step(1) } label: { Image(systemName: "chevron.right") }
                    .accessibilityLabel("下一张").keyboardShortcut(.rightArrow, modifiers: [])
                    .disabled(assets.count < 2 || changingAsset)
                Button("关闭", action: { dismiss() }).keyboardShortcut(.cancelAction)
            }
            .padding(12)
            GeometryReader { geometry in
                let size = displaySize(in: geometry.size)
                let pixels = targetSize(for: size)
                ZStack {
                    background.surface(hasTransparency: decodedAssetID == current.id && decoded?.hasTransparency == true)
                    if let decoded, decodedAssetID == current.id {
                        if size.width + 24 > geometry.size.width || size.height + 24 > geometry.size.height {
                            ScrollView([.horizontal, .vertical]) {
                                picture(decoded.image, size: size)
                                    .padding(12)
                                    .overlay { PreviewPanSurface().accessibilityHidden(true) }
                            }
                            .defaultScrollAnchor(.center)
                            .accessibilityIdentifier("AssetCrate.Preview.Canvas")
                        } else {
                            picture(decoded.image, size: size)
                        }
                    } else if unavailable {
                        ContentUnavailableView(current.mimeType == "image/svg+xml" ? "此 SVG 超出静态预览范围" : "原图不可用",
                                               systemImage: "photo")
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
                    let image: ImageLoader.RenderedImage?
                    if let url { image = await loader.preview(url, mime: asset.mimeType, maxPixels: pixels) }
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
        guard !changingAsset, assets.count > 1,
              let index = assets.firstIndex(where: { $0.id == current.id }) else { return }
        changingAsset = true
        Task {
            defer { changingAsset = false }
            for offset in 1..<assets.count {
                let candidate = assets[(index + offset * direction + assets.count) % assets.count]
                if await canPreview(candidate) {
                    actualSize = false
                    magnification = 1
                    current = candidate
                    return
                }
            }
        }
    }
}

private struct PreviewPanSurface: NSViewRepresentable {
    func makeNSView(context: Context) -> Surface { Surface() }
    func updateNSView(_ view: Surface, context: Context) {}

    final class Surface: NSView {
        private var drag: (pointer: NSPoint, origin: NSPoint)?

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .openHand)
        }

        override func mouseDown(with event: NSEvent) {
            guard let clip = enclosingScrollView?.contentView else {
                super.mouseDown(with: event)
                return
            }
            drag = (event.locationInWindow, clip.bounds.origin)
            NSCursor.closedHand.set()
        }

        override func mouseDragged(with event: NSEvent) {
            guard let drag, let scroll = enclosingScrollView else { return }
            let clip = scroll.contentView
            let dx = event.locationInWindow.x - drag.pointer.x
            let dy = event.locationInWindow.y - drag.pointer.y
            var bounds = clip.bounds
            bounds.origin = NSPoint(x: drag.origin.x - dx, y: drag.origin.y + (clip.isFlipped ? dy : -dy))
            clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
            scroll.reflectScrolledClipView(clip)
            NSCursor.closedHand.set()
        }

        override func mouseUp(with event: NSEvent) {
            guard drag != nil else { return }
            drag = nil
            let inside = visibleRect.contains(convert(event.locationInWindow, from: nil))
            (inside ? NSCursor.openHand : NSCursor.arrow).set()
            window?.invalidateCursorRects(for: self)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil, drag != nil {
                drag = nil
                NSCursor.arrow.set()
            }
        }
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
    case automatic = "自动"
    case checkerboard = "棋盘格"
    case black = "黑色"
    case white = "白色"

    @ViewBuilder func surface(hasTransparency: Bool = false) -> some View {
        switch self {
        case .black: Color.black
        case .white: Color.white
        case .automatic where !hasTransparency: Color(nsColor: .windowBackgroundColor)
        case .automatic, .checkerboard:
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
