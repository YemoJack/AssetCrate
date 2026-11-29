import AppKit
import AssetCrateCore
import SwiftUI
import UniformTypeIdentifiers

enum GridMode: String, CaseIterable, Identifiable {
    case grid, list
    var id: Self { self }
    var title: String { self == .grid ? "网格" : "列表" }
    var symbol: String { self == .grid ? "square.grid.2x2" : "list.bullet" }
}

struct AssetCollection: NSViewRepresentable {
    let snapshot: LibrarySnapshot
    let assets: [LibraryAsset]
    let loader: ImageLoader
    let mode: GridMode
    let tileWidth: CGFloat
    let scope: LibraryScope
    let panelWidth: CGFloat
    let reduceMotion: Bool
    @Binding var selection: Set<String>
    let onPreview: (LibraryAsset) -> Void
    let onDelete: () -> Void
    let onRating: (Int) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let coordinator = context.coordinator
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        let collection = coordinator.collection
        collection.autoresizingMask = [.width]
        collection.backgroundColors = [.clear]
        collection.setAccessibilityIdentifier("AssetCrate.AssetCollection")
        collection.collectionViewLayout = coordinator.layout
        collection.register(AssetItem.self, forItemWithIdentifier: Coordinator.identifier)
        collection.allowsMultipleSelection = true
        collection.isSelectable = true
        collection.delegate = coordinator
        collection.dataSource = coordinator.dataSource
        collection.setDraggingSourceOperationMask(.copy, forLocal: true)
        collection.setDraggingSourceOperationMask(.copy, forLocal: false)
        collection.onSelectionChanged = { [weak coordinator] in coordinator?.publishSelection() }
        collection.onDelete = { [weak coordinator] in coordinator?.input.onDelete() }
        collection.onRating = { [weak coordinator] in coordinator?.input.onRating($0) }
        collection.onPreview = { [weak coordinator] path in
            guard let coordinator, let asset = coordinator.asset(at: path) else { return }
            coordinator.input.onPreview(asset)
        }
        let doubleClick = NSClickGestureRecognizer(target: collection, action: #selector(CollectionView.previewClickedItem(_:)))
        doubleClick.numberOfClicksRequired = 2
        doubleClick.delaysPrimaryMouseButtonEvents = false
        collection.addGestureRecognizer(doubleClick)
        scroll.documentView = collection
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.update(self, scroll: scroll)
    }

    @MainActor
    final class Coordinator: NSObject, NSCollectionViewDelegateFlowLayout {
        static let identifier = NSUserInterfaceItemIdentifier("LibraryAsset")
        var input: AssetCollection
        let collection = CollectionView()
        let layout = NSCollectionViewFlowLayout()
        lazy var dataSource = NSCollectionViewDiffableDataSource<Int, String>(collectionView: collection) {
            [weak self] collection, path, id in
            guard let self, let asset = self.assetsByID[id] else { return nil }
            let item = collection.makeItem(withIdentifier: Self.identifier, for: path) as! AssetItem
            item.configure(asset, mode: self.input.mode, snapshot: self.input.snapshot, loader: self.input.loader)
            return item
        }
        private var assetsByID: [String: LibraryAsset] = [:]
        private var pendingSnapshots = 0
        private var applyingSelection = false
        private var loaded = false
        private var draggingOriginal = false
        private var draggingCompatibilityFile = false
        private var reflowStart: [String: CardGeometry]?
        private let promises = AssetFilePromises()

        private struct CardGeometry {
            let position: CGPoint
            let size: CGSize

            init(_ layer: CALayer) {
                position = layer.position
                size = CGSize(width: layer.bounds.width * layer.transform.m11,
                              height: layer.bounds.height * layer.transform.m22)
            }
        }

        init(_ input: AssetCollection) {
            self.input = input
            layout.sectionInset = NSEdgeInsets(top: 10, left: 16, bottom: 20, right: 16)
            layout.minimumInteritemSpacing = 12
        }

