import AppKit
import AssetCrateCore
import SwiftUI
import UniformTypeIdentifiers

@main
struct AssetCrateApp: App {
    @StateObject private var workspace = Workspace()
    @AppStorage("appearancePreference") private var appearance: AppearancePreference = .system
    @State private var showingAgentReview = false

    var body: some Scene {
        Window("AssetCrate", id: "workspace") {
            WorkspaceView(workspace: workspace)
                .frame(minWidth: 900, minHeight: 560)
                .onChange(of: appearance, initial: true) {
                    NSApp.appearance = appearance.appKitAppearance
                }
                .task { await workspace.openDefault() }
                .sheet(isPresented: $showingAgentReview) {
                    if let index = workspace.snapshot?.indexURL { AgentReviewSheet(index: index) }
                }
        }
        .windowStyle(.hiddenTitleBar)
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
                Button("取消导入或重建", action: workspace.cancelMediaWork)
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

enum AssetFileAction: Int, CaseIterable {
    case copyFile, copyPath, reveal, export, openDefault, rename

    var title: String {
        switch self {
        case .copyFile: "复制文件"
        case .copyPath: "复制路径"
        case .reveal: "在 Finder 中显示"
        case .export: "导出…"
        case .openDefault: "用默认应用打开"
        case .rename: "重命名…"
        }
    }
}

@MainActor
final class Workspace: ObservableObject {
    @Published private(set) var snapshot: LibrarySnapshot?
    @Published private(set) var loader = ImageLoader()
    @Published private(set) var loading = false
    @Published var feedback: Feedback?
    @Published var settingsFeedback: Feedback?
    @Published var assetToRename: LibraryAsset?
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
    @Published private var cancelMediaOperation: (() -> Void)?
    var canCancelMediaOperation: Bool { cancelMediaOperation != nil }

    func cancelMediaWork() {
        cancelMediaOperation?()
    }
    private let savedIndexKey = "lastLibraryIndex"

    var matchingAssets: [LibraryAsset] { snapshot?.matching(scope, query: query) ?? [] }
    var singleSelectedAsset: LibraryAsset? {
        guard selection.count == 1 else { return nil }
        return snapshot?.assets.first { selection.contains($0.id) }
    }
    var canImport: Bool { !loading && acceptsImport(into: scope) }

    struct Feedback: Identifiable {
        let id = UUID()
        let title: String
        let message: String
        var reveal: URL? = nil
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
        let urls = (clipboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? [])
            .filter { url in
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
            let manager = FileManager.default
            let directory = manager.temporaryDirectory.appendingPathComponent("assetcrate-clipboard-\(UUID())", isDirectory: true)
            try manager.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? manager.removeItem(at: directory) }
            let source = directory.appendingPathComponent("剪贴板图片").appendingPathExtension(image.format)
            try image.data.write(to: source)
            return try await LibraryStore.importFiles([source], into: index, mode: .copy, scope: target)
        }
    }

    private func clipboardImage(_ clipboard: NSPasteboard) -> (data: Data, format: String)? {
        for (type, format) in [(UTType.png, "png"), (.jpeg, "jpg"), (.gif, "gif"), (.webP, "webp")] {
            if let data = clipboard.data(forType: .init(type.identifier)), !data.isEmpty {
                return (data, format)
            }
        }
        guard let image = NSImage(pasteboard: clipboard), let tiff = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff), let png = bitmap.representation(using: .png, properties: [:]) else { return nil }
        return (png, "png")
    }

