import AppKit
import AssetCrateCore
import SwiftUI
import UniformTypeIdentifiers

@main
struct AssetCrateApp: App {
    @StateObject private var workspace = Workspace()
    @State private var showingAgentReview = false

    var body: some Scene {
        Window("AssetCrate", id: "workspace") {
            WorkspaceView(workspace: workspace)
                .frame(minWidth: 900, minHeight: 520)
                .task { await workspace.openDefault() }
                .sheet(isPresented: $showingAgentReview) {
                    if let index = workspace.snapshot?.indexURL { AgentReviewSheet(index: index) }
                }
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

    func refreshPortableMetadata() {
        perform("无法刷新旁置元数据", write: true, reload: false) { index in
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
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    try LibraryStore.rebuildIndex(from: vault, to: destination)
                }.value
                await open(destination, remember: true)
                if feedback == nil { presentPortable(result, title: "索引重建完成") }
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
        guard !loading, snapshot != nil else { return }
        let panel = NSOpenPanel()
        panel.message = "选择素材文件或文件夹。"
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = AssetMedia.importTypes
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

    func syncApprovedAssets(_ scope: LibraryScope) {
        guard !loading, let project = scope.projectID else { return }
        let panel = NSOpenPanel()
        panel.message = "选择工程中的目标素材文件夹。将同步该范围内已采纳的素材。"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        let options = NSStackView()
        options.orientation = .vertical
        options.alignment = .leading
        options.spacing = 8
        let shared = NSButton(checkboxWithTitle: "包含共享素材", target: nil, action: nil)
        shared.state = .on
        options.addArrangedSubview(shared)
        let formats: [ResourceManifestFormat] = [.json, .typescript, .swift]
        let manifest = NSPopUpButton()
        manifest.addItems(withTitles: ["不生成资源清单", "JSON 资源清单", "TypeScript 资源清单", "Swift 资源清单"])
        options.addArrangedSubview(manifest)
        panel.accessoryView = options
        panel.isAccessoryViewDisclosed = true
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        let category: String?
        if case .category(_, let id) = scope { category = id } else { category = nil }
        let format = manifest.indexOfSelectedItem > 0 ? formats[manifest.indexOfSelectedItem - 1] : nil
        let request = ProjectSyncRequest(projectId: project, categoryId: category, destination: destination.path,
                                         includeShared: shared.state == .on, manifest: format)
        perform("无法同步素材", write: false, reload: false) { index in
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