        func update(_ next: AssetCollection, scroll: NSScrollView) {
            let previous = input
            let firstLoad = !loaded
            let viewChanged = previous.mode != next.mode
            let assetsChanged = firstLoad || previous.assets != next.assets
            let positionChanged = firstLoad || (assetsChanged && !previous.assets.lazy.map(\.id).elementsEqual(next.assets.lazy.map(\.id)))
            let libraryChanged = previous.snapshot.indexURL != next.snapshot.indexURL
            let cardChanged = assetsChanged || previous.loader !== next.loader ||
                previous.snapshot.projectCountByAsset != next.snapshot.projectCountByAsset
            let sizeChanged = input.tileWidth != next.tileWidth
            let editedInPlace = positionChanged && !firstLoad && !libraryChanged && previous.scope == next.scope &&
                previous.snapshot.assets != next.snapshot.assets
            if previous.panelWidth != next.panelWidth, !positionChanged, !next.reduceMotion {
                animateReflow(afterResizing: scroll)
            }
            if positionChanged && !editedInPlace { scroll.contentView.scroll(to: .zero) }
            input = next
            if assetsChanged {
                let updated = Dictionary(uniqueKeysWithValues: next.assets.map { ($0.id, $0) })
                if positionChanged || pendingSnapshots > 0 {
                    assetsByID.merge(updated, uniquingKeysWith: { _, newer in newer })
                } else {
                    assetsByID = updated
                }
            }
            if viewChanged || firstLoad {
                layout.minimumLineSpacing = input.mode == .grid ? 12 : 6
            }
            if viewChanged || sizeChanged { layout.invalidateLayout() }

            if positionChanged {
                loaded = true
                var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
                snapshot.appendSections([0])
                snapshot.appendItems(next.assets.map(\.id))
                pendingSnapshots += 1
                dataSource.apply(snapshot, animatingDifferences: editedInPlace && !next.reduceMotion) { [weak self] in
                    guard let self else { return }
                    self.pendingSnapshots -= 1
                    if self.pendingSnapshots == 0 {
                        self.assetsByID = Dictionary(uniqueKeysWithValues: self.input.assets.map { ($0.id, $0) })
                        self.refreshVisibleItems()
                        self.syncSelection()
                    }
                }
            } else if pendingSnapshots == 0 {
                if cardChanged || viewChanged { refreshVisibleItems() }
                syncSelection()
            }
        }

        private func animateReflow(afterResizing scroll: NSScrollView) {
            guard reflowStart == nil else { return }
            reflowStart = Dictionary(uniqueKeysWithValues: visibleCardLayers().map { id, layer in
                (id, CardGeometry(layer.presentation() ?? layer))
            })
            // SwiftUI assigns the AppKit view's destination size after updateNSView.
            DispatchQueue.main.async { [weak self, weak scroll] in
                guard let self, let start = self.reflowStart else { return }
                self.reflowStart = nil
                guard let scroll, !self.input.reduceMotion, self.pendingSnapshots == 0 else { return }
                scroll.layoutSubtreeIfNeeded()
                self.collection.layoutSubtreeIfNeeded()
                for (id, layer) in self.visibleCardLayers() {
                    guard let previous = start[id] else { continue }
                    self.animateCard(layer, from: previous)
                }
            }
        }

        private func visibleCardLayers() -> [(String, CALayer)] {
            collection.visibleItems().compactMap { item in
                guard let path = collection.indexPath(for: item),
                      let id = dataSource.itemIdentifier(for: path),
                      let layer = item.view.layer else { return nil }
                return (id, layer)
            }
        }

        private func animateCard(_ layer: CALayer, from previous: CardGeometry) {
            let size = layer.bounds.size
            guard size.width > 0, size.height > 0,
                  previous.position != layer.position || previous.size != size else { return }
            let move = CABasicAnimation(keyPath: "position")
            move.fromValue = NSValue(point: previous.position)
            move.toValue = NSValue(point: layer.position)
            let resize = CABasicAnimation(keyPath: "transform")
            resize.fromValue = NSValue(caTransform3D: CATransform3DMakeScale(previous.size.width / size.width,
                                                                          previous.size.height / size.height, 1))
            resize.toValue = NSValue(caTransform3D: layer.transform)
            let duration = WorkspaceView.panelAnimationDuration
            move.duration = duration
            resize.duration = duration
            let transition = CAAnimationGroup()
            transition.animations = [move, resize]
            transition.duration = duration
            transition.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            layer.add(transition, forKey: "panelReflow")
        }

