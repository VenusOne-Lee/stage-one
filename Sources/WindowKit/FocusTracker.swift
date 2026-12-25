import AppKit
import ApplicationServices
import StageOneCore

/// Follows keyboard focus and says whether the user moved it. macOS focuses another window by
/// itself when one closes or its app quits; that must not look like a Dock click.
@MainActor
public final class FocusTracker {
    /// The newly focused window, and true when the user chose it.
    public var onFocus: ((CGWindowID, Bool) -> Void)?

    private struct Holder {
        let pid: pid_t
        let id: CGWindowID?
        let element: AXUIElement?
        var windowLost = false
        var appLost = false
    }

    private var holder: Holder?
    private var lostAt: TimeInterval?
    private var askedAt: TimeInterval?
    private var startedAt: TimeInterval?
    private var pending: (focusedAt: TimeInterval, inputAt: TimeInterval)?
    private var tokens: [NSObjectProtocol] = []

    public init() {}

    /// The window that had focus when last checked.
    public var windowID: CGWindowID? { holder?.id }

    public func start() {
        guard tokens.isEmpty else { return }
        startedAt = Self.now
        holder = Self.read()
        let nc = NSWorkspace.shared.notificationCenter
        // Activating an app whose focused window stays the same posts no Accessibility event.
        tokens.append(nc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.changed() }
        })
        tokens.append(nc.addObserver(forName: NSWorkspace.didHideApplicationNotification, object: nil, queue: .main) { [weak self] n in
            let pid = (n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            MainActor.assumeIsolated {
                if let pid { self?.lost(pid: pid) }
            }
        })
    }

    public func stop() {
        tokens.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        tokens.removeAll()
        holder = nil
        lostAt = nil
        askedAt = nil
    }

    /// Stage One is about to move focus itself.
    public func willFocus() { askedAt = Self.now }

    public func lost(window id: CGWindowID) {
        guard holder?.id == id else { return }
        holder?.windowLost = true
        lostAt = Self.now
    }

    public func lost(pid: pid_t) {
        guard holder?.pid == pid else { return }
        holder?.appLost = true
        lostAt = Self.now
    }

    /// Focus may have moved. Looks a moment later, because the close or quit that caused it can
    /// be reported after the focus change.
    public func changed() {
        guard !tokens.isEmpty else { return }
        let scheduled = pending != nil
        pending = (Self.now, Self.lastInput)
        guard !scheduled else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            MainActor.assumeIsolated { self?.settle() }
        }
    }

    /// Notices when the focused window closed, was minimised, or its app quit or hid.
    public func checkHolder() {
        guard let h = holder else { return }
        if !h.appLost {
            let quit = kill(h.pid, 0) != 0 && errno == ESRCH
            if quit || NSRunningApplication(processIdentifier: h.pid)?.isHidden == true {
                lost(pid: h.pid)
                return
            }
        }
        if !h.appLost, !h.windowLost, let id = h.id, let element = h.element, Self.isGone(element) { lost(window: id) }
    }

    private func settle() {
        guard let p = pending else { return }
        pending = nil
        guard !tokens.isEmpty, let now = Self.read() else { return }
        checkHolder()
        let before = holder
        guard now.id != before?.id || now.pid != before?.pid else { return }
        holder = now
        guard let id = now.id else { return }
        onFocus?(id, FocusIntent.isDeliberate(focusedAt: p.focusedAt, lastInputAt: p.inputAt, lostAt: lostAt,
                                              askedAt: askedAt, startedAt: startedAt))
    }

    /// The front app and its focused window. Nil while Stage One itself is in front.
    private static func read() -> Holder? {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
        let pid = app.processIdentifier
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid), kAXFocusedWindowAttribute as CFString, &value) == .success,
              let v = value, CFGetTypeID(v) == AXUIElementGetTypeID() else { return Holder(pid: pid, id: nil, element: nil) }
        let element = v as! AXUIElement
        return Holder(pid: pid, id: AX.windowID(of: element), element: element)
    }

    private static func isGone(_ element: AXUIElement) -> Bool {
        var value: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &value) == .invalidUIElement { return true }
        return AX.isMinimized(element)
    }

    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    private static var lastInput: TimeInterval {
        let ago = [CGEventType.keyDown, .leftMouseDown].map {
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0)
        }
        return now - (ago.min() ?? 0)
    }
}

/// Every window on screen, front to back, read fresh from the window server.
public enum WindowOrder {
    public static func frontToBack() -> [CGWindowID] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        let info = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] ?? []
        return info.compactMap { $0[kCGWindowNumber as String] as? CGWindowID }
    }
}
