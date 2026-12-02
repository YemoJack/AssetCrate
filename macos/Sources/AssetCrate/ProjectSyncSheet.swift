import AppKit
import AssetCrateCore
import SwiftUI

struct ProjectSyncDraft: Identifiable, Sendable {
    let id = UUID()
    let index: URL
    let projectId: String
    let categoryId: String?
    let title: String
    let initialTargetID: String?

    init(index: URL, projectId: String, categoryId: String?, title: String, initialTargetID: String? = nil) {
        self.index = index
        self.projectId = projectId
        self.categoryId = categoryId
        self.title = title
        self.initialTargetID = initialTargetID
    }
}

struct ProjectSyncSheet: View {
    let draft: ProjectSyncDraft
    @Environment(\.dismiss) private var dismiss
    @State private var targets: [ProjectSyncTarget] = []
    @State private var selectedTargetID: String?
    @State private var targetName = ""
    @State private var destination: String?
    @State private var manifest: ResourceManifestFormat?
    @State private var layout: ProjectSyncLayout = .projectTree
    @State private var naming: ProjectSyncNaming = .preserve
    @State private var excludeTagsText = ""
    @State private var includeTagsText = ""
    @State private var excludeFormatsText = ""
    @State private var includeFormatsText = ""
    @State private var mediaKinds: Set<AssetMediaKind> = []
    @State private var favoritesOnly = false
    @State private var minRating = 0
    @State private var imageFormat: ProjectSyncImageFormat = .original
    @State private var imageQuality = 0.85
    @State private var maxDimensionText = ""
    @State private var shrinkOnly = true
    @State private var stripMetadata = false
    @State private var alphaBackground: ProjectSyncAlphaBackground = .white
    @State private var scaleSet: ProjectSyncScaleSet = .single
    @State private var showRules = false
    @State private var preview: ProjectSyncPreview?
    @State private var result: IncrementalProjectSyncResult?
    @State private var overwritten: Set<String> = []
    @State private var busy = false
    @State private var message: String?
    @State private var confirmation: Confirmation?
    @State private var showDeleteTargetDialog = false

    private enum Confirmation: String, Identifiable {
        case overwrite, clearRemoved, reset
        var id: Self { self }
    }

    private enum EngineeringPreset: String, CaseIterable {
        case web, xcode, gameEngine

        var title: String {
            switch self {
            case .web: "Web 静态资源（AVIF · ≤2048px · TypeScript）"
            case .xcode: "Apple / Xcode 工程（PNG · @2x/@1x · Swift）"
            case .gameEngine: "游戏引擎 Unity / Godot（原格式 · snake_case · JSON）"
            }
        }
    }

    private var currentFilters: ProjectSyncFilters {
        ProjectSyncFilters(
            includeTags: parseCommaList(includeTagsText),
            excludeTags: parseCommaList(excludeTagsText),
            mediaKinds: AssetMediaKind.allCases.filter { mediaKinds.contains($0) },
            includeFormats: parseCommaList(includeFormatsText),
            excludeFormats: parseCommaList(excludeFormatsText),
            favoritesOnly: favoritesOnly,
            minRating: minRating
        ).normalized()
    }

    private var currentTransform: ProjectSyncTransform {
        let maxDimension = Int(maxDimensionText.trimmingCharacters(in: .whitespacesAndNewlines))
            .flatMap { $0 > 0 ? $0 : nil }
        return ProjectSyncTransform(
            imageFormat: imageFormat,
            quality: imageQuality,
            maxDimension: maxDimension,
            shrinkOnly: shrinkOnly,
            stripMetadata: stripMetadata,
            alphaBackground: alphaBackground,
            scaleSet: scaleSet
        ).normalized()
    }