        private func syncSelection() {
            applyingSelection = true
            defer { applyingSelection = false }
            let selected = Set(input.selection.compactMap { dataSource.indexPath(for: $0) })
            if collection.selectionIndexPaths != selected { collection.selectionIndexPaths = selected }
        }

        func asset(at path: IndexPath) -> LibraryAsset? {
            dataSource.itemIdentifier(for: path).flatMap { assetsByID[$0] }
        }

        private func refreshVisibleItems() {
            for case let item as AssetItem in collection.visibleItems() {
                guard let path = collection.indexPath(for: item), let asset = asset(at: path) else { continue }
                item.configure(asset, mode: input.mode, snapshot: input.snapshot, loader: input.loader)
            }
        }

        func collectionView(_ collectionView: NSCollectionView, layout: NSCollectionViewLayout,
                            sizeForItemAt indexPath: IndexPath) -> NSSize {
            let width = max(1, (collectionView.enclosingScrollView?.contentSize.width ?? collectionView.bounds.width) - 32)
            if input.mode == .list { return NSSize(width: width, height: 56) }
            let columns = max(1, floor((width + 12) / (input.tileWidth + 12)))
            let cellWidth = floor((width - (columns - 1) * 12) / columns)
            return NSSize(width: cellWidth, height: floor(cellWidth * 0.78))
        }

        func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
            publishSelection()
        }

        func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) {
            publishSelection()
        }

        func collectionView(_ collectionView: NSCollectionView, canDragItemsAt indexPaths: Set<IndexPath>,
                            with event: NSEvent) -> Bool {
            draggingOriginal = event.modifierFlags.contains(.option)
            draggingCompatibilityFile = draggingOriginal && event.modifierFlags.contains(.shift)
            return !indexPaths.isEmpty
        }

        func collectionView(_ collectionView: NSCollectionView, pasteboardWriterForItemAt indexPath: IndexPath) -> NSPasteboardWriting? {
            guard let asset = asset(at: indexPath) else { return nil }
            if draggingCompatibilityFile {
                return promises.fileURL(for: asset, in: input.snapshot)
            }
            if draggingOriginal {
                return promises.provider(for: asset, in: input.snapshot)
            }
            let reference = AssetDragReference(id: asset.id, indexPath: input.snapshot.indexURL.path)
            guard let data = try? JSONEncoder().encode(reference) else { return nil }
            let item = NSPasteboardItem()
            item.setData(data, forType: AssetDragReference.pasteboardType)
            return item
        }

        func publishSelection() {
            guard !applyingSelection, pendingSnapshots == 0 else { return }
            let selected = Set(collection.selectionIndexPaths.compactMap { dataSource.itemIdentifier(for: $0) })
            if input.selection != selected { input.selection = selected }
        }
    }

    final class CollectionView: NSCollectionView {
        var onPreview: ((IndexPath) -> Void)?
        var onSelectionChanged: (() -> Void)?
        var onDelete: (() -> Void)?
        var onRating: ((Int) -> Void)?

        @objc func previewClickedItem(_ gesture: NSClickGestureRecognizer) {
            if let path = indexPathForItem(at: gesture.location(in: self)) {
                onPreview?(path)
            }
        }

        override func keyDown(with event: NSEvent) {
            let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
            let key = event.charactersIgnoringModifiers
            if modifiers == .command, key?.lowercased() == "a" {
                selectAll(nil)
                onSelectionChanged?()
            } else if modifiers.isEmpty, event.keyCode == 53 {
                cancelOperation(nil)
            } else if modifiers.isEmpty, !selectionIndexPaths.isEmpty, [51, 117].contains(event.keyCode) {
                onDelete?()
            } else if modifiers.isEmpty, !selectionIndexPaths.isEmpty, let key, let score = Int(key), (1...5).contains(score) {
                onRating?(score)
            } else if modifiers.isEmpty, key == " ", let path = selectionIndexPaths.min() {
                onPreview?(path)
            } else {
                super.keyDown(with: event)
            }
        }

        override func cancelOperation(_ sender: Any?) {
            selectionIndexPaths = []
            onSelectionChanged?()
        }

        override func mouseDown(with event: NSEvent) {
            let origin = convert(event.locationInWindow, from: nil)
            guard indexPathForItem(at: origin) == nil, let window else {
                super.mouseDown(with: event)
                return
            }
            window.makeFirstResponder(self)
            let initial = event.modifierFlags.contains(.command) ? selectionIndexPaths : []
            selectionIndexPaths = initial
            let band = CAShapeLayer()
            band.strokeColor = NSColor.controlAccentColor.cgColor
            band.fillColor = NSColor.controlAccentColor.withAlphaComponent(0.18).cgColor
            wantsLayer = true
            layer?.addSublayer(band)
            defer {
                band.removeFromSuperlayer()
                onSelectionChanged?()
            }
            while let movement = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]), movement.type != .leftMouseUp {
                autoscroll(with: movement)
                let end = convert(movement.locationInWindow, from: nil)
                let rect = CGRect(x: min(origin.x, end.x), y: min(origin.y, end.y),
                                  width: abs(origin.x - end.x), height: abs(origin.y - end.y))
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                band.frame = bounds
                band.isGeometryFlipped = isFlipped != (layer?.isGeometryFlipped ?? false)
                band.path = CGPath(rect: rect, transform: nil)
                CATransaction.commit()
                let paths = (collectionViewLayout?.layoutAttributesForElements(in: rect) ?? [])
                    .filter { $0.representedElementCategory == .item && rect.intersects($0.frame) }
                    .compactMap(\.indexPath)
                selectionIndexPaths = initial.union(paths)
            }
        }

        override func setFrameSize(_ newSize: NSSize) {
            let widthChanged = frame.width != newSize.width
            super.setFrameSize(newSize)
            if widthChanged { collectionViewLayout?.invalidateLayout() }
        }
    }
}

