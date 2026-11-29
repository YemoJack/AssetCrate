import AppKit
import AssetCrateCore
import SwiftUI
import UniformTypeIdentifiers

@main
struct AssetCrateApp: App {
    @StateObject private var workspace = Workspace()

    var body: some Scene {
        Window("AssetCrate", id: "workspace") {
            WorkspaceView(workspace: workspace)
                .frame(minWidth: 900, minHeight: 520)
                .task { await workspace.openDefault() }
        }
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
                    .disabled(workspace.snapshot == nil || workspace.loading)
                Button("移入托管库…") { workspace.chooseImport(.move) }
                    .disabled(workspace.snapshot == nil || workspace.loading)
            }
        }
    }
}

@MainActor
final class Workspace: ObservableObject {
    @Published private(set) var snapshot: LibrarySnapshot?
    @Published private(set) var loader = ImageLoader()
    @Published private(set) var loading = false
    @Published var feedback: Feedback?
    @Published var scope: LibraryScope = .all
    @Published var query = ""
    @Published var selection: Set<String> = []
    private var attemptedDefault = false
    private var request: UUID?
    private var confirmedWriters: Set<URL> = []
    private let savedIndexKey = "lastLibraryIndex"

    var matchingAssets: [LibraryAsset] { snapshot?.matching(scope, query: query) ?? [] }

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

