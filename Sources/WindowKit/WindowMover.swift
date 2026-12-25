import AppKit
import ApplicationServices
import StageOneCore

/// SO-011: move and resize with constraints, optionally animated.
@MainActor
public final class WindowMover {
    public static let shared = WindowMover()

    /// Apps that answered AX slowly jump instead of animating until this time.
    private var jumpsUntil: [pid_t: CFAbsoluteTime] = [:]
    private static let slowStep: TimeInterval = 0.03
    private static let slowPause: TimeInterval = 30

    private struct Motion {
        let window: TrackedWindow
        let from: CGPoint
        let target: CGRect
        let begin: CFAbsoluteTime
        let duration: TimeInterval
        let completion: (@MainActor @Sendable (CGRect) -> Void)?
    }

    private var motions: [CGWindowID: Motion] = [:]
    private var ticker: Timer?

    /// Respect the Reduce Motion accessibility setting.
    public var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    public init() {}

    /// Sets a frame and returns the frame the window actually got.
    /// Order matters: size, position, size again, so a window moving onto a smaller
    /// area isn't clamped by its old position (the trick Rectangle uses).
    @discardableResult
    public func setFrame(_ window: TrackedWindow, _ rect: CGRect) -> CGRect {
        cancelAnimation(window.id)
        let target = constrained(rect, for: window)
        withoutAppAnimation(window.pid) {
            AX.setSize(window.element, target.size)
            AX.setPosition(window.element, target.origin)
            AX.setSize(window.element, target.size)
        }
        let got = AX.frame(window.element) ?? target
        // Learn a minimum size when the app refused to go smaller.
        if got.width > target.width + 1 { window.learnedMinSize.width = got.width }
        if got.height > target.height + 1 { window.learnedMinSize.height = got.height }
        window.snapshot.frame = got
        return got
    }

    /// Moves without resizing. The move event that follows reports where the window really went.
    public func setPosition(_ window: TrackedWindow, _ p: CGPoint) {
        cancelAnimation(window.id)
        withoutAppAnimation(window.pid) { AX.setPosition(window.element, p) }
        window.snapshot.frame.origin = p
    }

