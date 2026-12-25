import AppKit
import ApplicationServices
import StageOneCore

/// Display identity and geometry in the top-left global space.
@MainActor
public enum Displays {
    /// While displays reconfigure, `NSScreen.screens` can be empty for a moment; the last known values stand in.
    private static var lastPrimaryHeight: CGFloat = 0
    private static var lastUnion = CGRect.null

    /// Height of the menu bar display, used to flip AppKit frames.
    public static var primaryHeight: CGFloat {
        let screens = NSScreen.screens
        if let primary = screens.first(where: { $0.frame.origin == .zero }) ?? screens.first {
            lastPrimaryHeight = primary.frame.height
        } else if lastPrimaryHeight == 0 {
            lastPrimaryHeight = CGDisplayBounds(CGMainDisplayID()).height
        }
        return lastPrimaryHeight
    }

    public static func cgID(of screen: NSScreen) -> CGDirectDisplayID {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }

    /// Ids of the connected displays; asking the system for each window would be slow.
    private static var ids: [CGDirectDisplayID: String] = [:]

    /// Stable id across reboots and ports: vendor-model-serial, falling back to the display number.
    /// Identical monitors get a "#2" suffix (see `DisplayIdentity`).
    public static func stableID(of screen: NSScreen) -> String {
        let id = cgID(of: screen)
        if let known = ids[id] { return known }
        assignIDs()
        return ids[id] ?? baseID(id)
    }

    /// Forgets cached ids after the displays changed.
    public static func refresh() { ids = [:] }

    private static func assignIDs() {
        let screens = NSScreen.screens
        let connected = screens.map { screen in
            let id = cgID(of: screen)
            return DisplayIdentity.Connected(base: baseID(id), uuid: uuid(id), origin: screen.frame.origin)
        }
        let key = "displaySlots"
        let saved = UserDefaults.standard.dictionary(forKey: key) as? [String: [String]] ?? [:]
        var slots = saved
        let names = DisplayIdentity.assign(connected, slots: &slots)
        if slots != saved { UserDefaults.standard.set(slots, forKey: key) }
        for (screen, name) in zip(screens, names) { ids[cgID(of: screen)] = name }
    }

    private static func baseID(_ id: CGDirectDisplayID) -> String {
        let v = CGDisplayVendorNumber(id), m = CGDisplayModelNumber(id), s = CGDisplaySerialNumber(id)
        if v == 0 && m == 0 { return "display-\(id)" }
        return String(format: "%X-%X-%X", v, m, s)
    }

    private static func uuid(_ id: CGDirectDisplayID) -> String? {
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(nil, uuid) as String?
    }

    public static func frame(of screen: NSScreen) -> CGRect {
        CoordinateSpace.flip(screen.frame, primaryHeight: primaryHeight)
    }

    public static func visibleFrame(of screen: NSScreen) -> CGRect {
        CoordinateSpace.flip(screen.visibleFrame, primaryHeight: primaryHeight)
    }

    /// The screen holding most of `rect` (top-left space).
    public static func screen(for rect: CGRect) -> NSScreen? {
        NSScreen.screens.max { frame(of: $0).overlapArea(with: rect) < frame(of: $1).overlapArea(with: rect) }
            .flatMap { frame(of: $0).overlapArea(with: rect) > 0 ? $0 : nil }
            ?? NSScreen.screens.first { frame(of: $0).contains(rect.center) }
    }

    public static func screen(withID id: String) -> NSScreen? {
        NSScreen.screens.first { stableID(of: $0) == id }
    }

    /// Union of all display frames, used to pick the off-screen parking spot.
    public static var union: CGRect {
        let now = NSScreen.screens.map(frame(of:)).reduce(CGRect.null) { $0.union($1) }
        if !now.isNull { lastUnion = now }
        return lastUnion.isNull ? CGDisplayBounds(CGMainDisplayID()) : lastUnion
    }

    private static let dockDefaults = UserDefaults(suiteName: "com.apple.dock")

    /// Which edge the Dock is on, read from the Dock's preferences.
    public static var dockEdge: ScreenEdge {
        let o = dockDefaults?.string(forKey: "orientation") ?? "bottom"
        return ScreenEdge(rawValue: o) ?? .bottom
    }
}
