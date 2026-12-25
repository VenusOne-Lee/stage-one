import AppKit
import StageOneCore
import WindowKit

/// The hub: owns the desk (groups), the window engine and the strip, and performs
/// every desk change. UI and commands call into this; nothing else moves windows.
@MainActor
final class StageController: ObservableObject {
    static let shared = StageController()

    let inventory = WindowInventory()
    let parking = Parking()
    let mover = WindowMover.shared
    private let focus = FocusTracker()
    let thumbnails = Thumbnails()
    let prefs = Preferences.shared

    @Published private(set) var desk = Desk()
    /// Bumped whenever window data the strip shows changes.
    @Published private(set) var revision = 0
    private var switching = false
    /// Counts switches, so only the newest one ends `switching`.
    private var switchCount = 0
    /// The window that last had focus in each group.
    private var lastFocused: [UUID: CGWindowID] = [:]
    private var screenToken: NSObjectProtocol?
    private var thumbTimer: Timer?
    private var started = false
    /// Hooks other features register (lane guard, edited flag, rewind, rules...).
    var onWindowEvent: [(WindowEvent) -> Void] = []
    var onDeskChange: [() -> Void] = []

    /// SO-014: per-Space groups. The desks of Spaces not showing, and the Space `desk` belongs to.
    private var spaceDesks = SpaceDesks()
    private var spaceKey: String?

    private init() {
        if let data = prefs.savedDesk, let saved = try? IPC.decode(Desk.self, data) { desk = saved }
        if let data = prefs.savedSpaceDesks, let saved = try? IPC.decode(SpaceDesks.self, data) { spaceDesks = saved }
        spaceKey = prefs.savedSpaceKey
    }

    // MARK: Lifecycle

