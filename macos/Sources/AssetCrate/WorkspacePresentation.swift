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

    @Published var columnVisibility: NavigationSplitViewVisibility = .all
    @Published var showsInspector = true
    @Published var mode: GridMode = .grid
    @Published var zoom: CGFloat = WorkspacePresentation.defaultZoom
    @Published var sorting: AssetSort = .recent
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
