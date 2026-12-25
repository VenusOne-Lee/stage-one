import AppKit
import StageOneCore
import SwiftUI
import WindowKit

/// SO-145: keeps what is copied on each stage and shows it with ⌥⌘V. Off until turned on in
/// Settings › Shortcuts, because it has to read the clipboard. Clips stay in memory, and
/// passwords, private apps and private windows are skipped.
@MainActor
final class PasteShelfService {
    static let shared = PasteShelfService()

    enum Access { case allowed, asks, denied }

    /// macOS can ask before every clipboard read, or refuse. Reading in the background would
    /// then put up an alert at each copy, so the shelf waits until the app is allowed.
    static var access: Access {
        if #available(macOS 15.4, *) {
            switch NSPasteboard.general.accessBehavior {
            case .ask: return .asks
            case .alwaysDeny: return .denied
            default: return .allowed
            }
        }
        return .allowed
    }

    private struct Front {
        var pid: pid_t
        var bundleID: String
        var app: String
        var stage: UUID?
    }

    private(set) var shelf = PasteShelf()
    private var timer: Timer?
    private var activation: (any NSObjectProtocol)?
    private var lastChange = 0
    private var lastPrune = Date()
    /// Every app in front since the last look, oldest first.
    private var seen: [Front] = []
    private var panel: CommandBarPanel?

    func install() {
        uninstall()
        guard Preferences.shared.pasteShelf else { shelf = PasteShelf(); return }
        // What was copied before stays out: nobody knows where it came from.
        lastChange = NSPasteboard.general.changeCount
        seen = [front()].compactMap { $0 }
        activation = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    let s = PasteShelfService.shared
                    if let f = s.front() { s.seen.append(f) }
                }
            }
        // There is no notification for the clipboard; the change count is a cheap thing to read.
        let t = Timer(timeInterval: 0.5, repeats: true) { _ in
            MainActor.assumeIsolated { PasteShelfService.shared.look() }
        }
        t.tolerance = 0.1
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func uninstall() {
        timer?.invalidate()
        timer = nil
        if let activation { NSWorkspace.shared.notificationCenter.removeObserver(activation) }
        activation = nil
        seen = []
    }

    /// Call after Stage One itself wrote the clipboard: that isn't something the user copied.
    func skipOwnCopy() { lastChange = NSPasteboard.general.changeCount }

    // MARK: Recording

    private func front() -> Front? {
        guard let a = NSWorkspace.shared.frontmostApplication else { return nil }
        let id = a.bundleIdentifier ?? ""
        return Front(pid: a.processIdentifier, bundleID: id, app: a.localizedName ?? id, stage: StageController.shared.desk.activeID)
    }

    private func look() {
        let now = Date()
        if now.timeIntervalSince(lastPrune) > 600 { shelf.prune(now: now); lastPrune = now }
        let current = front()
        // Stage One comes to the front for its own panels; nothing is copied there.
        let fronts = (seen + [current].compactMap { $0 }).filter { $0.bundleID != Bundle.main.bundleIdentifier }
        seen = [current].compactMap { $0 }
        let change = NSPasteboard.general.changeCount
        guard change != lastChange else { return }
        lastChange = change
        guard let source = fronts.first, let stage = source.stage else { return }
        let sources = fronts.map { ClipPolicy.Source(bundleID: $0.bundleID, titles: titles(of: $0.pid)) }
        let window = titles(of: source.pid)
        // Some apps write the clipboard in steps; give the "this is a password" marker time to land.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            MainActor.assumeIsolated {
                PasteShelfService.shared.record(change: change, stage: stage, app: source.app,
                                                window: window.count == 1 ? window[0] : "", sources: sources, date: now)
            }
        }
    }

    /// The focused window's title, or all of the app's when another app is in front by now.
    private func titles(of pid: pid_t) -> [String] {
        let inventory = StageController.shared.inventory
        if let id = AX.focusedWindowID(), let w = inventory[id] ?? inventory.fullscreen[id], w.pid == pid { return [w.title] }
        return (inventory.windows + Array(inventory.fullscreen.values)).filter { $0.pid == pid }.map(\.title)
    }

    private func record(change: Int, stage: UUID, app: String, window: String, sources: [ClipPolicy.Source], date: Date) {
        let pb = NSPasteboard.general
        guard timer != nil, pb.changeCount == change, Self.access == .allowed,
              ClipPolicy.allows(types: (pb.types ?? []).map(\.rawValue), sources: sources, privateList: Preferences.shared.privateList)
        else { return }
        var items: [[String: Data]] = []
        for item in pb.pasteboardItems ?? [] {
            var kept: [String: Data] = [:]
            for type in Clip.keptTypes where item.types.contains(NSPasteboard.PasteboardType(type)) {
                if type == Clip.tiffType, kept[Clip.pngType] != nil { continue }  // the same picture, far bigger
                if let data = item.data(forType: NSPasteboard.PasteboardType(type)) { kept[type] = data }
            }
            if !kept.isEmpty { items.append(kept) }
        }
        shelf.add(Clip(stage: stage, app: app, window: window, date: date, items: items))
    }

    // MARK: Showing and pasting

    func show() {
        if let p = panel, p.isVisible { p.close(); return }
        guard Preferences.shared.pasteShelf else {
            Toast.shared.show("The paste shelf is off", detail: "It keeps what you copy on each stage.",
                              action: ("Open Settings", { SettingsWindow.shared.show(tab: .shortcuts) }))
            return
        }
        guard let stage = StageController.shared.desk.active else { return }
        let target = NSWorkspace.shared.frontmostApplication
        let id = stage.id
        let model = PasteShelfModel(stage: stage.name, clips: shelf.clips(on: id, now: Date()))
        let p = CommandBarPanel {
            PasteShelfView(model: model, paste: { clip in
                PasteShelfService.shared.panel?.close()
                PasteShelfService.shared.paste(clip, into: target)
            }, clear: {
                PasteShelfService.shared.shelf.clear(stage: id)
                model.clips = []
            }, close: { PasteShelfService.shared.panel?.close() })
        }
        panel = p
        p.present()
    }

    private func paste(_ clip: Clip, into target: NSRunningApplication?) {
        let items = clip.items.map { data in
            let item = NSPasteboardItem()
            for (type, d) in data { item.setData(d, forType: NSPasteboard.PasteboardType(type)) }
            return item
        }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects(items)
        skipOwnCopy()
        Task {
            target?.activate()
            for _ in 0..<20 {
                try? await Task.sleep(for: .milliseconds(50))
                if let target, NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier {
                    try? await Task.sleep(for: .milliseconds(50))  // its window gets the keys back
                    Self.pressPaste()
                    return
                }
            }
            Toast.shared.show("Copied", detail: "Press ⌘V to paste it.", duration: 2)
        }
    }

    /// Presses ⌘V. Key 9 is V on every common layout except Dvorak.
    private static func pressPaste() {
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: down)
            e?.flags = .maskCommand
            e?.post(tap: .cghidEventTap)
        }
    }
}

