import AppKit
import StageOneCore
import WindowKit

/// SO-150: runs `RestoreSession`s: the one that brings the last session back after a login,
/// and those waiting for apps a scene relaunched. Windows go to their group and frame as they
/// appear. While the login one is open, the saved session is not overwritten.
@MainActor
final class SessionRestore {
    static let shared = SessionRestore()

    enum Stage {
        /// Every window is in place.
        case complete
        /// Windows are still missing after 10 seconds; the session keeps waiting.
        case slow
        /// Gave up waiting.
        case ended
    }

    private final class Run {
        var session: RestoreSession
        /// Desk groups by scene group index, once known.
        var groupIDs: [Int: UUID] = [:]
        let isStartup: Bool
        let total: Int
        var saidSlow = false
        /// Called with the number of windows placed.
        let report: ((Stage, Int) -> Void)?

        init(_ session: RestoreSession, isStartup: Bool, report: ((Stage, Int) -> Void)? = nil) {
            self.session = session
            self.isStartup = isStartup
            self.total = session.pending.count
            self.report = report
        }
    }

    private var runs: [Run] = []
    private var timer: Timer?

    static var uptime: TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// The last session is still coming back, so the file on disk is better than the desk.
    var isRestoringLastSession: Bool { runs.contains(where: \.isStartup) }

    // MARK: Login

    /// Window ids start over at every login, so a saved desk only means something within one.
    /// True when that's unknown (the first launch of a version that records it).
    static var sameLogin: Bool { Preferences.shared.deskLogin.map { $0 == loginID } ?? true }

