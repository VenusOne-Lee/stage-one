import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Per-stage layouts (SO-040).
public enum LayoutKind: String, Codable, Sendable, CaseIterable {
    case free, halves, focus, thirds, grid

    public var title: String {
        switch self {
        case .free: return "Free"
        case .halves: return "Halves"
        case .focus: return "Main + side"
        case .thirds: return "Thirds"
        case .grid: return "Grid"
        }
    }

    /// Accepts CLI spellings like "main", "main+side", "split".
    public init?(loose: String) {
        let s = loose.lowercased().replacingOccurrences(of: " ", with: "")
        switch s {
        case "free": self = .free
        case "halves", "half", "split": self = .halves
        case "focus", "main", "main+side", "mainside": self = .focus
        case "thirds", "third": self = .thirds
        case "grid": self = .grid
        default: return nil
        }
    }
}

public enum LayoutEngine {
    public static let gap: CGFloat = 8

    /// Frames for `count` windows in `area`. Returns nil for `.free` (keep frames).
    /// `minSizes` (by window, may be shorter than `count`) are respected by taking room from the
    /// other windows, or turning the layout on its side. Only when the windows can't all fit
    /// either way are they given less than their minimum.
    public static func frames(for kind: LayoutKind, count: Int, in area: CGRect, gap: CGFloat = gap,
                              minSizes: [CGSize] = []) -> [CGRect]? {
        if kind == .free { return count > 0 ? nil : [] }
        guard count > 0 else { return [] }
        let a = area.insetBy(dx: gap, dy: gap)
        let mins = (0..<count).map { i in
            minSizes.indices.contains(i) ? CGSize(width: minSizes[i].width.rounded(.up), height: minSizes[i].height.rounded(.up)) : .zero
        }
        if count == 1 { return [a.rounded()] }
        switch kind {
        case .free: return nil
        case .halves: return columns(a, weights: [1, 1], mins: mins, gap: gap)
        case .thirds: return columns(a, weights: [1, 1, 1], mins: mins, gap: gap)
        case .focus: return columns(a, weights: [0.62, 0.38], mins: mins, gap: gap)
        case .grid: return grid(a, mins: mins, gap: gap)
        }
    }

    /// One window per column, extra windows stacked in the last one. When minimum sizes don't
    /// fit side by side, the same arrangement is tried as rows.
    private static func columns(_ a: CGRect, weights: [CGFloat], mins: [CGSize], gap: CGFloat) -> [CGRect] {
        let upright = split(a, weights: weights, mins: mins, gap: gap)
        if upright.fits { return upright.frames }
        let turned = split(turn(a), weights: weights, mins: mins.map { CGSize(width: $0.height, height: $0.width) }, gap: gap)
        return turned.fits ? turned.frames.map(turn) : upright.frames
    }

    private static func turn(_ r: CGRect) -> CGRect { CGRect(x: r.minY, y: r.minX, width: r.height, height: r.width) }

    private static func split(_ a: CGRect, weights: [CGFloat], mins: [CGSize], gap: CGFloat) -> (frames: [CGRect], fits: Bool) {
        let n = min(weights.count, mins.count)
        let stack = Array(mins[(n - 1)...])
        let xs = share(a.minX, a.width, weights: Array(weights[..<n]),
                       mins: mins[..<(n - 1)].map(\.width) + [stack.map(\.width).max() ?? 0], gap: gap)
        let ys = share(a.minY, a.height, weights: stack.map { _ in 1 }, mins: stack.map(\.height), gap: gap)
        let singles = (0..<(n - 1)).map { rect(x: xs.spans[$0], y: (a.minY, a.maxY)) }
        let fits = xs.fits && ys.fits && mins[..<(n - 1)].allSatisfy { $0.height <= a.height }
        return (singles + ys.spans.map { rect(x: xs.spans[n - 1], y: $0) }, fits)
    }

    /// The most square grid whose rows and columns hold their windows' minimum sizes.
    private static func grid(_ a: CGRect, mins: [CGSize], gap: CGFloat) -> [CGRect] {
        let square = Int(Double(mins.count).squareRoot().rounded(.up))
        var first: [CGRect]?
        for cols in (1...mins.count).sorted(by: { (abs($0 - square), $1) < (abs($1 - square), $0) }) {
            let rows = (mins.count + cols - 1) / cols
            var widths = [CGFloat](repeating: 0, count: cols), heights = [CGFloat](repeating: 0, count: rows)
            for (i, m) in mins.enumerated() {
                widths[i % cols] = max(widths[i % cols], m.width)
                heights[i / cols] = max(heights[i / cols], m.height)
            }
            let xs = share(a.minX, a.width, weights: widths.map { _ in 1 }, mins: widths, gap: gap)
            let ys = share(a.minY, a.height, weights: heights.map { _ in 1 }, mins: heights, gap: gap)
            let frames = mins.indices.map { rect(x: xs.spans[$0 % cols], y: ys.spans[$0 / cols]) }
            if xs.fits && ys.fits { return frames }
            if first == nil { first = frames }
        }
        return first ?? []
    }

