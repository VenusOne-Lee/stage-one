import AppKit
import ApplicationServices
import StageOneCore

/// An AXUIElement seen as a `TextNode`. AXUIElement is a CF type that is safe to use
/// from any thread, so the wrapper is marked Sendable.
struct AXNode: TextNode, @unchecked Sendable {
    let element: AXUIElement

    var role: String? { AX.string(element, kAXRoleAttribute) }
    var subrole: String? { AX.string(element, kAXSubroleAttribute) }
    var value: String? {
        guard let v = AX.attribute(element, kAXValueAttribute, as: AnyObject.self) else { return nil }
        if let s = v as? String { return s }
        if let a = v as? NSAttributedString { return a.string }
        return nil
    }
    var title: String? { AX.string(element, kAXTitleAttribute) ?? AX.string(element, kAXDescriptionAttribute) }
    var isHidden: Bool { AX.bool(element, "AXHidden") ?? false }
    func children() -> [AXNode] { AX.children(element).map(AXNode.init) }
}

/// SO-140: reads a window's text, path, URL and selection through Accessibility.
public enum WindowText {
    /// Per-window time budget for the text walk.
    public static let budget: TimeInterval = 0.15
    /// How long one Accessibility call may wait on a busy app.
    public static let messagingTimeout: Float = 0.25

    /// Reads a tracked window off the main actor. A hung app costs at most one window's text.
    @MainActor
    public static func read(_ w: TrackedWindow, limits: TextCollector.Limits = .standard) async -> WindowContext {
        let input = Input(element: w.element, pid: w.pid, app: w.app?.localizedName ?? w.bundleID,
                          bundleID: w.bundleID, title: w.title)
        let trusted = AXIsProcessTrusted()
        return await Task.detached(priority: .userInitiated) {
            read(input, trusted: trusted, limits: limits)
        }.value
    }

    struct Input: @unchecked Sendable {
        let element: AXUIElement
        let pid: pid_t
        let app: String
        let bundleID: String
        let title: String
    }

    nonisolated static func read(_ i: Input, trusted: Bool, limits: TextCollector.Limits) -> WindowContext {
        var ctx = WindowContext(app: i.app, bundleID: i.bundleID, title: i.title)
        guard trusted else { return ctx }

        let appElement = AXUIElementCreateApplication(i.pid)
        AXUIElementSetMessagingTimeout(appElement, messagingTimeout)
        AXUIElementSetMessagingTimeout(i.element, messagingTimeout)

        // Chromium and Electron build their accessibility tree only when asked, as screen readers do.
        let enhanced = AX.bool(appElement, "AXEnhancedUserInterface")
        AX.setBool(appElement, "AXManualAccessibility", true)
        if enhanced == false { AX.setBool(appElement, "AXEnhancedUserInterface", true) }
        defer { if enhanced == false { AX.setBool(appElement, "AXEnhancedUserInterface", false) } }

        if let doc = AX.string(i.element, kAXDocumentAttribute), let url = URL(string: doc), url.isFileURL {
            ctx.path = url.path
        }
        ctx.url = webURL(in: i.element)
        ctx.selection = selectedText(app: appElement)

        let deadline = Date().addingTimeInterval(budget)
        let result = TextCollector.collect(AXNode(element: i.element), limits: limits) { Date() > deadline }
        ctx.text = result.text.isEmpty ? nil : result.text
        ctx.truncated = result.truncated
        return ctx
    }

    /// The address of the first web area in the window (browsers and web views).
    static func webURL(in window: AXUIElement) -> String? {
        var queue = [window]
        var seen = 0
        while !queue.isEmpty, seen < 400 {
            let el = queue.removeFirst()
            seen += 1
            if AX.string(el, kAXRoleAttribute) == "AXWebArea" {
                if let u = AX.attribute(el, kAXURLAttribute, as: NSURL.self) { return (u as URL).absoluteString }
                if let s = AX.string(el, kAXURLAttribute) { return s }
                return nil
            }
            queue.append(contentsOf: AX.children(el))
        }
        return nil
    }

    /// The focused element's selection, when it is in this app and not a password field.
    static func selectedText(app: AXUIElement) -> String? {
        guard let focused = AX.attribute(app, kAXFocusedUIElementAttribute, as: AnyObject.self),
              CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
        let el = focused as! AXUIElement
        if AX.string(el, kAXSubroleAttribute) == "AXSecureTextField" || AX.string(el, kAXRoleAttribute) == "AXSecureTextField" {
            return nil
        }
        guard let s = AX.string(el, kAXSelectedTextAttribute)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !s.isEmpty else { return nil }
        return String(s.prefix(4_000))
    }
}
