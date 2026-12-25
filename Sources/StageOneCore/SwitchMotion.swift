import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// The switch motion: windows arrive at their final size and glide a short way in from the strip.
/// Position only, because resizing makes apps lay out their content again on every frame.
public enum SwitchMotion {
    public static let duration: TimeInterval = 0.2
    /// Larger groups jump.
    public static let maxWindows = 12
    static let distance: CGFloat = 48

    /// Where a window starts. The start never crosses an edge of the display that the final
    /// frame doesn't, so nothing flashes on a neighbouring display.
    public static func start(for final: CGRect, from edge: ScreenEdge, on display: CGRect) -> CGPoint {
        var p = final.origin
        switch edge {
        case .left: p.x = max(p.x - distance, min(p.x, display.minX))
        case .right: p.x = min(p.x + distance, max(p.x, display.maxX - final.width))
        case .top: p.y = max(p.y - distance, min(p.y, display.minY))
        case .bottom: p.y = min(p.y + distance, max(p.y, display.maxY - final.height))
        }
        return p
    }
}
