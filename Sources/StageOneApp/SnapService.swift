import AppKit
import SwiftUI
import StageOneCore
import WindowKit

/// SO-041: dragging a window to the left or right edge of the usable area shows an orange
/// ghost and snaps to that half on release; the top edge fills the area. `DragToGroup` decides
/// when; this draws the ghost, moves the window and remembers the size it had before.
@MainActor
final class SnapService {
    static let shared = SnapService()
    private(set) var enabled = false
    /// The zone a drop would snap to now.
    private(set) var offered: (zone: SnapZone, area: CGRect)?
    private var offeredFrame: CGRect?
    private var memory = SnapMemory()
    private var ghost: NSPanel?

    func install() { enabled = true }

    func uninstall() {
        enabled = false
        withdraw()
    }

    func offer(_ zone: SnapZone, in area: CGRect, for w: TrackedWindow) {
        let frame = zone.frame(in: area, minSize: w.learnedMinSize)
        if frame != offeredFrame { showGhost(frame) }
        offered = (zone, area)
        offeredFrame = frame
    }

    func withdraw() {
        guard offered != nil else { return }
        offered = nil
        offeredFrame = nil
        ghost?.orderOut(nil)
    }

    /// `size` is the size to give back when the window is dragged away again.
    func snap(_ w: TrackedWindow, to zone: SnapZone, in area: CGRect, from size: CGSize, afterDrag: Bool = false) {
        let frame = zone.frame(in: area, minSize: w.learnedMinSize)
        memory.keepOnly(StageController.shared.inventory.aliveIDs)
        memory.snapped(w.id, from: size, to: frame.size)
        let id = w.id
        // After a drag, let the app finish its own part first.
        DispatchQueue.main.asyncAfter(deadline: .now() + (afterDrag ? 0.05 : 0)) {
            MainActor.assumeIsolated {
                let c = StageController.shared
                guard let w = c.inventory[id], !c.parking.isParked(id) else { return }
                c.mover.animate(w, to: frame, duration: 0.25) { got in
                    SnapService.shared.memory.settled(id, at: got.size)
                }
            }
        }
    }

    /// Gives a snapped window its old size back where it was dropped. False if it wasn't snapped.
    func restoreSize(of w: TrackedWindow, from snapped: CGSize, at end: CGRect, pointer: CGPoint) -> Bool {
        // macOS may already have resized it, by tiling it or by untiling it.
        guard let size = memory.original(w.id, now: snapped), memory.original(w.id, now: end.size) != nil else { return false }
        var frame = SnapMemory.restored(end, to: size, pointer: pointer)
        if let layout = ScreenLayouts.layout(containing: frame) {
            frame = LaneGuard.correction(for: frame, in: layout, minSize: w.learnedMinSize) ?? frame
        }
        StageController.shared.mover.animate(w, to: frame, duration: 0.2)
        return true
    }

    private func showGhost(_ topLeftFrame: CGRect) {
        let g = ghost ?? makeGhost()
        ghost = g
        let target = CoordinateSpace.flip(topLeftFrame, primaryHeight: Displays.primaryHeight)
        if g.isVisible {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.15
                g.animator().setFrame(target, display: true)
            }
        } else {
            g.setFrame(target, display: true)
            g.alphaValue = 0
            g.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.15
                g.animator().alphaValue = 1
            }
        }
    }

    private func makeGhost() -> NSPanel {
        let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.level = .floating
        p.isOpaque = false
        p.backgroundColor = .clear
        p.ignoresMouseEvents = true
        p.hasShadow = false
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        p.contentView = NSHostingView(rootView: SnapGhost())
        return p
    }
}

struct SnapGhost: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(Theme.spot.opacity(0.16))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Theme.spot.opacity(0.7), lineWidth: 2))
            .padding(2)
    }
}
