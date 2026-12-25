import AppKit
import StageOneCore
import WindowKit

/// SO-031: Never overlap. Any on-stage window that moves, resizes or opens inside the
/// strip's lane is moved out (or shrunk to fit), once it has come to rest: never during a drag,
/// a stage switch, or a zoom, tiling or full screen animation. Zoom and the green button's fill
/// land in the usable area because the result is clamped the same way.
@MainActor
final class LaneGuardService {
    static let shared = LaneGuardService()
    private static let quiet: TimeInterval = 0.1
    private var installed = false
    private var waiting: [CGWindowID: DispatchWorkItem] = [:]
    private var limiter = CorrectionLimiter()

    func install() {
        guard !installed else { return }
        installed = true
        StageController.shared.onWindowEvent.append { e in
            switch e {
            case .moved(let id), .resized(let id), .created(let id):
                LaneGuardService.shared.check(id)
            case .destroyed(let id):
                LaneGuardService.shared.forget(id)
            default:
                break
            }
        }
    }

    func uninstall() {
        installed = false
        waiting.values.forEach { $0.cancel() }
        waiting.removeAll()
        limiter = CorrectionLimiter()
    }

    /// Looks at the window once it has stopped moving.
    func check(_ id: CGWindowID) {
        guard installed, Preferences.shared.overlapMode == .reserve else { return }
        look(at: id, after: Self.quiet, last: nil)
    }

    /// The user placed the window by hand: earlier refusals no longer count.
    func userMoved(_ id: CGWindowID) { limiter.reset(id) }

    private func forget(_ id: CGWindowID) {
        waiting.removeValue(forKey: id)?.cancel()
        limiter.reset(id)
    }

    private func look(at id: CGWindowID, after delay: TimeInterval, last: CGRect?) {
        waiting[id]?.cancel()
        let work = DispatchWorkItem { MainActor.assumeIsolated { LaneGuardService.shared.settled(id, last: last) } }
        waiting[id] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Acts only when two looks in a row see the same frame.
    private func settled(_ id: CGWindowID, last: CGRect?) {
        waiting[id] = nil
        let c = StageController.shared
        guard installed, let w = c.inventory[id], !c.parking.isParked(id) else { return }
        let held = NSEvent.pressedMouseButtons & 1 != 0
        if held { limiter.reset(id) }  // the user's doing, not the app fighting back
        if c.isSwitching || DisplayWatcher.settling || held {
            look(at: id, after: 0.15, last: nil)
            return
        }
        guard let now = w.liveFrame() else { return }
        if now == last {
            correct(w, at: now, animated: true)
        } else {
            look(at: id, after: Self.quiet, last: now)
        }
    }

    /// Checks every on-stage window (after placement changes or a scene restore).
    func sweep(animated: Bool = true) {
        let c = StageController.shared
        for id in c.desk.active?.windowIDs ?? [] {
            if let w = c.inventory[id], !c.parking.isParked(id) { correct(w, at: w.liveFrame() ?? w.frame, animated: animated) }
        }
    }

    private func correct(_ w: TrackedWindow, at frame: CGRect, animated: Bool) {
        guard Preferences.shared.overlapMode == .reserve, !Parking.looksParked(frame),
              let layout = ScreenLayouts.layout(containing: frame),
              let fixed = LaneGuard.correction(for: frame, in: layout, minSize: w.learnedMinSize),
              !AX.isFullscreen(w.element) else { return }
        switch limiter.attempt(w.id, now: ProcessInfo.processInfo.systemUptime) {
        case .giveUp:
            return
        case .wait(let delay):
            look(at: w.id, after: delay, last: nil)
        case .go:
            if animated {
                StageController.shared.mover.animate(w, to: fixed, duration: 0.2)
            } else {
                StageController.shared.mover.setFrame(w, fixed)
            }
        }
    }
}