    /// Glides to a frame with the prototype's cubic-bezier(.2,.8,.2,1) ease, then lands exactly.
    /// Only the position is animated: resizing makes apps lay out their content again on every
    /// step. Jumps for slow apps, Reduce Motion, and when only the size changes.
    /// `start` places the window there first.
    public func animate(_ window: TrackedWindow, to rect: CGRect, from start: CGPoint? = nil,
                        duration: TimeInterval = 0.42, completion: (@MainActor @Sendable (CGRect) -> Void)? = nil) {
        cancelAnimation(window.id)
        let current = window.liveFrame() ?? window.frame
        let from = start ?? current.origin
        let target = Self.close(current.size, rect.size) ? rect : constrained(rect, for: window)
        guard duration > 0, !Self.close(from, target.origin), canAnimate(window.pid) else {
            let got = setFrame(window, rect)
            completion?(got)
            return
        }
        let began = CFAbsoluteTimeGetCurrent()
        if let start { AX.setPosition(window.element, start) }
        // Shrink before the glide and grow on landing, so the window never sticks out meanwhile.
        let small = CGSize(width: min(current.width, target.width), height: min(current.height, target.height))
        if !Self.close(small, current.size) { AX.setSize(window.element, small) }
        motions[window.id] = Motion(window: window, from: from, target: target, begin: CFAbsoluteTimeGetCurrent(),
                                    duration: duration, completion: completion)
        if CFAbsoluteTimeGetCurrent() - began > Self.slowStep * 2 {
            jump(window.id)
            return
        }
        guard ticker == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.step() }
        }
        ticker = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    public func cancelAnimation(_ id: CGWindowID) {
        motions[id] = nil
        stopIfIdle()
    }

    /// Lands every window that is still moving.
    public func finishAll() {
        for id in Array(motions.keys) { land(id) }
    }

    /// Where a window that is still moving will end up.
    public func destination(of id: CGWindowID) -> CGRect? { motions[id]?.target }

    public var isAnimating: Bool { !motions.isEmpty }

    /// One timer moves every window, so a group stays together.
    private func step() {
        for (id, m) in motions where motions[id] != nil {
            let now = CFAbsoluteTimeGetCurrent()
            let p = (now - m.begin) / m.duration
            if p >= 1 {
                land(id)
                continue
            }
            let e = Ease.stage(p)
            AX.setPosition(m.window.element, CGPoint(x: (m.from.x + (m.target.minX - m.from.x) * e).rounded(),
                                                     y: (m.from.y + (m.target.minY - m.from.y) * e).rounded()))
            if CFAbsoluteTimeGetCurrent() - now > Self.slowStep { jump(id) }
        }
    }

    /// The app can't keep up: land now, and don't animate it for a while.
    private func jump(_ id: CGWindowID) {
        if let pid = motions[id]?.window.pid { jumpsUntil[pid] = CFAbsoluteTimeGetCurrent() + Self.slowPause }
        land(id)
    }

    private func land(_ id: CGWindowID) {
        guard let m = motions.removeValue(forKey: id) else { return }
        stopIfIdle()
        AX.setPosition(m.window.element, m.target.origin)
        var got = AX.frame(m.window.element) ?? m.target
        if Self.close(got.origin, m.target.origin), Self.close(got.size, m.target.size) {
            m.window.snapshot.frame = got
        } else {
            got = setFrame(m.window, m.target)
        }
        m.completion?(got)
    }

    private func stopIfIdle() {
        guard motions.isEmpty else { return }
        ticker?.invalidate()
        ticker = nil
    }

    private func canAnimate(_ pid: pid_t) -> Bool {
        !reduceMotion && (jumpsUntil[pid] ?? 0) < CFAbsoluteTimeGetCurrent() && !Self.animatesItself(pid)
    }

    /// With AXEnhancedUserInterface on (set by VoiceOver and some tools) apps animate every AX
    /// move, which breaks sequences.
    private static func animatesItself(_ pid: pid_t) -> Bool {
        AX.bool(AXUIElementCreateApplication(pid), "AXEnhancedUserInterface") ?? false
    }

    private func withoutAppAnimation(_ pid: pid_t, _ move: () -> Void) {
        let enhanced = Self.animatesItself(pid)
        let app = AXUIElementCreateApplication(pid)
        if enhanced { AX.setBool(app, "AXEnhancedUserInterface", false) }
        move()
        if enhanced { AX.setBool(app, "AXEnhancedUserInterface", true) }
    }

    private static func close(_ a: CGPoint, _ b: CGPoint) -> Bool { abs(a.x - b.x) <= 1 && abs(a.y - b.y) <= 1 }
    private static func close(_ a: CGSize, _ b: CGSize) -> Bool { abs(a.width - b.width) <= 1 && abs(a.height - b.height) <= 1 }

    /// Respects the minimum size we learned and, when the app exposes one, its maximum.
    func constrained(_ rect: CGRect, for window: TrackedWindow) -> CGRect {
        var r = rect
        // A window that is smaller now shows that the learned minimum was wrong: some apps
        // apply a resize late, so the size read right after it was still the old one.
        if window.frame.width < window.learnedMinSize.width { window.learnedMinSize.width = 0 }
        if window.frame.height < window.learnedMinSize.height { window.learnedMinSize.height = 0 }
        r.size.width = max(r.width, window.learnedMinSize.width)
        r.size.height = max(r.height, window.learnedMinSize.height)
        if let max = AX.size(window.element, "AXMaxSize") {
            r.size.width = min(r.width, max.width)
            r.size.height = min(r.height, max.height)
        }
        if let min = AX.size(window.element, "AXMinSize") {
            r.size.width = Swift.max(r.width, min.width)
            r.size.height = Swift.max(r.height, min.height)
        }
        return r.rounded()
    }
}

/// cubic-bezier(.2, .8, .2, 1), solved numerically.
public enum Ease {
    public static func stage(_ t: Double) -> Double { bezier(t, 0.2, 0.8, 0.2, 1.0) }

    public static func bezier(_ x: Double, _ x1: Double, _ y1: Double, _ x2: Double, _ y2: Double) -> Double {
        if x <= 0 { return 0 }
        if x >= 1 { return 1 }
        func cx(_ t: Double) -> Double { 3 * x1 * t * (1 - t) * (1 - t) + 3 * x2 * t * t * (1 - t) + t * t * t }
        func cy(_ t: Double) -> Double { 3 * y1 * t * (1 - t) * (1 - t) + 3 * y2 * t * t * (1 - t) + t * t * t }
        var lo = 0.0, hi = 1.0, t = x
        for _ in 0..<24 {
            t = (lo + hi) / 2
            if cx(t) < x { lo = t } else { hi = t }
        }
        return cy(t)
    }
}
