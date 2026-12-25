import AppKit
import SwiftUI
import StageOneCore
import WindowKit

/// Hosts SwiftUI in a panel of an app that is never active: the first click acts at once,
/// and only a text field makes the panel take the keyboard.
final class PanelHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var needsPanelToBecomeKey: Bool { false }
}

/// Borderless, non-activating panel that hosts the strip on one display.
@MainActor
final class StripPanel: NSPanel {
    init(rootView: some View) {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .floating
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        // No .fullScreenAuxiliary: like Stage Manager, the strip stays out of full screen apps.
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        isMovable = false
        animationBehavior = .none
        appearance = NSAppearance(named: .aqua)
        allowsToolTipsWhenApplicationIsInactive = true
        title = "Stage One strip"
        setAccessibilitySubrole(.systemFloatingWindow)
        let host = PanelHostingView(rootView: rootView)
        host.sizingOptions = []
        contentView = host
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func resignKey() {
        super.resignKey()
        StripAutoHide.shared.evaluate()
    }

    /// Press feedback comes from here rather than a gesture, which would hold up clicks and drags.
    override func sendEvent(_ event: NSEvent) {
        let model = StripManager.shared.model
        switch event.type {
        case .leftMouseDown:
            // The second click of a double-click would land on whichever tile moved into place.
            if event.clickCount > 1, let tap = model.lastTap {
                if event.clickCount == 2, tap.onLabel { model.renaming = tap.group }
                return
            }
            model.lastTap = nil
            if !event.modifierFlags.contains(.control) {
                let p = event.locationInWindow
                model.pressed = model.tile(at: CGPoint(x: p.x, y: frame.height - p.y))
            }
        case .leftMouseUp, .leftMouseDragged:
            if model.pressed != nil { model.pressed = nil }
            if event.type == .leftMouseUp, event.clickCount > 1, model.lastTap != nil { return }
        default:
            break
        }
        super.sendEvent(event)
    }

    /// Places the panel over a lane given in top-left global space.
    func place(lane: CGRect) {
        let appKitFrame = CoordinateSpace.flip(lane, primaryHeight: Displays.primaryHeight)
        setFrame(appKitFrame, display: true)
    }
}

/// Owns the strip panels (one on the main display for now) and keeps them placed.
@MainActor
final class StripManager {
    static let shared = StripManager()
    private var panel: StripPanel?
    let model = StripModel()
    private var tokens: [NSObjectProtocol] = []

    func start() {
        guard panel == nil else { return }
        let p = StripPanel(rootView: StripView(model: model, controller: StageController.shared, prefs: Preferences.shared))
        panel = p
        layout()
        if !hidden { p.orderFrontRegardless() }
        tokens.append(NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { StripManager.shared.layout() }
        })
    }

    func stop() {
        panel?.orderOut(nil)
        panel = nil
        tokens.forEach { NotificationCenter.default.removeObserver($0) }
        tokens.removeAll()
    }

    /// The panel's frame in AppKit screen coordinates.
    var panelFrame: CGRect? { panel?.frame }

    func setVisible(_ visible: Bool) {
        if visible { panel?.orderFrontRegardless() } else { panel?.orderOut(nil) }
    }

    /// The strip's screen layout on the main display.
    var screenLayout: ScreenLayout? { ScreenLayouts.current() }

    /// The layout the strip was last placed with.
    private(set) var placed: ScreenLayout?

    func layout() {
        guard let panel, let l = screenLayout else { return }
        placed = l
        model.edge = l.stripEdge
        model.size = l.size
        panel.place(lane: hidden ? StripVisibility.hiddenLane(l.lane, edge: l.stripEdge) : l.lane)
        StripAutoHide.shared.evaluate()
    }

    // MARK: Clicks and the keyboard (SO-157)

    /// Shows a group, or adds it to the stage: a click on its tile, Return in search, or VoiceOver.
    func open(_ group: UUID, add: Bool = false, onLabel: Bool = false) {
        model.lastTap = (group, onLabel && !add)
        releaseKeyboard()
        if add { StageController.shared.addToStage(group) } else { StageController.shared.switchTo(group) }
    }

