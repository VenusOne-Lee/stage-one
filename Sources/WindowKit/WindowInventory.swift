import AppKit
import ApplicationServices
import StageOneCore

/// A live window the inventory tracks. Holds the AX element used to move it.
@MainActor
public final class TrackedWindow: Identifiable {
    public let id: CGWindowID
    public let pid: pid_t
    /// Some apps replace the element behind a window, so each scan keeps it current.
    public internal(set) var element: AXUIElement
    public internal(set) var snapshot: WindowSnapshot
    /// The frame before the most recent move/resize event (used to undo drags).
    public internal(set) var previousFrame: CGRect?
    /// Minimum size learned from failed resizes (apps rarely report it).
    public var learnedMinSize: CGSize = .zero

    init(id: CGWindowID, pid: pid_t, element: AXUIElement, snapshot: WindowSnapshot) {
        self.id = id
        self.pid = pid
        self.element = element
        self.snapshot = snapshot
    }

    public var frame: CGRect { snapshot.frame }
    public var bundleID: String { snapshot.bundleID }
    public var title: String { snapshot.title }
    public var app: NSRunningApplication? { NSRunningApplication(processIdentifier: pid) }

    /// Reads the live frame from Accessibility (cheaper than a full refresh).
    public func liveFrame() -> CGRect? { AX.frame(element) }
}

public enum WindowEvent: Sendable {
    case created(CGWindowID)
    case destroyed(CGWindowID)
    case moved(CGWindowID)
    case resized(CGWindowID)
    case focused(CGWindowID)
    case titleChanged(CGWindowID)
    case appLaunched(pid_t)
    case appTerminated(pid_t)
}

/// SO-010: the live list of standard windows.
///
/// Enumerates with CGWindowList, matches each window to its AXUIElement by CGWindowID,
/// and stays current with AXObserver + NSWorkspace notifications. Idle cost is near zero:
/// an event rescans only the app it came from (coalesced), and a slow safety pass rescans
/// apps whose windows changed without an event. An app that can't answer keeps its last
/// known windows (SO-152).
@MainActor
public final class WindowInventory: ObservableObject {
    /// Windows in front-to-back order.
    @Published public private(set) var windows: [TrackedWindow] = []
    public private(set) var byID: [CGWindowID: TrackedWindow] = [:]
    /// SO-014: windows in native full screen. Never moved or parked; kept while they exist,
    /// even when their full screen Space isn't showing.
    @Published public private(set) var fullscreen: [CGWindowID: TrackedWindow] = [:]
    /// Every app window that exists (from CGWindowList), managed or not: also minimised ones,
    /// those of hidden apps and those on other Spaces.
    public private(set) var aliveIDs: Set<CGWindowID> = []
    /// True when macOS refuses Stage One's Accessibility calls although it reports access as
    /// granted. Happens when an update replaced the app: the old permission no longer matches,
    /// and the user has to remove Stage One from the Accessibility list and add it again.
    @Published public private(set) var accessBroken = false

    /// Called for every window event after the inventory has been updated.
    public var onEvent: ((WindowEvent) -> Void)?
    /// Called after each rescan.
    public var onChange: (() -> Void)?

    /// Bundle ids that are never managed.
    public var ignoredBundleIDs: Set<String> = [
        "com.apple.dock", "com.apple.notificationcenterui", "com.apple.controlcenter",
        "com.apple.WindowManager", "com.apple.Spotlight", "com.apple.systemuiserver",
        "com.apple.screencaptureui", "com.apple.loginwindow",
    ]

    /// SO-015: apps whose windows float above the stage. Not tracked, so nothing moves them.
    public var floatingBundleIDs: Set<String> = []

    /// Every window managed since it appeared, including ones out of sight now, so a window
    /// that comes back is recognised.
    private var known: [CGWindowID: TrackedWindow] = [:]
    /// Closed windows their app keeps in memory; CGWindowList still has them.
    private var closed: Set<CGWindowID> = []