struct AssetDragReference: Codable {
    static let type = UTType(exportedAs: "app.assetcrate.library-asset", conformingTo: .data)
    static let pasteboardType = NSPasteboard.PasteboardType(type.identifier)
    let id: String
    let indexPath: String
}

private final class AssetFilePromises: NSObject, NSFilePromiseProviderDelegate {
    private static let scratchPrefix = "assetcrate-drag-"
    private static let lifetime = 120
    private static let cleanupExpired: Void = {
        DispatchQueue.global(qos: .utility).async {
            let files = FileManager.default
            let attributes: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]
            guard let candidates = try? files.contentsOfDirectory(at: files.temporaryDirectory,
                                                                   includingPropertiesForKeys: Array(attributes)) else { return }
            let cutoff = Date(timeIntervalSinceNow: -Double(lifetime))
            for directory in candidates {
                let name = directory.lastPathComponent
                guard name.hasPrefix(scratchPrefix), UUID(uuidString: String(name.dropFirst(scratchPrefix.count))) != nil,
                      let values = try? directory.resourceValues(forKeys: attributes),
                      values.isDirectory == true, values.isSymbolicLink == false,
                      let modified = values.contentModificationDate, modified < cutoff else { continue }
                try? files.removeItem(at: directory)
            }
        }
    }()

    override init() {
        super.init()
        _ = Self.cleanupExpired
    }

    private struct Source {
        let assetID: String
        let index: URL
        let name: String
    }

    private final class Provider: NSFilePromiseProvider {
        var retainedDelegate: AssetFilePromises?
    }

    private let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "AssetCrate file promises"
        queue.maxConcurrentOperationCount = 2
        queue.qualityOfService = .userInitiated
        return queue
    }()

    func provider(for asset: LibraryAsset, in library: LibrarySnapshot) -> NSFilePromiseProvider? {
        guard let original = library.originalURL(for: asset) else { return nil }
        let type = UTType(mimeType: asset.mimeType) ?? UTType(filenameExtension: original.pathExtension) ?? .data
        let provider = Provider(fileType: type.identifier, delegate: self)
        provider.retainedDelegate = self
        provider.userInfo = Source(assetID: asset.id, index: library.indexURL, name: original.lastPathComponent)
        return provider
    }

    func fileURL(for asset: LibraryAsset, in library: LibrarySnapshot) -> NSPasteboardWriting? {
        guard let original = library.originalURL(for: asset),
              let output = try? Self.compatibilityCopy(original) else { return nil }
        return output as NSURL
    }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        (provider.userInfo as? Source)?.name ?? "素材"
    }

    func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue { queue }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo destination: URL,
                             completionHandler: @escaping (Error?) -> Void) {
        guard let source = provider.userInfo as? Source else {
            completionHandler(CocoaError(.fileNoSuchFile))
            return
        }
        do {
            // Reopen the index in case the vault moved while the user was dragging.
            guard let original = try LibraryStore.originalURL(for: source.assetID, in: source.index) else {
                throw CocoaError(.fileNoSuchFile)
            }
            try FileManager.default.copyItem(at: original, to: destination)
            completionHandler(nil)
        } catch {
            completionHandler(error)
        }
    }

    // An editor that only accepts file URLs gets an expendable copy on demand.
    private static func compatibilityCopy(_ original: URL) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(scratchPrefix + UUID().uuidString, isDirectory: true)
        let output = directory.appendingPathComponent(original.lastPathComponent)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        do { try FileManager.default.copyItem(at: original, to: output) }
        catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .seconds(lifetime)) {
            try? FileManager.default.removeItem(at: directory)
        }
        return output
    }
}

