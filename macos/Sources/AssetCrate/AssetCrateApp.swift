import AppKit
import AssetCrateCore
import SwiftUI
import UniformTypeIdentifiers

@main
struct AssetCrateApp: App {
    @StateObject private var workspace = Workspace()
    @StateObject private var presentation = WorkspacePresentation()
    @AppStorage("appearancePreference") private var appearance: AppearancePreference = .system
    @State private var showingAgentReview = false

    private var filteredAssets: [LibraryAsset] {
        presentation.derived(for: workspace).filteredAssets
    }

    private var selectedAssets: [LibraryAsset] {
        guard !workspace.selection.isEmpty else { return [] }
        return filteredAssets.filter { workspace.selection.contains($0.id) }
    }

    private var selectedIDs: Set<String> {
        Set(selectedAssets.map(\.id))
    }

    var body: some Scene {
        Window("AssetCrate", id: "workspace") {
            WorkspaceView(workspace: workspace, presentation: presentation)
                .frame(minWidth: 900, minHeight: 560)
                .onChange(of: appearance, initial: true) {
                    NSApp.appearance = appearance.appKitAppearance
                }
                .task { await workspace.openDefault() }
                .task(id: workspace.snapshot.map { [$0.indexURL, $0.vaultURL] }) {
                    if let library = workspace.snapshot {
                        await workspace.monitorManagedOriginals(
                            indexURL: library.indexURL,
                            vaultURL: library.vaultURL,
                            assetsURL: library.assetsURL
                        )
                    }
                }
                .sheet(isPresented: $showingAgentReview) {
                    if let index = workspace.snapshot?.indexURL { AgentReviewSheet(index: index) }
                }
        }
        .windowStyle(.automatic)
        .windowToolbarStyle(.unified)
        .defaultSize(width: 1440, height: 868)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("新建素材库…", action: workspace.createIndex)
                    .keyboardShortcut("n")
                Button("打开素材库索引…", action: workspace.chooseIndex)
                    .keyboardShortcut("o")
                Button("重新读取素材库", action: workspace.reload)
                    .keyboardShortcut("r")
                    .disabled(workspace.snapshot == nil || workspace.loading)
                Divider()
                Button("复制导入…") { workspace.chooseImport(.copy) }
                    .keyboardShortcut("i")
                    .disabled(!workspace.canImport)
                Button("从剪贴板导入", action: workspace.importFromClipboard)
                    .keyboardShortcut("v", modifiers: [.command, .shift])
                    .disabled(!workspace.canImport)
                Button("取消素材处理", action: workspace.cancelMediaWork)
                    .disabled(!workspace.canCancelMediaOperation)
                Button("移入托管库…") { workspace.chooseImport(.move) }
                    .disabled(!workspace.canImport)
                Divider()
                Button("用默认应用打开") {
                    if let asset = workspace.singleSelectedAsset { workspace.openWithDefaultApp(asset) }
                }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(workspace.singleSelectedAsset == nil || showingAgentReview)
                Divider()
                Button("Agent 提案与撤销…") { showingAgentReview = true }
                    .disabled(workspace.snapshot == nil || workspace.loading)
                Button("刷新托管素材旁置元数据", action: workspace.refreshPortableMetadata)
                    .disabled(workspace.snapshot == nil || workspace.loading)
                Button("索引已有 PNG 的生图参数", action: workspace.indexPNGGeneration)
                    .disabled(workspace.snapshot == nil || workspace.loading)
                Button("从托管素材重建索引…", action: workspace.rebuildPortableIndex)
                    .disabled(workspace.loading)
            }

            CommandGroup(replacing: .sidebar) {
                Button(presentation.showsSidebar ? "隐藏侧栏" : "显示侧栏") {
                    presentation.toggleSidebar()
                }
                .keyboardShortcut("s", modifiers: [.control, .command])

                Button(presentation.showsInspector ? "隐藏详情栏" : "显示详情栏") {
                    presentation.toggleInspector()
                }
                .keyboardShortcut("i", modifiers: [.option, .command])

                Button(presentation.showsSidebar || presentation.showsInspector ? "专注浏览（收起两侧栏）" : "恢复两侧栏") {
                    presentation.toggleFocusMode()
                }
                .keyboardShortcut("s", modifiers: [.control, .option, .command])

                Divider()

                Button("网格视图") { presentation.mode = .grid }
                    .keyboardShortcut("1", modifiers: .command)
                Button("瀑布流视图") { presentation.mode = .masonry }
                    .keyboardShortcut("2", modifiers: .command)
                Button("列表视图") { presentation.mode = .list }
                    .keyboardShortcut("3", modifiers: .command)

                Divider()

                Button("放大缩略图") { presentation.stepZoom(by: 30) }
                    .keyboardShortcut("+", modifiers: .command)
                    .disabled(presentation.mode == .list || presentation.zoom >= WorkspacePresentation.maxZoom)
                Button("缩小缩略图") { presentation.stepZoom(by: -30) }
                    .keyboardShortcut("-", modifiers: .command)
                    .disabled(presentation.mode == .list || presentation.zoom <= WorkspacePresentation.minZoom)
                Button("重置缩略图大小") { presentation.zoom = WorkspacePresentation.defaultZoom }
                    .keyboardShortcut("0", modifiers: .command)
                    .disabled(presentation.mode == .list || presentation.zoom == WorkspacePresentation.defaultZoom)

                Divider()

                Picker("排序方式", selection: $presentation.sorting) {
                    ForEach(AssetSort.allCases) { sort in
                        Text(sort.rawValue).tag(sort)
                    }
                }
                Button("清除全部筛选") {
                    presentation.clearFilters()
                }
                .disabled(!presentation.hasFilters)
                Button("搜索语法速查") {
                    presentation.showsSyntaxHelp = true
                }
                .disabled(workspace.snapshot == nil)
            }

            CommandMenu("素材") {
                Button("聚焦搜索") {
                    presentation.focusSearch()
                }
                .keyboardShortcut("k", modifiers: .command)
                .disabled(workspace.snapshot == nil)

                Button("新建项目…") {
                    presentation.projectDraft = .newProject
                }
                .disabled(workspace.snapshot == nil || workspace.loading)

                Divider()

                let currentSelection = selectedAssets
                let currentIDs = Set(currentSelection.map(\.id))
                let singleAsset = currentSelection.count == 1 ? currentSelection.first : nil
                let allFavorited = !currentSelection.isEmpty && currentSelection.allSatisfy(\.favorite)

                Button("重命名…") {
                    if let asset = singleAsset { workspace.performFileAction(.rename, for: asset) }
                }
                .disabled(singleAsset == nil || workspace.loading)

                Button("归类到项目…") {
                    presentation.assignment = AssignmentDraft(assets: currentIDs, target: nil)
                }
                .disabled(currentIDs.isEmpty || workspace.loading)

                Button(allFavorited ? "取消收藏" : "加入收藏") {
                    workspace.edit([.favorite(!allFavorited)], ids: currentIDs)
                }
                .disabled(currentIDs.isEmpty || workspace.loading)

                Menu("评分") {
                    Button("清除评分") { workspace.edit([.rating(0)], ids: currentIDs) }
                    Divider()
                    ForEach(1...5, id: \.self) { score in
                        Button("\(score) 星") { workspace.edit([.rating(score)], ids: currentIDs) }
                    }
                }
                .disabled(currentIDs.isEmpty || workspace.loading)

                Divider()

                Button("版本历史…") {
                    if let asset = singleAsset { presentation.versionHistoryAssetID = asset.id }
                }
                .disabled(singleAsset?.storageMode != "managed" || workspace.loading)

                Button("同步当前范围到工程…") {
                    workspace.syncProjectAssets(workspace.scope)
                }
                .disabled(!workspace.canSyncCurrentScope)

                Divider()

                Button("复制文件") {
                    if let asset = singleAsset { workspace.performFileAction(.copyFile, for: asset) }
                }
                .disabled(singleAsset == nil || workspace.loading)

                Button("复制路径") {
                    if let asset = singleAsset { workspace.performFileAction(.copyPath, for: asset) }
                }
                .disabled(singleAsset == nil || workspace.loading)

                Button("在 Finder 中显示") {
                    if let asset = singleAsset { workspace.performFileAction(.reveal, for: asset) }
                }
                .disabled(singleAsset == nil || workspace.loading)

                Button("导出所选素材…") {
                    workspace.export(currentIDs, scope: workspace.scope)
                }
                .disabled(currentIDs.isEmpty || workspace.loading)

                Divider()

                Button("移到废纸篓…", role: .destructive) {
                    workspace.delete(currentIDs)
                }
                .disabled(currentIDs.isEmpty || workspace.loading)
            }
        }
        Settings {
            WorkspaceSettings(workspace: workspace, appearance: $appearance)
                .alert(item: $workspace.settingsFeedback) { feedback in
                    Alert(title: Text(feedback.title), message: Text(feedback.message), dismissButton: .default(Text("好")))
                }
                .onChange(of: appearance, initial: true) {
                    NSApp.appearance = appearance.appKitAppearance
                }
        }
    }
}

