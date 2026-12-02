import AssetCrateCore
import SwiftUI

enum SmartViewDraft: Identifiable {
    case create(query: String, filter: SmartViewFilter)
    case edit(SmartView)

    var id: String {
        switch self {
        case .create: return "create-smart-view"
        case .edit(let view): return "edit-\(view.id)"
        }
    }
}

struct SmartViewEditorSheet: View {
    let draft: SmartViewDraft
    let snapshot: LibrarySnapshot
    let availableTags: [String]
    let availableFormats: [(mime: String, label: String)]
    let onSave: (SmartViewInput) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var symbol: String
    @State private var query: String
    @State private var mediaKind: AssetMediaKind?
    @State private var format: String?
    @State private var tag: String?
    @State private var minRating: Int
    @State private var favoritesOnly: Bool

    private static let symbols = [
        "line.3.horizontal.decrease.circle",
        "sparkles",
        "star.circle",
        "photo.stack",
        "clock.arrow.circlepath",
        "tag",
        "tray.full",
        "bolt.circle",
    ]

    init(draft: SmartViewDraft, snapshot: LibrarySnapshot, availableTags: [String],
         availableFormats: [(mime: String, label: String)], onSave: @escaping (SmartViewInput) -> Void) {
        self.draft = draft
        self.snapshot = snapshot
        self.availableTags = availableTags
        self.availableFormats = availableFormats
        self.onSave = onSave
        switch draft {
        case .create(let initialQuery, let initialFilter):
            _name = State(initialValue: "")
            _symbol = State(initialValue: SmartView.defaultSymbol)
            _query = State(initialValue: initialQuery)
            _mediaKind = State(initialValue: initialFilter.mediaKind)
            _format = State(initialValue: initialFilter.format)
            _tag = State(initialValue: initialFilter.tag)
            _minRating = State(initialValue: initialFilter.minRating)
            _favoritesOnly = State(initialValue: initialFilter.favoritesOnly)
        case .edit(let existing):
            _name = State(initialValue: existing.name)
            _symbol = State(initialValue: existing.symbol)
            _query = State(initialValue: existing.query)
            _mediaKind = State(initialValue: existing.filter.mediaKind)
            _format = State(initialValue: existing.filter.format)
            _tag = State(initialValue: existing.filter.tag)
            _minRating = State(initialValue: existing.filter.minRating)
            _favoritesOnly = State(initialValue: existing.filter.favoritesOnly)
        }
    }

    private var currentFilter: SmartViewFilter {
        SmartViewFilter(mediaKind: mediaKind, format: format, tag: tag,
                        minRating: minRating, favoritesOnly: favoritesOnly).normalized()
    }

