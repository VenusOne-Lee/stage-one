import AppKit
import CoreGraphics
import StageOneCore
import WindowKit

/// SO-071, SO-153: display changes and sleep.
///
/// While the desk is quiet, the arrangement (frames of on-stage windows, return frames of parked
/// ones) is captured per display setup. When displays change or the Mac wakes, capturing stops at
/// once, so the frames macOS scrambles are never remembered. After things settle, `DisplayRestore`
/// decides from the last good arrangement: windows of a lost display fold onto the main one, and
/// windows the user hasn't moved go back when their display returns. Also posts display rule events.
/// Group display pins are left alone: a pin to a missing display has no effect until it's back.
@MainActor
enum DisplayWatcher {
    private static var installed = false
    private static var hooked = false
    private static var asleep = false
    private static var wokeAt: Date?
    private static var tokens: [NSObjectProtocol] = []

    /// True from the first sign of a display change (or waking) until windows have been placed.
    private(set) static var settling = false
    private static var settleWork: DispatchWorkItem?
    private static var verifyWork: DispatchWorkItem?
    private static var captureWork: DispatchWorkItem?
    private static var lastWindowEvent = Date.distantPast

    private static var memory = DisplayMemory()
    /// The last good arrangement.
    private static var last = DisplayArrangement()
    /// The next capture shows where windows ended up after a display change.
    private static var needsPlaced = false
    /// Where the last change sent the on-stage windows, checked once shortly after.
    private static var expected: [CGWindowID: CGRect] = [:]
    /// Remembered windows that weren't visible when their display came back.
    private static var later: [WindowSnapshot] = []

    private static var file: URL { IPC.supportDirectory.appendingPathComponent("displays.json") }

    // MARK: Lifecycle

