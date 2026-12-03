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
    let initialTarget: ProjectSyncTarget?
    let initialTargets: [ProjectSyncTarget]

    init(
        index: URL,
        projectId: String,
        categoryId: String?,
        title: String,
        initialTargetID: String? = nil,
        initialTarget: ProjectSyncTarget? = nil,
        initialTargets: [ProjectSyncTarget] = []
    ) {
        self.index = index
        self.projectId = projectId
        self.categoryId = categoryId
        self.title = title
        self.initialTargetID = initialTargetID
        self.initialTarget = initialTarget
        self.initialTargets = initialTargets
    }
}

struct ProjectSyncSheet: View {
    let draft: ProjectSyncDraft
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    @State private var targets: [ProjectSyncTarget]
    @State private var selectedTargetID: String?
    @State private var targetName: String
    @State private var destination: String?
    @State private var manifest: ResourceManifestFormat?
    @State private var layout: ProjectSyncLayout
    @State private var naming: ProjectSyncNaming
    @State private var excludeTagsText: String
    @State private var includeTagsText: String
    @State private var excludeFormatsText: String
    @State private var includeFormatsText: String
    @State private var mediaKinds: Set<AssetMediaKind>
    @State private var favoritesOnly: Bool
    @State private var minRating: Int
    @State private var imageFormat: ProjectSyncImageFormat
    @State private var imageQuality: Double
    @State private var maxDimensionText: String
    @State private var shrinkOnly: Bool
    @State private var stripMetadata: Bool
    @State private var alphaBackground: ProjectSyncAlphaBackground
    @State private var scaleSet: ProjectSyncScaleSet

    @State private var showRules = false
    @State private var rulesTab: RulesTab = .pathAndNaming
    @State private var preview: ProjectSyncPreview?
    @State private var result: IncrementalProjectSyncResult?
    @State private var overwritten: Set<String> = []
    @State private var busy = false
    @State private var initialLoadComplete: Bool
    @State private var message: String?
    @State private var confirmation: Confirmation?
    @State private var showDeleteTargetDialog = false

    init(draft: ProjectSyncDraft) {
        self.draft = draft
        let initialList: [ProjectSyncTarget]
        if !draft.initialTargets.isEmpty {
            initialList = draft.initialTargets
        } else if let target = draft.initialTarget {
            initialList = [target]
        } else {
            initialList = []
        }
        let chosen = draft.initialTarget
            ?? draft.initialTargetID.flatMap { id in initialList.first(where: { $0.id == id }) }
            ?? initialList.first

        _targets = State(initialValue: initialList)
        _selectedTargetID = State(initialValue: chosen?.id)
        _targetName = State(initialValue: chosen?.name ?? "")
        _destination = State(initialValue: chosen?.destination)
        _manifest = State(initialValue: chosen?.manifest)
        _layout = State(initialValue: chosen?.layout ?? .projectTree)
        _naming = State(initialValue: chosen?.naming ?? .preserve)
        _excludeTagsText = State(initialValue: chosen?.filters.excludeTags.joined(separator: ", ") ?? "")
        _includeTagsText = State(initialValue: chosen?.filters.includeTags.joined(separator: ", ") ?? "")
        _excludeFormatsText = State(initialValue: chosen?.filters.excludeFormats.joined(separator: ", ") ?? "")
        _includeFormatsText = State(initialValue: chosen?.filters.includeFormats.joined(separator: ", ") ?? "")
        _mediaKinds = State(initialValue: Set(chosen?.filters.mediaKinds ?? []))
        _favoritesOnly = State(initialValue: chosen?.filters.favoritesOnly ?? false)
        _minRating = State(initialValue: chosen?.filters.minRating ?? 0)
        _imageFormat = State(initialValue: chosen?.transform.imageFormat ?? .original)
        _imageQuality = State(initialValue: chosen?.transform.quality ?? 0.85)
        _maxDimensionText = State(initialValue: chosen?.transform.maxDimension.map(String.init) ?? "")
        _shrinkOnly = State(initialValue: chosen?.transform.shrinkOnly ?? true)
        _stripMetadata = State(initialValue: chosen?.transform.stripMetadata ?? false)
        _alphaBackground = State(initialValue: chosen?.transform.alphaBackground ?? .white)
        _scaleSet = State(initialValue: chosen?.transform.scaleSet ?? .single)
        _initialLoadComplete = State(initialValue: chosen == nil && !draft.initialTargets.isEmpty)
    }

