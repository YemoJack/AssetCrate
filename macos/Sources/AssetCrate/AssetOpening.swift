import AppKit
import AssetCrateCore
import QuickLookUI

enum AssetOpenAction: String, CaseIterable {
    case quickPreview, open

    var title: String {
        switch self {
        case .quickPreview: "空格快看"
        case .open: "双击打开"
        }
    }

    func strategy(in policy: AssetPreviewPolicy) -> AssetPreviewStrategy {
        switch self {
        case .quickPreview: policy.quickPreview
        case .open: policy.open
        }
    }
}

extension AssetPreviewStrategy {
    var title: String {
        switch self {
        case .inApp: "应用内预览"
        case .quickLook: "系统 Quick Look"
        case .defaultApp: "默认应用"
        case .systemPreview: "macOS「预览」"
        }
    }

    static func choices(for mime: String) -> [Self] {
        switch mime.lowercased() {
        case "application/pdf": [.quickLook, .systemPreview, .defaultApp]
        case "image/tiff", "image/vnd.adobe.photoshop": Self.allCases
        default: [.inApp, .quickLook, .defaultApp]
        }
    }

    private static let choicesByKind = Dictionary(grouping: AssetMedia.formatLabels.keys) {
        AssetMediaKind(mimeType: $0)
    }.mapValues { formats in
        allCases.filter { choice in formats.allSatisfy { choices(for: $0).contains(choice) } }
    }

    static func choices(for kind: AssetMediaKind) -> [Self] { choicesByKind[kind] ?? [] }
}

@MainActor
final class AssetQuickLook: NSResponder, @preconcurrency QLPreviewPanelDataSource, @preconcurrency QLPreviewPanelDelegate {
    private var url: URL?
    private var previewTitle: String?
    private weak var window: NSWindow?

    func attach(to window: NSWindow?) {
        if let previous = self.window, previous.nextResponder === self {
            previous.nextResponder = nextResponder
        }
        self.window = window
        nextResponder = window?.nextResponder
        window?.nextResponder = self
    }

    func show(_ url: URL, title: String? = nil) -> Bool {
        self.url = url
        previewTitle = title
        guard let panel = QLPreviewPanel.shared() else {
            self.url = nil
            return false
        }
        panel.updateController()
        if panel.dataSource !== self {
            panel.makeKeyAndOrderFront(nil)
            panel.updateController()
        }
        guard panel.dataSource === self else {
            panel.orderOut(nil)
            self.url = nil
            return false
        }
        panel.reloadData()
        panel.makeKeyAndOrderFront(nil)
        return true
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { url != nil }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = self
        panel.delegate = self
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = nil
        panel.delegate = nil
        url = nil
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { url != nil ? 1 : 0 }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        guard index == 0, let url else { return nil }
        if let previewTitle { return TitledPreviewItem(url: url, title: previewTitle) }
        return url as NSURL
    }

    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard let event, event.type == .keyDown, !event.isARepeat,
              event.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty,
              event.keyCode == 49 || event.keyCode == 53 else { return false }
        panel.close()
        return true
    }

    func windowWillClose(_ notification: Notification) {
        url = nil
    }
}


private final class TitledPreviewItem: NSObject, QLPreviewItem {
    let previewItemURL: URL?
    let previewItemTitle: String?

    init(url: URL, title: String) {
        previewItemURL = url
        previewItemTitle = title
    }
}