    private var canSave: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (!query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !currentFilter.isEmpty)
    }

    private var liveMatchCount: Int {
        let previewView = SmartView(id: "preview", name: "preview", symbol: symbol,
                                    query: query, filter: currentFilter, createdAt: 0, updatedAt: 0)
        let assigned = Set(snapshot.memberships.map(\.assetID))
        return snapshot.assets.filter { previewView.matches($0, assignedAssetIDs: assigned) }.count
    }

    private var isEditing: Bool {
        if case .edit = draft { return true }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(isEditing ? "编辑智能视图" : "新建智能视图")
                    .font(.title3.weight(.semibold))
                Spacer()
                Text("当前匹配 \(liveMatchCount) 项素材")
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Divider()

            VStack(alignment: .leading, spacing: 10) {
                TextField("智能视图名称，例如「高分 PNG」或「待整理素材」", text: $name)
                    .textFieldStyle(.roundedBorder)

                HStack(spacing: 8) {
                    Text("图标").font(.caption).foregroundStyle(.secondary)
                    ForEach(Self.symbols, id: \.self) { item in
                        Button {
                            symbol = item
                        } label: {
                            Image(systemName: item)
                                .font(.system(size: 13))
                                .frame(width: 28, height: 26)
                                .background(symbol == item ? Color.accentColor.opacity(0.18) : Color.clear,
                                            in: RoundedRectangle(cornerRadius: 6))
                                .overlay(RoundedRectangle(cornerRadius: 6)
                                    .strokeBorder(symbol == item ? Color.accentColor : Color.primary.opacity(0.1), lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer()
                }
            }

            GroupBox("搜索词与语法") {
                VStack(alignment: .leading, spacing: 8) {
                    TextField("例如 rating:>=4 -tag:draft has:versions width:>=1024", text: $query)
                        .textFieldStyle(.roundedBorder)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(["rating:>=4", "-tag:draft", "has:versions", "width:>=1024", "size:>2mb", "unassigned:true"], id: \.self) { snippet in
                                Button(snippet) {
                                    appendSnippet(snippet)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            }
                        }
                    }
                }
                .padding(8)
            }

            GroupBox("附加筛选条件") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 12) {
                        Picker("媒体类型", selection: $mediaKind) {
                            Text("全部").tag(nil as AssetMediaKind?)
                            ForEach(AssetMediaKind.allCases, id: \.self) { kind in
                                Text(kind.label).tag(Optional(kind))
                            }
                        }
                        .frame(maxWidth: 200)

                        Picker("格式", selection: $format) {
                            Text("全部").tag(nil as String?)
                            ForEach(availableFormats, id: \.mime) { item in
                                Text(item.label).tag(Optional(item.mime))
                            }
                        }
                        .frame(maxWidth: 220)
                        Spacer()
                    }
                    HStack(spacing: 12) {
                        Picker("标签", selection: $tag) {
                            Text("不限").tag(nil as String?)
                            ForEach(availableTags, id: \.self) { item in
                                Text(item).tag(Optional(item))
                            }
                        }
                        .frame(maxWidth: 200)

                        Picker("最低评分", selection: $minRating) {
                            Text("不限").tag(0)
                            ForEach(1...5, id: \.self) { score in
                                Text("\(score) 星及以上").tag(score)
                            }
                        }
                        .frame(maxWidth: 170)

                        Toggle("仅收藏", isOn: $favoritesOnly)
                            .toggleStyle(.checkbox)
                        Spacer()
                    }
                }
                .padding(8)
            }

            Spacer(minLength: 0)
            Divider()
            HStack {
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(isEditing ? "保存修改" : "创建视图") {
                    let existingID: String?
                    if case .edit(let view) = draft { existingID = view.id } else { existingID = nil }
                    onSave(SmartViewInput(id: existingID, name: name, symbol: symbol,
                                          query: query, filter: currentFilter))
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!canSave)
            }
        }
        .padding(20)
        .frame(width: 520, height: 420)
    }

    private func appendSnippet(_ snippet: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        query = trimmed.isEmpty ? snippet : "\(trimmed) \(snippet)"
    }
}

struct SearchSyntaxHelpPopover: View {
    let onInsert: (String) -> Void

    private static let examples: [(token: String, description: String)] = [
        ("tag:UI", "包含指定标签（含空格可加引号）"),
        ("-tag:draft", "排除包含该标签的素材"),
        ("format:png", "按扩展名筛选（可加 - 取反）"),
        ("kind:image", "媒体大类：image / audio / video / model / document / font"),
        ("rating:>=4", "按评分比较（= / > / >= / < / <=）"),
        ("is:favorite", "仅看已收藏素材"),
        ("has:versions", "包含多版历史记录（也可用 versions:>=3）"),
        ("width:>=1024", "按像素宽高筛选（width / height）"),
        ("size:>5mb", "按文件体积筛选（支持 b / kb / mb / gb）"),
        ("unassigned:true", "仅看尚未归入任何项目的素材"),
        ("prompt:水墨", "按 PNG AI 生图提示词筛选（另支持 model:）"),
        ("-草稿", "排除包含该关键词的素材"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("搜索语法速查")
                .font(.headline)
            Text("点击示例即可插入搜索框，支持多条件空格组合。")
                .font(.caption)
                .foregroundStyle(.secondary)
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Self.examples, id: \.token) { item in
                    HStack(spacing: 10) {
                        Button(item.token) { onInsert(item.token) }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                            .font(.system(.caption2, design: .monospaced))
                            .frame(width: 118, alignment: .leading)
                        Text(item.description)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                        Spacer(minLength: 0)
                    }
                }
            }
        }
        .padding(14)
        .frame(width: 380)
    }
}
