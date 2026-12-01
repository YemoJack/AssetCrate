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
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(AssetShortcut.orderKey) private var shortcutOrder = ""
    @State private var page = Page.library
    @State private var formatKind = AssetMediaKind.image
    @State private var draftExceptions: Set<String> = []
    @State private var projectToDelete: (project: LibraryProject, index: URL)?

    private static let formatsByKind = Dictionary(grouping: AssetMedia.formatLabels.sorted {
        $0.value.localizedStandardCompare($1.value) == .orderedAscending
    }) { AssetMediaKind(mimeType: $0.key) }

    private enum Page: String, CaseIterable, Identifiable {
        case library = "素材库"
        case appearance = "外观"
        case shortcuts = "详情栏"
        case formats = "格式设置"
        case archive = "归档项目"
        case about = "关于"

        var id: Self { self }

        var symbol: String {
            switch self {
            case .library: return "shippingbox"
            case .appearance: return "circle.lefthalf.filled"
            case .shortcuts: return "sidebar.trailing"
            case .formats: return "slider.horizontal.3"
            case .archive: return "archivebox"
            case .about: return "info.circle"
            }
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            navigation
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(page.rawValue)
                        .font(.title2.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    if workspace.loading {
                        ProgressView().controlSize(.small)
                            .accessibilityLabel("正在处理素材库")
                    }
                }
                .padding(.horizontal, 22)
                .padding(.top, 20)
                .padding(.bottom, 14)

                if page == .formats {
                    Picker("素材大类", selection: $formatKind) {
                        ForEach(AssetMediaKind.allCases, id: \.self) { kind in
                            Text(kind.label).tag(kind)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 22)
                    .padding(.bottom, 14)
                }

                ScrollView {
                    pageContent
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 22)
                        .padding(.bottom, 16)
                }
                .id(page)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: 720, height: 500)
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

    private var navigation: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("设置")
                .font(.headline)
                .padding(.horizontal, 10)
                .padding(.bottom, 8)
            ForEach(Page.allCases) { item in
                Button { page = item } label: {
                    SidebarRowChrome(title: item.rawValue, symbol: item.symbol, count: nil,
                                     selected: page == item, indent: 0, colorScheme: colorScheme)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(page == item ? .isSelected : [])
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.top, 22)
        .frame(width: 166)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .background(.regularMaterial)
    }

    @ViewBuilder
    private var pageContent: some View {
        switch page {
        case .appearance:
            GroupBox {
                HStack {
                    Text("显示模式")
                    Spacer(minLength: 12)
                    Picker("显示模式", selection: $appearance) {
                        ForEach(AppearancePreference.allCases) { choice in
                            Text(choice.title).tag(choice)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 248)
                }
                .padding(8)
            }
        case .library:
            if let library = workspace.snapshot {
                libraryPage(library)
            } else {
                Text("未打开素材库").foregroundStyle(.secondary)
            }
        case .shortcuts:
            shortcutSettings
        case .formats:
            formatPage(for: formatKind)
        case .archive:
            if let library = workspace.snapshot {
                archivePage(library)
            } else {
                Text("未打开素材库").foregroundStyle(.secondary)
            }
        case .about:
            aboutPage
        }
    }

    private var shortcutSettings: some View {
        let shortcuts = AssetShortcut.ordered(from: shortcutOrder)
        return VStack(alignment: .leading, spacing: 12) {
            Text("前 \(AssetShortcut.visibleCount) 个可用按钮常显，其余通过最右侧的「更多」展开。")
                .foregroundStyle(.secondary)
            GroupBox {
                VStack(spacing: 0) {
                    ForEach(Array(shortcuts.enumerated()), id: \.element) { offset, shortcut in
                        if offset > 0 { Divider() }
                        HStack(spacing: 10) {
                            Label(shortcut.title, systemImage: shortcut.icon)
                            Spacer()
                            moveShortcutButton(shortcut, up: true, disabled: offset == 0)
                            moveShortcutButton(shortcut, up: false, disabled: offset == shortcuts.count - 1)
                        }
                        .padding(.vertical, 6)
                    }
                }
                .padding(.horizontal, 8)
            }
            Button("恢复默认顺序") { shortcutOrder = "" }
                .disabled(shortcuts == AssetShortcut.allCases)
        }
    }

    private func moveShortcutButton(_ shortcut: AssetShortcut, up: Bool, disabled: Bool) -> some View {
        let title = up ? "上移" : "下移"
        return Button {
            var shortcuts = AssetShortcut.ordered(from: shortcutOrder)
            guard let offset = shortcuts.firstIndex(of: shortcut) else { return }
            let target = offset + (up ? -1 : 1)
            guard shortcuts.indices.contains(target) else { return }
            shortcuts.swapAt(offset, target)
            shortcutOrder = shortcuts.map(\.rawValue).joined(separator: ",")
        } label: {
            Image(systemName: up ? "arrow.up" : "arrow.down")
                .frame(width: 16)
        }
        .controlSize(.small)
        .disabled(disabled)
        .help(title)
        .accessibilityLabel("\(title)\(shortcut.title)")
        .accessibilityIdentifier("AssetCrate.Settings.Shortcut.\(shortcut.rawValue).\(up ? "up" : "down")")
    }

    private var aboutPage: some View {
        let bundle = Bundle.main
        let name = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "AssetCrate"
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        let versionText = version.map { value in
            if let build { return "版本 \(value)（构建号 \(build)）" }
            return "版本 \(value)"
        } ?? "开发构建"

        return GroupBox {
            HStack(spacing: 14) {
                if let icon = NSApp.applicationIconImage {
                    Image(nsImage: icon)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 56, height: 56)
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text(name).font(.headline)
                    Text(versionText)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                Spacer(minLength: 0)
            }
            .padding(8)
        }
    }

    @ViewBuilder
    private func formatPage(for kind: AssetMediaKind) -> some View {
        if let formats = Self.formatsByKind[kind] {
            let exceptions = formats.filter { format in
                draftExceptions.contains(format.key) || AssetOpenAction.allCases.contains {
                    workspace.openingPreference(for: format.key, action: $0) != nil
                }
            }
            let exceptionMimes = Set(exceptions.map(\.key))
            let availableFormats = formats.filter { !exceptionMimes.contains($0.key) }
            VStack(alignment: .leading, spacing: 12) {
                GroupBox("大类默认") {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(AssetOpenAction.allCases, id: \.self) { action in
                            openingPicker(action, automaticTitle: categoryDefaultTitle(for: formats.map(\.key), action: action),
                                          choices: AssetPreviewStrategy.choices(for: kind),
                                          selection: Binding(
                                            get: { workspace.categoryOpeningPreference(for: kind, action: action) },
                                            set: { workspace.setCategoryOpeningPreference($0, for: kind, action: action) }
                                          ))
                                .accessibilityIdentifier("AssetCrate.Opening.Category.\(action.rawValue)")
                        }
                    }
                    .padding(8)
                }

                GroupBox("格式例外") {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(exceptions, id: \.key) { format in
                            exceptionOptions(for: format, in: kind)
                            Divider()
                        }
                        HStack {
                            if exceptions.isEmpty {
                                Text("本类格式都沿用大类默认。")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Menu {
                                ForEach(availableFormats, id: \.key) { format in
                                    Button(format.value) { draftExceptions.insert(format.key) }
                                }
                            } label: {
                                Label("添加格式例外…", systemImage: "plus")
                            }
                            .disabled(availableFormats.isEmpty)
                        }
                    }
                    .padding(8)
                }
                Text("点击详情缩略图沿用双击设置。按 ⌘↩ 可直接交给默认应用。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func exceptionOptions(for format: (key: String, value: String), in kind: AssetMediaKind) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(format.value).font(.body.weight(.medium))
                Spacer()
                Button {
                    draftExceptions.remove(format.key)
                    workspace.removeOpeningExceptions(for: format.key)
                } label: {
                    Image(systemName: "minus.circle").foregroundStyle(.secondary)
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

    private func libraryPage(_ library: LibrarySnapshot) -> some View {
        let legacyCount = library.assets.filter { $0.storageMode == "legacy_external" }.count
        return GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                libraryPath("索引", path: library.indexURL.path)
                Divider()
                libraryPath("托管库", path: library.vaultURL.path)
                Divider()
                LabeledContent("旧外链", value: "\(legacyCount) 项")
                HStack {
                    Button("搬迁托管库…", action: workspace.relocateVault)
                    Button("迁入旧外链", action: workspace.migrateLegacyAssets)
                        .disabled(legacyCount == 0)
                    if library.hasPendingVaultMove {
                        Button("重试搬迁恢复", action: workspace.finishVaultMove)
                    }
                }
                .disabled(workspace.loading)
            }
            .padding(8)
        }
    }

    private func libraryPath(_ title: String, path: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
            Text(path)
                .font(.callout)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func archivePage(_ library: LibrarySnapshot) -> some View {
        let projects = library.projects.filter(\.archived)
        let projectsWithContents = Set(library.categories.map(\.projectID)).union(library.memberships.map(\.projectID))
        if projects.isEmpty {
            Text("暂无归档项目").foregroundStyle(.secondary)
        } else {
            LazyVStack(alignment: .leading, spacing: 10) {
                ForEach(projects) { project in
                    let hasContents = projectsWithContents.contains(project.id)
                    GroupBox {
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
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                    }
                }
            }
            .disabled(workspace.loading)
        }
    }
}
