import AppKit
import ApplicationServices

/// Private but long-stable SPI used by every macOS window manager (Rectangle, AeroSpace,
/// yabai) to get the CGWindowID behind an AXUIElement.
@_silgen_name("_AXUIElementGetWindow")
@discardableResult
func _AXUIElementGetWindow(_ element: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError

/// Thin, typed helpers over AXUIElement. Every call goes through `AXGate`, so an app that has
/// stopped answering costs one short wait and is then skipped until it recovers (SO-152).
public enum AX {
    /// How long one call may wait for an app. The system default is several seconds.
    public static let messagingTimeout: Float = 0.25

    /// True while an app isn't answering. Reads fail at once; moves are kept and sent when it recovers.
    public static func isUnresponsive(_ pid: pid_t) -> Bool { AXGate.shared.isHung(pid) }

    public static func application(_ pid: pid_t) -> AXUIElement {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, messagingTimeout)
        return app
    }

    static func copy(_ element: AXUIElement, _ name: String, _ value: inout CFTypeRef?) -> AXError {
        AXGate.shared.call(element) { AXUIElementCopyAttributeValue(element, name as CFString, &value) }
    }

    static func set(_ element: AXUIElement, _ name: String, _ value: CFTypeRef) -> AXError {
        AXGate.shared.call(element) { AXUIElementSetAttributeValue(element, name as CFString, value) }
    }

    public static func windowID(of element: AXUIElement) -> CGWindowID? {
        var id: CGWindowID = 0
        return AXGate.shared.call(element) { _AXUIElementGetWindow(element, &id) } == .success && id != 0 ? id : nil
    }

    public static func attribute<T>(_ element: AXUIElement, _ name: String, as: T.Type = T.self) -> T? {
        var value: CFTypeRef?
        guard copy(element, name, &value) == .success, let v = value else { return nil }
        return v as? T
    }

    public static func string(_ element: AXUIElement, _ name: String) -> String? { attribute(element, name, as: String.self) }

    public static func bool(_ element: AXUIElement, _ name: String) -> Bool? {
        attribute(element, name, as: NSNumber.self)?.boolValue
    }

    /// SO-140: an element's children, in order.
    public static func children(_ element: AXUIElement) -> [AXUIElement] {
        attribute(element, kAXChildrenAttribute, as: [AXUIElement].self) ?? []
    }

    @discardableResult
    public static func setBool(_ element: AXUIElement, _ name: String, _ value: Bool) -> Bool {
        set(element, name, NSNumber(value: value)) == .success
    }

    public static func windows(of app: AXUIElement) -> [AXUIElement] {
        windowsChecked(of: app).windows
    }

    /// The app's windows, and the Accessibility error when the call failed. `.apiDisabled`
    /// means macOS isn't letting Stage One use Accessibility, even if the setting looks on.
    public static func windowsChecked(of app: AXUIElement) -> (windows: [AXUIElement], error: AXError) {
        var value: CFTypeRef?
        let err = copy(app, kAXWindowsAttribute, &value)
        return ((value as? [AXUIElement]) ?? [], err)
    }

    public static func point(_ element: AXUIElement, _ name: String) -> CGPoint? {
        var value: CFTypeRef?
        guard copy(element, name, &value) == .success, let v = value,
              CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var p = CGPoint.zero
        return AXValueGetValue(v as! AXValue, .cgPoint, &p) ? p : nil
    }

    public static func size(_ element: AXUIElement, _ name: String) -> CGSize? {
        var value: CFTypeRef?
        guard copy(element, name, &value) == .success, let v = value,
              CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var s = CGSize.zero
        return AXValueGetValue(v as! AXValue, .cgSize, &s) ? s : nil
    }

    public static func frame(_ element: AXUIElement) -> CGRect? {
        guard let p = point(element, kAXPositionAttribute), let s = size(element, kAXSizeAttribute) else { return nil }
        return CGRect(origin: p, size: s)
    }

    @discardableResult
    public static func setPosition(_ element: AXUIElement, _ p: CGPoint) -> Bool {
        var p = p
        guard let v = AXValueCreate(.cgPoint, &p) else { return false }
        let err = set(element, kAXPositionAttribute, v)
        if err != .success { AXGate.shared.keepMove(element, position: p) }
        return err == .success
    }

    @discardableResult
    public static func setSize(_ element: AXUIElement, _ s: CGSize) -> Bool {
        var s = s
        guard let v = AXValueCreate(.cgSize, &s) else { return false }
        let err = set(element, kAXSizeAttribute, v)
        if err != .success { AXGate.shared.keepMove(element, size: s) }
        return err == .success
    }

    @discardableResult
    public static func raise(_ element: AXUIElement) -> Bool {
        AXGate.shared.call(element) { AXUIElementPerformAction(element, kAXRaiseAction as CFString) } == .success
    }

    public static func isStandardWindow(_ element: AXUIElement) -> Bool {
        let role = string(element, kAXRoleAttribute)
        let subrole = string(element, kAXSubroleAttribute)
        return role == kAXWindowRole && subrole == kAXStandardWindowSubrole
    }

    /// The CGWindowID of the frontmost app's focused window.
    @MainActor
    public static func focusedWindowID() -> CGWindowID? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        return focusedWindowID(of: app.processIdentifier)
    }

    static func focusedWindowID(of pid: pid_t) -> CGWindowID? {
        var value: CFTypeRef?
        guard copy(application(pid), kAXFocusedWindowAttribute, &value) == .success, let v = value,
              CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return windowID(of: v as! AXUIElement)
    }

    public static func isMinimized(_ element: AXUIElement) -> Bool { bool(element, kAXMinimizedAttribute) ?? false }
    public static func isFullscreen(_ element: AXUIElement) -> Bool { bool(element, "AXFullScreen") ?? false }

    /// Adds a notification. False means the app wasn't ready and it's worth trying again.
    static func subscribe(_ observer: AXObserver, _ element: AXUIElement, _ name: String, _ refcon: UnsafeMutableRawPointer) -> Bool {
        let err = AXGate.shared.call(element) { AXObserverAddNotification(observer, element, name as CFString, refcon) }
        switch err {
        case .cannotComplete, .failure, .invalidUIElement, .apiDisabled: return false
        default: return true
        }
    }
}