    func chooseImport(_ mode: ImportMode) {
        guard !loading, snapshot != nil else { return }
        let panel = NSOpenPanel()
        panel.message = "选择要导入的图片或文件夹。"
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.png, .jpeg, .webP, .gif]
        guard panel.runModal() == .OK else { return }
        importFiles(panel.urls, mode: mode)
    }

    func importFiles(_ sources: [URL], mode: ImportMode, into destination: LibraryScope? = nil) {
        guard !sources.isEmpty, !loading, let index = snapshot?.indexURL else { return }
        guard confirmWrite(index, moving: mode == .move) else { return }
        let target = destination ?? scope
        loading = true
        Task {
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    try LibraryStore.importFiles(sources, into: index, mode: mode, scope: target)
                }.value
                await open(index)
                if feedback == nil {
                    let summary = "导入 \(result.imported) 项，加入项目 \(result.linked) 项，跳过 \(result.skipped) 项，失败 \(result.failed) 项。"
                    let detail = result.messages.prefix(5).joined(separator: "\n")
                    feedback = Feedback(title: "导入结果", message: [summary, detail].filter { !$0.isEmpty }.joined(separator: "\n"))
                }
            } catch {
                feedback = Feedback(title: "无法导入素材", message: error.localizedDescription)
                loading = false
            }
        }
    }

    func confirmWrite(_ index: URL, moving: Bool = false) -> Bool {
        guard !confirmedWriters.contains(index) || moving else { return true }
        let confirmation = NSAlert()
        confirmation.messageText = moving ? "移入托管库" : "使用原生版写入素材库"
        confirmation.informativeText = "请先完全退出使用该库的旧版 Electron。新版本会自动互斥。"
        if moving { confirmation.informativeText += "\n导入成功后，源文件会移到废纸篓。" }
        confirmation.addButton(withTitle: "继续")
        confirmation.addButton(withTitle: "取消")
        guard confirmation.runModal() == .alertFirstButtonReturn else { return false }
        confirmedWriters.insert(index)
        return true
    }

    func perform<T: Sendable>(_ title: String, write: Bool = true, reload: Bool = true,
                              operation: @escaping @Sendable (URL) throws -> T,
                              completed: @escaping (T) -> Void = { _ in }) {
        guard !loading, let index = snapshot?.indexURL, !write || confirmWrite(index) else { return }
        feedback = nil
        loading = true
        Task {
            do {
                let result = try await Task.detached(priority: .userInitiated) { try operation(index) }.value
                if reload { await open(index) }
                else { loading = false }
                if feedback == nil { completed(result) }
            } catch {
                if reload { await open(index) }
                feedback = Feedback(title: title, message: error.localizedDescription)
                loading = false
            }
        }
    }

    func change(_ change: ProjectChange, navigate: Bool = false) {
        perform("无法保存项目") { index in
            try LibraryStore.changeProject(change, in: index)
        } completed: { [weak self] destination in
            if navigate, let destination { self?.scope = destination }
        }
    }

    func edit(_ changes: [AssetChange], ids: Set<String>) {
        guard !ids.isEmpty else { return }
        perform("无法保存素材") { index in
            try LibraryStore.changeAssets(changes, ids: ids, in: index)
        }
    }

    func export(_ ids: Set<String>?, scope: LibraryScope, includeShared: Bool = true) {
        guard !loading, let destination = chooseDirectory("请选择导出目录。") else { return }
        perform("无法导出素材", write: false, reload: false) { index in
            try LibraryStore.exportAssets(ids, scope: scope, includeShared: includeShared, in: index, to: destination)
        } completed: { [weak self] result in
            self?.present(result, verb: "导出", reveal: result.completed > 0 ? destination : nil)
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
        perform("无法搬迁托管库") { index in
            try LibraryStore.relocateVault(in: index, to: destination)
        } completed: { [weak self] result in
            self?.presentMove(result, summary: "已搬迁 \(result.copied) 项原图。")
        }
    }

    func finishVaultMove() {
        perform("无法恢复托管库搬迁") { try LibraryStore.finishVaultMove(in: $0) } completed: { [weak self] result in
            self?.presentMove(result, summary: result.problems.isEmpty ? "搬迁恢复完成。" : "搬迁恢复结果")
        }
    }

    func migrateLegacyAssets() {
        perform("无法迁入旧外链") { try LibraryStore.migrateLegacyAssets(in: $0) } completed: { [weak self] result in
            let summary = "已迁入 \(result.imported) 项，找不到原图 \(result.missing) 项，失败 \(result.failed) 项。"
            let message = ([summary] + result.messages.prefix(5)).joined(separator: "\n")
            self?.feedback = Feedback(title: "迁入旧外链结果", message: message)
        }
    }

    func locateLegacyOriginal(_ asset: LibraryAsset) {
        perform("无法定位原图", write: false, reload: false) { index in
            try LibraryStore.locateLegacyOriginal(asset.id, in: index)
        } completed: { [weak self] original in
            if let original { NSWorkspace.shared.activateFileViewerSelecting([original]) }
            else { self?.feedback = Feedback(title: "未找到原图", message: "可以手动选择移位后的原图。") }
        }
    }

    func relinkLegacyOriginal(_ asset: LibraryAsset) {
        guard !loading else { return }
        let panel = NSOpenPanel()
        panel.message = "请选择要关联给 \(asset.name) 的原图。"
        panel.allowedContentTypes = [.png, .jpeg, .webP, .gif]
        panel.directoryURL = URL(fileURLWithPath: asset.path).deletingLastPathComponent()
        guard panel.runModal() == .OK, let source = panel.url else { return }
        perform("无法重新关联原图") { try LibraryStore.relinkLegacyOriginal(asset.id, to: source, in: $0) }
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

    func present(_ result: DeliveryResult, verb: String, reveal: URL? = nil) {
        let details = (["已\(verb) \(result.completed) 项，\(result.problems.count) 条问题。"]
                       + result.problems.prefix(5)).joined(separator: "\n")
        feedback = Feedback(title: "\(verb)结果", message: details, reveal: reveal)
    }

    private func presentMove(_ result: VaultMoveResult, summary: String) {
        let message = ([summary] + result.problems.prefix(5)).joined(separator: "\n")
        feedback = Feedback(title: "托管库搬迁", message: message)
    }

    private func chooseDirectory(_ message: String) -> URL? {
        let picker = NSOpenPanel()
        picker.message = message
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.canCreateDirectories = true
        return picker.runModal() == .OK ? picker.url : nil
    }

    func open(_ index: URL, remember: Bool = false, refreshImages: Bool = false) async {
        let id = UUID()
        request = id
        loading = true
        feedback = nil
        defer { if request == id { loading = false } }
        do {
            let result = try await Task.detached(priority: .userInitiated) {
                try LibraryStore.open(index)
            }.value
            guard request == id else { return }
            let switching = snapshot?.indexURL != result.indexURL
            if switching {
                scope = .all
                query = ""
                selection = Set(result.assets.prefix(1).map(\.id))
            }
            if switching || refreshImages || snapshot?.vaultURL != result.vaultURL { loader = ImageLoader() }
            selection.formIntersection(result.assets.lazy.map(\.id))
            if let project = scope.projectID, !result.projects.contains(where: { $0.id == project }) { scope = .all }
            if case .category(let project, let category) = scope,
               !result.categories.contains(where: { $0.id == category && $0.projectID == project }) {
                scope = .project(project)
            }
            snapshot = result
            if remember { UserDefaults.standard.set(result.indexURL.path, forKey: savedIndexKey) }
        } catch {
            guard request == id else { return }
            feedback = Feedback(title: "无法打开素材库", message: error.localizedDescription)
        }
    }
}
