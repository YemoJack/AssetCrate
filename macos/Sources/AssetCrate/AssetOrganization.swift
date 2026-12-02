import AssetCrateCore
import SwiftUI

struct AssetOrganization: View {
    let snapshot: LibrarySnapshot
    let asset: LibraryAsset
    let leadingInset: CGFloat
    @ObservedObject var workspace: Workspace
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var choosingTags = false
    @State private var choosingFolders = false

    private var memberships: [LibraryMembership] {
        snapshot.memberships.filter { $0.assetID == asset.id }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                heading("标签")
                ChipLayout {
                    ForEach(asset.tags, id: \.self) { tag in
                        HStack(spacing: 2) {
                            Text(tag)
                                .lineLimit(1)
                                .padding(.leading, 8)
                            removeButton("移除标签 \(tag)") {
                                workspace.edit([.removeTag(tag)], ids: [asset.id])
                            }
                        }
                        .font(DesignTokens.Typography.callout)
                        .background(chipFill, in: RoundedRectangle(cornerRadius: DesignTokens.Metrics.compactCornerRadius, style: .continuous))
                        .overlay {
                            if contrast == .increased {
                                RoundedRectangle(cornerRadius: DesignTokens.Metrics.compactCornerRadius, style: .continuous)
                                    .strokeBorder(DesignTokens.borderStroke(colorScheme: colorScheme, contrast: contrast), lineWidth: 1)
                            }
                        }
                        .help(tag)
                    }
                    addButton("添加标签", showing: $choosingTags)
                }
                .overlay(alignment: .leading) {
                    pickerAnchor(showing: $choosingTags) {
                        InspectorTagPicker(assetID: asset.id, index: snapshot.indexURL, workspace: workspace)
                    }
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                heading("项目归属")
                ChipLayout {
                    ForEach(memberships, id: \.projectID) { membership in
                        if let project = snapshot.projects.first(where: { $0.id == membership.projectID }) {
                            folderChip(membership, in: project)
                        }
                    }
                    addButton("选择项目与分类", showing: $choosingFolders)
                }
                .overlay(alignment: .leading) {
                    pickerAnchor(showing: $choosingFolders) {
                        InspectorFolderPicker(assetID: asset.id, index: snapshot.indexURL, workspace: workspace)
                    }
                }
            }
        }
    }

    private var chipFill: Color {
        DesignTokens.chipFill(colorScheme: colorScheme, contrast: contrast)
    }

    private func pickerAnchor<Content: View>(showing: Binding<Bool>,
                                             @ViewBuilder content: @escaping () -> Content) -> some View {
        Color.clear
            .frame(width: 1, height: 1)
            .allowsHitTesting(false)
            .popover(isPresented: showing, attachmentAnchor: .point(.leading), arrowEdge: .leading, content: content)
            .offset(x: -leadingInset)
    }

    private func heading(_ title: String) -> some View {
        Text(title)
            .font(DesignTokens.Typography.calloutMedium)
            .foregroundStyle(.secondary)
    }

    private func addButton(_ title: String, showing: Binding<Bool>) -> some View {
        Button { showing.wrappedValue = true } label: {
            Image(systemName: "plus")
                .font(DesignTokens.Typography.calloutMedium)
                .foregroundStyle(.secondary)
                .frame(width: 30, height: 30)
                .background(chipFill, in: RoundedRectangle(cornerRadius: DesignTokens.Metrics.compactCornerRadius, style: .continuous))
        }
        .buttonStyle(HoverButtonStyle())
        .help(title)
        .accessibilityLabel(title)
        .disabled(workspace.loading)
    }

    private func removeButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(DesignTokens.Typography.compactIcon)
                .foregroundStyle(.secondary)
                .frame(width: 25, height: 30)
        }
        .buttonStyle(HoverButtonStyle())
        .help(title)
        .accessibilityLabel(title)
        .disabled(workspace.loading)
    }

    private func folderChip(_ membership: LibraryMembership, in project: LibraryProject) -> some View {
        let category = snapshot.categories.first { $0.id == membership.categoryID && $0.projectID == project.id }
        let title = category.map { "\(project.name) / \($0.name)" } ?? project.name
        let fullPath = project.name + " / " + (category.map(snapshot.categoryPath) ?? "未分类")
        return HStack(spacing: 1) {
            Button {
                workspace.scope = category.map { .category(project.id, $0.id) } ?? .uncategorized(project.id)
            } label: {
                Label(title, systemImage: "folder")
                    .labelStyle(.titleAndIcon)
                    .font(DesignTokens.Typography.callout)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.leading, 8)
                    .padding(.trailing, 3)
                    .frame(minHeight: 30)
            }
            .buttonStyle(HoverButtonStyle())
            .help(fullPath)
            .accessibilityLabel(fullPath)
            if !project.archived {
                removeButton("从 \(project.name) 移除归属") {
                    workspace.change(.unassign(assets: [asset.id], project: project.id))
                }
            }
        }
        .background(Color.accentColor.opacity(contrast == .increased ? 0.22 : (colorScheme == .dark ? 0.12 : 0.08)),
                    in: RoundedRectangle(cornerRadius: DesignTokens.Metrics.compactCornerRadius, style: .continuous))
        .overlay {
            if contrast == .increased {
                RoundedRectangle(cornerRadius: DesignTokens.Metrics.compactCornerRadius, style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(0.6), lineWidth: 1)
            }
        }
    }
}

