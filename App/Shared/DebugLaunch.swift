#if DEBUG
import AppState
import DesignSystem
import LibraryUI
import MarginaliaCore
import PDFKit
import SwiftUI

/// Debug launch flags: `--sample-data`, `--empty`, `--rows <n>`, `--open <id>`, `--screen <name>`,
/// `--appearance light|dark|system`, `--query <text>`, and (macOS) `--window WxH`, `--keys "..."`, `--snapshot <path>`.
@MainActor struct LaunchOptions {
    static let shared = LaunchOptions()
    private let arguments = ProcessInfo.processInfo.arguments

    func has(_ name: String) -> Bool { arguments.contains("--" + name) }
    subscript(_ name: String) -> String? {
        guard let index = arguments.firstIndex(of: "--" + name), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }
}

struct DebugLaunch: ViewModifier {
    @Environment(AppModel.self) private var model
    #if os(macOS)
    @Environment(\.openSettings) private var openSettings
    #endif

    func body(content: Content) -> some View {
        content.task {
            await run()
            if LaunchOptions.shared.has("mark-ready") { try? Data().write(to: .documentsDirectory.appending(path: "ready")) }
        }
    }

    private func run() async {
        let options = LaunchOptions.shared
        if let appearance = options["appearance"].flatMap(Appearance.init) { model.appearance = appearance }
        #if os(macOS)
        if let size = options["window"]?.split(separator: "x").compactMap({ Double($0) }), size.count == 2, let window = NSApp.windows.first(where: \.canBecomeMain) {
            window.setFrame(CGRect(x: 60, y: 60, width: size[0], height: size[1]), display: true)
        }
        #endif
        #if os(iOS)
        if options.has("landscape") {
            for case let scene as UIWindowScene in UIApplication.shared.connectedScenes { scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeRight)) }
            try? await Task.sleep(for: .seconds(1))
        }
        #endif
        if let id = options["open"], let detail = try? await model.backend.detail(id) { model.open(id, in: detail.item.category) }
        if let query = options["query"] { model.query = query }
        switch options["screen"] {
        case "search": model.showsSearch = true
        case "add": model.showsAdd = true
        case "recorder": model.showsRecorder = true
        case "firstrun": model.showsFirstRun = true
        case "settings":
            #if os(macOS)
            openSettings()
            #else
            model.showsSettings = true
            #endif
        case "pdf":
            try? await Task.sleep(for: .milliseconds(300)); model.reader = .pdf
            await driveReader(options)
        case "text": try? await Task.sleep(for: .milliseconds(300)); model.reader = .text
        case "delete": try? await Task.sleep(for: .seconds(1)); if let detail = model.detail { model.deletion = Deletion(id: detail.id, title: detail.title) }
        case "toast": model.show("BibTeX copied", tone: .success)
        case "pick":
            for _ in 0..<50 where model.rowsFilter != model.filter { try? await Task.sleep(for: .milliseconds(100)) }
            model.startPicking()
            for row in model.rows.filter(\.canBeCited).prefix(4) where model.picked?.contains(row.id) == false { model.pick(row.id) }
        case "problem": model.show("Couldn't reach arXiv. Check the connection and try again.", tone: .problem)
        case "reading": await model.add(.link("https://arxiv.org/abs/2305.14314"))
        case let name?: if let category = MarginaliaCore.Category(rawValue: name) { model.filter = .category(category) }
        case nil: break
        }
        #if os(macOS)
        if let keys = options["keys"] { await press(keys) }
        if let path = options["snapshot"] {
            try? await Task.sleep(for: .seconds(options["after"].flatMap(Double.init) ?? 1.5))
            snapshot(to: URL(filePath: path))
            NSApp.terminate(nil)
        }
        #endif
    }

    private func driveReader(_ options: LaunchOptions) async {
        try? await Task.sleep(for: .seconds(1.6))
        if let page = options["page"].flatMap(Int.init) { PDFDebug.go(to: page); try? await Task.sleep(for: .milliseconds(500)) }
        if let text = options["find"] { PDFDebug.find(text); try? await Task.sleep(for: .milliseconds(900)) }
        switch options["pdf-show"] {
        case "contents": PDFDebug.showContents()
        case "column": PDFDebug.zoomToColumn()
        case "selection": PDFDebug.selectSomething()
        case "selection-to-notes": PDFDebug.selectSomething(); try? await Task.sleep(for: .milliseconds(300)); PDFDebug.addSelectionToNotes(); try? await Task.sleep(for: .milliseconds(300)); model.reader = .summary
        default: break
        }
        note(PDFDebug.status)
        if options.has("tour") {
            let count = Int(PDFDebug.status.split(separator: "/").dropFirst().first?.prefix { $0.isNumber } ?? "") ?? 1
            note("open: \(Self.megabytes()), \(PDFDebug.status)")
            for page in 1...count { PDFDebug.go(to: page); try? await Task.sleep(for: .milliseconds(180)) }
            note("after scrolling through all pages: \(Self.megabytes())")
            model.reader = .summary
            let closing = ContinuousClock.now
            for _ in 0..<240 where !PDFDebug.status.hasSuffix("freed") {
                #if os(macOS)
                // Flush AppKit's autorelease pool while running in the background.
                if let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) { NSApp.postEvent(event, atStart: false) }
                #endif
                try? await Task.sleep(for: .milliseconds(250))
            }
            note("settled \(ContinuousClock.now - closing) after closing")
            try? await Task.sleep(for: .seconds(4))
            note("closed: \(Self.megabytes()), \(PDFDebug.status)")
        }
    }

    private func note(_ text: String) {
        print(text); fflush(stdout)
        guard let path = LaunchOptions.shared["notes"] else { return }
        let old = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
        try? (old + text + "\n").write(toFile: path, atomically: true, encoding: .utf8)
    }

    private static func megabytes() -> String {
        var info = task_vm_info_data_t(), count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) } }
        guard result == KERN_SUCCESS else { return "unknown" }
        return "\(info.phys_footprint / 1_048_576) MB now, \(UInt64(info.ledger_phys_footprint_peak) / 1_048_576) MB peak"
    }

    #if os(macOS)
    /// Renders app windows via AppKit without requiring Screen Recording permission.
    private func snapshot(to url: URL) {
        let windows = NSApp.windows.filter { $0.isVisible && $0.frame.width > 150 && $0.frame.height > 60 && $0.level.rawValue < NSWindow.Level.mainMenu.rawValue }
            .sorted { $0.frame.width * $0.frame.height > $1.frame.width * $1.frame.height }
        for (index, window) in windows.enumerated() {
            guard let view = window.contentView?.superview ?? window.contentView, let image = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
            // cacheDisplay skips PDFView's tiled layers; render them separately and composite after.
            let papers = view.descendants(of: PDFView.self).map { pdf in
                for page in pdf.documentView?.subviews ?? [] { page.layer?.sublayers?.sort { $0.zPosition < $1.zPosition } }
                let tiles = pdf.bitmapImageRepForCachingDisplay(in: pdf.bounds)
                if let tiles, let context = NSGraphicsContext(bitmapImageRep: tiles)?.cgContext { pdf.layer?.render(in: context) }
                pdf.isHidden = true
                return (tiles: tiles, place: Self.place(of: pdf, in: view))
            }
            view.cacheDisplay(in: view.bounds, to: image)
            let floating = papers.compactMap { paper in Self.bar(over: paper.place, in: image, scale: window.backingScaleFactor) }
            // WindowServer glass effects don't capture via cacheDisplay; composite PDFs and flat fallbacks manually.
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: image)
            for paper in papers { paper.tiles?.draw(in: paper.place, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: false, hints: nil) }
            for bar in floating {
                window.effectiveAppearance.performAsCurrentDrawingAppearance {
                    let shape = NSBezierPath(roundedRect: bar.place, xRadius: bar.place.height / 2, yRadius: bar.place.height / 2)
                    NSColor(Theme.raised).setFill(); shape.fill(); NSColor(Theme.lineStrong).setStroke(); shape.stroke()
                }
                let isDark = window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                bar.content.draw(in: bar.place.insetBy(dx: 6, dy: 4), from: .zero, operation: isDark ? .screen : .multiply, fraction: 1, respectFlipped: false, hints: nil)
            }
            for glass in view.descendants(of: NSGlassEffectView.self) where glass.frame.height > 200 && !glass.isHiddenOrHasHiddenAncestor {
                window.effectiveAppearance.performAsCurrentDrawingAppearance { NSColor(Theme.tray).setFill(); Self.place(of: glass, in: view).fill() }
                for document in glass.descendants(of: NSScrollView.self).compactMap(\.documentView) {
                    guard let part = document.bitmapImageRepForCachingDisplay(in: document.bounds) else { continue }
                    document.cacheDisplay(in: document.bounds, to: part)
                    part.draw(in: Self.place(of: document, in: view), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: false, hints: nil)
                }
            }
            NSGraphicsContext.restoreGraphicsState()
            let target = index == 0 ? url : url.deletingPathExtension().appendingPathExtension("\(index).png")
            try? image.representation(using: .png, properties: [:])?.write(to: target)
        }
    }

    /// Crops the floating overlay bar from the bottom of the hidden PDF region.
    private static func bar(over paper: CGRect, in image: NSBitmapImageRep, scale: CGFloat) -> (place: CGRect, content: NSImage)? {
        guard let pixels = image.cgImage?.cropping(to: CGRect(x: paper.minX * scale, y: image.size.height * scale - (paper.minY + 70) * scale, width: paper.width * scale, height: 66 * scale)) else { return nil }
        let strip = NSBitmapImageRep(cgImage: pixels), empty = strip.colorAt(x: 4, y: 4)
        var found = CGRect.null
        for x in stride(from: 0, to: strip.pixelsWide, by: 2) { for y in stride(from: 0, to: strip.pixelsHigh, by: 2) where strip.colorAt(x: x, y: y) != empty { found = found.union(CGRect(x: x, y: y, width: 1, height: 1)) } }
        guard !found.isNull, let content = pixels.cropping(to: found.insetBy(dx: -8, dy: -8)) else { return nil }
        let size = CGSize(width: CGFloat(content.width) / scale, height: CGFloat(content.height) / scale)
        let place = CGRect(x: paper.minX + found.midX / scale - size.width / 2, y: paper.minY + 70 - found.midY / scale - size.height / 2, width: size.width, height: size.height)
        return (place.insetBy(dx: -6, dy: -4), NSImage(cgImage: content, size: size))
    }

    private static func place(of part: NSView, in view: NSView) -> CGRect {
        var place = view.convert(part.bounds, from: part)
        if view.isFlipped { place.origin.y = view.bounds.height - place.maxY }
        return place
    }

    /// Posts synthetic key events directly to this app, avoiding Accessibility permission.
    private func press(_ keys: String) async {
        let special: [String: (String, UInt16)] = ["down": ("\u{F701}", 125), "up": ("\u{F700}", 126), "return": ("\r", 36), "esc": ("\u{1B}", 53), "delete": ("\u{8}", 51), "tab": ("\t", 48)]
        try? await Task.sleep(for: .seconds(1))
        for key in keys.split(separator: " ") {
            var name = String(key), flags: NSEvent.ModifierFlags = []
            while name.count > 1, let first = name.first, "@^~$".contains(first), special[name] == nil {
                flags.insert(first == "@" ? .command : first == "^" ? .control : first == "~" ? .option : .shift); name.removeFirst()
            }
            let (characters, code) = special[name] ?? (name, 0)
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                if let window = NSApp.keyWindow ?? NSApp.windows.first(where: \.canBecomeMain), let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code) { NSApp.postEvent(event, atStart: false) }
            }
            try? await Task.sleep(for: .milliseconds(160))
        }
    }
    #endif
}

#if os(macOS)
extension NSView {
    fileprivate func descendants<V: NSView>(of type: V.Type) -> [V] { subviews.flatMap { ($0 as? V).map { [$0] } ?? $0.descendants(of: type) } }
}
#endif
#endif
