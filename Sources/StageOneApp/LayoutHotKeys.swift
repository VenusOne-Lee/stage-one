import AppKit
import ApplicationServices
import Combine
import StageOneCore
import WindowKit

/// SO-042: the shortcuts that can be changed one by one in Settings › Shortcuts: window
/// layouts, the command bar, Meeting mode, Stageshot, the paste shelf and (SO-155) moving between groups.
@MainActor
final class LayoutHotKeys {
    static let shared = LayoutHotKeys()
    private var ids: [UInt32] = []
    /// SO-155: for "Last group". Kept while paused.
    private var history = StageHistory()
    private var deskWatch: AnyCancellable?

    func install() {
        uninstall()
        HotKeys.shared.refreshSystemShortcuts()
        for entry in Preferences.shared.shortcutPlan.active {
            guard case .action(let action) = entry.owner else { continue }
            if action == .pasteShelf, !Preferences.shared.pasteShelf { continue }
            if let id = HotKeys.shared.register(entry.shortcut, action: { LayoutHotKeys.perform(action) }) { ids.append(id) }
        }
        deskWatch = StageController.shared.$desk.map(\.activeID).removeDuplicates().sink { [weak self] id in
            if let id { self?.history.visit(id) }
        }
    }

    func uninstall() {
        ids.forEach { HotKeys.shared.unregister($0) }
        ids.removeAll()
        deskWatch = nil
    }

    /// Registers everything again after a change in Settings.
    static func refresh() {
        guard StageController.shared.isRunning else { return }
        GroupHotKeys.shared.install()
        SaveSceneHotKey.install()
        shared.install()
    }

    /// While a shortcut is recorded: hotkeys would fire instead of reaching the recorder.
    static func suspend() {
        GroupHotKeys.shared.uninstall()
        SaveSceneHotKey.uninstall()
        shared.uninstall()
    }

    static func perform(_ action: LayoutShortcut) {
        let c = StageController.shared
        switch action {
        case .commandBar: Panels.shared.show(.commandBar)
        case .meetingMode: MeetingMode.shared.toggle()
        case .stageshot: Task { await StageshotService.shared.copyStage() }
        case .pasteShelf: PasteShelfService.shared.show()
        case .leftHalf: place(.leftHalf)
        case .rightHalf: place(.rightHalf)
        case .fill: place(.fill)
        case .grid:
            guard c.isRunning else { return }
            LayoutService.apply(.grid)
        case .nextGroup: go(to: c.desk.neighbour(1))
        case .previousGroup: go(to: c.desk.neighbour(-1))
        case .lastGroup: go(to: shared.history.last(in: c.desk) ?? c.desk.neighbour(1))
        case .moveToNewGroup: moveFocusedWindow(toGroup: nil)
        case .cycleWindows: cycleWindows()
        case .groupApps: Panels.shared.show(.groupApps)
        }
    }

    private static func place(_ zone: SnapZone) {
        let c = StageController.shared
        guard c.isRunning, let id = AX.focusedWindowID(), let w = c.inventory[id], !c.parking.isParked(id),
              let area = ScreenLayouts.layout(containing: w.frame)?.usableFrame else { return }
        SnapService.shared.snap(w, to: zone, in: area, from: w.frame.size)
    }

    // MARK: Groups and windows (SO-155)

    private static func go(to group: UUID?) {
        guard let group else { return }
        StageController.shared.switchTo(group)
    }

    /// Moves the focused window to group 1 to 9, or to a new group for nil. The stage stays,
    /// unless that was its last window: then it follows, so typing never goes to a hidden window.
    static func moveFocusedWindow(toGroup number: Int?) {
        let c = StageController.shared
        // Mid-switch, parking would remember a frame from the middle of the animation.
        guard c.isRunning, !c.isSwitching, let id = AX.focusedWindowID(), c.inventory[id] != nil, !c.parking.isParked(id),
              let stage = c.desk.active, stage.windowIDs.contains(id) else { return }
        // `inventory.windows` is front to back, so this is the window right behind.
        let behind = c.inventory.windows.first {
            $0.id != id && stage.windowIDs.contains($0.id) && !c.parking.isParked($0.id)
        }
        let target: UUID
        if let number {
            guard c.desk.groups.indices.contains(number - 1) else {
                Toast.shared.show("There is no group \(number)", duration: 1.6)
                return
            }
            target = c.desk.groups[number - 1].id
            guard target != stage.id else { return }
            c.move(window: id, to: target)
        } else {
            guard behind != nil else {
                Toast.shared.show("This window already has its own group", duration: 1.6)
                return
            }
            target = c.newGroup(with: id)
        }
        if let behind { focus(behind) } else { c.switchTo(target) }
        if let name = c.desk.groups.first(where: { $0.id == target })?.name {
            Toast.shared.show("Moved to \(name)", duration: 1.6)
        }
    }

    /// ⌘` only reaches the front app's windows; this reaches every window on stage.
    private static func cycleWindows() {
        let c = StageController.shared
        guard c.isRunning, let stage = c.desk.active else { return }
        let ids = stage.windowIDs.filter { c.inventory[$0] != nil && !c.parking.isParked($0) }
        guard let next = WindowCycle.next(in: ids, after: AX.focusedWindowID()), let w = c.inventory[next] else { return }
        focus(w)
    }

    private static func focus(_ w: TrackedWindow) {
        // Raising alone leaves the app's previous window as the one that gets the keys.
        AX.setBool(w.element, kAXMainAttribute, true)
        AX.raise(w.element)
        w.app?.activate()
    }
}

extension Preferences {
    /// The modifier that switches groups with 1 to 9, nil when turned off.
    var groupKeys: DigitModifier? { groupHotkeysEnabled ? groupHotkeyModifier : nil }

    var shortcutPlan: ShortcutPlan {
        ShortcutPlan(overrides: layoutShortcuts, groupKeys: groupKeys, moveKeys: moveHotkeyModifier)
    }

    /// "⌥3" for group 3, nil when no shortcut reaches it.
    func groupKeyHint(_ number: Int) -> String? {
        guard let groupKeys, (1...9).contains(number) else { return nil }
        return "\(groupKeys.display)\(number)"
    }
}
