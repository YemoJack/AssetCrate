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
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var page = Page.library
    @State private var projectToDelete: LibraryProject?

    private enum Page: String, CaseIterable, Identifiable {
        case library = "素材库"
        case appearance = "外观"
        case archive = "归档项目"

        var id: Self { self }

        var symbol: String {
            switch self {
            case .library: return "shippingbox"
            case .appearance: return "circle.lefthalf.filled"
            case .archive: return "archivebox"
            }
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            navigation
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                Text(page.rawValue)
                    .font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                    .padding(.horizontal, 22)
                    .padding(.top, 20)
                    .padding(.bottom, 14)

                ScrollView {
                    pageContent
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 22)
                        .padding(.bottom, 16)
                }
                .id(page)

                Divider()
                HStack {
                    if workspace.loading {
                        ProgressView().controlSize(.small)
                            .accessibilityLabel("正在处理素材库")
                    }
                    Spacer()
                    Button("完成") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
                .padding(.horizontal, 22)
                .padding(.vertical, 14)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: 680, height: 420)
        .alert("删除归档项目", isPresented: Binding(
            get: { projectToDelete != nil },
            set: { if !$0 { projectToDelete = nil } }
        ), presenting: projectToDelete) { project in
            Button("删除项目", role: .destructive) { workspace.deleteArchivedProject(project) }
            Button("取消", role: .cancel) {}
        } message: { project in
            Text("将删除「\(project.name)」及其分类，并将只属于该项目的素材原文件移到废纸篓。仍属于其他项目的素材会保留。")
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
        case .archive:
            if let library = workspace.snapshot {
                archivePage(library.projects.filter(\.archived))
            } else {
                Text("未打开素材库").foregroundStyle(.secondary)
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
    private func archivePage(_ projects: [LibraryProject]) -> some View {
        if projects.isEmpty {
            Text("暂无归档项目").foregroundStyle(.secondary)
        } else {
            LazyVStack(alignment: .leading, spacing: 10) {
                ForEach(projects) { project in
                    GroupBox {
                        HStack {
                            Text(project.name).lineLimit(1)
                            Spacer()
                            Button("恢复") {
                                workspace.change(.archive(project: project.id, archived: false))
                            }
                            .accessibilityLabel("恢复归档项目 \(project.name)")
                            Button("删除…", role: .destructive) { projectToDelete = project }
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
