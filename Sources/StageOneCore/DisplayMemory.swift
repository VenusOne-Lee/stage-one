import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// The connected displays and where they sit. The display with the menu bar comes first.
public struct DisplaySetup: Codable, Sendable, Equatable {
    public struct Display: Codable, Sendable, Equatable {
        public var id: String
        public var frame: CGRect
        /// Where windows may live. Changes with the Dock and the strip, so it isn't part of the setup's identity.
        public var usable: CGRect

        public init(id: String, frame: CGRect, usable: CGRect) {
            self.id = id; self.frame = frame; self.usable = usable
        }
    }

    public var displays: [Display]

    public init(displays: [Display] = []) { self.displays = displays }

    public var ids: Set<String> { Set(displays.map(\.id)) }

    public var usableAreas: [String: CGRect] {
        Dictionary(displays.map { ($0.id, $0.usable) }, uniquingKeysWith: { a, _ in a })
    }

    /// Same displays in the same places.
    public func matches(_ other: DisplaySetup) -> Bool {
        let mine = Dictionary(displays.map { ($0.id, $0.frame) }, uniquingKeysWith: { a, _ in a })
        let theirs = Dictionary(other.displays.map { ($0.id, $0.frame) }, uniquingKeysWith: { a, _ in a })
        return mine == theirs
    }

    public func display(id: String) -> Display? { displays.first { $0.id == id } }

    /// The display holding most of `frame`, or nil when it's on none of them.
    public func display(of frame: CGRect) -> Display? {
        let scored = displays.map { ($0, $0.frame.overlapArea(with: frame)) }
        guard let best = scored.max(by: { $0.1 < $1.1 }), best.1 > 0 else { return nil }
        return best.0
    }
}

/// Where every window was in one display setup. Frames of parked windows are their return frames.
public struct DisplayArrangement: Codable, Sendable, Equatable {
    public var setup: DisplaySetup
    public var windows: [WindowSnapshot]

    public init(setup: DisplaySetup = DisplaySetup(), windows: [WindowSnapshot] = []) {
        self.setup = setup; self.windows = windows
    }

    /// Adds the windows `older` knew that still exist but can't be seen right now
    /// (on another Space, minimised, full screen).
    public func keeping(_ older: DisplayArrangement?, alive: Set<UInt32>) -> DisplayArrangement {
        guard let older else { return self }
        let mine = Set(windows.map(\.windowID))
        var out = self
        out.windows += older.windows.filter { alive.contains($0.windowID) && !mine.contains($0.windowID) }
            .map { w in
                var w = w
                w.frame = DisplayRestore.fit(w.frame, from: older.setup, to: setup)
                return w
            }
        return out
    }

    /// The same arrangement after the displays or their usable areas changed.
    public func fitted(to new: DisplaySetup) -> DisplayArrangement {
        var out = self
        for i in out.windows.indices { out.windows[i].frame = DisplayRestore.fit(windows[i].frame, from: setup, to: new) }
        out.setup = new
        return out
    }
}

/// What Stage One remembers per display setup (SO-153). Saved as `displays.json`.
public struct DisplayMemory: Codable, Sendable, Equatable {
    /// Setups kept; the least recently used go first.
    public static let limit = 8

    /// Most recently used first.
    public private(set) var arrangements: [DisplayArrangement] = []
    /// Where windows sat right after the last display change settled. A window that is no
    /// longer there was moved by the user since.
    public var placed: DisplayArrangement?

    public init() {}

    public mutating func record(_ a: DisplayArrangement) {
        guard !a.setup.displays.isEmpty else { return }
        arrangements.removeAll { $0.setup.matches(a.setup) }
        arrangements.insert(a, at: 0)
        if arrangements.count > Self.limit { arrangements.removeLast(arrangements.count - Self.limit) }
    }

    public func arrangement(exactly setup: DisplaySetup) -> DisplayArrangement? {
        arrangements.first { $0.setup.matches(setup) }
    }

    /// The arrangement for `setup`, else the latest one with the same displays in other places.
    public func arrangement(for setup: DisplaySetup) -> DisplayArrangement? {
        arrangement(exactly: setup) ?? arrangements.first { $0.setup.ids == setup.ids }
    }
}

/// Decides where windows go after displays changed or the Mac woke up.
public enum DisplayRestore {
    /// A window as it is now, which may be wherever macOS dropped it.
    public struct Live: Sendable {
        /// `frame` is the return frame for a parked window.
        public var snapshot: WindowSnapshot
        public var parked: Bool

        public init(snapshot: WindowSnapshot, parked: Bool) {
            self.snapshot = snapshot; self.parked = parked
        }
    }

    public struct Plan: Sendable, Equatable {
        public var frames: [UInt32: CGRect] = [:]
        /// Windows going back to where this setup remembers them.
        public var restored: Set<UInt32> = []
        /// Windows whose display is gone, folded onto the main one.
        public var folded: Set<UInt32> = []
        /// Remembered windows that can't be seen yet (another Space, minimised); place them when they appear.
        public var later: [WindowSnapshot] = []

        public init() {}
    }

    /// How far a window may drift (terminals snap to character cells) and still count as untouched.
    public static let tolerance: CGFloat = 8
    /// After waking, how long to wait for a display that was there before sleep.
    public static let wakeGrace: TimeInterval = 5

    /// False while a change is still in progress: no displays at all, or a display that was
    /// connected before sleep and hasn't come back yet.
    public static func isSettled(last: DisplaySetup, now: DisplaySetup, sinceWake: TimeInterval?) -> Bool {
        if now.displays.isEmpty { return false }
        if let sinceWake, sinceWake < wakeGrace, !last.ids.isSubset(of: now.ids) { return false }
        return true
    }

