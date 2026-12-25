import AppKit
import StageOneCore
import WindowKit

/// SO-051: restore a scene. Existing windows are matched by identity and moved into their
/// groups and frames; windows that aren't in the scene go to an "Other" group (parked).
/// Nothing is closed. Undoable for 30 seconds.
@MainActor
enum SceneRestore {
    struct Outcome {
        var placed: Int
        var missing: [(group: Int, window: StageScene.Window)]
    }

    /// Hook for SO-052: relaunch apps for windows that weren't found.
    static var relaunchMissing: ((StageScene, [(group: Int, window: StageScene.Window)]) -> Void)?

    private static var undoScene: StageScene?
    private static var undoExpiry: Date?

    /// When a restore last placed or expected a window; new-window placement (SO-043) holds
    /// off for a while after it, because the restore decides where windows go.
    private(set) static var lastRestoreAt: Date?

    static func noteRestoring() { lastRestoreAt = Date() }

    @discardableResult
    static func restore(_ scene: StageScene, undoable: Bool = true, relaunch: Bool = true, quiet: Bool = false,
                        setsCurrent: Bool = true) -> Outcome {
        let c = StageController.shared
        guard c.isRunning else {
            Toast.shared.show("Stage One is paused", detail: "Resume it to restore “\(scene.name)”.")
            return Outcome(placed: 0, missing: [])
        }
        noteRestoring()
        SessionRestore.shared.cancel()
        if undoable {
            undoScene = Scenes.capture(name: "Before restoring \(scene.name)")
            undoExpiry = Date().addingTimeInterval(30)
        }
        let outcome = apply(scene)
        if !quiet {
            var notes: [String] = []
            if !outcome.missing.isEmpty { notes.append("\(outcome.missing.count) window\(outcome.missing.count == 1 ? "" : "s") not open yet") }
            // SO-056: say what happened to windows from displays that aren't connected.
            if folded > 0 {
                let gone = DisplayFold.missing(scene.displays, connected: Set(NSScreen.screens.map(Displays.stableID(of:)))).count
                notes.append("Saved on \(scene.displays.count) displays, \(gone) not connected: \(folded) window\(folded == 1 ? "" : "s") moved here at the same size")
            }
            let detail = notes.isEmpty ? nil : notes.joined(separator: ". ")
            let undo: (title: String, run: () -> Void)? = undoable ? (title: "Undo", run: { SceneRestore.undo() }) : nil
            Toast.shared.show("Restored “\(scene.name)”", detail: detail, action: undo, duration: undoable ? 30 : 4)
        }
        if setsCurrent, !scene.name.hasPrefix("Before restoring") {
            Preferences.shared.currentScene = scene.name
            Preferences.shared.sceneEdited = false
        }
        if relaunch, !outcome.missing.isEmpty { relaunchMissing?(scene, outcome.missing) }
        if !quiet { SceneOptionsService.apply(scene) }
        c.captureAll()
        return outcome
    }

    static func undo() {
        guard let s = undoScene, let exp = undoExpiry, exp > Date(), StageController.shared.isRunning else { return }
        undoScene = nil
        SessionRestore.shared.cancel()
        apply(s)
        Toast.shared.show("Put the desk back", duration: 2)
    }

    /// Windows the last `apply` moved off a display that isn't connected (SO-056).
    private(set) static var folded = 0

    /// The scene's groups, still without windows.
    static func groups(for scene: StageScene) -> [StageGroup] {
        scene.groups.map { g in
            // A group pinned to a display that isn't connected folds onto the others.
            let pinned = g.display.flatMap { Displays.screen(withID: $0) == nil ? nil : $0 }
            return StageGroup(name: g.name, color: g.color, layout: g.layout, displayID: pinned, apps: g.apps)
        }
    }

    /// Core of restore; returns windows that couldn't be matched.
    @discardableResult
    static func apply(_ scene: StageScene) -> Outcome {
        let c = StageController.shared
        folded = 0
        let flat: [(group: Int, window: StageScene.Window)] = scene.groups.enumerated().flatMap { gi, g in g.windows.map { (group: gi, window: $0) } }
        let live = c.inventory.windows.map(\.snapshot)
        let result = IdentityMatcher.match(saved: flat.map(\.window), live: live)

        var desk = Desk(groups: groups(for: scene))
        var targetFrame: [CGWindowID: CGRect] = [:]
        for m in result.matches {
            let (gi, w) = flat[m.savedIndex]
            desk.groups[gi].windowIDs.append(m.windowID)
            targetFrame[m.windowID] = reflowed(w.cgFrame, scene: scene, display: scene.groups[gi].display)
        }
        if !result.unmatchedLive.isEmpty {
            desk.groups.append(StageGroup(name: "Other", color: GroupColor.palette.last ?? "#b9bcc7", windowIDs: result.unmatchedLive))
        }
        let activeIndex = min(max(0, scene.active), max(0, desk.groups.count - 1))
        desk.activeID = desk.groups.indices.contains(activeIndex) ? desk.groups[activeIndex].id : desk.groups.first?.id

        // Apply placement preferences the scene was saved with (first display).
        if let d = scene.displays.first {
            let prefs = Preferences.shared
            if prefs.stripEdge != d.strip { prefs.stripEdge = d.strip }
            if prefs.overlapMode != d.mode { prefs.overlapMode = d.mode }
            if prefs.stripSize != d.size { prefs.stripSize = d.size }
        }

        // Park everything that's off stage at its target frame, place on-stage windows.
        let activeIDs = Set(desk.active?.windowIDs ?? [])
        for w in c.inventory.windows {
            let target = targetFrame[w.id]
            if activeIDs.contains(w.id) {
                if c.parking.isParked(w.id) { c.parking.unpark(w, to: target) }
                else if let target { c.mover.animate(w, to: target, duration: 0.42) }
            } else {
                if !c.parking.isParked(w.id) { c.parking.park(w) }
                if let target { c.parking.setSavedFrame(w.id, target) }
            }
        }
        c.mutateDesk { $0 = desk }
        c.raiseActive()
        let missing = result.unmatchedSaved.map { flat[$0] }
        return Outcome(placed: result.matches.count, missing: missing)
    }

