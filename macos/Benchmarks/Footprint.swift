import AppKit
import ApplicationServices
import Darwin
import Foundation
import ImageIO
import SQLite3
import UniformTypeIdentifiers

struct BenchmarkError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

func execute(_ db: OpaquePointer, _ sql: String) throws {
    guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
        throw BenchmarkError(String(cString: sqlite3_errmsg(db)))
    }
}

func image(width: Int, height: Int, jpeg: Bool) throws -> Data {
    guard let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                 space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
        throw BenchmarkError("Could not allocate a fixture image.")
    }
    for row in 0..<20 {
        for column in 0..<25 {
            let r = Double((row * 7 + column * 9) % 32) / 32
            let g = Double((row * 4 + column * 23) % 32) / 32
            let b = Double((row * 13 + column * 3) % 32) / 32
            bitmap.setFillColor(red: r, green: g, blue: b, alpha: jpeg ? 1 : 0.8)
            bitmap.fill(CGRect(x: column * width / 25, y: row * height / 20, width: width / 25, height: height / 20))
        }
    }
    let data = NSMutableData()
    let type = jpeg ? UTType.jpeg : .png
    guard let raster = bitmap.makeImage(),
          let target = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else {
        throw BenchmarkError("Could not encode a fixture image.")
    }
    CGImageDestinationAddImage(target, raster, nil)
    guard CGImageDestinationFinalize(target) else { throw BenchmarkError("Could not write fixture pixels.") }
    return data as Data
}

func createLibrary(in root: URL, count: Int, large: Bool) throws -> URL {
    let assets = root.appendingPathComponent("vault/assets", isDirectory: true)
    let thumbs = root.appendingPathComponent("thumbnails", isDirectory: true)
    for directory in [assets, thumbs] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    let index = root.appendingPathComponent("dev-asset-vault.sqlite")
    var handle: OpaquePointer?
    let status = sqlite3_open(index.path, &handle)
    defer { sqlite3_close(handle) }
    guard status == SQLITE_OK, let db = handle else { throw BenchmarkError("Could not create the fixture index.") }
    try execute(db, """
        CREATE TABLE assets (
            id TEXT PRIMARY KEY, name TEXT NOT NULL, file_path TEXT NOT NULL, mime_type TEXT NOT NULL,
            size INTEGER NOT NULL, width INTEGER NOT NULL, height INTEGER NOT NULL, thumbnail_path TEXT NOT NULL,
            review_status TEXT NOT NULL, rating INTEGER NOT NULL DEFAULT 0, favorite INTEGER NOT NULL DEFAULT 0,
            notes TEXT NOT NULL DEFAULT '', tags_json TEXT NOT NULL DEFAULT '[]', imported_at INTEGER NOT NULL,
            storage_mode TEXT NOT NULL
        );
        """)
    guard count > 0 else { return index }
    let thumb = try image(width: 384, height: 256, jpeg: false)
    let width = large ? 6000 : 384
    let height = large ? 4000 : 256
    let original = large ? try image(width: width, height: height, jpeg: true) : thumb
    let extensionName = large ? "jpg" : "png"
    let mime = large ? "image/jpeg" : "image/png"
    func quoted(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "''") + "'" }
    try execute(db, "BEGIN")
    for number in 1...count {
        let id = UUID().uuidString.lowercased()
        let name = String(format: "Image-%04d", number) + "." + extensionName
        let directory = assets.appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let file = directory.appendingPathComponent(name)
        let thumbnail = thumbs.appendingPathComponent(id + ".png")
        try original.write(to: file)
        try thumb.write(to: thumbnail)
        try execute(db, """
            INSERT INTO assets (id, name, file_path, mime_type, size, width, height, thumbnail_path, review_status,
                                imported_at, storage_mode)
            VALUES (\(quoted(id)), \(quoted(name)), \(quoted(file.path)), \(quoted(mime)), \(original.count), \(width),
                    \(height), \(quoted(thumbnail.path)), 'inbox', \(count - number), 'managed')
            """)
    }
    try execute(db, "COMMIT")
    return index
}

