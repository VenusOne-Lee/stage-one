import Foundation

/// SO-150: a restore that stays open while apps reopen their windows, which after a login can
/// take minutes. It holds the saved windows that haven't turned up yet, matches them as they
/// appear, and says when to stop waiting. Times are seconds of uptime, so sleep doesn't count.
public struct RestoreSession: Sendable {
    /// A title that hasn't changed for this long is taken as final.
    public static let settle: TimeInterval = 6
    /// Titles that never stop changing (a terminal's, say) are taken as they are after this long.
    public static let maxSettle: TimeInterval = 20
    /// Gives up this long after the last sign of progress…
    public static let idleLimit: TimeInterval = 180
    /// …and at the latest this long after opening.
    public static let hardLimit: TimeInterval = 900

    /// While titles settle, only near-certain matches count: same document, same title,
    /// or the app's only window on both sides with a similar size.
    static let certain = 0.79
    /// Enough once titles have settled and an app has exactly as many windows as are missing.
    static let sameCount = 0.5

    /// A saved window and its place: which group, and how far back in that group's stack.
    public struct Saved: Sendable, Equatable {
        public var group: Int
        public var order: Int
        public var window: StageScene.Window
    }

    /// An open window and the group it's in now, if any.
    public struct Live: Sendable {
        public var snapshot: WindowSnapshot
        public var groupID: UUID?
        public init(_ snapshot: WindowSnapshot, groupID: UUID? = nil) {
            self.snapshot = snapshot
            self.groupID = groupID
        }
    }

    public struct Placement: Sendable, Equatable {
        public var windowID: UInt32
        public var saved: Saved
        /// The window wasn't there at the previous step.
        public var isNew: Bool
    }

    private struct Seen: Sendable {
        var first: TimeInterval
        var title: String
        var titleSince: TimeInterval
        var home: UUID?
        var touched = false
    }

    public let scene: StageScene
    public let openedAt: TimeInterval
    /// Saved windows that haven't been matched yet.
    public private(set) var pending: [Saved]
    /// Live windows already dealt with.
    public private(set) var handled: Set<UInt32> = []
    /// The last step saw a new window that may belong to a pending one.
    public private(set) var sawArrival = false
    private let ignoring: Set<UInt32>
    private var lastProgress: TimeInterval
    private var seen: [UInt32: Seen] = [:]
    private var orders: [UInt32: Int] = [:]

    /// `missing` limits the session to those windows of the scene; `ignoring` are open windows
    /// that already have their place.
    public init(scene: StageScene, missing: [(group: Int, window: StageScene.Window)]? = nil,
                ignoring: Set<UInt32> = [], now: TimeInterval) {
        self.scene = scene
        if let missing {
            pending = missing.map { m in
                let windows = scene.groups.indices.contains(m.group) ? scene.groups[m.group].windows : []
                return Saved(group: m.group, order: windows.firstIndex(of: m.window) ?? 0, window: m.window)
            }
        } else {
            pending = scene.groups.enumerated().flatMap { gi, g in
                g.windows.enumerated().map { Saved(group: gi, order: $0.offset, window: $0.element) }
            }
        }
        self.ignoring = ignoring
        openedAt = now
        lastProgress = now
    }

    /// Picks up a session that was interrupted (pause, or Stage One restarted): windows already
    /// in the group they were saved in are done and stay as they are. `groupNames` is the desk now.
    public mutating func adopt(live: [Live], groupNames: [UUID: String]) {
        for (gi, group) in scene.groups.enumerated() {
            let saved = pending.filter { $0.group == gi }
            let here = live.filter { l in
                !handled.contains(l.snapshot.windowID) && l.groupID.flatMap { groupNames[$0] } == group.name
            }
            let result = IdentityMatcher.match(saved: saved.map(\.window), live: here.map(\.snapshot))
            for m in result.matches { finish(saved[m.savedIndex], as: m.windowID) }
        }
    }

