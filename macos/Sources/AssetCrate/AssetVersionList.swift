import AppKit
import AssetCrateCore
import SwiftUI

struct VersionPreviewSource: Identifiable {
    let number: Int
    let url: URL
    var id: Int { number }
}

struct AssetVersionHistorySheet: View {
    let assetID: String
    let index: URL
    @ObservedObject var workspace: Workspace
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let snapshot = workspace.snapshot
        let asset = snapshot?.indexURL == index ? snapshot?.assets.first { $0.id == assetID } : nil
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("版本历史").font(.title2.weight(.semibold))
                    if let asset {
                        Text(asset.name).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer()
                if let snapshot, let asset {
                    Menu(AssetFileAction.updateTitle) {
                        ForEach(AssetFileAction.updateSources, id: \.rawValue) { action in
                            Button(action.title) { performUpdate(action, for: asset) }
                        }
                        if snapshot.originalURL(for: asset) != nil {
                            Divider()
                            Button(AssetFileAction.rereadOriginal.title) { performUpdate(.rereadOriginal, for: asset) }
                        }
                    }
                    .fixedSize()
                    .disabled(workspace.loading)
                    .accessibilityIdentifier("AssetCrate.VersionHistory.Update")
                }
                Button("完成") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(workspace.loading)
            }
            Divider()
            if let snapshot, let asset {
                AssetVersionList(asset: asset, snapshot: snapshot, workspace: workspace)
            } else {
                ContentUnavailableView("素材不可用", systemImage: "clock.arrow.circlepath")
            }
        }
        .padding(20)
        .frame(width: 480, height: 400)
        .interactiveDismissDisabled(workspace.loading)
        .alert(item: $workspace.versionHistoryFeedback) { feedback in
            Alert(title: Text(feedback.title), message: Text(feedback.message), dismissButton: .default(Text("好")))
        }
    }

    private func performUpdate(_ action: AssetFileAction, for asset: LibraryAsset) {
        guard workspace.snapshot?.indexURL == index else { return }
        workspace.performFileAction(action, for: asset, feedbackAt: \.versionHistoryFeedback)
    }
}

private struct AssetVersionList: View {
    let asset: LibraryAsset
    let snapshot: LibrarySnapshot
    @ObservedObject var workspace: Workspace
    @State private var history: AssetVersionHistory?
    @State private var summary: VersionStorageSummary?
    @State private var isChecking = false
    @State private var hasLoaded = false
    @State private var problem: String?
    @State private var preview: VersionPreviewSource?
    @State private var compareRequest: VersionCompareRequest?
    @State private var showCleanup = false
    @State private var reloadToken = 0

    private struct HistoryRequest: Equatable {
        let index: URL
        let vault: URL
        let version: Int?
        let loading: Bool
        let reloadToken: Int
    }

