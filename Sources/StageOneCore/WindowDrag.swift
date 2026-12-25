import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Where a dragged window can land in the strip (SO-022).
public enum StripTarget: Sendable, Equatable {
    case group(UUID)
    case newGroup
}

/// What letting go of a window means.
public enum DropAction: Sendable, Equatable {
    case nothing
    case strip(StripTarget)
    case snap(SnapZone)
    /// The window stays where it was let go, apart from being kept out of the strip's lane.
    case settle
}

/// SO-156: one window drag, from the first real move to the drop. The single place that
/// decides what a drop does: a strip tile beats a snap zone, which beats the lane.
public struct WindowDrag: Sendable {
    /// What a window's frame change means while the mouse button is down.
    public enum Motion: Sendable, Equatable {
        case still, move, resize
        /// The window moved by itself (its app moved it, not the pointer).
        case unrelated
    }

    /// Windows resize when grabbed this close to an edge.
    static let border: CGFloat = 5
    static let slop: CGFloat = 3

    public let windowID: UInt32
    /// The window's frame when the button went down.
    public let start: CGRect
    public var cancelled = false
    /// The snap zone the pointer started in. It stays off until the pointer has left it once,
    /// so nudging a window that already sits at an edge doesn't snap it.
    private var homeZone: SnapZone?

    public init(windowID: UInt32, start: CGRect, homeZone: SnapZone? = nil) {
        self.windowID = windowID
        self.start = start
        self.homeZone = homeZone
    }

    /// `grab` is where the button went down, `pointer` where it is now.
    public static func motion(from start: CGRect, to now: CGRect, grab: CGPoint, pointer: CGPoint) -> Motion {
        let moved = max(abs(now.minX - start.minX), abs(now.minY - start.minY))
        let resized = max(abs(now.width - start.width), abs(now.height - start.height))
        guard moved > slop || resized > 1 else { return .still }
        guard start.contains(grab) else { return .unrelated }
        // Checked by position too: an app can report the new origin before the new size.
        guard start.insetBy(dx: border, dy: border).contains(grab) else { return .resize }
        // macOS untiles a window as it's dragged away: the size changes first, the move follows.
        guard moved > slop else { return .still }
        if resized > 1 {
            // Left or top edge resize: the opposite edge stays put.
            let fromLeft = abs(now.width - start.width) > 1 && abs(now.maxX - start.maxX) <= 1
            let fromTop = abs(now.height - start.height) > 1 && abs(now.maxY - start.maxY) <= 1
            if fromLeft || fromTop { return .resize }
        }
        guard max(abs(pointer.x - grab.x), abs(pointer.y - grab.y)) > slop else { return .unrelated }
        return .move
    }

    /// The zone to offer now, or nil while the drag hasn't left the zone it started in.
    public mutating func armed(_ zone: SnapZone?) -> SnapZone? {
        if cancelled { return nil }
        if zone == homeZone { return nil }
        homeZone = nil
        return zone
    }

    public func drop(end: CGRect, target: StripTarget?, snap: SnapZone?) -> DropAction {
        let back = abs(end.minX - start.minX) <= Self.slop && abs(end.minY - start.minY) <= Self.slop
        if back { return .nothing }
        if cancelled { return .settle }
        if let target { return .strip(target) }
        if let snap { return .snap(snap) }
        return .settle
    }
}

/// Finds the strip tile under the pointer. Coordinates are the strip's own.
public enum StripHit {
    /// Tiles accept drops slightly outside their edges; between two tiles the nearest wins.
    public static func target(at p: CGPoint, tiles: [UUID: CGRect], newSlot: CGRect?, reach: CGFloat = 8) -> StripTarget? {
        var best: (target: StripTarget, distance: CGFloat)?
        func consider(_ target: StripTarget, _ r: CGRect) {
            let dx = max(r.minX - p.x, 0, p.x - r.maxX), dy = max(r.minY - p.y, 0, p.y - r.maxY)
            let d = (dx * dx + dy * dy).squareRoot()
            if d <= reach, d < (best?.distance ?? .infinity) { best = (target, d) }
        }
        for (id, r) in tiles { consider(.group(id), r) }
        if let newSlot { consider(.newGroup, newSlot) }
        return best?.target
    }
}

/// Remembers the size windows had before they were snapped, to give it back when they're dragged away.
public struct SnapMemory: Sendable {
    private struct Entry: Sendable { var original: CGSize; var snapped: CGSize }
    private var entries: [UInt32: Entry] = [:]

    public init() {}

    /// Snapping an already snapped window keeps the size it had before the first snap.
    public mutating func snapped(_ id: UInt32, from size: CGSize, to snapped: CGSize) {
        entries[id] = Entry(original: original(id, now: size) ?? size, snapped: snapped)
    }

    /// The app may settle on another size than it was asked for.
    public mutating func settled(_ id: UInt32, at size: CGSize) { entries[id]?.snapped = size }

    /// The size to give back, or nil if the window isn't snapped or was resized since.
    public func original(_ id: UInt32, now size: CGSize) -> CGSize? {
        guard let e = entries[id], abs(e.snapped.width - size.width) <= 2, abs(e.snapped.height - size.height) <= 2 else { return nil }
        return e.original
    }

    public mutating func keepOnly(_ ids: Set<UInt32>) { entries = entries.filter { ids.contains($0.key) } }

    /// `frame` at `size`, keeping the title bar under the pointer.
    public static func restored(_ frame: CGRect, to size: CGSize, pointer: CGPoint) -> CGRect {
        guard frame.width > 0 else { return CGRect(origin: frame.origin, size: size) }
        let along = max(0, min(1, (pointer.x - frame.minX) / frame.width))
        return CGRect(x: pointer.x - along * size.width, y: frame.minY, width: size.width, height: size.height).rounded()
    }
}

/// Spring-loading: holding a drag over a strip tile brings that stage forward.
public struct SpringLoad: Sendable {
    public static let dwell: TimeInterval = 0.6
    private var sprungAt: CGPoint?

    public init() {}

    public mutating func sprung(at p: CGPoint) { sprungAt = p }

    /// After a tile springs, the next one slides under the pointer. It mustn't spring too
    /// until the pointer has really moved.
    public mutating func canArm(at p: CGPoint, slop: CGFloat = 24) -> Bool {
        if let s = sprungAt, abs(p.x - s.x) <= slop, abs(p.y - s.y) <= slop { return false }
        sprungAt = nil
        return true
    }
}
