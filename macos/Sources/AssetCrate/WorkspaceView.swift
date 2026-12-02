import AppKit
import AssetCrateCore
import SwiftUI

struct WorkspaceView: View {
    static let panelAnimationDuration = 0.24
    private static let windowDragPadding: CGFloat = 16
    @ObservedObject var workspace: Workspace
    @Environment(\.openSettings) private var openSettings
    @State private var mode: GridMode = .grid
    @State private var zoom: CGFloat = 210
    @State private var preview: PreviewRequest?
    @State private var versionHistory: VersionHistoryRequest?
    @State private var opening: Task<Void, Never>?
    @State private var scopeNavigation: Task<Void, Never>?
    @State private var canvasSize = CGSize.zero
    @State private var projectDraft: ProjectDraft?
    @State private var projectDeletion: ProjectDeletion?
    @State private var smartViewDraft: SmartViewDraft?
    @State private var smartViewToDelete: SmartView?
    @State private var showsSyntaxHelp = false
    @State private var syncDirectoryRevision = 0
    @State private var assetToLocate: String?
    @State private var assignment: AssignmentDraft?
    @State private var showsSidebar = true
    @State private var showsInspector = true
    @State private var showsLibraryActions = false
    @State private var showsLayoutPopover = false
    @State private var format: String?
    @State private var mediaKind: AssetMediaKind?
    @State private var tag: String?
    @State private var rating = 0
    @State private var favoritesOnly = false
    @State private var sorting = AssetSort.recent
    @State private var fileDropTarget = false
    @State private var expandedProjects: Set<String> = []
    @State private var expandedCategories: Set<String> = []
    @FocusState private var searching: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private struct PreviewRequest: Identifiable {
        let asset: LibraryAsset
        let action: AssetOpenAction
        var id: String { asset.id }
    }

    private struct VersionHistoryRequest: Identifiable {
        let id: String
        let index: URL
    }

    private struct ProjectDeletion: Identifiable {
        let id = UUID()
        let index: URL
        let name: String
        let details: String
        let change: ProjectChange
    }

    private var sidebarFill: Color {
        colorScheme == .dark ? Color(red: 0.10, green: 0.105, blue: 0.12) : Color(red: 0.968, green: 0.969, blue: 0.975)
    }

    private var canvasFill: Color {
        colorScheme == .dark ? Color(red: 0.075, green: 0.08, blue: 0.09) : Color.white
    }

    private var pillFill: Color {
        colorScheme == .dark ? Color.white.opacity(0.06) : Color.white
    }