enum AssetFileAction: Int {
    case copyFile, copyPath, reveal, export, openDefault, rename
    case updateFromFile, updateFromClipboard, rereadOriginal, delete
    case copyAsPNG

    static let updateTitle = "更新原件"
    static let updateSources: [Self] = [.updateFromFile, .updateFromClipboard]

    var title: String {
        switch self {
        case .copyFile: "复制文件"
        case .copyPath: "复制路径"
        case .copyAsPNG: "复制为 PNG"
        case .reveal: "在 Finder 中显示"
        case .export: "导出…"
        case .openDefault: "用默认应用打开"
        case .rename: "重命名…"
        case .updateFromFile: "从文件更新…"
        case .updateFromClipboard: "从剪贴板更新…"
        case .rereadOriginal: "重新读取原件"
        case .delete: "删除素材…"
        }
    }
}

@MainActor
final class Workspace: ObservableObject {
    @Published private(set) var snapshot: LibrarySnapshot?
    @Published private(set) var loader = ImageLoader()
    @Published private(set) var loading = false
    @Published private(set) var originalStatuses: [String: ManagedOriginalStatus] = [:]
    @Published var feedback: Feedback?
    @Published var settingsFeedback: Feedback?
    @Published var versionHistoryFeedback: Feedback?
    @Published var assetToRename: LibraryAsset?
    @Published var projectSyncDraft: ProjectSyncDraft?
    @Published var scope: LibraryScope = .all
    @Published var query = ""
    @Published var selection: Set<String> = []
    @Published private var openingPreferences = UserDefaults.standard.dictionary(forKey: "assetOpeningPreferences")
        as? [String: [String: String]] ?? [:]
    @Published private var categoryOpeningPreferences = UserDefaults.standard.dictionary(forKey: "assetCategoryOpeningPreferences")
        as? [String: [String: String]] ?? [:]
    let quickLook = AssetQuickLook()
    private var attemptedDefault = false
    private var request: UUID?
    private var pendingEdits: Task<Void, Never>?
    private var modelThumbnailBackfill: Task<Void, Never>?
    private var idleMemoryTrimTask: Task<Void, Never>?
    private var memoryLifecycleMonitor: MemoryLifecycleMonitor?
    @Published private var cancelMediaOperation: (() -> Void)?
    var canCancelMediaOperation: Bool { cancelMediaOperation != nil }

    init() {
        memoryLifecycleMonitor = MemoryLifecycleMonitor(
            onMemoryPressure: { [weak self] in
                Task { @MainActor [weak self] in self?.trimTransientCaches() }
            },
            onDidResignActive: { [weak self] in
                Task { @MainActor [weak self] in self?.scheduleIdleMemoryTrim(delay: .seconds(60)) }
            },
            onDidBecomeActive: { [weak self] in
                Task { @MainActor [weak self] in self?.cancelIdleMemoryTrim() }
            },
            onImmediateBackground: { [weak self] in
                Task { @MainActor [weak self] in self?.trimTransientCaches() }
            }
        )
    }

    func trimTransientCaches() {
        idleMemoryTrimTask?.cancel()
        idleMemoryTrimTask = nil
        loader.evictThumbnails()
        snapshot?.evictTransientCaches()
    }