    private enum RulesTab: String, CaseIterable, Identifiable {
        case pathAndNaming = "路径与命名"
        case imageTransform = "图片转换"
        case filters = "筛选过滤"
        var id: Self { self }
    }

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

    private var cardFill: Color {
        DesignTokens.surfaceFill(colorScheme: colorScheme, contrast: contrast)
    }

    private var cardBorder: Color {
        DesignTokens.borderStroke(colorScheme: colorScheme, contrast: contrast)
    }

    private var chipFill: Color {
        DesignTokens.chipFill(colorScheme: colorScheme, contrast: contrast)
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

    private var hasCustomRules: Bool {
        !currentFilters.isEmpty || !currentTransform.isIdentity || layout != .projectTree || naming != .preserve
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
        VStack(alignment: .leading, spacing: 14) {
            headerBar
            targetConfigurationCard
            rulesCard

            if let message {
                warningBanner(message)
            }

            previewOrResultCard
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            footerBar
        }
        .padding(20)
        .frame(width: 780, height: 640)
        .interactiveDismissDisabled(busy)
        .task { await performInitialLoad() }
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

    // MARK: - Header

    private var headerBar: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("同步素材到工程")
                    .font(.title3.weight(.semibold))
                Text(draft.title)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            targetControls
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
                .accessibilityLabel("删除当前交付目标配置")
                .disabled(busy)
            }
        }
    }

    // MARK: - Target Configuration Card

    private var targetConfigurationCard: some View {
        let hasRemoved = preview?.entries.contains(where: { $0.status == .removed }) == true
        let hasRecords = preview?.hasDeliveryRecords == true

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text("目标目录")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(width: 58, alignment: .leading)

                HStack(spacing: 6) {
                    Image(systemName: "folder")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(destination ?? "尚未选择工程目录")
                        .font(.system(.callout, design: destination == nil ? .default : .monospaced))
                        .foregroundStyle(destination == nil ? .tertiary : .primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .help(destination ?? "")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(chipFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))

                Button("选择目录…", action: chooseDestination)
                    .disabled(busy)
            }

            HStack(spacing: 10) {
                Text("目标名称")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(width: 58, alignment: .leading)

                TextField("默认取目录名", text: $targetName)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 170)
                    .disabled(busy)
                    .onSubmit { saveAndRefresh() }

                Text("资源清单")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 8)

                Picker("资源清单", selection: Binding(get: { manifest }, set: {
                    manifest = $0
                    saveAndRefresh()
                })) {
                    Text("不生成").tag(nil as ResourceManifestFormat?)
                    ForEach(ResourceManifestFormat.allCases, id: \.self) { format in
                        Text(format.label).tag(Optional(format))
                    }
                }
                .labelsHidden()
                .frame(width: 118)
                .disabled(busy)

                Spacer()

                if hasRemoved || hasRecords {
                    Menu {
                        if hasRemoved {
                            Button("清理已移出记录…", role: .destructive) { confirmation = .clearRemoved }
                        }
                        if hasRecords {
                            Button("重置该目录同步记录…", role: .destructive) { confirmation = .reset }
                        }
                    } label: {
                        Label("记录维护", systemImage: "ellipsis.circle")
                            .labelStyle(.iconOnly)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("同步记录维护")
                    .disabled(busy)
                }

                if result == nil {
                    Button {
                        saveAndRefresh()
                    } label: {
                        Label("刷新预览", systemImage: "arrow.clockwise")
                    }
                    .disabled(request == nil || busy)
                }
            }
        }
        .padding(12)
        .background(cardFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(cardBorder, lineWidth: 1))
    }

    // MARK: - Collapsible Rules & Image Transform Card

    private var rulesCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        showRules.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(showRules ? 90 : 0))
                            .frame(width: 12)
                        Text("交付规则与图片转换")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.primary)
                        Text(rulesSummary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Menu("套用工程预设") {
                    ForEach(EngineeringPreset.allCases, id: \.self) { preset in
                        Button(preset.title) { applyPreset(preset) }
                    }
                }
                .fixedSize()
                .controlSize(.small)
                .disabled(busy)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)

            if showRules {
                Divider()
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 10) {
                        Picker("", selection: $rulesTab) {
                            ForEach(RulesTab.allCases) { tab in
                                Text(tab.rawValue).tag(tab)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .frame(maxWidth: 310)

                        Spacer()

                        if hasCustomRules {
                            Button("恢复默认") {
                                resetFormRules()
                                saveAndRefresh()
                            }
                            .controlSize(.small)
                            .disabled(busy)
                        }

                        Button("应用规则并预览") { saveAndRefresh() }
                            .controlSize(.small)
                            .disabled(request == nil || busy)
                    }

                    Group {
                        switch rulesTab {
                        case .pathAndNaming:
                            pathAndNamingTab
                        case .imageTransform:
                            imageTransformTab
                        case .filters:
                            filtersTab
                        }
                    }
                    .disabled(busy)
                }
                .padding(12)
            }
        }
        .background(cardFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(cardBorder, lineWidth: 1))
    }

    private var pathAndNamingTab: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 20) {
                HStack(spacing: 8) {
                    Text("目录布局")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Picker("目录布局", selection: Binding(get: { layout }, set: {
                        layout = $0
                        saveAndRefresh()
                    })) {
                        ForEach(ProjectSyncLayout.allCases, id: \.self) { option in
                            Text(option.label).tag(option)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 180)
                }

                HStack(spacing: 8) {
                    Text("文件名规范")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Picker("文件名规范", selection: Binding(get: { naming }, set: {
                        naming = $0
                        saveAndRefresh()
                    })) {
                        ForEach(ProjectSyncNaming.allCases, id: \.self) { option in
                            Text(option.label).tag(option)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 145)
                }

                Spacer()
            }

            Text(layoutHint)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var layoutHint: String {
        switch layout {
        case .projectTree:
            return "按「项目 / 分类 / 子分类」保留完整目录层级输出。"
        case .categoryTree:
            return "省略顶层项目文件夹，直接按分类与子分类目录输出。"
        case .flat:
            return "所有素材平铺输出至目标目录根目录，同名文件会自动避让。"
        }
    }

    private var imageTransformTab: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 16) {
                HStack(spacing: 6) {
                    Text("图片格式")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Picker("图片格式", selection: Binding(get: { imageFormat }, set: {
                        imageFormat = $0
                        if $0 != .original { stripMetadata = true }
                        saveAndRefresh()
                    })) {
                        ForEach(ProjectSyncImageFormat.allCases, id: \.self) { format in
                            Text(format.label).tag(format)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 118)
                }

                HStack(spacing: 6) {
                    Text("多倍图")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Picker("多倍图", selection: Binding(get: { scaleSet }, set: {
                        scaleSet = $0
                        if $0 != .single { stripMetadata = true }
                        saveAndRefresh()
                    })) {
                        ForEach(ProjectSyncScaleSet.allCases, id: \.self) { set in
                            Text(set.label).tag(set)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 150)
                }

                HStack(spacing: 6) {
                    Text("最大边")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    TextField("不限", text: $maxDimensionText)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 70)
                        .onSubmit { saveAndRefresh() }
                    Menu {
                        Button("不限制") { maxDimensionText = ""; saveAndRefresh() }
                        Divider()
                        ForEach([512, 1024, 2048, 4096], id: \.self) { value in
                            Button("\(value) px") {
                                maxDimensionText = "\(value)"
                                stripMetadata = true
                                saveAndRefresh()
                            }
                        }
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                            .frame(width: 18, height: 18)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("选择常用最大边像素")
                }

                Spacer()
            }

            HStack(spacing: 18) {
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
                    HStack(spacing: 6) {
                        Text("透明底色")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Picker("透明底色", selection: Binding(get: { alphaBackground }, set: {
                            alphaBackground = $0
                            saveAndRefresh()
                        })) {
                            Text("白底").tag(ProjectSyncAlphaBackground.white)
                            Text("黑底").tag(ProjectSyncAlphaBackground.black)
                        }
                        .labelsHidden()
                        .frame(width: 76)
                    }
                }

                if [.jpeg, .heic, .avif].contains(imageFormat) {
                    HStack(spacing: 6) {
                        Text("质量 \(Int((imageQuality * 100).rounded()))%")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 58, alignment: .leading)
                        Slider(value: $imageQuality, in: 0.1...1.0, step: 0.05) { editing in
                            if !editing { saveAndRefresh() }
                        }
                        .frame(width: 105)
                    }
                }

                Spacer()
            }
        }
    }

    private var filtersTab: some View {
        VStack(alignment: .leading, spacing: 10) {
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                GridRow {
                    Text("排除标签")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 52, alignment: .leading)
                    TextField("逗号分隔，例如 wip, draft", text: $excludeTagsText)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { saveAndRefresh() }
                    Text("必含标签")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 52, alignment: .leading)
                        .padding(.leading, 6)
                    TextField("逗号分隔，需全部包含", text: $includeTagsText)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { saveAndRefresh() }
                }
                GridRow {
                    Text("排除格式")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 52, alignment: .leading)
                    TextField("逗号分隔，例如 psd, tiff", text: $excludeFormatsText)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { saveAndRefresh() }
                    Text("仅含格式")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 52, alignment: .leading)
                        .padding(.leading, 6)
                    TextField("逗号分隔，例如 png, svg", text: $includeFormatsText)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { saveAndRefresh() }
                }
            }

            HStack(spacing: 8) {
                Text("媒体类型")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(width: 52, alignment: .leading)
                HStack(spacing: 6) {
                    ForEach(AssetMediaKind.allCases, id: \.self) { kind in
                        let selected = mediaKinds.contains(kind)
                        Button {
                            if selected { mediaKinds.remove(kind) } else { mediaKinds.insert(kind) }
                            saveAndRefresh()
                        } label: {
                            Text(kind.syncLabel)
                                .font(.caption.weight(selected ? .medium : .regular))
                                .foregroundStyle(selected ? Color.accentColor : .primary)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(
                                    selected ? Color.accentColor.opacity(0.14) : chipFill,
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .strokeBorder(selected ? Color.accentColor.opacity(0.45) : cardBorder, lineWidth: 1)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }

                Spacer()

                Toggle("仅收藏", isOn: Binding(get: { favoritesOnly }, set: {
                    favoritesOnly = $0
                    saveAndRefresh()
                }))
                .toggleStyle(.checkbox)

                HStack(spacing: 6) {
                    Text("最低评分")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Picker("最低评分", selection: Binding(get: { minRating }, set: {
                        minRating = $0
                        saveAndRefresh()
                    })) {
                        Text("不限").tag(0)
                        ForEach(1...5, id: \.self) { score in
                            Text("\(score) 星及以上").tag(score)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 102)
                }
            }
        }
    }

    // MARK: - Warning Banner

    private func warningBanner(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .font(.callout)
            Text(text)
                .font(.callout)
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.orange.opacity(0.3), lineWidth: 1))
    }

    // MARK: - Preview / Result Card

    private var previewOrResultCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let preview {
                previewHeader(preview)
                Divider()
                if displayedEntries.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: "tray")
                            .font(.title2)
                            .foregroundStyle(.tertiary)
                        Text("当前规则下没有匹配的素材。")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(displayedEntries.enumerated()), id: \.element.id) { index, entry in
                                if index > 0 {
                                    Divider().padding(.leading, 14)
                                }
                                entryRow(entry, root: preview.request.destination)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 10)
                            }
                        }
                    }
                }
            } else if let result {
                resultView(result)
            } else if !initialLoadComplete || busy {
                VStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.regular)
                    Text("正在检查素材与工程文件…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "folder.badge.plus")
                        .font(.system(size: 28))
                        .foregroundStyle(.tertiary)
                    Text("选择工程目录后查看同步差异")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Button("选择目标目录…", action: chooseDestination)
                        .controlSize(.regular)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(cardFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(cardBorder, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func previewHeader(_ preview: ProjectSyncPreview) -> some View {
        let counts = Dictionary(grouping: preview.entries, by: \.status).mapValues(\.count)
        let eligible = Set(preview.entries.lazy.filter(\.canOverwrite).map(\.id))

        return HStack(spacing: 8) {
            HStack(spacing: 6) {
                ForEach(ProjectSyncPreview.Status.allCases, id: \.self) { status in
                    let count = counts[status, default: 0]
                    HStack(spacing: 4) {
                        Circle()
                            .fill(count > 0 ? status.accentColor : Color.secondary.opacity(0.35))
                            .frame(width: 6, height: 6)
                        Text("\(status.label) \(count)")
                            .font(.caption.monospacedDigit().weight(count > 0 ? .medium : .regular))
                            .foregroundStyle(count > 0 ? .primary : .secondary)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        count > 0 ? status.accentColor.opacity(0.11) : chipFill,
                        in: Capsule()
                    )
                }
            }

            Spacer()

            if busy {
                ProgressView()
                    .controlSize(.small)
            }

            if eligible.count >= 2 {
                let allSelected = overwritten == eligible
                Button(allSelected ? "取消全部覆盖" : "勾选全部可覆盖项") {
                    overwritten = allSelected ? [] : eligible
                }
                .controlSize(.small)
                .disabled(busy)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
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
                    Text(entry.name)
                        .font(.callout.weight(.medium))
                    Text(entry.status.label)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(entry.status.accentColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(entry.status.accentColor.opacity(0.12), in: Capsule())
                    if let variant = entry.variant {
                        Text(variant)
                            .font(.caption2.monospaced())
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Color.accentColor.opacity(0.14), in: Capsule())
                    }
                    if let mode = entry.deliveryMode, mode != .original {
                        Text(mode == .transformed ? "转换" : "透传")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(chipFill, in: Capsule())
                    }
                }
                Text(path)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .help(path)
                if !metaParts.isEmpty {
                    Text(metaParts.joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
                if let detail = entry.detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(entry.status == .conflict ? Color.orange : Color.secondary)
                }
            }
            Spacer()
            if entry.canOverwrite {
                Toggle("覆盖工程文件", isOn: Binding(get: { overwritten.contains(entry.id) }, set: { selected in
                    if selected { overwritten.insert(entry.id) } else { overwritten.remove(entry.id) }
                }))
                .toggleStyle(.checkbox)
                .controlSize(.small)
                .disabled(busy)
            }
        }
    }

    private func resultView(_ result: IncrementalProjectSyncResult) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 8) {
                    Image(systemName: result.problems.isEmpty ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(result.problems.isEmpty ? .green : .orange)
                    Text("同步完成")
                        .font(.headline)
                }

                Text("新增 \(result.added) 项 · 更新 \(result.updated) 项 · 未变化 \(result.unchanged) 项 · 跳过 \(result.skipped) 项 · 已移出范围 \(result.removed) 项")
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)

                if let path = result.manifestPath {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("已生成资源清单")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Label(path, systemImage: "doc.text")
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(chipFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                }

                if !result.problems.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(result.problems.enumerated()), id: \.offset) { _, problem in
                            Label(problem, systemImage: "exclamationmark.triangle")
                                .font(.callout)
                                .foregroundStyle(.orange)
                                .textSelection(.enabled)
                        }
                    }
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Footer

    private var footerBar: some View {
        HStack(spacing: 10) {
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
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(preview == nil || busy)
            }
        }
    }

    // MARK: - Actions & Loading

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

    private func applyTargetFields(_ target: ProjectSyncTarget) {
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
    }

    private func selectTarget(_ target: ProjectSyncTarget, autoPreview: Bool) {
        applyTargetFields(target)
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

    private func performInitialLoad() async {
        let draft = draft
        message = nil
        do {
            let outcome: (targets: [ProjectSyncTarget], chosen: ProjectSyncTarget?, preview: ProjectSyncPreview?) =
                try await Task.detached(priority: .userInitiated) {
                    let loaded = try LibraryStore.projectSyncTargets(
                        projectId: draft.projectId,
                        categoryId: draft.categoryId,
                        in: draft.index
                    )
                    let chosen = draft.initialTargetID.flatMap { id in loaded.first(where: { $0.id == id }) }
                        ?? loaded.first
                    let checked: ProjectSyncPreview?
                    if let chosen {
                        checked = try LibraryStore.previewProjectSync(chosen.request(), in: draft.index)
                    } else {
                        checked = nil
                    }
                    return (loaded, chosen, checked)
                }.value

            guard !Task.isCancelled else { return }
            if targets != outcome.targets {
                targets = outcome.targets
            }
            if let chosen = outcome.chosen, chosen != draft.initialTarget {
                applyTargetFields(chosen)
            }
            preview = outcome.preview
            if let checked = outcome.preview {
                destination = checked.request.destination
            }
            initialLoadComplete = true
        } catch {
            guard !Task.isCancelled else { return }
            initialLoadComplete = true
            message = error.localizedDescription
        }
    }

    private func saveAndRefresh() {
        guard let destination, !destination.isEmpty, !busy else { return }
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

    var accentColor: Color {
        switch self {
        case .added: .green
        case .updated: .blue
        case .unchanged: .secondary
        case .conflict: .orange
        case .removed: .red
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
