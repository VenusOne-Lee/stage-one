import AppKit
import ApplicationServices
import StageOneCore

/// An AXUIElement seen as a `TextNode`. AXUIElement is a CF type that is safe to use
/// from any thread, so the wrapper is marked Sendable.
struct AXNode: TextNode, @unchecked Sendable {
    let element: AXUIElement

    /// The timeout is per element and children don't inherit it, so every node sets its own.
    init(element: AXUIElement) {
        self.element = element
        AXUIElementSetMessagingTimeout(element, WindowText.messagingTimeout)
    }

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
    /// Time budget for finding the window's web address.
    static let urlBudget: TimeInterval = 0.1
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

        // An app that doesn't answer the first question is hung: give up on its text now.
        var role: CFTypeRef?
        guard AXUIElementCopyAttributeValue(i.element, kAXRoleAttribute as CFString, &role) == .success else { return ctx }

        // Chromium and Electron build their accessibility tree only when asked, as screen readers do.
        let enhanced = AX.bool(appElement, "AXEnhancedUserInterface")
        AX.setBool(appElement, "AXManualAccessibility", true)
        if enhanced == false { AX.setBool(appElement, "AXEnhancedUserInterface", true) }
        defer { if enhanced == false { AX.setBool(appElement, "AXEnhancedUserInterface", false) } }

        if let doc = AX.string(i.element, kAXDocumentAttribute), let url = URL(string: doc), url.isFileURL {
            ctx.path = url.path
        }
        ctx.url = webURL(in: i.element)
        ctx.selection = selectedText(app: appElement, in: i.element)

        let deadline = Date().addingTimeInterval(budget)
        let result = TextCollector.collect(AXNode(element: i.element), limits: limits) { Date() > deadline }
        ctx.text = result.text.isEmpty ? nil : result.text
        ctx.truncated = result.truncated
        return ctx
    }

    /// The address of the first web area in the window (browsers and web views).
    static func webURL(in window: AXUIElement) -> String? {
        let deadline = Date().addingTimeInterval(urlBudget)
        var queue = [window]
        var seen = 0
        while !queue.isEmpty, seen < 400, Date() < deadline {
            let el = queue.removeFirst()
            AXUIElementSetMessagingTimeout(el, messagingTimeout)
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

    /// The focused element's selection, when it is in this window and not a password field.
    /// Focus belongs to the app, so without the window check a selection in a private window
    /// would end up in the card of the app's other windows.
    static func selectedText(app: AXUIElement, in window: AXUIElement) -> String? {
        guard let focused = AX.attribute(app, kAXFocusedUIElementAttribute, as: AnyObject.self),
              CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
        let el = focused as! AXUIElement
        AXUIElementSetMessagingTimeout(el, messagingTimeout)
        guard let owner = AX.attribute(el, kAXWindowAttribute, as: AnyObject.self), CFEqual(owner, window) else { return nil }
        if AX.string(el, kAXSubroleAttribute) == "AXSecureTextField" || AX.string(el, kAXRoleAttribute) == "AXSecureTextField" {
            return nil
        }
        guard let s = AX.string(el, kAXSelectedTextAttribute)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !s.isEmpty else { return nil }
        return String(s.prefix(4_000))
    }
}