    private var request: ProjectSyncRequest? {
        guard let destination, !destination.isEmpty else { return nil }
        let filters = currentFilters
        let transform = currentTransform
        return ProjectSyncRequest(
            projectId: draft.projectId,
            categoryId: draft.categoryId,
            destination: destination,
            manifest: manifest,
            targetId: selectedTargetID,
            targetName: targetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : targetName,
            filters: filters.isEmpty ? nil : filters,
            layout: layout == .projectTree ? nil : layout,
            naming: naming == .preserve ? nil : naming,
            transform: transform.isIdentity ? nil : transform
        )
    }

    private var displayedEntries: [ProjectSyncPreview.Entry] {
        guard let entries = preview?.entries else { return [] }
        let grouped = Dictionary(grouping: entries, by: \.status)
        return [.conflict, .added, .updated, .unchanged, .removed].flatMap { grouped[$0] ?? [] }
    }

    private var selectedTarget: ProjectSyncTarget? {
        guard let selectedTargetID else { return nil }
        return targets.first { $0.id == selectedTargetID }
    }

    private var rulesSummary: String {
        var parts = [layout.label, naming.label]
        let filters = currentFilters
        if !filters.excludeTags.isEmpty { parts.append("排除标签 \(filters.excludeTags.count)") }
        if !filters.includeTags.isEmpty { parts.append("必含标签 \(filters.includeTags.count)") }
        if !filters.excludeFormats.isEmpty { parts.append("排除格式 \(filters.excludeFormats.count)") }
        if !filters.includeFormats.isEmpty { parts.append("仅含格式 \(filters.includeFormats.count)") }
        if !filters.mediaKinds.isEmpty { parts.append("媒体类型 \(filters.mediaKinds.count)") }
        if filters.favoritesOnly { parts.append("仅收藏") }
        if filters.minRating > 0 { parts.append("≥\(filters.minRating)星") }
        let transform = currentTransform
        if !transform.isIdentity {
            if transform.imageFormat != .original { parts.append(transform.imageFormat.label) }
            if let limit = transform.maxDimension { parts.append("≤\(limit)px") }
            if transform.scaleSet != .single { parts.append(transform.scaleSet.shortLabel) }
            if transform.stripMetadata { parts.append("剥离元数据") }
        }
        return parts.joined(separator: " · ")
    }

