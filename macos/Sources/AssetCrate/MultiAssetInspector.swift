import AppKit
import AssetCrateCore
import SwiftUI

struct MultiAssetInspector: View {
    let snapshot: LibrarySnapshot
    let assets: [LibraryAsset]
    let loader: ImageLoader
    @ObservedObject var workspace: Workspace
    let onAssign: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var thumbnails: [String: ImageLoader.RenderedImage] = [:]
    @State private var showingTagPopover = false
    @State private var newTagInput = ""

    private var ids: Set<String> { Set(assets.map(\.id)) }
    private var totalSize: Int64 { assets.reduce(Int64(0)) { $0 + $1.size } }

    private var fieldSurface: Color {
        DesignTokens.surfaceFill(colorScheme: colorScheme, contrast: contrast)
    }

    private var borderStroke: Color {
        DesignTokens.borderStroke(colorScheme: colorScheme, contrast: contrast)
    }

    private var previewSurface: Color {
        DesignTokens.previewStageFill(colorScheme: colorScheme, contrast: contrast)
    }

    private var chipFill: Color {
        DesignTokens.chipFill(colorScheme: colorScheme, contrast: contrast)
    }

    private var commonRating: Int? {
        let ratings = Set(assets.map(\.rating))
        return ratings.count == 1 ? ratings.first : nil
    }

    private var allFavorited: Bool {
        !assets.isEmpty && assets.allSatisfy(\.favorite)
    }

    private var someFavorited: Bool {
        assets.contains(where: \.favorite) && !allFavorited
    }

    private var kindSummary: String {
        let grouped = Dictionary(grouping: assets, by: \.mediaKind)
        let parts = AssetMediaKind.allCases.compactMap { kind -> String? in
            guard let count = grouped[kind]?.count, count > 0 else { return nil }
            return "\(kind.label) \(count)"
        }
        let sizeText = ByteCountFormatter.string(fromByteCount: totalSize, countStyle: .file)
        return ([sizeText] + parts).joined(separator: " · ")
    }

    private var tagEntries: [(tag: String, count: Int)] {
        var counts: [String: Int] = [:]
        for asset in assets {
            for tag in Set(asset.tags) {
                counts[tag, default: 0] += 1
            }
        }
        return counts.map { (tag: $0.key, count: $0.value) }.sorted { lhs, rhs in
            if lhs.count != rhs.count { return lhs.count > rhs.count }
            return lhs.tag.localizedStandardCompare(rhs.tag) == .orderedAscending
        }
    }

    private var projectEntries: [(project: LibraryProject, count: Int)] {
        var assetIDsByProject: [String: Set<String>] = [:]
        for membership in snapshot.memberships where ids.contains(membership.assetID) {
            assetIDsByProject[membership.projectID, default: []].insert(membership.assetID)
        }
        return snapshot.projects.compactMap { project in
            guard let count = assetIDsByProject[project.id]?.count, count > 0 else { return nil }
            return (project: project, count: count)
        }
    }

    private var activeScopeProject: LibraryProject? {
        guard let projectID = workspace.scope.projectID,
              let project = snapshot.projects.first(where: { $0.id == projectID && !$0.archived }) else { return nil }
        return project
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                collageCard

                VStack(alignment: .leading, spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("已选 \(assets.count) 项素材")
                            .font(DesignTokens.Typography.inspectorTitle)
                            .monospacedDigit()
                        Text(kindSummary)
                            .font(DesignTokens.Typography.callout)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .lineLimit(2)
                    }

                    batchRatingRow
                    batchActionsBar
                }

