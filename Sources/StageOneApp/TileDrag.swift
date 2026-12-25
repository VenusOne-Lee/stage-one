import AppKit
import SwiftUI
import UniformTypeIdentifiers
import StageOneCore
import WindowKit

extension View {
    /// SO-156: everything a strip tile does with drags. Dragging the tile reorders the strip or adds
    /// its windows to the stage; holding a file or text over it brings its stage forward.
    @MainActor
    func tileDragAndDrop(_ group: StageGroup, model: StripModel, controller: StageController) -> some View {
        onDrag {
            TileDrag.shared.begin(group.id)
            return NSItemProvider(object: group.id.uuidString as NSString)
        }
        .onDrop(of: TileDrop.types, delegate: TileDrop(group: group.id, model: model, controller: controller))
    }
}

struct TileDrop: DropDelegate {
    static let types: [UTType] = [.text, .fileURL, .url, .image, .item, .data]

    let group: UUID
    let model: StripModel
    let controller: StageController

    private var reorder: ReorderDrop { ReorderDrop(target: group, model: model, controller: controller) }

    func validateDrop(info: DropInfo) -> Bool { true }

    func dropEntered(info: DropInfo) {
        if model.reordering != nil { reorder.dropEntered(info: info) } else { SpringLoader.shared.hover(group) }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        if model.reordering != nil { return reorder.dropUpdated(info: info) }
        SpringLoader.shared.hover(group)
        return DropProposal(operation: .cancel)  // the tile itself doesn't take files
    }

    func dropExited(info: DropInfo) { SpringLoader.shared.leave(group) }

    func performDrop(info: DropInfo) -> Bool {
        SpringLoader.shared.leave(group)
        return model.reordering != nil && reorder.performDrop(info: info)
    }
}

/// Brings a stage forward when a drag is held over its tile. The drag stays live, so the file
/// can then be dropped into a window of that stage.
@MainActor
final class SpringLoader {
    static let shared = SpringLoader()
    private var spring = SpringLoad()
    private var target: UUID?
    private var work: DispatchWorkItem?

    func hover(_ group: UUID) {
        guard target != group, spring.canArm(at: NSEvent.mouseLocation) else { return }
        work?.cancel()
        target = group
        StripManager.shared.model.dropTarget = group
        let w = DispatchWorkItem { MainActor.assumeIsolated { SpringLoader.shared.fire(group) } }
        work = w
        DispatchQueue.main.asyncAfter(deadline: .now() + SpringLoad.dwell, execute: w)
    }

    func leave(_ group: UUID) {
        guard target == group else { return }
        work?.cancel()
        work = nil
        target = nil
        if StripManager.shared.model.dropTarget == group { StripManager.shared.model.dropTarget = nil }
    }

    /// A new press starts a new drag.
    func reset() {
        if let target { leave(target) }
        spring = SpringLoad()
    }

    private func fire(_ group: UUID) {
        guard target == group else { return }
        leave(group)
        guard NSEvent.pressedMouseButtons & 1 != 0 else { return }
        spring.sprung(at: NSEvent.mouseLocation)
        StageController.shared.switchTo(group)
    }
}

/// A tile on its way out of the strip. While it's dragged, a clear panel over the stage
/// takes the drop and adds the group's windows to the stage.
@MainActor
final class TileDrag {
    static let shared = TileDrag()
    private var panel: NSPanel?
    private var timer: Timer?
    private var ticksSinceRelease = 0

    func begin(_ group: UUID) {
        StripManager.shared.model.reordering = group
        guard let usable = StripManager.shared.screenLayout?.usableFrame else { return }
        let p = panel ?? makePanel()
        panel = p
        p.setFrame(CoordinateSpace.flip(usable, primaryHeight: Displays.primaryHeight), display: true)
        p.orderFrontRegardless()
        ticksSinceRelease = 0
        timer?.invalidate()
        // SwiftUI doesn't say when a drag ends outside its views, so watch the button.
        let t = Timer(timeInterval: 0.1, repeats: true) { _ in
            MainActor.assumeIsolated { TileDrag.shared.tick() }
        }
        timer = t
        RunLoop.main.add(t, forMode: .common)
    }

    private func tick() {
        guard NSEvent.pressedMouseButtons & 1 == 0 else { ticksSinceRelease = 0; return }
        ticksSinceRelease += 1
        // The drop itself arrives just after the button comes up.
        if ticksSinceRelease >= 3 { end() }
    }

    fileprivate func drop() -> Bool {
        guard let group = StripManager.shared.model.reordering else { return false }
        end()
        StageController.shared.addToStage(group)
        LayoutService.arrangeActive()
        return true
    }

    private func end() {
        timer?.invalidate()
        timer = nil
        panel?.orderOut(nil)
        StripManager.shared.model.reordering = nil
    }

    private func makePanel() -> NSPanel {
        let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        // Above the windows, below the strip, which it can share space with in "Can overlap" mode.
        p.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue - 1)
        p.hidesOnDeactivate = false
        p.isOpaque = false
        // Fully clear windows let drags through to the windows below.
        p.backgroundColor = NSColor.white.withAlphaComponent(0.01)
        p.ignoresMouseEvents = false
        p.hasShadow = false
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        p.contentView = StageDropView(frame: .zero)
        return p
    }
}

private final class StageDropView: NSView {
    private let ghost = NSHostingView(rootView: SnapGhost())

    override init(frame: NSRect) {
        super.init(frame: frame)
        ghost.frame = bounds
        ghost.autoresizingMask = [.width, .height]
        ghost.isHidden = true
        addSubview(ghost)
        registerForDraggedTypes([.string])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard StripManager.shared.model.reordering != nil else { return [] }
        ghost.isHidden = false
        return sender.draggingSourceOperationMask.contains(.move) ? .move : .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { ghost.isHidden = true }

    override func draggingEnded(_ sender: NSDraggingInfo) { ghost.isHidden = true }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        ghost.isHidden = true
        return TileDrag.shared.drop()
    }
}
