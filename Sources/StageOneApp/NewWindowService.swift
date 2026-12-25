import AppKit
import StageOneCore
import WindowKit

/// SO-154: feeds `WindowArrivals` what macOS knows (front app, launches, Spaces, login time)
/// and asks for another look when an app comes to the front just after its window appeared.
@MainActor
final class NewWindowService {
    static let shared = NewWindowService()

    private var arrivals = WindowArrivals(startedAt: Date(), loggedInAt: nil)
    private var tokens: [NSObjectProtocol] = []
    private var space: UInt64?
    private var recheckPending = false

    /// SO-160: the app of every window, also those that can't be listed right now, and app names.
    var windowApps: [CGWindowID: String] { arrivals.apps }
    var appNames: [String: String] { arrivals.names }

    func start() {
        stop()
        arrivals = WindowArrivals(startedAt: Date(), loggedInAt: Self.loginTime())
        space = Spaces.active()
        let nc = NSWorkspace.shared.notificationCenter
        tokens.append(nc.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] n in
            let bundle = (n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
            MainActor.assumeIsolated {
                if let bundle { self?.arrivals.launched(bundle, at: Date()) }
            }
        })
        tokens.append(nc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                if self?.arrivals.isWaiting == true { StageController.shared.inventory.scheduleRescan() }
            }
        })
    }

    func stop() {
        tokens.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        tokens.removeAll()
    }

    /// Drops closed windows and places new ones. Returns the group to switch to, if any.
    /// `busy`: a switch is running, so nothing may start another one yet.
    func place(in desk: inout Desk, live: [CGWindowID], inventory: WindowInventory, busy: Bool) -> UUID? {
        var apps: [CGWindowID: String] = [:], names: [String: String] = [:]
        for w in inventory.windows + Array(inventory.fullscreen.values) {
            apps[w.id] = w.bundleID
            names[w.bundleID] = w.snapshot.appName
        }
        let now = Date()
        let restoring = SceneRestore.lastRestoreAt.map { now.timeIntervalSince($0) < 8 } ?? false
        let showing = Spaces.active()
        let spaceChanged = showing != space
        space = showing
        let target = arrivals.sync(&desk, live: live, alive: inventory.aliveIDs, apps: apps, names: names,
                                   front: NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
                                   placement: Preferences.shared.newAppPlacement,
                                   moment: restoring ? .restoring : busy ? .switching : .normal,
                                   spaceChanged: spaceChanged, now: now)
        if busy, arrivals.isWaiting { recheck() }
        return target
    }

    /// The app may already be in front, so no activation will come: look again after the switch.
    private func recheck() {
        guard !recheckPending else { return }
        recheckPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.recheckPending = false
                if StageController.shared.isRunning, self.arrivals.isWaiting {
                    StageController.shared.inventory.scheduleRescan()
                }
            }
        }
    }

    /// Finder starts when the user logs in. Without its launch date, the Mac's start counts.
    private static func loginTime() -> Date {
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first?.launchDate
            ?? Date(timeIntervalSinceNow: -ProcessInfo.processInfo.systemUptime)
    }
}
