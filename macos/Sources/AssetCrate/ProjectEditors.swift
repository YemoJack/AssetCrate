import AssetCrateCore
import SwiftUI

enum ProjectDraft: Identifiable {
    case newProject
    case rename(LibraryProject)
    case newCategory(String, String?)
    case editCategory(LibraryCategory)

    var id: String {
        switch self {
        case .newProject: return "newProject"
        case .rename(let project): return "rename-\(project.id)"
        case let .newCategory(id, parent): return "newCategory-\(id)-\(parent ?? "")"
        case .editCategory(let category): return "edit-\(category.id)"
        }
    }

    var title: String {
        switch self {
        case .newProject: return "新建项目"
        case .rename: return "重命名项目"
        case .newCategory: return "新建分类"
        case .editCategory: return "编辑分类"
        }
    }
}

struct ProjectEditor: View {
    let draft: ProjectDraft
    let snapshot: LibrarySnapshot
    let save: (ProjectChange) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var parent: String?
    @State private var defaults = false

    init(draft: ProjectDraft, snapshot: LibrarySnapshot, save: @escaping (ProjectChange) -> Void) {
        self.draft = draft
        self.snapshot = snapshot
        self.save = save
        switch draft {
        case .rename(let project):
            _name = State(initialValue: project.name)
            _parent = State(initialValue: nil)
        case .editCategory(let category):
            _name = State(initialValue: category.name)
            _parent = State(initialValue: category.parentID)
        case .newCategory(_, let parent):
            _name = State(initialValue: "")
            _parent = State(initialValue: parent)
        case .newProject:
            _name = State(initialValue: "")
            _parent = State(initialValue: nil)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(draft.title).font(.headline)
            TextField("名称", text: $name)
            if case .newProject = draft { Toggle("添加角色、场景、UI、参考分类", isOn: $defaults) }
            if let projectID {
                Picker("上级分类", selection: $parent) {
                    Text("项目根目录").tag(String?.none)
                    ForEach(snapshot.categories.filter { $0.projectID == projectID && $0.id != editingID }) { category in
                        Text(snapshot.categoryPath(category)).tag(Optional(category.id))
                    }
                }
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存", action: submit)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 360)
    }

    private var editingID: String? {
        if case .editCategory(let category) = draft { return category.id }
        return nil
    }

    private var projectID: String? {
        switch draft {
        case .newCategory(let id, _): return id
        case .editCategory(let category): return category.projectID
        default: return nil
        }
    }

    private func submit() {
        let change: ProjectChange
        switch draft {
        case .newProject: change = .create(name: name, defaults: defaults)
        case .rename(let project): change = .rename(project: project.id, name: name)
        case .newCategory(let project, _): change = .createCategory(project: project, parent: parent, name: name)
        case .editCategory(let category):
            change = .editCategory(project: category.projectID, category: category.id, parent: parent, name: name)
        }
        dismiss()
        save(change)
    }
}

struct AssignmentDraft: Identifiable {
    let id = UUID()
    let assets: Set<String>?
    let target: ProjectPlacement?
}

struct ProjectAssignment: View {
    let draft: AssignmentDraft
    let snapshot: LibrarySnapshot
    let save: (Set<String>, [ProjectPlacement]) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var assets: Set<String>
    @State private var placements: [String: ProjectPlacement]
    @State private var query = ""
    @State private var filter: LibraryScope = .all
    @State private var selectedTag: String?

    init(draft: AssignmentDraft, snapshot: LibrarySnapshot, save: @escaping (Set<String>, [ProjectPlacement]) -> Void) {
        self.draft = draft
        self.snapshot = snapshot
        self.save = save
        _assets = State(initialValue: draft.assets ?? [])
        var initial: [String: ProjectPlacement] = [:]
        if let target = draft.target { initial[target.projectID] = target }
        else if let ids = draft.assets, ids.count == 1, let id = ids.first {
            for member in snapshot.memberships where member.assetID == id {
                if snapshot.projects.contains(where: { $0.id == member.projectID && !$0.archived }) {
                    initial[member.projectID] = ProjectPlacement(member.projectID, member.categoryID)
                }
            }
        }
        _placements = State(initialValue: initial)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(draft.assets == nil ? "从素材库添加" : "归类素材").font(.headline)
            if draft.assets == nil {
                HStack {
                    TextField("搜索素材", text: $query)
                    Picker("范围", selection: $filter) {
                        Text("全部").tag(LibraryScope.all)
                        Text("未归类").tag(LibraryScope.unassigned)
                    }.labelsHidden()
                    Picker("标签", selection: $selectedTag) {
                        Text("所有标签").tag(String?.none)
                        ForEach(Set(snapshot.assets.flatMap(\.tags)).sorted(), id: \.self) {
                            Text($0).tag(Optional($0))
                        }
                    }.labelsHidden()
                }
                List(snapshot.matching(filter, query: query).filter { asset in
                    selectedTag.map(asset.tags.contains) ?? true
                }, selection: $assets) { asset in
                    Text(asset.name).tag(asset.id)
                }
                .frame(minHeight: 160)
            }
            if draft.target == nil {
                ScrollView {
                    VStack {
                        ForEach(snapshot.projects.filter { !$0.archived }) { project in
                            HStack {
                                Toggle(project.name, isOn: Binding(
                                    get: { placements[project.id] != nil },
                                    set: { enabled in
                                        placements[project.id] = enabled ? preferredPlacement(project.id) : nil
                                    }
                                ))
                                Spacer()
                                if placements[project.id] != nil {
                                    Picker("分类", selection: Binding<String?>(
                                        get: { placements[project.id]?.categoryID },
                                        set: { placements[project.id] = ProjectPlacement(project.id, $0) }
                                    )) {
                                        Text("项目内未分类").tag(String?.none)
                                        ForEach(snapshot.categories.filter { $0.projectID == project.id }) { category in
                                            Text(snapshot.categoryPath(category)).tag(Optional(category.id))
                                        }
                                    }
                                    .labelsHidden()
                                    .frame(maxWidth: 225)
                                }
                            }
                        }
                    }
                }
                .frame(maxHeight: 290)
            }
            HStack {
                Text("已选 \(assets.count) 项").foregroundStyle(.secondary)
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(draft.assets == nil ? "添加" : "更新归属") {
                    dismiss()
                    save(assets, Array(placements.values))
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(assets.isEmpty || placements.isEmpty)
            }
        }
        .padding(20)
        .frame(minWidth: 430)
    }

    private func preferredPlacement(_ project: String) -> ProjectPlacement {
        let existing = Set(snapshot.memberships.filter { $0.projectID == project && assets.contains($0.assetID) }
            .map(\.categoryID))
        return ProjectPlacement(project, existing.count == 1 ? existing.first ?? nil : nil)
    }
}

extension LibrarySnapshot {
    func categoryPath(_ category: LibraryCategory) -> String {
        var names = [category.name]
        var seen: Set<String> = [category.id]
        var current = category.parentID
        while let id = current, seen.insert(id).inserted, let parent = categories.first(where: { $0.id == id }) {
            names.append(parent.name)
            current = parent.parentID
        }
        return names.reversed().joined(separator: " / ")
    }
}