@MainActor
final class PasteShelfModel: ObservableObject {
    let stage: String
    @Published var clips: [Clip]
    @Published var selection = 0
    @Published var query = "" { didSet { if query != oldValue { selection = 0 } } }

    init(stage: String, clips: [Clip]) { self.stage = stage; self.clips = clips }

    var rows: [Clip] { PasteShelf.filter(clips, query: query) }
    var selected: Clip? { let r = rows; return r.indices.contains(selection) ? r[selection] : nil }
    func move(_ delta: Int) { selection = Palette.move(selection, by: delta, count: rows.count) }
}

struct PasteShelfView: View {
    @ObservedObject var model: PasteShelfModel
    var paste: (Clip) -> Void
    var clear: () -> Void
    var close: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        let rows = model.rows
        VStack(spacing: 0) {
            TextField("Paste something you copied on \(model.stage)…", text: $model.query)
                .textFieldStyle(.plain)
                .font(.system(size: 18))
                .foregroundStyle(Theme.ink)
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
                .focused($focused)
                .onSubmit { if let clip = model.selected { paste(clip) } }
                .onKeyPress(.downArrow) { model.move(1); return .handled }
                .onKeyPress(.upArrow) { model.move(-1); return .handled }
                .onExitCommand(perform: close)
            Rectangle().fill(Theme.line).frame(height: 1)
            if rows.isEmpty {
                Text(empty).font(.system(size: 13.5)).foregroundStyle(Theme.ink3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 18).padding(.vertical, 14)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(Array(rows.enumerated()), id: \.element.id) { i, clip in
                                row(clip, on: i == model.selection)
                                    .id(i)
                                    .contentShape(Rectangle())
                                    .onTapGesture { paste(clip) }
                                    .onHover { if $0 { model.selection = i } }
                            }
                        }
                        .padding(6)
                    }
                    .frame(maxHeight: 300)
                    .onChange(of: model.selection) { proxy.scrollTo(model.selection) }
                }
                Rectangle().fill(Theme.line).frame(height: 1)
                HStack {
                    Text("Kept in memory for 24 hours").font(.system(size: 11.5)).foregroundStyle(Theme.ink3)
                    Spacer()
                    Button("Clear this stage", action: clear)
                        .buttonStyle(.plain).font(.system(size: 11.5, weight: .medium)).foregroundStyle(Theme.ink2)
                }
                .padding(.horizontal, 18).padding(.vertical, 9)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { focused = true }
    }

    private var empty: String {
        if !model.clips.isEmpty { return "No match" }
        switch PasteShelfService.access {
        case .allowed: return "Nothing copied on this stage yet"
        case .asks, .denied: return "Allow Stage One in System Settings › Privacy & Security › Paste from Other Apps"
        }
    }

    private func row(_ clip: Clip, on: Bool) -> some View {
        HStack(spacing: 10) {
            Text((clip.kind?.rawValue ?? "").uppercased())
                .font(.system(size: 10.5, weight: .medium))
                .kerning(0.6)
                .opacity(0.55)
                .frame(width: 60, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(clip.preview).font(.system(size: 13.5)).lineLimit(1)
                Text(clip.window.isEmpty ? clip.app : "\(clip.app) · \(clip.window)")
                    .font(.system(size: 11.5)).opacity(0.6).lineLimit(1)
            }
            Spacer(minLength: 8)
            Text(clip.date.formatted(.relative(presentation: .named))).font(Theme.mono).opacity(0.6).lineLimit(1)
        }
        .foregroundStyle(on ? Color.white : Theme.ink)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(on ? Theme.ink : Color.clear))
    }
}
