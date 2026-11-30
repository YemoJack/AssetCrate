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
    let reduceMotion: Bool
    @Binding var selection: Set<String>
    let onOpen: (LibraryAsset, AssetOpenAction) -> Void
    let onFileAction: (AssetFileAction, LibraryAsset) -> Void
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
        collection.setDraggingSourceOperationMask([], forLocal: false)
        collection.onSelectionChanged = { [weak coordinator] in coordinator?.publishSelection() }
        collection.onDelete = { [weak coordinator] in coordinator?.input.onDelete() }
        collection.onRating = { [weak coordinator] in coordinator?.input.onRating($0) }
        collection.onOpen = { [weak coordinator] path, action in
            guard let coordinator, let asset = coordinator.asset(at: path) else { return }
            coordinator.input.onOpen(asset, action)
        }
        let doubleClick = NSClickGestureRecognizer(target: collection, action: #selector(CollectionView.previewClickedItem(_:)))
        doubleClick.numberOfClicksRequired = 2
        doubleClick.delaysPrimaryMouseButtonEvents = false
        collection.addGestureRecognizer(doubleClick)
        scroll.documentView = collection
        collection.observeScrolling(in: scroll.contentView)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.update(self, scroll: scroll)
    }

    @MainActor
    final class Coordinator: NSObject, NSCollectionViewDelegate {
        static let identifier = NSUserInterfaceItemIdentifier("LibraryAsset")
        var input: AssetCollection
        let collection = CollectionView()
        let layout = AssetGridLayout()
        lazy var dataSource = NSCollectionViewDiffableDataSource<Int, String>(collectionView: collection) {
            [weak self] collection, path, id in
            guard let self, let asset = self.assetsByID[id] else { return nil }
            let item = collection.makeItem(withIdentifier: Self.identifier, for: path) as! AssetItem
            item.onFileAction = { [weak self] in self?.input.onFileAction($0, $1) }
            item.configure(asset, mode: self.input.mode, snapshot: self.input.snapshot, loader: self.input.loader)
            return item
        }
        private var assetsByID: [String: LibraryAsset] = [:]
        private var pendingSnapshots = 0
        private var applyingSelection = false
        private var loaded = false

        init(_ input: AssetCollection) {
            self.input = input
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
            let editedInPlace = positionChanged && !firstLoad && !libraryChanged && previous.scope == next.scope &&
                previous.snapshot.assets != next.snapshot.assets
            if positionChanged || viewChanged || previous.tileWidth != next.tileWidth { collection.clearHover() }
            layout.configure(mode: next.mode, tileWidth: next.tileWidth, reduceMotion: next.reduceMotion)
            if positionChanged { layout.finishTransition() }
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
            if positionChanged {
                loaded = true
                var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
                snapshot.appendSections([0])
                snapshot.appendItems(next.assets.map(\.id))
                pendingSnapshots += 1
                let useDiff = !firstLoad && !libraryChanged
                let completion = { [weak self] in
                    guard let self else { return }
                    self.pendingSnapshots -= 1
                    if self.pendingSnapshots == 0 {
                        self.assetsByID = Dictionary(uniqueKeysWithValues: self.input.assets.map { ($0.id, $0) })
                        self.refreshVisibleItems()
                        self.syncSelection()
                    }
                }
                let apply = { self.dataSource.apply(snapshot, animatingDifferences: useDiff, completion: completion) }
                if useDiff && (!editedInPlace || next.reduceMotion) {
                    // AppKit reloads every item when animatingDifferences is false.
                    NSAnimationContext.runAnimationGroup { context in
                        context.duration = 0
                        apply()
                    }
                } else {
                    apply()
                }
            } else if pendingSnapshots == 0 {
                if cardChanged || viewChanged { refreshVisibleItems() }
                syncSelection()
            }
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

        func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
            publishSelection()
        }

        func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) {
            publishSelection()
        }

        func collectionView(_ collectionView: NSCollectionView, didEndDisplaying item: NSCollectionViewItem,
                            forRepresentedObjectAt indexPath: IndexPath) {
            collection.clearHover(of: item)
        }

        func collectionView(_ collectionView: NSCollectionView, canDragItemsAt indexPaths: Set<IndexPath>,
                            with event: NSEvent) -> Bool {
            collection.clearHover()
            return !indexPaths.isEmpty
        }

        func collectionView(_ collectionView: NSCollectionView, pasteboardWriterForItemAt indexPath: IndexPath) -> NSPasteboardWriting? {
            guard let asset = asset(at: indexPath) else { return nil }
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
        var onOpen: ((IndexPath, AssetOpenAction) -> Void)?
        var onSelectionChanged: (() -> Void)?
        var onDelete: (() -> Void)?
        var onRating: ((Int) -> Void)?
        private weak var hoveredItem: AssetItem?
        private var hoverTracking: NSTrackingArea?
        private var pointerAtHoverReset = NSEvent.mouseLocation

        func observeScrolling(in clip: NSClipView) {
            clip.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(resetHover(_:)),
                                                   name: NSView.boundsDidChangeNotification, object: clip)
        }

        func clearHover(of item: NSCollectionViewItem? = nil) {
            if let item, item !== hoveredItem { return }
            updateHover(nil)
            pointerAtHoverReset = NSEvent.mouseLocation
        }

        @objc private func resetHover(_ notification: Notification) { clearHover() }

        private func updateHover(_ item: AssetItem?) {
            if item !== hoveredItem {
                hoveredItem?.setHovered(false)
                hoveredItem = item
            }
            item?.setHovered(true)
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            guard hoverTracking == nil else { return }
            let tracking = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                         owner: self, userInfo: nil)
            addTrackingArea(tracking)
            hoverTracking = tracking
        }

        override func mouseMoved(with event: NSEvent) {
            let point = convert(event.locationInWindow, from: nil)
            let item = visibleRect.contains(point) ? indexPathForItem(at: point).flatMap { self.item(at: $0) } : nil
            updateHover(item as? AssetItem)
        }

        override func mouseEntered(with event: NSEvent) {
            super.mouseEntered(with: event)
            // AppKit can send an entry event when content appears under a stationary pointer.
            if event.trackingArea === hoverTracking, NSEvent.mouseLocation != pointerAtHoverReset {
                mouseMoved(with: event)
            }
        }

        override func mouseExited(with event: NSEvent) {
            if event.trackingArea === hoverTracking { clearHover() }
            super.mouseExited(with: event)
        }

        @objc func previewClickedItem(_ gesture: NSClickGestureRecognizer) {
            if let path = indexPathForItem(at: gesture.location(in: self)) {
                onOpen?(path, .open)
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
                onOpen?(path, .quickPreview)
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
            if widthChanged {
                clearHover()
                (collectionViewLayout as? AssetGridLayout)?.viewportResized()
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            clearHover()
            let notifications = NotificationCenter.default
            notifications.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
            if let window {
                window.acceptsMouseMovedEvents = true
                notifications.addObserver(self, selector: #selector(resetHover(_:)),
                                          name: NSWindow.didResignKeyNotification, object: window)
            } else {
                (collectionViewLayout as? AssetGridLayout)?.finishTransition()
            }
        }
    }
}