    var body: some View {
        VStack(spacing: 10) {
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let history {
                if history.versions.count >= 2 {
                    HStack(spacing: 8) {
                        if let summary {
                            let total = ByteCountFormatter.string(fromByteCount: summary.totalBytes, countStyle: .file)
                            let reclaimable = ByteCountFormatter.string(fromByteCount: summary.reclaimableBytes, countStyle: .file)
                            Text("共 \(summary.totalVersions) 版 · 快照占用 \(total)（历史可回收 \(reclaimable)）")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        if asset.mediaKind == .image {
                            Button("对比版本…") {
                                if let previous = history.versions.reversed().first(where: { $0.number != history.current }) {
                                    compareRequest = VersionCompareRequest(leftVersion: previous.number, rightVersion: history.current)
                                }
                            }
                            .controlSize(.small)
                            .disabled(workspace.loading || isChecking)
                        }
                        Button("清理历史…") { showCleanup = true }
                            .controlSize(.small)
                            .disabled(workspace.loading || isChecking)
                    }
                }
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(history.versions.reversed()) { version in
                            VersionRowCard(
                                version: version,
                                asset: asset,
                                snapshot: snapshot,
                                loader: workspace.loader,
                                isCurrent: version.number == history.current,
                                canCompare: asset.mediaKind == .image && history.versions.count >= 2 && version.number != history.current,
                                isBusy: workspace.loading || isChecking,
                                isChecking: isChecking,
                                sourceLabel: sourceLabel(version),
                                dateLabel: formattedDate(version.createdAt),
                                sizeLabel: ByteCountFormatter.string(fromByteCount: version.size, countStyle: .file),
                                onPreview: { showPreview(version) },
                                onCompare: {
                                    compareRequest = VersionCompareRequest(leftVersion: version.number, rightVersion: history.current)
                                },
                                onRestore: { workspace.restoreVersion(version, for: asset, in: snapshot.indexURL) },
                                onRemove: { workspace.removeVersion(version, for: asset, in: snapshot.indexURL) }
                            )
                        }
                    }
                }
            } else if !hasLoaded {
                ProgressView("正在读取版本历史…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if problem == nil {
                ContentUnavailableView("暂无版本历史", systemImage: "clock.arrow.circlepath",
                    description: Text("正在建立首个版本，或等待确认工作文件。"))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: HistoryRequest(index: snapshot.indexURL, vault: snapshot.vaultURL,
                                 version: asset.currentVersion, loading: workspace.loading, reloadToken: reloadToken)) {
            guard !workspace.loading else { return }
            let id = asset.id
            let index = snapshot.indexURL
            let result = await Task.detached {
                Result {
                    (try LibraryStore.versionHistory(for: id, in: index),
                     try LibraryStore.versionStorageSummary(for: id, in: index))
                }
            }.value
            guard !Task.isCancelled else { return }
            hasLoaded = true
            switch result {
            case .success(let (value, stats)):
                history = value
                summary = stats
                problem = nil
            case .failure(let error):
                history = nil
                summary = nil
                problem = error.localizedDescription
            }
        }
        .sheet(item: $preview) { source in
            MediaPreview(snapshot: snapshot, asset: asset, loader: workspace.loader, version: source)
        }
        .sheet(item: $compareRequest) { request in
            if let history {
                AssetVersionCompareSheet(asset: asset, snapshot: snapshot, history: history,
                                         loader: workspace.loader, initial: request)
            }
        }
        .sheet(isPresented: $showCleanup) {
            VersionCleanupSheet(index: snapshot.indexURL, assetID: asset.id, title: asset.name) {
                reloadToken += 1
            }
        }
    }

    private func sourceLabel(_ version: AssetVersion) -> String {
        switch version.source {
        case .imported: "导入"
        case .baseline: "已有原件"
        case .file: "文件更新"
        case .clipboard: "剪贴板更新"
        case .reread: "重新读取"
        case .external: "外部保存"
        case .restored: version.restoredFrom.map { "恢复自 v\($0)" } ?? "恢复历史"
        }
    }

    private func formattedDate(_ milliseconds: Int64) -> String {
        let date = Date(timeIntervalSince1970: Double(milliseconds) / 1_000)
        let calendar = Calendar.current
        let time = date.formatted(.dateTime.hour().minute())
        if calendar.isDateInToday(date) {
            return "今天 \(time)"
        }
        if calendar.isDateInYesterday(date) {
            return "昨天 \(time)"
        }
        if calendar.component(.year, from: date) == calendar.component(.year, from: Date()) {
            return date.formatted(.dateTime.month().day().hour().minute())
        }
        return date.formatted(.dateTime.year().month().day().hour().minute())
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
            guard workspace.snapshot?.indexURL == index else { return }
            switch result {
            case .failure(let error):
                problem = error.localizedDescription
            case .success(let url):
                preview = VersionPreviewSource(number: version.number, url: url)
            }
        }
    }
}

private struct VersionRowCard: View {
    let version: AssetVersion
    let asset: LibraryAsset
    let snapshot: LibrarySnapshot
    let loader: ImageLoader
    let isCurrent: Bool
    let canCompare: Bool
    let isBusy: Bool
    let isChecking: Bool
    let sourceLabel: String
    let dateLabel: String
    let sizeLabel: String
    let onPreview: () -> Void
    let onCompare: () -> Void
    let onRestore: () -> Void
    let onRemove: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var hovered = false
    @State private var thumbnail: ImageLoader.RenderedImage?

    private var cardSurface: Color {
        if colorScheme == .dark {
            return Color.white.opacity(hovered ? 0.09 : 0.06)
        }
        return hovered ? Color.black.opacity(0.025) : Color.white
    }

