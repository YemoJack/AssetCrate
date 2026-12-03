import AssetCrateCore
import CoreGraphics
import Foundation
import os

final class ImageLoader: @unchecked Sendable {
    struct RenderedImage: Sendable {
        let image: CGImage
        let hasTransparency: Bool
    }

    struct ThumbnailSource: Hashable, Sendable {
        let id: String
        let path: String
        let thumbnailPath: String
        let mimeType: String
        let hasAlpha: Bool?

        init(_ asset: LibraryAsset) {
            id = asset.id
            path = asset.path
            thumbnailPath = asset.thumbnailPath
            mimeType = asset.mimeType
            hasAlpha = asset.hasAlpha
        }
    }

    // NSCache is thread safe. Cards can use a warm thumbnail without awaiting decode work.
    private final class ThumbnailCache: @unchecked Sendable {
        final class Entry {
            let source: ThumbnailSource
            let result: RenderedImage

            init(source: ThumbnailSource, result: RenderedImage) {
                self.source = source
                self.result = result
            }
        }

        let entries = NSCache<NSString, Entry>()

        init() {
            entries.totalCostLimit = 18 * 1024 * 1024
            entries.countLimit = 128
        }
    }

    private final class AsyncSemaphore: @unchecked Sendable {
        private struct State {
            var permits: Int
            var waiters: [(id: UInt64, continuation: CheckedContinuation<Bool, Never>)] = []
            var nextID: UInt64 = 0
        }

        private let state: OSAllocatedUnfairLock<State>

        init(limit: Int) {
            state = OSAllocatedUnfairLock(initialState: State(permits: max(1, limit)))
        }

