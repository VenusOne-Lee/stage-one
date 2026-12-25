import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

// SO-141: the pure parts of Stageshot: the ⌥⌥ detector, the picture sheet layout and
// which saved stageshots to keep.

/// Spots a double tap of ⌥ on its own: two clean presses within `window` seconds,
/// with no key and no other modifier in between.
public struct DoubleTapDetector: Sendable {
    public var window: TimeInterval
    private var optionDown = false
    private var downAt: TimeInterval = 0
    private var clean = true
    private var lastTap: TimeInterval?

    public init(window: TimeInterval = 0.35) { self.window = window }

    /// A modifier change. `option` is whether ⌥ is held; `others` whether ⇧, ⌃, ⌘ or fn are.
    /// Returns true when this event completes a double tap.
    public mutating func flagsChanged(option: Bool, others: Bool, at time: TimeInterval) -> Bool {
        if others {
            reset()
            clean = false
            optionDown = option
            return false
        }
        if option && !optionDown {
            optionDown = true
            downAt = time
            clean = true
            return false
        }
        if !option && optionDown {
            optionDown = false
            guard clean, time - downAt <= window else { reset(); return false }
            if let last = lastTap, time - last <= window {
                lastTap = nil
                return true
            }
            lastTap = time
            return false
        }
        if !option { clean = true }
        return false
    }

    /// Any key press cancels a tap in progress (⌥1 switches groups, it isn't a tap).
    public mutating func keyDown() {
        reset()
        clean = false
    }

    private mutating func reset() { lastTap = nil }
}

/// Lays window pictures out on one sheet: a grid of equal cells, each picture fitted
/// inside its cell, centred, keeping its shape.
public enum SheetLayout {
    public struct Result: Sendable, Equatable {
        public var size: CGSize
        public var frames: [CGRect]
    }

    public static func layout(for sizes: [CGSize], width: CGFloat = 1600, gutter: CGFloat = 24) -> Result {
        guard !sizes.isEmpty else { return Result(size: CGSize(width: width, height: gutter * 2), frames: []) }
        let columns = Int(Double(sizes.count).squareRoot().rounded(.up))
        let rows = (sizes.count + columns - 1) / columns
        let cellW = (width - gutter * CGFloat(columns + 1)) / CGFloat(columns)
        let cellH = (cellW * 0.66).rounded()
        var frames: [CGRect] = []
        for (i, s) in sizes.enumerated() {
            let col = i % columns, row = i / columns
            let cell = CGRect(x: gutter + CGFloat(col) * (cellW + gutter), y: gutter + CGFloat(row) * (cellH + gutter),
                              width: cellW, height: cellH)
            frames.append(fit(s, in: cell))
        }
        return Result(size: CGSize(width: width, height: gutter + CGFloat(rows) * (cellH + gutter)), frames: frames)
    }

    static func fit(_ s: CGSize, in cell: CGRect) -> CGRect {
        guard s.width > 0, s.height > 0 else { return cell }
        let scale = min(cell.width / s.width, cell.height / s.height)
        let w = s.width * scale, h = s.height * scale
        return CGRect(x: cell.midX - w / 2, y: cell.midY - h / 2, width: w, height: h)
    }
}

/// Saved stageshots live in folders named by time; keep the newest `keep` from the last day.
public enum StageshotStore {
    public static let keep = 10
    public static let maxAge: TimeInterval = 24 * 60 * 60

    /// Folder name for a capture time, sortable: 2026-12-25T16-20-05Z.
    public static func folderName(for date: Date) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(format: "%04d-%02d-%02dT%02d-%02d-%02dZ", c.year!, c.month!, c.day!, c.hour!, c.minute!, c.second!)
    }

    /// The folders to delete, given each folder's name and capture time.
    public static func prune(_ folders: [(name: String, date: Date)], now: Date,
                             keep: Int = keep, maxAge: TimeInterval = maxAge) -> [String] {
        folders.sorted { $0.date > $1.date }.enumerated()
            .filter { $0.offset >= keep || now.timeIntervalSince($0.element.date) > maxAge }
            .map(\.element.name)
    }
}
