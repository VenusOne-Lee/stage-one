import AppKit
import StageOneCore
import WindowKit

/// SO-022, SO-156: the one owner of window drags. It watches the mouse, tells a real move from a
/// resize or an app moving its own window, and carries out what the drop means: into a strip
/// group, snapped to an edge, or left there and kept out of the strip's lane.
@MainActor
final class DragToGroup {
    static let shared = DragToGroup()

    private var installed = false
    private var monitors: [Any] = []
    private var escape: Any?
    /// Where the button went down, and every window's frame at that moment.
    private var press: (point: CGPoint, frames: [CGWindowID: CGRect])?
    private var drag: WindowDrag?
    private var native = NativeTiling(sides: false, top: false)
    private var model: StripModel { StripManager.shared.model }

    func install() {
        guard !installed else { return }
        installed = true
        StageController.shared.onWindowEvent.append { e in
            if case .moved(let id) = e { DragToGroup.shared.windowMoved(id) }
        }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown, handler: { _ in
            MainActor.assumeIsolated { DragToGroup.shared.pressed() }
        }) { monitors.append(m) }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDragged, handler: { _ in
            MainActor.assumeIsolated { DragToGroup.shared.update() }
        }) { monitors.append(m) }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseUp, handler: { _ in
            MainActor.assumeIsolated { DragToGroup.shared.released() }
        }) { monitors.append(m) }
    }

    func uninstall() {
        monitors.forEach { NSEvent.removeMonitor($0) }
        monitors.removeAll()
        installed = false
        press = nil
        finish()
    }

    /// The pointer in top-left global space.
    static var pointer: CGPoint {
        let p = NSEvent.mouseLocation
        return CGPoint(x: p.x, y: Displays.primaryHeight - p.y)
    }

    private func pressed() {
        finish()
        SpringLoader.shared.reset()
        let c = StageController.shared
        // Mid-animation frames say nothing about where a window belongs.
        guard !c.isSwitching else { press = nil; return }
        let windows = c.inventory.windows.filter { !c.parking.isParked($0.id) }
        press = (Self.pointer, Dictionary(windows.map { ($0.id, $0.frame) }, uniquingKeysWith: { a, _ in a }))
    }

    private func windowMoved(_ id: CGWindowID) {
        let c = StageController.shared
        guard installed, drag == nil, let press, let start = press.frames[id],
              NSEvent.pressedMouseButtons & 1 != 0, !c.isSwitching,
              let w = c.inventory[id], !c.parking.isParked(id) else { return }
        switch WindowDrag.motion(from: start, to: w.frame, grab: press.point, pointer: Self.pointer) {
        case .still, .unrelated:
            return
        case .resize:
            self.press = nil  // nothing in this press is a drag any more
        case .move:
            native = AppleTiling.current()
            drag = WindowDrag(windowID: id, start: start, homeZone: zone(at: press.point))
            model.dragging = true
            escape = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { e in
                let code = e.keyCode
                MainActor.assumeIsolated { if code == 53 { DragToGroup.shared.cancel() } }
            }
            update()
        }
    }

    private func update() {
        guard var d = drag, !d.cancelled, let w = StageController.shared.inventory[d.windowID] else { return }
        let target = stripTarget()
        var tile: UUID?
        if case .group(let id) = target { tile = id }
        if model.dropTarget != tile { model.dropTarget = tile }
        if model.dropOnNew != (target == .newGroup) { model.dropOnNew = target == .newGroup }

        let p = Self.pointer
        let snap = d.armed(self.zone(at: p))
        drag = d
        if target == nil, let snap, let area = Self.layout(at: p)?.usableFrame {
            SnapService.shared.offer(snap, in: area, for: w)
        } else {
            SnapService.shared.withdraw()
        }
    }

    private func stripTarget() -> StripTarget? {
        guard !StripManager.shared.hidden, let panel = StripManager.shared.panelFrame else { return nil }
        let p = NSEvent.mouseLocation
        guard panel.contains(p) else { return nil }
        // Panel-local, top-left origin (SwiftUI's global space inside the hosting view).
        let local = CGPoint(x: p.x - panel.minX, y: panel.maxY - p.y)
        return StripHit.target(at: local, tiles: model.tileFrames, newSlot: model.newSlotFrame)
    }

    private static func layout(at p: CGPoint) -> ScreenLayout? {
        ScreenLayouts.layout(containing: CGRect(origin: p, size: CGSize(width: 1, height: 1)))
    }

    private func zone(at p: CGPoint) -> SnapZone? {
        guard SnapService.shared.enabled, let layout = Self.layout(at: p) else { return nil }
        return SnapZone.zone(for: p, in: layout, displays: NSScreen.screens.map(Displays.frame(of:)), native: native)
    }

    /// Escape: the window stays in the user's hand, but letting go won't move it to a group or snap it.
    private func cancel() {
        guard drag != nil else { return }
        drag?.cancelled = true
        clearOffers()
    }

    private func released() {
        press = nil
        update()
        guard let d = drag else { return }
        let target = d.cancelled ? nil : stripTarget()
        let offer = SnapService.shared.offered
        finish()
        let c = StageController.shared
        guard let w = c.inventory[d.windowID], !c.parking.isParked(w.id) else { return }
        LaneGuardService.shared.userMoved(w.id)
        let end = w.liveFrame() ?? w.frame
        switch d.drop(end: end, target: target, snap: offer?.zone) {
        case .nothing:
            break
        case .strip(let target):
            move(w, to: target, returningTo: d.start)
        case .snap(let zone):
            if let offer { SnapService.shared.snap(w, to: zone, in: offer.area, from: d.start.size, afterDrag: true) }
        case .settle:
            if d.cancelled || !SnapService.shared.restoreSize(of: w, from: d.start.size, at: end, pointer: Self.pointer) {
                LaneGuardService.shared.check(w.id)
            }
        }
    }

    private func move(_ w: TrackedWindow, to target: StripTarget, returningTo start: CGRect) {
        let c = StageController.shared
        let id = w.id
        let fromGroup = c.desk.group(containing: id)?.id
        let destination: UUID
        var created: UUID?
        switch target {
        case .group(let g):
            c.move(window: id, to: g)
            destination = g
        case .newGroup:
            destination = c.newGroup(with: id)
            created = destination
        }
        // It comes back where the drag started, not where it hovered over the strip.
        c.parking.setSavedFrame(id, start)
        LayoutService.arrangeActive()
        let name = c.desk.groups.first { $0.id == destination }?.name ?? "group"
        Toast.shared.show("Moved “\(w.title.isEmpty ? w.snapshot.appName : w.title)” to \(name)", action: (title: "Undo", run: {
            let c = StageController.shared
            guard let fromGroup else { return }
            c.move(window: id, to: fromGroup)
            if let created, c.desk.groups.first(where: { $0.id == created })?.windowIDs.isEmpty == true {
                c.mutateDesk { $0.remove(created) }
            }
            LayoutService.arrangeActive()
        }))
    }

    private func finish() {
        drag = nil
        if let escape { NSEvent.removeMonitor(escape) }
        escape = nil
        clearOffers()
    }

    private func clearOffers() {
        if model.dragging { model.dragging = false }
        if model.dropTarget != nil { model.dropTarget = nil }
        if model.dropOnNew { model.dropOnNew = false }
        SnapService.shared.withdraw()
    }
}

/// Reads macOS's own drag-to-edge tiling settings, so only one of the two shows a ghost.
enum AppleTiling {
    static func current() -> NativeTiling {
        let domain = "com.apple.WindowManager" as CFString
        CFPreferencesAppSynchronize(domain)
        // On unless switched off: the keys only exist once the user has changed them.
        func on(_ key: String) -> Bool {
            (CFPreferencesCopyAppValue(key as CFString, domain) as? NSNumber)?.boolValue ?? true
        }
        return NativeTiling(sides: on("EnableTilingByEdgeDrag"), top: on("EnableTopTilingByEdgeDrag"))
    }
}