    func start() {
        guard !started, Permissions.accessibility else { return }
        started = true
        inventory.onChange = nil  // set below, once the desk is ready for this login's windows
        inventory.onEvent = { [weak self] e in self?.handle(e) }
        inventory.floatingBundleIDs = Uncooperative.floating(prefs.appExceptions)
        focus.onFocus = { [weak self] id, byUser in self?.focused(id, byUser: byUser) }
        focus.start()
        // Losing or gaining a display can push parked windows back into view.
        screenToken = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.screensChanged() }
        }
        inventory.start()
        parking.reconcile(with: inventory)
        let newLogin = !SessionRestore.sameLogin
        let stale = newLogin || desk.groups.isEmpty || desk.groups.allSatisfy({ $0.windowIDs.allSatisfy { !inventory.aliveIDs.contains($0) } })
        if newLogin { spaceDesks = SpaceDesks(); spaceKey = nil }
        if stale {
            desk = Desk()
            if !SessionRestore.shared.begin() { importWindowsByApp() }
        } else {
            desk.dropEmptyGroups()
            SessionRestore.shared.resume()
        }
        inventory.onChange = { [weak self] in
            SessionRestore.shared.windowsChanged()
            self?.inventoryChanged()
        }
        inventoryChanged()
        enforceStage()
        thumbTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.captureOnStage() }
        }
        thumbTimer?.tolerance = 0.5
        captureAll()
        Features.start()
    }

    private func screensChanged() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.started else { return }
                self.inventory.rescan()
                self.enforceStage()
            }
        }
    }

    /// Puts every window back where the user can see it (Quit and Pause).
    func stop() {
        Features.stop()
        thumbTimer?.invalidate()
        focus.stop()
        if let screenToken { NotificationCenter.default.removeObserver(screenToken) }
        screenToken = nil
        parking.unparkAll(in: inventory)
        inventory.stop()
        started = false
    }

    var isRunning: Bool { started }

    // MARK: Desk changes

    func mutateDesk(_ change: (inout Desk) -> Void) {
        change(&desk)
        deskChanged()
    }

    private func deskChanged() {
        if let data = try? IPC.encode(desk) { prefs.savedDesk = data }
        if prefs.spacesMode == .perSpace {
            if let data = try? IPC.encode(spaceDesks) { prefs.savedSpaceDesks = data }
            prefs.savedSpaceKey = spaceKey
        }
        revision &+= 1
        onDeskChange.forEach { $0() }
    }

    private func inventoryChanged() {
        focus.checkHolder()
        defer { showStrays() }
        let perSpace = prefs.spacesMode == .perSpace && Spaces.isAvailable
        let newSpace = perSpace && followSpace()
        var ids = inventory.windows.map(\.id)
        if perSpace, let key = spaceKey, let sid = UInt64(key) {
            // AX can list windows from other Spaces; only this Space's windows join its desk.
            ids = ids.filter { Spaces.spaces(of: $0)?.contains(sid) ?? true }
            spaceDesks.release(Set(ids))
            spaceDesks.prune(alive: inventory.aliveIDs)
        }
        // Full screen windows join a group too, so the strip can show them (with a badge).
        let full = inventory.fullscreen.keys.filter { !(perSpace && spaceDesks.contains($0)) }
        let before = desk
        var apps: [CGWindowID: String] = [:], names: [String: String] = [:]
        for w in inventory.windows + Array(inventory.fullscreen.values) {
            apps[w.id] = w.bundleID
            names[w.bundleID] = w.snapshot.appName
        }
        // A new window from the app the user is in gets that app's stage (its group, or a new one);
        // anything else joins the stage. While switching or restoring, everything joins the stage.
        let restoring = SceneRestore.lastRestoreAt.map { Date().timeIntervalSince($0) < 8 } ?? false
        let front = isSwitching || restoring ? nil : NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let ownStage = desk.sync(liveWindowIDs: ids + full, aliveIDs: inventory.aliveIDs,
                                 apps: apps, names: names, frontApp: front)
        if let ownStage, !newSpace {
            // The new window is in front of its group.
            lastFocused[ownStage] = desk.groups.first { $0.id == ownStage }?.windowIDs.first
            deskChanged()
            switchTo(ownStage)
            return
        }
        if newSpace && before.groups.isEmpty {
            importWindowsByApp(only: Set(ids))
        } else if desk != before || newSpace {
            deskChanged()
            if newSpace { enforceStage() }
        } else {
            revision &+= 1
        }
    }

    // MARK: Spaces (SO-014)

    /// Per-Space mode: when another Space shows, store this desk and bring out that Space's.
    /// Full screen Spaces keep the desk that was showing. Returns true if the Space changed.
    private func followSpace() -> Bool {
        guard let sid = Spaces.active(), !Spaces.isFullscreen(sid) else { return false }
        let key = String(sid)
        guard key != spaceKey else { return false }
        guard spaceKey != nil else { spaceKey = key; return false }  // the desk already is this Space's
        desk = spaceDesks.switchSpace(current: desk, from: spaceKey, to: key)
        spaceKey = key
        return true
    }

    /// Settings changed between one set of groups and one per Space.
    func spacesModeChanged() {
        guard started else { return }
        if prefs.spacesMode == .perSpace {
            guard let sid = Spaces.active() else { return }
            spaceDesks = SpaceDesks()
            spaceKey = String(sid)
            desk = spaceDesks.split(desk, current: String(sid)) { id in
                // A window's Space, ignoring full screen ones (those stay with this desk).
                guard let spaces = Spaces.spaces(of: id), !spaces.contains(sid),
                      let other = spaces.first(where: { !Spaces.isFullscreen($0) }) else { return nil }
                return String(other)
            }
        } else {
            desk = spaceDesks.merge(into: desk)
            spaceKey = nil
            prefs.savedSpaceDesks = nil
            prefs.savedSpaceKey = nil
        }
        deskChanged()
        enforceStage()
    }

    /// True when a group holds a window in native full screen.
    func hasFullscreen(_ group: StageGroup) -> Bool {
        group.windowIDs.contains { inventory.isFullscreen($0) }
    }

    /// SO-003: one group per app, at most 8; extra apps join the last group.
    func importWindowsByApp(maxGroups: Int = 8, only: Set<CGWindowID>? = nil) {
        var order: [String] = []
        var byApp: [String: [CGWindowID]] = [:]
        var names: [String: String] = [:]
        for w in inventory.windows where only?.contains(w.id) ?? true {
            if byApp[w.bundleID] == nil { order.append(w.bundleID) }
            byApp[w.bundleID, default: []].append(w.id)
            names[w.bundleID] = w.snapshot.appName
        }
        var d = Desk()
        for (i, b) in order.enumerated() {
            if i < maxGroups {
                d.addGroup(named: names[b] ?? b, windowIDs: byApp[b] ?? [])
            } else if let last = d.groups.indices.last {
                d.groups[last].windowIDs += byApp[b] ?? []
                d.groups[last].name = "More"
            }
        }
        if d.groups.isEmpty { d.addGroup(named: "Desk") }
        // The front-most window's group goes on stage.
        if let front = inventory.windows.first(where: { only?.contains($0.id) ?? true }),
           let g = d.group(containing: front.id) { d.activeID = g.id }
        desk = d
        deskChanged()
        enforceStage()
    }

    /// "Start fresh": everything in one group.
    func importAsOneGroup() {
        var d = Desk()
        d.addGroup(named: "Desk", windowIDs: inventory.windows.map(\.id))
        desk = d
        deskChanged()
        enforceStage()
    }

    /// Makes reality match the desk: active group's windows unparked, all others parked.
    func enforceStage() {
        guard started else { return }
        showStrays()
        let activeIDs = Set(desk.active?.windowIDs ?? [])
        let grouped = Set(desk.groups.flatMap(\.windowIDs))
        // Windows outside this desk (another Space's, in per-Space mode) are left alone.
        let away = inventory.windows.filter { grouped.contains($0.id) && !activeIDs.contains($0.id) }
        for w in away { parking.hold(w) }
        capture(away.map(\.id).filter { !parking.isParked($0) })
        parking.park(away)
        focusStageIfHidden()
    }

    /// Nothing on stage may sit in a parking corner: apps reopen windows where they last were,
    /// and open new ones next to the front one, even when that was parked.
    private func showStrays() {
        guard started else { return }
        let stage = (desk.active?.windowIDs ?? []).compactMap { inventory[$0] }
        if stage.contains(where: { !parking.isParked($0.id) && Parking.looksParked($0.frame) }) {
            parking.reconcile(with: inventory)
        }
        for w in stage { parking.unpark(w) }
    }

    // MARK: Switching (SO-020)

    /// Swaps a group onto the stage with the switch motion.
    func switchTo(_ groupID: UUID, animated: Bool = true) {
        guard started, groupID != desk.activeID, let target = desk.groups.first(where: { $0.id == groupID }) else {
            raiseActive()
            return
        }
        rememberStacking()
        beginSwitch()
        let outgoing = (desk.active?.windowIDs ?? []).compactMap { inventory[$0] }
        capture(outgoing.map(\.id))
        // Work out every frame first: layouts look at the frames parked windows return to.
        let incoming = target.windowIDs.compactMap { id -> (window: TrackedWindow, frame: CGRect)? in
            guard let w = inventory[id], let saved = parking.savedFrame(id) else { return nil }
            return (w, layoutFrame?(id, target) ?? saved)
        }
        desk.activeID = groupID

        let edge = prefs.stripEdge
        let glide: (CGRect) -> CGPoint = { final in
            guard let screen = Displays.screen(for: final) else { return final.origin }
            return SwitchMotion.start(for: final, from: edge, on: Displays.frame(of: screen))
        }
        let motion = animated && incoming.count <= SwitchMotion.maxWindows
        parking.park(outgoing) {
            for (w, frame) in incoming.reversed() {
                parking.unpark(w, to: frame, glide: motion ? glide : nil)
            }
        }
        raiseActive()
        deskChanged()
    }

    /// Features hold off while windows move, and for a moment after, because the move events
    /// arrive late.
    private func beginSwitch() {
        switching = true
        switchCount += 1
        let count = switchCount
        DispatchQueue.main.asyncAfter(deadline: .now() + SwitchMotion.duration + 0.25) { [weak self] in
            MainActor.assumeIsolated {
                if let self, self.switchCount == count { self.switching = false }
            }
        }
    }

    /// Stores the stage's real stacking order. Skipped right after a switch, when the desk
    /// already has it and windows may still be on their way up.
    private func rememberStacking() {
        guard !switching, let id = desk.activeID else { return }
        desk.restack(id, frontToBack: WindowOrder.frontToBack())
    }

    /// SO-025: add a group's windows to the current stage instead of swapping.
    func addToStage(_ groupID: UUID) {
        guard started, let activeID = desk.activeID, groupID != activeID,
              let g = desk.groups.first(where: { $0.id == groupID }) else { return }
        rememberStacking()
        for id in g.windowIDs {
            if let w = inventory[id] { parking.unpark(w) }
        }
        if let front = g.windowIDs.first(where: { inventory[$0] != nil }) { lastFocused[activeID] = front }
        mutateDesk { d in
            for id in g.windowIDs.reversed() { d.move(windowID: id, to: activeID) }
            d.remove(groupID, mergingInto: activeID)
        }
        if desk.active?.layout != .free { LayoutService.arrangeActive() }
        raiseActive()
    }

    func switchTo(index: Int) {
        guard desk.groups.indices.contains(index) else { return }
        switchTo(desk.groups[index].id)
    }

    /// Brings the on-stage windows to the front in their stacking order, and gives focus to the
    /// one that had it last.
    func raiseActive() {
        guard started else { return }
        let ids = desk.active?.windowIDs ?? []
        let ws = ids.compactMap { inventory[$0] }
        guard let front = stageFront else {
            // A group that only holds a full screen window: show it, which moves to its Space.
            if let f = ids.compactMap({ inventory.fullscreen[$0] }).first {
                focus.willFocus()
                AX.raise(f.element)
                f.app?.activate()
            } else {
                focusStageIfHidden()
            }
            return
        }
        // An app can have windows in several groups. Its front one here becomes its main window,
        // so ⌘-Tab and links go to it instead of a parked one.
        var frontOfApp: [pid_t: CGWindowID] = [:]
        for w in ws where frontOfApp[w.pid] == nil { frontOfApp[w.pid] = w.id }
        for w in ws.reversed() where w.id != front.id {
            if frontOfApp[w.pid] == w.id, w.pid != front.pid { AX.setBool(w.element, kAXMainAttribute, true) }
            AX.raise(w.element)
        }
        giveFocus(to: front)
    }

    /// The window on stage that should have focus.
    private var stageFront: TrackedWindow? {
        guard let g = desk.active else { return nil }
        if let id = lastFocused[g.id], g.windowIDs.contains(id), let w = inventory[id] { return w }
        return g.windowIDs.lazy.compactMap { self.inventory[$0] }.first
    }

    private func giveFocus(to w: TrackedWindow) {
        focus.willFocus()
        AX.setBool(w.element, kAXMainAttribute, true)
        AX.raise(w.element)
        w.app?.activate()
        // macOS may ignore a background app's activation request. Ask through Accessibility if
        // the app that was in front still is.
        let pid = w.pid, id = w.id
        let before = NSWorkspace.shared.frontmostApplication?.processIdentifier
        guard before != pid else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.started, self.stageFront?.id == id,
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == before else { return }
                self.focus.willFocus()
                AX.setBool(AXUIElementCreateApplication(pid), kAXFrontmostAttribute, true)
            }
        }
    }

    /// Typing must never go to a parked window. With an empty stage, focus goes to the Finder's
    /// desktop, unless that would bring a Finder window along.
    private func focusStageIfHidden() {
        guard let id = focus.windowID, parking.isParked(id) else { return }
        if let front = stageFront {
            giveFocus(to: front)
        } else if !inventory.windows.contains(where: { $0.bundleID == "com.apple.finder" }) {
            focus.willFocus()
            NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first?.activate()
        }
    }

    /// Hook for layouts (SO-040): the frame a window should take in its group's layout.
    var layoutFrame: ((CGWindowID, StageGroup) -> CGRect?)?

    // MARK: Group editing (SO-022, SO-023)

    func move(window id: CGWindowID, to groupID: UUID) {
        guard desk.group(containing: id)?.id != groupID else { return }
        mutateDesk { $0.move(windowID: id, to: groupID) }
        guard let w = inventory[id] else { return }
        if groupID != desk.activeID {
            capture([id])
            parking.park(w)
            focusStageIfHidden()
        } else if parking.isParked(id) {
            parking.unpark(w)
            AX.raise(w.element)
        }
    }

    @discardableResult
    func newGroup(with id: CGWindowID?) -> UUID {
        let name = id.flatMap { inventory[$0]?.snapshot.appName } ?? "New group"
        var gid = UUID()
        mutateDesk { d in
            let g = d.addGroup(named: name, windowIDs: id.map { [$0] } ?? [])
            gid = g.id
        }
        if let id, let w = inventory[id], gid != desk.activeID {
            capture([id])
            parking.park(w)
            focusStageIfHidden()
        }
        return gid
    }

    func rename(_ groupID: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        mutateDesk { $0.rename(groupID, to: trimmed) }
    }

    func setColor(_ groupID: UUID, _ hex: String) {
        mutateDesk { d in if let i = d.groups.firstIndex(where: { $0.id == groupID }) { d.groups[i].color = hex } }
    }

    /// Close group: its windows join the stage (no window is closed). Closing the group on stage
    /// brings out its neighbour. The last group stays.
    func closeGroup(_ groupID: UUID) {
        guard desk.groups.count > 1, desk.groups.contains(where: { $0.id == groupID }) else { return }
        rememberStacking()
        mutateDesk { $0.close(groupID) }
        lastFocused[groupID] = nil
        enforceStage()
        if desk.active?.layout != .free { LayoutService.arrangeActive() }
        raiseActive()
    }

    func reorder(from: Int, to: Int) { mutateDesk { $0.reorder(from: from, to: to) } }

    /// Assigns a group to a display; its windows are reflowed there when it next comes on stage.
    func moveGroup(_ groupID: UUID, toDisplay displayID: String) {
        guard let g = desk.groups.first(where: { $0.id == groupID }),
              let screen = Displays.screen(withID: displayID),
              let target = ScreenLayouts.current(for: screen) else { return }
        for id in g.windowIDs {
            guard let w = inventory[id] else { continue }
            let current = parking.savedFrame(id) ?? w.frame
            let source = ScreenLayouts.layout(containing: current)?.usableFrame ?? target.usableFrame
            let moved = Reflow.remap(current, from: source, to: target.usableFrame)
            if parking.isParked(id) { parking.setSavedFrame(id, moved) } else { mover.setFrame(w, moved) }
        }
        mutateDesk { d in if let i = d.groups.firstIndex(where: { $0.id == groupID }) { d.groups[i].displayID = displayID } }
    }

    // MARK: Events

    private func handle(_ e: WindowEvent) {
        switch e {
        case .focused:
            focus.changed()
        case .destroyed(let id):
            focus.lost(window: id)
        case .appTerminated(let pid):
            focus.lost(pid: pid)
            parking.reconcile(with: inventory)
        case .appLaunched:
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.started else { return }
                    self.parking.reconcile(with: self.inventory)
                    self.enforceStage()
                }
            }
        default:
            break
        }
        onWindowEvent.forEach { $0(e) }
    }

    /// Clicking a parked app's Dock icon or ⌘-tabbing to it brings its group on stage. When macOS
    /// moved focus there by itself, because a window closed or an app quit, focus comes back.
    private func focused(_ id: CGWindowID, byUser: Bool) {
        guard let g = desk.group(containing: id) else { return }
        if g.id == desk.activeID {
            lastFocused[g.id] = id
        } else if parking.isParked(id) {
            if byUser, !SessionRestore.shared.ignoresFocus {
                lastFocused[g.id] = id
                switchTo(g.id)
            } else {
                focusStageIfHidden()
            }
        }
    }

    /// True while a group switch is animating; the lane guard ignores moves then.
    var isSwitching: Bool { switching || mover.isAnimating }

    // MARK: Thumbnails

    private func capture(_ ids: [CGWindowID]) {
        guard prefs.livePreviews else { return }
        thumbnails.capture(ids)
    }

    private func captureOnStage() {
        guard started, !prefs.paused else { return }  // SO-130: no refresh while paused
        capture(desk.active?.windowIDs ?? [])
    }

    func captureAll() { capture(inventory.windows.map(\.id)) }

    // MARK: Lookups for UI

    /// Windows to preview for a group, full screen ones included (they're never moved).
    func windows(of group: StageGroup) -> [TrackedWindow] {
        group.windowIDs.compactMap { inventory[$0] ?? inventory.fullscreen[$0] }
    }

    /// App names in a group, for the strip's search (SO-024).
    func appNames(of group: StageGroup) -> [String] {
        Array(Set(windows(of: group).map(\.snapshot.appName)))
    }

    func appIcons(of group: StageGroup, limit: Int = 2) -> [NSImage] {
        var seen = Set<pid_t>(), icons: [NSImage] = []
        for w in windows(of: group) where !seen.contains(w.pid) {
            seen.insert(w.pid)
            if let icon = w.app?.icon { icons.append(icon) }
            if icons.count == limit { break }
        }
        return icons
    }
}
