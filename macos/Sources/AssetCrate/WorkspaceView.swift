import AppKit
import AssetCrateCore
import SwiftUI

struct WorkspaceView: View {
    static let panelAnimationDuration = 0.24
    @ObservedObject var workspace: Workspace
    @ObservedObject var presentation: WorkspacePresentation
    @Environment(\.openSettings) private var openSettings
    @State private var preview: PreviewRequest?
    @State private var versionHistory: VersionHistoryRequest?
    @State private var opening: Task<Void, Never>?
    @State private var scopeNavigation: Task<Void, Never>?
    @State private var canvasSize = CGSize.zero
    @State private var projectDeletion: ProjectDeletion?
    @State private var smartViewToDelete: SmartView?
    @State private var syncDirectoryRevision = 0
    @State private var assetToLocate: String?
    @State private var showsLibraryActions = false
    @State private var inspectorWidth: CGFloat = 286
    @State private var fileDropTarget = false
    @State private var expandedProjects: Set<String> = []
    @State private var expandedCategories: Set<String> = []
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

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

    private var pillFill: Color {
        DesignTokens.surfaceFill(colorScheme: colorScheme, contrast: contrast)
    }

    private var subtleBorder: Color {
        DesignTokens.borderStroke(colorScheme: colorScheme, contrast: contrast)
    }