    private var running = false
    private var observers: [pid_t: AppObserver] = [:]
    private var pendingScan: Set<pid_t> = []
    private var pendingFullScan = false
    private var scanScheduled = false
    /// Retries so far for apps that weren't ready, and the apps with one on its way.
    private var retries: [pid_t: Int] = [:]
    private var retryScheduled: Set<pid_t> = []
    private var safetyTimer: Timer?
    /// What the last scan saw, see `safetyRescan`.
    private var lastSignatures: [pid_t: Int] = [:]
    private var lastOrder: [CGWindowID] = []
    private var lastActive: (pid: pid_t, regular: Bool)?
    private var tokens: [(center: NotificationCenter, token: NSObjectProtocol)] = []
    private let ownPID = ProcessInfo.processInfo.processIdentifier

    public init() {}

    public func start() {
        guard !running else { return }
        running = true
        AXRecovery.handler = { [weak self] pid in self?.appReady(pid) }
        lastActive = NSWorkspace.shared.frontmostApplication.map { (pid: $0.processIdentifier, regular: $0.activationPolicy == .regular) }
        let ws = NSWorkspace.shared.notificationCenter
        listen(ws, NSWorkspace.didLaunchApplicationNotification) { inventory, pid in
            guard let pid else { return }
            inventory.appReady(pid)
            inventory.onEvent?(.appLaunched(pid))
        }
        listen(ws, NSWorkspace.didTerminateApplicationNotification) { inventory, pid in
            guard let pid else { return }
            inventory.observers.removeValue(forKey: pid)?.invalidate()
            inventory.retries[pid] = nil
            AXGate.shared.forget(pid)
            inventory.scheduleRescan(pid: pid)
            inventory.onEvent?(.appTerminated(pid))
        }
        listen(ws, NSWorkspace.didActivateApplicationNotification) { inventory, pid in
            if let pid { inventory.appActivated(pid) }
        }
        listen(ws, NSWorkspace.activeSpaceDidChangeNotification) { inventory, _ in inventory.scheduleRescan() }
        listen(.default, NSApplication.didChangeScreenParametersNotification) { inventory, _ in inventory.scheduleRescan() }
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            if !observe(pid: app.processIdentifier) { scheduleRetry(app.processIdentifier) }
        }
        rescan()
        safetyTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.safetyRescan() }
        }
        safetyTimer?.tolerance = 2
    }

    public func stop() {
        running = false
        safetyTimer?.invalidate()
        tokens.forEach { $0.center.removeObserver($0.token) }
        tokens.removeAll()
        observers.values.forEach { $0.invalidate() }
        observers.removeAll()
        retries.removeAll()
        AXGate.shared.sendWaitingMoves()
    }

    /// Runs `body` on each notification, with the app it is about, if any.
    private func listen(_ center: NotificationCenter, _ name: Notification.Name,
                        _ body: @escaping @MainActor @Sendable (WindowInventory, pid_t?) -> Void) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] n in
            let pid = (n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            MainActor.assumeIsolated {
                if let self { body(self, pid) }
            }
        }
        tokens.append((center, token))
    }

    /// The app launched, or answers again after hanging.
    private func appReady(_ pid: pid_t) {
        guard running else { return }
        retries[pid] = nil
        if !observe(pid: pid) { scheduleRetry(pid) }
        scheduleRescan(pid: pid)
    }

    /// kAXFocusedWindowChanged only reports a change inside one app, so switching to an app with
    /// ⌘-Tab or the Dock is reported from here.
    private func appActivated(_ pid: pid_t) {
        let previous = lastActive
        let app = NSRunningApplication(processIdentifier: pid)
        lastActive = (pid: pid, regular: app?.activationPolicy == .regular)
        guard pid != ownPID, let app, app.activationPolicy == .regular else { return }
        // Also catches apps that became regular after launch, or weren't ready then.
        retries[pid] = nil
        if observers[pid] == nil { scheduleRescan(pid: pid) }
        if !observe(pid: pid) { scheduleRetry(pid) }
        // Give the app time to settle on a window, and macOS to say why it activated.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.running, self.isFrontmost(pid) else { return }
                // The app before it quit or was hidden: macOS picked this one, not the user.
                if let previous, previous.regular {
                    let app = NSRunningApplication(processIdentifier: previous.pid)
                    if app?.isTerminated ?? true || app?.isHidden ?? false { return }
                }
                if let id = AX.focusedWindowID(of: pid) { self.onEvent?(.focused(id)) }
            }
        }
    }

    private func isFrontmost(_ pid: pid_t) -> Bool {
        NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
    }

    public subscript(id: CGWindowID) -> TrackedWindow? { byID[id] }

    /// Any window that can still be reached, also a minimised or hidden one and one on another
    /// Space. Accessibility doesn't list those, but their elements keep working.
    public func reachable(_ id: CGWindowID) -> TrackedWindow? { byID[id] ?? known[id] }

    /// True for a window in native full screen (SO-014).
    public func isFullscreen(_ id: CGWindowID) -> Bool { fullscreen[id] != nil }

    public var snapshots: [UInt32: WindowSnapshot] {
        Dictionary(uniqueKeysWithValues: windows.map { ($0.id, $0.snapshot) })
    }

    /// Coalesces bursts of events into one full rescan on the next runloop turn.
    public func scheduleRescan() {
        pendingFullScan = true
        scheduleScan()
    }

    /// Rescans one app, for events that name it.
    private func scheduleRescan(pid: pid_t) {
        pendingScan.insert(pid)
        scheduleScan()
    }

    private func scheduleScan() {
        guard !scanScheduled else { return }
        scanScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let only = self.pendingFullScan ? nil : self.pendingScan
                self.scanScheduled = false
                self.pendingFullScan = false
                self.pendingScan = []
                guard self.running, self.trusted(), let list = self.windowList() else { return }
                self.scan(list, only: only)
            }
        }
    }

    /// Tries an app again that wasn't ready: one still launching, or busy for a moment.
    private func scheduleRetry(_ pid: pid_t) {
        // A hung app is probed by `AXGate`, which calls `appReady`.
        guard running, !AX.isUnresponsive(pid), !retryScheduled.contains(pid),
              let delay = ReadinessRetry.delay(attempt: retries[pid] ?? 0) else { return }
        retries[pid, default: 0] += 1
        retryScheduled.insert(pid)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.retryScheduled.remove(pid)
                guard self.running, NSRunningApplication(processIdentifier: pid) != nil else { return }
                if self.observe(pid: pid) { self.scheduleRescan(pid: pid) } else { self.scheduleRetry(pid) }
            }
        }
    }

    /// The app windows in CGWindowList, front to back.
    private struct WindowList {
        /// Visible normal windows. CG order is front to back, so stacking order is known.
        var order: [CGWindowID] = []
        /// The apps owning them.
        var pids: Set<pid_t> = []
        var alive: Set<CGWindowID> = []
        /// Windows above the normal layer, such as picture in picture.
        var layers: [CGWindowID: Int] = [:]
        /// SO-130: a cheap fingerprint per app. Same value means none of its windows appeared,
        /// closed, moved, resized or changed visibility.
        var signatures: [pid_t: Int] = [:]
    }

    private func windowList() -> WindowList? {
        let opts: CGWindowListOption = [.optionAll, .excludeDesktopElements]
        guard let info = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] else { return nil }
        var list = WindowList()
        var floating: [pid_t: Bool] = [:]
        var hashers: [pid_t: Hasher] = [:]
        for w in info {
            guard let layer = w[kCGWindowLayer as String] as? Int,
                  let id = w[kCGWindowNumber as String] as? CGWindowID,
                  let pid = w[kCGWindowOwnerPID as String] as? pid_t, pid != ownPID else { continue }
            guard layer == 0 || known[id] != nil else {
                list.layers[id] = layer
                continue
            }
            if floating[pid] == nil {
                let app = NSRunningApplication(processIdentifier: pid)
                floating[pid] = app?.bundleIdentifier.map { floatingBundleIDs.contains($0) } ?? false
                var h = Hasher()
                h.combine(app?.activationPolicy.rawValue)
                hashers[pid] = h
            }
            if floating[pid] == true { continue }
            let alpha = w[kCGWindowAlpha as String] as? Double ?? 1
            hashers[pid]?.combine(id)
            hashers[pid]?.combine(w[kCGWindowIsOnscreen as String] as? Bool ?? false)
            hashers[pid]?.combine(alpha)
            if let d = w[kCGWindowBounds as String] as? NSDictionary,
               let r = CGRect(dictionaryRepresentation: d as CFDictionary) {
                hashers[pid]?.combine([r.minX, r.minY, r.width, r.height])
            }
            list.alive.insert(id)
            if alpha <= 0 { continue }
            list.order.append(id)
            list.pids.insert(pid)
        }
        list.signatures = hashers.mapValues { $0.finalize() }
        return list
    }

    /// The periodic safety net: only does Accessibility work for apps whose windows changed in
    /// CGWindowList. Titles and focus still update through AX notifications.
    public func safetyRescan() {
        guard trusted(), let list = windowList() else { return }
        let changed = Set(list.signatures.filter { lastSignatures[$0.key] != $0.value }.keys)
        if changed.isEmpty, list.order == lastOrder, lastSignatures.count == list.signatures.count { return }
        scan(list, only: changed)
    }

    /// Full rescan. Keeps existing TrackedWindow objects so identities stay stable.
    public func rescan() {
        guard trusted(), let list = windowList() else { return }
        scan(list, only: nil)
    }

    /// Access taken away while running (switched off in Settings) also counts as broken.
    private func trusted() -> Bool {
        let ok = AXIsProcessTrusted()
        if !ok, !accessBroken { accessBroken = true; onChange?() }
        return ok
    }

    /// Reads the windows of the apps in `only` (nil: every app) and keeps the rest as they were.
    private func scan(_ list: WindowList, only: Set<pid_t>?) {
        func included(_ pid: pid_t) -> Bool { only?.contains(pid) ?? true }
        lastSignatures = lastSignatures.filter { list.signatures[$0.key] != nil }
        for (pid, signature) in list.signatures where included(pid) { lastSignatures[pid] = signature }
        lastOrder = list.order

        closed.formIntersection(list.alive)
        var alive = list.alive.subtracting(closed)
        known = known.filter { alive.contains($0.key) }
        // Full screen windows stay known while they exist, even when AX can't see their Space.
        var full = fullscreen.filter { alive.contains($0.key) }
        var found: [CGWindowID: TrackedWindow] = [:]
        for w in windows where alive.contains(w.id) && list.pids.contains(w.pid) && !included(w.pid) { found[w.id] = w }

        var refused = 0, answered = 0
        for pid in list.pids where included(pid) {
            guard let app = NSRunningApplication(processIdentifier: pid), app.activationPolicy == .regular,
                  let bundle = app.bundleIdentifier, !ignoredBundleIDs.contains(bundle),
                  !floatingBundleIDs.contains(bundle) else { continue }
            let before = windows.filter { $0.pid == pid && alive.contains($0.id) }
            var ready = observe(pid: pid)
            let (axWindows, axError) = AX.windowsChecked(of: AX.application(pid))
            if axError == .apiDisabled { refused += 1 }
            guard axError == .success || axError == .noValue else {
                // No answer says nothing about its windows: keep them as they were.
                for w in before { found[w.id] = w }
                scheduleRetry(pid)
                continue
            }
            answered += 1
            var read = Set<CGWindowID>(), unread = Set<CGWindowID>(), unidentified = false
            for el in axWindows {
                guard let id = AX.windowID(of: el) ?? before.first(where: { CFEqual($0.element, el) })?.id else {
                    unidentified = true
                    continue
                }
                closed.remove(id)
                alive.insert(id)
                guard let info = AXWindowInfo(el) else {
                    unread.insert(id)
                    continue
                }
                read.insert(id)
                let previous = known[id]
                guard let frame = info.frame ?? previous?.frame else { continue }
                guard let layer = list.alive.contains(id) ? 0 : list.layers[id] else {
                    ready = false  // newer than the window list; look again
                    continue
                }
                let traits = WindowClassifier.Traits(
                    role: info.role, subrole: info.subrole, size: frame.size, layer: layer,
                    isModal: info.isModal, hasCloseButton: info.hasCloseButton, hasResizeControls: info.hasResizeControls)
                let managed = WindowClassifier.manages(traits, alreadyManaged: previous != nil)
                // A minimised window can misreport its subrole; watch it so its return is noticed.
                if managed || info.isMinimized, observers[pid]?.watch(id, el) == false { ready = false }
                guard managed else { continue }
                let display = Displays.screen(for: frame).map(Displays.stableID(of:)) ?? ""
                let snap = WindowSnapshot(windowID: id, pid: pid, bundleID: bundle, appName: app.localizedName ?? bundle,
                                          title: info.title ?? "", document: info.document, frame: frame, displayID: display)
                let w = previous ?? TrackedWindow(id: id, pid: pid, element: el, snapshot: snap)
                w.element = el
                w.snapshot = snap
                known[id] = w
                // A minimised window can't be moved, so it isn't in `windows`; `aliveIDs` keeps its group.
                full[id] = info.isFullscreen && !info.isMinimized ? w : nil
                if !info.isFullscreen, !info.isMinimized { found[id] = w }
            }
            // Read failures keep the last known window. If the app stopped answering part way,
            // that goes for every window that wasn't reached.
            let interrupted = unidentified || AX.isUnresponsive(pid)
            for w in before where unread.contains(w.id) || (interrupted && !read.contains(w.id)) { found[w.id] = w }
            if axWindows.isEmpty {
                let missing = known.values.filter { $0.pid == pid }.map(\.id)
                let gone = WindowPresence.closed(missing: missing, appReportsWindows: false, appHidden: app.isHidden,
                                                 spaces: Spaces.spaces(of:))
                for id in gone { markClosed(id); alive.remove(id); full[id] = nil }
            }
            if ready, !unidentified, unread.isEmpty { retries[pid] = nil } else { scheduleRetry(pid) }
        }
        observers.values.forEach { $0.keep(alive) }

        let rank = Dictionary(list.order.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        let sorted = found.values.sorted { (rank[$0.id] ?? .max) < (rank[$1.id] ?? .max) }
        byID = found
        windows = sorted
        aliveIDs = alive
        if answered > 0 || (only == nil && refused == 0) {
            if accessBroken { accessBroken = false }
        } else if refused > 0, !accessBroken {
            // One app refusing isn't proof; a full scan with no app answering is.
            if only == nil { accessBroken = true } else { scheduleRescan() }
        }
        if full.keys != fullscreen.keys { fullscreen = full }
        onChange?()
    }

    private func markClosed(_ id: CGWindowID) {
        closed.insert(id)
        known[id] = nil
    }

    /// Re-reads one window's frame, and its title if asked, without a rescan.
    private func refresh(_ element: AXUIElement, title: Bool = false) -> CGWindowID? {
        guard let id = AX.windowID(of: element), let w = byID[id] else { return nil }
        if title {
            if let t = AX.string(element, kAXTitleAttribute) {
                w.snapshot.title = t
                w.snapshot.document = AX.string(element, kAXDocumentAttribute)
            }
        } else if let f = AX.frame(element) {
            if f != w.snapshot.frame { w.previousFrame = w.snapshot.frame }
            w.snapshot.frame = f
            w.snapshot.displayID = Displays.screen(for: f).map(Displays.stableID(of:)) ?? w.snapshot.displayID
        }
        return id
    }

    // MARK: AX observers

    /// Watches an app for window events. False if it isn't ready for all of them yet.
    private func observe(pid: pid_t) -> Bool {
        guard running, pid != ownPID else { return true }
        if observers[pid] == nil { observers[pid] = AppObserver(pid: pid, inventory: self) }
        return observers[pid]?.register() ?? false
    }

    fileprivate func handle(notification: String, element: AXUIElement, pid: pid_t) {
        switch notification {
        case kAXWindowCreatedNotification:
            scheduleRescan(pid: pid)
            guard let id = AX.windowID(of: element) else { break }
            after(0.08) { $0.onEvent?(.created(id)) }
            // Some apps create a window first and give it a size and title bar later.
            for delay in [0.5, 2] {
                after(delay) { inventory in
                    if inventory.aliveIDs.contains(id), inventory.known[id] == nil { inventory.scheduleRescan(pid: pid) }
                }
            }
        case kAXUIElementDestroyedNotification:
            // CFEqual compares the elements themselves, so it works although the window is gone.
            if let id = known.first(where: { $0.value.pid == pid && CFEqual($0.value.element, element) })?.key {
                known[id] = nil
                byID[id] = nil
                windows.removeAll { $0.id == id }
                if fullscreen[id] != nil { fullscreen[id] = nil }
                onEvent?(.destroyed(id))
                // CGWindowList is a moment behind, and keeps windows the app holds on to.
                after(0.6) { inventory in
                    if inventory.known[id] == nil, Spaces.spaces(of: id)?.isEmpty == true { inventory.markClosed(id) }
                    inventory.scheduleRescan(pid: pid)
                }
            }
            scheduleRescan(pid: pid)
        case kAXWindowMovedNotification:
            if let id = refresh(element) { onEvent?(.moved(id)) }
        case kAXWindowResizedNotification:
            // Entering or leaving full screen arrives as a resize; rescan so the window
            // moves between `windows` and `fullscreen`.
            let id = AX.windowID(of: element)
            if let id, AX.isFullscreen(element) != (fullscreen[id] != nil) { scheduleRescan(pid: pid) }
            if let id = refresh(element) { onEvent?(.resized(id)) }
        case kAXTitleChangedNotification:
            if let id = refresh(element, title: true) { onEvent?(.titleChanged(id)) }
        case kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification:
            // Apps in the background change these too; that isn't the user's focus.
            if isFrontmost(pid), let id = AX.windowID(of: element) { onEvent?(.focused(id)) }
        case kAXWindowMiniaturizedNotification, kAXWindowDeminiaturizedNotification:
            scheduleRescan(pid: pid)
        default:
            break
        }
    }

    private func after(_ delay: TimeInterval, _ body: @escaping @MainActor @Sendable (WindowInventory) -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            MainActor.assumeIsolated {
                if let self, self.running { body(self) }
            }
        }
    }
}