    private func scheduleIdleMemoryTrim(delay: Duration) {
        idleMemoryTrimTask?.cancel()
        idleMemoryTrimTask = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard !Task.isCancelled, let self, !NSApp.isActive else { return }
            self.trimTransientCaches()
        }
    }

    private func cancelIdleMemoryTrim() {
        idleMemoryTrimTask?.cancel()
        idleMemoryTrimTask = nil
    }

    func cancelMediaWork() {
        cancelMediaOperation?()
    }
    private let savedIndexKey = "lastLibraryIndex"

    var matchingAssets: [LibraryAsset] { snapshot?.matching(scope, query: query) ?? [] }
    var singleSelectedAsset: LibraryAsset? {
        guard selection.count == 1, let id = selection.first else { return nil }
        return snapshot?.asset(withID: id)
    }
    var canImport: Bool { !loading && acceptsImport(into: scope) }
    var canSyncCurrentScope: Bool {
        guard !loading, let snapshot, let projectID = scope.projectID,
              snapshot.projects.contains(where: { $0.id == projectID && !$0.archived }) else { return false }
        switch scope {
        case .project, .category: return true
        default: return false
        }
    }

    struct Feedback: Identifiable {
        let id = UUID()
        let title: String
        let message: String
        var reveal: URL? = nil
        var locateAsset: String? = nil
    }

    func openDefault() async {
        guard !attemptedDefault else { return }
        attemptedDefault = true
        let arguments = CommandLine.arguments
        if let flag = arguments.firstIndex(of: "--library-index"), arguments.indices.contains(flag + 1) {
            await open(URL(fileURLWithPath: arguments[flag + 1]))
        } else if let path = UserDefaults.standard.string(forKey: savedIndexKey) {
            await open(URL(fileURLWithPath: path))
        } else if let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
                  let index = LibraryStore.discover(in: support) {
            await open(index)
        }
    }

    func chooseIndex() {
        guard !loading else { return }
        let panel = NSOpenPanel()
        panel.message = "请选择素材库的 dev-asset-vault.sqlite 文件。"
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = snapshot?.indexURL.deletingLastPathComponent()
        if panel.runModal() == .OK, let index = panel.url {
            Task { await open(index, remember: true) }
        }
    }

    func createIndex() {
        guard !loading, let directory = chooseDirectory("请选择新素材库索引的保存目录。") else { return }
        feedback = nil
        loading = true
        Task {
            await pendingEdits?.value
            do {
                let index = try await Task.detached { try LibraryStore.create(in: directory) }.value
                await open(index, remember: true)
            } catch {
                feedback = Feedback(title: "无法新建素材库", message: error.localizedDescription)
                loading = false
            }
        }
    }

    func reload() {
        guard !loading, let index = snapshot?.indexURL else { return }
        Task { await open(index, refreshImages: true) }
    }

    func refreshPortableMetadata() {
        perform("无法刷新旁置元数据", reload: false) { index in
            try LibraryStore.refreshPortableMetadata(in: index)
        } completed: { [weak self] result in
            self?.presentPortable(result, title: "旁置元数据已刷新")
        }
    }

    func indexPNGGeneration() {
        perform("无法索引 PNG 生图参数") { index in
            try LibraryStore.indexPNGGeneration(in: index)
        } completed: { [weak self] result in
            self?.presentPortable(result, title: "PNG 生图参数已索引")
        }
    }

    func rebuildPortableIndex() {
        guard !loading, let vault = chooseDirectory("选择包含 assets 子目录的托管库。") else { return }
        let panel = NSSavePanel()
        panel.message = "将旁置元数据和托管文件重建到新的索引。"
        panel.nameFieldStringValue = "dev-asset-vault.sqlite"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        loading = true
        feedback = nil
        Task {
            await pendingEdits?.value
            do {
                let task = Task.detached(priority: .userInitiated) {
                    try await LibraryStore.rebuildIndex(from: vault, to: destination)
                }
                cancelMediaOperation = { task.cancel() }
                defer { cancelMediaOperation = nil }
                let result = try await task.value
                await open(destination, remember: true)
                if feedback == nil { presentPortable(result, title: "索引重建完成") }
            } catch is CancellationError {
                loading = false
            } catch {
                feedback = .init(title: "无法重建素材索引", message: error.localizedDescription)
                loading = false
            }
        }
    }

    private func presentPortable(_ result: PortableMetadataResult, title: String) {
        let summary = "已处理 \(result.assets) 项素材，\(result.problems.count) 项需要检查。"
        let detail = ([summary] + result.problems.prefix(15)).joined(separator: "\n")
        feedback = .init(title: title, message: detail)
    }

    func chooseImport(_ mode: ImportMode) {
        guard canImport else { return }
        let panel = NSOpenPanel()
        panel.message = "选择素材文件或文件夹。"
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = AssetMedia.importTypes
        guard panel.runModal() == .OK else { return }
        importFiles(panel.urls, mode: mode)
    }

    func importFiles(_ sources: [URL], mode: ImportMode, into destination: LibraryScope? = nil) {
        let target = destination ?? scope
        guard !sources.isEmpty, !loading, acceptsImport(into: target) else { return }
        guard mode != .move || confirmMoveImport() else { return }
        runImport(into: target) { index in
            try await LibraryStore.importFiles(sources, into: index, mode: mode, scope: target)
        }
    }

    func importFromClipboard() {
        guard canImport else { return }
        let clipboard = NSPasteboard.general
        let urls = clipboardFileURLs(clipboard).filter { url in
            var directory = ObjCBool(false)
            guard url.isFileURL, FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) else { return false }
            return directory.boolValue || AssetMedia.mimeType(forExtension: url.pathExtension) != nil
        }
        if !urls.isEmpty {
            importFiles(urls, mode: .copy)
            return
        }
        guard let image = clipboardImage(clipboard) else {
            feedback = Feedback(title: "无法从剪贴板导入", message: "剪贴板中没有可导入的图片、文件或文件夹。")
            return
        }
        let target = scope
        runImport(into: target) { index in
            try await image.withTemporaryFile { source in
                try await LibraryStore.importFiles([source], into: index, mode: .copy, scope: target)
            }
        }
    }

    private func clipboardFileURLs(_ clipboard: NSPasteboard) -> [URL] {
        clipboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }

    private struct ClipboardImage: Sendable {
        let data: Data
        let fileExtension: String

        func withTemporaryFile<T>(_ operation: (URL) async throws -> T) async throws -> T {
            try Task.checkCancellation()
            let manager = FileManager.default
            let directory = manager.temporaryDirectory.appendingPathComponent("assetcrate-clipboard-\(UUID())", isDirectory: true)
            try manager.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? manager.removeItem(at: directory) }
            let source = directory.appendingPathComponent("剪贴板图片").appendingPathExtension(fileExtension)
            try data.write(to: source)
            return try await operation(source)
        }
    }

    private func clipboardImage(_ clipboard: NSPasteboard, matching mimeType: String? = nil) -> ClipboardImage? {
        let formats: [(UTType, String)]
        if let mimeType {
            formats = AssetMedia.importTypes.compactMap { type in
                guard type.conforms(to: .image), let ext = type.preferredFilenameExtension,
                      AssetMedia.mimeType(forExtension: ext) == mimeType else { return nil }
                return (type, ext)
            }
        } else {
            formats = [(.png, "png"), (.jpeg, "jpg"), (.gif, "gif"), (.webP, "webp")]
        }
        for (type, ext) in formats {
            if let data = clipboard.data(forType: .init(type.identifier)), !data.isEmpty {
                return ClipboardImage(data: data, fileExtension: ext)
            }
        }

        let encoding: NSBitmapImageRep.FileType
        let ext: String
        switch mimeType ?? "image/png" {
        case "image/png": (encoding, ext) = (.png, "png")
        case "image/jpeg": (encoding, ext) = (.jpeg, "jpg")
        case "image/tiff": (encoding, ext) = (.tiff, "tiff")
        default: return nil
        }
        guard let image = NSImage(pasteboard: clipboard), let tiff = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff),
              let data = bitmap.representation(using: encoding, properties: [:]) else { return nil }
        return ClipboardImage(data: data, fileExtension: ext)
    }

    private func acceptsImport(into target: LibraryScope) -> Bool {
        guard let snapshot else { return false }
        if case .smartView = target { return false }
        guard let project = target.projectID else { return true }
        return snapshot.projects.contains { $0.id == project && !$0.archived }
    }

    private func runImport(into target: LibraryScope, operation: @escaping @Sendable (URL) async throws -> ImportResult) {
        guard !loading, acceptsImport(into: target), let index = snapshot?.indexURL else { return }
        loading = true
        Task {
            await pendingEdits?.value
            do {
                let task = Task.detached(priority: .userInitiated) { try await operation(index) }
                cancelMediaOperation = { task.cancel() }
                defer { cancelMediaOperation = nil }
                let result = try await task.value
                await open(index)
                if feedback == nil {
                    let summary = "导入 \(result.imported) 项，加入项目 \(result.linked) 项，跳过 \(result.skipped) 项，失败 \(result.failed) 项。"
                    let detail = result.messages.prefix(5).joined(separator: "\n")
                    feedback = Feedback(title: result.cancelled ? "导入已取消" : "导入结果", message: [summary, detail].filter { !$0.isEmpty }.joined(separator: "\n"))
                }
            } catch {
                feedback = Feedback(title: "无法导入素材", message: error.localizedDescription)
                loading = false
            }
        }
    }

    private func confirmMoveImport() -> Bool {
        let confirmation = NSAlert()
        confirmation.messageText = "移入托管库？"
        confirmation.informativeText = "导入成功后，应用会尝试将源文件移到废纸篓。"
        confirmation.addButton(withTitle: "移入")
        confirmation.addButton(withTitle: "取消")
        return confirmation.runModal() == .alertFirstButtonReturn
    }

    func perform<T: Sendable>(_ title: String, reload: Bool = true, refreshImages: Bool = false,
                              cancellable: Bool = false, feedbackAt destination: ReferenceWritableKeyPath<Workspace, Feedback?>? = nil,
                              operation: @escaping @Sendable (URL) async throws -> T,
                              completed: @escaping (T) -> Void = { _ in }) {
        guard !loading, let index = snapshot?.indexURL else { return }
        let feedbackPath = destination ?? \.feedback
        self[keyPath: feedbackPath] = nil
        loading = true
        Task {
            await pendingEdits?.value
            do {
                let task = Task.detached(priority: .userInitiated) { try await operation(index) }
                if cancellable { cancelMediaOperation = { task.cancel() } }
                defer { if cancellable { cancelMediaOperation = nil } }
                let result = try await task.value
                if reload { await open(index, refreshImages: refreshImages, feedbackAt: destination) }
                else { loading = false }
                if self[keyPath: feedbackPath] == nil { completed(result) }
            } catch is CancellationError where cancellable {
                if reload { await open(index, feedbackAt: destination) }
                loading = false
            } catch {
                if reload { await open(index, refreshImages: refreshImages, feedbackAt: destination) }
                self[keyPath: feedbackPath] = Feedback(title: title, message: error.localizedDescription)
                loading = false
            }
        }
    }

    func change(_ change: ProjectChange, navigate: Bool = false, fromSettings: Bool = false, onlyIfEmpty: Bool = false) {
        perform("无法保存项目", feedbackAt: fromSettings ? \.settingsFeedback : \.feedback) { index in
            try LibraryStore.changeProject(change, in: index, onlyIfEmpty: onlyIfEmpty)
        } completed: { [weak self] destination in
            guard let self else { return }
            if case .archive(let id, true) = change, self.scope.projectID == id {
                self.scope = .all
            } else if navigate, let destination {
                self.scope = destination
            }
        }
    }

    func saveSmartView(_ input: SmartViewInput, navigate: Bool = true) {
        perform("无法保存智能视图") { index in
            try LibraryStore.saveSmartView(input, in: index)
        } completed: { [weak self] saved in
            guard let self, navigate else { return }
            self.scope = .smartView(saved.id)
        }
    }

    func deleteSmartView(_ view: SmartView) {
        perform("无法删除智能视图") { index in
            try LibraryStore.deleteSmartView(id: view.id, in: index)
        } completed: { [weak self] _ in
            guard let self else { return }
            if self.scope == .smartView(view.id) {
                self.scope = .all
            }
        }
    }

    func edit(_ changes: [AssetChange], ids: Set<String>, onFailure: @escaping () -> Void = {},
              completed: @escaping () -> Void = {}) {
        guard !ids.isEmpty, !loading, let index = snapshot?.indexURL else { return }
        let previousEdit = pendingEdits
        pendingEdits = Task {
            await previousEdit?.value
            do {
                let updated = try await Task.detached(priority: .userInitiated) {
                    try LibraryStore.changeAssets(changes, ids: ids, in: index)
                    return try LibraryStore.fetchAssets(ids: ids, in: index)
                }.value
                if let current = snapshot, current.indexURL == index, updated.count == ids.count,
                   let patched = current.patching(updatedAssets: updated) {
                    applySnapshot(patched)
                } else {
                    let result = try await Task.detached(priority: .userInitiated) {
                        try LibraryStore.open(index)
                    }.value
                    applySnapshot(result)
                }
                completed()
            } catch {
                feedback = Feedback(title: "无法保存素材", message: error.localizedDescription)
                onFailure()
            }
        }
    }

    func export(_ ids: Set<String>?, scope: LibraryScope) {
        guard !loading, let destination = chooseDirectory("请选择导出目录。") else { return }
        perform("无法导出素材", reload: false) { index in
            try LibraryStore.exportAssets(ids, scope: scope, in: index, to: destination)
        } completed: { [weak self] result in
            self?.present(result, verb: "导出", reveal: result.completed > 0 ? destination : nil)
        }
    }

    func syncProjectAssets(_ scope: LibraryScope, initialTargetID: String? = nil, initialTarget: ProjectSyncTarget? = nil) {
        guard !loading, let snapshot, let projectID = scope.projectID,
              let project = snapshot.projects.first(where: { $0.id == projectID }) else { return }
        let category: LibraryCategory?
        switch scope {
        case .project: category = nil
        case .category(_, let id):
            guard let target = snapshot.categories.first(where: { $0.id == id && $0.projectID == projectID }) else { return }
            category = target
        default: return
        }
        let preloadedTargets = (try? LibraryStore.projectSyncTargets(projectId: project.id,
                                                                     categoryId: category?.id,
                                                                     in: snapshot.indexURL)) ?? []
        let resolvedInitialTarget = initialTarget
            ?? initialTargetID.flatMap { id in preloadedTargets.first(where: { $0.id == id }) }
            ?? preloadedTargets.first
        projectSyncDraft = ProjectSyncDraft(index: snapshot.indexURL, projectId: project.id, categoryId: category?.id,
                                            title: category.map { "\(project.name) / \($0.name)" } ?? project.name,
                                            initialTargetID: initialTargetID ?? resolvedInitialTarget?.id,
                                            initialTarget: resolvedInitialTarget,
                                            initialTargets: preloadedTargets)
    }

    func relocateVault() {
        guard !loading, let destination = chooseDirectory("选择新的托管库文件夹。") else { return }
        let alert = NSAlert()
        alert.messageText = "搬迁托管库？"
        alert.informativeText = "AssetCrate 会复制并校验每张托管原图，切换索引后再清理已校验的旧副本。"
        alert.addButton(withTitle: "搬迁")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        perform("无法搬迁托管库", feedbackAt: \.settingsFeedback) { index in
            try LibraryStore.relocateVault(in: index, to: destination)
        } completed: { [weak self] result in
            self?.presentMove(result, summary: "已搬迁 \(result.copied) 项原图。")
        }
    }

    func finishVaultMove() {
        perform("无法恢复托管库搬迁", feedbackAt: \.settingsFeedback) {
            try LibraryStore.finishVaultMove(in: $0)
        } completed: { [weak self] result in
            self?.presentMove(result, summary: result.problems.isEmpty ? "搬迁恢复完成。" : "搬迁恢复结果")
        }
    }

    func migrateLegacyAssets() {
        perform("无法迁入旧外链", feedbackAt: \.settingsFeedback) {
            try await LibraryStore.migrateLegacyAssets(in: $0)
        } completed: { [weak self] result in
            let summary = "已迁入 \(result.imported) 项，找不到原图 \(result.missing) 项，失败 \(result.failed) 项。"
            let message = ([summary] + result.messages.prefix(5)).joined(separator: "\n")
            self?.settingsFeedback = Feedback(title: "迁入旧外链结果", message: message)
        }
    }

    func openingPreference(for mime: String, action: AssetOpenAction) -> AssetPreviewStrategy? {
        guard let rawValue = openingPreferences[mime.lowercased()]?[action.rawValue],
              let choice = AssetPreviewStrategy(rawValue: rawValue),
              AssetPreviewStrategy.choices(for: mime).contains(choice) else { return nil }
        return choice
    }

    func setOpeningPreference(_ choice: AssetPreviewStrategy?, for mime: String, action: AssetOpenAction) {
        let key = mime.lowercased()
        var choices = openingPreferences[key] ?? [:]
        choices[action.rawValue] = choice?.rawValue
        openingPreferences[key] = choices.isEmpty ? nil : choices
        UserDefaults.standard.set(openingPreferences, forKey: "assetOpeningPreferences")
    }

    func removeOpeningExceptions(for mime: String) {
        openingPreferences.removeValue(forKey: mime.lowercased())
        UserDefaults.standard.set(openingPreferences, forKey: "assetOpeningPreferences")
    }

    func categoryOpeningPreference(for kind: AssetMediaKind, action: AssetOpenAction) -> AssetPreviewStrategy? {
        guard let rawValue = categoryOpeningPreferences[kind.rawValue]?[action.rawValue],
              let choice = AssetPreviewStrategy(rawValue: rawValue),
              AssetPreviewStrategy.choices(for: kind).contains(choice) else { return nil }
        return choice
    }

    func setCategoryOpeningPreference(_ choice: AssetPreviewStrategy?, for kind: AssetMediaKind, action: AssetOpenAction) {
        var choices = categoryOpeningPreferences[kind.rawValue] ?? [:]
        choices[action.rawValue] = choice?.rawValue
        categoryOpeningPreferences[kind.rawValue] = choices.isEmpty ? nil : choices
        UserDefaults.standard.set(categoryOpeningPreferences, forKey: "assetCategoryOpeningPreferences")
    }

    func effectiveOpeningPreference(for mime: String, action: AssetOpenAction) -> AssetPreviewStrategy? {
        if let choice = openingPreference(for: mime, action: action) { return choice }
        let kind = AssetMediaKind(mimeType: mime)
        guard let choice = categoryOpeningPreference(for: kind, action: action),
              AssetPreviewStrategy.choices(for: mime).contains(choice) else { return nil }
        return choice
    }

    func openingStrategy(for asset: LibraryAsset, action: AssetOpenAction,
                         in snapshot: LibrarySnapshot) async -> AssetPreviewStrategy {
        let mime = asset.mimeType.lowercased()
        if let choice = effectiveOpeningPreference(for: mime, action: action) { return choice }
        let isMultipage = mime == "image/tiff" ? await Task.detached {
            let count = snapshot.originalURL(for: asset).flatMap(AssetImageIO.imageCount)
            return (count ?? 0) > 1
        }.value : false
        return action.strategy(in: AssetMedia.previewPolicy(for: mime, isMultipageTIFF: isMultipage))
    }

    func openWithDefaultApp(_ asset: LibraryAsset) {
        guard let snapshot else { return }
        Task { await openFile(asset, in: snapshot, using: .defaultApp) }
    }

    func performFileAction(_ action: AssetFileAction, for asset: LibraryAsset,
                           feedbackAt destination: ReferenceWritableKeyPath<Workspace, Feedback?>? = nil) {
        switch action {
        case .rename:
            if !loading { assetToRename = asset }
        case .updateFromFile:
            chooseOriginalUpdate(asset, feedbackAt: destination)
        case .updateFromClipboard:
            updateOriginalFromClipboard(asset, feedbackAt: destination)
        case .rereadOriginal:
            rereadOriginal(asset, feedbackAt: destination)
        case .openDefault:
            openWithDefaultApp(asset)
        case .export:
            export([asset.id], scope: .all)
        case .delete:
            delete([asset.id])
        case .copyFile, .copyPath, .copyAsPNG, .reveal:
            guard let original = snapshot?.originalURL(for: asset) else {
                feedback = Feedback(title: "原文件不可用", message: "找不到 \(asset.name) 的原文件。")
                return
            }
            if action == .reveal {
                NSWorkspace.shared.activateFileViewerSelecting([original])
                return
            }
            if action == .copyAsPNG {
                copyAsPNG(original)
                return
            }
            let clipboard = NSPasteboard.general
            clipboard.clearContents()
            let written = action == .copyFile ? clipboard.writeObjects([original as NSURL])
                : clipboard.setString(original.path, forType: .string)
            if !written {
                feedback = Feedback(title: "无法复制", message: "无法将 \(asset.name) 写入剪贴板。")
            }
        }
    }

    private func copyAsPNG(_ original: URL) {
        perform("无法复制图片", reload: false) { _ in
            AssetImageIO.pngData(original)
        } completed: { [weak self] png in
            guard let png else {
                self?.feedback = .init(title: "无法复制图片", message: "无法将原图解码为 PNG。")
                return
            }
            let clipboard = NSPasteboard.general
            clipboard.clearContents()
            if !clipboard.setData(png, forType: .png) {
                self?.feedback = .init(title: "无法复制图片", message: "无法将 PNG 写入剪贴板。")
            }
        }
    }

    private func chooseOriginalUpdate(_ asset: LibraryAsset,
                                      feedbackAt destination: ReferenceWritableKeyPath<Workspace, Feedback?>?) {
        guard !loading, asset.storageMode == "managed", let snapshot else { return }
        let panel = NSOpenPanel()
        panel.message = "选择与库内原件格式相同的新版文件。"
        panel.prompt = "选择"
        panel.canChooseDirectories = false
        panel.allowedContentTypes = AssetMedia.importTypes
        guard panel.runModal() == .OK, let source = panel.url else { return }
        confirmOriginalUpdate(asset, from: .file(source), fromClipboard: false, in: snapshot.indexURL, feedbackAt: destination)
    }

    private func updateOriginalFromClipboard(_ asset: LibraryAsset,
                                             feedbackAt destination: ReferenceWritableKeyPath<Workspace, Feedback?>?) {
        guard !loading, asset.storageMode == "managed", let snapshot else { return }
        let feedbackPath = destination ?? \.feedback
        let clipboard = NSPasteboard.general
        let urls = clipboardFileURLs(clipboard)
        let source: OriginalUpdateSource
        if !urls.isEmpty {
            var directory = ObjCBool(false)
            guard urls.count == 1, let url = urls.first, url.isFileURL,
                  FileManager.default.fileExists(atPath: url.path, isDirectory: &directory), !directory.boolValue else {
                self[keyPath: feedbackPath] = .init(title: "无法从剪贴板更新", message: "请复制一个可读取的文件，然后重试。")
                return
            }
            source = .file(url)
        } else {
            guard let image = clipboardImage(clipboard, matching: asset.mimeType.lowercased()) else {
                self[keyPath: feedbackPath] = .init(title: "无法从剪贴板更新", message: "请复制一张可用于当前格式的图片，或复制一个与库内原件格式相同的文件。")
                return
            }
            source = .image(image)
        }
        confirmOriginalUpdate(asset, from: source, fromClipboard: true, in: snapshot.indexURL, feedbackAt: destination)
    }

    private enum OriginalUpdateSource: Sendable {
        case file(URL)
        case image(ClipboardImage)

        var name: String {
            switch self {
            case .file(let url): url.lastPathComponent
            case .image: "剪贴板图片"
            }
        }
    }

    private func confirmOriginalUpdate(_ asset: LibraryAsset, from source: OriginalUpdateSource,
                                       fromClipboard: Bool, in index: URL,
                                       feedbackAt destination: ReferenceWritableKeyPath<Workspace, Feedback?>?) {
        guard !loading, snapshot?.indexURL == index else { return }
        if case .file(let url) = source, AssetMedia.mimeType(forExtension: url.pathExtension) != asset.mimeType.lowercased() {
            self[keyPath: destination ?? \.feedback] = .init(title: "无法更新原件", message: "请选择或复制与库内原件格式相同的文件。")
            return
        }

        let confirmation = NSAlert()
        confirmation.messageText = "更新「\(asset.name)」的原件？"
        let acceptingNewBaseline = asset.currentVersion == nil
        confirmation.informativeText = "将使用「\(source.name)」更新原件。引用该素材的所有项目都会使用新版。"
            + (acceptingNewBaseline ? "若工作文件与原索引不一致，将以所选内容建立首个版本。"
                                   : "更新成功后，可在版本历史中恢复已确认的旧版。")
        confirmation.addButton(withTitle: "更新")
        confirmation.addButton(withTitle: "取消")
        guard confirmation.runModal() == .alertFirstButtonReturn, snapshot?.indexURL == index else { return }

        perform("无法更新原件", refreshImages: true, cancellable: true, feedbackAt: destination) { index in
            switch source {
            case .file(let url):
                return try await LibraryStore.replaceOriginal(asset.id, with: url, in: index, fromClipboard: fromClipboard, acceptingNewBaseline: acceptingNewBaseline)
            case .image(let image):
                return try await image.withTemporaryFile { url in
                    try await LibraryStore.replaceOriginal(asset.id, with: url, in: index, fromClipboard: true, acceptingNewBaseline: acceptingNewBaseline)
                }
            }
        } completed: { [weak self] result in
            self?.presentOriginalUpdate(result, feedbackAt: destination)
        }
    }

    func rereadOriginal(_ asset: LibraryAsset,
                        feedbackAt destination: ReferenceWritableKeyPath<Workspace, Feedback?>? = nil) {
        if asset.currentVersion == nil {
            let confirmation = NSAlert()
            confirmation.messageText = "确认当前工作文件？"
            confirmation.informativeText = "AssetCrate 将校验磁盘上的内容，并将可用内容登记为「\(asset.name)」的首个版本。"
            confirmation.addButton(withTitle: "确认并读取")
            confirmation.addButton(withTitle: "取消")
            guard confirmation.runModal() == .alertFirstButtonReturn else { return }
        }
        perform("无法重新读取原件", refreshImages: true, cancellable: true, feedbackAt: destination) { index in
            try await LibraryStore.rereadOriginal(asset.id, in: index)
        } completed: { [weak self] result in
            self?.presentOriginalUpdate(result, feedbackAt: destination)
        }
    }

    func restoreVersion(_ version: AssetVersion, for asset: LibraryAsset, in index: URL) {
        guard !loading, snapshot?.indexURL == index else { return }
        let confirmation = NSAlert()
        confirmation.messageText = "恢复「\(asset.name)」的 v\(version.number)？"
        confirmation.informativeText = "将创建一条恢复记录，引用该素材的所有项目会使用恢复后的内容。"
        confirmation.addButton(withTitle: "恢复")
        confirmation.addButton(withTitle: "取消")
        guard confirmation.runModal() == .alertFirstButtonReturn, snapshot?.indexURL == index else { return }
        perform("无法恢复版本", refreshImages: true, cancellable: true, feedbackAt: \.versionHistoryFeedback) { index in
            try await LibraryStore.restoreVersion(version.number, for: asset.id, in: index)
        } completed: { [weak self] result in
            self?.presentOriginalUpdate(result, feedbackAt: \.versionHistoryFeedback)
        }
    }

    func removeVersion(_ version: AssetVersion, for asset: LibraryAsset, in index: URL) {
        guard !loading, snapshot?.indexURL == index else { return }
        let confirmation = NSAlert()
        confirmation.messageText = "移除「\(asset.name)」的 v\(version.number)？"
        confirmation.informativeText = "移除的版本记录无法恢复。其他版本引用的快照会保留。"
        confirmation.addButton(withTitle: "移除").hasDestructiveAction = true
        confirmation.addButton(withTitle: "取消")
        guard confirmation.runModal() == .alertFirstButtonReturn, snapshot?.indexURL == index else { return }
        perform("无法移除版本", feedbackAt: \.versionHistoryFeedback) { index in
            try LibraryStore.removeVersion(version.number, for: asset.id, in: index)
        }
    }

    func retryTrashing(_ backup: OriginalBackup) {
        perform("无法将旧原件移入废纸篓") { index in
            try LibraryStore.retryTrashingOriginal(backup.id, in: index)
        }
    }

    private func presentOriginalUpdate(_ result: OriginalUpdateResult,
                                       feedbackAt destination: ReferenceWritableKeyPath<Workspace, Feedback?>? = nil) {
        let feedbackPath = destination ?? \.feedback
        switch result {
        case .unchanged:
            self[keyPath: feedbackPath] = .init(title: "原件无变化", message: "文件内容和索引已经一致。")
        case .duplicate(let id):
            let name = snapshot?.asset(withID: id)?.name ?? id
            self[keyPath: feedbackPath] = .init(title: "相同内容已入库", message: "该文件与「\(name)」的原件内容一致。", locateAsset: id)
        case .updated(let backup):
            if let backup {
                self[keyPath: feedbackPath] = .init(title: "已更新原件，旧原件待处理",
                    message: "旧原件保存在以下位置。可在素材详情中重试移入废纸篓。\n\(backup.url.path)")
            }
        }
    }

    func renameAsset(_ asset: LibraryAsset, to name: String) async throws {
        guard !loading else { throw CocoaError(.fileLocking, userInfo: [NSLocalizedDescriptionKey: "素材库正在使用，请稍后重试。"]) }
        guard let index = snapshot?.indexURL else { throw LibraryError.invalidIndex }
        loading = true
        defer { loading = false }
        await pendingEdits?.value
        let updated = try await Task.detached(priority: .userInitiated) {
            try LibraryStore.renameAsset(asset.id, to: name, in: index)
            return try LibraryStore.fetchAssets(ids: [asset.id], in: index)
        }.value
        if let current = snapshot, current.indexURL == index, updated.count == 1,
           let patched = current.patching(updatedAssets: updated) {
            applySnapshot(patched)
        } else {
            let result = try await Task.detached(priority: .userInitiated) {
                try LibraryStore.open(index)
            }.value
            applySnapshot(result)
        }
    }

    func openFile(_ asset: LibraryAsset, in snapshot: LibrarySnapshot, using strategy: AssetPreviewStrategy) async {
        let original = await Task.detached { snapshot.originalURL(for: asset) }.value
        guard !Task.isCancelled else { return }
        guard let original else {
            feedback = Feedback(title: "无法打开素材", message: "找不到 \(asset.name) 的原文件。")
            return
        }
        do {
            if asset.storageMode == "managed", strategy != .inApp {
                let task = Task.detached(priority: .userInitiated) {
                    try await LibraryStore.ensureVersionBaseline(for: asset.id, in: snapshot.indexURL)
                }
                _ = try await task.value
                guard !Task.isCancelled, self.snapshot?.indexURL == snapshot.indexURL,
                      self.snapshot?.vaultURL == snapshot.vaultURL else { return }
            }
            let system = NSWorkspace.shared
            switch strategy {
            case .quickLook:
                if !quickLook.show(original) {
                    feedback = Feedback(title: "无法打开 Quick Look", message: "可用默认应用打开 \(asset.name)。")
                }
            case .systemPreview:
                guard let app = system.urlForApplication(withBundleIdentifier: "com.apple.Preview") else {
                    feedback = Feedback(title: "无法打开素材", message: "找不到 macOS 的「预览」应用。")
                    return
                }
                _ = try await system.open([original], withApplicationAt: app, configuration: .init())
            case .defaultApp:
                _ = try await system.open(original, configuration: .init())
            case .inApp:
                break
            }
        } catch {
            feedback = Feedback(title: "无法打开素材", message: error.localizedDescription)
        }
    }

    func locateLegacyOriginal(_ asset: LibraryAsset) {
        perform("无法定位原图", reload: false) { index in
            try LibraryStore.locateLegacyOriginal(asset.id, in: index)
        } completed: { [weak self] original in
            if let original { NSWorkspace.shared.activateFileViewerSelecting([original]) }
            else { self?.feedback = Feedback(title: "未找到原图", message: "可以手动选择移位后的原文件。") }
        }
    }

    func relinkLegacyOriginal(_ asset: LibraryAsset) {
        guard !loading else { return }
        let panel = NSOpenPanel()
        panel.message = "请选择要关联给 \(asset.name) 的原文件。"
        panel.allowedContentTypes = AssetMedia.importTypes
        panel.directoryURL = URL(fileURLWithPath: asset.path).deletingLastPathComponent()
        guard panel.runModal() == .OK, let source = panel.url else { return }
        perform("无法重新关联原文件") { try await LibraryStore.relinkLegacyOriginal(asset.id, to: source, in: $0) }
    }

    func delete(_ ids: Set<String>) {
        guard !ids.isEmpty, !loading, let snapshot else { return }
        let projects = Set(ids.flatMap { snapshot.memberships(forAsset: $0) }.map(\.projectID))
        let names = projects.compactMap { snapshot.project(withID: $0)?.name }
        let confirmation = NSAlert()
        confirmation.messageText = "删除 \(ids.count) 项素材？"
        confirmation.informativeText = "托管原件将移到废纸篓，版本历史随素材移除。旧外链将移除索引。"
        if !names.isEmpty { confirmation.informativeText += "\n受影响的项目：\(names.joined(separator: "、"))" }
        confirmation.addButton(withTitle: "删除").hasDestructiveAction = true
        confirmation.addButton(withTitle: "取消")
        guard confirmation.runModal() == .alertFirstButtonReturn else { return }
        perform("无法删除素材") { index in
            try LibraryStore.deleteAssets(ids, in: index)
        } completed: { [weak self] result in
            self?.present(result, verb: "删除")
        }
    }

    func deleteArchivedProject(_ project: LibraryProject, onlyIfEmpty: Bool = false) {
        perform("无法删除归档项目", feedbackAt: \.settingsFeedback) { index in
            try LibraryStore.deleteArchivedProject(project.id, in: index, onlyIfEmpty: onlyIfEmpty)
        } completed: { [weak self] result in
            guard let self, !result.problems.isEmpty else { return }
            let summary = "已移除 \(result.completed) 项独有素材。"
            let title = self.snapshot?.projects.contains { $0.id == project.id } == true
                ? "归档项目未删完，可以重试" : "归档项目已删除，部分文件需要清理"
            self.settingsFeedback = Feedback(title: title, message: ([summary] + result.problems.prefix(5)).joined(separator: "\n"))
        }
    }

    func present(_ result: DeliveryResult, verb: String, reveal: URL? = nil) {
        let details = (["已\(verb) \(result.completed) 项，\(result.problems.count) 条问题。"]
                       + result.problems.prefix(5)).joined(separator: "\n")
        feedback = Feedback(title: "\(verb)结果", message: details, reveal: reveal)
    }

    private func presentMove(_ result: VaultMoveResult, summary: String) {
        let message = ([summary] + result.problems.prefix(5)).joined(separator: "\n")
        settingsFeedback = Feedback(title: "托管库搬迁", message: message)
    }

    private func chooseDirectory(_ message: String) -> URL? {
        let picker = NSOpenPanel()
        picker.message = message
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.canCreateDirectories = true
        return picker.runModal() == .OK ? picker.url : nil
    }

    func open(_ index: URL, remember: Bool = false, refreshImages: Bool = false,
              feedbackAt destination: ReferenceWritableKeyPath<Workspace, Feedback?>? = nil) async {
        let id = UUID()
        request = id
        loading = true
        let feedbackPath = destination ?? \.feedback
        self[keyPath: feedbackPath] = nil
        defer { if request == id { loading = false } }
        await pendingEdits?.value
        do {
            let result = try await Task.detached(priority: .userInitiated) {
                try LibraryStore.open(index)
            }.value
            guard request == id else { return }
            applySnapshot(result, refreshImages: refreshImages)
            if remember { UserDefaults.standard.set(result.indexURL.path, forKey: savedIndexKey) }
        } catch {
            guard request == id else { return }
            self[keyPath: feedbackPath] = Feedback(title: "无法打开素材库", message: error.localizedDescription)
        }
    }

    private func applySnapshot(_ result: LibrarySnapshot, refreshImages: Bool = false) {
        let switching = snapshot?.indexURL != result.indexURL
        if switching {
            originalStatuses = [:]
            scope = .all
            query = ""
            selection.removeAll()
        } else if !selection.isEmpty {
            let remaining = selection.filter { result.asset(withID: $0) != nil }
            if remaining != selection { selection = remaining }
        }
        if switching || refreshImages || snapshot?.vaultURL != result.vaultURL { loader = ImageLoader() }
        if let project = scope.projectID, !result.projects.contains(where: { $0.id == project }) { scope = .all }
        if case .category(let project, let category) = scope,
           !result.categories.contains(where: { $0.id == category && $0.projectID == project }) {
            scope = .project(project)
        }
        snapshot = result
        if switching || refreshImages { backfillModelThumbnails(for: result) }
    }

    private func backfillModelThumbnails(for library: LibrarySnapshot) {
        modelThumbnailBackfill?.cancel()
        guard library.assets.contains(where: { $0.mediaKind == .model && $0.thumbnailPath.isEmpty }) else { return }
        let index = library.indexURL
        modelThumbnailBackfill = Task(priority: .utility) { [weak self] in
            guard let updated = try? await LibraryStore.backfillModelThumbnails(in: index), updated > 0,
                  !Task.isCancelled, let self, self.snapshot?.indexURL == index,
                  !self.loading, self.feedback == nil else { return }
            await self.open(index)
        }
    }
}


