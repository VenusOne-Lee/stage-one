import AppKit
import StageOneCore

/// SO-012: park windows of off-stage groups just off-screen (the AeroSpace approach)
/// rather than minimising them, and bring them back to their exact frame.
///
/// Parked frames reach the disk before a window leaves the screen, so a crash, a quit or an app
/// relaunch never strands a window off-screen (see SO-131 and `reconcile`).
@MainActor
public final class Parking {
    public struct Record: Codable, Sendable, Equatable {
        public var snapshot: WindowSnapshot
        /// The frame to restore.
        public var frame: CGRect
        /// Missing in files written before SO-151.
        public var parkedAt: Date?
    }

    /// Records of windows that never came back are dropped after this long.
    private static let recordLife: TimeInterval = 14 * 24 * 3600

    public private(set) var records: [CGWindowID: Record] = [:]
    /// SO-015: called when an app put a parked window back on screen (it ignores AX moves).
    /// The window's record is dropped first, so it's treated as never parked.
    public var onIgnoredMove: ((TrackedWindow) -> Void)?
    private let mover: WindowMover
    private let file: URL
    private var saveScheduled = false
    /// Counts parks per window, so a late check never judges a newer park.
    private var parks: [CGWindowID: Int] = [:]
    /// Frames windows were last brought back to. An app that applies the move late can still
    /// report the corner when it is parked again right away.
    private var restored: [CGWindowID: CGRect] = [:]

    public init(mover: WindowMover = .shared, file: URL = IPC.supportDirectory.appendingPathComponent("parked.json")) {
        self.mover = mover
        self.file = file
        load()
    }

    public func isParked(_ id: CGWindowID) -> Bool { records[id] != nil }

    private static var displays: [CGRect] { NSScreen.screens.map(Displays.frame(of:)) }

    /// True when a frame sits in a parking corner of any display.
    public static func looksParked(_ frame: CGRect) -> Bool {
        ParkingCorner.isParked(frame, displays: displays)
    }

    /// True for a window left in a corner without a record. One that is gliding back in, or whose
    /// last known frame is out of date, is not a stray.
    public func isStray(_ window: TrackedWindow) -> Bool {
        guard records[window.id] == nil, mover.destination(of: window.id) == nil, Self.looksParked(window.frame),
              let now = window.liveFrame() else { return false }
        return Self.looksParked(now)
    }

    /// Parks windows together. Their records reach the disk in one write before anything moves;
    /// then `bringIn` runs, so an incoming group is on screen before the outgoing one leaves.
    public func park(_ windows: [TrackedWindow], bringIn: () -> Void = {}) {
        let leaving = windows.filter { records[$0.id] == nil }
        for w in leaving {
            records[w.id] = Record(snapshot: w.snapshot, frame: realFrame(of: w), parkedAt: Date())
            restored[w.id] = nil
        }
        if !leaving.isEmpty { save() }
        bringIn()
        for w in leaving { sendAway(w) }
    }

    public func park(_ window: TrackedWindow) { park([window]) }

    /// Puts a parked window back in a corner if macOS moved it out (after a display change).
    public func hold(_ window: TrackedWindow) {
        guard records[window.id] != nil, !Self.looksParked(window.frame) else { return }
        sendAway(window)
    }

    private func sendAway(_ window: TrackedWindow) {
        guard let rec = records[window.id] else { return }
        // Zoom's windows jump back out when a sliver shows (AeroSpace makes the same exception).
        let sliver: CGFloat = window.bundleID == "us.zoom.xos" ? 0 : 1
        let frame = CGRect(origin: rec.frame.origin, size: window.frame.size)
        guard let spot = ParkingCorner.spot(for: frame, displays: Self.displays, sliver: sliver) else { return }
        let count = (parks[window.id] ?? 0) + 1
        parks[window.id] = count
        mover.setPosition(window, spot)
        check(window, at: spot, park: count, retry: true)
    }