    var body: some View {
        let assets = assets(in: workspace.scope)
        let scopedTotal = workspace.matchingAssets.count
        NavigationSplitView(columnVisibility: $presentation.columnVisibility) {
            sidebar
                .navigationSplitViewColumnWidth(min: 190, ideal: 224, max: 320)
                .toolbar {
                    sidebarToolbarContent
                }
        } detail: {
            DetailInspectorSplit(
                showsInspector: $presentation.showsInspector,
                reduceMotion: reduceMotion,
                onInspectorWidthChange: { width in
                    if abs(inspectorWidth - width) >= 1 {
                        inspectorWidth = width
                    }
                },
                content: { canvas(assets) },
                inspector: {
                    inspectorColumn(assets)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(DesignTokens.inspectorBackground(colorScheme: colorScheme, contrast: contrast))
                }
            )
            .navigationTitle("")
            .toolbar {
                workspaceToolbarContent(resultCount: assets.count, scopedTotal: scopedTotal)
            }
        }
        .onChange(of: presentation.versionHistoryAssetID) { _, assetID in
            guard let assetID, let index = workspace.snapshot?.indexURL else { return }
            versionHistory = VersionHistoryRequest(id: assetID, index: index)
            presentation.versionHistoryAssetID = nil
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
        .sheet(item: $presentation.projectDraft) { draft in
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
        .sheet(item: $presentation.assignment) { draft in
            if let snapshot = workspace.snapshot {
                ProjectAssignment(draft: draft, snapshot: snapshot) { ids, targets in
                    workspace.change(.assign(assets: ids, to: targets))
                }
            }
        }
        .sheet(item: $presentation.smartViewDraft) { draft in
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
                        presentation.clearFilters()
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
        presentation.filteredAssets(in: scope, workspace: workspace)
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
        let count = AssetGridLayout.firstViewportItemCount(size: canvasSize, mode: presentation.mode, tileWidth: presentation.zoom, assets: target)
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
        presentation.clearFilters()
        if workspace.scope == .all {
            workspace.selection = [id]
        } else {
            assetToLocate = id
            workspace.scope = .all
        }
    }

    // MARK: - 左侧导航侧栏

    private var sidebar: some View {
        let snapshot = workspace.snapshot
        let assignedIDs = Set(snapshot?.memberships.map(\.assetID) ?? [])
        let totalCount = snapshot?.assets.count ?? 0
        let unassignedCount = snapshot?.assets.filter { !assignedIDs.contains($0.id) }.count ?? 0
        let favoriteCount = snapshot?.assets.filter(\.favorite).count ?? 0

        return VStack(spacing: 0) {
            sidebarBrandHeader(snapshot)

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
                            Button { presentation.projectDraft = .newProject } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "plus.circle")
                                        .font(DesignTokens.Typography.callout)
                                    Text("新建第一个项目")
                                        .font(DesignTokens.Typography.body)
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
                .padding(.top, 4)
                .padding(.bottom, 12)
                .background(DisableScrollAutoInsets())
            }
            .contentMargins(.top, 0, for: .scrollContent)

            if workspace.loading {
                Divider()
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("正在处理…").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if workspace.canCancelMediaOperation { Button("取消", action: workspace.cancelMediaWork) }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
            }
        }
    }

    private func sidebarBrandHeader(_ snapshot: LibrarySnapshot?) -> some View {
        let name = snapshot?.projects.first { $0.id == workspace.scope.projectID }?.name ?? "AssetCrate"
        let headerLabel = HStack(spacing: 8) {
            Image(systemName: "shippingbox.fill")
                .font(DesignTokens.Typography.brandTitle)
                .foregroundStyle(Color.accentColor)
                .frame(width: 18)
                .accessibilityHidden(true)
            Text(name)
                .font(DesignTokens.Typography.brandTitle)
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            Image(systemName: "chevron.up.chevron.down")
                .font(DesignTokens.Typography.compactIcon)
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: 32)
        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

        return Button { showsLibraryActions.toggle() } label: {
            headerLabel
        }
        .buttonStyle(HoverButtonStyle(cornerRadius: 8))
        .help("素材库操作")
        .accessibilityLabel("素材库操作，当前：\(name)")
        .popover(isPresented: $showsLibraryActions, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 2) {
                if let snapshot {
                    let folderName = snapshot.indexURL.deletingLastPathComponent().lastPathComponent
                    let displayFolder = ["AssetCrate", "dev-asset-vault", "Electron"].contains(folderName) ? "默认托管库" : folderName
                    Text("当前库：\(displayFolder)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                    Divider().padding(.vertical, 4)
                    libraryPopoverAction("打开其他索引…", action: workspace.chooseIndex)
                    libraryPopoverAction("新建素材库…", action: workspace.createIndex)
                    Divider().padding(.vertical, 4)
                    libraryPopoverAction("在 Finder 中打开托管库") { NSWorkspace.shared.open(snapshot.vaultURL) }
                    libraryPopoverAction("重新读取素材库", action: workspace.reload)
                        .disabled(workspace.loading)
                } else {
                    libraryPopoverAction("打开素材库索引…", action: workspace.chooseIndex)
                    libraryPopoverAction("新建素材库…", action: workspace.createIndex)
                }
                Divider().padding(.vertical, 4)
                libraryPopoverAction("设置…") { openSettings() }
            }
            .padding(8)
            .frame(width: 210)
        }
        .padding(.horizontal, 10)
        .padding(.top, 4)
        .padding(.bottom, 6)
    }

    private func libraryPopoverAction(_ title: String, action: @escaping () -> Void) -> some View {
        Button {
            showsLibraryActions = false
            DispatchQueue.main.async(execute: action)
        } label: {
            Text(title)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(HoverButtonStyle(cornerRadius: 6))
    }

    private var projectSectionHeader: some View {
        HStack {
            Text("项目")
                .font(DesignTokens.Typography.sidebarSectionHeader)
                .foregroundStyle(.tertiary)
            Spacer()
            Button { presentation.projectDraft = .newProject } label: {
                Image(systemName: "plus")
                    .font(DesignTokens.Typography.subheadlineMedium)
                    .foregroundStyle(.secondary)
                    .frame(width: DesignTokens.Metrics.sidebarHeaderButtonSize, height: DesignTokens.Metrics.sidebarHeaderButtonSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(HoverButtonStyle(cornerRadius: DesignTokens.Metrics.compactCornerRadius))
            .disabled(workspace.loading)
            .help("新建项目")
            .accessibilityLabel("新建项目")
        }
        .padding(.leading, 10)
        .padding(.trailing, 4)
        .padding(.top, 14)
        .padding(.bottom, 2)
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

    // MARK: - 统一工具栏、筛选条与中栏画布

    private var hasQueryOrFilters: Bool {
        !workspace.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || presentation.hasFilters
    }

    private func smartViewsSection(_ snapshot: LibrarySnapshot) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Text("智能视图")
                    .font(DesignTokens.Typography.sidebarSectionHeader)
                    .foregroundStyle(.tertiary)
                Spacer()
                Button {
                    presentation.smartViewDraft = .create(
                        query: workspace.query,
                        filter: presentation.currentFilterValue()
                    )
                } label: {
                    Image(systemName: "plus")
                        .font(DesignTokens.Typography.subheadlineMedium)
                        .foregroundStyle(.secondary)
                        .frame(width: DesignTokens.Metrics.sidebarHeaderButtonSize, height: DesignTokens.Metrics.sidebarHeaderButtonSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(HoverButtonStyle(cornerRadius: DesignTokens.Metrics.compactCornerRadius))
                .help("新建智能视图")
                .accessibilityLabel("新建智能视图")
                .disabled(workspace.loading)
            }
            .padding(.leading, 10)
            .padding(.trailing, 4)
            .padding(.top, 14)
            .padding(.bottom, 2)

            ForEach(snapshot.smartViews) { view in
                let count = snapshot.matching(.smartView(view.id), query: "").count
                sidebarRow(title: view.name, symbol: view.symbol, count: count, scope: .smartView(view.id))
                    .contextMenu {
                        Button("编辑智能视图…") { presentation.smartViewDraft = .edit(view) }
                        Divider()
                        Button("删除智能视图…", role: .destructive) { smartViewToDelete = view }
                    }
            }
        }
    }

    private var scopeTitle: String {
        guard let snapshot = workspace.snapshot else { return "打开素材库" }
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

    @ToolbarContentBuilder
    private var sidebarToolbarContent: some ToolbarContent {
        ToolbarItem(placement: .automatic) {
            Menu {
                importActions
                if let target = placement(workspace.scope),
                   workspace.snapshot?.projects.first(where: { $0.id == target.projectID })?.archived == false {
                    Button("从素材库添加…") { presentation.assignment = AssignmentDraft(assets: nil, target: target) }
                }
                Divider()
                Button("新建项目…") { presentation.projectDraft = .newProject }
            } label: {
                Label("添加", systemImage: "plus")
            }
            .menuIndicator(.hidden)
            .disabled(workspace.snapshot == nil || workspace.loading)
            .help("导入素材或新建项目")
        }

        ToolbarItem(placement: .automatic) {
            Spacer()
        }

        ToolbarItem(placement: .automatic) {
            Button { openSettings() } label: {
                Label("设置", systemImage: "gearshape")
            }
            .help("打开设置（⌘,）")
        }
    }

    @ToolbarContentBuilder
    private func workspaceToolbarContent(resultCount: Int, scopedTotal: Int) -> some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            scopeSearchCapsule(resultCount: resultCount, scopedTotal: scopedTotal)
        }

        ToolbarItem(placement: .primaryAction) {
            HStack(spacing: 0) {
                Menu {
                    filterMenuItems
                } label: {
                    Image(systemName: presentation.hasFilters ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease")
                        .font(DesignTokens.Typography.body)
                        .foregroundStyle(presentation.hasFilters ? Color.accentColor : Color.secondary)
                        .frame(width: 34, height: 30)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("筛选与排序")
                .help("筛选与排序")

                Rectangle()
                    .fill(subtleBorder)
                    .frame(width: 1, height: 14)

                Button { presentation.showsLayoutPopover.toggle() } label: {
                    Image(systemName: presentation.mode.symbol)
                        .font(DesignTokens.Typography.body)
                        .foregroundStyle(.secondary)
                        .frame(width: 34, height: 30)
                        .contentShape(Rectangle())
                }
                .buttonStyle(HoverButtonStyle(cornerRadius: 12))
                .accessibilityLabel("显示方式与缩略图大小")
                .help("显示方式与缩略图大小")
                .popover(isPresented: $presentation.showsLayoutPopover, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 12) {
                        Picker("显示方式", selection: $presentation.mode) {
                            ForEach(GridMode.allCases) { item in
                                Label(item.title, systemImage: item.symbol).tag(item)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        if presentation.mode != .list {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text("缩略图大小").font(.caption).foregroundStyle(.secondary)
                                    Spacer()
                                    Text("\(Int(presentation.zoom)) pt").font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
                                }
                                Slider(value: $presentation.zoom, in: WorkspacePresentation.minZoom...WorkspacePresentation.maxZoom)
                                    .controlSize(.small)
                            }
                        }
                    }
                    .padding(14)
                    .frame(width: 264)
                }
            }
            .frame(height: 30)
            .background(pillFill, in: Capsule())
            .overlay(Capsule().strokeBorder(subtleBorder, lineWidth: 1).allowsHitTesting(false))
            .padding(.trailing, presentation.showsInspector ? max(8, inspectorWidth - 24) : 4)
        }

        ToolbarItem(placement: .primaryAction) {
            Button {
                presentation.toggleInspector()
            } label: {
                Label(presentation.showsInspector ? "隐藏详情栏" : "显示详情栏", systemImage: "sidebar.trailing")
            }
            .help(presentation.showsInspector ? "隐藏详情栏（⌥⌘I）" : "显示详情栏（⌥⌘I）")
        }
    }

    private func scopeSearchCapsule(resultCount: Int, scopedTotal: Int) -> some View {
        let countText = resultCount == scopedTotal ? "\(resultCount)" : "\(resultCount)/\(scopedTotal)"
        return HStack(spacing: 6) {
            Text(scopeTitle)
                .font(DesignTokens.Typography.bodySemibold)
                .foregroundStyle(.primary)
                .lineLimit(1)
            if workspace.snapshot != nil {
                Text(countText)
                    .font(DesignTokens.Typography.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Rectangle()
                .fill(subtleBorder)
                .frame(width: 1, height: 14)
                .padding(.horizontal, 2)
            Image(systemName: "magnifyingglass")
                .font(DesignTokens.Typography.callout)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            ToolbarCapsuleSearchField(
                text: $workspace.query,
                focusRequestID: presentation.searchFocusID,
                placeholder: "搜索素材或语法（如 rating:>=4）"
            )
            .frame(minWidth: 160, idealWidth: 220, maxWidth: 280)
            .disabled(workspace.snapshot == nil)

            if !workspace.query.isEmpty {
                Button { workspace.query = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(DesignTokens.Typography.callout)
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(HoverButtonStyle(cornerRadius: 11))
                .accessibilityLabel("清除搜索")
                .help("清除搜索")
            }

            Button { presentation.showsSyntaxHelp.toggle() } label: {
                Image(systemName: "questionmark.circle")
                    .font(DesignTokens.Typography.callout)
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(HoverButtonStyle(cornerRadius: 12))
            .disabled(workspace.snapshot == nil)
            .accessibilityLabel("搜索语法速查")
            .help("搜索语法速查")
            .popover(isPresented: $presentation.showsSyntaxHelp, arrowEdge: .bottom) {
                SearchSyntaxHelpPopover { snippet in
                    let trimmed = workspace.query.trimmingCharacters(in: .whitespacesAndNewlines)
                    workspace.query = trimmed.isEmpty ? snippet : "\(trimmed) \(snippet)"
                    presentation.showsSyntaxHelp = false
                    presentation.focusSearch()
                }
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .frame(height: 30)
        .background(pillFill, in: Capsule())
        .overlay(Capsule().strokeBorder(subtleBorder, lineWidth: 1).allowsHitTesting(false))
    }

    private var activeFilterBar: some View {
        HStack(alignment: .center, spacing: 8) {
            if presentation.hasFilters {
                ChipLayout {
                    if let mediaKind = presentation.mediaKind {
                        filterChip("类型 \(mediaKind.label)") { presentation.mediaKind = nil }
                    }
                    if let format = presentation.format {
                        filterChip("格式 \(AssetMedia.formatLabels[format] ?? format)") { presentation.format = nil }
                    }
                    if let tag = presentation.tag {
                        filterChip("标签 \(tag)") { presentation.tag = nil }
                    }
                    if presentation.rating > 0 {
                        filterChip("至少 \(presentation.rating) 星") { presentation.rating = 0 }
                    }
                    if presentation.favoritesOnly {
                        filterChip("仅收藏") { presentation.favoritesOnly = false }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text("当前搜索：\(workspace.query.trimmingCharacters(in: .whitespacesAndNewlines))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 8)
            }

            if workspace.snapshot != nil {
                Button {
                    presentation.smartViewDraft = .create(
                        query: workspace.query,
                        filter: presentation.currentFilterValue()
                    )
                } label: {
                    Label("保存为智能视图", systemImage: "bookmark.badge.plus")
                        .font(.caption)
                }
                .controlSize(.small)
                .disabled(workspace.loading)
                .help("将当前搜索词与筛选条件保存为侧栏智能视图")
            }

            Button("清除全部") {
                workspace.query = ""
                presentation.clearFilters()
            }
            .controlSize(.small)
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .background(DesignTokens.filterBarBackground(reduceTransparency: reduceTransparency))
        .overlay(alignment: .bottom) {
            Divider()
        }
    }

    private func filterChip(_ title: String, remove: @escaping () -> Void) -> some View {
        Button(action: remove) {
            HStack(spacing: 6) {
                Text(title).lineLimit(1)
                Image(systemName: "xmark")
                    .font(DesignTokens.Typography.compactIcon)
                    .fixedSize()
            }
            .font(DesignTokens.Typography.caption)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .foregroundStyle(Color.accentColor)
            .background(Color.accentColor.opacity(contrast == .increased ? 0.22 : 0.12), in: Capsule())
            .overlay {
                if contrast == .increased {
                    Capsule().strokeBorder(Color.accentColor.opacity(0.6), lineWidth: 1)
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("移除筛选 \(title)")
        .help("移除筛选 \(title)")
    }

    private func canvas(_ assets: [LibraryAsset]) -> some View {
        ZStack(alignment: .topLeading) {
            if let snapshot = workspace.snapshot {
                AssetCollection(snapshot: snapshot, assets: assets, loader: workspace.loader,
                                mode: presentation.mode, tileWidth: presentation.zoom, scope: workspace.scope,
                                reduceMotion: reduceMotion, selection: $workspace.selection, onOpen: openAsset,
                                onFileAction: { workspace.performFileAction($0, for: $1) },
                                onDelete: { workspace.delete(selectedIDs(assets)) },
                                onRating: { workspace.edit([.rating($0)], ids: selectedIDs(assets)) })
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityHidden(assets.isEmpty)
                    .overlay(alignment: .bottom) {
                        let ids = selectedIDs(assets)
                        if !presentation.showsInspector, ids.count > 1 { bulkActions(ids).padding(14) }
                    }
            }
            if assets.isEmpty {
                canvasPlaceholder
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor), ignoresSafeAreaEdges: .top)
        .background(WindowQuickLookAttachment(quickLook: workspace.quickLook))
        .safeAreaInset(edge: .top, spacing: 0) {
            if hasQueryOrFilters {
                activeFilterBar
            }
        }
        .onGeometryChange(for: CGSize.self, of: { $0.size }) { canvasSize = $0 }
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
                    Button("从素材库添加") { presentation.assignment = AssignmentDraft(assets: nil, target: place) }
                }
                Menu("导入素材") { importActions }
                    .disabled(!workspace.canImport)
            }
        }
    }

    // MARK: - 右侧全高详情栏（支持单选、多选汇总与范围概览）

    @ViewBuilder
    private func inspectorColumn(_ assets: [LibraryAsset]) -> some View {
        let selectedAssets = assets.filter { workspace.selection.contains($0.id) }
        if let snapshot = workspace.snapshot, selectedAssets.count > 1 {
            MultiAssetInspector(
                snapshot: snapshot,
                assets: selectedAssets,
                loader: workspace.loader,
                workspace: workspace,
                onAssign: {
                    presentation.assignment = AssignmentDraft(assets: Set(selectedAssets.map(\.id)), target: nil)
                }
            )
        } else if let snapshot = workspace.snapshot, let asset = selectedAssets.first {
            AssetInspector(snapshot: snapshot, asset: asset, loader: workspace.loader, workspace: workspace,
                           onPreview: { openAsset(asset, action: .open) },
                           onVersionHistory: { versionHistory = VersionHistoryRequest(id: asset.id, index: snapshot.indexURL) })
                .id(asset.id)
        } else {
            scopeOverview(assets)
        }
    }

    private func scopeOverview(_ assets: [LibraryAsset]) -> some View {
        let totalSize = assets.reduce(Int64(0)) { $0 + $1.size }
        return ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(scopeTitle)
                        .font(DesignTokens.Typography.inspectorTitle)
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
                            presentation.smartViewDraft = .edit(view)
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
                        workspace.syncProjectAssets(scope, initialTargetID: target.id, initialTarget: target)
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
            .background(DisableScrollAutoInsets())
        }
        .contentMargins(.top, 0, for: .scrollContent)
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

    @ViewBuilder
    private var filterMenuItems: some View {
        Picker("素材类型", selection: $presentation.mediaKind) {
            Text("全部").tag(AssetMediaKind?.none)
            ForEach(AssetMediaKind.allCases, id: \.self) { kind in
                Text(kind.label).tag(Optional(kind))
            }
        }
        Picker("格式", selection: $presentation.format) {
            Text("全部").tag(String?.none)
            ForEach(Set(workspace.matchingAssets.map(\.mimeType)).sorted(), id: \.self) { mime in
                Text(AssetMedia.formatLabels[mime] ?? mime).tag(Optional(mime))
            }
        }
        Picker("标签", selection: $presentation.tag) {
            Text("全部").tag(String?.none)
            ForEach(Set(workspace.matchingAssets.flatMap(\.tags)).sorted(), id: \.self) { tag in
                Text(tag).tag(Optional(tag))
            }
        }
        Picker("最低评分", selection: $presentation.rating) {
            Text("全部").tag(0)
            ForEach(1...5, id: \.self) { rating in Text("\(rating) 星").tag(rating) }
        }
        Toggle("仅收藏", isOn: $presentation.favoritesOnly)
        Picker("排序方式", selection: $presentation.sorting) {
            ForEach(AssetSort.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
        if presentation.hasFilters {
            Divider()
            Button("清除全部筛选") { presentation.clearFilters() }
        }
    }

    private func bulkActions(_ ids: Set<String>) -> some View {
        HStack(spacing: 8) {
            Text("已选 \(ids.count) 项")
                .font(.caption.weight(.semibold).monospacedDigit())
                .padding(.horizontal, 4)
            Button("归类") { presentation.assignment = AssignmentDraft(assets: ids, target: nil) }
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
            .accessibilityLabel("取消选择")
        }
        .controlSize(.small)
        .disabled(workspace.loading)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(DesignTokens.floatingBarBackground(reduceTransparency: reduceTransparency), in: Capsule())
        .overlay(Capsule().strokeBorder(subtleBorder, lineWidth: 1))
        .shadow(color: .black.opacity(reduceTransparency ? 0.22 : 0.14), radius: 12, y: 4)
    }

    @ViewBuilder
    private func projectActions(_ project: LibraryProject, memberCount: Int, categoryCount: Int) -> some View {
        Button("重命名项目") { presentation.projectDraft = .rename(project) }
        Button(project.archived ? "恢复项目" : "归档项目") {
            workspace.change(.archive(project: project.id, archived: !project.archived))
        }
        if !project.archived { Button("新建分类") { presentation.projectDraft = .newCategory(project.id, nil) } }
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
            Button("编辑分类") { presentation.projectDraft = .editCategory(category) }
            Button("新建子分类") { presentation.projectDraft = .newCategory(category.projectID, category.id) }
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
            Button("从素材库添加…") { presentation.assignment = AssignmentDraft(assets: nil, target: placement(scope)) }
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
    @State private var loadedScope: ScopeKey?

    private struct ScopeKey: Equatable {
        let index: URL
        let projectID: String
    }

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
                                            .font(DesignTokens.Typography.captionMedium)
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
            let currentScope = ScopeKey(index: index, projectID: projectID)
            let isScopeChange = loadedScope != currentScope
            if isScopeChange {
                targets = []
                status = "正在读取…"
            }
            do {
                let loaded = try await Task.detached {
                    try LibraryStore.allProjectSyncTargets(projectId: projectID, in: index)
                }.value
                guard !Task.isCancelled else { return }
                loadedScope = currentScope
                if targets != loaded {
                    targets = loaded
                }
                status = "尚未设置"
            } catch {
                guard !Task.isCancelled else { return }
                if isScopeChange {
                    status = "暂时无法读取"
                }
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
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .font(DesignTokens.Typography.body)
                .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                .frame(width: 16)
            Text(title)
                .font(selected ? DesignTokens.Typography.bodySemibold : DesignTokens.Typography.body)
                .foregroundStyle(.primary)
                .opacity(selected || contrast == .increased ? 1 : 0.88)
                .lineLimit(1)
            Spacer(minLength: 4)
            if let count {
                Text("\(count)")
                    .font(DesignTokens.Typography.sidebarCount)
                    .foregroundStyle(selected ? .primary : .tertiary)
                    .opacity(selected ? 0.78 : 1)
            }
        }
        .padding(.leading, CGFloat(indent) * 14 + 10)
        .padding(.trailing, 10)
        .padding(.vertical, 6)
        .background {
            if selected {
                RoundedRectangle(cornerRadius: DesignTokens.Metrics.controlCornerRadius, style: .continuous)
                    .fill(DesignTokens.sidebarSelectedFill(colorScheme: colorScheme, contrast: contrast))
                    .overlay {
                        if contrast == .increased {
                            RoundedRectangle(cornerRadius: DesignTokens.Metrics.controlCornerRadius, style: .continuous)
                                .strokeBorder(Color.accentColor.opacity(0.65), lineWidth: 1)
                        }
                    }
            } else if hovered {
                RoundedRectangle(cornerRadius: DesignTokens.Metrics.controlCornerRadius, style: .continuous)
                    .fill(DesignTokens.sidebarHoverFill(colorScheme: colorScheme, contrast: contrast))
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: DesignTokens.Metrics.controlCornerRadius, style: .continuous))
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
    @Environment(\.colorSchemeContrast) private var contrast

    private let rowHeight = DesignTokens.Metrics.sidebarRowHeight

    var body: some View {
        let visualIndent = min(indent, 3)
        let disclosureInset = CGFloat(visualIndent) * 14 + 2
        Button(action: onSelect) {
            HStack(spacing: 7) {
                Image(systemName: symbol)
                    .font(DesignTokens.Typography.body)
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                    .frame(width: 16)
                Text(title)
                    .font(selected ? DesignTokens.Typography.bodySemibold : DesignTokens.Typography.body)
                    .foregroundStyle(.primary)
                    .opacity(selected || contrast == .increased ? 1 : 0.88)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if !hovered, let count {
                    Text("\(count)")
                        .font(DesignTokens.Typography.sidebarCount)
                        .foregroundStyle(selected ? .primary : .tertiary)
                        .opacity(selected ? 0.78 : 1)
                }
            }
            .padding(.leading, disclosureInset + DesignTokens.Metrics.sidebarDisclosureWidth)
            .padding(.trailing, hovered ? 32 : 8)
            .frame(maxWidth: .infinity)
            .frame(height: rowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(title)
        .overlay(alignment: .leading) {
            if let disclosure, let onToggleDisclosure {
                Button(action: onToggleDisclosure) {
                    Image(systemName: disclosure ? "chevron.down" : "chevron.right")
                        .font(DesignTokens.Typography.compactIcon)
                        .foregroundStyle(.tertiary)
                        .frame(width: DesignTokens.Metrics.sidebarDisclosureWidth, height: rowHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(disclosure ? "收起\(title)" : "展开\(title)")
                .padding(.leading, disclosureInset)
            }
        }
        .overlay(alignment: .trailing) {
            Menu(content: actions) {
                Image(systemName: "ellipsis")
                    .font(DesignTokens.Typography.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: rowHeight)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .opacity(hovered ? 1 : 0)
            .accessibilityLabel("\(title) 操作")
            .padding(.trailing, 8)
        }
        .background {
            if targeted {
                RoundedRectangle(cornerRadius: DesignTokens.Metrics.controlCornerRadius, style: .continuous)
                    .fill(Color.accentColor.opacity(0.16))
                    .overlay(RoundedRectangle(cornerRadius: DesignTokens.Metrics.controlCornerRadius, style: .continuous).strokeBorder(Color.accentColor, lineWidth: 1))
            } else if selected {
                RoundedRectangle(cornerRadius: DesignTokens.Metrics.controlCornerRadius, style: .continuous)
                    .fill(DesignTokens.sidebarSelectedFill(colorScheme: colorScheme, contrast: contrast))
                    .overlay {
                        if contrast == .increased {
                            RoundedRectangle(cornerRadius: DesignTokens.Metrics.controlCornerRadius, style: .continuous)
                                .strokeBorder(Color.accentColor.opacity(0.65), lineWidth: 1)
                        }
                    }
            } else if hovered {
                RoundedRectangle(cornerRadius: DesignTokens.Metrics.controlCornerRadius, style: .continuous)
                    .fill(DesignTokens.sidebarHoverFill(colorScheme: colorScheme, contrast: contrast))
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

private struct WindowQuickLookAttachment: NSViewRepresentable {
    let quickLook: AssetQuickLook

    func makeNSView(context: Context) -> HostView {
        let view = HostView()
        view.quickLook = quickLook
        return view
    }

    func updateNSView(_ view: HostView, context: Context) {
        view.quickLook = quickLook
        if let window = view.window {
            quickLook.attach(to: window)
        }
    }

    final class HostView: NSView {
        var quickLook: AssetQuickLook?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            quickLook?.attach(to: window)
        }
    }
}

struct DisableScrollAutoInsets: NSViewRepresentable {
    func makeNSView(context: Context) -> GuardView { GuardView() }
    func updateNSView(_ view: GuardView, context: Context) { view.resetInsets() }

    final class GuardView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            resetInsets()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            resetInsets()
            DispatchQueue.main.async { [weak self] in self?.resetInsets() }
        }

        override func layout() {
            super.layout()
            resetInsets()
        }

        func resetInsets() {
            guard let scrollView = enclosingScrollView else { return }
            var changed = false
            if scrollView.automaticallyAdjustsContentInsets {
                scrollView.automaticallyAdjustsContentInsets = false
                changed = true
            }
            let zero = NSEdgeInsetsZero
            if scrollView.contentInsets.top != 0 || scrollView.contentInsets.bottom != 0
                || scrollView.contentInsets.left != 0 || scrollView.contentInsets.right != 0 {
                scrollView.contentInsets = zero
                scrollView.scrollerInsets = zero
                changed = true
            }
            if changed {
                let clipView = scrollView.contentView
                let constrained = clipView.constrainBoundsRect(clipView.bounds).origin
                if clipView.bounds.origin != constrained {
                    clipView.scroll(to: constrained)
                    scrollView.reflectScrolledClipView(clipView)
                }
            }
        }
    }
}

private struct ToolbarCapsuleSearchField: NSViewRepresentable {
    @Binding var text: String
    let focusRequestID: Int
    let placeholder: String

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 13)
        field.textColor = .labelColor
        field.placeholderString = placeholder
        field.lineBreakMode = .byTruncatingTail
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.delegate = context.coordinator
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.setAccessibilityLabel("搜索素材")
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text {
            field.stringValue = text
        }
        if field.placeholderString != placeholder {
            field.placeholderString = placeholder
        }
        if context.coordinator.lastFocusRequestID != focusRequestID {
            context.coordinator.lastFocusRequestID = focusRequestID
            DispatchQueue.main.async {
                field.window?.makeFirstResponder(field)
            }
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: ToolbarCapsuleSearchField
        var lastFocusRequestID: Int

        init(_ parent: ToolbarCapsuleSearchField) {
            self.parent = parent
            self.lastFocusRequestID = parent.focusRequestID
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            if parent.text != field.stringValue {
                parent.text = field.stringValue
            }
        }
    }
}

private struct DetailInspectorSplit<Content: View, Inspector: View>: NSViewControllerRepresentable {
    @Binding var showsInspector: Bool
    let reduceMotion: Bool
    let onInspectorWidthChange: (CGFloat) -> Void
    @ViewBuilder let content: () -> Content
    @ViewBuilder let inspector: () -> Inspector

    func makeNSViewController(context: Context) -> Controller {
        let controller = Controller(content: content(), inspector: inspector(), initiallyVisible: showsInspector)
        controller.onVisibilityChange = { visible in
            if showsInspector != visible { showsInspector = visible }
        }
        controller.onInspectorWidthChange = onInspectorWidthChange
        return controller
    }

    func updateNSViewController(_ controller: Controller, context: Context) {
        controller.contentHost.rootView = content()
        controller.inspectorHost.rootView = inspector()
        controller.onVisibilityChange = { visible in
            if showsInspector != visible { showsInspector = visible }
        }
        controller.onInspectorWidthChange = onInspectorWidthChange
        controller.updateVisibility(showsInspector, animated: !reduceMotion)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsViewController: Controller, context: Context) -> CGSize? {
        guard let width = proposal.width, let height = proposal.height, width.isFinite, height.isFinite else { return nil }
        return CGSize(width: width, height: height)
    }

    final class Controller: NSSplitViewController {
        let contentHost: NSHostingController<Content>
        let inspectorHost: NSHostingController<Inspector>
        let contentItem: NSSplitViewItem
        let inspectorItem: NSSplitViewItem
        var onVisibilityChange: ((Bool) -> Void)?
        var onInspectorWidthChange: ((CGFloat) -> Void)?
        private var didApplyInitialWidth = false
        private var changingVisibility = false
        private var requestedVisibility: (visible: Bool, animated: Bool)?

        init(content: Content, inspector: Inspector, initiallyVisible: Bool) {
            contentHost = NSHostingController(rootView: content)
            inspectorHost = NSHostingController(rootView: inspector)
            contentHost.sizingOptions = []
            inspectorHost.sizingOptions = []

            contentItem = NSSplitViewItem(viewController: contentHost)
            contentItem.canCollapse = false
            contentItem.minimumThickness = 360
            contentItem.holdingPriority = NSLayoutConstraint.Priority(200)

            inspectorItem = NSSplitViewItem(viewController: inspectorHost)
            inspectorItem.canCollapse = true
            inspectorItem.isCollapsed = !initiallyVisible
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
            addSplitViewItem(contentItem)
            addSplitViewItem(inspectorItem)
        }

        override func viewDidLayout() {
            super.viewDidLayout()
            if !didApplyInitialWidth, !inspectorItem.isCollapsed, splitView.bounds.width >= 500 {
                didApplyInitialWidth = true
                let total = splitView.bounds.width
                splitView.setPosition(max(360, total - 286), ofDividerAt: 0)
            }
            reportInspectorWidth()
        }

        override func splitViewDidResizeSubviews(_ notification: Notification) {
            super.splitViewDidResizeSubviews(notification)
            guard didApplyInitialWidth else { return }
            reportInspectorWidth()
            guard !changingVisibility else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, !changingVisibility else { return }
                onVisibilityChange?(!inspectorItem.isCollapsed)
            }
        }

        private func reportInspectorWidth() {
            let width = inspectorItem.isCollapsed ? 0 : inspectorHost.view.frame.width
            guard width >= 0 else { return }
            DispatchQueue.main.async { [weak self] in
                self?.onInspectorWidthChange?(width)
            }
        }

        func updateVisibility(_ visible: Bool, animated: Bool) {
            requestedVisibility = (visible, animated)
            applyRequestedVisibility()
        }

        private func applyRequestedVisibility() {
            guard !changingVisibility, let visibility = requestedVisibility else { return }
            requestedVisibility = nil
            let collapsed = !visibility.visible
            guard inspectorItem.isCollapsed != collapsed else { return }
            changingVisibility = true
            if visibility.animated && didApplyInitialWidth {
                NSAnimationContext.runAnimationGroup({ context in
                    context.duration = WorkspaceView.panelAnimationDuration
                    context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    context.allowsImplicitAnimation = true
                    inspectorItem.animator().isCollapsed = collapsed
                }, completionHandler: { [weak self] in
                    Task { @MainActor in
                        guard let self else { return }
                        self.changingVisibility = false
                        self.applyRequestedVisibility()
                    }
                })
            } else {
                inspectorItem.isCollapsed = collapsed
                changingVisibility = false
            }
        }
    }
}
