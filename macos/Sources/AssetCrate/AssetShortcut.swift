import AssetCrateCore

enum AssetShortcut: String, CaseIterable, Identifiable {
    case open, copy, export, versions, reveal, copyPath

    static let orderKey = "assetInspectorShortcutOrder"
    static let visibleCount = 4

    var id: Self { self }

    static func ordered(from preference: String) -> [Self] {
        let saved = preference.split(separator: ",").compactMap { Self(rawValue: String($0)) }
        var seen: Set<Self> = []
        return (saved + allCases).filter { seen.insert($0).inserted }
    }

    var fileAction: AssetFileAction? {
        switch self {
        case .open: .openDefault
        case .copy: .copyFile
        case .export: .export
        case .reveal: .reveal
        case .copyPath: .copyPath
        case .versions: nil
        }
    }

    var title: String {
        switch self {
        case .versions: "版本与更新"
        default: fileAction?.title ?? label
        }
    }

    var label: String {
        switch self {
        case .open: "打开"
        case .copy: "复制"
        case .export: "导出"
        case .versions: "版本"
        case .reveal: "访达"
        case .copyPath: "路径"
        }
    }

    var icon: String {
        switch self {
        case .open: "arrow.up.forward.app"
        case .copy: "doc.on.doc"
        case .export: "square.and.arrow.up"
        case .versions: "clock.arrow.circlepath"
        case .reveal: "folder"
        case .copyPath: "link"
        }
    }

    func isAvailable(for asset: LibraryAsset, hasOriginal: Bool) -> Bool {
        switch self {
        case .versions: asset.storageMode == "managed"
        default: hasOriginal
        }
    }
}