    /// Some apps accept the move and then snap back; look again once they've settled. A busy app
    /// gets a second try before it counts as ignoring moves.
    private func check(_ window: TrackedWindow, at spot: CGPoint, park count: Int, retry: Bool) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self, weak window] in
            MainActor.assumeIsolated {
                guard let self, let window, self.records[window.id] != nil, self.parks[window.id] == count,
                      let now = window.liveFrame(), !Self.looksParked(now),
                      Uncooperative.ignoredMove(target: spot, actual: now) else { return }
                if retry {
                    self.mover.setPosition(window, spot)
                    self.check(window, at: spot, park: count, retry: false)
                } else {
                    self.records[window.id] = nil
                    self.save()
                    self.onIgnoredMove?(window)
                }
            }
        }
    }

    /// The frame to come back to: never one from the middle of an animation or from a corner.
    private func realFrame(of window: TrackedWindow) -> CGRect {
        if let target = mover.destination(of: window.id) { return target }
        if let live = window.liveFrame() { window.snapshot.frame = live }
        let known: [CGRect?] = [window.frame, restored[window.id], window.previousFrame]
        return known.compactMap { $0 }.first { !Self.looksParked($0) } ?? Self.centred(window.frame.size)
    }

    /// The middle of the main display, for a window whose real place is unknown.
    private static func centred(_ size: CGSize) -> CGRect {
        guard let screen = NSScreen.main else { return CGRect(origin: .zero, size: size) }
        let v = Displays.visibleFrame(of: screen)
        let fit = CGSize(width: min(size.width, v.width * 0.8), height: min(size.height, v.height * 0.8))
        return CGRect(x: v.midX - fit.width / 2, y: v.midY - fit.height / 2, width: fit.width, height: fit.height)
    }

    /// A frame that shows on a connected display: the frame itself unless its display is gone.
    private static func reachable(_ frame: CGRect) -> CGRect {
        if looksParked(frame) { return centred(frame.size) }
        guard !displays.contains(where: { $0.overlapArea(with: frame) > 0 }), let screen = NSScreen.main else { return frame }
        return frame.clamped(to: Displays.visibleFrame(of: screen))
    }

    /// Restores the exact frame, or `frame`. With `glide`, the window starts at the point that
    /// returns for its final frame. Returns false if the window wasn't parked.
    @discardableResult
    public func unpark(_ window: TrackedWindow, to frame: CGRect? = nil, glide: ((CGRect) -> CGPoint)? = nil) -> Bool {
        guard let rec = records.removeValue(forKey: window.id) else { return false }
        let target = Self.reachable(frame ?? rec.frame)
        restored[window.id] = target
        if let glide {
            mover.animate(window, to: target, from: glide(target), duration: SwitchMotion.duration)
        } else {
            mover.setFrame(window, target)
        }
        scheduleSave()
        return true
    }

    /// The frame a parked window will come back to.
    public func savedFrame(_ id: CGWindowID) -> CGRect? { records[id]?.frame }

    /// Updates the frame a parked window returns to (used by layouts and reflow).
    public func setSavedFrame(_ id: CGWindowID, _ frame: CGRect) {
        guard records[id] != nil else { return }
        records[id]?.frame = frame
        scheduleSave()
    }

    /// Re-attaches parked records to live windows after an app relaunch (window ids change)
    /// using identity matching, and rescues any window left in the parking corner that we
    /// have no record of.
    public func reconcile(with inventory: WindowInventory) {
        let live = inventory.windows
        let liveIDs = Set(live.map(\.id))
        restored = restored.filter { liveIDs.contains($0.key) }
        parks = parks.filter { liveIDs.contains($0.key) }
        let expired = Date().addingTimeInterval(-Self.recordLife)
        // Windows that exist but can't be managed right now (another Space) keep their record.
        let stale = records.filter { !liveIDs.contains($0.key) && !inventory.aliveIDs.contains($0.key) }
        if !stale.isEmpty {
            let orphans = live.filter(isStray)
            let staleList = Array(stale)
            let result = IdentityMatcher.match(saved: staleList.map { StageScene.Window($0.value.snapshot) }, live: orphans.map(\.snapshot))
            for m in result.matches {
                let (oldID, rec) = staleList[m.savedIndex]
                records[oldID] = nil
                if let w = inventory[m.windowID] { records[w.id] = Record(snapshot: w.snapshot, frame: rec.frame, parkedAt: rec.parkedAt) }
            }
            // Unmatched records wait for their app to relaunch, but not for ever.
            for (id, rec) in stale where records[id] != nil {
                if Self.isRunning(rec.snapshot) || (rec.parkedAt ?? .distantPast) < expired { records[id] = nil }
            }
            save()
        }
        for w in live where isStray(w) {
            // Back to where it last was, or the middle of the main display if that's unknown.
            mover.setFrame(w, realFrame(of: w))
        }
    }

    /// True while the process that owned a window still runs, so a missing window was closed.
    private static func isRunning(_ snapshot: WindowSnapshot) -> Bool {
        NSRunningApplication(processIdentifier: snapshot.pid)?.bundleIdentifier == snapshot.bundleID
    }

    /// Brings every parked window back (Quit, Pause, crash recovery), also those on another Space.
    /// A window that didn't come back keeps its record for the watchdog or the next start.
    public func unparkAll(in inventory: WindowInventory) {
        mover.finishAll()
        for (id, rec) in records {
            if inventory.isFullscreen(id) { continue }  // it returns to the corner when it leaves full screen
            if let w = inventory.reachable(id) {
                mover.setFrame(w, Self.reachable(rec.frame))
                if let now = w.liveFrame(), !Self.looksParked(now) { records[id] = nil }
            } else if !inventory.aliveIDs.contains(id), Self.isRunning(rec.snapshot) {
                records[id] = nil
            }
        }
        save()
    }

    /// Forgets windows that no longer exist and were never matched (after a scene restore).
    public func forget(_ id: CGWindowID) {
        records[id] = nil
        scheduleSave()
    }

    // MARK: Persistence

    private struct Entry: Codable { var id: CGWindowID; var record: Record }

    /// Coalesces writes that only tidy up. Until then the file lists a window that is already
    /// back, which costs nothing after a crash.
    private func scheduleSave() {
        guard !saveScheduled else { return }
        saveScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            MainActor.assumeIsolated {
                if let self, self.saveScheduled { self.save() }
            }
        }
    }

    private func save() {
        saveScheduled = false
        let entries = records.map { Entry(id: $0.key, record: $0.value) }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try IPC.encode(entries).write(to: file, options: .atomic)
        } catch {
            NSLog("Stage One: could not save parked windows: \(error)")
        }
    }

    private func load() {
        guard let data = try? Data(contentsOf: file), let entries = try? IPC.decode([Entry].self, data) else { return }
        records = Dictionary(entries.map { ($0.id, $0.record) }, uniquingKeysWith: { a, _ in a })
        for id in records.keys where records[id]?.parkedAt == nil { records[id]?.parkedAt = Date() }
    }
}
