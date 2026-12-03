import AppKit
import AssetCrateCore
import SwiftUI

enum AssetSort: String, CaseIterable, Identifiable {
    case recent = "最近导入"
    case oldest = "最早导入"
    case nameAscending = "文件名 A–Z"
    case nameDescending = "文件名 Z–A"
    case rating = "评分从高到低"
    case size = "文件从大到小"

    var id: Self { self }

    func order(_ assets: [LibraryAsset]) -> [LibraryAsset] {
        switch self {
        case .recent: return assets
        case .oldest: return assets.sorted { $0.importedAt < $1.importedAt }
        case .nameAscending: return assets.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        case .nameDescending: return assets.sorted { $0.name.localizedStandardCompare($1.name) == .orderedDescending }
        case .rating: return assets.sorted { $0.rating > $1.rating }
        case .size: return assets.sorted { $0.size > $1.size }
        }
    }
}

@MainActor
final class WorkspacePresentation: ObservableObject {
    static let minZoom: CGFloat = 120
    static let defaultZoom: CGFloat = 210
    static let maxZoom: CGFloat = 320

    private enum DefaultsKey {
        static let mode = "workspaceGridMode"
        static let zoom = "workspaceGridZoom"
        static let sorting = "workspaceAssetSort"
        static let showsSidebar = "workspaceShowsSidebar"
        static let showsInspector = "workspaceShowsInspector"
    }

    private let defaults: UserDefaults

    @Published var columnVisibility: NavigationSplitViewVisibility {
        didSet {
            defaults.set(columnVisibility != .detailOnly, forKey: DefaultsKey.showsSidebar)
        }
    }
    @Published var showsInspector: Bool {
        didSet {
            defaults.set(showsInspector, forKey: DefaultsKey.showsInspector)
        }
    }
    @Published var mode: GridMode {
        didSet {
            defaults.set(mode.rawValue, forKey: DefaultsKey.mode)
        }
    }
    @Published var zoom: CGFloat {
        didSet {
            defaults.set(Double(zoom), forKey: DefaultsKey.zoom)
        }
    }
    @Published var sorting: AssetSort {
        didSet {
            defaults.set(sorting.rawValue, forKey: DefaultsKey.sorting)
        }
    }
    @Published var format: String?
    @Published var mediaKind: AssetMediaKind?
    @Published var tag: String?
    @Published var rating = 0
    @Published var favoritesOnly = false
    @Published var searchFocusID = 0
    @Published var showsSyntaxHelp = false
    @Published var showsLayoutPopover = false
    @Published var projectDraft: ProjectDraft?
    @Published var assignment: AssignmentDraft?
    @Published var smartViewDraft: SmartViewDraft?
    @Published var versionHistoryAssetID: String?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let savedShowsSidebar = defaults.object(forKey: DefaultsKey.showsSidebar) as? Bool ?? true
        self.columnVisibility = savedShowsSidebar ? .all : .detailOnly
        self.showsInspector = defaults.object(forKey: DefaultsKey.showsInspector) as? Bool ?? true
        if let rawMode = defaults.string(forKey: DefaultsKey.mode),
           let savedMode = GridMode(rawValue: rawMode) {
            self.mode = savedMode
        } else {
            self.mode = .grid
        }
        if let savedZoom = defaults.object(forKey: DefaultsKey.zoom) as? Double {
            self.zoom = min(Self.maxZoom, max(Self.minZoom, CGFloat(savedZoom)))
        } else {
            self.zoom = Self.defaultZoom
        }
        if let rawSort = defaults.string(forKey: DefaultsKey.sorting),
           let savedSort = AssetSort(rawValue: rawSort) {
            self.sorting = savedSort
        } else {
            self.sorting = .recent
        }
    }

    var showsSidebar: Bool {
        columnVisibility != .detailOnly
    }

    var hasFilters: Bool {
        format != nil || mediaKind != nil || tag != nil || rating > 0 || favoritesOnly
    }

    func toggleSidebar() {
        columnVisibility = showsSidebar ? .detailOnly : .all
    }

    func toggleInspector() {
        showsInspector.toggle()
    }

    func toggleFocusMode() {
        if showsSidebar || showsInspector {
            columnVisibility = .detailOnly
            showsInspector = false
        } else {
            columnVisibility = .all
            showsInspector = true
        }
    }

    func stepZoom(by delta: CGFloat) {
        zoom = min(Self.maxZoom, max(Self.minZoom, zoom + delta))
    }

    func clearFilters() {
        format = nil
        mediaKind = nil
        tag = nil
        rating = 0
        favoritesOnly = false
    }

    func focusSearch() {
        searchFocusID &+= 1
    }

    func filteredAssets(in scope: LibraryScope, workspace: Workspace) -> [LibraryAsset] {
        let matching = workspace.snapshot?.matching(scope, query: workspace.query) ?? []
        return sorting.order(matching.filter { asset in
            (format == nil || asset.mimeType == format)
                && (mediaKind == nil || asset.mediaKind == mediaKind)
                && (tag == nil || asset.tags.contains(tag ?? ""))
                && asset.rating >= rating
                && (!favoritesOnly || asset.favorite)
        })
    }

    func currentFilterValue() -> SmartViewFilter {
        SmartViewFilter(
            mediaKind: mediaKind,
            format: format,
            tag: tag,
            minRating: rating,
            favoritesOnly: favoritesOnly
        )
    }
}
