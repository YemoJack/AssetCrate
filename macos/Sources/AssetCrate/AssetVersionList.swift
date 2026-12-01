import AssetCrateCore
import SwiftUI

struct VersionPreviewSource: Identifiable {
    let number: Int
    let url: URL
    var id: Int { number }
}

struct AssetVersionList: View {
    let asset: LibraryAsset
    let snapshot: LibrarySnapshot
    @ObservedObject var workspace: Workspace
    @State private var expanded = false
    @State private var history: AssetVersionHistory?
    @State private var isChecking = false
    @State private var problem: String?
    @State private var preview: VersionPreviewSource?

    private struct HistoryRequest: Equatable {
        let index: URL
        let vault: URL
        let version: Int?
        let expanded: Bool
        let loading: Bool
    }

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 10) {
                if let problem {
                    Text(problem).foregroundStyle(.secondary).textSelection(.enabled)
                }
                if let history {
                    ForEach(history.versions.reversed()) { version in
                        versionRow(version, isCurrent: version.number == history.current)
                    }
                } else if asset.currentVersion == nil {
                    Text("正在建立首个版本，或等待确认工作文件。").foregroundStyle(.secondary)
                }
            }
            .padding(.top, 8)
        } label: {
            HStack {
                Text("版本历史").fontWeight(.medium)
                if let version = asset.currentVersion {
                    Text("v\(version)").foregroundStyle(.secondary)
                }
            }
        }
        .font(.callout)
        .task(id: HistoryRequest(index: snapshot.indexURL, vault: snapshot.vaultURL, version: asset.currentVersion,
                                 expanded: expanded, loading: workspace.loading)) {
            guard expanded, !workspace.loading else { return }
            let result = await Task.detached {
                Result { try LibraryStore.versionHistory(for: asset.id, in: snapshot.indexURL) }
            }.value
            guard !Task.isCancelled else { return }
            switch result {
            case .success(let value):
                history = value
                problem = nil
            case .failure(let error):
                history = nil
                problem = error.localizedDescription
            }
        }
        .sheet(item: $preview) { source in
            MediaPreview(snapshot: snapshot, asset: asset, loader: workspace.loader, version: source)
        }
    }

    private func versionRow(_ version: AssetVersion, isCurrent: Bool) -> some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    Text("v\(version.number)").fontWeight(.medium)
                    if isCurrent { Text("当前").foregroundStyle(.secondary) }
                }
                Text(sourceLabel(version))
                Text(Date(timeIntervalSince1970: Double(version.createdAt) / 1_000), format: .dateTime.year().month().day().hour().minute())
                Text(ByteCountFormatter.string(fromByteCount: version.size, countStyle: .file))
            }
            .font(.caption)
            Spacer(minLength: 4)
            Button("预览") { showPreview(version) }
                .accessibilityLabel("预览 v\(version.number)")
                .disabled(isChecking)
            if !isCurrent {
                Menu {
                    Button("恢复此版本…") { workspace.restoreVersion(version, for: asset) }
                    Button("移除历史记录…", role: .destructive) { workspace.removeVersion(version, for: asset) }
                } label: {
                    Image(systemName: "ellipsis.circle").accessibilityLabel("v\(version.number) 的版本操作")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(workspace.loading || isChecking)
            }
        }
        .controlSize(.small)
        .padding(.vertical, 4)
    }

    private func sourceLabel(_ version: AssetVersion) -> String {
        switch version.source {
        case .imported: "导入"
        case .baseline: "已有原件"
        case .file: "文件更新"
        case .clipboard: "剪贴板更新"
        case .reread: "手动重新读取"
        case .external: "外部应用保存"
        case .restored: version.restoredFrom.map { "恢复自 v\($0)" } ?? "恢复历史"
        }
    }

    private func showPreview(_ version: AssetVersion) {
        isChecking = true
        problem = nil
        let id = asset.id
        let index = snapshot.indexURL
        Task {
            defer { isChecking = false }
            let result = await Task.detached(priority: .userInitiated) {
                Result { try LibraryStore.versionPreviewURL(for: id, version: version.number, in: index) }
            }.value
            guard workspace.snapshot?.indexURL == index, workspace.selection.contains(id) else { return }
            switch result {
            case .failure(let error):
                problem = error.localizedDescription
            case .success(let url):
                switch asset.mediaKind {
                case .image, .document:
                    if !workspace.quickLook.show(url, title: "\(asset.name) · v\(version.number)") {
                        problem = "无法打开 Quick Look。"
                    }
                default:
                    preview = VersionPreviewSource(number: version.number, url: url)
                }
            }
        }
    }
}
