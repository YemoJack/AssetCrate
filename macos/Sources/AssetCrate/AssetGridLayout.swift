import AppKit

@MainActor
final class AssetGridLayout: NSCollectionViewLayout {
    private static let duration = 0.24
    private var metrics: Metrics?
    private var transition: Transition?
    private var tick: CADisplayLink?
    private var frameTime: CFTimeInterval = 0
    private var mode: GridMode = .grid
    private var tileWidth: CGFloat = 210
    private var reduceMotion = false

    static func firstViewportItemCount(size: CGSize, mode: GridMode, tileWidth: CGFloat, total: Int) -> Int {
        guard size.width > 0, size.height > 0 else { return 0 }
        let metrics = Metrics(width: size.width, mode: mode, tileWidth: tileWidth)
        return metrics.indices(in: CGRect(origin: .zero, size: size), count: total).upperBound
    }

    func configure(mode: GridMode, tileWidth: CGFloat, reduceMotion: Bool) {
        self.reduceMotion = reduceMotion
        if reduceMotion { finishTransition() }
        guard mode != self.mode || tileWidth != self.tileWidth else { return }
        self.mode = mode
        self.tileWidth = tileWidth
        finishTransition()
        metrics = nil
        invalidateLayout()
    }

    func viewportResized() {
        guard let collectionView, let scroll = collectionView.enclosingScrollView else { return }
        let next = Metrics(width: scroll.contentSize.width, mode: mode, tileWidth: tileWidth)
        guard next.viewportWidth > 0 else { return }
        guard let previous = metrics, count > 0, previous != next, !reduceMotion, collectionView.window != nil else {
            if next != metrics {
                metrics = next
                invalidateLayout()
            }
            return
        }

        let visible = scroll.documentVisibleRect
        let current = placement
        let first = previous.indices(in: visible, count: count).lowerBound
        let anchor = transition?.anchor ?? min(first, count - 1)
        let height = max(0, next.contentHeight(count) - visible.height)
        // Keep the same visible row at the top even far down a large library.
        let offset = visible.minY <= Metrics.top ? 0 :
            min(height, max(0, visible.minY + next.frame(anchor).minY - previous.frame(anchor).minY)) - visible.minY

        let changesColumns = previous.columns != next.columns
        let jumpsWidth = abs(previous.viewportWidth - next.viewportWidth) > 12
        if changesColumns || (transition == nil && jumpsWidth) {
            let now = CACurrentMediaTime()
            frameTime = now
            transition = Transition(start: current.shifted(by: offset), began: now, anchor: anchor)
            if tick == nil {
                let link = collectionView.displayLink(target: self, selector: #selector(advance(_:)))
                link.add(to: .main, forMode: .common)
                tick = link
            }
        } else if offset != 0, let active = transition {
            // During a native split animation the destination width is refined each frame.
            transition = Transition(start: active.start.shifted(by: offset), began: active.began, anchor: anchor)
        }
        metrics = next
        let context = NSCollectionViewLayoutInvalidationContext()
        context.contentOffsetAdjustment = NSPoint(x: 0, y: offset)
        invalidateLayout(with: context)
    }

    func finishTransition() {
        guard transition != nil else { return }
        transition = nil
        tick?.invalidate()
        tick = nil
        invalidateLayout()
    }

    @objc private func advance(_ link: CADisplayLink) {
        frameTime = link.targetTimestamp
        if let transition, frameTime < transition.began + Self.duration {
            invalidateLayout()
        } else {
            finishTransition()
        }
    }

    override func prepare() {
        super.prepare()
        if metrics == nil, let collectionView {
            let width = collectionView.enclosingScrollView?.contentSize.width ?? collectionView.bounds.width
            metrics = Metrics(width: width, mode: mode, tileWidth: tileWidth)
        }
    }

    private var count: Int {
        guard let collectionView, collectionView.numberOfSections > 0 else { return 0 }
        return collectionView.numberOfItems(inSection: 0)
    }

    override var collectionViewContentSize: NSSize {
        guard let metrics else { return .zero }
        return NSSize(width: metrics.viewportWidth, height: metrics.contentHeight(count))
    }

    override func layoutAttributesForElements(in rect: NSRect) -> [NSCollectionViewLayoutAttributes] {
        guard metrics != nil else { return [] }
        let current = placement
        return current.indices(in: rect, count: count).compactMap { item in
            let frame = current.frame(item)
            guard rect.intersects(frame) else { return nil }
            return attributes(at: IndexPath(item: item, section: 0), frame: frame)
        }
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> NSCollectionViewLayoutAttributes? {
        guard metrics != nil, indexPath.section == 0 else { return nil }
        return attributes(at: indexPath, frame: placement.frame(indexPath.item))
    }

    private func attributes(at indexPath: IndexPath, frame: CGRect) -> NSCollectionViewLayoutAttributes {
        let attributes = NSCollectionViewLayoutAttributes(forItemWith: indexPath)
        attributes.frame = frame
        return attributes
    }

    private var placement: Placement {
        guard let metrics else { preconditionFailure("Grid placement requires a viewport") }
        guard let transition else { return .grid(metrics) }
        let progress = min(1, max(0, (frameTime - transition.began) / Self.duration))
        return .blended(transition.start, metrics, progress)
    }

    private struct Transition {
        let start: Placement
        let began: CFTimeInterval
        let anchor: Int
    }

    private indirect enum Placement {
        case grid(Metrics)
        case shifted(Placement, CGFloat)
        case blended(Placement, Metrics, CGFloat)

        func shifted(by offset: CGFloat) -> Self {
            guard offset != 0 else { return self }
            if case .shifted(let layout, let existing) = self { return .shifted(layout, existing + offset) }
            return .shifted(self, offset)
        }

        func frame(_ index: Int) -> CGRect {
            switch self {
            case .grid(let grid):
                return grid.frame(index)
            case .shifted(let layout, let dy):
                return layout.frame(index).offsetBy(dx: 0, dy: dy)
            case .blended(let start, let target, let time):
                let from = start.frame(index)
                let to = target.frame(index)
                let progress = time * time * (3 - 2 * time)
                return CGRect(x: from.minX + (to.minX - from.minX) * progress,
                              y: from.minY + (to.minY - from.minY) * progress,
                              width: from.width + (to.width - from.width) * progress,
                              height: from.height + (to.height - from.height) * progress)
            }
        }

        func indices(in rect: CGRect, count: Int) -> Range<Int> {
            switch self {
            case .grid(let grid):
                return grid.indices(in: rect, count: count)
            case .shifted(let layout, let dy):
                return layout.indices(in: rect.offsetBy(dx: 0, dy: -dy), count: count)
            case .blended(let start, let target, _):
                let before = start.indices(in: rect, count: count)
                let after = target.indices(in: rect, count: count)
                return min(before.lowerBound, after.lowerBound)..<max(before.upperBound, after.upperBound)
            }
        }
    }

    private struct Metrics: Equatable {
        static let inset: CGFloat = 16
        static let top: CGFloat = 10
        static let gap: CGFloat = 12
        let viewportWidth: CGFloat
        let columns: Int
        let width: CGFloat
        let height: CGFloat
        let rowGap: CGFloat
        var rowStride: CGFloat { height + rowGap }

        init(width viewportWidth: CGFloat, mode: GridMode, tileWidth: CGFloat) {
            self.viewportWidth = viewportWidth
            let usable = max(1, viewportWidth - Self.inset * 2)
            columns = mode == .list ? 1 : max(1, Int((usable + Self.gap) / (tileWidth + Self.gap)))
            width = floor((usable - CGFloat(columns - 1) * Self.gap) / CGFloat(columns))
            height = mode == .list ? 56 : max(1, floor(width * 0.78))
            rowGap = mode == .list ? 6 : Self.gap
        }

        func frame(_ index: Int) -> CGRect {
            CGRect(x: Self.inset + CGFloat(index % columns) * (width + Self.gap),
                   y: Self.top + CGFloat(index / columns) * rowStride,
                   width: width, height: height)
        }

        func contentHeight(_ count: Int) -> CGFloat {
            guard count > 0 else { return 0 }
            return frame(count - 1).maxY + 20
        }

        func indices(in rect: CGRect, count: Int) -> Range<Int> {
            let firstRow = max(0, Int(floor((rect.minY - Self.top) / rowStride)))
            let lastRow = max(firstRow + 1, Int(floor((rect.maxY - Self.top) / rowStride)) + 1)
            return min(count, firstRow * columns)..<min(count, lastRow * columns)
        }
    }
}