    private var subtleBorder: Color {
        Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.08)
    }

    var body: some View {
        let assets = assets(in: workspace.scope)
        WorkspaceSplitContainer(
            showsSidebar: $showsSidebar,
            showsInspector: $showsInspector,
            reduceMotion: reduceMotion,
            quickLook: workspace.quickLook,
            sidebar: {
                sidebar
                    .padding(.top, Self.windowDragPadding)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(sidebarFill)
            },
            content: {
                canvas(assets)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(canvasFill)
            },
            inspector: {
                inspectorColumn(assets)
                    .padding(.top, Self.windowDragPadding)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(sidebarFill)
            }
        )
        .ignoresSafeArea(.all, edges: .top)
        .overlay(alignment: .top) {
            WindowDragRegion()
                .frame(maxWidth: .infinity)
                .frame(height: Self.windowDragPadding)
                .accessibilityHidden(true)
        }
        .onChange(of: workspace.scope) {
            if let assetToLocate, workspace.scope == .all {
                workspace.selection = [assetToLocate]
                self.assetToLocate = nil
            } else {
                workspace.selection.removeAll()
            }
            if let projectID = workspace.scope.projectID { expandedProjects.insert(projectID) }
        }
        .sheet(item: $preview) { request in
            if let snapshot = workspace.snapshot {
                let asset = request.asset
                if asset.mediaKind == .image {
                    AssetPreview(snapshot: snapshot, placeholder: asset, assets: assets.filter {
                        guard $0.mediaKind == .image else { return false }
                        let strategy = workspace.effectiveOpeningPreference(for: $0.mimeType, action: request.action)
                            ?? request.action.strategy(in: AssetMedia.previewPolicy(for: $0.mimeType))
                        return strategy == .inApp
                    }, loader: workspace.loader, canPreview: {
                        await workspace.openingStrategy(for: $0, action: request.action, in: snapshot) == .inApp
                    })
                } else {
                    MediaPreview(snapshot: snapshot, asset: asset, loader: workspace.loader)
                }
            }
        }
        .sheet(item: $versionHistory, onDismiss: { workspace.versionHistoryFeedback = nil }) { request in
            AssetVersionHistorySheet(assetID: request.id, index: request.index, workspace: workspace)
        }
        .sheet(item: $projectDraft) { draft in
            if let snapshot = workspace.snapshot {
                ProjectEditor(draft: draft, snapshot: snapshot) { workspace.change($0, navigate: true) }
            }
        }
        .sheet(item: $projectDeletion) { deletion in
            VStack(alignment: .leading, spacing: 16) {
                Text("删除「\(deletion.name)」？").font(.headline)
                Text(deletion.details)
                HStack {
                    Spacer()
                    Button("取消") { projectDeletion = nil }
                        .keyboardShortcut(.cancelAction)
                    Button("删除", role: .destructive) {
                        projectDeletion = nil
                        guard workspace.snapshot?.indexURL == deletion.index else { return }
                        workspace.change(deletion.change)
                    }
                }
            }
            .padding(20)
            .frame(width: 380)
        }
        .sheet(item: $workspace.assetToRename) { asset in
            AssetRenameEditor(asset: asset) { name in
                try await workspace.renameAsset(asset, to: name)
            }
        }
        .sheet(item: $workspace.projectSyncDraft, onDismiss: { syncDirectoryRevision += 1 }) { draft in
            ProjectSyncSheet(draft: draft)
        }
        .sheet(item: $assignment) { draft in
            if let snapshot = workspace.snapshot {
                ProjectAssignment(draft: draft, snapshot: snapshot) { ids, targets in
                    workspace.change(.assign(assets: ids, to: targets))
                }
            }
        }
        .sheet(item: $smartViewDraft) { draft in
            if let snapshot = workspace.snapshot {
                let allTags = Array(Set(snapshot.assets.flatMap(\.tags))).sorted {
                    $0.localizedStandardCompare($1) == .orderedAscending
                }
                let allFormats = Array(Set(snapshot.assets.map(\.mimeType)))
                    .sorted()
                    .map { (mime: $0, label: AssetMedia.formatLabels[$0] ?? $0) }
                SmartViewEditorSheet(draft: draft, snapshot: snapshot,
                                     availableTags: allTags, availableFormats: allFormats) { input in
                    workspace.saveSmartView(input)
                    if case .create = draft {
                        workspace.query = ""
                        format = nil
                        mediaKind = nil
                        tag = nil
                        rating = 0
                        favoritesOnly = false
                    }
                }
            }
        }
        .confirmationDialog("删除智能视图「\(smartViewToDelete?.name ?? "")」？",
                            isPresented: Binding(get: { smartViewToDelete != nil }, set: { if !$0 { smartViewToDelete = nil } }),
                            titleVisibility: .visible) {
            if let target = smartViewToDelete {
                Button("删除", role: .destructive) {
                    smartViewToDelete = nil
                    workspace.deleteSmartView(target)
                }
            }
            Button("取消", role: .cancel) { smartViewToDelete = nil }
        } message: {
            Text("仅移除智能视图条件，不会影响任何素材文件或项目归属。")
        }
        .alert(item: $workspace.feedback, content: alert)
    }

    private func assets(in scope: LibraryScope) -> [LibraryAsset] {
        let matching = workspace.snapshot?.matching(scope, query: workspace.query) ?? []
        return sorting.order(matching.filter { asset in
            (format == nil || asset.mimeType == format)
                && (mediaKind == nil || asset.mediaKind == mediaKind)
                && (tag == nil || asset.tags.contains(tag ?? ""))
                && asset.rating >= rating && (!favoritesOnly || asset.favorite)
        })
    }

    private func selectScope(_ scope: LibraryScope) {
        scopeNavigation?.cancel()
        let currentScope = workspace.scope
        guard currentScope != scope else {
            if case .project = scope { workspace.selection.removeAll() }
            return
        }
        guard let snapshot = workspace.snapshot else {
            workspace.scope = scope
            return
        }
        let target = assets(in: scope)
        let count = AssetGridLayout.firstViewportItemCount(size: canvasSize, mode: mode, tileWidth: zoom, total: target.count)
        let firstViewport = target.prefix(count)
        let loader = workspace.loader
        guard firstViewport.contains(where: {
            ImageLoader.canLoadThumbnail(for: $0) && loader.cachedThumbnail(for: .init($0)) == nil
        }) else {
            workspace.scope = scope
            return
        }
        scopeNavigation = Task {
            await loader.prepareThumbnails(for: firstViewport, in: snapshot)
            guard !Task.isCancelled, workspace.scope == currentScope, workspace.loader === loader else { return }
            workspace.scope = scope
        }
    }

    private func togglePanel(_ visibility: Binding<Bool>) {
        visibility.wrappedValue.toggle()
    }

    private func openAsset(_ asset: LibraryAsset, action: AssetOpenAction) {
        guard let snapshot = workspace.snapshot else { return }
        opening?.cancel()
        opening = Task {
            let strategy = await workspace.openingStrategy(for: asset, action: action, in: snapshot)
            guard !Task.isCancelled, snapshot.indexURL == workspace.snapshot?.indexURL else { return }
            if strategy == .inApp {
                preview = PreviewRequest(asset: asset, action: action)
            } else {
                await workspace.openFile(asset, in: snapshot, using: strategy)
            }
        }
    }

    private func alert(_ feedback: Workspace.Feedback) -> Alert {
        if let id = feedback.locateAsset {
            return Alert(title: Text(feedback.title), message: Text(feedback.message),
                         primaryButton: .default(Text("定位素材")) { locateAsset(id) }, secondaryButton: .cancel(Text("好")))
        }
        if let folder = feedback.reveal {
            return Alert(title: Text(feedback.title), message: Text(feedback.message),
                         primaryButton: .default(Text("打开导出文件夹")) { NSWorkspace.shared.open(folder) },
                         secondaryButton: .cancel(Text("好")))
        }
        return Alert(title: Text(feedback.title), message: Text(feedback.message), dismissButton: .default(Text("好")))
    }

    private func locateAsset(_ id: String) {
        scopeNavigation?.cancel()
        workspace.query = ""
        format = nil
        mediaKind = nil
        tag = nil
        rating = 0
        favoritesOnly = false
        if workspace.scope == .all {
            workspace.selection = [id]
        } else {
            assetToLocate = id
            workspace.scope = .all
        }
    }

    // MARK: - 左侧极简侧栏（参考 Sooty 风格）

    private var sidebar: some View {
        let snapshot = workspace.snapshot
        let assignedIDs = Set(snapshot?.memberships.map(\.assetID) ?? [])
        let totalCount = snapshot?.assets.count ?? 0
        let unassignedCount = snapshot?.assets.filter { !assignedIDs.contains($0.id) }.count ?? 0
        let favoriteCount = snapshot?.assets.filter(\.favorite).count ?? 0

        return VStack(spacing: 0) {
            sidebarHeader(snapshot)

            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    sidebarRow(title: "全部素材", symbol: "square.grid.2x2.fill", count: totalCount, scope: .all)
                    sidebarRow(title: "未归类", symbol: "tray.fill", count: unassignedCount, scope: .unassigned)
                    sidebarRow(title: "我的收藏", symbol: "star.fill", count: favoriteCount, scope: .favorites)

                    if let snapshot {
                        smartViewsSection(snapshot)

                        let active = snapshot.projects.filter { !$0.archived }
                        projectSectionHeader
                        if active.isEmpty {
                            Button { projectDraft = .newProject } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "plus.circle")
                                        .font(.system(size: 12))
                                    Text("新建第一个项目")
                                        .font(.system(size: 12.5))
                                }
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                            }
                            .buttonStyle(.plain)
                            .disabled(workspace.loading)
                        } else {
                            projectTree(active, snapshot: snapshot)
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
            }

            if workspace.loading {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("正在处理…").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if workspace.canCancelMediaOperation { Button("取消", action: workspace.cancelMediaWork) }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
            }

            Divider().overlay(subtleBorder)
            Button {
                openSettings()
            } label: {
                SidebarRowChrome(title: "设置", symbol: "gearshape", count: nil,
                                 selected: false, indent: 0, colorScheme: colorScheme)
            }
            .buttonStyle(HoverButtonStyle(cornerRadius: 8))
            .help("打开设置（⌘,）")
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        }
    }

    private func sidebarHeader(_ snapshot: LibrarySnapshot?) -> some View {
        let name = snapshot?.projects.first { $0.id == workspace.scope.projectID }?.name ?? "AssetCrate"
        let branding = HStack(spacing: 8) {
            Image(systemName: "shippingbox.fill")
                .font(.system(size: 16.25))
                .frame(width: 16)
                .accessibilityHidden(true)
            Text(name)
                .font(.system(size: 16.25, weight: .semibold))
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .foregroundStyle(.primary)
        .frame(height: 32)
        .contentShape(Rectangle())

        return HStack(spacing: 8) {
            if let snapshot {
                Button { showsLibraryActions.toggle() } label: { branding }
                    .buttonStyle(.plain)
                    .help("素材库操作")
                    .popover(isPresented: $showsLibraryActions, arrowEdge: .bottom) {
                        VStack(alignment: .leading, spacing: 8) {
                            libraryAction("打开其他索引…", action: workspace.chooseIndex)
                            libraryAction("新建素材库…", action: workspace.createIndex)
                            Divider()
                            libraryAction("在 Finder 中打开托管库") { NSWorkspace.shared.open(snapshot.vaultURL) }
                            libraryAction("重新读取素材库", action: workspace.reload)
                        }
                        .padding(12)
                        .frame(width: 210)
                    }
            } else {
                branding
            }
            Spacer(minLength: 0)
            chromeIconButton("sidebar.leading", help: "收起侧栏") {
                togglePanel($showsSidebar)
            }
        }
        .padding(.leading, 20)
        .padding(.trailing, 10)
        .frame(height: 44)
    }

    private func libraryAction(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title) {
            showsLibraryActions = false
            DispatchQueue.main.async(execute: action)
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var projectSectionHeader: some View {
        HStack {
            Text("项目")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.tertiary)
            Spacer()
            Button { projectDraft = .newProject } label: {
                Image(systemName: "plus")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(workspace.loading)
            .help("新建项目")
            .accessibilityLabel("新建项目")
        }
        .padding(.leading, 10)
        .padding(.trailing, 3)
        .padding(.top, 16)
        .padding(.bottom, 4)
    }

    private func sidebarRow(title: String, symbol: String, count: Int?, scope: LibraryScope) -> some View {
        let selected = workspace.scope == scope
        return Button {
            selectScope(scope)
        } label: {
            SidebarRowChrome(title: title, symbol: symbol, count: count, selected: selected, indent: 0, colorScheme: colorScheme)
        }
        .buttonStyle(.plain)
    }

    private func projectTree(_ projects: [LibraryProject], snapshot: LibrarySnapshot) -> some View {
        let categoriesByProject = Dictionary(grouping: snapshot.categories, by: \.projectID)
        let membersByProject = Dictionary(grouping: snapshot.memberships, by: \.projectID)
        return ForEach(projects) { project in
            let projectCategories = categoriesByProject[project.id] ?? []
            let categoriesByParent = Dictionary(grouping: projectCategories, by: \.parentID)
            let projectMembers = membersByProject[project.id] ?? []
            let uncategorizedCount = projectMembers.filter { $0.categoryID == nil }.count
            let isExpanded = expandedProjects.contains(project.id)
            VStack(alignment: .leading, spacing: 2) {
                NavigationAssetTarget(
                    title: project.name,
                    symbol: isExpanded ? "folder.fill" : "folder",
                    count: projectMembers.count,
                    selected: workspace.scope == .project(project.id),
                    indent: 0,
                    disclosure: isExpanded,
                    onToggleDisclosure: {
                        if isExpanded { expandedProjects.remove(project.id) }
                        else { expandedProjects.insert(project.id) }
                    },
                    onSelect: { selectScope(.project(project.id)) },
                    acceptsDrop: !project.archived,
                    onDrop: { receive($0, into: ProjectPlacement(project.id)) }
                ) {
                    projectActions(project, memberCount: projectMembers.count, categoryCount: projectCategories.count)
                }
                if isExpanded {
                    NavigationAssetTarget(
                        title: "项目内未分类",
                        symbol: "tray",
                        count: uncategorizedCount,
                        selected: workspace.scope == .uncategorized(project.id),
                        indent: 1,
                        disclosure: nil,
                        onToggleDisclosure: nil,
                        onSelect: { selectScope(.uncategorized(project.id)) },
                        acceptsDrop: !project.archived,
                        onDrop: { receive($0, into: ProjectPlacement(project.id)) }
                    ) {
                        targetActions(.uncategorized(project.id), archived: project.archived)
                    }
                    CategoryTreeRows(
                        projectID: project.id,
                        parent: nil,
                        indent: 1,
                        children: categoriesByParent,
                        members: projectMembers,
                        selectedScope: workspace.scope,
                        expanded: $expandedCategories,
                        acceptsDrop: !project.archived,
                        onSelect: selectScope,
                        drop: { category, providers in receive(providers, into: ProjectPlacement(project.id, category.id)) },
                        actions: { category in
                            let hasChildren = categoriesByParent[category.id]?.isEmpty == false
                            let hasMembers = projectMembers.contains { $0.categoryID == category.id }
                            return AnyView(categoryActions(category, archived: project.archived, hasContents: hasChildren || hasMembers))
                        }
                    )
                }
            }
        }
    }

    // MARK: - 中栏画布 + 单层悬浮胶囊顶栏

    private var hasFilters: Bool {
        format != nil || mediaKind != nil || tag != nil || rating > 0 || favoritesOnly
    }

    private func smartViewsSection(_ snapshot: LibrarySnapshot) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Text("智能视图")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.tertiary)
                Spacer()
                Button {
                    smartViewDraft = .create(
                        query: workspace.query,
                        filter: SmartViewFilter(mediaKind: mediaKind, format: format, tag: tag,
                                                minRating: rating, favoritesOnly: favoritesOnly)
                    )
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(HoverButtonStyle(cornerRadius: 5))
                .help("新建智能视图")
                .disabled(workspace.loading)
            }
            .padding(.horizontal, 10)
            .padding(.top, 12)
            .padding(.bottom, 2)

            ForEach(snapshot.smartViews) { view in
                let count = snapshot.matching(.smartView(view.id), query: "").count
                sidebarRow(title: view.name, symbol: view.symbol, count: count, scope: .smartView(view.id))
                    .contextMenu {
                        Button("编辑智能视图…") { smartViewDraft = .edit(view) }
                        Divider()
                        Button("删除智能视图…", role: .destructive) { smartViewToDelete = view }
                    }
            }
        }
    }

    private var scopeTitle: String {
        guard let snapshot = workspace.snapshot else { return "AssetCrate" }
        switch workspace.scope {
        case .all: return "全部素材"
        case .unassigned: return "未归类"
        case .favorites: return "我的收藏"
        case .smartView(let id):
            return snapshot.smartViews.first { $0.id == id }?.name ?? "智能视图"
        case .project(let id):
            return snapshot.projects.first { $0.id == id }?.name ?? "项目"
        case .uncategorized(let id):
            let name = snapshot.projects.first { $0.id == id }?.name ?? "项目"
            return "\(name) · 未分类"
        case .category(let projectID, let categoryID):
            let projectName = snapshot.projects.first { $0.id == projectID }?.name ?? "项目"
            let categoryName = snapshot.categories.first { $0.id == categoryID }?.name ?? "分类"
            return "\(projectName) / \(categoryName)"
        }
    }

    private func searchControls(resultCount: Int, scopedTotal: Int) -> some View {
        let outline = RoundedRectangle(cornerRadius: 17)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text(scopeTitle)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                Text(resultCount == scopedTotal ? "\(resultCount)" : "\(resultCount)/\(scopedTotal)")
                    .font(.system(size: 12, design: .rounded).monospacedDigit())
                    .foregroundStyle(.secondary)
                Rectangle().fill(subtleBorder).frame(width: 1, height: 14).padding(.horizontal, 2)
                Button { searching = true } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                        .frame(width: 26, height: 28)
                }
                .buttonStyle(HoverButtonStyle())
                .keyboardShortcut("k")
                .accessibilityLabel("聚焦素材搜索")
                TextField("搜索或输入语法（如 rating:>=4 -tag:draft）", text: $workspace.query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .focused($searching)
                    .padding(.horizontal, 4)
                    .frame(minHeight: 28)
                    .modifier(ControlFeedback())
                if !workspace.query.isEmpty {
                    Button { workspace.query = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .frame(width: 24, height: 28)
                    }
                    .buttonStyle(HoverButtonStyle())
                    .accessibilityLabel("清除搜索")
                }
                Button { showsSyntaxHelp.toggle() } label: {
                    Image(systemName: "questionmark.circle")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 28)
                }
                .buttonStyle(HoverButtonStyle())
                .help("搜索语法速查")
                .accessibilityLabel("搜索语法速查")
                .popover(isPresented: $showsSyntaxHelp, arrowEdge: .bottom) {
                    SearchSyntaxHelpPopover { snippet in
                        let trimmed = workspace.query.trimmingCharacters(in: .whitespacesAndNewlines)
                        workspace.query = trimmed.isEmpty ? snippet : "\(trimmed) \(snippet)"
                        showsSyntaxHelp = false
                        searching = true
                    }
                }
                if (!workspace.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || hasFilters),
                   workspace.snapshot != nil {
                    Button {
                        smartViewDraft = .create(
                            query: workspace.query,
                            filter: SmartViewFilter(mediaKind: mediaKind, format: format, tag: tag,
                                                    minRating: rating, favoritesOnly: favoritesOnly)
                        )
                    } label: {
                        Image(systemName: "bookmark.badge.plus")
                            .font(.system(size: 12))
                            .foregroundStyle(Color.accentColor)
                            .frame(width: 26, height: 28)
                    }
                    .buttonStyle(HoverButtonStyle())
                    .help("保存当前条件为智能视图")
                    .accessibilityLabel("保存当前条件为智能视图")
                    .disabled(workspace.loading)
                }
                Rectangle().fill(subtleBorder).frame(width: 1, height: 14)
                filters
            }
            .padding(.leading, 14)
            .padding(.trailing, 7)
            .frame(height: 34)

            if hasFilters {
                ChipLayout {
                    if let mediaKind {
                        filterChip("类型 \(mediaKind.label)") { self.mediaKind = nil }
                    }
                    if let format {
                        filterChip("格式 \(AssetMedia.formatLabels[format] ?? format)") { self.format = nil }
                    }
                    if let tag {
                        filterChip("标签 \(tag)") { self.tag = nil }
                    }
                    if rating > 0 { filterChip("至少 \(rating) 星") { rating = 0 } }
                    if favoritesOnly { filterChip("仅收藏") { favoritesOnly = false } }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            }
        }
        .frame(maxWidth: 500)
        .background(pillFill, in: outline)
        .overlay(outline.strokeBorder(searching ? Color.accentColor.opacity(0.65) : subtleBorder,
                                      lineWidth: 1).allowsHitTesting(false))
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.18 : 0.04), radius: 4, y: 1)
    }

    private func filterChip(_ title: String, remove: @escaping () -> Void) -> some View {
        Button(action: remove) {
            HStack(spacing: 6) {
                Text(title).lineLimit(1)
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .semibold))
                    .fixedSize()
            }
            .font(.caption)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .foregroundStyle(Color.accentColor)
            .background(Color.accentColor.opacity(0.12), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("移除筛选 \(title)")
        .help("移除筛选 \(title)")
    }

    private func canvas(_ assets: [LibraryAsset]) -> some View {
        let scopedTotal = workspace.matchingAssets.count

        return VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 10) {
                if !showsSidebar {
                    chromeIconButton("sidebar.leading", help: "展开侧栏") {
                        togglePanel($showsSidebar)
                    }
                    .transition(.opacity)
                }

                searchControls(resultCount: assets.count, scopedTotal: scopedTotal)

                Spacer(minLength: 8)

                HStack(spacing: 0) {
                    addMenu
                    Rectangle()
                        .fill(subtleBorder)
                        .frame(width: 1, height: 14)
                    Button { showsLayoutPopover.toggle() } label: {
                        Image(systemName: mode.symbol)
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                            .frame(width: 34, height: 32)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(HoverButtonStyle(cornerRadius: 12))
                    .help("显示方式与缩略图大小")
                    .popover(isPresented: $showsLayoutPopover, arrowEdge: .bottom) {
                        VStack(alignment: .leading, spacing: 12) {
                            Picker("显示方式", selection: $mode) {
                                ForEach(GridMode.allCases) { item in
                                    Label(item.title, systemImage: item.symbol).tag(item)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            if mode == .grid {
                                VStack(alignment: .leading, spacing: 6) {
                                    HStack {
                                        Text("缩略图大小").font(.caption).foregroundStyle(.secondary)
                                        Spacer()
                                        Text("\(Int(zoom)) pt").font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
                                    }
                                    Slider(value: $zoom, in: 120...320)
                                        .controlSize(.small)
                                }
                            }
                        }
                        .padding(14)
                        .frame(width: 210)
                    }
                }
                .frame(height: 32)
                .background(pillFill, in: Capsule())
                .overlay(Capsule().strokeBorder(subtleBorder, lineWidth: 1))
                .shadow(color: .black.opacity(colorScheme == .dark ? 0.18 : 0.04), radius: 4, y: 1)
                .padding(.top, 1)

                if !showsInspector {
                    chromeIconButton("sidebar.trailing", help: "显示详情栏") {
                        togglePanel($showsInspector)
                    }
                    .transition(.opacity)
                }
            }
            .padding(.leading, showsSidebar ? 16 : 82)
            .padding(.trailing, 16)
            .padding(.top, Self.windowDragPadding)
            .padding(.bottom, 8)
            .animation(reduceMotion ? nil : .easeInOut(duration: Self.panelAnimationDuration), value: showsSidebar)
            .animation(reduceMotion ? nil : .easeInOut(duration: Self.panelAnimationDuration), value: showsInspector)

            ZStack(alignment: .topLeading) {
                if let snapshot = workspace.snapshot {
                    AssetCollection(snapshot: snapshot, assets: assets, loader: workspace.loader,
                                    mode: mode, tileWidth: zoom, scope: workspace.scope,
                                    reduceMotion: reduceMotion, selection: $workspace.selection, onOpen: openAsset,
                                    onFileAction: { workspace.performFileAction($0, for: $1) },
                                    onDelete: { workspace.delete(selectedIDs(assets)) },
                                    onRating: { workspace.edit([.rating($0)], ids: selectedIDs(assets)) })
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .accessibilityHidden(assets.isEmpty)
                        .overlay(alignment: .bottom) {
                            let ids = selectedIDs(assets)
                            if ids.count > 1 { bulkActions(ids).padding(14) }
                        }
                }
                if assets.isEmpty {
                    canvasPlaceholder
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onGeometryChange(for: CGSize.self, of: { $0.size }) { canvasSize = $0 }
        }
        .overlay {
            FileImportDrop(isTargeted: $fileDropTarget, allowed: workspace.canImport, receive: acceptFileDrop)
        }
        .overlay {
            if fileDropTarget {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(Color.accentColor, lineWidth: 2)
                    .padding(6)
                    .allowsHitTesting(false)
            }
        }
    }

    private func acceptFileDrop(_ urls: [URL]) -> Bool {
        guard workspace.canImport, !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return false }
        workspace.importFiles(urls, mode: .copy)
        return true
    }

    @ViewBuilder
    private var importActions: some View {
        Button("复制导入素材…") { workspace.chooseImport(.copy) }
            .disabled(!workspace.canImport)
        Button("从剪贴板导入", action: workspace.importFromClipboard)
            .disabled(!workspace.canImport)
        Button("移入托管库…") { workspace.chooseImport(.move) }
            .disabled(!workspace.canImport)
    }

    private var addMenu: some View {
        Menu {
            importActions
            if let target = placement(workspace.scope),
               workspace.snapshot?.projects.first(where: { $0.id == target.projectID })?.archived == false {
                Button("从素材库添加…") { assignment = AssignmentDraft(assets: nil, target: target) }
            }
            Divider()
            Button("新建项目…") { projectDraft = .newProject }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 34, height: 32)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .frame(width: 34, height: 32)
        .modifier(ControlFeedback(cornerRadius: 12))
        .disabled(workspace.snapshot == nil || workspace.loading)
        .accessibilityLabel("添加")
        .help("导入素材或新建项目")
    }

    @ViewBuilder
    private var canvasPlaceholder: some View {
        if workspace.loading {
            ProgressView("正在读取素材库")
        } else if workspace.snapshot == nil {
            ContentUnavailableView {
                Label("打开素材库", systemImage: "photo.on.rectangle")
            } description: {
                Text("选择现有 AssetCrate 素材库的 SQLite 索引，或新建一个托管库。")
            } actions: {
                Button("打开索引…", action: workspace.chooseIndex)
                Button("新建素材库…", action: workspace.createIndex)
            }
        } else {
            ContentUnavailableView {
                Label("这里还没有素材", systemImage: "photo.on.rectangle.angled")
            } description: {
                Text("可直接把图片、音频或 3D 模型拖入此窗口。")
            } actions: {
                if let place = placement(workspace.scope),
                   workspace.snapshot?.projects.first(where: { $0.id == place.projectID })?.archived == false {
                    Button("从素材库添加") { assignment = AssignmentDraft(assets: nil, target: place) }
                }
                Menu("导入素材") { importActions }
                    .disabled(!workspace.canImport)
            }
        }
    }

    // MARK: - 右侧全高详情栏（含空态概览卡片）

    private func inspectorColumn(_ assets: [LibraryAsset]) -> some View {
        let selected = assets.first { workspace.selection.contains($0.id) }
        return VStack(spacing: 0) {
            HStack {
                Spacer()
                chromeIconButton("sidebar.trailing", help: "隐藏详情栏") {
                    togglePanel($showsInspector)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 44)

            if let snapshot = workspace.snapshot, let asset = selected {
                AssetInspector(snapshot: snapshot, asset: asset, loader: workspace.loader, workspace: workspace,
                               onPreview: { openAsset(asset, action: .open) },
                               onVersionHistory: { versionHistory = VersionHistoryRequest(id: asset.id, index: snapshot.indexURL) })
                    .id(asset.id)
            } else {
                scopeOverview(assets)
            }
        }
    }

    private func scopeOverview(_ assets: [LibraryAsset]) -> some View {
        let totalSize = assets.reduce(Int64(0)) { $0 + $1.size }
        return ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(scopeTitle)
                        .font(.system(size: 16, weight: .semibold))
                    Text("\(assets.count) 项素材 · \(ByteCountFormatter.string(fromByteCount: totalSize, countStyle: .file))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                if case .smartView(let viewID) = workspace.scope,
                   let view = workspace.snapshot?.smartViews.first(where: { $0.id == viewID }) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("智能视图条件").font(.caption).foregroundStyle(.secondary)
                        if !view.query.isEmpty {
                            Text(view.query)
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                        }
                        let summary = smartViewFilterSummary(view.filter)
                        if !summary.isEmpty {
                            Text(summary).font(.caption).foregroundStyle(.secondary)
                        }
                        Button {
                            smartViewDraft = .edit(view)
                        } label: {
                            Label("编辑智能视图…", systemImage: "slider.horizontal.3")
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 8)
                                .background(pillFill, in: RoundedRectangle(cornerRadius: 8))
                                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(subtleBorder, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                        .disabled(workspace.loading)
                        .padding(.top, 2)
                    }
                }

                if case .project(let projectID) = workspace.scope, let snapshot = workspace.snapshot {
                    let archived = snapshot.projects.first(where: { $0.id == projectID })?.archived == true
                    ProjectSyncTargetsSection(
                        index: snapshot.indexURL,
                        projectID: projectID,
                        categories: snapshot.categories.filter { $0.projectID == projectID },
                        revision: syncDirectoryRevision,
                        canOpen: !archived && !workspace.loading,
                        pillFill: pillFill,
                        subtleBorder: subtleBorder
                    ) { target in
                        let scope: LibraryScope = target.categoryId.map { .category(projectID, $0) } ?? .project(projectID)
                        workspace.syncProjectAssets(scope, initialTargetID: target.id)
                    }
                }

                if let projectID = workspace.scope.projectID,
                   workspace.scope != .uncategorized(projectID),
                   workspace.snapshot?.projects.first(where: { $0.id == projectID })?.archived == false {
                    Button {
                        workspace.syncProjectAssets(workspace.scope)
                    } label: {
                        Label("同步素材到工程…", systemImage: "arrow.triangle.2.circlepath")
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 8)
                            .background(pillFill, in: RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(subtleBorder, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .disabled(workspace.loading)
                }

                Text("单击查看详情，按空格快看，双击打开。")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .padding(.top, 4)
            }
            .padding(16)
        }
    }

    private func smartViewFilterSummary(_ filter: SmartViewFilter) -> String {
        var parts: [String] = []
        if let kind = filter.mediaKind { parts.append("类型 \(kind.label)") }
        if let format = filter.format { parts.append("格式 \(AssetMedia.formatLabels[format] ?? format)") }
        if let tag = filter.tag { parts.append("标签 \(tag)") }
        if filter.minRating > 0 { parts.append("至少 \(filter.minRating) 星") }
        if filter.favoritesOnly { parts.append("仅收藏") }
        return parts.joined(separator: " · ")
    }

    private func chromeIconButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13.5, weight: .regular))
                .foregroundStyle(.secondary)
                .frame(width: 32, height: 32)
                .contentShape(Rectangle())
        }
        .buttonStyle(HoverButtonStyle(cornerRadius: 8))
        .help(help)
        .accessibilityLabel(help)
    }

    private func receive(_ references: [AssetDragReference], into placement: ProjectPlacement) -> Bool {
        guard let index = workspace.snapshot?.indexURL, !workspace.loading else { return false }
        let ids = Set(references.filter { $0.indexPath == index.path }.map(\.id))
        guard !ids.isEmpty else { return false }
        Task { workspace.change(.assign(assets: ids, to: [placement])) }
        return true
    }

    private func selectedIDs(_ assets: [LibraryAsset]) -> Set<String> {
        workspace.selection.intersection(assets.lazy.map(\.id))
    }

    private var filters: some View {
        Menu {
            Picker("素材类型", selection: $mediaKind) {
                Text("全部").tag(AssetMediaKind?.none)
                ForEach(AssetMediaKind.allCases, id: \.self) { kind in
                    Text(kind.label).tag(Optional(kind))
                }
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
            if hasFilters {
                Divider()
                Button("清除全部筛选") {
                    format = nil
                    mediaKind = nil
                    tag = nil
                    rating = 0
                    favoritesOnly = false
                }
            }
        } label: {
            Image(systemName: hasFilters ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease")
                .font(.system(size: 12.5))
                .foregroundStyle(hasFilters ? Color.accentColor : .secondary)
                .frame(width: 30, height: 28)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .modifier(ControlFeedback(cornerRadius: 9))
        .accessibilityLabel("筛选与排序")
        .help("筛选与排序")
    }

    private func bulkActions(_ ids: Set<String>) -> some View {
        HStack(spacing: 8) {
            Text("已选 \(ids.count) 项")
                .font(.caption.weight(.semibold).monospacedDigit())
                .padding(.horizontal, 4)
            Button("归类") { assignment = AssignmentDraft(assets: ids, target: nil) }
            Button("收藏") { workspace.edit([.favorite(true)], ids: ids) }
            if let project = workspace.scope.projectID,
               workspace.snapshot?.projects.first(where: { $0.id == project })?.archived == false {
                Button("移出项目") { workspace.change(.unassign(assets: ids, project: project)) }
            }
            Button("导出") { workspace.export(ids, scope: workspace.scope) }
            Button(role: .destructive) { workspace.delete(ids) } label: {
                Image(systemName: "trash")
            }
            .help("移到废纸篓")
            .accessibilityLabel("移到废纸篓")
            Button { workspace.selection.removeAll() } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.borderless)
            .help("取消选择")
        }
        .controlSize(.small)
        .disabled(workspace.loading)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(subtleBorder, lineWidth: 1))
        .shadow(color: .black.opacity(0.14), radius: 12, y: 4)
    }

    @ViewBuilder
    private func projectActions(_ project: LibraryProject, memberCount: Int, categoryCount: Int) -> some View {
        Button("重命名项目") { projectDraft = .rename(project) }
        Button(project.archived ? "恢复项目" : "归档项目") {
            workspace.change(.archive(project: project.id, archived: !project.archived))
        }
        if !project.archived { Button("新建分类") { projectDraft = .newCategory(project.id, nil) } }
        targetActions(.project(project.id), archived: project.archived)
        Divider()
        let hasContents = memberCount > 0 || categoryCount > 0
        Button(hasContents ? "删除项目…" : "删除项目", role: .destructive) {
            requestDeletion(.delete(project: project.id), name: project.name, hasContents: hasContents,
                            details: "将移除 \(categoryCount) 个分类和 \(memberCount) 项项目归属。素材仍保存在库中。")
        }
        .disabled(workspace.loading)
    }

    @ViewBuilder
    private func categoryActions(_ category: LibraryCategory, archived: Bool, hasContents: Bool) -> some View {
        if !archived {
            Button("编辑分类") { projectDraft = .editCategory(category) }
            Button("新建子分类") { projectDraft = .newCategory(category.projectID, category.id) }
        }
        targetActions(.category(category.projectID, category.id), archived: archived)
        if !archived {
            Divider()
            Button(hasContents ? "删除分类…" : "删除分类", role: .destructive) {
                requestDeletion(.deleteCategory(project: category.projectID, category: category.id),
                                name: category.name, hasContents: hasContents,
                                details: "子分类也会删除。受影响素材会归到项目内未分类。")
            }
            .disabled(workspace.loading)
        }
    }

    @ViewBuilder
    private func targetActions(_ scope: LibraryScope, archived: Bool) -> some View {
        if !archived {
            Button("从素材库添加…") { assignment = AssignmentDraft(assets: nil, target: placement(scope)) }
        }
        Button("导出…") { workspace.export(nil, scope: scope) }
        switch scope {
        case .project, .category:
            Button("同步素材到工程…") { workspace.syncProjectAssets(scope) }
                .disabled(workspace.loading)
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

    private func requestDeletion(_ change: ProjectChange, name: String, hasContents: Bool, details: String) {
        guard !workspace.loading, let index = workspace.snapshot?.indexURL else { return }
        if hasContents {
            projectDeletion = ProjectDeletion(index: index, name: name, details: details, change: change)
        } else {
            workspace.change(change, onlyIfEmpty: true)
        }
    }
}

private struct ProjectSyncTargetsSection: View {
    let index: URL
    let projectID: String
    let categories: [LibraryCategory]
    let revision: Int
    let canOpen: Bool
    let pillFill: Color
    let subtleBorder: Color
    let onOpen: (ProjectSyncTarget) -> Void

    @State private var targets: [ProjectSyncTarget] = []
    @State private var status = "正在读取…"

    private struct Request: Hashable {
        let index: URL
        let projectID: String
        let revision: Int
    }

    var body: some View {
        let categoryNames = Dictionary(uniqueKeysWithValues: categories.map { ($0.id, $0.name) })
        VStack(alignment: .leading, spacing: 6) {
            Text(targets.count > 1 ? "工程交付目标（\(targets.count)）" : "工程交付目标")
                .font(.caption)
                .foregroundStyle(.secondary)
            if targets.isEmpty {
                Text(status).font(.caption).foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(targets) { target in
                        Button {
                            onOpen(target)
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(target.name)
                                        .font(.caption.weight(.medium))
                                        .lineLimit(1)
                                    if let categoryID = target.categoryId, let name = categoryNames[categoryID] {
                                        Text(name)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer(minLength: 4)
                                    if let manifest = target.manifest {
                                        Text(manifest.rawValue.uppercased())
                                            .font(.system(size: 10, weight: .medium))
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Text(target.destination)
                                    .font(.system(.caption2, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                                    .truncationMode(.middle)
                                    .help(target.destination)
                                let summary = targetSummary(target)
                                if !summary.isEmpty {
                                    Text(summary)
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                        .lineLimit(2)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(pillFill, in: RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(subtleBorder, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                        .disabled(!canOpen)
                    }
                }
            }
        }
        .task(id: Request(index: index, projectID: projectID, revision: revision)) {
            targets = []
            status = "正在读取…"
            do {
                let loaded = try await Task.detached {
                    try LibraryStore.allProjectSyncTargets(projectId: projectID, in: index)
                }.value
                guard !Task.isCancelled else { return }
                targets = loaded
                status = "尚未设置"
            } catch {
                guard !Task.isCancelled else { return }
                status = "暂时无法读取"
            }
        }
    }

    private func targetSummary(_ target: ProjectSyncTarget) -> String {
        var parts: [String] = []
        if target.layout != .projectTree {
            parts.append(target.layout == .categoryTree ? "仅分类目录" : "扁平输出")
        }
        if target.naming != .preserve {
            switch target.naming {
            case .preserve: break
            case .kebabCase: parts.append("kebab-case")
            case .snakeCase: parts.append("snake_case")
            case .lowerASCII: parts.append("lower-ascii")
            }
        }
        if !target.filters.isEmpty { parts.append("已设过滤规则") }
        let transform = target.transform
        if !transform.isIdentity {
            if transform.imageFormat != .original { parts.append(transform.imageFormat.rawValue.uppercased()) }
            if let limit = transform.maxDimension { parts.append("≤\(limit)px") }
            if transform.scaleSet != .single {
                parts.append(transform.scaleSet == .retina2x ? "@2x/@1x" : "@3x/@2x/@1x")
            }
            if transform.stripMetadata { parts.append("剥离元数据") }
        }
        return parts.joined(separator: " · ")
    }
}

struct SidebarRowChrome: View {
    let title: String
    let symbol: String
    let count: Int?
    let selected: Bool
    let indent: Int
    let colorScheme: ColorScheme
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 13))
                .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                .frame(width: 16)
            Text(title)
                .font(.system(size: 12.5, weight: selected ? .semibold : .regular))
                .foregroundStyle(.primary)
                .opacity(selected ? 1 : 0.85)
                .lineLimit(1)
            Spacer(minLength: 4)
            if let count {
                Text("\(count)")
                    .font(.system(size: 11.5, design: .rounded).monospacedDigit())
                    .foregroundStyle(selected ? .primary : .tertiary)
                    .opacity(selected ? 0.75 : 1)
            }
        }
        .padding(.leading, CGFloat(indent) * 14 + 10)
        .padding(.trailing, 10)
        .padding(.vertical, 6.5)
        .background {
            if selected {
                RoundedRectangle(cornerRadius: 8)
                    .fill(colorScheme == .dark ? Color.white.opacity(0.11) : Color.white)
                    .shadow(color: .black.opacity(colorScheme == .dark ? 0.25 : 0.06), radius: 3, y: 1)
            } else if hovered {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.primary.opacity(colorScheme == .dark ? 0.06 : 0.04))
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: 8))
        .onHover { hovered = $0 }
    }
}

struct ChipLayout: Layout {
    private let spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let frames = frames(for: subviews, width: proposal.width ?? .infinity)
        return CGSize(width: frames.map(\.maxX).max() ?? 0, height: frames.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, frame) in zip(subviews, frames(for: subviews, width: bounds.width)) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                          anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }

    private func frames(for subviews: Subviews, width: CGFloat) -> [CGRect] {
        var position = CGPoint.zero
        var rowHeight: CGFloat = 0
        return subviews.map { subview in
            let ideal = subview.sizeThatFits(.unspecified)
            let size = CGSize(width: min(ideal.width, width), height: ideal.height)
            if position.x > 0, position.x + size.width > width {
                position = CGPoint(x: 0, y: position.y + rowHeight + spacing)
                rowHeight = 0
            }
            let frame = CGRect(origin: position, size: size)
            position.x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            return frame
        }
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

private struct CategoryTreeRows: View {
    let projectID: String
    let parent: String?
    let indent: Int
    let children: [String?: [LibraryCategory]]
    let members: [LibraryMembership]
    let selectedScope: LibraryScope
    @Binding var expanded: Set<String>
    var ancestors: Set<String> = []
    let acceptsDrop: Bool
    let onSelect: (LibraryScope) -> Void
    let drop: (LibraryCategory, [AssetDragReference]) -> Bool
    let actions: (LibraryCategory) -> AnyView

    private func subtreeCount(for categoryID: String) -> Int {
        var ids: Set<String> = [categoryID]
        var stack = [categoryID]
        while let current = stack.popLast() {
            for child in children[current] ?? [] where ids.insert(child.id).inserted {
                stack.append(child.id)
            }
        }
        return members.filter { $0.categoryID.map(ids.contains) == true }.count
    }

    var body: some View {
        ForEach((children[parent] ?? []).filter { !ancestors.contains($0.id) }) { category in
            let hasChildren = children[category.id]?.isEmpty == false
            let isExpanded = expanded.contains(category.id)
            let scope = LibraryScope.category(projectID, category.id)
            VStack(alignment: .leading, spacing: 2) {
                NavigationAssetTarget(
                    title: category.name,
                    symbol: hasChildren && isExpanded ? "folder.fill" : "folder",
                    count: subtreeCount(for: category.id),
                    selected: selectedScope == scope,
                    indent: indent,
                    disclosure: hasChildren ? isExpanded : nil,
                    onToggleDisclosure: hasChildren ? {
                        if isExpanded { expanded.remove(category.id) }
                        else { expanded.insert(category.id) }
                    } : nil,
                    onSelect: { onSelect(scope) },
                    acceptsDrop: acceptsDrop,
                    onDrop: { drop(category, $0) },
                    actions: { actions(category) }
                )
                if hasChildren && isExpanded {
                    CategoryTreeRows(
                        projectID: projectID,
                        parent: category.id,
                        indent: indent + 1,
                        children: children,
                        members: members,
                        selectedScope: selectedScope,
                        expanded: $expanded,
                        ancestors: ancestors.union([category.id]),
                        acceptsDrop: acceptsDrop,
                        onSelect: onSelect,
                        drop: drop,
                        actions: actions
                    )
                }
            }
        }
    }
}

private struct NavigationAssetTarget<Actions: View>: View {
    let title: String
    let symbol: String
    let count: Int?
    let selected: Bool
    let indent: Int
    let disclosure: Bool?
    let onToggleDisclosure: (() -> Void)?
    let onSelect: () -> Void
    let acceptsDrop: Bool
    let onDrop: ([AssetDragReference]) -> Bool
    @ViewBuilder let actions: () -> Actions
    @State private var hovered = false
    @State private var targeted = false
    @Environment(\.colorScheme) private var colorScheme

    private let rowHeight: CGFloat = 30

    var body: some View {
        let disclosureInset = CGFloat(indent) * 14 + 4
        Button(action: onSelect) {
            HStack(spacing: 7) {
                Image(systemName: symbol)
                    .font(.system(size: 12.5))
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                    .frame(width: 15)
                Text(title)
                    .font(.system(size: 12.5, weight: selected ? .semibold : .regular))
                    .foregroundStyle(.primary)
                    .opacity(selected ? 1 : 0.85)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if !hovered, let count {
                    Text("\(count)")
                        .font(.system(size: 11.5, design: .rounded).monospacedDigit())
                        .foregroundStyle(selected ? .primary : .tertiary)
                        .opacity(selected ? 0.75 : 1)
                }
            }
            .padding(.leading, disclosureInset + 18)
            .padding(.trailing, hovered ? 32 : 8)
            .frame(maxWidth: .infinity)
            .frame(height: rowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .leading) {
            if let disclosure, let onToggleDisclosure {
                Button(action: onToggleDisclosure) {
                    Image(systemName: disclosure ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .frame(width: 14, height: rowHeight)
                        .padding(.trailing, 4)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(disclosure ? "收起\(title)" : "展开\(title)")
                .padding(.leading, disclosureInset)
            }
        }
        .overlay(alignment: .trailing) {
            if hovered {
                Menu(content: actions) {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: rowHeight)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("\(title) 操作")
                .padding(.trailing, 8)
            }
        }
        .background {
            if targeted {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.accentColor.opacity(0.16))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.accentColor, lineWidth: 1))
            } else if selected {
                RoundedRectangle(cornerRadius: 8)
                    .fill(colorScheme == .dark ? Color.white.opacity(0.11) : Color.white)
                    .shadow(color: .black.opacity(colorScheme == .dark ? 0.25 : 0.06), radius: 3, y: 1)
            } else if hovered {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.primary.opacity(colorScheme == .dark ? 0.06 : 0.04))
            }
        }
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .contextMenu(menuItems: actions)
        .overlay {
            if acceptsDrop { AssetAssignmentDrop(isTargeted: $targeted, receive: onDrop) }
        }
    }
}

private struct FileImportDrop: NSViewRepresentable {
    @Binding var isTargeted: Bool
    let allowed: Bool
    let receive: ([URL]) -> Bool

    func makeNSView(context: Context) -> Target {
        let view = Target()
        view.registerForDraggedTypes([.fileURL])
        return view
    }

    func updateNSView(_ view: Target, context: Context) {
        view.allowed = allowed
        view.highlight = { isTargeted = $0 }
        view.receive = receive
    }

    final class Target: NSView {
        var allowed = false
        var highlight: ((Bool) -> Void)?
        var receive: (([URL]) -> Bool)?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
            draggingUpdated(sender)
        }

        override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
            let accepted = allowed && sender.draggingSource == nil
                && sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self],
                                                          options: [.urlReadingFileURLsOnly: true])
            highlight?(accepted)
            return accepted ? .copy : []
        }

        override func draggingExited(_ sender: NSDraggingInfo?) { highlight?(false) }

        override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
            highlight?(false)
            guard allowed, sender.draggingSource == nil,
                  let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                                                 options: [.urlReadingFileURLsOnly: true]) as? [URL]
            else { return false }
            return receive?(urls) == true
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

private struct WindowDragRegion: NSViewRepresentable {
    func makeNSView(context: Context) -> DragView { DragView() }
    func updateNSView(_ view: DragView, context: Context) {}

    final class DragView: NSView {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            guard let window, window.isMovable else {
                super.mouseDown(with: event)
                return
            }
            window.performDrag(with: event)
        }
    }
}

