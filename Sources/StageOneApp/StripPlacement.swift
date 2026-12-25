import AppKit
import Combine
import StageOneCore
import WindowKit

/// SO-030: the strip can sit on any edge, whatever side the Dock is on. On the Dock's
/// edge it sits just inside the Dock (the visible frame already excludes it), and it
/// re-places itself when the Dock auto-hides, resizes or moves.
@MainActor
final class StripPlacement {
    static let shared = StripPlacement()
    private var bag: Set<AnyCancellable> = []
    private var dockTimer: Timer?
    /// Called after the placement changed, with the usable areas before and after (per display).
    var onPlacementChange: [([String: CGRect], [String: CGRect]) -> Void] = []
    private var lastUsable: [String: CGRect] = [:]

    func install() {
        guard bag.isEmpty else { return }
        lastUsable = Self.usableAreas()
        let prefs = Preferences.shared
        prefs.$stripEdge.dropFirst().sink { _ in Self.later { StripPlacement.shared.changed() } }.store(in: &bag)
        prefs.$overlapMode.dropFirst().sink { _ in Self.later { StripPlacement.shared.changed() } }.store(in: &bag)
        prefs.$stripSize.dropFirst().sink { _ in Self.later { StripPlacement.shared.changed() } }.store(in: &bag)
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { _ in Self.later { StripPlacement.shared.changed() } }
            .store(in: &bag)
        // The Dock says when its settings change; the usable area follows a moment later.
        DistributedNotificationCenter.default().publisher(for: Notification.Name("com.apple.dock.prefchanged"))
            .sink { _ in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    MainActor.assumeIsolated { StripPlacement.shared.checkDock() }
                }
            }
            .store(in: &bag)
        // Neither notification is guaranteed when the Dock resizes, so a slow poll backs them up.
        dockTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in
            MainActor.assumeIsolated { StripPlacement.shared.checkDock() }
        }
        dockTimer?.tolerance = 2
    }

    func uninstall() {
        bag.removeAll()
        dockTimer?.invalidate()
        dockTimer = nil
    }

    /// Runs after the @Published value has been stored.
    private static func later(_ f: @escaping @MainActor @Sendable () -> Void) {
        DispatchQueue.main.async { MainActor.assumeIsolated { f() } }
    }

    private func checkDock() {
        guard !bag.isEmpty, !DisplayWatcher.settling, Self.usableAreas() != lastUsable else { return }
        changed()
    }

    func changed() {
        StripManager.shared.layout()
        // When the displays themselves changed, DisplayWatcher places the windows once they settle.
        // Reflowing here too would move everything twice, from frames macOS just scrambled.
        guard !DisplayWatcher.displaysChanging() else { return }
        let new = Self.usableAreas()
        let old = lastUsable
        guard !new.isEmpty, old != new else { return }
        lastUsable = new
        onPlacementChange.forEach { $0(old, new) }
        DisplayWatcher.areasChanged()
    }

    /// The displays settled and DisplayWatcher has placed the windows for `usable`.
    func displaysSettled(_ usable: [String: CGRect]) {
        lastUsable = usable
        StripManager.shared.layout()
    }

    static func usableAreas() -> [String: CGRect] { currentSetup().usableAreas }

    static func currentSetup() -> DisplaySetup {
        DisplaySetup(displays: ScreenLayouts.all().map {
            DisplaySetup.Display(id: $0.displayID, frame: $0.frame, usable: $0.usableFrame)
        })
    }
}