@MainActor
private final class AssetItem: NSCollectionViewItem {
    private let stage = StageView()
    private let picture = NSImageView()
    private let overlayCard = NSView()
    private let overlayTitle = NSTextField(labelWithString: "")
    private let overlayMeta = NSTextField(labelWithString: "")
    private let overlayDot = NSView()
    private let listName = NSTextField(labelWithString: "")
    private let info = NSTextField(labelWithString: "")
    private let listDot = NSView()
    private let badgePill = NSView()
    private let badges = NSStackView()
    private var layoutConstraints: [NSLayoutConstraint] = []
    private var loading: Task<Void, Never>?
    private var mode: GridMode?
    private var imageSource: ImageSource?
    private var configuration: Configuration?

    private struct Configuration: Equatable {
        let asset: LibraryAsset
        let mode: GridMode
        let projectCount: Int
        let loader: ObjectIdentifier
    }

    private struct ImageSource: Equatable {
        let id: String
        let original: String
        let thumbnail: String
        let loader: ObjectIdentifier
        let media: AssetMediaKind
    }
    private var hovered = false
    private var reviewColor: NSColor = .systemOrange

    override func loadView() {
        let content = AssetItemView()
        content.wantsLayer = true
        content.onHoverChange = { [weak self] isHovered in
            self?.hovered = isHovered
            self?.refreshAppearance()
        }
        content.onAppearanceChange = { [weak self] in
            self?.refreshAppearance()
        }
        view = content

        stage.wantsLayer = true
        stage.layer?.cornerRadius = 11
        stage.layer?.masksToBounds = true
        stage.layer?.borderWidth = 1

        picture.imageScaling = .scaleProportionallyUpOrDown
        picture.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        picture.setContentCompressionResistancePriority(.defaultLow, for: .vertical)

        overlayCard.wantsLayer = true
        overlayCard.layer?.cornerRadius = 7
        overlayCard.layer?.masksToBounds = true

        overlayTitle.lineBreakMode = .byTruncatingTail
        overlayTitle.font = .systemFont(ofSize: 11.5, weight: .semibold)
        overlayTitle.textColor = .white
        overlayTitle.setContentCompressionResistancePriority(.required, for: .vertical)

        overlayMeta.lineBreakMode = .byTruncatingTail
        overlayMeta.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        overlayMeta.textColor = NSColor.white.withAlphaComponent(0.84)
        overlayMeta.setContentCompressionResistancePriority(.required, for: .vertical)

        overlayDot.wantsLayer = true
        overlayDot.layer?.cornerRadius = 3

        listName.lineBreakMode = .byTruncatingTail
        listName.font = .systemFont(ofSize: 12.5, weight: .medium)
        listName.textColor = .labelColor

        info.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        info.textColor = .secondaryLabelColor
        info.lineBreakMode = .byTruncatingTail

        listDot.wantsLayer = true
        listDot.layer?.cornerRadius = 3.5

        badgePill.wantsLayer = true
        badgePill.layer?.cornerRadius = 6

        badges.orientation = .horizontal
        badges.spacing = 4
        badges.setContentCompressionResistancePriority(.required, for: .horizontal)

        for child in [stage, listName, info, listDot] {
            child.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(child)
        }
        for child in [picture, badgePill, overlayCard] {
            child.translatesAutoresizingMaskIntoConstraints = false
            stage.addSubview(child)
        }
        for child in [overlayTitle, overlayMeta, overlayDot] {
            child.translatesAutoresizingMaskIntoConstraints = false
            overlayCard.addSubview(child)
        }
        badges.translatesAutoresizingMaskIntoConstraints = false
        badgePill.addSubview(badges)

        NSLayoutConstraint.activate([
            listDot.widthAnchor.constraint(equalToConstant: 7),
            listDot.heightAnchor.constraint(equalToConstant: 7),
            overlayDot.widthAnchor.constraint(equalToConstant: 6),
            overlayDot.heightAnchor.constraint(equalToConstant: 6),
            badges.topAnchor.constraint(equalTo: badgePill.topAnchor, constant: 3),
            badges.bottomAnchor.constraint(equalTo: badgePill.bottomAnchor, constant: -3),
            badges.leadingAnchor.constraint(equalTo: badgePill.leadingAnchor, constant: 5),
            badges.trailingAnchor.constraint(equalTo: badgePill.trailingAnchor, constant: -5),
            badgePill.topAnchor.constraint(equalTo: stage.topAnchor, constant: 8),
            badgePill.trailingAnchor.constraint(equalTo: stage.trailingAnchor, constant: -8),
            overlayCard.leadingAnchor.constraint(equalTo: stage.leadingAnchor, constant: 8),
            overlayCard.bottomAnchor.constraint(equalTo: stage.bottomAnchor, constant: -8),
            overlayCard.trailingAnchor.constraint(lessThanOrEqualTo: stage.trailingAnchor, constant: -8),
            overlayTitle.topAnchor.constraint(equalTo: overlayCard.topAnchor, constant: 5),
            overlayTitle.leadingAnchor.constraint(equalTo: overlayCard.leadingAnchor, constant: 8),
            overlayTitle.trailingAnchor.constraint(equalTo: overlayDot.leadingAnchor, constant: -6),
            overlayDot.centerYAnchor.constraint(equalTo: overlayTitle.centerYAnchor),
            overlayDot.trailingAnchor.constraint(equalTo: overlayCard.trailingAnchor, constant: -8),
            overlayMeta.topAnchor.constraint(equalTo: overlayTitle.bottomAnchor, constant: 1),
            overlayMeta.leadingAnchor.constraint(equalTo: overlayCard.leadingAnchor, constant: 8),
            overlayMeta.trailingAnchor.constraint(equalTo: overlayCard.trailingAnchor, constant: -8),
            overlayMeta.bottomAnchor.constraint(equalTo: overlayCard.bottomAnchor, constant: -5),
        ])
        refreshAppearance()
    }