    private var cardBorder: Color {
        if isCurrent {
            return Color.accentColor.opacity(colorScheme == .dark ? 0.42 : 0.35)
        }
        return Color.primary.opacity(colorScheme == .dark ? (hovered ? 0.18 : 0.10) : (hovered ? 0.14 : 0.08))
    }

    private var thumbSurface: Color {
        colorScheme == .dark ? Color.white.opacity(0.06) : Color.black.opacity(0.04)
    }

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onPreview) {
                HStack(spacing: 10) {
                    thumbnailView
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 5) {
                            Text("v\(version.number)")
                                .font(DesignTokens.Typography.calloutSemibold.monospacedDigit())
                                .foregroundStyle(.primary)
                            if isCurrent {
                                Text("当前")
                                    .font(DesignTokens.Typography.captionMedium)
                                    .foregroundStyle(Color.accentColor)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Color.accentColor.opacity(colorScheme == .dark ? 0.20 : 0.12),
                                                in: Capsule())
                            }
                            Text("· \(sourceLabel)")
                                .font(DesignTokens.Typography.callout)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Text("\(dateLabel) · \(sizeLabel)")
                            .font(DesignTokens.Typography.subheadline.monospacedDigit())
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 2)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isChecking)
            .help("点击预览 v\(version.number)")
            .accessibilityLabel("预览 v\(version.number)")

            HStack(spacing: 2) {
                if canCompare {
                    Button(action: onCompare) {
                        Image(systemName: "rectangle.split.2x1")
                            .font(DesignTokens.Typography.callout)
                            .foregroundStyle(hovered ? .primary : .secondary)
                            .frame(width: 24, height: 24)
                            .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(isChecking)
                    .help("与当前版本对比")
                    .accessibilityLabel("将 v\(version.number) 与当前版本对比")
                }

                Button(action: onPreview) {
                    Image(systemName: "eye")
                        .font(DesignTokens.Typography.callout)
                        .foregroundStyle(hovered ? .primary : .secondary)
                        .frame(width: 24, height: 24)
                        .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(isChecking)
                .help("预览 v\(version.number)")
                .accessibilityLabel("预览 v\(version.number)")

                if !isCurrent {
                    Menu {
                        if canCompare {
                            Button("与当前版本对比…", action: onCompare)
                        }
                        Button("恢复此版本…", action: onRestore)
                        Divider()
                        Button("移除历史记录…", role: .destructive, action: onRemove)
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(DesignTokens.Typography.callout)
                            .foregroundStyle(hovered ? .primary : .secondary)
                            .frame(width: 24, height: 24)
                            .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .disabled(isBusy)
                    .help("v\(version.number) 的版本操作")
                    .accessibilityLabel("v\(version.number) 的版本操作")
                }
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(cardSurface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(cardBorder, lineWidth: 1)
        )
        .onHover { hovered = $0 }
        .task(id: "\(asset.id)-\(version.number)-\(version.sha256)") {
            guard asset.mediaKind == .image else { return }
            let id = asset.id
            let index = snapshot.indexURL
            let number = version.number
            let mime = asset.mimeType
            let url = await Task.detached(priority: .utility) {
                try? LibraryStore.versionPreviewURL(for: id, version: number, in: index)
            }.value
            guard !Task.isCancelled, let url else { return }
            let rendered = await loader.preview(url, mime: mime, maxPixels: 96)
            if !Task.isCancelled { thumbnail = rendered }
        }
    }

    private var thumbnailView: some View {
        ZStack {
            if thumbnail?.hasTransparency == true {
                CheckerboardTile()
            } else {
                thumbSurface
            }
            if let thumbnail {
                Image(decorative: thumbnail.image, scale: 1)
                    .resizable()
                    .scaledToFit()
                    .padding(2)
            } else {
                Image(systemName: asset.mediaKind.symbol)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: 34, height: 34)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.08), lineWidth: 0.5)
        )
    }
}

private struct CheckerboardTile: View {
    var body: some View {
        Canvas { context, size in
            let unit = 6.0
            let rows = Int(ceil(size.height / unit))
            let columns = Int(ceil(size.width / unit))
            var tiles = Path()
            for row in 0..<rows {
                for column in stride(from: row % 2, to: columns, by: 2) {
                    tiles.addRect(CGRect(x: Double(column) * unit, y: Double(row) * unit,
                                         width: unit, height: unit))
                }
            }
            context.fill(tiles, with: .color(.gray.opacity(0.24)))
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }
}