    private static let loginID: String = {
        var size = 0
        sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0)
        var bytes = [UInt8](repeating: 0, count: size)
        sysctlbyname("kern.bootsessionuuid", &bytes, &size, nil, 0)
        let boot = String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        let audit = (session?["kCGSSessionAuditIDKey"] as? NSNumber)?.intValue ?? 0
        return "\(boot)/\(audit)"
    }()

    /// Brings the last session back: its groups at once, its windows as they appear.
    /// Returns false when there is none.
    func begin() -> Bool {
        Preferences.shared.deskLogin = Self.loginID
        guard let last = SessionAutosave.lastSession() else { return false }
        let c = StageController.shared
        let run = Run(RestoreSession(scene: last, now: Self.uptime), isStartup: true)
        let groups = SceneRestore.groups(for: last)
        for (i, g) in groups.enumerated() { run.groupIDs[i] = g.id }
        let active = groups.indices.contains(last.active) ? groups[last.active].id : nil
        c.mutateDesk { $0 = Desk(groups: groups, activeID: active) }
        Preferences.shared.currentScene = nil
        open(run)
        return true
    }

    /// Picks up a restore that a pause, a crash or an update interrupted.
    func resume() {
        Preferences.shared.deskLogin = Self.loginID
        guard Preferences.shared.restoreOpen, let last = SessionAutosave.lastSession() else {
            Preferences.shared.restoreOpen = false
            return
        }
        let names = Dictionary(StageController.shared.desk.groups.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        var session = RestoreSession(scene: last, now: Self.uptime)
        session.adopt(live: liveWindows(), groupNames: names)
        let run = Run(session, isStartup: true)
        for i in Set(session.pending.map(\.group)).sorted() { _ = group(i, for: run) }
        open(run)
    }

    // MARK: Relaunched apps

    /// Places windows of apps that were just launched for a scene (or "Bring back").
    func follow(_ scene: StageScene, missing: [(group: Int, window: StageScene.Window)],
                report: @escaping (Stage, Int) -> Void) {
        let placed = StageController.shared.desk.groups.filter { $0.name != "Other" }.flatMap(\.windowIDs)
        let session = RestoreSession(scene: scene, missing: missing, ignoring: Set(placed), now: Self.uptime)
        open(Run(session, isStartup: false, report: report))
    }

    /// A scene is about to take over the desk: stop placing windows for anything older.
    func cancel() {
        stopWatching()
        Preferences.shared.restoreOpen = false
    }

    /// Quit or pause. A login restore is picked up again by `resume`.
    func suspend() {
        if runs.contains(where: { !$0.isStartup && !$0.saidSlow }) { Toast.shared.hide() }  // "Opening 3 apps…"
        stopWatching()
    }

    private func stopWatching() {
        runs.removeAll()
        timer?.invalidate()
        timer = nil
    }

    // MARK: Running

    private func open(_ run: Run) {
        runs.append(run)
        if run.isStartup { Preferences.shared.restoreOpen = true }
        if timer == nil {
            let t = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
                MainActor.assumeIsolated { SessionRestore.shared.tick() }
            }
            t.tolerance = 0.3
            timer = t
        }
        windowsChanged()
    }

    private func tick() {
        // An app that is still starting can miss the window observer; look for its windows here.
        StageController.shared.inventory.safetyRescan()
        windowsChanged()
        let now = Self.uptime
        for run in runs where !run.saidSlow && now - run.session.openedAt >= 10 {
            run.saidSlow = true
            run.report?(.slow, run.total - run.session.pending.count)
        }
    }

    /// Runs before the desk takes in new windows, so a window that belongs somewhere goes
    /// straight there instead of joining the stage first.
    func windowsChanged() {
        let c = StageController.shared
        guard !runs.isEmpty, c.isRunning else { return }
        let now = Self.uptime
        let live = liveWindows()
        for run in runs {
            let others = runs.filter { $0 !== run }.reduce(into: Set<UInt32>()) { $0.formUnion($1.session.handled) }
            let candidates = live.filter { !others.contains($0.snapshot.windowID) }
            let inUse = windowInUse(since: run.session.openedAt)
            let placements = run.session.step(live: candidates, inUse: inUse, now: now)
            if run.session.sawArrival || !placements.isEmpty { SceneRestore.noteRestoring() }
            for p in placements { place(p, run: run, opensStage: run.isStartup && p.windowID == inUse) }
        }
        for run in runs where run.session.isOver(now: now) { close(run) }
    }

    func appLaunched(_ pid: pid_t) {
        guard let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier else { return }
        for run in runs { run.session.appLaunched(bundle, now: Self.uptime) }
    }

    /// Window moved or resized; it's the user's doing when the mouse button is down.
    func moved(_ id: CGWindowID) {
        guard NSEvent.pressedMouseButtons & 1 != 0 else { return }
        for run in runs { run.session.userMoved(id) }
    }

    /// Apps focus their own windows as they reopen. During a login restore only a focus change
    /// that follows a click or key press may switch the stage.
    var ignoresFocus: Bool { isRestoringLastSession && Self.userIdle > 3 }

    private static var userIdle: TimeInterval {
        min(CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseDown),
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown))
    }

    private func liveWindows() -> [RestoreSession.Live] {
        let c = StageController.shared
        return (c.inventory.windows + Array(c.inventory.fullscreen.values)).map {
            RestoreSession.Live($0.snapshot, groupID: c.desk.group(containing: $0.id)?.id)
        }
    }

    /// The front window of the front app, if the user has clicked or typed since `start`.
    private func windowInUse(since start: TimeInterval) -> CGWindowID? {
        guard Self.userIdle < Self.uptime - start,
              let front = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return nil }
        return StageController.shared.inventory.windows.first { $0.pid == front }?.id
    }

    /// `opensStage`: the user just opened this window themselves, so its group comes on stage
    /// with it rather than the window vanishing into the strip.
    private func place(_ p: RestoreSession.Placement, run: Run, opensStage: Bool) {
        let c = StageController.shared
        let groupID = group(p.saved.group, for: run)
        c.mutateDesk { run.session.insert(p, into: groupID, of: &$0) }
        guard let w = c.inventory[p.windowID] else { return }  // full screen: grouped, never moved
        let scene = run.session.scene
        let display = scene.groups.indices.contains(p.saved.group) ? scene.groups[p.saved.group].display : nil
        let frame = SceneRestore.reflowed(p.saved.window.cgFrame, scene: scene, display: display)
        if groupID == c.desk.activeID {
            if c.parking.isParked(w.id) { c.parking.unpark(w, to: frame) } else { c.mover.animate(w, to: frame) }
            return
        }
        if !c.parking.isParked(w.id) { c.parking.park(w) }
        c.parking.setSavedFrame(w.id, frame)
        if opensStage { c.switchTo(groupID) }
    }

    /// The desk group for a scene group, made again if it's gone.
    private func group(_ index: Int, for run: Run) -> UUID {
        let c = StageController.shared
        let groups = c.desk.groups
        if let id = run.groupIDs[index], groups.contains(where: { $0.id == id }) { return id }
        let made = SceneRestore.groups(for: run.session.scene)
        let wanted = made.indices.contains(index) ? made[index] : StageGroup(name: "Desk")
        // Names can repeat, so the group at the same position is tried first.
        let sameSpot = groups.indices.contains(index) && groups[index].name == wanted.name ? groups[index] : nil
        let found = sameSpot ?? groups.first { $0.name == wanted.name }
        if found == nil {
            c.mutateDesk { d in
                d.groups.append(wanted)
                if d.activeID == nil { d.activeID = wanted.id }
            }
        }
        let id = found?.id ?? wanted.id
        run.groupIDs[index] = id
        return id
    }

    private func close(_ run: Run) {
        runs.removeAll { $0 === run }
        if runs.isEmpty {
            timer?.invalidate()
            timer = nil
        }
        let left = run.session.pending
        run.report?(left.isEmpty ? .complete : .ended, run.total - left.count)
        StageController.shared.captureAll()
        guard run.isStartup else { return }
        Preferences.shared.restoreOpen = false
        SessionAutosave.schedule()
        guard !left.isEmpty else { return }

        // Groups that never got a window have nothing to show.
        let unfilled = Set(left.compactMap { run.groupIDs[$0.group] })
        StageController.shared.mutateDesk { d in
            d.groups.removeAll { unfilled.contains($0.id) && $0.windowIDs.isEmpty && !$0.isKept && $0.id != d.activeID }
        }
        let missing = left.filter { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0.window.bundleId) != nil }
            .map { (group: $0.group, window: $0.window) }
        guard !missing.isEmpty else { return }
        let scene = run.session.scene
        let names = Set(missing.map { $0.window.appName ?? $0.window.bundleId }).sorted()
        Toast.shared.show("\(missing.count) window\(missing.count == 1 ? "" : "s") from last time \(missing.count == 1 ? "isn't" : "aren't") open",
                          detail: names.joined(separator: ", "),
                          action: (title: "Open", run: {
                              // After the toast has put itself away, since opening shows its own.
                              DispatchQueue.main.async {
                                  MainActor.assumeIsolated { SceneRelaunch.relaunch(scene, missing) }
                              }
                          }),
                          duration: 15)
    }
}
