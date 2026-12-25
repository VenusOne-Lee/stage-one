import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Where parked windows go: hanging off a bottom corner of a display, with about 1pt still
/// showing so macOS leaves them there. Only the bottom corners work, because macOS keeps
/// title bars below the menu bar.
public enum ParkingCorner: Sendable, CaseIterable {
    case bottomRight, bottomLeft

    /// How far macOS may nudge a window up from its corner. It keeps the title bar on screen, and
    /// a title bar with a toolbar is tall: Finder's ends up 52pt above the edge.
    static let nudge: CGFloat = 160
    /// A strip this thin counts as hidden.
    static let hidden: CGFloat = 4

    func origin(for size: CGSize, on display: CGRect, sliver: CGFloat) -> CGPoint {
        switch self {
        case .bottomRight: return CGPoint(x: display.maxX - sliver, y: display.maxY - sliver)
        case .bottomLeft: return CGPoint(x: display.minX + sliver - size.width, y: display.maxY - sliver)
        }
    }

    /// The origin that hides a window. Prefers its own display, but takes another display's
    /// corner when the window would show on a neighbour. Nil without displays.
    public static func spot(for frame: CGRect, displays: [CGRect], sliver: CGFloat = 1) -> CGPoint? {
        guard let home = displays.indices.max(by: { closeness(frame, displays[$0]) < closeness(frame, displays[$1]) })
        else { return nil }
        var best: (origin: CGPoint, spill: CGFloat)?
        for i in [home] + displays.indices.filter({ $0 != home }) {
            for corner in allCases {
                let origin = corner.origin(for: frame.size, on: displays[i], sliver: sliver)
                let parked = CGRect(origin: origin, size: frame.size)
                let spill = displays.indices.filter { $0 != i }.reduce(CGFloat(0)) { $0 + displays[$1].overlapArea(with: parked) }
                if spill == 0 { return origin }
                if best.map({ spill < $0.spill }) ?? true { best = (origin, spill) }
            }
        }
        return best?.origin
    }

    /// True when a frame hangs off a bottom corner of some display and shows nowhere.
    public static func isParked(_ frame: CGRect, displays: [CGRect]) -> Bool {
        let atCorner = displays.contains { d in
            frame.minY >= d.maxY - nudge && frame.minY <= d.maxY + hidden
                && (abs(frame.minX - d.maxX) <= hidden || abs(frame.maxX - d.minX) <= hidden)
        }
        return atCorner && displays.allSatisfy { d in
            let shown = d.intersection(frame)
            return shown.isNull || min(shown.width, shown.height) <= hidden
        }
    }

    /// Overlap when the window is on the display, otherwise minus the distance between centres.
    private static func closeness(_ frame: CGRect, _ display: CGRect) -> CGFloat {
        let overlap = display.overlapArea(with: frame)
        if overlap > 0 { return overlap }
        let dx = frame.midX - display.midX, dy = frame.midY - display.midY
        return -(dx * dx + dy * dy).squareRoot()
    }
}
