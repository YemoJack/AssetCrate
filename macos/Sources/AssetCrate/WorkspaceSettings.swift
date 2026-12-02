import AppKit
import AssetCrateCore
import SwiftUI

enum AppearancePreference: String, CaseIterable, Identifiable {
    case system, light, dark

    var id: Self { self }

    var title: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }

    var appKitAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}

struct WorkspaceSettings: View {
    @ObservedObject var workspace: Workspace
    @Binding var appearance: AppearancePreference
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(AssetShortcut.orderKey) private var shortcutOrder = ""
    @AppStorage("lastSettingsTab") private var page = Page.general
    @GestureState private var shortcutDrag: ShortcutDrag?
    @State private var formatKind = AssetMediaKind.image
    @State private var draftExceptions: Set<String> = []
    @State private var projectToDelete: (project: LibraryProject, index: URL)?

    private static let formatsByKind = Dictionary(grouping: AssetMedia.formatLabels.sorted {
        $0.value.localizedStandardCompare($1.value) == .orderedAscending
    }) { AssetMediaKind(mimeType: $0.key) }

    private enum Page: String, CaseIterable, Identifiable {
        case general = "通用"
        case library = "素材库"
        case shortcuts = "详情栏"
        case formats = "格式设置"
        case archive = "归档项目"

        var id: Self { self }

        var symbol: String {
            switch self {
            case .general: return "gearshape"
            case .library: return "shippingbox"
            case .shortcuts: return "sidebar.trailing"
            case .formats: return "slider.horizontal.3"
            case .archive: return "archivebox"
            }
        }
    }

    var body: some View {
        TabView(selection: $page) {
            generalTab
                .tabItem { Label(Page.general.rawValue, systemImage: Page.general.symbol) }
                .tag(Page.general)

            libraryTab
                .tabItem { Label(Page.library.rawValue, systemImage: Page.library.symbol) }
                .tag(Page.library)

            shortcutsTab
                .tabItem { Label(Page.shortcuts.rawValue, systemImage: Page.shortcuts.symbol) }
                .tag(Page.shortcuts)

            formatsTab
                .tabItem { Label(Page.formats.rawValue, systemImage: Page.formats.symbol) }
                .tag(Page.formats)

            archiveTab
                .tabItem { Label(Page.archive.rawValue, systemImage: Page.archive.symbol) }
                .tag(Page.archive)
        }
        .frame(width: 600, height: 480)
        .overlay(alignment: .bottomTrailing) {
            if workspace.loading {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("正在处理素材库…")
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(.regularMaterial, in: Capsule())
                .padding(14)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("正在处理素材库")
            }
        }
        .alert("删除归档项目", isPresented: Binding(
            get: { projectToDelete != nil },
            set: { if !$0 { projectToDelete = nil } }
        ), presenting: projectToDelete) { deletion in
            Button("删除项目", role: .destructive) {
                guard workspace.snapshot?.indexURL == deletion.index else { return }
                workspace.deleteArchivedProject(deletion.project)
            }
            Button("取消", role: .cancel) {}
        } message: { deletion in
            Text("将删除「\(deletion.project.name)」及其分类，并将只属于该项目的素材原文件移到废纸篓。这些素材的版本历史也会移除。仍属于其他项目的素材会保留。")
        }
    }

    // MARK: - 通用（外观 + 关于）