    override var isSelected: Bool {
        didSet { if isViewLoaded { refreshAppearance() } }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        view.layer?.removeAnimation(forKey: "panelReflow")
        loading?.cancel()
        imageSource = nil
        configuration = nil
        picture.image = nil
        stage.checkered = false
        hovered = false
    }

    func configure(_ asset: LibraryAsset, mode: GridMode, snapshot: LibrarySnapshot, loader: ImageLoader) {
        let count = snapshot.projectCountByAsset[asset.id, default: 0]
        let previous = configuration
        let next = Configuration(asset: asset, mode: mode, projectCount: count, loader: ObjectIdentifier(loader))
        guard previous != next else { return }
        configuration = next
        _ = view
        if self.mode != mode { relayout(mode) }
        overlayTitle.stringValue = asset.name
        listName.stringValue = asset.name
        view.setAccessibilityLabel(asset.name)
        view.setAccessibilityIdentifier(asset.name)
        view.toolTip = "拖到侧栏归类 · Option 拖出原图 · Option+Shift 兼容编辑器"
        let dimensions: String? = asset.mediaKind == .image ? "\(asset.width)×\(asset.height)" : nil
        let duration = asset.durationMS.map { playbackTime(Double($0) / 1000) }
        let size = ByteCountFormatter.string(fromByteCount: asset.size, countStyle: .file)
        let format = asset.mimeType.components(separatedBy: "/").last?.uppercased() ?? ""
        let stars = asset.rating > 0 ? String(repeating: "★", count: asset.rating) : nil
        overlayMeta.stringValue = [dimensions, duration, format.isEmpty ? size : format, stars].compactMap { $0 }.joined(separator: "  ")
        info.stringValue = ([dimensions, duration, size, format].compactMap { $0 } + asset.tags).joined(separator: "  ·  ")
        if previous?.asset.favorite != asset.favorite || previous?.projectCount != count {
            badges.arrangedSubviews.forEach { $0.removeFromSuperview() }
            if asset.favorite { addBadge("star.fill", "已收藏", .systemYellow) }
            if count > 1 { addBadge("square.stack", "属于 \(count) 个项目", .labelColor.withAlphaComponent(0.75)) }
        }
        let review = AssetReview(rawValue: asset.reviewStatus) ?? .inbox
        reviewColor = review == .approved ? .systemGreen : review == .archived ? .systemGray : .systemOrange
        overlayDot.toolTip = review.label
        listDot.toolTip = review.label
        refreshAppearance()
        let source = ImageSource(id: asset.id, original: asset.path, thumbnail: asset.thumbnailPath,
                                 loader: next.loader, media: asset.mediaKind)
        guard source != imageSource else { return }
        imageSource = source
        loading?.cancel()
        picture.image = nil
        stage.checkered = false
        if asset.mediaKind != .image {
            picture.image = NSImage(systemSymbolName: asset.mediaKind.symbol, accessibilityDescription: nil)
            picture.contentTintColor = .secondaryLabelColor
        } else {
            picture.contentTintColor = nil
        }
        loading = Task { [weak self] in
            guard asset.mediaKind != .model else { return }
            let image = await loader.thumbnail(for: asset, in: snapshot)
            guard !Task.isCancelled, let image else { return }
            self?.stage.checkered = [.first, .last, .premultipliedFirst, .premultipliedLast].contains(image.alphaInfo)
            self?.picture.image = NSImage(cgImage: image, size: .zero)
        }
    }