func pause(_ seconds: TimeInterval) {
    RunLoop.current.run(until: Date(timeIntervalSinceNow: seconds))
}

func eventually<T>(_ seconds: TimeInterval, _ message: String, _ read: () -> T?) throws -> T {
    let deadline = Date(timeIntervalSinceNow: seconds)
    repeat {
        if let result = read() { return result }
        pause(0.07)
    } while Date() < deadline
    throw BenchmarkError(message)
}

func ax<T>(_ element: AXUIElement, _ attribute: String, as: T.Type = T.self) -> T? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
    return value as? T
}

func descendant(_ root: AXUIElement, limit: Int = 500, matching: (AXUIElement) -> Bool) -> AXUIElement? {
    var remaining = limit
    func visit(_ element: AXUIElement) -> AXUIElement? {
        guard remaining > 0 else { return nil }
        remaining -= 1
        if matching(element) { return element }
        let children: [AXUIElement] = ax(element, kAXChildrenAttribute) ?? []
        for child in children {
            if let candidate = visit(child) { return candidate }
        }
        return nil
    }
    return visit(root)
}

func position(_ element: AXUIElement) -> CGPoint? {
    guard let encoded: AXValue = ax(element, kAXPositionAttribute) else { return nil }
    var result = CGPoint.zero
    return AXValueGetValue(encoded, .cgPoint, &result) ? result : nil
}

func size(_ element: AXUIElement) -> CGSize? {
    guard let encoded: AXValue = ax(element, kAXSizeAttribute) else { return nil }
    var result = CGSize.zero
    return AXValueGetValue(encoded, .cgSize, &result) ? result : nil
}

func frame(_ element: AXUIElement) -> CGRect? {
    guard let point = position(element), let dimensions = size(element) else { return nil }
    return CGRect(origin: point, size: dimensions)
}

func enclosingScrollBar(_ element: AXUIElement) -> AXUIElement? {
    var ancestor: AXUIElement? = element
    for _ in 0..<8 {
        guard let candidate = ancestor else { return nil }
        if let bar: AXUIElement = ax(candidate, kAXVerticalScrollBarAttribute) { return bar }
        ancestor = ax(candidate, kAXParentAttribute)
    }
    return nil
}

func move(_ element: AXUIElement, to display: CGRect) throws {
    let compact = ProcessInfo.processInfo.environment["ASSETCRATE_BENCH_COMPACT"] == "1"
    var dimensions = CGSize(width: min(compact ? 984 : 1440, display.width - 40),
                            height: min(compact ? 520 : 868, display.height - 44))
    var point = CGPoint(x: display.midX - dimensions.width / 2, y: display.midY - dimensions.height / 2)
    guard let target = AXValueCreate(.cgPoint, &point), let resolution = AXValueCreate(.cgSize, &dimensions),
          AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, resolution) == .success,
          AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, target) == .success else {
        throw BenchmarkError("Could not place the benchmark window on the requested display.")
    }
}

func click(_ point: CGPoint) {
    CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
    CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
}

func key(_ code: CGKeyCode) {
    CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true)?.post(tap: .cghidEventTap)
    CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false)?.post(tap: .cghidEventTap)
}

func footprint(_ pid: pid_t) throws -> Double {
    var info = rusage_info_v4()
    let status = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
    }
    guard status == 0 else { throw BenchmarkError("proc_pid_rusage failed for process \(pid).") }
    return Double(info.ri_phys_footprint) / 1_048_576
}

func sample(_ pid: pid_t, caseName: String, phase: String, scale: Double) throws -> Double {
    let value = try footprint(pid)
    print("\(caseName),\(scale),\(phase),\(String(format: "%.2f", value))")
    fflush(stdout)
    return value
}