    /// Divides a length by weight. Slots below their minimum get the minimum, the rest share what's left.
    private static func share(_ start: CGFloat, _ length: CGFloat, weights: [CGFloat], mins: [CGFloat],
                              gap: CGFloat) -> (spans: [(CGFloat, CGFloat)], fits: Bool) {
        let room = max(0, length - gap * CGFloat(weights.count - 1))
        let needed = mins.reduce(CGFloat(0), +)
        var sizes: [CGFloat]
        if needed > room {
            sizes = mins.map { $0 * room / needed }
        } else {
            var pinned = Set<Int>()
            while true {
                let left = room - pinned.reduce(CGFloat(0)) { $0 + mins[$1] }
                let weight = weights.indices.reduce(CGFloat(0)) { pinned.contains($1) ? $0 : $0 + weights[$1] }
                sizes = weights.indices.map { pinned.contains($0) || weight <= 0 ? mins[$0] : left * weights[$0] / weight }
                let short = weights.indices.filter { !pinned.contains($0) && sizes[$0] < mins[$0] }
                if short.isEmpty { break }
                pinned.formUnion(short)
            }
        }
        var at = start
        let spans = sizes.map { size -> (CGFloat, CGFloat) in
            defer { at += size + gap }
            return (at, at + size)
        }
        return (spans, needed <= room)
    }

    /// Rounds edges rather than sizes, so neighbours never overlap by a pixel.
    private static func rect(x: (CGFloat, CGFloat), y: (CGFloat, CGFloat)) -> CGRect {
        let x0 = x.0.rounded(), y0 = y.0.rounded()
        return CGRect(x: x0, y: y0, width: x.1.rounded() - x0, height: y.1.rounded() - y0)
    }
}

/// SO-156: which window sits in which slot of a layout. Windows keep their slot while others
/// open, close or come to the front; new ones take the next free slot.
public enum LayoutSlots {
    public static func order(_ previous: [UInt32], windows: [UInt32]) -> [UInt32] {
        let live = Set(windows), known = Set(previous)
        return previous.filter { live.contains($0) } + windows.filter { !known.contains($0) }
    }
}

/// SO-043: where a new window goes on a Free stage: down and right of the front window,
/// starting over at the top left of the area when it would run off.
public enum Cascade {
    public static let step: CGFloat = 28

    public static func frame(for size: CGSize, after front: CGRect?, in area: CGRect, step: CGFloat = step) -> CGRect {
        let inset = area.insetBy(dx: LayoutEngine.gap, dy: LayoutEngine.gap)
        let w = min(size.width, inset.width), h = min(size.height, inset.height)
        var origin = front.map { CGPoint(x: $0.minX + step, y: $0.minY + step) } ?? CGPoint(x: inset.minX, y: inset.minY)
        if origin.x + w > area.maxX || origin.y + h > area.maxY || origin.x < area.minX || origin.y < area.minY {
            origin = CGPoint(x: inset.minX, y: inset.minY)
        }
        return CGRect(origin: origin, size: CGSize(width: w, height: h)).rounded()
    }
}

/// Edge snapping (SO-041).
public enum SnapZone: Sendable, Equatable {
    case leftHalf, rightHalf, fill

    /// Pointer within `threshold` of an edge of the usable area picks a zone.
    public static func zone(for point: CGPoint, in usable: CGRect, threshold: CGFloat = 6) -> SnapZone? {
        guard usable.insetBy(dx: -threshold * 4, dy: -threshold * 4).contains(point) else { return nil }
        if point.x <= usable.minX + threshold { return .leftHalf }
        if point.x >= usable.maxX - threshold { return .rightHalf }
        if point.y <= usable.minY + threshold { return .fill }
        return nil
    }

    /// The zone on a real display. Only outer edges count: an edge shared with another display
    /// is just the way there. Where macOS tiles by itself, Stage One doesn't offer a second ghost.
    public static func zone(for point: CGPoint, in layout: ScreenLayout, displays: [CGRect], native: NativeTiling,
                            threshold: CGFloat = 6) -> SnapZone? {
        let usable = layout.usableFrame, frame = layout.frame
        let stripOnTop = layout.mode == .reserve && layout.stripEdge == .top
        // The pointer can go on into the menu bar, which is taller than the reach on notched Macs.
        let p = stripOnTop ? point : CGPoint(x: point.x, y: max(point.y, usable.minY))
        guard let hit = Self.zone(for: p, in: usable, threshold: threshold) else { return nil }
        let atScreenEdge: Bool
        let beyond: CGPoint
        let tiledByMacOS: Bool
        switch hit {
        case .leftHalf:
            atScreenEdge = usable.minX <= frame.minX + 1
            beyond = CGPoint(x: frame.minX - 2, y: point.y)
            tiledByMacOS = native.sides
        case .rightHalf:
            atScreenEdge = usable.maxX >= frame.maxX - 1
            beyond = CGPoint(x: frame.maxX + 2, y: point.y)
            tiledByMacOS = native.sides
        case .fill:
            atScreenEdge = !stripOnTop
            beyond = CGPoint(x: point.x, y: frame.minY - 2)
            tiledByMacOS = native.top
        }
        guard atScreenEdge else { return hit }
        let shared = displays.contains { $0.contains(beyond) }
        return tiledByMacOS || shared ? nil : hit
    }

    /// A window that can't shrink to the zone grows inwards, never off the screen.
    public func frame(in usable: CGRect, gap: CGFloat = LayoutEngine.gap, minSize: CGSize = .zero) -> CGRect {
        let a = usable.insetBy(dx: gap, dy: gap)
        let half = min(max((a.width - gap) / 2, minSize.width), a.width)
        switch self {
        case .leftHalf: return CGRect(x: a.minX, y: a.minY, width: half, height: a.height).rounded()
        case .rightHalf: return CGRect(x: a.maxX - half, y: a.minY, width: half, height: a.height).rounded()
        case .fill: return a.rounded()
        }
    }
}

/// Which edges macOS tiles by itself when a window is dragged there (System Settings › Desktop & Dock).
public struct NativeTiling: Sendable, Equatable {
    public var sides: Bool
    public var top: Bool

    public init(sides: Bool, top: Bool) {
        self.sides = sides
        self.top = top
    }
}