struct AssetDragReference: Codable {
    static let type = UTType(exportedAs: "app.assetcrate.library-asset", conformingTo: .data)
    static let pasteboardType = NSPasteboard.PasteboardType(type.identifier)
    let id: String
    let indexPath: String
}

@MainActor
private final class AssetItem: NSCollectionViewItem {
    var onFileAction: ((AssetFileAction, LibraryAsset) -> Void)?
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
    private let fileActionsButton = NSButton()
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
        let thumbnail: ImageLoader.ThumbnailSource
        let loader: ObjectIdentifier
    }
    private var hovered = false
    private var reviewColor: NSColor = .systemOrange

    override func loadView() {
        let content = AssetItemView()
        content.wantsLayer = true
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

        fileActionsButton.image = NSImage(systemSymbolName: "ellipsis", accessibilityDescription: nil)
        fileActionsButton.imagePosition = .imageOnly
        fileActionsButton.isBordered = false
        fileActionsButton.target = self
        fileActionsButton.action = #selector(showFileActions(_:))
        fileActionsButton.toolTip = "文件操作"
        fileActionsButton.wantsLayer = true
        fileActionsButton.layer?.cornerRadius = 6

        for child in [stage, listName, info, listDot, fileActionsButton] {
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
            fileActionsButton.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -8),
            fileActionsButton.widthAnchor.constraint(equalToConstant: 24),
            fileActionsButton.heightAnchor.constraint(equalToConstant: 24),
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
            overlayCard.trailingAnchor.constraint(lessThanOrEqualTo: fileActionsButton.leadingAnchor, constant: -6),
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

    @objc private func showFileActions(_ sender: NSButton) {
        let menu = NSMenu()
        for action in AssetFileAction.allCases {
            let item = menu.addItem(withTitle: action.title, action: #selector(performFileAction(_:)), keyEquivalent: "")
            item.target = self
            item.tag = action.rawValue
        }
        let bottom = sender.isFlipped ? sender.bounds.maxY : sender.bounds.minY
        menu.popUp(positioning: nil, at: NSPoint(x: sender.bounds.minX, y: bottom), in: sender)
    }

    @objc private func performFileAction(_ sender: NSMenuItem) {
        guard let action = AssetFileAction(rawValue: sender.tag), let asset = configuration?.asset else { return }
        onFileAction?(action, asset)
    }

    override var isSelected: Bool {
        didSet { if isViewLoaded { refreshAppearance() } }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        loading?.cancel()
        imageSource = nil
        configuration = nil
        picture.image = nil
        stage.checkered = false
        setHovered(false)
    }

    func setHovered(_ hovered: Bool) {
        guard self.hovered != hovered else { return }
        self.hovered = hovered
        if isViewLoaded { refreshAppearance() }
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
        fileActionsButton.setAccessibilityLabel("文件操作 \(asset.name)")
        let dimensions: String? = [.image, .video].contains(asset.mediaKind) && asset.width > 0 && asset.height > 0 ? "\(asset.width)×\(asset.height)" : nil
        let duration = asset.durationMS.map(assetDuration)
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
        let source = ImageSource(thumbnail: .init(asset), loader: next.loader)
        guard source != imageSource else { return }
        imageSource = source
        loading?.cancel()
        if let image = loader.cachedThumbnail(for: source.thumbnail) {
            showThumbnail(image)
            return
        }
        stage.checkered = false
        guard ImageLoader.canLoadThumbnail(for: asset) else {
            showMissingThumbnail(for: asset.mediaKind)
            return
        }
        picture.image = nil
        loading = Task { [weak self] in
            let image = await loader.thumbnail(for: asset, in: snapshot)
            guard !Task.isCancelled, let self, self.imageSource == source else { return }
            if let image {
                self.showThumbnail(image)
            } else {
                self.showMissingThumbnail(for: asset.mediaKind)
            }
        }
    }

    private func showMissingThumbnail(for kind: AssetMediaKind) {
        picture.contentTintColor = .secondaryLabelColor
        picture.image = NSImage(systemSymbolName: kind.symbol, accessibilityDescription: nil)
    }

    private func showThumbnail(_ image: CGImage) {
        stage.checkered = [.first, .last, .premultipliedFirst, .premultipliedLast].contains(image.alphaInfo)
        picture.contentTintColor = nil
        picture.image = NSImage(cgImage: image, size: .zero)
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
            fileActionsButton.isHidden = !(isSelected || hovered)
            fileActionsButton.contentTintColor = .white
            fileActionsButton.layer?.backgroundColor = NSColor(white: 0.08, alpha: 0.72).cgColor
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
                fileActionsButton.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -8),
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
                fileActionsButton.centerYAnchor.constraint(equalTo: view.centerYAnchor),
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
                listDot.trailingAnchor.constraint(equalTo: fileActionsButton.leadingAnchor, constant: -8),
            ]
        }
        NSLayoutConstraint.activate(layoutConstraints)
        refreshAppearance()
    }
}

private final class AssetItemView: NSView {
    var onAppearanceChange: (() -> Void)?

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
