import AppKit
import SwiftUI
import StageOneCore
import WindowKit

/// SO-080: the command bar (⌃Space by default, changeable in Settings › Shortcuts).
/// Fuzzy search across groups, scenes, layouts, rewind points, rules and every window
/// title, plus the text inside windows on every stage (SO-143). ↑ ↓ move, Enter runs, Esc or clicking away closes.
@MainActor
enum CommandBar {
    private static var panel: CommandBarPanel?
    private static var model: CommandBarModel?

    static func show() {
        if let p = panel, p.isVisible { p.close(); return }   // the hotkey toggles
        let m = CommandBarModel(items: items())
        let p = CommandBarPanel {
            CommandBarView(model: m, run: { item in
                CommandBar.panel?.close()
                CommandBar.run(item.action)
            }, close: { CommandBar.panel?.close() })
        }
        p.onClose = { m.stop() }
        panel = p
        p.present()
        m.readWindows()
    }

    /// Everything the bar can do right now, in the prototype's order.
    static func items(now: Date = Date()) -> [PaletteItem] {
        let c = StageController.shared
        var out: [PaletteItem] = []
        let groups = c.desk.groups
        for (i, g) in groups.enumerated() {
            out.append(PaletteItem(.group, g.name, hint: Preferences.shared.groupKeyHint(i + 1) ?? "", action: .switchGroup(g.id)))
        }
        out.append(PaletteItem(.group, "Group apps…", hint: LayoutShortcut.groupApps.shortcut(in: Preferences.shared.layoutShortcuts).display,
                               action: .groupApps))
        let store = SceneStore.shared
        store.reload()
        for s in store.scenes {
            out.append(PaletteItem(.scene, "Restore \(s.name)", action: .restoreScene(s.name)))
        }
        out.append(PaletteItem(.scene, "Save this desk as a scene", hint: "⌘⇧S", action: .saveScene))
        for kind in [LayoutKind.halves, .focus, .thirds, .grid, .free] {
            out.append(PaletteItem(.arrange, "Arrange: \(kind.title)", action: .arrange(kind)))
        }
        out.append(PaletteItem(.time, "Rewind your desk", action: .openRewind))
        let rewind = RewindStore.shared
        rewind.reload()
        for snap in rewind.snapshots.suffix(8).reversed() {
            out.append(PaletteItem(.time, Palette.rewindTitle(snap.date, now: now),
                                   hint: snap.date.formatted(.relative(presentation: .named)), action: .rewind(snap.date)))
        }
        let meeting = LayoutShortcut.meetingMode.shortcut(in: Preferences.shared.layoutShortcuts).display
        out.append(PaletteItem(.share, MeetingMode.shared.on ? "Turn Meeting mode off" : "Turn Meeting mode on",
                               hint: meeting, action: .toggleMeetingMode))
        out.append(PaletteItem(.rules, "Edit rules", action: .openRules))
        for s in store.scenes {
            guard let r = s.rule, r.enabled else { continue }
            let when = RuleTrigger(rawValue: r.type)?.title ?? r.type
            out.append(PaletteItem(.rules, "\(when): \(s.name)", action: .openRules))
        }
        for g in groups {
            for id in g.windowIDs {
                guard let w = c.inventory[id] ?? c.inventory.fullscreen[id] else { continue }
                let title = w.title.isEmpty ? (w.app?.localizedName ?? "Window") : w.title
                out.append(PaletteItem(.window, title, hint: g.name, action: .focusWindow(id)))
            }
        }
        return out
    }

    static func run(_ action: PaletteItem.Action) {
        let c = StageController.shared
        switch action {
        case .switchGroup(let id):
            guard c.isRunning else { return }
            c.switchTo(id)
        case .restoreScene(let name):
            SceneStore.shared.reload()
            if let s = SceneStore.shared.scenes.first(where: { $0.name == name }) { SceneRestore.restore(s) }
        case .saveScene:
            Panels.shared.show(.saveScene)
        case .arrange(let kind):
            LayoutService.apply(kind)
        case .openRewind:
            Panels.shared.show(.rewind)
        case .rewind(let date):
            let store = RewindStore.shared
            if let snap = store.snapshots.first(where: { $0.date == date }), let scene = store.load(snap) {
                store.go(to: scene, at: date)
            }
        case .groupApps:
            Panels.shared.show(.groupApps)
        case .openRules:
            Panels.shared.show(.rules)
        case .toggleMeetingMode:
            MeetingMode.shared.toggle()
        case .focusWindow(let id):
            guard c.isRunning else { return }
            if let g = c.desk.groups.first(where: { $0.windowIDs.contains(id) }), g.id != c.desk.activeID {
                c.switchTo(g.id)
            }
            // Raise after the switch has unparked it.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                MainActor.assumeIsolated {
                    guard let w = StageController.shared.inventory[id] ?? StageController.shared.inventory.fullscreen[id] else { return }
                    AX.raise(w.element)
                    w.app?.activate()
                }
            }
        }
    }
}

