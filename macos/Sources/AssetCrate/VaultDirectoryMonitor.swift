import AppKit
import CoreServices
import Foundation

enum VaultDirectoryEvent: Sendable {
    case changedAssetIDs(Set<String>)
    case fullRescan
}

final class VaultDirectoryMonitor: @unchecked Sendable {
    private let rootPath: String
    private let rootPrefix: String
    private let queue = DispatchQueue(label: "app.assetcrate.vault-fsevents", qos: .utility)
    private var stream: FSEventStreamRef?
    private var mountObserver: NSObjectProtocol?
    private let continuation: AsyncStream<VaultDirectoryEvent>.Continuation

    let events: AsyncStream<VaultDirectoryEvent>

    init(assetsURL: URL) {
        let normalized = assetsURL.path.hasSuffix("/") ? String(assetsURL.path.dropLast()) : assetsURL.path
        self.rootPath = normalized
        self.rootPrefix = normalized + "/"

        var capturedContinuation: AsyncStream<VaultDirectoryEvent>.Continuation!
        self.events = AsyncStream(bufferingPolicy: .bufferingNewest(64)) { continuation in
            capturedContinuation = continuation
        }
        self.continuation = capturedContinuation

        startStream()
        startMountObserver()

        continuation.onTermination = { [weak self] _ in
            self?.stop()
        }
    }

    deinit {
        stop()
    }

    private func startStream() {
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )
        let pathsToWatch = [rootPath] as CFArray
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagFileEvents
                | kFSEventStreamCreateFlagNoDefer
                | kFSEventStreamCreateFlagUseCFTypes
        )
        let callback: FSEventStreamCallback = { _, info, numEvents, eventPaths, eventFlags, _ in
            guard let info, numEvents > 0 else { return }
            let monitor = Unmanaged<VaultDirectoryMonitor>.fromOpaque(info).takeUnretainedValue()
            let cfPaths = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue()
            monitor.handleEvents(count: numEvents, paths: cfPaths, flags: eventFlags)
        }
        guard let created = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &context,
            pathsToWatch,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.25,
            flags
        ) else {
            return
        }
        FSEventStreamSetDispatchQueue(created, queue)
        if FSEventStreamStart(created) {
            stream = created
        } else {
            FSEventStreamInvalidate(created)
            FSEventStreamRelease(created)
        }
    }

    private func startMountObserver() {
        mountObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didMountNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.continuation.yield(.fullRescan)
        }
    }

    private func handleEvents(count: Int, paths: CFArray, flags: UnsafePointer<FSEventStreamEventFlags>) {
        let rescanMask = FSEventStreamEventFlags(
            kFSEventStreamEventFlagMustScanSubDirs
                | kFSEventStreamEventFlagUserDropped
                | kFSEventStreamEventFlagKernelDropped
                | kFSEventStreamEventFlagRootChanged
                | kFSEventStreamEventFlagMount
                | kFSEventStreamEventFlagUnmount
        )
        var changedIDs = Set<String>()
        for i in 0..<count {
            let flag = flags[i]
            if (flag & rescanMask) != 0 {
                continuation.yield(.fullRescan)
                return
            }
            guard let rawPath = CFArrayGetValueAtIndex(paths, i) else { continue }
            let path = Unmanaged<CFString>.fromOpaque(rawPath).takeUnretainedValue() as String
            guard path.hasPrefix(rootPrefix) else {
                if path == rootPath {
                    continuation.yield(.fullRescan)
                    return
                }
                continue
            }
            let relative = path.dropFirst(rootPrefix.count)
            guard !relative.isEmpty else { continue }
            if let slash = relative.firstIndex(of: "/") {
                let id = String(relative[..<slash])
                let remainder = relative[relative.index(after: slash)...]
                // Ignore internal metadata.json and versions/ writes caused by AssetCrate itself.
                if id.hasPrefix(".") || remainder == "metadata.json" || remainder == "versions" || remainder.hasPrefix("versions/") {
                    continue
                }
                if !id.isEmpty { changedIDs.insert(id) }
            } else {
                let id = String(relative)
                if !id.isEmpty, !id.hasPrefix(".") {
                    changedIDs.insert(id)
                }
            }
        }
        if !changedIDs.isEmpty {
            continuation.yield(.changedAssetIDs(changedIDs))
        }
    }

    func stop() {
        if let observer = mountObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            mountObserver = nil
        }
        if let active = stream {
            stream = nil
            FSEventStreamStop(active)
            FSEventStreamInvalidate(active)
            FSEventStreamRelease(active)
        }
        continuation.finish()
    }
}