/// One AXObserver per app process.
@MainActor
private final class AppObserver {
    let pid: pid_t
    private let observer: AXObserver
    private let app: AXUIElement
    private weak var inventory: WindowInventory?
    /// App notifications not registered yet.
    private var missing = AppObserver.appNotifications
    private var watched: [CGWindowID: AXUIElement] = [:]

    static let appNotifications = [
        kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification,
    ]
    static let windowNotifications = [
        kAXUIElementDestroyedNotification, kAXWindowMovedNotification, kAXWindowResizedNotification,
        kAXTitleChangedNotification, kAXWindowMiniaturizedNotification, kAXWindowDeminiaturizedNotification,
    ]

    /// Unretained is safe: callbacks only arrive through the main run loop source, and
    /// `invalidate` removes that, also on the main thread, before the inventory lets go.
    private var refcon: UnsafeMutableRawPointer { Unmanaged.passUnretained(self).toOpaque() }

    init?(pid: pid_t, inventory: WindowInventory) {
        var obs: AXObserver?
        let callback: AXObserverCallback = { _, element, notification, refcon in
            guard let refcon else { return }
            let box = Unmanaged<AppObserver>.fromOpaque(refcon).takeUnretainedValue()
            let name = notification as String
            MainActor.assumeIsolated {
                box.inventory?.handle(notification: name, element: element, pid: box.pid)
            }
        }
        guard AXObserverCreate(pid, callback, &obs) == .success, let obs else { return nil }
        self.pid = pid
        self.observer = obs
        self.app = AX.application(pid)
        self.inventory = inventory
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
    }

    /// Registers what isn't registered yet. False if the app isn't ready; call again later.
    func register() -> Bool {
        missing.removeAll { AX.subscribe(observer, app, $0, refcon) }
        return missing.isEmpty
    }

    /// Watches a window; does nothing if it already is. False if the app isn't ready.
    func watch(_ id: CGWindowID, _ window: AXUIElement) -> Bool {
        if let w = watched[id], CFEqual(w, window) { return true }
        // Every one is tried, so a window is watched as well as possible meanwhile.
        let failed = Self.windowNotifications.filter { !AX.subscribe(observer, window, $0, refcon) }
        if failed.isEmpty { watched[id] = window }
        return failed.isEmpty
    }

    /// Forgets windows that no longer exist. Their notifications ended with them.
    func keep(_ alive: Set<CGWindowID>) {
        watched = watched.filter { alive.contains($0.key) }
    }

    func invalidate() {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        watched.removeAll()
    }
}