/// What the bar shows. Window text is read each time the bar opens and dropped when it
/// closes: nothing is kept on disk, and nothing is read in the background.
@MainActor
final class CommandBarModel: ObservableObject {
    private let items: [PaletteItem]
    private var windows: [ReadWindow] = []
    private var reading: Task<Void, Never>?
    @Published private(set) var rows: [PaletteItem]
    @Published private(set) var isReading = false
    @Published var selection = 0
    @Published var query = "" {
        didSet {
            guard query != oldValue else { return }
            selection = 0
            refresh()
        }
    }

    init(items: [PaletteItem]) {
        self.items = items
        rows = Palette.filter(items, query: "")
    }

    var selected: PaletteItem? { rows.indices.contains(selection) ? rows[selection] : nil }

    func move(_ delta: Int) { selection = Palette.move(selection, by: delta, count: rows.count) }

    func readWindows() {
        let reads = CommandRouter.readWindows()
        guard !reads.isEmpty else { return }
        isReading = true
        reading = Task { [weak self] in
            for read in reads {
                let window = await read.value
                guard let self, !Task.isCancelled else { return }
                self.windows.append(window)
                if !self.query.isEmpty { self.refresh() }
            }
            self?.isReading = false
        }
    }

    func stop() {
        reading?.cancel()
        reading = nil
        windows = []
        isReading = false
    }

    private func refresh() { rows = Palette.search(items, windows: windows, query: query) }
}

/// A borderless glass bar near the top of the screen that closes when it loses focus.
final class CommandBarPanel: NSPanel, NSWindowDelegate {
    static let width: CGFloat = 600
    var onClose: (() -> Void)?

    init<Content: View>(@ViewBuilder content: () -> Content) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 420),
                   styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView], backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .modalPanel
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        appearance = NSAppearance(named: .aqua)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        delegate = self
        let root = content()
            .frame(width: Self.width)
            .background(VisualEffect().ignoresSafeArea())
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.black.opacity(0.12), lineWidth: 0.5))
            .environment(\.colorScheme, .light)
            // The window keeps its height; the bar grows down from the top and the rest is
            // transparent (and click-through).
            .frame(maxHeight: .infinity, alignment: .top)
        contentView = NSHostingView(rootView: root)
    }

    override var canBecomeKey: Bool { true }

    func present() {
        // Top third of the screen with the mouse, like Spotlight.
        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
        if let f = screen?.visibleFrame {
            setFrameTopLeftPoint(NSPoint(x: f.midX - Self.width / 2, y: f.maxY - f.height * 0.18))
        }
        NSApp.activate()
        makeKeyAndOrderFront(nil)
    }

    func windowDidResignKey(_ notification: Notification) { close() }
    func windowWillClose(_ notification: Notification) { onClose?() }
}

struct CommandBarView: View {
    @ObservedObject var model: CommandBarModel
    var run: (PaletteItem) -> Void
    var close: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            TextField("Switch group, restore a scene, find text…", text: $model.query)
                .textFieldStyle(.plain)
                .font(.system(size: 18))
                .foregroundStyle(Theme.ink)
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
                .focused($focused)
                .onSubmit { if let item = model.selected { run(item) } }
                .onKeyPress(.downArrow) { model.move(1); return .handled }
                .onKeyPress(.upArrow) { model.move(-1); return .handled }
                .onExitCommand(perform: close)
            Rectangle().fill(Theme.line).frame(height: 1)
            if model.rows.isEmpty {
                Text(model.isReading ? "Looking inside windows…" : "No match").font(.system(size: 13.5)).foregroundStyle(Theme.ink3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 18).padding(.vertical, 14)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(Array(model.rows.enumerated()), id: \.offset) { i, item in
                                row(item, on: i == model.selection)
                                    .id(i)
                                    .contentShape(Rectangle())
                                    .onTapGesture { run(item) }
                                    .onHover { if $0 { model.selection = i } }
                            }
                        }
                        .padding(6)
                    }
                    .frame(maxHeight: 340)
                    .onChange(of: model.selection) { proxy.scrollTo(model.selection) }
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { focused = true }
    }

    private func row(_ item: PaletteItem, on: Bool) -> some View {
        HStack(spacing: 10) {
            Text(item.kind.rawValue.uppercased())
                .font(.system(size: 10.5, weight: .medium))
                .kerning(0.6)
                .opacity(0.55)
                .frame(width: 60, alignment: .leading)
            Text(item.title).font(.system(size: 13.5)).lineLimit(1)
            Spacer(minLength: 8)
            if !item.hint.isEmpty {
                Text(item.hint).font(Theme.mono).opacity(0.6).lineLimit(1)
            }
        }
        .foregroundStyle(on ? Color.white : Theme.ink)
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(on ? Theme.ink : Color.clear))
    }
}