private struct WorkspaceSplitContainer<Sidebar: View, Content: View, Inspector: View>: NSViewControllerRepresentable {
    @Binding var showsSidebar: Bool
    @Binding var showsInspector: Bool
    let reduceMotion: Bool
    let quickLook: AssetQuickLook
    @ViewBuilder let sidebar: () -> Sidebar
    @ViewBuilder let content: () -> Content
    @ViewBuilder let inspector: () -> Inspector

    func makeNSViewController(context: Context) -> Controller {
        let controller = Controller(sidebar: sidebar(), content: content(), inspector: inspector(), quickLook: quickLook)
        controller.onVisibilityChange = { sidebarVisible, inspectorVisible in
            if showsSidebar != sidebarVisible { showsSidebar = sidebarVisible }
            if showsInspector != inspectorVisible { showsInspector = inspectorVisible }
        }
        return controller
    }

    func updateNSViewController(_ controller: Controller, context: Context) {
        controller.sidebarHost.rootView = sidebar()
        controller.contentHost.rootView = content()
        controller.inspectorHost.rootView = inspector()
        controller.onVisibilityChange = { sidebarVisible, inspectorVisible in
            if showsSidebar != sidebarVisible { showsSidebar = sidebarVisible }
            if showsInspector != inspectorVisible { showsInspector = inspectorVisible }
        }
        controller.updateVisibility(sidebar: showsSidebar, inspector: showsInspector, animated: !reduceMotion)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsViewController: Controller, context: Context) -> CGSize? {
        guard let width = proposal.width, let height = proposal.height, width.isFinite, height.isFinite else { return nil }
        // A divider drag changes the pane widths, not the size proposed by the window.
        return CGSize(width: width, height: height)
    }