    private var generalTab: some View {
        let bundle = Bundle.main
        let name = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "AssetCrate"
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        let versionText = version.map { value in
            if let build { return "版本 \(value)（构建号 \(build)）" }
            return "版本 \(value)"
        } ?? "开发构建"

        return Form {
            Section("外观") {
                Picker("显示模式", selection: $appearance) {
                    ForEach(AppearancePreference.allCases) { choice in
                        Text(choice.title).tag(choice)
                    }
                }
                .pickerStyle(.segmented)
            }

            Section("关于") {
                HStack(spacing: 14) {
                    if let icon = NSApp.applicationIconImage {
                        Image(nsImage: icon)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 52, height: 52)
                            .accessibilityHidden(true)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(name).font(.headline)
                        Text(versionText)
                            .font(DesignTokens.Typography.callout)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        Text("面向开发者的本机 macOS 素材管理与工程交付工作台")
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(.tertiary)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 4)
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - 素材库

    @ViewBuilder
    private var libraryTab: some View {
        if let library = workspace.snapshot {
            let legacyCount = library.assets.filter { $0.storageMode == "legacy_external" }.count
            Form {
                Section("存储位置") {
                    libraryPath("索引", path: library.indexURL.path)
                    libraryPath("托管库", path: library.vaultURL.path)
                    LabeledContent("旧外链", value: "\(legacyCount) 项")
                    HStack(spacing: 10) {
                        Button("搬迁托管库…", action: workspace.relocateVault)
                        Button("迁入旧外链", action: workspace.migrateLegacyAssets)
                            .disabled(legacyCount == 0)
                        if library.hasPendingVaultMove {
                            Button("重试搬迁恢复", action: workspace.finishVaultMove)
                        }
                    }
                    .disabled(workspace.loading)
                }

                LibraryVersionStorageSection(index: library.indexURL, loading: workspace.loading)
            }
            .formStyle(.grouped)
        } else {
            ContentUnavailableView("未打开素材库", systemImage: "shippingbox",
                                   description: Text("请先在主窗口打开或新建一个素材库索引。"))
        }
    }

    private func libraryPath(_ title: String, path: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
            Text(path)
                .font(DesignTokens.Typography.callout)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - 详情栏快捷按钮排序

    private struct ShortcutDrag {
        let shortcut: AssetShortcut
        let offset: CGFloat
    }

    private static let shortcutRowHeight: CGFloat = 36

    private var shortcutsTab: some View {
        let shortcuts = AssetShortcut.ordered(from: shortcutOrder)
        let displayed = shortcutDrag.map { reorderedShortcuts(shortcuts, moving: $0.shortcut, distance: $0.offset) } ?? shortcuts
        return Form {
            Section {
                VStack(spacing: 0) {
                    ForEach(Array(shortcuts.enumerated()), id: \.element) { index, shortcut in
                        let dragging = shortcutDrag?.shortcut == shortcut
                        let position = displayed.firstIndex(of: shortcut) ?? index
                        let offset = CGFloat(position - index) * Self.shortcutRowHeight
                        shortcutRow(shortcut, index: index, count: shortcuts.count, dragging: dragging)
                            .offset(y: dragging ? restrainedOffset(from: index, count: shortcuts.count) : offset)
                            .animation(dragging || reduceMotion ? nil : .easeInOut(duration: 0.16), value: position)
                            .zIndex(dragging ? 1 : 0)
                    }
                }
            } header: {
                Text("按钮顺序")
            } footer: {
                HStack {
                    Text("按住按钮名称并拖动。前 \(AssetShortcut.visibleCount) 个可用按钮常显，其余通过「更多」展开。")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("恢复默认顺序") { shortcutOrder = "" }
                        .disabled(shortcuts == AssetShortcut.allCases || shortcutDrag != nil)
                }
                .padding(.top, 4)
            }
        }
        .formStyle(.grouped)
    }

    private func shortcutRow(_ shortcut: AssetShortcut, index: Int, count: Int, dragging: Bool) -> some View {
        HStack(spacing: 10) {
            Label(shortcut.title, systemImage: shortcut.icon)
            Spacer()
            Image(systemName: "line.3.horizontal")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 8)
        .frame(height: Self.shortcutRowHeight)
        .background {
            if dragging {
                RoundedRectangle(cornerRadius: DesignTokens.Metrics.compactCornerRadius, style: .continuous)
                    .fill(.regularMaterial)
                    .overlay(
                        RoundedRectangle(cornerRadius: DesignTokens.Metrics.compactCornerRadius, style: .continuous)
                            .strokeBorder(Color.accentColor.opacity(0.55))
                    )
                    .shadow(color: .black.opacity(0.16), radius: 5, y: 2)
            }
        }
        .overlay(alignment: .bottom) {
            if index < count - 1, !dragging { Divider() }
        }
        .modifier(ControlFeedback())
        .highPriorityGesture(
            LongPressGesture(minimumDuration: 0.2)
                .sequenced(before: DragGesture(minimumDistance: 0, coordinateSpace: .global))
                .updating($shortcutDrag) { phase, state, _ in
                    switch phase {
                    case .first(true): state = ShortcutDrag(shortcut: shortcut, offset: 0)
                    case .second(true, let drag):
                        state = ShortcutDrag(shortcut: shortcut, offset: drag?.translation.height ?? 0)
                    default: break
                    }
                }
                .onEnded { phase in
                    if case .second(true, let drag?) = phase {
                        moveShortcut(shortcut, distance: drag.translation.height)
                    }
                }
        )
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("AssetCrate.Settings.Shortcut.\(shortcut.rawValue)")
        .accessibilityAction(named: Text("上移")) {
            moveShortcut(shortcut, distance: -Self.shortcutRowHeight)
        }
        .accessibilityAction(named: Text("下移")) {
            moveShortcut(shortcut, distance: Self.shortcutRowHeight)
        }
    }

    private func restrainedOffset(from index: Int, count: Int) -> CGFloat {
        let offset = shortcutDrag?.offset ?? 0
        return min(max(offset, -CGFloat(index) * Self.shortcutRowHeight),
                   CGFloat(count - index - 1) * Self.shortcutRowHeight)
    }

    private func reorderedShortcuts(_ shortcuts: [AssetShortcut], moving shortcut: AssetShortcut,
                                    distance: CGFloat) -> [AssetShortcut] {
        guard let source = shortcuts.firstIndex(of: shortcut) else { return shortcuts }
        let target = min(max(0, source + Int((distance / Self.shortcutRowHeight).rounded())), shortcuts.count - 1)
        guard target != source else { return shortcuts }
        var result = shortcuts
        result.remove(at: source)
        result.insert(shortcut, at: target)
        return result
    }

    private func moveShortcut(_ shortcut: AssetShortcut, distance: CGFloat) {
        let shortcuts = AssetShortcut.ordered(from: shortcutOrder)
        let reordered = reorderedShortcuts(shortcuts, moving: shortcut, distance: distance)
        guard reordered != shortcuts else { return }
        shortcutOrder = reordered.map(\.rawValue).joined(separator: ",")
    }

    // MARK: - 格式设置

    private var formatsTab: some View {
        VStack(spacing: 0) {
            Picker("素材大类", selection: $formatKind) {
                ForEach(AssetMediaKind.allCases, id: \.self) { kind in
                    Text(kind.label).tag(kind)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .padding(.horizontal, 20)
            .padding(.top, 14)
            .padding(.bottom, 6)

            if let formats = Self.formatsByKind[formatKind] {
                let exceptions = formats.filter { format in
                    draftExceptions.contains(format.key) || AssetOpenAction.allCases.contains {
                        workspace.openingPreference(for: format.key, action: $0) != nil
                    }
                }
                let exceptionMimes = Set(exceptions.map(\.key))
                let availableFormats = formats.filter { !exceptionMimes.contains($0.key) }

                Form {
                    Section("大类默认") {
                        ForEach(AssetOpenAction.allCases, id: \.self) { action in
                            openingPicker(action, automaticTitle: categoryDefaultTitle(for: formats.map(\.key), action: action),
                                          choices: AssetPreviewStrategy.choices(for: formatKind),
                                          selection: Binding(
                                            get: { workspace.categoryOpeningPreference(for: formatKind, action: action) },
                                            set: { workspace.setCategoryOpeningPreference($0, for: formatKind, action: action) }
                                          ))
                                .accessibilityIdentifier("AssetCrate.Opening.Category.\(action.rawValue)")
                        }
                    }

                    Section {
                        if exceptions.isEmpty {
                            Text("本类格式都沿用大类默认。")
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(exceptions, id: \.key) { format in
                                exceptionOptions(for: format, in: formatKind)
                            }
                        }
                        HStack {
                            Spacer()
                            Menu {
                                ForEach(availableFormats, id: \.key) { format in
                                    Button(format.value) { draftExceptions.insert(format.key) }
                                }
                            } label: {
                                Label("添加格式例外…", systemImage: "plus")
                            }
                            .fixedSize()
                            .disabled(availableFormats.isEmpty)
                        }
                    } header: {
                        Text("格式例外")
                    } footer: {
                        Text("点击详情缩略图沿用双击设置。按 ⌘↩ 可直接交给默认应用。")
                            .foregroundStyle(.secondary)
                    }
                }
                .formStyle(.grouped)
            }
        }
    }

    private func exceptionOptions(for format: (key: String, value: String), in kind: AssetMediaKind) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(format.value).font(DesignTokens.Typography.bodyMedium)
                Spacer()
                Button {
                    draftExceptions.remove(format.key)
                    workspace.removeOpeningExceptions(for: format.key)
                } label: {
                    Image(systemName: "minus.circle")
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help("移除格式例外")
                .accessibilityLabel("移除 \(format.value) 例外")
            }
            ForEach(AssetOpenAction.allCases, id: \.self) { action in
                openingPicker(action, automaticTitle: inheritedTitle(for: format.key, in: kind, action: action),
                              choices: AssetPreviewStrategy.choices(for: format.key), selection: Binding(
                                get: { workspace.openingPreference(for: format.key, action: action) },
                                set: { choice in
                                    workspace.setOpeningPreference(choice, for: format.key, action: action)
                                    if choice != nil { draftExceptions.remove(format.key) }
                                }
                              ))
                    .accessibilityIdentifier("AssetCrate.Opening.Exception.\(format.key).\(action.rawValue)")
            }
        }
        .padding(.vertical, 4)
    }

    private func categoryDefaultTitle(for mimes: [String], action: AssetOpenAction) -> String {
        let strategies = Set(mimes.map { action.strategy(in: AssetMedia.previewPolicy(for: $0)) })
        if !mimes.contains("image/tiff"), strategies.count == 1, let strategy = strategies.first {
            return "内置规则（\(strategy.title)）"
        }
        return "内置规则（按格式）"
    }

    private func inheritedTitle(for mime: String, in kind: AssetMediaKind, action: AssetOpenAction) -> String {
        if let choice = workspace.categoryOpeningPreference(for: kind, action: action) {
            return "沿用大类（\(choice.title)）"
        }
        let defaultTitle = mime == "image/tiff" ? "按页数" : action.strategy(in: AssetMedia.previewPolicy(for: mime)).title
        return "沿用内置规则（\(defaultTitle)）"
    }

    private func openingPicker(_ action: AssetOpenAction, automaticTitle: String, choices: [AssetPreviewStrategy],
                               selection: Binding<AssetPreviewStrategy?>) -> some View {
        Picker(action.title, selection: selection) {
            Text(automaticTitle).tag(nil as AssetPreviewStrategy?)
            ForEach(choices, id: \.self) { choice in
                Text(choice.title).tag(Optional(choice))
            }
        }
    }

    // MARK: - 归档项目

    @ViewBuilder
    private var archiveTab: some View {
        if let library = workspace.snapshot {
            let projects = library.projects.filter(\.archived)
            let projectsWithContents = Set(library.categories.map(\.projectID)).union(library.memberships.map(\.projectID))
            if projects.isEmpty {
                ContentUnavailableView("暂无归档项目", systemImage: "archivebox",
                                       description: Text("从侧栏右键菜单归档的项目会显示在这里，可随时恢复或彻底删除。"))
            } else {
                Form {
                    Section("已归档项目（\(projects.count)）") {
                        ForEach(projects) { project in
                            let hasContents = projectsWithContents.contains(project.id)
                            HStack {
                                Text(project.name).lineLimit(1)
                                Spacer()
                                Button("恢复") {
                                    workspace.change(.archive(project: project.id, archived: false), fromSettings: true)
                                }
                                .accessibilityLabel("恢复归档项目 \(project.name)")
                                Button(hasContents ? "删除…" : "删除", role: .destructive) {
                                    if hasContents {
                                        projectToDelete = (project, library.indexURL)
                                    } else {
                                        workspace.deleteArchivedProject(project, onlyIfEmpty: true)
                                    }
                                }
                                .accessibilityLabel("删除归档项目 \(project.name)")
                            }
                        }
                    }
                    .disabled(workspace.loading)
                }
                .formStyle(.grouped)
            }
        } else {
            ContentUnavailableView("未打开素材库", systemImage: "archivebox",
                                   description: Text("请先在主窗口打开或新建一个素材库索引。"))
        }
    }
}

private struct LibraryVersionStorageSection: View {
    let index: URL
    let loading: Bool

    @State private var summary: VersionStorageSummary?
    @State private var errorMessage: String?
    @State private var showCleanup = false
    @State private var reloadToken = 0

    private struct LoadKey: Equatable {
        let index: URL
        let loading: Bool
        let reloadToken: Int
    }

    var body: some View {
        Section("版本历史空间") {
            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle")
                    .font(DesignTokens.Typography.callout)
                    .foregroundStyle(.orange)
            } else if let summary {
                LabeledContent("已建版本素材", value: "\(summary.versionedAssets) 项（共 \(summary.totalVersions) 条版本记录）")
                    .monospacedDigit()
                LabeledContent("去重快照总占用",
                               value: ByteCountFormatter.string(fromByteCount: summary.totalBytes, countStyle: .file))
                    .monospacedDigit()
                LabeledContent("历史版本可回收",
                               value: ByteCountFormatter.string(fromByteCount: summary.reclaimableBytes, countStyle: .file))
                    .monospacedDigit()
                HStack {
                    Button("清理历史版本…") { showCleanup = true }
                        .disabled(loading || summary.historyVersions == 0)
                    Spacer()
                }
            } else {
                ProgressView("正在统计版本历史空间…")
            }
        }
        .task(id: LoadKey(index: index, loading: loading, reloadToken: reloadToken)) {
            guard !loading else { return }
            let targetIndex = index
            let result = await Task.detached(priority: .utility) {
                Result { try LibraryStore.versionStorageSummary(in: targetIndex) }
            }.value
            guard !Task.isCancelled else { return }
            switch result {
            case .success(let value):
                summary = value
                errorMessage = nil
            case .failure(let error):
                errorMessage = error.localizedDescription
            }
        }
        .sheet(isPresented: $showCleanup) {
            VersionCleanupSheet(index: index, assetID: nil, title: "整个素材库") {
                reloadToken += 1
            }
        }
    }
}