    /// Call when windows change and about once a second. Returns the windows to put in place.
    /// `inUse` is the window the user is working in: unless it has only just opened, it's left
    /// alone until they move on.
    public mutating func step(live: [Live], inUse: UInt32? = nil, now: TimeInterval) -> [Placement] {
        sawArrival = false
        let open = Set(live.map(\.snapshot.windowID))
        seen = seen.filter { open.contains($0.key) }

        let apps = Set(pending.map(\.window.bundleId))
        var candidates: [String: [WindowSnapshot]] = [:]
        var new = Set<UInt32>()
        for l in live {
            let w = l.snapshot
            guard apps.contains(w.bundleID), !handled.contains(w.windowID), !ignoring.contains(w.windowID) else { continue }
            candidates[w.bundleID, default: []].append(w)
            if var s = seen[w.windowID] {
                if s.title != w.title { s.title = w.title; s.titleSince = now }
                if s.home == nil { s.home = l.groupID } else if s.home != l.groupID { s.touched = true }
                seen[w.windowID] = s
            } else {
                seen[w.windowID] = Seen(first: now, title: w.title, titleSince: now, home: l.groupID)
                new.insert(w.windowID)
                sawArrival = true
                lastProgress = now
            }
        }

        var placements: [Placement] = []
        for (app, windows) in candidates.sorted(by: { $0.key < $1.key }) {
            let saved = pending.filter { $0.window.bundleId == app }
            let settled = windows.allSatisfy { w in
                guard let s = seen[w.windowID] else { return false }
                return now - s.titleSince >= Self.settle || now - s.first >= Self.maxSettle
            }
            let threshold = !settled ? Self.certain
                : saved.count == windows.count ? Self.sameCount : IdentityMatcher.threshold
            let result = IdentityMatcher.match(saved: saved.map(\.window), live: windows, threshold: threshold)
            for m in result.matches {
                let isNew = new.contains(m.windowID)
                let touched = seen[m.windowID]?.touched ?? false
                if m.windowID == inUse, !isNew, !touched { continue }
                finish(saved[m.savedIndex], as: m.windowID)
                lastProgress = now
                // A window the user moved is accounted for, but stays where they put it.
                if !touched { placements.append(Placement(windowID: m.windowID, saved: saved[m.savedIndex], isNew: isNew)) }
            }
        }
        return placements
    }

    private mutating func finish(_ saved: Saved, as windowID: UInt32) {
        if let i = pending.firstIndex(of: saved) { pending.remove(at: i) }
        handled.insert(windowID)
        seen[windowID] = nil
        orders[windowID] = saved.order
    }

    /// The user dragged or resized this window.
    public mutating func userMoved(_ windowID: UInt32) { seen[windowID]?.touched = true }

    /// An app with pending windows started: give it time to open them.
    public mutating func appLaunched(_ bundleID: String, now: TimeInterval) {
        if pending.contains(where: { $0.window.bundleId == bundleID }) { lastProgress = now }
    }

    public func isOver(now: TimeInterval) -> Bool {
        pending.isEmpty || now - lastProgress >= Self.idleLimit || now - openedAt >= Self.hardLimit
    }

    /// Puts a placed window into its group at the spot in the stack it was saved in.
    public func insert(_ p: Placement, into groupID: UUID, of desk: inout Desk) {
        desk.move(windowID: p.windowID, to: groupID)
        guard let g = desk.groups.firstIndex(where: { $0.id == groupID }) else { return }
        var ids = desk.groups[g].windowIDs.filter { $0 != p.windowID }
        let behind = ids.firstIndex { orders[$0].map { $0 > p.saved.order } ?? false }
        let inFront = ids.lastIndex { orders[$0].map { $0 <= p.saved.order } ?? false }
        ids.insert(p.windowID, at: behind ?? inFront.map { $0 + 1 } ?? min(p.saved.order, ids.count))
        desk.groups[g].windowIDs = ids
    }
}

/// SO-150: when the last session must not be overwritten. At logout apps close one by one, so
/// a desk that just lost an app isn't saved until things have been quiet for a while.
public struct AutosaveHold: Sendable {
    public static let afterQuit: TimeInterval = 20
    /// Long, because "Save changes?" dialogs can keep a logout waiting. If the logout is
    /// cancelled, saving simply starts again.
    public static let afterPowerOff: TimeInterval = 600

    private var until: TimeInterval = 0
    private var poweringOff = false

    public init() {}

    public mutating func appQuit(now: TimeInterval) {
        if now >= until { poweringOff = false }
        until = max(until, now + (poweringOff ? Self.afterPowerOff : Self.afterQuit))
    }

    /// Log out, restart or shut down was asked for.
    public mutating func powerOff(now: TimeInterval) {
        poweringOff = true
        until = max(until, now + Self.afterPowerOff)
    }

    /// Seconds until saving is fine again; 0 when it is now.
    public func remaining(now: TimeInterval) -> TimeInterval { max(0, until - now) }
}
