import AppKit
import SwiftUI
import StageOneCore
import WindowKit

/// SO-040: per-stage layouts (Free, Halves, Main + side, Thirds, Grid) with an 8px gap
/// inside the usable area. Each group remembers its layout.
@MainActor
enum LayoutService {
    private static var installed = false
    /// Which window sits in which slot, by group.
    private static var slots: [UUID: [CGWindowID]] = [:]
    private static var pending: DispatchWorkItem?

    static func install() {
        guard !installed else { return }
        installed = true
        // Groups coming on stage take their layout's frames.
        StageController.shared.layoutFrame = { id, group in
            frames(for: group)[id]
        }
        StageController.shared.onWindowEvent.append { e in
            switch e {
            case .created(let id): LayoutService.windowOpened(id)
            case .destroyed(let id): LayoutService.windowClosed(id)
            default: break
            }
        }
        LayoutBar.shared.install()
    }

    /// SO-043: a new window on stage slots into the stage's layout; on a Free stage it
    /// cascades from the front window. Waits a moment so the app has placed it first.
    static func windowOpened(_ id: CGWindowID) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            MainActor.assumeIsolated {
                let c = StageController.shared
                guard installed, c.isRunning,
                      SceneRestore.lastRestoreAt.map({ Date().timeIntervalSince($0) > 8 }) ?? true,
                      let w = c.inventory[id], !c.parking.isParked(id),
                      let g = c.desk.active, g.windowIDs.contains(id) else { return }
                if g.layout != .free {
                    rearrange(after: 0)
                    return
                }
                guard !c.isSwitching, let area = usableArea(for: g) else { return }
                let front = g.windowIDs.first { $0 != id && c.inventory[$0] != nil && !c.parking.isParked($0) }
                    .flatMap { c.inventory[$0]?.frame }
                // Only step a window the app opened on top of another one, or outside the stage.
                let covered = front.map { abs($0.minX - w.frame.minX) < 12 && abs($0.minY - w.frame.minY) < 12 } ?? false
                guard covered || !area.contains(w.frame) else { return }
                c.mover.animate(w, to: Cascade.frame(for: w.frame.size, after: front, in: area), duration: 0.3)
            }
        }
    }

    /// The windows left on a stage with a layout take up the room, in the same order.
    private static func windowClosed(_ id: CGWindowID) {
        guard installed, let g = StageController.shared.desk.active, g.layout != .free,
              slots[g.id]?.contains(id) == true else { return }
        rearrange(after: 0.3)
    }

    /// Arranges the stage once, after a burst of windows opening or closing and any switch.
    private static func rearrange(after delay: TimeInterval, learning: Bool = true) {
        pending?.cancel()
        let work = DispatchWorkItem {
            MainActor.assumeIsolated {
                let c = StageController.shared
                guard installed, c.isRunning else { return }
                if c.isSwitching || NSEvent.pressedMouseButtons & 1 != 0 {
                    rearrange(after: 0.2, learning: learning)
                } else {
                    arrange(animated: true, learning: learning)
                }
            }
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    static func uninstall() {
        installed = false
        pending?.cancel()
        LayoutBar.shared.uninstall()
        installed = false
    }

    /// The usable area a group lives in: its display, or the display holding its front window.
    static func usableArea(for group: StageGroup) -> CGRect? {
        let c = StageController.shared
        if let id = group.displayID, let screen = Displays.screen(withID: id) {
            return ScreenLayouts.current(for: screen)?.usableFrame
        }
        let front = group.windowIDs.first.flatMap { c.parking.savedFrame($0) ?? c.inventory[$0]?.frame }
        return (front.flatMap { ScreenLayouts.layout(containing: $0) } ?? ScreenLayouts.current())?.usableFrame
    }

    /// Target frames for every window of a group under its layout (empty for Free).
    static func frames(for group: StageGroup) -> [CGWindowID: CGRect] {
        let c = StageController.shared
        guard group.layout != .free, let area = usableArea(for: group) else { return [:] }
        let ids = LayoutSlots.order(slots[group.id] ?? [], windows: group.windowIDs.filter { c.inventory[$0] != nil })
        slots[group.id] = ids
        let mins = ids.map { c.inventory[$0]?.learnedMinSize ?? .zero }
        guard let rects = LayoutEngine.frames(for: group.layout, count: ids.count, in: area, minSizes: mins) else { return [:] }
        return Dictionary(uniqueKeysWithValues: zip(ids, rects))
    }

    /// Sets the active group's layout and arranges its windows (animated 450ms).
    static func apply(_ kind: LayoutKind) {
        let c = StageController.shared
        guard let gid = c.desk.activeID else { return }
        c.mutateDesk { d in if let i = d.groups.firstIndex(where: { $0.id == gid }) { d.groups[i].layout = kind } }
        slots = slots.filter { id, _ in id != gid && c.desk.groups.contains { $0.id == id } }  // the front window goes first again
        arrangeActive()
        Toast.shared.show("Layout: \(kind.title)", duration: 1.6)
    }

    static func arrangeActive(animated: Bool = true) { arrange(animated: animated, learning: true) }

    /// With `learning`, a window that turns out to be bigger than its slot gets one more
    /// arrangement that makes room for it.
    private static func arrange(animated: Bool, learning: Bool) {
        let c = StageController.shared
        guard c.isRunning, let g = c.desk.active else { return }
        for (id, frame) in frames(for: g) {
            guard let w = c.inventory[id], !c.parking.isParked(id) else { continue }
            if animated {
                c.mover.animate(w, to: frame, duration: 0.45) { got in
                    if learning { makeRoom(for: got, in: frame) }
                }
            } else {
                let got = c.mover.setFrame(w, frame)
                if learning { makeRoom(for: got, in: frame) }
            }
        }
    }

    private static func makeRoom(for got: CGRect, in slot: CGRect) {
        if got.width > slot.width + 1 || got.height > slot.height + 1 { rearrange(after: 0.1, learning: false) }
    }
}

/// The layout bar that slides down when the pointer reaches the top of the stage area.
@MainActor
final class LayoutBar {
    static let shared = LayoutBar()
    private var panel: NSPanel?
    private var monitor: Any?
    private var hideWork: DispatchWorkItem?
    private let model = LayoutBarModel()

    func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { _ in
            MainActor.assumeIsolated { LayoutBar.shared.pointerMoved() }
        }
    }

    func uninstall() {
        if let m = monitor { NSEvent.removeMonitor(m) }
        monitor = nil
        panel?.orderOut(nil)
    }

    private func pointerMoved() {
        guard let screen = NSScreen.screens.first, let layout = ScreenLayouts.current(for: screen) else { return }
        let p = NSEvent.mouseLocation
        let top = CGPoint(x: p.x, y: Displays.primaryHeight - p.y) // top-left space
        let u = layout.usableFrame
        let inTrigger = top.y >= u.minY - 2 && top.y <= u.minY + 4 && top.x > u.minX + u.width * 0.25 && top.x < u.maxX - u.width * 0.25
        if inTrigger {
            show(in: u)
        } else if let panel, panel.isVisible, !panel.frame.insetBy(dx: -20, dy: -20).contains(p) {
            scheduleHide()
        }
    }

    private func show(in usable: CGRect) {
        hideWork?.cancel()
        model.current = StageController.shared.desk.active?.layout ?? .free
        let p = panel ?? makePanel()
        panel = p
        let size = CGSize(width: 360, height: 52)
        let topLeft = CGRect(x: usable.midX - size.width / 2, y: usable.minY + 6, width: size.width, height: size.height)
        p.setFrame(CoordinateSpace.flip(topLeft, primaryHeight: Displays.primaryHeight), display: true)
        if !p.isVisible {
            p.alphaValue = 0
            p.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                p.animator().alphaValue = 1
            }
        }
    }

    private func scheduleHide() {
        guard hideWork == nil || hideWork!.isCancelled else { return }
        let work = DispatchWorkItem {
            MainActor.assumeIsolated {
                LayoutBar.shared.panel?.orderOut(nil)
                LayoutBar.shared.hideWork = nil
            }
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    private func makePanel() -> NSPanel {
        let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isFloatingPanel = true
        p.level = .statusBar
        p.hidesOnDeactivate = false
        p.isOpaque = false
        p.backgroundColor = .clear
        p.appearance = NSAppearance(named: .aqua)
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        p.contentView = NSHostingView(rootView: LayoutBarView(model: model))
        return p
    }
}

@MainActor
final class LayoutBarModel: ObservableObject {
    @Published var current: LayoutKind = .free
}

struct LayoutBarView: View {
    @ObservedObject var model: LayoutBarModel

    var body: some View {
        HStack(spacing: 4) {
            ForEach(LayoutKind.allCases, id: \.self) { kind in
                Button {
                    model.current = kind
                    LayoutService.apply(kind)
                } label: {
                    VStack(spacing: 2) {
                        LayoutGlyph(kind: kind, active: model.current == kind).frame(width: 30, height: 20)
                        Text(kind.title).font(.system(size: 9, weight: .medium))
                            .foregroundStyle(model.current == kind ? Theme.spot : Theme.ink2)
                    }
                    .padding(.horizontal, 6).padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 8).fill(model.current == kind ? Theme.spotSoft : .clear))
                }
                .buttonStyle(.plain)
                .help(kind.title)
            }
        }
        .padding(6)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.regularMaterial))
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.glass))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Theme.line))
        .environment(\.colorScheme, .light)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Tiny schematic of a layout.
struct LayoutGlyph: View {
    let kind: LayoutKind
    let active: Bool

    var body: some View {
        GeometryReader { geo in
            let area = CGRect(origin: .zero, size: geo.size)
            let rects = LayoutEngine.frames(for: kind, count: kind == .grid ? 4 : (kind == .thirds ? 3 : (kind == .focus ? 3 : 2)), in: area, gap: 2)
                ?? [area.insetBy(dx: 5, dy: 3), area.insetBy(dx: 2, dy: 6).offsetBy(dx: 4, dy: 3)]
            ZStack(alignment: .topLeading) {
                ForEach(Array(rects.enumerated()), id: \.offset) { _, r in
                    RoundedRectangle(cornerRadius: 2)
                        .fill(active ? Theme.spot : Theme.ink3.opacity(0.6))
                        .frame(width: r.width, height: r.height)
                        .offset(x: r.minX, y: r.minY)
                }
            }
        }
    }
}
