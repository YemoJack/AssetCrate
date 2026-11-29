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
        collection.dataSource = coordinator
        collection.setDraggingSourceOperationMask(.copy, forLocal: true)
        collection.setDraggingSourceOperationMask(.copy, forLocal: false)
        collection.onSelectionChanged = { [weak coordinator] in coordinator?.publishSelection() }
        collection.onDelete = { [weak coordinator] in coordinator?.input.onDelete() }
        collection.onRating = { [weak coordinator] in coordinator?.input.onRating($0) }
        collection.onPreview = { [weak coordinator] path in
            guard let coordinator, coordinator.input.assets.indices.contains(path.item) else { return }
            coordinator.input.onPreview(coordinator.input.assets[path.item])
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

    final class Coordinator: NSObject, NSCollectionViewDataSource, NSCollectionViewDelegateFlowLayout {
        static let identifier = NSUserInterfaceItemIdentifier("LibraryAsset")
        var input: AssetCollection
        let collection = CollectionView()
        let layout = NSCollectionViewFlowLayout()
        private var applyingSelection = false
        private var loaded = false
        private var draggingOriginal = false
        private var draggingCompatibilityFile = false
        private let promises = AssetFilePromises()

        init(_ input: AssetCollection) {
            self.input = input
            layout.sectionInset = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
            layout.minimumInteritemSpacing = 10
        }

        func update(_ next: AssetCollection, scroll: NSScrollView) {
            let viewChanged = input.mode != next.mode
            let dataChanged = !loaded || input.assets != next.assets || input.loader !== next.loader ||
                input.snapshot.projectCountByAsset != next.snapshot.projectCountByAsset
            let sizeChanged = input.tileWidth != next.tileWidth
            let positionChanged = dataChanged && !input.assets.map(\.id).elementsEqual(next.assets.lazy.map(\.id))
            input = next
            applyingSelection = true
            defer { applyingSelection = false }
            if viewChanged || !loaded {
                loaded = true
                layout.minimumLineSpacing = input.mode == .grid ? 10 : 5
            }
            if positionChanged { scroll.contentView.scroll(to: .zero) }
            if dataChanged || viewChanged || sizeChanged { layout.invalidateLayout() }
            if dataChanged || viewChanged { collection.reloadData() }
            let selected = Set(input.assets.indices.compactMap { index in
                input.selection.contains(input.assets[index].id) ? IndexPath(item: index, section: 0) : nil
            })
            if collection.selectionIndexPaths != selected { collection.selectionIndexPaths = selected }
        }

        func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
            input.assets.count
        }

        func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
            let item = collectionView.makeItem(withIdentifier: Self.identifier, for: indexPath) as! AssetItem
            let asset = input.assets[indexPath.item]
            item.configure(asset, mode: input.mode, snapshot: input.snapshot, loader: input.loader)
            return item
        }

        func collectionView(_ collectionView: NSCollectionView, layout: NSCollectionViewLayout,
                            sizeForItemAt indexPath: IndexPath) -> NSSize {
            let width = max(1, (collectionView.enclosingScrollView?.contentSize.width ?? collectionView.bounds.width) - 24)
            if input.mode == .list { return NSSize(width: width, height: 48) }
            let columns = max(1, floor((width + 10) / (input.tileWidth + 10)))
            let cellWidth = floor((width - (columns - 1) * 10) / columns)
            return NSSize(width: cellWidth, height: floor(cellWidth * 0.75) + 28)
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
            guard input.assets.indices.contains(indexPath.item) else { return nil }
            let asset = input.assets[indexPath.item]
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
            guard !applyingSelection else { return }
            input.selection = Set(collection.selectionIndexPaths.compactMap {
                input.assets.indices.contains($0.item) ? input.assets[$0.item].id : nil
            })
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
    private let picture = ThumbnailImageView()
    private let name = NSTextField(labelWithString: "")
    private let info = NSTextField(labelWithString: "")
    private let badges = NSStackView()
    private var layoutConstraints: [NSLayoutConstraint] = []
    private var loading: Task<Void, Never>?
    private var mode: GridMode?

    override func loadView() {
        let content = NSView()
        content.wantsLayer = true
        content.layer?.cornerRadius = 7
        content.layer?.borderWidth = 1
        view = content
        picture.imageScaling = .scaleProportionallyUpOrDown
        picture.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        picture.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        name.lineBreakMode = .byTruncatingTail
        name.font = .systemFont(ofSize: 12, weight: .medium)
        name.setContentCompressionResistancePriority(.required, for: .vertical)
        info.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        info.textColor = .secondaryLabelColor
        info.lineBreakMode = .byTruncatingTail
        badges.orientation = .horizontal
        badges.spacing = 4
        badges.setContentCompressionResistancePriority(.required, for: .horizontal)
        for child in [picture, name, info, badges] {
            child.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(child)
        }
        refreshSelection()
    }

    override var isSelected: Bool {
        didSet { if isViewLoaded { refreshSelection() } }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        loading?.cancel()
        picture.image = nil
    }

    func configure(_ asset: LibraryAsset, mode: GridMode, snapshot: LibrarySnapshot, loader: ImageLoader) {
        _ = view
        if self.mode != mode { relayout(mode) }
        loading?.cancel()
        picture.image = nil
        name.stringValue = asset.name
        view.setAccessibilityLabel(asset.name)
        view.setAccessibilityIdentifier(asset.name)
        view.toolTip = "拖到侧栏归类。Option 拖出原图。Option + Shift 兼容仅接收文件路径的编辑器。"
        let dimensions: String? = asset.mediaKind == .image ? "\(asset.width) × \(asset.height)" : nil
        let duration = asset.durationMS.map { playbackTime(Double($0) / 1000) }
        let size = ByteCountFormatter.string(fromByteCount: asset.size, countStyle: .file)
        let format = asset.mimeType.components(separatedBy: "/").last?.uppercased() ?? ""
        info.stringValue = ([dimensions, duration, size, format].compactMap { $0 } + asset.tags).joined(separator: "  ·  ")
        if asset.mediaKind != .image {
            picture.checkered = false
            picture.image = NSImage(systemSymbolName: asset.mediaKind.symbol, accessibilityDescription: nil)
        }
        badges.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let count = snapshot.projectCountByAsset[asset.id, default: 0]
        if asset.favorite { addBadge("star.fill", "已收藏", .systemYellow) }
        if asset.shared { addBadge("person.2.fill", "共享素材", .linkColor) }
        if count > 1 { addBadge("square.stack", "属于 \(count) 个项目", .secondaryLabelColor) }
        let review = AssetReview(rawValue: asset.reviewStatus) ?? .inbox
        addBadge("circle.fill", review.label, review == .approved ? .systemGreen : review == .archived ? .systemGray : .systemOrange)
        loading = Task { [weak self] in
            guard asset.mediaKind != .model else { return }
            let image = await loader.thumbnail(for: asset, in: snapshot)
            guard !Task.isCancelled, let image else { return }
            self?.picture.checkered = [.first, .last, .premultipliedFirst, .premultipliedLast].contains(image.alphaInfo)
            self?.picture.image = NSImage(cgImage: image, size: .zero)
        }
    }

    private func addBadge(_ symbol: String, _ label: String, _ color: NSColor) {
        guard let image = NSImage(systemSymbolName: symbol, accessibilityDescription: label) else { return }
        let icon = NSImageView(image: image)
        icon.contentTintColor = color
        icon.toolTip = label
        icon.widthAnchor.constraint(equalToConstant: 11).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 11).isActive = true
        badges.addArrangedSubview(icon)
    }

    private func refreshSelection() {
        view.layer?.backgroundColor = (isSelected ? NSColor.selectedContentBackgroundColor.withAlphaComponent(0.25)
                                                  : NSColor.secondaryLabelColor.withAlphaComponent(0.07)).cgColor
        view.layer?.borderColor = (isSelected ? NSColor.controlAccentColor : NSColor.separatorColor).cgColor
    }

    private func relayout(_ mode: GridMode) {
        self.mode = mode
        NSLayoutConstraint.deactivate(layoutConstraints)
        let common = [
            picture.topAnchor.constraint(equalTo: view.topAnchor, constant: 5),
            picture.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 5),
        ]
        if mode == .grid {
            info.isHidden = true
            layoutConstraints = common + [
                picture.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -5),
                picture.bottomAnchor.constraint(equalTo: name.topAnchor, constant: -4),
                name.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
                name.trailingAnchor.constraint(equalTo: badges.leadingAnchor, constant: -6),
                name.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -5),
                badges.centerYAnchor.constraint(equalTo: name.centerYAnchor),
                badges.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -8),
            ]
        } else {
            info.isHidden = false
            layoutConstraints = common + [
                picture.widthAnchor.constraint(equalToConstant: 54),
                picture.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -5),
                name.leadingAnchor.constraint(equalTo: picture.trailingAnchor, constant: 9),
                name.centerYAnchor.constraint(equalTo: view.centerYAnchor),
                name.trailingAnchor.constraint(lessThanOrEqualTo: info.leadingAnchor, constant: -12),
                info.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, multiplier: 0.55),
                info.trailingAnchor.constraint(equalTo: badges.leadingAnchor, constant: -10),
                info.centerYAnchor.constraint(equalTo: view.centerYAnchor),
                badges.centerYAnchor.constraint(equalTo: view.centerYAnchor),
                badges.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -10),
            ]
        }
        NSLayoutConstraint.activate(layoutConstraints)
    }
}

private final class ThumbnailImageView: NSImageView {
    var checkered = false
    private static let checker = NSColor(patternImage: NSImage(size: NSSize(width: 12, height: 12), flipped: false) { frame in
        NSColor(white: 0.65, alpha: 0.2).setFill()
        frame.fill()
        NSColor(white: 0.5, alpha: 0.29).setFill()
        NSRect(x: 0, y: 0, width: 6, height: 6).fill()
        NSRect(x: 6, y: 6, width: 6, height: 6).fill()
        return true
    })

    override func draw(_ dirtyRect: NSRect) {
        if checkered, let size = image?.size, size.width > 0, size.height > 0 {
            let scale = min(bounds.width / size.width, bounds.height / size.height)
            let width = size.width * scale
            let height = size.height * scale
            Self.checker.setFill()
            NSRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2, width: width, height: height)
                .intersection(dirtyRect).fill()
        }
        super.draw(dirtyRect)
    }
}