    /// - Parameters:
    ///   - last: the last good arrangement, captured before the displays changed.
    ///   - alive: every window that exists, visible to Stage One or not.
    ///   - laidOut: windows in groups with a layout. The layout sets their frames, so a new
    ///     frame doesn't mean the user moved them.
    public static func plan(last: DisplayArrangement, memory: DisplayMemory, now: DisplaySetup, live: [Live],
                            alive: Set<UInt32> = [], laidOut: Set<UInt32> = []) -> Plan {
        var plan = Plan()
        guard let main = now.displays.first else { return plan }
        let snapshots = live.map(\.snapshot)
        let before = sameWindows(last.windows, snapshots)
        let same = last.setup.matches(now)

        let home: DisplayArrangement?
        if same {
            home = nil
        } else if last.setup.ids == now.ids {
            // Moved or resized displays: only an exact memory beats adapting the current frames.
            home = memory.arrangement(exactly: now)
        } else {
            home = memory.arrangement(for: now)
        }
        var homes: [UInt32: CGRect] = [:]
        var placed: [UInt32: CGRect] = [:]
        if let home {
            homes = sameWindows(home.windows, snapshots).merging(relaunched(home.windows, snapshots)) { a, _ in a }
        }
        if let p = memory.placed, p.setup.matches(last.setup) {
            placed = Dictionary(p.windows.map { ($0.windowID, $0.frame) }, uniquingKeysWith: { a, _ in a })
        }

        for w in live {
            let id = w.snapshot.windowID
            let old = before[id]
            if let home, let frame = homes[id],
               laidOut.contains(id) || !moved(from: placed[id], to: old) {
                plan.frames[id] = fit(frame, from: home.setup, to: now)
                plan.restored.insert(id)
            } else if let frame = old ?? (w.parked ? w.snapshot.frame : nil) {
                plan.frames[id] = fit(frame, from: last.setup, to: now)
                if let d = last.setup.display(of: frame), !now.ids.contains(d.id) { plan.folded.insert(id) }
            } else if now.display(of: w.snapshot.frame) == nil {
                plan.frames[id] = w.snapshot.frame.clamped(to: main.usable).rounded()
            }
        }

        if let home {
            let seen = Set(snapshots.map(\.windowID))
            let lastFrames = Dictionary(last.windows.map { ($0.windowID, $0.frame) }, uniquingKeysWith: { a, _ in a })
            for var w in home.windows where alive.contains(w.windowID) && !seen.contains(w.windowID) {
                guard !moved(from: placed[w.windowID], to: lastFrames[w.windowID]) else { continue }
                w.frame = fit(w.frame, from: home.setup, to: now)
                plan.later.append(w)
            }
        }
        return plan
    }

    /// Carries a frame from one setup to another: unchanged when its display is unchanged, remapped
    /// when the display's area changed, folded onto the main display when it's gone.
    public static func fit(_ frame: CGRect, from old: DisplaySetup, to new: DisplaySetup) -> CGRect {
        guard let main = new.displays.first else { return frame }
        guard let was = old.display(of: frame) else {
            return new.display(of: frame) == nil ? frame.clamped(to: main.usable).rounded() : frame
        }
        guard let now = new.display(id: was.id) else { return DisplayFold.fold(frame, from: was.usable, to: main.usable) }
        return now.usable == was.usable ? frame : Reflow.remap(frame, from: was.usable, to: now.usable)
    }

    /// Whether the user moved or resized a window. Unknown counts as not moved.
    static func moved(from placed: CGRect?, to now: CGRect?) -> Bool {
        guard let placed, let now else { return false }
        return !isClose(placed, now, within: tolerance)
    }

    public static func isClose(_ a: CGRect, _ b: CGRect, within t: CGFloat) -> Bool {
        abs(a.minX - b.minX) <= t && abs(a.minY - b.minY) <= t && abs(a.maxX - b.maxX) <= t && abs(a.maxY - b.maxY) <= t
    }

    /// True when a parked window can be seen: more than a sliver of it is on a display.
    public static func isShowing(_ frame: CGRect, on screens: [CGRect]) -> Bool {
        screens.contains {
            let i = $0.intersection(frame)
            return !i.isNull && i.width > 44 && i.height > 44
        }
    }

    /// Saved frames by live window id, for windows that are still the same window. The process
    /// is checked too, because window ids are reused after a restart.
    static func sameWindows(_ saved: [WindowSnapshot], _ live: [WindowSnapshot]) -> [UInt32: CGRect] {
        let byID = Dictionary(saved.map { ($0.windowID, $0) }, uniquingKeysWith: { a, _ in a })
        var out: [UInt32: CGRect] = [:]
        for w in live {
            if let s = byID[w.windowID], s.pid == w.pid, s.bundleID == w.bundleID { out[w.windowID] = s.frame }
        }
        return out
    }

    /// Saved frames for windows of apps that were relaunched since (or the Mac restarted), by identity.
    static func relaunched(_ saved: [WindowSnapshot], _ live: [WindowSnapshot]) -> [UInt32: CGRect] {
        func process(_ w: WindowSnapshot) -> String { "\(w.pid) \(w.bundleID)" }
        let running = Set(live.map(process)), known = Set(saved.map(process))
        let gone = saved.filter { !running.contains(process($0)) }
        let new = live.filter { !known.contains(process($0)) }
        guard !gone.isEmpty, !new.isEmpty else { return [:] }
        var out: [UInt32: CGRect] = [:]
        for m in IdentityMatcher.match(saved: gone.map { StageScene.Window($0) }, live: new).matches {
            out[m.windowID] = gone[m.savedIndex].frame
        }
        return out
    }
}