    final class Controller: NSSplitViewController {
        let sidebarHost: NSHostingController<Sidebar>
        let contentHost: NSHostingController<Content>
        let inspectorHost: NSHostingController<Inspector>
        let sidebarItem: NSSplitViewItem
        let contentItem: NSSplitViewItem
        let inspectorItem: NSSplitViewItem
        let quickLook: AssetQuickLook
        var onVisibilityChange: ((Bool, Bool) -> Void)?
        private var didApplyInitialWidths = false
        private var changingVisibility = false
        private var requestedVisibility: (sidebar: Bool, inspector: Bool, animated: Bool)?

        init(sidebar: Sidebar, content: Content, inspector: Inspector, quickLook: AssetQuickLook) {
            self.quickLook = quickLook
            sidebarHost = NSHostingController(rootView: sidebar)
            contentHost = NSHostingController(rootView: content)
            inspectorHost = NSHostingController(rootView: inspector)
            sidebarHost.sizingOptions = []
            contentHost.sizingOptions = []
            inspectorHost.sizingOptions = []

            sidebarItem = NSSplitViewItem(viewController: sidebarHost)
            sidebarItem.canCollapse = true
            sidebarItem.minimumThickness = 190
            sidebarItem.maximumThickness = 320
            sidebarItem.holdingPriority = NSLayoutConstraint.Priority(260)
            sidebarItem.collapseBehavior = .preferResizingSiblingsWithFixedSplitView

            contentItem = NSSplitViewItem(viewController: contentHost)
            contentItem.canCollapse = false
            contentItem.minimumThickness = 360
            contentItem.holdingPriority = NSLayoutConstraint.Priority(200)

            inspectorItem = NSSplitViewItem(viewController: inspectorHost)
            inspectorItem.canCollapse = true
            inspectorItem.minimumThickness = 250
            inspectorItem.maximumThickness = 380
            inspectorItem.holdingPriority = NSLayoutConstraint.Priority(260)
            inspectorItem.collapseBehavior = .preferResizingSiblingsWithFixedSplitView

            super.init(nibName: nil, bundle: nil)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func viewDidLoad() {
            super.viewDidLoad()
            splitView.isVertical = true
            splitView.dividerStyle = .thin
            addSplitViewItem(sidebarItem)
            addSplitViewItem(contentItem)
            addSplitViewItem(inspectorItem)
        }

        override func viewDidAppear() {
            super.viewDidAppear()
            quickLook.attach(to: view.window)
        }

        override func viewDidDisappear() {
            quickLook.attach(to: nil)
            super.viewDidDisappear()
        }

        override func viewDidLayout() {
            super.viewDidLayout()
            guard !didApplyInitialWidths, splitView.bounds.width >= 600 else { return }
            didApplyInitialWidths = true
            let total = splitView.bounds.width
            splitView.setPosition(224, ofDividerAt: 0)
            splitView.setPosition(max(224 + 360, total - 286), ofDividerAt: 1)
        }

        override func splitViewDidResizeSubviews(_ notification: Notification) {
            super.splitViewDidResizeSubviews(notification)
            guard didApplyInitialWidths, !changingVisibility else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, !changingVisibility else { return }
                onVisibilityChange?(!sidebarItem.isCollapsed, !inspectorItem.isCollapsed)
            }
        }

        func updateVisibility(sidebar: Bool, inspector: Bool, animated: Bool) {
            requestedVisibility = (sidebar, inspector, animated)
            applyRequestedVisibility()
        }

        private func applyRequestedVisibility() {
            guard !changingVisibility, let visibility = requestedVisibility else { return }
            requestedVisibility = nil
            let changes = [(sidebarItem, !visibility.sidebar), (inspectorItem, !visibility.inspector)]
                .filter { $0.0.isCollapsed != $0.1 }
            guard !changes.isEmpty else { return }
            changingVisibility = true
            if visibility.animated && didApplyInitialWidths {
                NSAnimationContext.runAnimationGroup({ context in
                    context.duration = WorkspaceView.panelAnimationDuration
                    context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    context.allowsImplicitAnimation = true
                    for (item, collapsed) in changes { item.animator().isCollapsed = collapsed }
                }, completionHandler: { [weak self] in
                    Task { @MainActor in
                        guard let self else { return }
                        self.changingVisibility = false
                        self.applyRequestedVisibility()
                    }
                })
            } else {
                for (item, collapsed) in changes { item.isCollapsed = collapsed }
                changingVisibility = false
            }
        }
    }
}