enum ManagedOriginalStatus: Equatable {
    case waiting, checking, failed(String)
}

extension Workspace {
    private struct PendingOriginal {
        let asset: LibraryAsset
        let observation: ManagedOriginalObservation
        let firstSeen: ContinuousClock.Instant
        var status: ManagedOriginalStatus?
        var finished = false
    }

    func monitorManagedOriginals(indexURL: URL, vaultURL: URL, assetsURL: URL) async {
        let clock = ContinuousClock()
        var pending: [String: PendingOriginal] = [:]
        var shouldRefresh = false

        enum MonitorSignal: Sendable {
            case fsEvent(VaultDirectoryEvent)
            case debounceWakeup
        }

        let monitor = VaultDirectoryMonitor(assetsURL: assetsURL)
        defer { monitor.stop() }

        var signalContinuation: AsyncStream<MonitorSignal>.Continuation!
        let signals = AsyncStream<MonitorSignal>(bufferingPolicy: .bufferingNewest(64)) { continuation in
            signalContinuation = continuation
        }
        let forwarder = Task(priority: .utility) {
            for await event in monitor.events {
                signalContinuation.yield(.fsEvent(event))
            }
            signalContinuation.finish()
        }
        var debounceTask: Task<Void, Never>?
        defer {
            debounceTask?.cancel()
            forwarder.cancel()
            signalContinuation.finish()
        }

        func scheduleDebounceIfNeeded(hasDeferredWork: Bool) {
            debounceTask?.cancel()
            debounceTask = nil
            if hasDeferredWork {
                debounceTask = Task {
                    try? await Task.sleep(for: .milliseconds(500))
                    if !Task.isCancelled { signalContinuation.yield(.debounceWakeup) }
                }
                return
            }
            var earliest: ContinuousClock.Instant?
            for item in pending.values where !item.finished {
                let target = item.firstSeen + .seconds(2)
                if let current = earliest {
                    if target < current { earliest = target }
                } else {
                    earliest = target
                }
            }
            guard let earliest else { return }
            let remaining = earliest - clock.now
            let delay: Duration = remaining > .zero ? remaining : .milliseconds(50)
            debounceTask = Task {
                try? await Task.sleep(for: delay)
                if !Task.isCancelled { signalContinuation.yield(.debounceWakeup) }
            }
        }

        func processScan(targetIDs: Set<String>?) async -> Bool {
            guard !Task.isCancelled,
                  let current = snapshot, current.indexURL == indexURL, current.vaultURL == vaultURL else {
                return false
            }
            if loading { return true }

            let candidates: [LibraryAsset]
            if let targetIDs {
                var list: [LibraryAsset] = []
                var seen = Set<String>()
                for id in targetIDs where seen.insert(id).inserted {
                    if let asset = current.asset(withID: id), asset.storageMode == "managed" {
                        list.append(asset)
                    } else {
                        pending.removeValue(forKey: id)
                    }
                }
                for id in pending.keys where seen.insert(id).inserted {
                    if let asset = current.asset(withID: id), asset.storageMode == "managed" {
                        list.append(asset)
                    } else {
                        pending.removeValue(forKey: id)
                    }
                }
                candidates = list
            } else {
                candidates = current.assets.filter { $0.storageMode == "managed" }
            }

            let observations = await Task.detached(priority: .utility) {
                candidates.map { ($0, LibraryStore.observeManagedOriginal($0, in: current)) }
            }.value
            guard !Task.isCancelled else { return false }
            guard !loading, snapshot?.indexURL == current.indexURL, snapshot?.vaultURL == current.vaultURL else {
                return true
            }

            if targetIDs == nil {
                let validIDs = Set(observations.map { $0.0.id })
                pending = pending.filter { validIDs.contains($0.key) }
            }
            for (asset, observed) in observations {
                guard observed.requiresConfirmation || asset.currentVersion == nil else {
                    pending.removeValue(forKey: asset.id)
                    continue
                }
                let previous = pending[asset.id]
                if previous?.observation != observed || previous?.asset != asset {
                    pending[asset.id] = PendingOriginal(
                        asset: asset,
                        observation: observed,
                        firstSeen: clock.now,
                        status: observed.requiresConfirmation ? .waiting : nil
                    )
                }
            }
            publishOriginalStatuses(pending)

            let ready = observations.compactMap { asset, _ -> PendingOriginal? in
                guard let candidate = pending[asset.id], !candidate.finished,
                      clock.now - candidate.firstSeen >= .seconds(2) else { return nil }
                return candidate
            }
            for item in ready.prefix(4) {
                guard !Task.isCancelled, !loading, snapshot?.indexURL == current.indexURL,
                      snapshot?.vaultURL == current.vaultURL else { break }
                let id = item.asset.id
                if item.observation.requiresConfirmation {
                    pending[id]?.status = .checking
                    publishOriginalStatuses(pending)
                }
                let task = Task.detached(priority: .utility) { () throws -> String? in
                    if let problem = item.observation.problem { return problem }
                    if item.asset.currentVersion == nil {
                        _ = try await LibraryStore.ensureVersionBaseline(for: id, in: current.indexURL)
                    } else {
                        let result = try await LibraryStore.confirmExternalOriginal(id, observed: item.observation,
                                                                                    in: current.indexURL)
                        if case .duplicate(let existing) = result {
                            let name = current.asset(withID: existing)?.name ?? existing
                            return "内容已由「\(name)」托管。"
                        }
                    }
                    return nil
                }
                do {
                    let problem = try await withTaskCancellationHandler {
                        try await task.value
                    } onCancel: { task.cancel() }
                    pending[id]?.status = problem.map(ManagedOriginalStatus.failed)
                    pending[id]?.finished = true
                    shouldRefresh = shouldRefresh || problem == nil
                } catch is CancellationError {
                    return false
                } catch {
                    pending[id]?.status = .failed(error.localizedDescription)
                    pending[id]?.finished = !LibraryStore.shouldRetryOriginalCheck(after: error)
                }
                publishOriginalStatuses(pending)
            }
            if shouldRefresh, !loading, !Task.isCancelled,
               snapshot?.indexURL == current.indexURL, snapshot?.vaultURL == current.vaultURL {
                let fresh = await Task.detached(priority: .utility) { try? LibraryStore.open(current.indexURL) }.value
                if let fresh, !loading, !Task.isCancelled, snapshot?.indexURL == current.indexURL,
                   snapshot?.vaultURL == current.vaultURL {
                    applySnapshot(fresh)
                    shouldRefresh = false
                    // Re-evaluate remaining pending items against the fresh snapshot.
                    for id in Array(pending.keys) {
                        if let asset = fresh.asset(withID: id), asset.currentVersion != nil, !asset.hasUnconfirmedOriginal,
                           pending[id]?.finished == true, case .none = pending[id]?.status {
                            pending.removeValue(forKey: id)
                        }
                    }
                    publishOriginalStatuses(pending)
                }
            }
            return ready.count > 4
        }

        // Initial one-time sweep on library open to catch offline edits or unbaselined managed assets.
        var deferredFullRescan = false
        var deferredIDs = Set<String>()
        let hasMoreInitial = await processScan(targetIDs: nil)
        if hasMoreInitial { deferredFullRescan = true }
        scheduleDebounceIfNeeded(hasDeferredWork: deferredFullRescan)

        // Event-driven loop: 0% CPU when idle; wakes immediately on FSEvents or pending debounce timers.
        for await signal in signals {
            guard !Task.isCancelled,
                  let current = snapshot, current.indexURL == indexURL, current.vaultURL == vaultURL else {
                return
            }
            switch signal {
            case .fsEvent(.fullRescan):
                deferredFullRescan = true
                deferredIDs.removeAll()
            case .fsEvent(.changedAssetIDs(let ids)):
                if !deferredFullRescan { deferredIDs.formUnion(ids) }
            case .debounceWakeup:
                break
            }

            if loading {
                scheduleDebounceIfNeeded(hasDeferredWork: true)
                continue
            }

            let targetIDs: Set<String>? = deferredFullRescan ? nil : deferredIDs
            deferredFullRescan = false
            deferredIDs.removeAll()

            let needsRetry = await processScan(targetIDs: targetIDs)
            if needsRetry {
                if targetIDs == nil { deferredFullRescan = true }
                else if let targetIDs { deferredIDs.formUnion(targetIDs) }
            }
            scheduleDebounceIfNeeded(hasDeferredWork: deferredFullRescan || !deferredIDs.isEmpty)
        }
    }