    /// True while a text field in the strip has the keyboard.
    var isEditing: Bool { panel?.isKeyWindow ?? false }

    func takeKeyboard() { panel?.makeKey() }

    /// Hands the keyboard back to the app in use. Ordering a key panel out is what does that.
    func releaseKeyboard() {
        guard let panel, panel.isKeyWindow else { return }
        panel.makeFirstResponder(nil)
        panel.orderOut(nil)
        if !hidden { panel.orderFrontRegardless() }
    }

    /// SO-032: true while the strip is slid off and faded out.
    private(set) var hidden = false

    /// Slides the strip 40pt toward its edge and fades it (or brings it back).
    /// Once hidden it is ordered out, so clicks reach the windows underneath. Setting
    /// `ignoresMouseEvents` instead would make the empty parts of the lane swallow clicks later.
    func setHidden(_ hide: Bool, animated: Bool) {
        hidden = hide
        guard let panel, let l = placed else { return }
        let lane = hide ? StripVisibility.hiddenLane(l.lane, edge: l.stripEdge) : l.lane
        let frame = CoordinateSpace.flip(lane, primaryHeight: Displays.primaryHeight)
        if !hide { panel.orderFrontRegardless() }
        let motion = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if motion {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = hide ? 0.22 : 0.28
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.2, 1)
                panel.animator().setFrame(frame, display: true)
                panel.animator().alphaValue = hide ? 0 : 1
            }, completionHandler: {
                MainActor.assumeIsolated { StripManager.shared.orderOutIfHidden() }
            })
        } else {
            panel.setFrame(frame, display: true)
            panel.alphaValue = hide ? 0 : 1
            orderOutIfHidden()
        }
    }

    private func orderOutIfHidden() {
        if hidden { panel?.orderOut(nil) }
    }
}

/// Builds `ScreenLayout`s from the current screens and preferences.
@MainActor
enum ScreenLayouts {
    static func current(for screen: NSScreen? = NSScreen.screens.first) -> ScreenLayout? {
        guard let screen else { return nil }
        let prefs = Preferences.shared
        return ScreenLayout(displayID: Displays.stableID(of: screen),
                            frame: Displays.frame(of: screen),
                            visibleFrame: Displays.visibleFrame(of: screen),
                            stripEdge: prefs.stripEdge,
                            dockEdge: Displays.dockEdge,
                            mode: prefs.overlapMode,
                            size: prefs.stripSize)
    }

    static func all() -> [ScreenLayout] { NSScreen.screens.compactMap { current(for: $0) } }

    /// The layout of the display holding `rect`, defaulting to the main display.
    static func layout(containing rect: CGRect) -> ScreenLayout? {
        current(for: Displays.screen(for: rect) ?? NSScreen.screens.first)
    }
}

@MainActor
final class StripModel: ObservableObject {
    @Published var edge: ScreenEdge = .left
    @Published var size: StripSize = .full
    /// Shows ⌥ number badges while Option is held (SO-021).
    @Published var showNumbers = false
    /// SO-024: the strip's search text (shown with more than 8 groups).
    @Published var query = ""
    /// Group currently highlighted as a drop target (SO-022).
    @Published var dropTarget: UUID?
    @Published var dropOnNew = false
    /// A window drag is in progress (shows the "+ New group" slot).
    @Published var dragging = false
    /// The tile under a held mouse button.
    @Published var pressed: UUID?
    /// The group whose name is being edited.
    @Published var renaming: UUID?
    /// The tile the current click opened, for telling a double-click apart.
    var lastTap: (group: UUID, onLabel: Bool)?
    /// Tile frames in panel-local, top-left coordinates, for drop hit-testing.
    var tileFrames: [UUID: CGRect] = [:]
    var newSlotFrame: CGRect?
    /// Group being dragged to reorder the strip.
    var reordering: UUID?

    func tile(at point: CGPoint) -> UUID? { tileFrames.first { $0.value.contains(point) }?.key }
}