                batchTagsSection
                batchProjectsSection
                deleteSection
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 20)
            .background(DisableScrollAutoInsets())
        }
        .contentMargins(.top, 0, for: .scrollContent)
        .task(id: Array(assets.prefix(3).map(\.id))) {
            let sample = Array(assets.prefix(3))
            var loaded: [String: ImageLoader.RenderedImage] = [:]
            for asset in sample {
                if let cached = loader.cachedThumbnail(for: .init(asset)) {
                    loaded[asset.id] = cached
                } else if let rendered = await loader.thumbnail(for: asset, in: snapshot) {
                    loaded[asset.id] = rendered
                }
                guard !Task.isCancelled else { return }
            }
            thumbnails = loaded
        }
    }

    private var collageCard: some View {
        let sample = Array(assets.prefix(3))
        return ZStack {
            previewSurface
            HStack(spacing: 8) {
                ForEach(sample) { asset in
                    ZStack {
                        Color(nsColor: .controlBackgroundColor)
                        if let rendered = thumbnails[asset.id] {
                            Image(decorative: rendered.image, scale: 1)
                                .resizable()
                                .scaledToFit()
                                .padding(4)
                        } else {
                            Image(systemName: asset.mediaKind.symbol)
                                .font(.system(size: 20))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(borderStroke, lineWidth: 1)
                    )
                }
            }
            .padding(10)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 124)
        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Metrics.cardCornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Metrics.cardCornerRadius, style: .continuous)
                .strokeBorder(borderStroke, lineWidth: 1)
        )
        .accessibilityHidden(true)
    }

    private var batchRatingRow: some View {
        HStack {
            HStack(spacing: 3) {
                ForEach(1...5, id: \.self) { score in
                    let filled = (commonRating ?? 0) >= score
                    Button {
                        let target = commonRating == score ? 0 : score
                        workspace.edit([.rating(target)], ids: ids)
                    } label: {
                        Image(systemName: filled ? "star.fill" : "star")
                            .font(DesignTokens.Typography.body)
                            .foregroundStyle(filled ? Color.accentColor : Color.secondary.opacity(0.65))
                            .frame(width: 24, height: 30)
                    }
                    .buttonStyle(HoverButtonStyle())
                    .accessibilityLabel("批量评为 \(score) 星")
                    .help("将所选 \(assets.count) 项评为 \(score) 星")
                }
            }
            if commonRating == nil {
                Text("混合")
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(.tertiary)
            }
            Spacer()
            Button {
                workspace.edit([.favorite(!allFavorited)], ids: ids)
            } label: {
                Image(systemName: allFavorited ? "heart.fill" : (someFavorited ? "heart.lefthalf.filled" : "heart"))
                    .font(DesignTokens.Typography.body)
                    .foregroundStyle(allFavorited || someFavorited ? Color.pink : Color.secondary)
                    .frame(width: 30, height: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(HoverButtonStyle())
            .help(allFavorited ? "全部取消收藏" : "全部加入收藏")
            .accessibilityLabel(allFavorited ? "全部取消收藏" : "全部加入收藏")
        }
        .disabled(workspace.loading)
    }

    private var batchActionsBar: some View {
        let showUnassign = activeScopeProject != nil
        let columnCount = showUnassign ? 4 : 3
        let columns = Array(repeating: GridItem(.flexible(minimum: 0), spacing: 0), count: columnCount)

        return LazyVGrid(columns: columns, spacing: 0) {
            actionCell("归类", icon: "folder.badge.plus", help: "将所选素材归类到项目") {
                onAssign()
            }
            .overlay(alignment: .trailing) { cellDivider }

            if let project = activeScopeProject {
                actionCell("移出", icon: "folder.badge.minus", help: "从「\(project.name)」移出所选素材") {
                    workspace.change(.unassign(assets: ids, project: project.id))
                }
                .overlay(alignment: .trailing) { cellDivider }
            }

            actionCell("导出", icon: "square.and.arrow.up", help: "导出所选素材") {
                workspace.export(ids, scope: workspace.scope)
            }
            .overlay(alignment: .trailing) { cellDivider }

            actionCell("取消", icon: "xmark.circle", help: "取消多选") {
                workspace.selection.removeAll()
            }
        }
        .padding(.vertical, 3)
        .background(fieldSurface, in: RoundedRectangle(cornerRadius: DesignTokens.Metrics.controlCornerRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: DesignTokens.Metrics.controlCornerRadius, style: .continuous)
                .strokeBorder(borderStroke, lineWidth: 1)
                .allowsHitTesting(false)
        }
        .disabled(workspace.loading)
    }

    private var cellDivider: some View {
        Rectangle()
            .fill(borderStroke)
            .frame(width: 1, height: 22)
            .allowsHitTesting(false)
    }

    private func actionCell(_ title: String, icon: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .medium))
                    .frame(height: 16)
                Text(title)
                    .font(DesignTokens.Typography.subheadlineMedium)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 46)
            .contentShape(Rectangle())
        }
        .buttonStyle(HoverButtonStyle())
        .help(help)
        .accessibilityLabel(help)
    }

    private var batchTagsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("标签")
                .font(DesignTokens.Typography.calloutMedium)
                .foregroundStyle(.secondary)
            ChipLayout {
                ForEach(tagEntries, id: \.tag) { entry in
                    let isCommon = entry.count == assets.count
                    HStack(spacing: 2) {
                        Button {
                            if !isCommon {
                                workspace.edit([.addTags([entry.tag])], ids: ids)
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text(entry.tag).lineLimit(1)
                                if !isCommon {
                                    Text("\(entry.count)/\(assets.count)")
                                        .font(DesignTokens.Typography.caption.monospacedDigit())
                                        .foregroundStyle(.tertiary)
                                }
                            }
                            .padding(.leading, 8)
                            .padding(.trailing, 2)
                            .frame(minHeight: 28)
                        }
                        .buttonStyle(.plain)
                        .help(isCommon ? entry.tag : "点击将「\(entry.tag)」应用到全部 \(assets.count) 项素材")

                        Button {
                            workspace.edit([.removeTag(entry.tag)], ids: ids)
                        } label: {
                            Image(systemName: "xmark")
                                .font(DesignTokens.Typography.compactIcon)
                                .foregroundStyle(.secondary)
                                .frame(width: 24, height: 28)
                        }
                        .buttonStyle(HoverButtonStyle())
                        .accessibilityLabel("从全部所选素材移除标签 \(entry.tag)")
                        .help("从全部所选素材移除标签 \(entry.tag)")
                    }
                    .font(DesignTokens.Typography.callout)
                    .background(
                        isCommon ? chipFill : Color.clear,
                        in: RoundedRectangle(cornerRadius: DesignTokens.Metrics.compactCornerRadius, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: DesignTokens.Metrics.compactCornerRadius, style: .continuous)
                            .strokeBorder(borderStroke, style: isCommon ? StrokeStyle(lineWidth: contrast == .increased ? 1 : 0) : StrokeStyle(lineWidth: 1, dash: [3, 2]))
                    )
                }

                Button { showingTagPopover = true } label: {
                    Image(systemName: "plus")
                        .font(DesignTokens.Typography.calloutMedium)
                        .foregroundStyle(.secondary)
                        .frame(width: 30, height: 28)
                        .background(chipFill, in: RoundedRectangle(cornerRadius: DesignTokens.Metrics.compactCornerRadius, style: .continuous))
                }
                .buttonStyle(HoverButtonStyle())
                .help("批量添加标签")
                .accessibilityLabel("批量添加标签")
                .disabled(workspace.loading)
                .popover(isPresented: $showingTagPopover, arrowEdge: .leading) {
                    batchTagPopover
                }
            }
        }
    }

    private var batchTagPopover: some View {
        let knownTags = Array(Set(snapshot.assets.flatMap(\.tags))).sorted {
            $0.localizedStandardCompare($1) == .orderedAscending
        }
        let term = newTagInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let suggestions = term.isEmpty ? Array(knownTags.prefix(12)) : knownTags.filter { $0.localizedCaseInsensitiveContains(term) }
        return VStack(alignment: .leading, spacing: 10) {
            Text("批量添加标签（可用逗号分隔）")
                .font(DesignTokens.Typography.calloutMedium)
            HStack(spacing: 6) {
                TextField("输入标签名称…", text: $newTagInput)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { applyNewTags() }
                Button("添加") { applyNewTags() }
                    .buttonStyle(.borderedProminent)
                    .disabled(term.isEmpty)
            }
            if !suggestions.isEmpty {
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(suggestions, id: \.self) { tag in
                            Button {
                                workspace.edit([.addTags([tag])], ids: ids)
                                showingTagPopover = false
                            } label: {
                                Text(tag)
                                    .font(DesignTokens.Typography.callout)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 5)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(HoverButtonStyle(cornerRadius: DesignTokens.Metrics.compactCornerRadius))
                        }
                    }
                }
                .frame(maxHeight: 160)
            }
        }
        .padding(12)
        .frame(width: 240)
    }

    private func applyNewTags() {
        let parsed = newTagInput
            .split(whereSeparator: { $0 == "," || $0 == "，" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !parsed.isEmpty else { return }
        workspace.edit([.addTags(parsed)], ids: ids)
        newTagInput = ""
        showingTagPopover = false
    }

    private var batchProjectsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("项目归属")
                .font(DesignTokens.Typography.calloutMedium)
                .foregroundStyle(.secondary)
            if projectEntries.isEmpty {
                Text("所选素材均未归入项目")
                    .font(DesignTokens.Typography.callout)
                    .foregroundStyle(.tertiary)
            } else {
                ChipLayout {
                    ForEach(projectEntries, id: \.project.id) { entry in
                        HStack(spacing: 4) {
                            Label(entry.project.name, systemImage: "folder")
                                .lineLimit(1)
                            if entry.count < assets.count {
                                Text("\(entry.count)/\(assets.count)")
                                    .font(DesignTokens.Typography.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .font(DesignTokens.Typography.callout)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(
                            Color.accentColor.opacity(contrast == .increased ? 0.22 : (colorScheme == .dark ? 0.12 : 0.08)),
                            in: RoundedRectangle(cornerRadius: DesignTokens.Metrics.compactCornerRadius, style: .continuous)
                        )
                    }
                }
            }
        }
    }

    private var deleteSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            Button(role: .destructive) {
                workspace.delete(ids)
            } label: {
                Label("将 \(assets.count) 项素材移到废纸篓…", systemImage: "trash")
                    .font(DesignTokens.Typography.subheadlineMedium)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 6)
                    .frame(minHeight: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(HoverButtonStyle())
            .disabled(workspace.loading)
        }
    }
}