private struct InspectorTagPicker: View {
    let assetID: String
    let index: URL
    @ObservedObject var workspace: Workspace
    @AppStorage("recentInspectorTags") private var recentData = Data()
    @State private var query = ""
    @State private var pending: Set<String> = []

    private var library: LibrarySnapshot? {
        guard let library = workspace.snapshot, library.indexURL == index else { return nil }
        return library
    }

    var body: some View {
        let knownTags = Set(library?.assets.flatMap(\.tags) ?? [])
        let known = knownTags.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        let selected = Set(library?.assets.first { $0.id == assetID }?.tags ?? [])
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let recent = term.isEmpty ? Array(recentTags.filter(knownTags.contains).prefix(6)) : []
        let browseTitle = recent.isEmpty ? "全部标签" : "其他标签"
        let choices = term.isEmpty ? known.filter { !recent.contains($0) }
            : known.filter { $0.localizedCaseInsensitiveContains(term) }
        let additions = newTags(known: known, selected: selected)
        let addTitle: String? = switch additions.count {
        case 0: nil
        case 1 where choices.contains(additions[0]): nil
        case 1 where knownTags.contains(additions[0]): "添加「\(additions[0])」"
        case 1: "新建并添加「\(additions[0])」"
        default: "添加 \(additions.count) 个标签"
        }

        InspectorPicker(placeholder: "搜索或创建标签", query: $query, submit: {
            add(additions)
        }) {
            if !recent.isEmpty { tagSection("最近使用", tags: recent, selected: selected) }
            if !choices.isEmpty {
                tagSection(term.isEmpty ? browseTitle : "搜索结果", tags: choices, selected: selected)
            }
            if let addTitle {
                Button {
                    add(additions)
                } label: {
                    Label(addTitle, systemImage: "plus.circle")
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                        .padding(.horizontal, 8)
                }
                .buttonStyle(HoverButtonStyle())
                .foregroundStyle(Color.accentColor)
                .disabled(library == nil || workspace.loading)
            } else if choices.isEmpty && recent.isEmpty {
                Text(term.isEmpty ? "输入名称创建标签。支持用逗号分隔多个标签。" : "没有匹配的标签")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(8)
            }
        }
    }

    private var recentTags: [String] {
        (try? JSONDecoder().decode([String].self, from: recentData)) ?? []
    }

    private func tagSection(_ title: String, tags: [String], selected: Set<String>) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption.weight(.medium)).foregroundStyle(.secondary).padding(.horizontal, 8)
            ForEach(tags, id: \.self) { tag in
                let attached = selected.contains(tag)
                InspectorChoice(title: tag, icon: "tag", selected: attached) {
                    if attached {
                        update(.removeTag(tag), tags: [tag], remember: false)
                    } else {
                        update(.addTags([tag]), tags: [tag], remember: true)
                    }
                }
                .disabled(pending.contains(tag) || workspace.loading || library == nil)
            }
        }
    }

    private func newTags(known: [String], selected: Set<String>) -> [String] {
        var seen = selected
        return query.components(separatedBy: CharacterSet(charactersIn: ",，、").union(.newlines))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .map { term in known.first { $0.localizedCaseInsensitiveCompare(term) == .orderedSame } ?? term }
            .filter { !pending.contains($0) && seen.insert($0).inserted }
    }

    private func add(_ tags: [String]) {
        guard !tags.isEmpty, !workspace.loading, library != nil else { return }
        update(.addTags(tags), tags: tags, remember: true)
        query = ""
    }

    private func update(_ change: AssetChange, tags: [String], remember: Bool) {
        guard !workspace.loading, library != nil else { return }
        pending.formUnion(tags)
        workspace.edit([change], ids: [assetID], onFailure: {
            pending.subtract(tags)
        }) {
            pending.subtract(tags)
            if remember {
                let history = Array((tags + recentTags.filter { !tags.contains($0) }).prefix(40))
                if let data = try? JSONEncoder().encode(history) { recentData = data }
            }
        }
    }
}