func run(bundle: URL, display: CGRect, scale: Double, root: URL, settling: TimeInterval) throws {
    print("case,dpr,phase,physical_footprint_mib")
    for (caseName, count, large) in [("empty", 0, false), ("five", 5, false), ("scroll", 1000, false), ("preview", 12, true)] {
        let index = try createLibrary(in: root.appendingPathComponent(caseName), count: count, large: large)
        let process = Process()
        process.executableURL = bundle.appendingPathComponent("Contents/MacOS/AssetCrate")
        process.arguments = ["--library-index", index.path]
        process.standardOutput = FileHandle.nullDevice
        let launchedAt = ProcessInfo.processInfo.systemUptime
        try process.run()
        defer {
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
        }
        let pid = process.processIdentifier
        let app = AXUIElementCreateApplication(pid)
        let window: AXUIElement = try eventually(15, "The app window did not appear for \(caseName).") {
            let windows: [AXUIElement] = ax(app, kAXWindowsAttribute) ?? []
            return windows.first
        }
        let startupMS = (ProcessInfo.processInfo.systemUptime - launchedAt) * 1000
        FileHandle.standardError.write(Data("startup,\(caseName),\(scale),\(Int(startupMS)) ms\n".utf8))
        NSRunningApplication(processIdentifier: pid)?.activate(options: [])
        try move(window, to: display)
        let windowFrame = try eventually(3, "The app window has no frame.") { frame(window) }
        guard display.contains(CGPoint(x: windowFrame.midX, y: windowFrame.midY)) else {
            throw BenchmarkError("The app window did not move onto the selected display.")
        }
        FileHandle.standardError.write(Data("\(caseName) window \(Int(windowFrame.width))x\(Int(windowFrame.height)) points at DPR \(scale)\n".utf8))
        let grid: AXUIElement?
        if count > 0 {
            grid = try eventually(12, "The asset grid did not load for \(caseName).") {
                descendant(window) { ax($0, kAXIdentifierAttribute, as: String.self) == "AssetCrate.AssetCollection" }
            }
        } else {
            grid = nil
        }
        pause(3)
        _ = try sample(pid, caseName: caseName, phase: "idle", scale: scale)
        if caseName == "scroll", let grid, let area = frame(grid) {
            let visible = area.intersection(windowFrame)
            guard !visible.isEmpty else { throw BenchmarkError("The scrollable grid is outside the window.") }
            let point = CGPoint(x: visible.midX, y: visible.midY)
            CGWarpMouseCursorPosition(point)
            let scrollBar = enclosingScrollBar(grid)
            let steps = 140
            var curve: [Double] = []
            for step in 1...steps {
                let progress = NSNumber(value: Double(step) / Double(steps))
                if scrollBar.map({ AXUIElementSetAttributeValue($0, kAXValueAttribute as CFString, progress) }) != .success {
                    let wheel = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -1200, wheel2: 0, wheel3: 0)
                    wheel?.location = point
                    wheel?.post(tap: .cghidEventTap)
                }
                pause(0.05)
                curve.append(try sample(pid, caseName: caseName, phase: "scroll_\(step)", scale: scale))
            }
            guard descendant(grid, matching: { element in
                guard let label = ax(element, kAXIdentifierAttribute, as: String.self) ??
                    ax(element, kAXDescriptionAttribute, as: String.self) ??
                    ax(element, kAXTitleAttribute, as: String.self) else { return false }
                return label.hasPrefix("Image-") && label.compare("Image-0600") == .orderedDescending
            }) != nil else { throw BenchmarkError("Could not verify scrolling reached the later assets.") }
            print("\(caseName),\(scale),peak,\(String(format: "%.2f", curve.max() ?? 0))")
            pause(settling)
            _ = try sample(pid, caseName: caseName, phase: "settled", scale: scale)
        }
        if large, let grid {
            let first: CGRect = try eventually(5, "The first large asset did not appear.") {
                descendant(grid) { ax($0, kAXIdentifierAttribute, as: String.self) == "Image-0001.jpg" }
                    .flatMap { frame($0) }
            }
            click(CGPoint(x: first.midX, y: first.midY))
            let open: AXUIElement = try eventually(5, "The inspector did not select the first large asset.") {
                descendant(window) {
                    let description = ax($0, kAXDescriptionAttribute, as: String.self)
                    let title = ax($0, kAXTitleAttribute, as: String.self)
                    return description == "预览 Image-0001.jpg" || title == "预览 Image-0001.jpg"
                }
            }
            guard AXUIElementPerformAction(open, kAXPressAction as CFString) == .success else {
                throw BenchmarkError("Could not open the first large asset from the inspector.")
            }
            var peak = 0.0
            for number in 1...count {
                let expected = String(format: "Image-%04d.jpg", number)
                _ = try eventually(8, "Preview did not render \(expected).") {
                    if let reading = try? footprint(pid) { peak = max(peak, reading) }
                    return descendant(window) {
                        ax($0, kAXIdentifierAttribute, as: String.self) == "AssetCrate.Preview.\(expected)"
                    }
                }
                for _ in 0..<5 {
                    peak = max(try footprint(pid), peak)
                    pause(0.04)
                }
                _ = try sample(pid, caseName: caseName, phase: "preview_\(number)", scale: scale)
                if number < count { key(124) }
            }
            print("\(caseName),\(scale),peak,\(String(format: "%.2f", peak))")
            key(53)
            _ = try eventually(5, "The preview did not dismiss.") {
                descendant(window, matching: {
                    (ax($0, kAXIdentifierAttribute, as: String.self) ?? "").hasPrefix("AssetCrate.Preview.")
                }) == nil ? true : nil
            }
            pause(settling)
            _ = try sample(pid, caseName: caseName, phase: "settled", scale: scale)
        }
    }
}