    private func acceptsImport(into target: LibraryScope) -> Bool {
        guard let snapshot else { return false }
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

    func perform<T: Sendable>(_ title: String, reload: Bool = true,
                              feedbackAt destination: ReferenceWritableKeyPath<Workspace, Feedback?>? = nil,
                              operation: @escaping @Sendable (URL) async throws -> T,
                              completed: @escaping (T) -> Void = { _ in }) {
        guard !loading, let index = snapshot?.indexURL else { return }
        let feedbackPath = destination ?? \.feedback
        self[keyPath: feedbackPath] = nil
        loading = true
        Task {
            await pendingEdits?.value
            do {
                let result = try await Task.detached(priority: .userInitiated) { try await operation(index) }.value
                if reload { await open(index, feedbackAt: destination) }
                else { loading = false }
                if self[keyPath: feedbackPath] == nil { completed(result) }
            } catch {
                if reload { await open(index, feedbackAt: destination) }
                self[keyPath: feedbackPath] = Feedback(title: title, message: error.localizedDescription)
                loading = false
            }
        }
    }

    func change(_ change: ProjectChange, navigate: Bool = false, fromSettings: Bool = false) {
        perform("无法保存项目", feedbackAt: fromSettings ? \.settingsFeedback : \.feedback) { index in
            try LibraryStore.changeProject(change, in: index)
        } completed: { [weak self] destination in
            guard let self else { return }
            if case .archive(let id, true) = change, self.scope.projectID == id {
                self.scope = .all
            } else if navigate, let destination {
                self.scope = destination
            }
        }
    }

    func edit(_ changes: [AssetChange], ids: Set<String>, completed: @escaping () -> Void = {}) {
        guard !ids.isEmpty, !loading, let index = snapshot?.indexURL else { return }
        let previousEdit = pendingEdits
        pendingEdits = Task {
            await previousEdit?.value
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    try LibraryStore.changeAssets(changes, ids: ids, in: index)
                    return try LibraryStore.open(index)
                }.value
                applySnapshot(result)
                completed()
            } catch {
                feedback = Feedback(title: "无法保存素材", message: error.localizedDescription)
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

    func syncProjectAssets(_ scope: LibraryScope) {
        guard !loading else { return }
        let project: String
        let category: String?
        switch scope {
        case .project(let id):
            project = id
            category = nil
        case .category(let id, let categoryID):
            project = id
            category = categoryID
        default:
            return
        }
        let panel = NSOpenPanel()
        panel.message = "选择工程中的目标素材文件夹。将同步该范围内的全部素材。"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        let formats: [ResourceManifestFormat] = [.json, .typescript, .swift]
        let manifest = NSPopUpButton()
        manifest.addItems(withTitles: ["不生成资源清单", "JSON 资源清单", "TypeScript 资源清单", "Swift 资源清单"])
        manifest.sizeToFit()
        panel.accessoryView = manifest
        panel.isAccessoryViewDisclosed = true
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        let format = manifest.indexOfSelectedItem > 0 ? formats[manifest.indexOfSelectedItem - 1] : nil
        let request = ProjectSyncRequest(projectId: project, categoryId: category, destination: destination.path, manifest: format)
        perform("无法同步素材", reload: false) { index in
            try LibraryStore.syncProject(request, in: index)
        } completed: { [weak self] result in
            let summary = "已复制 \(result.copied) 项，复用 \(result.reused) 项，失败 \(result.problems.count) 项。"
            let detail = ([summary, result.manifestPath].compactMap { $0 } + result.problems.prefix(5)).joined(separator: "\n")
            self?.feedback = .init(title: "同步结果", message: detail, reveal: destination)
        }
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

    func performFileAction(_ action: AssetFileAction, for asset: LibraryAsset) {
        switch action {
        case .rename:
            if !loading { assetToRename = asset }
        case .openDefault:
            openWithDefaultApp(asset)
        case .export:
            export([asset.id], scope: .all)
        case .copyFile, .copyPath, .reveal:
            guard let original = snapshot?.originalURL(for: asset) else {
                feedback = Feedback(title: "原文件不可用", message: "找不到 \(asset.name) 的原文件。")
                return
            }
            if action == .reveal {
                NSWorkspace.shared.activateFileViewerSelecting([original])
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

    func renameAsset(_ asset: LibraryAsset, to name: String) async throws {
        guard !loading else { throw CocoaError(.fileLocking, userInfo: [NSLocalizedDescriptionKey: "素材库正在使用，请稍后重试。"]) }
        guard let index = snapshot?.indexURL else { throw LibraryError.invalidIndex }
        loading = true
        defer { loading = false }
        await pendingEdits?.value
        let result = try await Task.detached(priority: .userInitiated) {
            try LibraryStore.renameAsset(asset.id, to: name, in: index)
            return try LibraryStore.open(index)
        }.value
        applySnapshot(result)
    }

    func openFile(_ asset: LibraryAsset, in snapshot: LibrarySnapshot, using strategy: AssetPreviewStrategy) async {
        let original = await Task.detached { snapshot.originalURL(for: asset) }.value
        guard !Task.isCancelled else { return }
        guard let original else {
            feedback = Feedback(title: "无法打开素材", message: "找不到 \(asset.name) 的原文件。")
            return
        }
        do {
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
        let projects = Set(snapshot.memberships.filter { ids.contains($0.assetID) }.map(\.projectID))
        let names = snapshot.projects.filter { projects.contains($0.id) }.map(\.name)
        let confirmation = NSAlert()
        confirmation.messageText = "删除 \(ids.count) 项素材？"
        confirmation.informativeText = "托管原图将移到废纸篓，旧外链将移除索引。"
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

    func deleteArchivedProject(_ project: LibraryProject) {
        perform("无法删除归档项目", feedbackAt: \.settingsFeedback) { index in
            try LibraryStore.deleteArchivedProject(project.id, in: index)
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
            scope = .all
            query = ""
            selection.removeAll()
        } else if !selection.isEmpty {
            let remaining = selection.intersection(result.assets.lazy.map(\.id))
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