private struct InspectorFolderPicker: View {
    let assetID: String
    let index: URL
    @ObservedObject var workspace: Workspace
    @State private var query = ""

    var body: some View {
        let library = workspace.snapshot.flatMap { $0.indexURL == index ? $0 : nil }
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let groups = library.map { self.groups(in: $0, matching: term) } ?? []
        let memberships = library?.memberships.filter { $0.assetID == assetID } ?? []

        InspectorPicker(placeholder: "搜索项目或分类", query: $query, submit: {
            let choices = groups.flatMap(\.folders)
            if !term.isEmpty, choices.count == 1, let folder = choices.first,
               !contains(folder, in: memberships) { toggle(folder, in: memberships) }
        }) {
            if groups.isEmpty {
                Text(term.isEmpty ? "请先从侧栏创建项目。" : "没有匹配的项目或分类")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(8)
            }
            ForEach(groups) { group in
                VStack(alignment: .leading, spacing: 3) {
                    Text(group.project.name)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                    ForEach(group.folders) { folder in
                        InspectorChoice(title: folder.path, icon: "folder", selected: contains(folder, in: memberships)) {
                            toggle(folder, in: memberships)
                        }
                        .help("\(group.project.name) / \(folder.path)")
                        .accessibilityLabel("\(group.project.name) / \(folder.path)")
                        .disabled(workspace.loading)
                    }
                }
            }
        }
    }

    private struct Folder: Identifiable {
        let projectID: String
        let categoryID: String?
        let path: String
        var id: String { categoryID ?? projectID }
    }

    private struct Group: Identifiable {
        let project: LibraryProject
        let folders: [Folder]
        var id: String { project.id }
    }

    private func groups(in library: LibrarySnapshot, matching term: String) -> [Group] {
        let categoriesByProject = Dictionary(grouping: library.categories, by: \.projectID)
        return library.projects.filter { !$0.archived }.compactMap { project in
            let matchesProject = term.isEmpty || project.name.localizedCaseInsensitiveContains(term)
            let categories = (categoriesByProject[project.id] ?? []).map { category in
                Folder(projectID: project.id, categoryID: category.id, path: library.categoryPath(category))
            }.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
            let uncategorized = Folder(projectID: project.id, categoryID: nil, path: "未分类")
            let folders = ([uncategorized] + categories).filter {
                matchesProject || $0.path.localizedCaseInsensitiveContains(term)
                    || (project.name + " / " + $0.path).localizedCaseInsensitiveContains(term)
            }
            return folders.isEmpty ? nil : Group(project: project, folders: folders)
        }
    }

    private func contains(_ folder: Folder, in memberships: [LibraryMembership]) -> Bool {
        memberships.contains { $0.projectID == folder.projectID && $0.categoryID == folder.categoryID }
    }

    private func toggle(_ folder: Folder, in memberships: [LibraryMembership]) {
        guard workspace.snapshot?.indexURL == index, !workspace.loading else { return }
        if contains(folder, in: memberships) {
            workspace.change(.unassign(assets: [assetID], project: folder.projectID))
        } else {
            workspace.change(.assign(assets: [assetID], to: [ProjectPlacement(folder.projectID, folder.categoryID)]))
        }
    }
}

private struct InspectorPicker<Choices: View>: View {
    let placeholder: String
    @Binding var query: String
    let submit: () -> Void
    @ViewBuilder let choices: () -> Choices
    @FocusState private var searching: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(placeholder, text: $query)
                    .textFieldStyle(.plain)
                    .focused($searching)
                    .onSubmit(submit)
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                            .frame(width: 25, height: 25)
                    }
                    .buttonStyle(HoverButtonStyle())
                    .accessibilityLabel("清除搜索")
                }
            }
            .frame(minHeight: 32)
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) { choices() }
                    .padding(7)
            }
        }
        .frame(width: 318, height: 285)
        .defaultFocus($searching, true)
    }
}

private struct InspectorChoice: View {
    let title: String
    let icon: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: selected ? "checkmark" : icon)
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                    .frame(width: 15)
                Text(title)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
            }
            .font(.system(size: 12))
            .frame(minHeight: 29)
            .padding(.horizontal, 8)
            .background(selected ? Color.accentColor.opacity(0.13) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(HoverButtonStyle())
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(title)
    }
}
