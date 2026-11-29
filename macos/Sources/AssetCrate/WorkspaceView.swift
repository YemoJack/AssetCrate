import AppKit
import AssetCrateCore
import SwiftUI

struct WorkspaceView: View {
    @ObservedObject var workspace: Workspace
    @State private var mode: GridMode = .grid
    @State private var zoom: CGFloat = 185
    @State private var preview: LibraryAsset?
    @State private var projectDraft: ProjectDraft?
    @State private var assignment: AssignmentDraft?
    @State private var showsInspector = true
    @State private var review: AssetReview?
    @State private var format: String?
    @State private var tag: String?
    @State private var rating = 0
    @State private var favoritesOnly = false
    @State private var sorting = AssetSort.recent
    @State private var showsSettings = false
    @State private var fileDropTarget = false
    @FocusState private var searching: Bool

    var body: some View {
        let assets = sorting.order(workspace.matchingAssets.filter { asset in
            (review == nil || asset.reviewStatus == review?.rawValue)
                && (format == nil || asset.mimeType == format)
                && (tag == nil || asset.tags.contains(tag ?? ""))
                && asset.rating >= rating && (!favoritesOnly || asset.favorite)
        })
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 175, ideal: 220)
        } detail: {
            HSplitView {
                canvas(assets)
                    .frame(minWidth: 380, idealWidth: 900, maxWidth: .infinity, maxHeight: .infinity)
                    .layoutPriority(1)
                if showsInspector {
                    detail(assets)
                        .frame(minWidth: 240, idealWidth: 300, maxWidth: 380, maxHeight: .infinity)
                }
            }
        }
        .navigationSplitViewStyle(.balanced)
        .onChange(of: workspace.scope) { workspace.selection.removeAll() }
        .toolbar {
            ToolbarItem(placement: .automatic) {
                Button(action: workspace.chooseIndex) {
                    Label("打开素材库索引", systemImage: "folder")
                }
                .disabled(workspace.loading)
            }
            ToolbarItem(placement: .primaryAction) {
                Button { showsSettings = true } label: {
                    Label("素材库设置", systemImage: "gearshape")
                }
                .keyboardShortcut(",")
                .disabled(workspace.snapshot == nil)
            }
            ToolbarItem(placement: .primaryAction) {
                Button { showsInspector.toggle() } label: {
                    Label(showsInspector ? "隐藏详情" : "显示详情", systemImage: "sidebar.trailing")
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button("复制导入…") { workspace.chooseImport(.copy) }
                    Button("移入托管库…") { workspace.chooseImport(.move) }
                } label: {
                    Label("导入", systemImage: "square.and.arrow.down")
                }
                .disabled(workspace.snapshot == nil || workspace.loading)
            }
        }
        .sheet(item: $preview) { asset in
            if let snapshot = workspace.snapshot {
                if asset.mediaKind == .image {
                    AssetPreview(snapshot: snapshot, placeholder: asset, assets: assets.filter { $0.mediaKind == .image },
                                 loader: workspace.loader)
                } else {
                    MediaPreview(snapshot: snapshot, asset: asset, loader: workspace.loader)
                }
            }
        }
        .sheet(item: $projectDraft) { draft in
            if let snapshot = workspace.snapshot {
                ProjectEditor(draft: draft, snapshot: snapshot) { workspace.change($0, navigate: true) }
            }
        }
        .sheet(item: $assignment) { draft in
            if let snapshot = workspace.snapshot {
                ProjectAssignment(draft: draft, snapshot: snapshot) { ids, targets in
                    workspace.change(.assign(assets: ids, to: targets))
                }
            }
        }
        .sheet(isPresented: $showsSettings) {
            LibrarySettings(workspace: workspace)
                .alert(item: feedbackBinding(settings: true), content: alert)
        }
        .alert(item: feedbackBinding(settings: false), content: alert)
    }

    private func feedbackBinding(settings: Bool) -> Binding<Workspace.Feedback?> {
        Binding(get: { showsSettings == settings ? workspace.feedback : nil }, set: { workspace.feedback = $0 })
    }

    private func alert(_ feedback: Workspace.Feedback) -> Alert {
        if let folder = feedback.reveal {
            return Alert(title: Text(feedback.title), message: Text(feedback.message),
                         primaryButton: .default(Text("打开导出文件夹")) { NSWorkspace.shared.open(folder) },
                         secondaryButton: .cancel(Text("好")))
        }
        return Alert(title: Text(feedback.title), message: Text(feedback.message), dismissButton: .default(Text("好")))
    }

    private var sidebar: some View {
        List(selection: Binding<LibraryScope?>(
            get: { workspace.scope },
            set: { if let scope = $0 { workspace.scope = scope } }
        )) {
            Section("素材库") {
                Label("全部素材", systemImage: "photo.on.rectangle").tag(LibraryScope.all)
                Label("未归类", systemImage: "tray").tag(LibraryScope.unassigned)
                Label("共享素材", systemImage: "person.2").tag(LibraryScope.shared)
                Label("我的收藏", systemImage: "star").tag(LibraryScope.favorites)
            }
            if let snapshot = workspace.snapshot {
                let active = snapshot.projects.filter { !$0.archived }
                let archived = snapshot.projects.filter(\.archived)
                if !active.isEmpty { projectSection("项目", projects: active, snapshot: snapshot) }
                if !archived.isEmpty { projectSection("已归档项目", projects: archived, snapshot: snapshot) }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom) {
            if let snapshot = workspace.snapshot {
                HStack {
                    Button { projectDraft = .newProject } label: {
                        Image(systemName: "plus")
                    }
                    .buttonStyle(.borderless)
                    .disabled(workspace.loading)
                    .accessibilityLabel("新建项目")
                    .help("新建项目")
                    if workspace.loading { ProgressView().controlSize(.small) }
                    Spacer()
                    Button {
                        NSWorkspace.shared.open(snapshot.vaultURL)
                    } label: {
                        Image(systemName: "folder")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("打开托管库文件夹")
                    .help("打开托管库文件夹")
                }
                .padding(12)
            }
        }
    }

    private func projectSection(_ title: String, projects: [LibraryProject], snapshot: LibrarySnapshot) -> some View {
        let categoriesByProject = Dictionary(grouping: snapshot.categories, by: \.projectID)
        return Section(title) {
            ForEach(projects) { project in
                let categoriesByParent = Dictionary(grouping: categoriesByProject[project.id] ?? [], by: \.parentID)
                DisclosureGroup {
                    NavigationAssetTarget(title: "项目内未分类", symbol: "tray", acceptsDrop: !project.archived,
                                          onDrop: { receive($0, into: ProjectPlacement(project.id)) }) {
                        targetActions(.uncategorized(project.id), archived: project.archived)
                    }
                        .tag(LibraryScope.uncategorized(project.id))
                    CategoryRows(projectID: project.id, parent: nil, children: categoriesByParent,
                                 acceptsDrop: !project.archived, drop: { category, providers in
                        receive(providers, into: ProjectPlacement(project.id, category.id))
                    }) { category in
                        AnyView(categoryActions(category, archived: project.archived))
                    }
                } label: {
                    NavigationAssetTarget(title: project.name, symbol: "folder", acceptsDrop: !project.archived,
                                          onDrop: { receive($0, into: ProjectPlacement(project.id)) }) {
                        projectActions(project, snapshot: snapshot)
                    }
                }
                .tag(LibraryScope.project(project.id))
            }
        }
    }

    private func receive(_ references: [AssetDragReference], into placement: ProjectPlacement) -> Bool {
        guard let index = workspace.snapshot?.indexURL, !workspace.loading else { return false }
        let ids = Set(references.filter { $0.indexPath == index.path }.map(\.id))
        guard !ids.isEmpty else { return false }
        // Let AppKit finish the drag before the first-write confirmation opens.
        Task { workspace.change(.assign(assets: ids, to: [placement])) }
        return true
    }

    private func canvas(_ assets: [LibraryAsset]) -> some View {
        let selectedCount = assets.lazy.filter { workspace.selection.contains($0.id) }.count
        return VStack(spacing: 0) {
            HStack {
                Button { searching = true } label: { Image(systemName: "magnifyingglass") }
                    .buttonStyle(.borderless)
                    .keyboardShortcut("k")
                    .accessibilityLabel("聚焦素材搜索")
                TextField("搜索文件名、标签和备注", text: $workspace.query)
                    .textFieldStyle(.roundedBorder)
                    .focused($searching)
                filters
                if let project = workspace.scope.projectID,
                   workspace.snapshot?.projects.first(where: { $0.id == project })?.archived == false {
                    Button {
                        assignment = AssignmentDraft(assets: nil, target: placement(workspace.scope))
                    } label: { Label("从素材库添加", systemImage: "plus") }
                    .disabled(workspace.loading)
                }
                if mode == .grid {
                    Slider(value: $zoom, in: 105...310)
                        .frame(width: 90)
                        .accessibilityLabel("缩略图大小")
                }
                Picker("显示方式", selection: $mode) {
                    ForEach(GridMode.allCases) { mode in
                        Label(mode.title, systemImage: mode.symbol).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
            .padding(12)
            Divider()
            if let snapshot = workspace.snapshot, !assets.isEmpty {
                AssetCollection(snapshot: snapshot, assets: assets, loader: workspace.loader,
                                mode: mode, tileWidth: zoom, selection: $workspace.selection, onPreview: { preview = $0 },
                                onDelete: { workspace.delete(selectedIDs(assets)) },
                                onRating: { workspace.edit([.rating($0)], ids: selectedIDs(assets)) })
                    .overlay(alignment: .bottom) {
                        let ids = selectedIDs(assets)
                        if ids.count > 1 { bulkActions(ids).padding(9) }
                    }
                Divider()
                HStack {
                    Text("\(assets.count) 项")
                    Spacer()
                    if selectedCount > 0 { Text("已选 \(selectedCount) 项") }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .frame(height: 26)
            } else if workspace.loading {
                ProgressView("正在读取素材库")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if workspace.snapshot == nil {
                ContentUnavailableView {
                    Label("打开素材库", systemImage: "photo.on.rectangle")
                } description: {
                    Text("选择现有 AssetCrate 素材库的 SQLite 索引。")
                } actions: {
                    Button("打开索引…", action: workspace.chooseIndex)
                    Button("新建素材库…", action: workspace.createIndex)
                }
            } else {
                ContentUnavailableView {
                    Label("没有素材", systemImage: "magnifyingglass")
                } actions: {
                    if let place = placement(workspace.scope),
                       workspace.snapshot?.projects.first(where: { $0.id == place.projectID })?.archived == false {
                        Button("从素材库添加") { assignment = AssignmentDraft(assets: nil, target: place) }
                    }
                }
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard !workspace.loading, let snapshot = workspace.snapshot,
                  !urls.isEmpty, urls.allSatisfy(\.isFileURL),
                  !snapshot.projects.contains(where: { $0.id == workspace.scope.projectID && $0.archived }) else {
                return false
            }
            workspace.importFiles(urls, mode: .copy)
            return true
        } isTargeted: { fileDropTarget = $0 && workspace.snapshot != nil }
        .overlay {
            if fileDropTarget {
                RoundedRectangle(cornerRadius: 8).strokeBorder(Color.accentColor, lineWidth: 2)
                    .padding(3)
                    .allowsHitTesting(false)
            }
        }
    }

    private func detail(_ assets: [LibraryAsset]) -> some View {
        let selected = assets.first { workspace.selection.contains($0.id) }
        return Group {
            if let snapshot = workspace.snapshot, let asset = selected {
                AssetInspector(snapshot: snapshot, asset: asset, loader: workspace.loader, workspace: workspace,
                               onPreview: { preview = asset },
                               onAssign: { assignment = AssignmentDraft(assets: [asset.id], target: nil) })
                    .id(asset.id)
            } else {
                ContentUnavailableView("选择素材", systemImage: "info.circle")
            }
        }
    }
    private func selectedIDs(_ assets: [LibraryAsset]) -> Set<String> {
        workspace.selection.intersection(assets.lazy.map(\.id))
    }

    private var filters: some View {
        Menu {
            Picker("审核状态", selection: $review) {
                Text("全部").tag(AssetReview?.none)
                ForEach(AssetReview.allCases) { review in Text(review.label).tag(Optional(review)) }
            }
            Picker("格式", selection: $format) {
                Text("全部").tag(String?.none)
                ForEach(Set(workspace.matchingAssets.map(\.mimeType)).sorted(), id: \.self) { mime in
                    Text(AssetMedia.formatLabels[mime] ?? mime).tag(Optional(mime))
                }
            }
            Picker("标签", selection: $tag) {
                Text("全部").tag(String?.none)
                ForEach(Set(workspace.matchingAssets.flatMap(\.tags)).sorted(), id: \.self) { tag in
                    Text(tag).tag(Optional(tag))
                }
            }
            Picker("最低评分", selection: $rating) {
                Text("全部").tag(0)
                ForEach(1...5, id: \.self) { rating in Text("\(rating) 星").tag(rating) }
            }
            Toggle("仅收藏", isOn: $favoritesOnly)
            Picker("排序方式", selection: $sorting) {
                ForEach(AssetSort.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            Button("清除筛选") {
                review = nil
                format = nil
                tag = nil
                rating = 0
                favoritesOnly = false
            }
        } label: {
            Label("筛选与排序", systemImage: "line.3.horizontal.decrease.circle")
        }
        .fixedSize()
    }

    private func bulkActions(_ ids: Set<String>) -> some View {
        HStack {
            Text("已选 \(ids.count) 项").font(.caption)
            Button("归类") { assignment = AssignmentDraft(assets: ids, target: nil) }
            Menu("审核") {
                ForEach(AssetReview.allCases) { status in
                    Button(status.label) { workspace.edit([.review(status)], ids: ids) }
                }
            }
            Button("收藏") { workspace.edit([.favorite(true)], ids: ids) }
            if let project = workspace.scope.projectID,
               workspace.snapshot?.projects.first(where: { $0.id == project })?.archived == false {
                Button("解除当前项目归属") { workspace.change(.unassign(assets: ids, project: project)) }
            }
            Button("导出") { workspace.export(ids, scope: workspace.scope) }
            Button(role: .destructive) { workspace.delete(ids) } label: {
                Image(systemName: "trash")
            }
            .help("移到废纸篓")
            .accessibilityLabel("移到废纸篓")
            Button("取消选择") { workspace.selection.removeAll() }
        }
        .disabled(workspace.loading)
        .padding(9)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9))
        .shadow(radius: 4)
    }

    @ViewBuilder
    private func projectActions(_ project: LibraryProject, snapshot: LibrarySnapshot) -> some View {
        Button("重命名项目") { projectDraft = .rename(project) }
        Button(project.archived ? "恢复项目" : "归档项目") {
            workspace.change(.archive(project: project.id, archived: !project.archived))
        }
        if !project.archived { Button("新建分类") { projectDraft = .newCategory(project.id, nil) } }
        targetActions(.project(project.id), archived: project.archived)
        Divider()
        Button("删除项目…", role: .destructive) {
            let members = snapshot.memberships.filter { $0.projectID == project.id }.count
            let categories = snapshot.categories.filter { $0.projectID == project.id }.count
            if confirm("删除「\(project.name)」？", details: "将移除 \(categories) 个分类和 \(members) 项项目归属。素材仍保存在库中。") {
                workspace.change(.delete(project: project.id), navigate: workspace.scope.projectID == project.id)
            }
        }
    }

    @ViewBuilder
    private func categoryActions(_ category: LibraryCategory, archived: Bool) -> some View {
        if !archived {
            Button("编辑分类") { projectDraft = .editCategory(category) }
            Button("新建子分类") { projectDraft = .newCategory(category.projectID, category.id) }
        }
        targetActions(.category(category.projectID, category.id), archived: archived)
        if !archived {
            Divider()
            Button("删除分类…", role: .destructive) {
                if confirm("删除「\(category.name)」？", details: "子分类也会删除。受影响素材会归到项目内未分类。") {
                    workspace.change(.deleteCategory(project: category.projectID, category: category.id),
                                     navigate: workspace.scope == .category(category.projectID, category.id))
                }
            }
        }
    }

    @ViewBuilder
    private func targetActions(_ scope: LibraryScope, archived: Bool) -> some View {
        if !archived {
            Button("从素材库添加…") { assignment = AssignmentDraft(assets: nil, target: placement(scope)) }
        }
        Button("导出（包含共享素材）…") { workspace.export(nil, scope: scope) }
        Button("导出（排除共享素材）…") { workspace.export(nil, scope: scope, includeShared: false) }
        switch scope {
        case .project, .category: Button("同步已采纳素材到工程…") { workspace.syncApprovedAssets(scope) }
        default: EmptyView()
        }
    }

    private func placement(_ scope: LibraryScope) -> ProjectPlacement? {
        switch scope {
        case .project(let id), .uncategorized(let id): return ProjectPlacement(id)
        case .category(let id, let category): return ProjectPlacement(id, category)
        default: return nil
        }
    }

    private func confirm(_ title: String, details: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = details
        alert.addButton(withTitle: "删除").hasDestructiveAction = true
        alert.addButton(withTitle: "取消")
        return alert.runModal() == .alertFirstButtonReturn
    }

}

private enum AssetSort: String, CaseIterable {
    case recent = "最近导入"
    case oldest = "最早导入"
    case nameAscending = "文件名 A–Z"
    case nameDescending = "文件名 Z–A"
    case rating = "评分从高到低"
    case size = "文件从大到小"

    func order(_ assets: [LibraryAsset]) -> [LibraryAsset] {
        switch self {
        case .recent: return assets
        case .oldest: return assets.sorted { $0.importedAt < $1.importedAt }
        case .nameAscending: return assets.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        case .nameDescending: return assets.sorted { $0.name.localizedStandardCompare($1.name) == .orderedDescending }
        case .rating: return assets.sorted { $0.rating > $1.rating }
        case .size: return assets.sorted { $0.size > $1.size }
        }
    }
}

private struct LibrarySettings: View {
    @ObservedObject var workspace: Workspace
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text("素材库设置").font(.title2)
            if let library = workspace.snapshot {
                LabeledContent("索引", value: library.indexURL.path).textSelection(.enabled)
                LabeledContent("托管库", value: library.vaultURL.path).textSelection(.enabled)
                LabeledContent("旧外链", value: "\(library.assets.filter { $0.storageMode == "legacy_external" }.count) 项")
                HStack {
                    Button("搬迁托管库…", action: workspace.relocateVault)
                    Button("迁入旧外链", action: workspace.migrateLegacyAssets)
                        .disabled(!library.assets.contains { $0.storageMode == "legacy_external" })
                    if library.hasPendingVaultMove {
                        Button("重试搬迁恢复", action: workspace.finishVaultMove)
                    }
                }
                .disabled(workspace.loading)
            }
            HStack {
                if workspace.loading { ProgressView().controlSize(.small) }
                Spacer()
                Button("完成", action: { dismiss() }).keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 580)
    }
}

private struct CategoryRows: View {
    let projectID: String
    let parent: String?
    let children: [String?: [LibraryCategory]]
    var ancestors: Set<String> = []
    let acceptsDrop: Bool
    let drop: (LibraryCategory, [AssetDragReference]) -> Bool
    let actions: (LibraryCategory) -> AnyView

    var body: some View {
        ForEach((children[parent] ?? []).filter { !ancestors.contains($0.id) }) { category in
            if children[category.id]?.isEmpty == false {
                DisclosureGroup {
                    CategoryRows(projectID: projectID, parent: category.id, children: children,
                                 ancestors: ancestors.union([category.id]), acceptsDrop: acceptsDrop,
                                 drop: drop, actions: actions)
                } label: {
                    row(category)
                }
                .tag(LibraryScope.category(projectID, category.id))
            } else {
                row(category)
                    .tag(LibraryScope.category(projectID, category.id))
            }
        }
    }

    private func row(_ category: LibraryCategory) -> some View {
        NavigationAssetTarget(title: category.name, symbol: "folder", acceptsDrop: acceptsDrop,
                              onDrop: { drop(category, $0) }) { actions(category) }
    }
}

private struct NavigationAssetTarget<Actions: View>: View {
    let title: String
    let symbol: String
    let acceptsDrop: Bool
    let onDrop: ([AssetDragReference]) -> Bool
    @ViewBuilder let actions: () -> Actions
    @State private var hovered = false
    @State private var targeted = false

    var body: some View {
        HStack {
            Label(title, systemImage: symbol).lineLimit(1)
            Spacer(minLength: 2)
            if hovered {
                Menu(content: actions) { Image(systemName: "ellipsis") }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .accessibilityLabel("\(title) 操作")
            }
        }
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .background(targeted ? Color.accentColor.opacity(0.2) : .clear, in: RoundedRectangle(cornerRadius: 4))
        .contextMenu(menuItems: actions)
        .overlay {
            if acceptsDrop { AssetAssignmentDrop(isTargeted: $targeted, receive: onDrop) }
        }
    }
}

private struct AssetAssignmentDrop: NSViewRepresentable {
    @Binding var isTargeted: Bool
    let receive: ([AssetDragReference]) -> Bool

    func makeNSView(context: Context) -> Target {
        let view = Target()
        view.registerForDraggedTypes([AssetDragReference.pasteboardType])
        return view
    }

    func updateNSView(_ view: Target, context: Context) {
        view.highlight = { isTargeted = $0 }
        view.receive = receive
    }

    final class Target: NSView {
        var highlight: ((Bool) -> Void)?
        var receive: (([AssetDragReference]) -> Bool)?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
            guard sender.draggingSource != nil else { return [] }
            highlight?(true)
            return .copy
        }

        override func draggingExited(_ sender: NSDraggingInfo?) { highlight?(false) }

        override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
            highlight?(false)
            let references = (sender.draggingPasteboard.pasteboardItems ?? []).compactMap { item in
                item.data(forType: AssetDragReference.pasteboardType).flatMap {
                    try? JSONDecoder().decode(AssetDragReference.self, from: $0)
                }
            }
            return receive?(references) ?? false
        }
    }
}
