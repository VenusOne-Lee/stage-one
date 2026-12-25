import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// SO-152: decides which windows Stage One manages. Everything else is left where it is:
/// never grouped, moved or parked.
public enum WindowClassifier {
    /// What Accessibility and the window list say about a window.
    public struct Traits: Sendable, Equatable {
        public var role: String?
        public var subrole: String?
        public var size: CGSize
        /// The window server layer, 0 for normal windows.
        public var layer: Int
        public var isModal: Bool
        public var hasCloseButton: Bool
        /// A minimise or zoom button.
        public var hasResizeControls: Bool

        public init(role: String?, subrole: String?, size: CGSize, layer: Int = 0, isModal: Bool = false,
                    hasCloseButton: Bool = false, hasResizeControls: Bool = false) {
            self.role = role
            self.subrole = subrole
            self.size = size
            self.layer = layer
            self.isModal = isModal
            self.hasCloseButton = hasCloseButton
            self.hasResizeControls = hasResizeControls
        }
    }

    /// - Sheets, drawers and popovers don't have the window role.
    /// - Picture in picture and "always on top" windows sit above layer 0.
    /// - Dialogs and panels say so in their subrole.
    /// - Some Electron, Java and Qt apps give their main windows no subrole or an unknown one.
    ///   Those count when they have a real title bar, which tooltips and overlays don't.
    ///
    /// A managed window stays managed: apps change the subrole while minimising, and a parked
    /// window that dropped out here could never be brought back.
    public static func manages(_ w: Traits, alreadyManaged: Bool = false) -> Bool {
        if alreadyManaged { return w.role == nil || w.role == "AXWindow" }
        guard w.role == "AXWindow", w.layer == 0, w.size.width >= 40, w.size.height >= 40 else { return false }
        switch w.subrole {
        case "AXStandardWindow":
            return true
        case "AXDialog", "AXSystemDialog", "AXFloatingWindow", "AXSystemFloatingWindow":
            return false
        default:
            return !w.isModal && w.hasCloseButton && w.hasResizeControls
        }
    }
}

/// SO-152: telling a closed window from one that is only out of sight.
public enum WindowPresence {
    /// Many apps keep a window in memory after it's closed, so the window list still has it.
    /// Returns which of an app's `missing` windows (managed before, no longer reported by
    /// Accessibility) are closed. Only certain when the app reports no windows at all, isn't
    /// hidden, and none of its missing windows is on any Space: background tabs and windows on
    /// other Spaces are missing too. `spaces` returns nil when macOS can't say.
    public static func closed(missing: [UInt32], appReportsWindows: Bool, appHidden: Bool,
                              spaces: (UInt32) -> Set<UInt64>?) -> Set<UInt32> {
        guard !appReportsWindows, !appHidden, missing.allSatisfy({ spaces($0)?.isEmpty == true }) else { return [] }
        return Set(missing)
    }
}