        func acquire() async -> Bool {
            if Task.isCancelled { return false }
            let waiterID: UInt64? = state.withLock { s in
                if s.permits > 0 {
                    s.permits -= 1
                    return nil
                }
                s.nextID &+= 1
                return s.nextID
            }
            guard let id = waiterID else { return true }
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let immediate: Bool? = state.withLock { s in
                        if Task.isCancelled { return false }
                        if s.permits > 0 {
                            s.permits -= 1
                            return true
                        }
                        s.waiters.append((id, continuation))
                        return nil
                    }
                    if let acquired = immediate {
                        continuation.resume(returning: acquired)
                    }
                }
            } onCancel: {
                let cancelled: CheckedContinuation<Bool, Never>? = state.withLock { s in
                    if let idx = s.waiters.firstIndex(where: { $0.id == id }) {
                        return s.waiters.remove(at: idx).continuation
                    }
                    return nil
                }
                cancelled?.resume(returning: false)
            }
        }

        func release() {
            let next: CheckedContinuation<Bool, Never>? = state.withLock { s in
                if !s.waiters.isEmpty {
                    return s.waiters.removeFirst().continuation
                }
                s.permits += 1
                return nil
            }
            next?.resume(returning: true)
        }
    }

    private final class InFlight {
        let id = UUID()
        let task: Task<RenderedImage?, Never>
        var waiters = 0

        init(task: Task<RenderedImage?, Never>) {
            self.task = task
        }
    }

    private let thumbnails = ThumbnailCache()
    private let inFlight = OSAllocatedUnfairLock<[ThumbnailSource: InFlight]>(initialState: [:])
    private let thumbnailSemaphore = AsyncSemaphore(limit: min(6, max(2, ProcessInfo.processInfo.activeProcessorCount)))
    private let largeDecodeSemaphore = AsyncSemaphore(limit: 2)
    private let previewSemaphore = AsyncSemaphore(limit: 1)

    func evictThumbnails() {
        thumbnails.entries.removeAllObjects()
    }

    func cachedThumbnail(for source: ThumbnailSource) -> RenderedImage? {
        guard let entry = thumbnails.entries.object(forKey: source.id as NSString), entry.source == source else { return nil }
        return entry.result
    }

    static func canLoadThumbnail(for asset: LibraryAsset) -> Bool {
        !asset.thumbnailPath.isEmpty || (asset.mediaKind == .image && asset.mimeType != "image/svg+xml")
    }

    func prepareThumbnails(for assets: ArraySlice<LibraryAsset>, in snapshot: LibrarySnapshot) async {
        await withTaskGroup(of: Void.self) { group in
            for asset in assets {
                guard !Task.isCancelled else { break }
                guard Self.canLoadThumbnail(for: asset) else { continue }
                let source = ThumbnailSource(asset)
                if cachedThumbnail(for: source) != nil { continue }
                group.addTask {
                    _ = await self.thumbnail(for: asset, in: snapshot)
                }
            }
        }
    }

    func thumbnail(for asset: LibraryAsset, in snapshot: LibrarySnapshot) async -> RenderedImage? {
        guard !Task.isCancelled else { return nil }
        let source = ThumbnailSource(asset)
        if let image = cachedThumbnail(for: source) { return image }

        let entry: InFlight = inFlight.withLock { map in
            if let existing = map[source] {
                existing.waiters += 1
                return existing
            }
            let semaphore = thumbnailSemaphore
            let largeSemaphore = largeDecodeSemaphore
            let cache = thumbnails
            let mapLock = inFlight
            let task = Task<RenderedImage?, Never>(priority: .userInitiated) {
                var image: CGImage?
                var usedOriginalFallback = false

                let thumbURL = snapshot.thumbnailURL(for: asset)
                if let thumbURL {
                    guard await semaphore.acquire() else { return nil }
                    defer { semaphore.release() }
                    guard !Task.isCancelled else { return nil }
                    image = autoreleasepool { AssetImageIO.thumbnail(thumbURL, maxPixels: 400) }
                }

                if image == nil, asset.mediaKind == .image, asset.mimeType != "image/svg+xml" {
                    guard await largeSemaphore.acquire() else { return nil }
                    defer { largeSemaphore.release() }
                    guard !Task.isCancelled else { return nil }
                    image = autoreleasepool {
                        snapshot.originalURL(for: asset).flatMap { AssetImageIO.thumbnail($0, maxPixels: 400) }
                    }
                    usedOriginalFallback = true
                }

                guard let decodedImage = image, !Task.isCancelled else { return nil }
                let hasTransparency: Bool = autoreleasepool {
                    if asset.mediaKind != .image {
                        return false
                    } else if !usedOriginalFallback, let cachedAlpha = asset.hasAlpha {
                        return cachedAlpha
                    } else {
                        return AssetImageIO.containsTransparency(decodedImage)
                    }
                }
                let result = RenderedImage(image: decodedImage, hasTransparency: hasTransparency)
                cache.entries.setObject(.init(source: source, result: result), forKey: source.id as NSString,
                                        cost: decodedImage.bytesPerRow * decodedImage.height)
                return result
            }
            let created = InFlight(task: task)
            created.waiters = 1
            map[source] = created
            let entryID = created.id
            Task {
                _ = await task.value
                mapLock.withLock { state in
                    if state[source]?.id == entryID { state.removeValue(forKey: source) }
                }
            }
            return created
        }

        let released = OSAllocatedUnfairLock<Bool>(initialState: false)
        let releaseWaiter: @Sendable () -> Void = { [inFlight] in
            let shouldDecrement = released.withLock { already -> Bool in
                if already { return false }
                already = true
                return true
            }
            guard shouldDecrement else { return }
            let taskToCancel: Task<RenderedImage?, Never>? = inFlight.withLock { map in
                guard let current = map[source], current.id == entry.id else { return nil }
                current.waiters -= 1
                if current.waiters <= 0 {
                    map.removeValue(forKey: source)
                    return current.task
                }
                return nil
            }
            taskToCancel?.cancel()
        }

        defer { releaseWaiter() }
        return await withTaskCancellationHandler {
            await entry.task.value
        } onCancel: {
            releaseWaiter()
        }
    }

    func preview(_ url: URL, mime: String, maxPixels: Int, knownHasAlpha: Bool? = nil) async -> RenderedImage? {
        guard await previewSemaphore.acquire() else { return nil }
        defer { previewSemaphore.release() }
        guard !Task.isCancelled else { return nil }
        return autoreleasepool {
            let image = mime == "image/svg+xml" ? AssetMedia.svgPreview(url, maxPixels: maxPixels)
                : AssetImageIO.thumbnail(url, maxPixels: maxPixels)
            guard let image, !Task.isCancelled else { return nil }
            let hasTransparency = knownHasAlpha ?? AssetImageIO.containsTransparency(image)
            return RenderedImage(image: image, hasTransparency: hasTransparency)
        }
    }
}