    private func syncLabel(for entries: [ProjectSyncPreview.Entry]) -> String {
        let added = entries.lazy.filter { $0.status == .added }.count
        let updated = entries.lazy.filter { $0.status == .updated }.count
        let changes = [(added, "新增"), (updated, "更新"), (overwritten.count, "覆盖")]
            .filter { $0.0 > 0 }
            .map { "\($0.1) \($0.0)" }
        if !changes.isEmpty { return "同步（\(changes.joined(separator: " · "))）" }
        if entries.allSatisfy({ $0.status == .unchanged }) { return "确认同步（素材无变化）" }
        return "同步"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("同步素材到工程").font(.title2.weight(.semibold))
                    Text(draft.title).foregroundStyle(.secondary)
                }
                Spacer()
                targetControls
            }

            HStack(spacing: 8) {
                TextField("交付目标名称（默认取目录名）", text: $targetName)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 210)
                    .disabled(busy)
                    .onSubmit { saveAndRefresh() }
                Text(destination ?? "请选择目标目录")
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .help(destination ?? "")
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("选择目标目录…", action: chooseDestination).disabled(busy)
            }

            HStack {
                Picker("资源清单", selection: Binding(get: { manifest }, set: {
                    manifest = $0
                    saveAndRefresh()
                })) {
                    Text("不生成").tag(nil as ResourceManifestFormat?)
                    ForEach(ResourceManifestFormat.allCases, id: \.self) { format in
                        Text(format.label).tag(Optional(format))
                    }
                }
                .frame(maxWidth: 210)
                Spacer()
                if preview?.entries.contains(where: { $0.status == .removed }) == true {
                    Button("清理已移出记录…") { confirmation = .clearRemoved }
                }
                if preview?.hasDeliveryRecords == true {
                    Button("重置该目录同步记录…") { confirmation = .reset }
                }
                if result == nil {
                    Button("刷新预览") { saveAndRefresh() }.disabled(request == nil)
                }
            }
            .disabled(busy)

            DisclosureGroup(isExpanded: $showRules) {
                rulesEditor
                    .padding(.top, 8)
            } label: {
                HStack(spacing: 8) {
                    Text("交付规则、路径与图片转换").font(.subheadline.weight(.medium))
                    Text(rulesSummary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }

            if let message {
                Label(message, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .textSelection(.enabled)
            }
            if let preview {
                HStack {
                    previewSummary(preview.entries)
                    Spacer()
                    let eligible = Set(preview.entries.lazy.filter(\.canOverwrite).map(\.id))
                    if eligible.count >= 2 {
                        let allSelected = overwritten == eligible
                        Button(allSelected ? "取消全部覆盖" : "勾选全部可覆盖项") {
                            overwritten = allSelected ? [] : eligible
                        }
                        .disabled(busy)
                    }
                }
                List(displayedEntries) { entry in entryRow(entry, root: preview.request.destination) }
            } else if let result {
                resultView(result)
            } else {
                VStack {
                    if busy { ProgressView("正在检查素材与工程文件…") }
                    else { Text("选择工程目录后查看同步差异。").foregroundStyle(.secondary) }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            Divider()
            HStack {
                if let destination, result != nil {
                    Button("在 Finder 中显示") { NSWorkspace.shared.open(URL(fileURLWithPath: destination)) }
                    Button("重新预览") { saveAndRefresh() }.disabled(busy)
                }
                Spacer()
                Button(result == nil ? "关闭" : "完成") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(busy)
                if result == nil {
                    Button(preview.map { syncLabel(for: $0.entries) } ?? "同步") {
                        if overwritten.isEmpty { apply() } else { confirmation = .overwrite }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(preview == nil || busy)
                }
            }
        }
        .padding(20)
        .frame(width: 780, height: 640)
        .interactiveDismissDisabled(busy)
        .task { loadTargets() }
        .alert(item: $confirmation) { confirmation in
            switch confirmation {
            case .overwrite:
                Alert(title: Text("覆盖 \(overwritten.count) 个工程文件？"),
                      message: Text("将用库内已确认的版本及当前交付规则替换预览中勾选的目标文件。"),
                      primaryButton: .destructive(Text("同步并覆盖"), action: apply),
                      secondaryButton: .cancel())
            case .clearRemoved:
                Alert(title: Text("清理已移出范围的同步记录？"),
                      message: Text("工程文件和资源清单会保留。之后若有素材使用这些路径，将按初次同步的规则校验。"),
                      primaryButton: .destructive(Text("清理记录"), action: clearRemoved),
                      secondaryButton: .cancel())
            case .reset:
                Alert(title: Text("重置该目录同步记录？"),
                      message: Text("下次同步将按当前项目、分类与命名路径规则计算。工程文件、资源清单和目标目录设置会保留。"),
                      primaryButton: .destructive(Text("重置记录"), action: reset),
                      secondaryButton: .cancel())
            }
        }
        .confirmationDialog("删除交付目标配置？", isPresented: $showDeleteTargetDialog, titleVisibility: .visible) {
            Button("仅移除配置（保留交付记录）", role: .destructive) { deleteSelectedTarget(clearDeliveries: false) }
            Button("移除配置并清理交付记录", role: .destructive) { deleteSelectedTarget(clearDeliveries: true) }
            Button("取消", role: .cancel) {}
        } message: {
            Text("绝不会删除工程目录中的已有文件或资源清单。")
        }
    }

    private var targetControls: some View {
        HStack(spacing: 8) {
            Menu {
                if !targets.isEmpty {
                    ForEach(targets) { target in
                        Button {
                            selectTarget(target, autoPreview: true)
                        } label: {
                            if target.id == selectedTargetID {
                                Label(target.name, systemImage: "checkmark")
                            } else {
                                Text(target.name)
                            }
                        }
                    }
                    Divider()
                }
                Button {
                    startNewTarget()
                } label: {
                    Label("新建交付目标…", systemImage: "plus")
                }
            } label: {
                Label(selectedTarget?.name ?? (targets.isEmpty ? "交付目标" : "新建目标"), systemImage: "tray.and.arrow.up")
            }
            .fixedSize()
            .disabled(busy)

            if selectedTarget != nil {
                Button(role: .destructive) {
                    showDeleteTargetDialog = true
                } label: {
                    Image(systemName: "trash")
                }
                .help("删除当前交付目标配置")
                .disabled(busy)
            }
        }
    }

    private var rulesEditor: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    Picker("目录布局", selection: Binding(get: { layout }, set: {
                        layout = $0
                        saveAndRefresh()
                    })) {
                        ForEach(ProjectSyncLayout.allCases, id: \.self) { option in
                            Text(option.label).tag(option)
                        }
                    }
                    .frame(maxWidth: 245)

                    Picker("文件名规范", selection: Binding(get: { naming }, set: {
                        naming = $0
                        saveAndRefresh()
                    })) {
                        ForEach(ProjectSyncNaming.allCases, id: \.self) { option in
                            Text(option.label).tag(option)
                        }
                    }
                    .frame(maxWidth: 215)

                    Spacer()

                    Menu("套用工程预设") {
                        ForEach(EngineeringPreset.allCases, id: \.self) { preset in
                            Button(preset.title) { applyPreset(preset) }
                        }
                    }
                    .fixedSize()
                    .controlSize(.small)
                }

                Divider()

                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 12) {
                        Picker("图片格式", selection: Binding(get: { imageFormat }, set: {
                            imageFormat = $0
                            if $0 != .original { stripMetadata = true }
                            saveAndRefresh()
                        })) {
                            ForEach(ProjectSyncImageFormat.allCases, id: \.self) { format in
                                Text(format.label).tag(format)
                            }
                        }
                        .frame(maxWidth: 200)

                        Picker("多倍图", selection: Binding(get: { scaleSet }, set: {
                            scaleSet = $0
                            if $0 != .single { stripMetadata = true }
                            saveAndRefresh()
                        })) {
                            ForEach(ProjectSyncScaleSet.allCases, id: \.self) { set in
                                Text(set.label).tag(set)
                            }
                        }
                        .frame(maxWidth: 220)

                        HStack(spacing: 6) {
                            Text("最大边").font(.caption).foregroundStyle(.secondary)
                            TextField("不限", text: $maxDimensionText)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 72)
                                .onSubmit { saveAndRefresh() }
                            Menu {
                                Button("不限制") { maxDimensionText = ""; saveAndRefresh() }
                                ForEach([512, 1024, 2048, 4096], id: \.self) { value in
                                    Button("\(value) px") {
                                        maxDimensionText = "\(value)"
                                        stripMetadata = true
                                        saveAndRefresh()
                                    }
                                }
                            } label: {
                                Image(systemName: "chevron.down")
                            }
                            .menuStyle(.borderlessButton)
                            .fixedSize()
                        }

                        Spacer()
                    }

                    HStack(spacing: 14) {
                        Toggle("仅缩小不放大", isOn: Binding(get: { shrinkOnly }, set: {
                            shrinkOnly = $0
                            saveAndRefresh()
                        }))
                        .toggleStyle(.checkbox)

                        Toggle("剥离 EXIF 与 AI 生图参数", isOn: Binding(get: { stripMetadata }, set: {
                            stripMetadata = $0
                            saveAndRefresh()
                        }))
                        .toggleStyle(.checkbox)

                        if imageFormat == .jpeg {
                            Picker("透明底色", selection: Binding(get: { alphaBackground }, set: {
                                alphaBackground = $0
                                saveAndRefresh()
                            })) {
                                Text("白底").tag(ProjectSyncAlphaBackground.white)
                                Text("黑底").tag(ProjectSyncAlphaBackground.black)
                            }
                            .frame(maxWidth: 150)
                        }

                        if [.jpeg, .heic, .avif].contains(imageFormat) {
                            HStack(spacing: 6) {
                                Text("质量 \(Int((imageQuality * 100).rounded()))%")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .frame(width: 64, alignment: .leading)
                                Slider(value: $imageQuality, in: 0.1...1.0, step: 0.05)
                                    .frame(width: 110)
                            }
                        }
                        Spacer()
                    }
                }

                Divider()

                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                    GridRow {
                        Text("排除标签").font(.caption).foregroundStyle(.secondary)
                        TextField("逗号分隔，例如 wip, draft", text: $excludeTagsText)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { saveAndRefresh() }
                        Text("必含标签").font(.caption).foregroundStyle(.secondary)
                        TextField("逗号分隔，需全部包含", text: $includeTagsText)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { saveAndRefresh() }
                    }
                    GridRow {
                        Text("排除格式").font(.caption).foregroundStyle(.secondary)
                        TextField("逗号分隔，例如 psd, tiff", text: $excludeFormatsText)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { saveAndRefresh() }
                        Text("仅含格式").font(.caption).foregroundStyle(.secondary)
                        TextField("逗号分隔，例如 png, svg", text: $includeFormatsText)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { saveAndRefresh() }
                    }
                }

                HStack(spacing: 8) {
                    Text("媒体类型").font(.caption).foregroundStyle(.secondary)
                    ForEach(AssetMediaKind.allCases, id: \.self) { kind in
                        let selected = mediaKinds.contains(kind)
                        Button(kind.syncLabel) {
                            if selected { mediaKinds.remove(kind) } else { mediaKinds.insert(kind) }
                            saveAndRefresh()
                        }
                        .buttonStyle(.bordered)
                        .tint(selected ? .accentColor : .secondary)
                        .controlSize(.small)
                    }
                    Spacer()
                }

                HStack(spacing: 14) {
                    Toggle("仅同步收藏", isOn: Binding(get: { favoritesOnly }, set: {
                        favoritesOnly = $0
                        saveAndRefresh()
                    }))
                    .toggleStyle(.checkbox)

                    Picker("最低评分", selection: Binding(get: { minRating }, set: {
                        minRating = $0
                        saveAndRefresh()
                    })) {
                        Text("不限").tag(0)
                        ForEach(1...5, id: \.self) { score in
                            Text("\(score) 星及以上").tag(score)
                        }
                    }
                    .frame(maxWidth: 180)

                    Spacer()

                    if !currentFilters.isEmpty || !currentTransform.isIdentity || layout != .projectTree || naming != .preserve {
                        Button("恢复默认规则") {
                            resetFormRules()
                            saveAndRefresh()
                        }
                        .controlSize(.small)
                    }

                    Button("应用规则并预览") { saveAndRefresh() }
                        .controlSize(.small)
                        .disabled(request == nil)
                }
            }
            .padding(10)
        }
        .frame(maxHeight: 245)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        .disabled(busy)
    }

    private func previewSummary(_ entries: [ProjectSyncPreview.Entry]) -> some View {
        let counts = Dictionary(grouping: entries, by: \.status).mapValues(\.count)
        return Text(ProjectSyncPreview.Status.allCases.map { "\($0.label) \(counts[$0, default: 0])" }.joined(separator: "  ·  "))
            .font(.callout.monospacedDigit())
            .foregroundStyle(.secondary)
    }

    private func entryRow(_ entry: ProjectSyncPreview.Entry, root: String) -> some View {
        let path = entry.path.isEmpty ? root : URL(fileURLWithPath: root).appendingPathComponent(entry.path).path
        let engineeringVersion = entry.targetVersion.map { "工程 v\($0)" }
            ?? entry.deliveredVersion.map { "上次交付 v\($0)" }
        var metaParts = [entry.sourceVersion.map { "库内 v\($0)" }, engineeringVersion].compactMap { $0 }
        if entry.deliveryMode == .transformed, let width = entry.outputWidth, let height = entry.outputHeight {
            metaParts.append("\(width)×\(height)")
        }
        return HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(entry.name).fontWeight(.medium)
                    if let variant = entry.variant {
                        Text(variant)
                            .font(.caption2.monospaced())
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.accentColor.opacity(0.14), in: Capsule())
                    }
                    if let mode = entry.deliveryMode, mode != .original {
                        Text(mode == .transformed ? "转换" : "透传")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.secondary.opacity(0.12), in: Capsule())
                    }
                    Text(entry.status.label).font(.caption)
                        .foregroundStyle(entry.status == .conflict ? Color.orange : Color.secondary)
                }
                Text(path).font(.caption).foregroundStyle(.secondary).lineLimit(2).textSelection(.enabled).help(path)
                if !metaParts.isEmpty {
                    Text(metaParts.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                }
                if let detail = entry.detail {
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if entry.canOverwrite {
                Toggle("覆盖工程文件", isOn: Binding(get: { overwritten.contains(entry.id) }, set: { selected in
                    if selected { overwritten.insert(entry.id) } else { overwritten.remove(entry.id) }
                }))
                .toggleStyle(.checkbox)
                .disabled(busy)
            }
        }
        .padding(.vertical, 4)
    }

    private func resultView(_ result: IncrementalProjectSyncResult) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text("同步结果").font(.headline)
                Text("新增 \(result.added) 项，更新 \(result.updated) 项，未变化 \(result.unchanged) 项，跳过 \(result.skipped) 项，已移出范围 \(result.removed) 项。")
                if let path = result.manifestPath {
                    Label(path, systemImage: "doc.text").textSelection(.enabled)
                }
                ForEach(Array(result.problems.enumerated()), id: \.offset) { _, problem in
                    Label(problem, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                        .textSelection(.enabled)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func resetFormRules() {
        layout = .projectTree
        naming = .preserve
        excludeTagsText = ""
        includeTagsText = ""
        excludeFormatsText = ""
        includeFormatsText = ""
        mediaKinds.removeAll()
        favoritesOnly = false
        minRating = 0
        imageFormat = .original
        imageQuality = 0.85
        maxDimensionText = ""
        shrinkOnly = true
        stripMetadata = false
        alphaBackground = .white
        scaleSet = .single
    }

    private func applyPreset(_ preset: EngineeringPreset) {
        resetFormRules()
        switch preset {
        case .web:
            layout = .categoryTree
            naming = .kebabCase
            excludeTagsText = "wip, source"
            excludeFormatsText = "psd, tiff"
            imageFormat = .avif
            imageQuality = 0.80
            maxDimensionText = "2048"
            shrinkOnly = true
            stripMetadata = true
            manifest = .typescript
        case .xcode:
            layout = .categoryTree
            naming = .preserve
            excludeTagsText = "wip"
            excludeFormatsText = "psd"
            imageFormat = .png
            scaleSet = .retina2x
            stripMetadata = true
            manifest = .swift
        case .gameEngine:
            layout = .categoryTree
            naming = .snakeCase
            excludeTagsText = "wip, source"
            excludeFormatsText = "psd"
            imageFormat = .original
            stripMetadata = true
            manifest = .json
        }
        if destination != nil { saveAndRefresh() }
    }

    private func startNewTarget() {
        selectedTargetID = nil
        targetName = ""
        destination = nil
        manifest = nil
        resetFormRules()
        preview = nil
        result = nil
        overwritten.removeAll()
        message = nil
        chooseDestination()
    }

    private func selectTarget(_ target: ProjectSyncTarget, autoPreview: Bool) {
        selectedTargetID = target.id
        targetName = target.name
        destination = target.destination
        manifest = target.manifest
        layout = target.layout
        naming = target.naming
        excludeTagsText = target.filters.excludeTags.joined(separator: ", ")
        includeTagsText = target.filters.includeTags.joined(separator: ", ")
        excludeFormatsText = target.filters.excludeFormats.joined(separator: ", ")
        includeFormatsText = target.filters.includeFormats.joined(separator: ", ")
        mediaKinds = Set(target.filters.mediaKinds)
        favoritesOnly = target.filters.favoritesOnly
        minRating = target.filters.minRating
        imageFormat = target.transform.imageFormat
        imageQuality = target.transform.quality
        maxDimensionText = target.transform.maxDimension.map(String.init) ?? ""
        shrinkOnly = target.transform.shrinkOnly
        stripMetadata = target.transform.stripMetadata
        alphaBackground = target.transform.alphaBackground
        scaleSet = target.transform.scaleSet
        preview = nil
        result = nil
        overwritten.removeAll()
        if autoPreview {
            refresh(remember: false)
        }
    }

    private func chooseDestination() {
        guard !busy else { return }
        let panel = NSOpenPanel()
        panel.message = "选择工程中的目标素材目录。"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = destination.map { URL(fileURLWithPath: $0, isDirectory: true) }
        guard panel.runModal() == .OK, let selected = panel.url else { return }
        destination = selected.path
        if targetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            targetName = selected.lastPathComponent
        }
        saveAndRefresh()
    }

    private func loadTargets() {
        let draft = draft
        run({
            try LibraryStore.projectSyncTargets(projectId: draft.projectId, categoryId: draft.categoryId, in: draft.index)
        }, onSuccess: { loaded in
            targets = loaded
            if let initialID = draft.initialTargetID, let matched = loaded.first(where: { $0.id == initialID }) {
                selectTarget(matched, autoPreview: true)
            } else if let first = loaded.first {
                selectTarget(first, autoPreview: true)
            }
        })
    }

    private func saveAndRefresh() {
        guard let destination, !destination.isEmpty, !busy else { return }
        preview = nil
        result = nil
        overwritten.removeAll()
        let index = draft.index
        let input = ProjectSyncTargetInput(
            id: selectedTargetID,
            projectId: draft.projectId,
            categoryId: draft.categoryId,
            name: targetName,
            destination: destination,
            manifest: manifest,
            filters: currentFilters,
            layout: layout,
            naming: naming,
            transform: currentTransform
        )
        run({
            let saved = try LibraryStore.saveProjectSyncTarget(input, in: index)
            let updatedTargets = try LibraryStore.projectSyncTargets(projectId: input.projectId,
                                                                     categoryId: input.categoryId, in: index)
            let checked = try LibraryStore.previewProjectSync(saved.request(), in: index)
            return (saved, updatedTargets, checked)
        }, onSuccess: { saved, updatedTargets, checked in
            targets = updatedTargets
            selectedTargetID = saved.id
            targetName = saved.name
            self.destination = checked.request.destination
            preview = checked
        })
    }

    private func refresh(remember: Bool = true) {
        guard let request, !busy else { return }
        preview = nil
        result = nil
        overwritten.removeAll()
        let index = draft.index
        let projectId = draft.projectId
        let categoryId = draft.categoryId
        run({
            let checked = try LibraryStore.previewProjectSync(request, in: index)
            var warning: String?
            if remember {
                do { try LibraryStore.rememberProjectSyncPreference(checked, in: index) }
                catch { warning = "暂时无法保存同步设置。\(error.localizedDescription)" }
            }
            let updatedTargets = (try? LibraryStore.projectSyncTargets(projectId: projectId, categoryId: categoryId, in: index)) ?? []
            return (checked, updatedTargets, warning)
        }, onSuccess: { checked, updatedTargets, warning in
            preview = checked
            destination = checked.request.destination
            if !updatedTargets.isEmpty {
                targets = updatedTargets
                if let matched = updatedTargets.first(where: { $0.destination == checked.request.destination }) {
                    selectedTargetID = matched.id
                    targetName = matched.name
                }
            }
            message = warning
        })
    }

    private func deleteSelectedTarget(clearDeliveries: Bool) {
        guard let id = selectedTargetID, !busy else { return }
        let index = draft.index
        let projectId = draft.projectId
        let categoryId = draft.categoryId
        run({
            try LibraryStore.deleteProjectSyncTarget(id: id, clearDeliveries: clearDeliveries, in: index)
            return try LibraryStore.projectSyncTargets(projectId: projectId, categoryId: categoryId, in: index)
        }, onSuccess: { remaining in
            targets = remaining
            if let first = remaining.first {
                selectTarget(first, autoPreview: true)
            } else {
                selectedTargetID = nil
                targetName = ""
                destination = nil
                manifest = nil
                resetFormRules()
                preview = nil
                result = nil
                overwritten.removeAll()
            }
        })
    }

    private func apply() {
        guard let preview else { return }
        let overwriting = overwritten
        let index = draft.index
        run({ try LibraryStore.applyProjectSync(preview, overwriting: overwriting, in: index) }, onSuccess: {
            result = $0
            self.preview = nil
            overwritten.removeAll()
        })
    }

    private func reset() {
        guard let request else { return }
        let index = draft.index
        run({ try LibraryStore.resetProjectSync(request, in: index) }, onSuccess: { _ in refresh(remember: false) })
    }

    private func clearRemoved() {
        guard let preview else { return }
        let index = draft.index
        run({ try LibraryStore.clearRemovedProjectSyncRecords(preview, in: index) }, onSuccess: { _ in refresh(remember: false) })
    }

    private func run<T: Sendable>(_ operation: @escaping @Sendable () throws -> T, onSuccess: @escaping (T) -> Void) {
        guard !busy else { return }
        busy = true
        message = nil
        Task {
            do {
                let value = try await Task.detached(priority: .userInitiated, operation: operation).value
                busy = false
                onSuccess(value)
            } catch {
                busy = false
                message = error.localizedDescription
            }
        }
    }

    private func parseCommaList(_ value: String) -> [String] {
        value.split(whereSeparator: { $0 == "," || $0 == "，" || $0 == "\n" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}

private extension ProjectSyncPreview.Status {
    var label: String {
        switch self {
        case .added: "新增"
        case .updated: "更新"
        case .unchanged: "未变化"
        case .conflict: "冲突"
        case .removed: "已移出范围"
        }
    }
}

private extension ResourceManifestFormat {
    var label: String {
        switch self {
        case .json: "JSON"
        case .typescript: "TypeScript"
        case .swift: "Swift"
        }
    }
}

private extension ProjectSyncLayout {
    var label: String {
        switch self {
        case .projectTree: "项目 / 分类 / 子分类"
        case .categoryTree: "仅分类 / 子分类"
        case .flat: "扁平输出"
        }
    }
}

private extension ProjectSyncNaming {
    var label: String {
        switch self {
        case .preserve: "原样保留"
        case .kebabCase: "kebab-case"
        case .snakeCase: "snake_case"
        case .lowerASCII: "lower-ascii"
        }
    }
}

private extension ProjectSyncImageFormat {
    var label: String {
        switch self {
        case .original: "保持原格式"
        case .png: "PNG"
        case .jpeg: "JPEG"
        case .heic: "HEIC"
        case .avif: "AVIF"
        }
    }
}

private extension ProjectSyncScaleSet {
    var label: String {
        switch self {
        case .single: "单倍（原图）"
        case .retina2x: "@2x / @1x"
        case .retina3x: "@3x / @2x / @1x"
        }
    }

    var shortLabel: String {
        switch self {
        case .single: ""
        case .retina2x: "@2x/@1x"
        case .retina3x: "@3x/@2x/@1x"
        }
    }
}

private extension AssetMediaKind {
    var syncLabel: String {
        switch self {
        case .image: "图片"
        case .audio: "音频"
        case .video: "视频"
        case .model: "3D"
        case .document: "文档"
        case .font: "字体"
        }
    }
}