    private func publishOriginalStatuses(_ pending: [String: PendingOriginal]) {
        let statuses = pending.compactMapValues(\.status)
        if originalStatuses != statuses { originalStatuses = statuses }
    }
}

private final class MemoryLifecycleMonitor {
    private let pressureSource: DispatchSourceMemoryPressure
    private var observers: [NSObjectProtocol] = []

    init(
        onMemoryPressure: @escaping @Sendable () -> Void,
        onDidResignActive: @escaping @Sendable () -> Void,
        onDidBecomeActive: @escaping @Sendable () -> Void,
        onImmediateBackground: @escaping @Sendable () -> Void
    ) {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler(handler: onMemoryPressure)
        source.resume()
        self.pressureSource = source

        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { _ in
            onDidResignActive()
        })
        observers.append(center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            onDidBecomeActive()
        })
        observers.append(center.addObserver(forName: NSApplication.didHideNotification, object: nil, queue: .main) { _ in
            onImmediateBackground()
        })
        observers.append(center.addObserver(forName: NSWindow.didMiniaturizeNotification, object: nil, queue: .main) { _ in
            onImmediateBackground()
        })
    }

    deinit {
        pressureSource.cancel()
        let center = NotificationCenter.default
        for token in observers {
            center.removeObserver(token)
        }
    }
}