    static func install() {
        guard !installed else { return }
        installed = true
        Displays.refresh()
        if let data = try? Data(contentsOf: file), let saved = try? IPC.decode(DisplayMemory.self, data) { memory = saved }
        let setup = StripPlacement.currentSetup()
        last = DisplayArrangement(setup: setup)
        let alive = StageController.shared.inventory.aliveIDs
        // After a quick relaunch the record still applies; after a restart window ids are new.
        needsPlaced = !(memory.placed.map { p in
            p.setup.matches(setup) && p.windows.contains { alive.contains($0.windowID) }
        } ?? false)
        CGDisplayRegisterReconfigurationCallback(displayReconfigured, nil)

        let nc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.screensDidSleepNotification, NSWorkspace.willSleepNotification] {
            tokens.append(nc.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { DisplayWatcher.willSleep() }
            })
        }
        for name in [NSWorkspace.screensDidWakeNotification, NSWorkspace.didWakeNotification] {
            tokens.append(nc.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { DisplayWatcher.didWake() }
            })
        }
        if !hooked {
            hooked = true
            StageController.shared.onWindowEvent.append { e in
                if case .titleChanged = e { return }
                DisplayWatcher.deskMoved()
            }
            StageController.shared.onDeskChange.append {
                // The user (or a scene) moved on; don't push windows back to an older plan.
                DisplayWatcher.expected = [:]
                DisplayWatcher.deskMoved()
            }
        }
        scheduleCapture()
    }

    static func uninstall() {
        guard installed else { return }
        if captureWork != nil { capture() }
        installed = false
        CGDisplayRemoveReconfigurationCallback(displayReconfigured, nil)
        tokens.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        tokens.removeAll()
        [settleWork, verifyWork, captureWork].forEach { $0?.cancel() }
        settleWork = nil
        verifyWork = nil
        captureWork = nil
        settling = false
        asleep = false
        wokeAt = nil
        expected = [:]
        later = []
    }

    // MARK: Remembering

    private static func deskMoved() {
        lastWindowEvent = Date()
        if captureWork == nil { scheduleCapture() }
    }

    /// Captures wait until the desk has been still for a second. macOS moves windows just around a
    /// display change, so the wait also gives the change time to announce itself first.
    private static func scheduleCapture() {
        captureWork?.cancel()
        captureWork = nil
        guard installed, !settling, !asleep else { return }
        captureWork = after(1.5) {
            DisplayWatcher.captureWork = nil
            if Date().timeIntervalSince(DisplayWatcher.lastWindowEvent) < 1 || DisplayWatcher.verifyWork != nil {
                DisplayWatcher.scheduleCapture()
            } else {
                DisplayWatcher.capture()
            }
        }
    }

    private static func capture() {
        let c = StageController.shared
        guard installed, !settling, !asleep, c.isRunning, !c.inventory.windows.isEmpty else { return }
        guard !c.isSwitching, NSEvent.pressedMouseButtons == 0 else { return scheduleCapture() }
        let setup = StripPlacement.currentSetup()
        guard setup.matches(last.setup) else { return reconfigured() }
        if placeLater() { return scheduleCapture() }

        let now = DisplayArrangement(setup: setup, windows: liveWindows(fresh: false).map(\.snapshot))
            .keeping(memory.arrangement(exactly: setup), alive: c.inventory.aliveIDs)
        let before = memory
        last = now
        memory.record(now)
        if needsPlaced {
            memory.placed = now
            needsPlaced = false
        }
        if memory != before { save() }
    }

    private static func save() {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try IPC.encode(memory).write(to: file, options: .atomic)
        } catch {
            NSLog("Stage One: could not save display arrangements: \(error)")
        }
    }

    /// Every managed window with its return frame when parked. `fresh` asks the apps, because
    /// macOS may have moved windows without telling.
    private static func liveWindows(fresh: Bool) -> [DisplayRestore.Live] {
        let c = StageController.shared
        return c.inventory.windows.map { w in
            var snapshot = w.snapshot
            let saved = c.parking.savedFrame(w.id)
            snapshot.frame = saved ?? (fresh ? w.liveFrame() ?? w.frame : w.frame)
            return DisplayRestore.Live(snapshot: snapshot, parked: saved != nil)
        }
    }

    /// The strip, its mode or the Dock changed and ReflowService moved the windows: move the records along.
    static func areasChanged() {
        guard installed else { return }
        let setup = StripPlacement.currentSetup()
        guard setup.matches(last.setup) else { return }
        memory.placed = memory.placed.map { $0.setup.matches(setup) ? $0.fitted(to: setup) : $0 }
        last = last.fitted(to: setup)
        deskMoved()
    }

    // MARK: Changes

    /// True while a display change is in progress. Notices one that hasn't been announced yet.
    static func displaysChanging() -> Bool {
        guard installed else { return false }
        if settling || !StripPlacement.currentSetup().matches(last.setup) {
            reconfigured()
            return true
        }
        return false
    }

    private static func willSleep() {
        if captureWork != nil { capture() }
        asleep = true
        captureWork?.cancel()
        captureWork = nil
        settleWork?.cancel()
        settleWork = nil
        verifyWork?.cancel()
        verifyWork = nil
    }

    private static func didWake() {
        asleep = false
        wokeAt = Date()
        // Even with the same displays, macOS may have shuffled windows during sleep.
        reconfigured()
    }

    /// Several callbacks arrive per change (before and after, for each display): settle first.
    fileprivate static func reconfigured() {
        guard installed else { return }
        settling = true
        Displays.refresh()
        verifyWork?.cancel()
        verifyWork = nil
        settleSoon(1.5)
    }

    private static func settleSoon(_ delay: TimeInterval) {
        settleWork?.cancel()
        settleWork = asleep ? nil : after(delay) { DisplayWatcher.settle() }
    }

    private static func settle() {
        settleWork = nil
        let c = StageController.shared
        guard installed, c.isRunning, !asleep else { return }
        Displays.refresh()
        let now = StripPlacement.currentSetup()
        let sinceWake = wokeAt.map { Date().timeIntervalSince($0) }
        guard DisplayRestore.isSettled(last: last.setup, now: now, sinceWake: sinceWake),
              !c.isSwitching, NSEvent.pressedMouseButtons == 0 else { return settleSoon(0.5) }

        let old = last.setup
        let same = old.matches(now)
        // Just after waking, windows jump into place without animation or messages.
        let waking = sinceWake.map { $0 < 15 } ?? false
        let live = liveWindows(fresh: true)
        let laidOut = Set(c.desk.groups.filter { $0.layout != .free }.flatMap(\.windowIDs))
        var plan = DisplayRestore.plan(last: last, memory: memory, now: now, live: live,
                                       alive: c.inventory.aliveIDs, laidOut: laidOut)
        if !same { layOutStage(&plan, in: now) }

        StripPlacement.shared.displaysSettled(now.usableAreas)
        let moved = place(plan.frames, live: live, animated: !waking)
        last = DisplayArrangement(setup: now, windows: live.map { w in
            var s = w.snapshot
            s.frame = plan.frames[s.windowID] ?? s.frame
            return s
        })
        repark(all: !same)
        settling = false
        if !same {
            needsPlaced = true
            later = plan.later
        }
        verifyWork = after(2) { DisplayWatcher.verify() }
        scheduleCapture()

        guard !old.displays.isEmpty else { return }
        let removed = old.ids.subtracting(now.ids), added = now.ids.subtracting(old.ids)
        if !waking {
            let back = moved.intersection(plan.restored).count
            if !removed.isEmpty, !plan.folded.isEmpty {
                Toast.shared.show("A display was unplugged",
                                  detail: "\(windowCount(plan.folded.count)) moved here until it's back.")
            } else if !added.isEmpty, back > 0 {
                Toast.shared.show("Display connected", detail: "\(windowCount(back)) went back in place.")
            }
        }
        removed.sorted().forEach { RuleService.shared.post(.displayDisconnected($0)) }
        added.sorted().forEach { RuleService.shared.post(.displayConnected($0)) }
    }

    private static func windowCount(_ n: Int) -> String { "\(n) window\(n == 1 ? "" : "s")" }

    /// A stage with a layout is laid out afresh on its new display, unless every window goes back
    /// to a remembered frame.
    private static func layOutStage(_ plan: inout DisplayRestore.Plan, in setup: DisplaySetup) {
        let c = StageController.shared
        guard let g = c.desk.active, g.layout != .free else { return }
        let ids = g.windowIDs.filter { c.inventory[$0] != nil }
        guard let front = ids.first, !plan.restored.isSuperset(of: ids) else { return }
        let display = g.displayID.flatMap { setup.display(id: $0) }
            ?? plan.frames[front].flatMap { setup.display(of: $0) } ?? setup.displays.first
        guard let area = display?.usable, let rects = LayoutEngine.frames(for: g.layout, count: ids.count, in: area) else { return }
        for (id, rect) in zip(ids, rects) { plan.frames[id] = rect }
    }

    /// Moves windows to their planned frames; returns the ones that weren't there already.
    private static func place(_ frames: [CGWindowID: CGRect], live: [DisplayRestore.Live], animated: Bool) -> Set<CGWindowID> {
        let c = StageController.shared
        var moved = Set<CGWindowID>()
        expected = [:]
        for l in live {
            let id = l.snapshot.windowID
            guard let target = frames[id], let w = c.inventory[id],
                  !DisplayRestore.isClose(l.snapshot.frame, target, within: 1) else { continue }
            moved.insert(id)
            if l.parked {
                c.parking.setSavedFrame(id, target)
            } else {
                c.mover.animate(w, to: target, duration: animated ? 0.45 : 0)
                expected[id] = target
            }
        }
        return moved
    }

    /// The parking corner moves with the displays, and macOS can pull parked windows back into
    /// view. Parks them again, keeping their return frames.
    private static func repark(all: Bool) {
        let c = StageController.shared
        let screens = last.setup.displays.map(\.frame)
        for w in c.inventory.windows {
            guard let saved = c.parking.savedFrame(w.id),
                  all || DisplayRestore.isShowing(w.liveFrame() ?? w.frame, on: screens) else { continue }
            c.parking.forget(w.id)
            c.parking.park(w)
            c.parking.setSavedFrame(w.id, saved)
        }
    }

    /// macOS sometimes moves windows once more after a display is ready: put them back one time,
    /// unless the user has been dragging.
    private static func verify() {
        verifyWork = nil
        let c = StageController.shared
        let targets = expected
        expected = [:]
        guard installed, c.isRunning, !settling, !c.isSwitching else { return }
        repark(all: false)
        guard CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseDragged) > 3 else { return }
        for (id, target) in targets {
            guard let w = c.inventory[id], !c.parking.isParked(id), let f = w.liveFrame(),
                  abs(f.minX - target.minX) > 20 || abs(f.minY - target.minY) > 20 else { continue }
            c.mover.setFrame(w, target)
        }
    }

    /// Places remembered windows that have become visible since. Returns true if any moved.
    private static func placeLater() -> Bool {
        guard !later.isEmpty else { return false }
        let c = StageController.shared
        var waiting: [WindowSnapshot] = [], moved = false
        for s in later {
            guard let w = c.inventory[s.windowID] else {
                if c.inventory.aliveIDs.contains(s.windowID) { waiting.append(s) }
                continue
            }
            guard w.pid == s.pid, w.bundleID == s.bundleID else { continue }
            if c.parking.isParked(w.id) {
                c.parking.setSavedFrame(w.id, s.frame)
            } else {
                c.mover.animate(w, to: s.frame, duration: 0.45)
            }
            moved = true
        }
        later = waiting
        return moved
    }

    private static func after(_ delay: TimeInterval, _ run: @escaping @MainActor @Sendable () -> Void) -> DispatchWorkItem {
        let work = DispatchWorkItem { MainActor.assumeIsolated { run() } }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        return work
    }
}

/// The C callback, called before and after each change. Hops to the main queue to be sure.
private func displayReconfigured(_ display: CGDirectDisplayID, _ flags: CGDisplayChangeSummaryFlags,
                                 _ userInfo: UnsafeMutableRawPointer?) {
    DispatchQueue.main.async { MainActor.assumeIsolated { DisplayWatcher.reconfigured() } }
}
