import AppKit
import AssetCrateCore
import SwiftUI

struct ProjectSyncDraft: Identifiable, Sendable {
    let id = UUID()
    let index: URL
    let projectId: String
    let categoryId: String?
    let title: String
}

struct ProjectSyncSheet: View {
    let draft: ProjectSyncDraft
    @Environment(\.dismiss) private var dismiss
    @State private var destination: String?
    @State private var manifest: ResourceManifestFormat?
    @State private var preview: ProjectSyncPreview?
    @State private var result: IncrementalProjectSyncResult?
    @State private var overwritten: Set<String> = []
    @State private var busy = false
    @State private var message: String?
    @State private var confirmation: Confirmation?

    private enum Confirmation: String, Identifiable {
        case overwrite, clearRemoved, reset
        var id: Self { self }
    }

    private var request: ProjectSyncRequest? {
        destination.map {
            ProjectSyncRequest(projectId: draft.projectId, categoryId: draft.categoryId, destination: $0, manifest: manifest)
        }
    }

    private var displayedEntries: [ProjectSyncPreview.Entry] {
        guard let entries = preview?.entries else { return [] }
        let grouped = Dictionary(grouping: entries, by: \.status)
        return [.conflict, .added, .updated, .unchanged, .removed].flatMap { grouped[$0] ?? [] }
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
            VStack(alignment: .leading, spacing: 4) {
                Text("同步素材到工程").font(.title2.weight(.semibold))
                Text(draft.title).foregroundStyle(.secondary)
            }
            HStack {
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
                    refresh()
                })) {
                    Text("不生成").tag(nil as ResourceManifestFormat?)
                    ForEach(ResourceManifestFormat.allCases, id: \.self) { format in
                        Text(format.label).tag(Optional(format))
                    }
                }
                .frame(maxWidth: 230)
                Spacer()
                if preview?.entries.contains(where: { $0.status == .removed }) == true {
                    Button("清理已移出记录…") { confirmation = .clearRemoved }
                }
                if preview?.hasDeliveryRecords == true {
                    Button("重置该目录同步记录…") { confirmation = .reset }
                }
                if result == nil {
                    Button("刷新预览") { refresh() }.disabled(request == nil)
                }
            }
            .disabled(busy)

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
                    Button("重新预览") { refresh() }.disabled(busy)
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
        .frame(width: 700, height: 540)
        .interactiveDismissDisabled(busy)
        .task { loadPreference() }
        .alert(item: $confirmation) { confirmation in
            switch confirmation {
            case .overwrite:
                Alert(title: Text("覆盖 \(overwritten.count) 个工程文件？"),
                      message: Text("将用库内已确认的版本替换预览中勾选的目标文件。"),
                      primaryButton: .destructive(Text("同步并覆盖"), action: apply),
                      secondaryButton: .cancel())
            case .clearRemoved:
                Alert(title: Text("清理已移出范围的同步记录？"),
                      message: Text("工程文件和资源清单会保留。之后若有素材使用这些路径，将按初次同步的规则校验。"),
                      primaryButton: .destructive(Text("清理记录"), action: clearRemoved),
                      secondaryButton: .cancel())
            case .reset:
                Alert(title: Text("重置该目录同步记录？"),
                      message: Text("下次同步将按当前项目和分类路径计算。工程文件、资源清单和目标目录设置会保留。"),
                      primaryButton: .destructive(Text("重置记录"), action: reset),
                      secondaryButton: .cancel())
            }
        }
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
        let versions = [entry.sourceVersion.map { "库内 v\($0)" }, engineeringVersion]
            .compactMap { $0 }
        return HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(entry.name).fontWeight(.medium)
                    Text(entry.status.label).font(.caption)
                        .foregroundStyle(entry.status == .conflict ? Color.orange : Color.secondary)
                }
                Text(path).font(.caption).foregroundStyle(.secondary).lineLimit(2).textSelection(.enabled).help(path)
                if !versions.isEmpty {
                    Text(versions.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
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
        refresh()
    }

    private func loadPreference() {
        let draft = draft
        run({
            try LibraryStore.projectSyncPreference(projectId: draft.projectId, categoryId: draft.categoryId, in: draft.index)
        }, onSuccess: { preference in
            guard let preference else { return }
            destination = preference.destination
            manifest = preference.manifest
            refresh(remember: false)
        })
    }

    private func refresh(remember: Bool = true) {
        guard let request, !busy else { return }
        preview = nil
        result = nil
        overwritten.removeAll()
        let index = draft.index
        run({
            let checked = try LibraryStore.previewProjectSync(request, in: index)
            do {
                if remember { try LibraryStore.rememberProjectSyncPreference(checked, in: index) }
                return (checked, nil as String?)
            } catch {
                return (checked, "暂时无法保存同步设置。\(error.localizedDescription)")
            }
        }, onSuccess: { checked, warning in
            preview = checked
            destination = checked.request.destination
            message = warning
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
        run({ try LibraryStore.resetProjectSync(request, in: index) }, onSuccess: { _ in refresh() })
    }

    private func clearRemoved() {
        guard let preview else { return }
        let index = draft.index
        run({ try LibraryStore.clearRemovedProjectSyncRecords(preview, in: index) }, onSuccess: { _ in refresh() })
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