/// What the inventory needs to know about a window, read in one round trip to the app.
struct AXWindowInfo {
    var role: String?
    var subrole: String?
    var title: String?
    var document: String?
    var frame: CGRect?
    var isMinimized = false
    var isFullscreen = false
    var isModal = false
    var hasCloseButton = false
    var hasResizeControls = false

    private static let names = [
        kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDocumentAttribute, kAXPositionAttribute,
        kAXSizeAttribute, kAXMinimizedAttribute, "AXFullScreen", kAXModalAttribute, kAXCloseButtonAttribute,
        kAXMinimizeButtonAttribute, kAXZoomButtonAttribute,
    ]

    /// Nil when the app was too busy to answer, which says nothing about the window.
    init?(_ window: AXUIElement) {
        var out: CFArray?
        let err = AXGate.shared.call(window) {
            AXUIElementCopyMultipleAttributeValues(window, Self.names as CFArray, AXCopyMultipleAttributeOptions(), &out)
        }
        guard err == .success, let list = out as? [AnyObject], list.count == Self.names.count else { return nil }
        var values: [String: AnyObject] = [:]
        for (name, value) in zip(Self.names, list) {
            if CFGetTypeID(value) == AXValueGetTypeID() {
                let v = value as! AXValue
                if AXValueGetType(v) == .axError {
                    // An attribute the window doesn't have is fine; one that couldn't be read isn't.
                    var e = AXError.success
                    if AXValueGetValue(v, .axError, &e), e == .cannotComplete || e == .invalidUIElement { return nil }
                    continue
                }
            }
            values[name] = value
        }
        func flag(_ name: String) -> Bool { (values[name] as? NSNumber)?.boolValue ?? false }
        func hasElement(_ name: String) -> Bool {
            values[name].map { CFGetTypeID($0) == AXUIElementGetTypeID() } ?? false
        }
        role = values[kAXRoleAttribute] as? String
        subrole = values[kAXSubroleAttribute] as? String
        title = values[kAXTitleAttribute] as? String
        document = values[kAXDocumentAttribute] as? String
        if let p = values[kAXPositionAttribute], CFGetTypeID(p) == AXValueGetTypeID(),
           let s = values[kAXSizeAttribute], CFGetTypeID(s) == AXValueGetTypeID() {
            var origin = CGPoint.zero, size = CGSize.zero
            if AXValueGetValue(p as! AXValue, .cgPoint, &origin), AXValueGetValue(s as! AXValue, .cgSize, &size) {
                frame = CGRect(origin: origin, size: size)
            }
        }
        isMinimized = flag(kAXMinimizedAttribute)
        isFullscreen = flag("AXFullScreen")
        isModal = flag(kAXModalAttribute)
        hasCloseButton = hasElement(kAXCloseButtonAttribute)
        hasResizeControls = hasElement(kAXMinimizeButtonAttribute) || hasElement(kAXZoomButtonAttribute)
    }
}
