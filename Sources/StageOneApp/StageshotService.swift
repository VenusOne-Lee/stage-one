import AppKit
import StageOneCore
import UniformTypeIdentifiers
import WindowKit

/// SO-141: Stageshot. Double-tap ⌥ (or ⌃⌥S) copies every window on stage as one context card:
/// Markdown plus one picture sheet on the clipboard, and the files in
/// ~/Library/Application Support/StageOne/Stageshots/<time>/. Private windows are left out.
@MainActor
final class StageshotService {
    static let shared = StageshotService()

    private var monitor: Any?
    private var detector = DoubleTapDetector()
    private var busy = false

    func install() {
        uninstall()
        Self.prune()
        guard Preferences.shared.stageshotDoubleTap else { return }
        // Global key monitors need Accessibility, which the engine already requires.
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { event in
            let type = event.type
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let time = event.timestamp
            MainActor.assumeIsolated { StageshotService.shared.handle(type, flags, time) }
        }
    }

    func uninstall() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        detector = DoubleTapDetector()
    }

    private func handle(_ type: NSEvent.EventType, _ flags: NSEvent.ModifierFlags, _ time: TimeInterval) {
        if type == .keyDown { detector.keyDown(); return }
        let others = !flags.intersection([.shift, .control, .command, .function]).isEmpty
        if detector.flagsChanged(option: flags.contains(.option), others: others, at: time) {
            Task { await StageshotService.shared.copyStage() }
        }
    }

    /// The hotkey, the menu and the command bar end up here.
    func copyStage() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        let started = Date()
        guard let card = await capture() else { return }
        copy(card)
        NSLog("Stage One: stageshot of %d windows in %.0f ms", card.windows.count, Date().timeIntervalSince(started) * 1000)
        showToast(for: card)
    }

    /// Captures the stage on stage (or the named group) without touching the clipboard.
    /// SO-142's agent tools use this too.
    func capture(group name: String? = nil) async -> StageContext? {
        let c = StageController.shared
        guard c.isRunning else {
            Toast.shared.show("Stage One is paused", detail: "Resume it to copy the stage.")
            return nil
        }
        let group: StageGroup?
        if let name {
            group = CommandRouter.group(matching: name).flatMap { id in c.desk.groups.first { $0.id == id } }
        } else {
            group = c.desk.active
        }
        guard let group else { return nil }
        let all = group.windowIDs.compactMap { c.inventory[$0] }
        let (windows, leftOut) = StageContext.filter(all, privateList: Preferences.shared.privateList,
                                                     bundleID: \.bundleID, title: \.title)
        let now = Date()
        var card = StageContext(group: group.name, capturedAt: now, windows: [], privateLeftOut: leftOut)
        guard !windows.isEmpty else { return card }

        // Text and pictures at the same time; each text read runs off the main actor.
        let ids = windows.map { $0.id }
        async let pictures = Thumbnails.capture(ids: ids)
        let reads = windows.map { w in Task { await WindowText.read(w) } }
        var contexts: [WindowContext] = []
        for r in reads { contexts.append(await r.value) }
        let images = await pictures.images

        let dir = Self.root.appendingPathComponent(StageshotStore.folderName(for: now), isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var sheetImages: [CGImage] = []
        for (i, w) in windows.enumerated() {
            guard let img = images[w.id] else { continue }
            let url = dir.appendingPathComponent("window-\(i + 1).jpg")
            if Self.write(img, to: url, type: .jpeg) {
                contexts[i].imagePath = url.path
                sheetImages.append(img)
            }
        }
        card.windows = contexts
        if let sheet = Self.sheet(sheetImages) { _ = Self.write(sheet, to: dir.appendingPathComponent("sheet.png"), type: .png) }
        try? card.markdown().write(to: dir.appendingPathComponent("stage.md"), atomically: true, encoding: .utf8)
        Self.prune()
        return card
    }

    /// Puts a captured card on the clipboard: Markdown plus the picture sheet.
    func copy(_ card: StageContext) {
        let sheet = card.windows.contains { $0.imagePath != nil }
            ? try? Data(contentsOf: folder(of: card).appendingPathComponent("sheet.png")) : nil
        Self.putOnClipboard(markdown: card.markdown(), png: sheet)
    }

    private func folder(of card: StageContext) -> URL {
        Self.root.appendingPathComponent(StageshotStore.folderName(for: card.capturedAt), isDirectory: true)
    }

    private func showToast(for card: StageContext) {
        let n = card.windows.count
        guard n > 0 else {
            Toast.shared.show(card.privateLeftOut > 0 ? "Only private windows on stage" : "Nothing on stage to copy",
                              detail: card.privateLeftOut > 0 ? "Settings › Privacy chooses which windows are private." : nil)
            return
        }
        var detail: [String] = []
        let apps = card.windows.map(\.app)
        detail.append(apps.prefix(3).joined(separator: ", ") + (apps.count > 3 ? " and \(apps.count - 3) more" : ""))
        if card.privateLeftOut > 0 { detail.append("\(card.privateLeftOut) private left out") }
        let hasText = card.windows.contains { $0.text != nil }
        let hasPictures = card.windows.contains { $0.imagePath != nil }
        var action: (title: String, run: () -> Void)?
        if !hasPictures {
            detail.append("text only")
            action = ("Allow pictures", { Permissions.openScreenRecordingSettings() })
        } else if !hasText && !Permissions.accessibility {
            detail.append("pictures only")
            action = ("Allow text", { Permissions.openAccessibilitySettings() })
        } else {
            let dir = folder(of: card)
            action = ("Show files", { NSWorkspace.shared.activateFileViewerSelecting([dir]) })
        }
        Toast.shared.show("Stage copied: \(n) window\(n == 1 ? "" : "s")", detail: detail.joined(separator: " · "),
                          action: action, duration: 5)
    }

    // MARK: Files and clipboard

    static var root: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("StageOne/Stageshots", isDirectory: true)
    }

    /// Markdown and one picture on a single pasteboard item: most chat boxes read only the first item.
    static func putOnClipboard(markdown: String, png: Data?) {
        let item = NSPasteboardItem()
        item.setString(markdown, forType: .string)
        if let png { item.setData(png, forType: .png) }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects([item])
        PasteShelfService.shared.skipOwnCopy()
    }

    static func write(_ image: CGImage, to url: URL, type: UTType) -> Bool {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else { return false }
        let options = type == .jpeg ? [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary : nil
        CGImageDestinationAddImage(dest, image, options)
        return CGImageDestinationFinalize(dest)
    }

    /// All window pictures on one white sheet.
    static func sheet(_ images: [CGImage]) -> CGImage? {
        guard !images.isEmpty else { return nil }
        let layout = SheetLayout.layout(for: images.map { CGSize(width: $0.width, height: $0.height) })
        let w = Int(layout.size.width), h = Int(layout.size.height)
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.interpolationQuality = .high
        for (img, f) in zip(images, layout.frames) {
            // The layout is top-left; Core Graphics draws from the bottom.
            ctx.draw(img, in: CGRect(x: f.minX, y: CGFloat(h) - f.maxY, width: f.width, height: f.height))
        }
        return ctx.makeImage()
    }

    static func prune() {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: root.path) else { return }
        let folders: [(name: String, date: Date)] = names.compactMap { name in
            let url = root.appendingPathComponent(name)
            guard let date = (try? fm.attributesOfItem(atPath: url.path))?[.creationDate] as? Date else { return nil }
            return (name, date)
        }
        for name in StageshotStore.prune(folders, now: Date()) {
            try? fm.removeItem(at: root.appendingPathComponent(name))
        }
    }
}