    /// SO-035: map a saved frame from the usable area it was saved in to today's.
    static func reflowed(_ frame: CGRect, scene: StageScene, display: String?) -> CGRect {
        // SO-056: the window's own saved display (its group's, or the one it sat on).
        let own = display.flatMap { id in scene.displays.first { $0.id == id } } ?? DisplayFold.display(of: frame, in: scene.displays)
        if scene.displays.count > 1, let own, Displays.screen(withID: own.id) == nil,
           let main = ScreenLayouts.current()?.usableFrame {
            folded += 1
            let old = own.usable.map { CGRect(array: $0) } ?? CGRect(array: own.frame)
            return DisplayFold.fold(frame, from: old, to: main)
        }
        let saved = own ?? scene.displays.first
        let now = (display.flatMap { Displays.screen(withID: $0) }).flatMap { ScreenLayouts.current(for: $0) }
            ?? ScreenLayouts.layout(containing: frame) ?? ScreenLayouts.current()
        guard let now else { return frame }
        guard let old = saved?.usable.map({ CGRect(array: $0) }) else { return frame.clamped(to: now.usableFrame) }
        return old == now.usableFrame ? frame.clamped(to: now.usableFrame) : Reflow.remap(frame, from: old, to: now.usableFrame)
    }
}

/// "Never lose a desk": the desk autosaves, and after a login (when every saved window id is
/// gone) `SessionRestore` brings the last session back by identity.
@MainActor
enum SessionAutosave {
    static var file: URL { IPC.supportDirectory.appendingPathComponent("last-session.stagescene") }
    /// The session as it was when this run of Stage One first saved over it.
    static var previousFile: URL { IPC.supportDirectory.appendingPathComponent("last-session.previous.stagescene") }

    private static var pending: (work: DispatchWorkItem, due: TimeInterval)?
    private static var hold = AutosaveHold()
    private static var lastWritten: StageScene?
    private static var powerOffToken: NSObjectProtocol?
    private static var hooked = false

    static func install() {
        if powerOffToken == nil {
            powerOffToken = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { SessionAutosave.powerOff() }
            }
        }
        guard !hooked else { return }
        hooked = true
        let c = StageController.shared
        c.onDeskChange.append { SessionAutosave.schedule() }
        c.onWindowEvent.append { e in
            switch e {
            case .moved(let id), .resized(let id):
                SessionRestore.shared.moved(id)
                SessionAutosave.schedule()
            case .titleChanged:
                SessionAutosave.schedule(after: 30)
            case .appLaunched(let pid):
                SessionRestore.shared.appLaunched(pid)
            case .appTerminated:
                hold.appQuit(now: SessionRestore.uptime)
            default:
                break
            }
        }
    }

    /// Quit or pause: saves what's still waiting to be saved. Call before windows are unparked.
    static func uninstall() {
        if pending != nil, hold.remaining(now: SessionRestore.uptime) == 0 { saveNow() }
        pending?.work.cancel()
        pending = nil
        SessionRestore.shared.suspend()
        if let t = powerOffToken { NSWorkspace.shared.notificationCenter.removeObserver(t) }
        powerOffToken = nil
    }

    /// Saves within `delay` seconds. Later calls don't push it back, so steady activity
    /// can't keep the desk from being saved.
    static func schedule(after delay: TimeInterval = 2) {
        let due = SessionRestore.uptime + delay
        if let p = pending, p.due <= due { return }
        pending?.work.cancel()
        let work = DispatchWorkItem { MainActor.assumeIsolated { SessionAutosave.fire() } }
        pending = (work, due)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private static func fire() {
        pending = nil
        let wait = hold.remaining(now: SessionRestore.uptime)
        if wait > 0 { schedule(after: wait) } else if StageController.shared.isSwitching { schedule(after: 1) } else { saveNow() }
    }

    /// Log out, restart or shut down: save now, then leave the file alone while apps close.
    private static func powerOff() {
        let now = SessionRestore.uptime
        if hold.remaining(now: now) == 0 { saveNow() }
        hold.powerOff(now: now)
    }

    private static func saveNow() {
        let c = StageController.shared
        // Mid-switch frames are not where windows live; the last save stands.
        guard c.isRunning, !c.isSwitching, !SessionRestore.shared.isRestoringLastSession else { return }
        var scene = Scenes.capture(name: "Last session")
        guard scene.windowCount > 0 else { return }
        if let last = lastWritten {
            let savedAt = scene.savedAt
            scene.savedAt = last.savedAt
            if scene == last { return }
            scene.savedAt = savedAt
        }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            if lastWritten == nil, read(file) != nil { try Data(contentsOf: file).write(to: previousFile, options: .atomic) }
            try scene.encoded().write(to: file, options: .atomic)
            lastWritten = scene
        } catch {
            NSLog("Stage One: could not save the session: \(error)")
        }
    }

    /// The last session, or the one before it if the file is damaged.
    static func lastSession() -> StageScene? { read(file) ?? read(previousFile) }

    private static func read(_ url: URL) -> StageScene? {
        guard let data = try? Data(contentsOf: url), let scene = try? StageScene.decode(data),
              scene.windowCount > 0 else { return nil }
        return scene
    }
}
