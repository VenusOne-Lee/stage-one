import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Keeps windows out of the strip's lane (SO-031).
public enum LaneGuard {
    /// Returns the corrected frame if `frame` intrudes into the lane, or nil if it is fine.
    /// The window is moved out first; if it is too big for the usable area it is shrunk,
    /// but never below `minSize`.
    public static func correction(for frame: CGRect, in layout: ScreenLayout,
                                  minSize: CGSize = .zero, tolerance: CGFloat = 1) -> CGRect? {
        guard layout.mode == .reserve else { return nil }
        // A window over the menu bar as well is full screen, or on its way there.
        if layout.visibleFrame != layout.frame, frame.insetBy(dx: -1, dy: -1).contains(layout.frame) { return nil }
        if let half = macOSHalf(frame, in: layout.visibleFrame) {
            let target = half.frame(in: layout.usableFrame, minSize: minSize)
            return target == frame.rounded() ? nil : target
        }
        let lane = layout.lane.insetBy(dx: tolerance, dy: tolerance)
        guard frame.intersects(lane) else { return nil }
        // Only care about windows that are mostly on this display.
        guard frame.overlapArea(with: layout.frame) > 0 else { return nil }
        let usable = layout.usableFrame
        var target = frame
        target.size.width = max(min(frame.width, usable.width), minSize.width)
        target.size.height = max(min(frame.height, usable.height), minSize.height)
        // Shift inside the usable area on each axis that fits.
        if target.width <= usable.width {
            target.origin.x = min(max(target.minX, usable.minX), usable.maxX - target.width)
        } else {
            // minSize keeps it wider than the usable area: hug the side away from the strip.
            target.origin.x = layout.stripEdge == .right ? usable.maxX - target.width : usable.minX
        }
        if target.height <= usable.height {
            target.origin.y = min(max(target.minY, usable.minY), usable.maxY - target.height)
        } else {
            // Always from the top: macOS won't let a title bar go above the menu bar.
            target.origin.y = usable.minY
        }
        target = target.rounded()
        return target == frame.rounded() ? nil : target
    }

    /// The half macOS's own tiling put a window in. It halves the whole screen, strip included,
    /// so two tiled windows would overlap once one of them moves out of the lane.
    static func macOSHalf(_ f: CGRect, in visible: CGRect, tolerance: CGFloat = 12) -> SnapZone? {
        func near(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) <= tolerance }
        guard near(f.minY, visible.minY), near(f.maxY, visible.maxY) else { return nil }
        if near(f.minX, visible.minX), near(f.maxX, visible.midX) { return .leftHalf }
        if near(f.minX, visible.midX), near(f.maxX, visible.maxX) { return .rightHalf }
        return nil
    }
}

/// Stops the lane guard from fighting an app that keeps putting its window back (SO-156):
/// a few tries further and further apart, then it leaves the window alone for a while.
public struct CorrectionLimiter: Sendable {
    public enum Verdict: Sendable, Equatable {
        case go
        case wait(TimeInterval)
        case giveUp
    }

    /// Seconds to leave before the second and third try.
    static let spacing: [TimeInterval] = [0.5, 2]
    /// A window that behaved for this long starts over.
    static let forget: TimeInterval = 5
    static let rest: TimeInterval = 30

    private var tries: [UInt32: (count: Int, last: TimeInterval)] = [:]

    public init() {}

    public mutating func attempt(_ id: UInt32, now: TimeInterval) -> Verdict {
        guard let t = tries[id] else {
            tries[id] = (1, now)
            return .go
        }
        let since = now - t.last
        let gaveUp = t.count > Self.spacing.count
        if since >= (gaveUp ? Self.rest : Self.forget) {
            tries[id] = (1, now)
            return .go
        }
        if gaveUp { return .giveUp }
        let gap = Self.spacing[t.count - 1]
        if since < gap { return .wait(gap - since) }
        tries[id] = (t.count + 1, now)
        return .go
    }

    /// The user moved the window, or it's gone.
    public mutating func reset(_ id: UInt32) { tries[id] = nil }
}