func benchmarkDisplay(scale: Double) throws -> CGDirectDisplayID {
    func screenID() -> CGDirectDisplayID? {
        let screen = NSScreen.screens.first { $0.backingScaleFactor == scale }
        return (screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
    if let identifier = screenID() { return identifier }
    if ProcessInfo.processInfo.environment["ASSETCRATE_BENCH_TEMPORARY_MODE"] == "1" {
        let identifier = CGMainDisplayID()
        let options = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
        let modes = (CGDisplayCopyAllDisplayModes(identifier, options) as? [CGDisplayMode] ?? [])
            .filter { Double($0.pixelWidth) == Double($0.width) * scale && $0.width >= 940 && $0.height >= 560 }
        if let mode = modes.max(by: { $0.width * $0.height < $1.width * $1.height }) {
            var config: CGDisplayConfigRef?
            guard CGBeginDisplayConfiguration(&config) == .success,
                  CGConfigureDisplayWithDisplayMode(config, identifier, mode, nil) == .success else {
                CGCancelDisplayConfiguration(config)
                throw BenchmarkError("Could not configure an available DPR \(scale) display mode.")
            }
            guard CGCompleteDisplayConfiguration(config, .forAppOnly) == .success else {
                throw BenchmarkError("Could not temporarily switch to DPR \(scale).")
            }
            return try eventually(5, "The display did not enter DPR \(scale).", screenID)
        }
    }
    throw BenchmarkError("DPR \(scale) is unavailable. Active display DPR: \(NSScreen.screens.map(\.backingScaleFactor)).")
}

do {
    guard CommandLine.arguments.count == 4, let expected = Double(CommandLine.arguments[2]),
          let settling = Double(CommandLine.arguments[3]), settling >= 0 else {
        throw BenchmarkError("Usage: footprint AssetCrate.app DPR SETTLE_SECONDS")
    }
    guard AXIsProcessTrusted() && CGPreflightPostEventAccess() else {
        throw BenchmarkError("Enable Accessibility access for the terminal running the benchmark.")
    }
    let display = try benchmarkDisplay(scale: expected)
    let scratch = URL(fileURLWithPath: "/private/tmp/assetcrate-footprint-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: scratch) }
    guard let raw = realpath(scratch.path, nil) else { throw BenchmarkError("Could not resolve fixture directory.") }
    let root = URL(fileURLWithPath: String(cString: raw))
    free(raw)
    try run(bundle: URL(fileURLWithPath: CommandLine.arguments[1]), display: CGDisplayBounds(display),
            scale: expected, root: root, settling: settling)
} catch {
    FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
    exit(1)
}