    private func addBadge(_ symbol: String, _ label: String, _ color: NSColor) {
        guard let image = NSImage(systemSymbolName: symbol, accessibilityDescription: label) else { return }
        let icon = NSImageView(image: image)
        icon.contentTintColor = color
        icon.toolTip = label
        icon.widthAnchor.constraint(equalToConstant: 10).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 10).isActive = true
        badges.addArrangedSubview(icon)
    }

    private func refreshAppearance() {
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = view.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            overlayDot.layer?.backgroundColor = reviewColor.cgColor
            listDot.layer?.backgroundColor = reviewColor.cgColor
            overlayCard.layer?.backgroundColor = NSColor(white: 0.08, alpha: 0.72).cgColor
            badgePill.layer?.backgroundColor = (isDark ? NSColor(white: 0.14, alpha: 0.85) : NSColor(white: 1.0, alpha: 0.88)).cgColor
            let stageFill = isDark ? NSColor(white: 0.14, alpha: 1.0) : NSColor(white: 0.965, alpha: 1.0)
            if mode == .list {
                overlayCard.isHidden = true
                badgePill.isHidden = true
                view.layer?.cornerRadius = 8
                view.layer?.borderWidth = isSelected ? 1 : 0
                view.layer?.borderColor = (isSelected ? NSColor.controlAccentColor.withAlphaComponent(0.55) : .clear).cgColor
                view.layer?.backgroundColor = (isSelected
                    ? NSColor.controlAccentColor.withAlphaComponent(0.12)
                    : hovered ? NSColor.labelColor.withAlphaComponent(0.04) : .clear).cgColor
                stage.layer?.cornerRadius = 6
                stage.layer?.borderWidth = 0.5
                stage.layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.08).cgColor
                stage.layer?.backgroundColor = stageFill.cgColor
            } else {
                overlayCard.isHidden = !(isSelected || hovered)
                badgePill.isHidden = badges.arrangedSubviews.isEmpty
                view.layer?.cornerRadius = 0
                view.layer?.borderWidth = 0
                view.layer?.backgroundColor = NSColor.clear.cgColor
                stage.layer?.cornerRadius = 11
                stage.layer?.borderWidth = isSelected ? 2.5 : 1
                stage.layer?.borderColor = (isSelected
                    ? NSColor.controlAccentColor
                    : hovered ? NSColor.labelColor.withAlphaComponent(0.18) : NSColor.labelColor.withAlphaComponent(0.07)).cgColor
                stage.layer?.backgroundColor = stageFill.cgColor
            }
        }
    }

    private func relayout(_ mode: GridMode) {
        self.mode = mode
        NSLayoutConstraint.deactivate(layoutConstraints)
        if mode == .grid {
            listName.isHidden = true
            info.isHidden = true
            listDot.isHidden = true
            layoutConstraints = [
                stage.topAnchor.constraint(equalTo: view.topAnchor),
                stage.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                stage.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                stage.bottomAnchor.constraint(equalTo: view.bottomAnchor),
                picture.topAnchor.constraint(equalTo: stage.topAnchor, constant: 6),
                picture.bottomAnchor.constraint(equalTo: stage.bottomAnchor, constant: -6),
                picture.leadingAnchor.constraint(equalTo: stage.leadingAnchor, constant: 6),
                picture.trailingAnchor.constraint(equalTo: stage.trailingAnchor, constant: -6),
            ]
        } else {
            listName.isHidden = false
            info.isHidden = false
            listDot.isHidden = false
            layoutConstraints = [
                stage.topAnchor.constraint(equalTo: view.topAnchor, constant: 6),
                stage.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -6),
                stage.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
                stage.widthAnchor.constraint(equalToConstant: 56),
                picture.topAnchor.constraint(equalTo: stage.topAnchor, constant: 3),
                picture.bottomAnchor.constraint(equalTo: stage.bottomAnchor, constant: -3),
                picture.leadingAnchor.constraint(equalTo: stage.leadingAnchor, constant: 3),
                picture.trailingAnchor.constraint(equalTo: stage.trailingAnchor, constant: -3),
                listName.leadingAnchor.constraint(equalTo: stage.trailingAnchor, constant: 12),
                listName.centerYAnchor.constraint(equalTo: view.centerYAnchor),
                listName.trailingAnchor.constraint(lessThanOrEqualTo: info.leadingAnchor, constant: -14),
                info.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, multiplier: 0.52),
                info.trailingAnchor.constraint(equalTo: listDot.leadingAnchor, constant: -12),
                info.centerYAnchor.constraint(equalTo: view.centerYAnchor),
                listDot.centerYAnchor.constraint(equalTo: view.centerYAnchor),
                listDot.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            ]
        }
        NSLayoutConstraint.activate(layoutConstraints)
        refreshAppearance()
    }
}

private final class AssetItemView: NSView {
    var onHoverChange: ((Bool) -> Void)?
    var onAppearanceChange: (() -> Void)?
    private var tracking: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { onHoverChange?(true) }
    override func mouseExited(with event: NSEvent) { onHoverChange?(false) }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearanceChange?()
    }
}

private final class StageView: NSView {
    var checkered = false {
        didSet { if oldValue != checkered { needsDisplay = true } }
    }
    private static let checker = NSColor(patternImage: NSImage(size: NSSize(width: 16, height: 16), flipped: false) { frame in
        NSColor(white: 0.5, alpha: 0.04).setFill()
        frame.fill()
        NSColor(white: 0.5, alpha: 0.11).setFill()
        NSRect(x: 0, y: 0, width: 8, height: 8).fill()
        NSRect(x: 8, y: 8, width: 8, height: 8).fill()
        return true
    })

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard checkered else { return }
        Self.checker.setFill()
        dirtyRect.fill()
    }
}
