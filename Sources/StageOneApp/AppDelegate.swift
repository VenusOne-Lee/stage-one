import AppKit
import StageOneCore
import WindowKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var launched = false
    /// Links that opened the app; run once the engine had its chance to start.
    private var launchLinks: [URL] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        let previous = Lifecycle.started()
        CrashSafety.install()
        Panels.shared.handlers[.saveScene] = { SaveSceneHotKey.showSaveBox() }
        Panels.shared.handlers[.scenes] = { ScenesPanel.show() }
        Panels.shared.handlers[.view] = { ViewPanel.show() }
        Panels.shared.handlers[.rewind] = { RewindPanel.show() }
        Panels.shared.handlers[.rules] = { RulesPanel.show() }
        Panels.shared.handlers[.commandBar] = { CommandBar.show() }
        Panels.shared.handlers[.groupApps] = { GroupAppsPanel.show() }
        CommandRouter.setPaused = { $0 ? Engine.pause() : Engine.resume() }
        MenuBarController.shared.install()
        // "· edited" is tracked by SceneEdited (SO-053), which compares the desk with the scene.

        // The engine only runs once Accessibility is trusted. Until then the walkthrough explains why.
        Engine.startIfReady()
        if !Preferences.shared.onboardingDone {
            OnboardingWindow.shared.show()
        } else if !Permissions.accessibility {
            OnboardingWindow.shared.show(from: .accessibility)
        }
        Engine.watchAccessibility()
        // Runs while paused too, so `stage resume` and `stage status` get an answer.
        CommandServer.shared.start()
        UpdateChecker.shared.start()
        SpotlightIndex.shared.install()
        Lifecycle.onSecondCopy { AppDelegate.showWindow() }
        if previous == .unexpected(told: false) { explainUnexpectedExit() }
        launched = true
        for link in launchLinks { CommandRouter.open(link) }
        launchLinks = []
    }

    /// Stage One closed without quitting and the user hasn't been told yet. Waits a moment so
    /// the engine's own messages at launch don't replace this one.
    private func explainUnexpectedExit() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            MainActor.assumeIsolated {
                Toast.shared.show("Stage One closed unexpectedly last time", detail: "It's running again.",
                                  action: (title: "Report", run: { FeedbackService.send() }), duration: 10)
            }
        }
    }

    /// Opening Stage One while it runs. It has no Dock icon, so show a window or nothing seems to happen.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        AppDelegate.showWindow()
        return false
    }

    private static func showWindow() {
        if !Preferences.shared.onboardingDone {
            OnboardingWindow.shared.show()
        } else if !Permissions.accessibility {
            OnboardingWindow.shared.show(from: .accessibility)
        } else {
            SettingsWindow.shared.show()
        }
    }

    /// SO-091: a scene picked in Spotlight.
    func application(_ application: NSApplication, continue userActivity: NSUserActivity,
                     restorationHandler: @escaping ([any NSUserActivityRestoring]) -> Void) -> Bool {
        SpotlightIndex.shared.open(userActivity)
    }

    /// SO-120: double-clicked `.stagescene` files are imported. `stageone://` links that arrive
    /// before the link handler is installed are passed on to it.
    func application(_ application: NSApplication, open urls: [URL]) {
        let files = urls.filter { $0.isFileURL && $0.pathExtension == StageScene.fileExtension }
        if !files.isEmpty { SceneFiles.open(files) }
        let links = urls.filter { $0.scheme == "stageone" }
        guard launched else { launchLinks += links; return }
        for link in links { CommandRouter.open(link) }
    }

    func applicationWillTerminate(_ notification: Notification) {
        Lifecycle.end(Lifecycle.quitReason())
    }
}

/// Runs the window engine and the strip while Accessibility is trusted and Stage One isn't paused.
@MainActor
enum Engine {
    enum State { case running, paused, needsAccess }

    private static var watcher: Timer?
    /// Held while running: without it macOS may nap an app that shows no windows, which slows
    /// its timers and events.
    private static var activity: (any NSObjectProtocol)?

    static var state: State {
        if Preferences.shared.paused { return .paused }
        return StageController.shared.isRunning ? .running : .needsAccess
    }

    /// Starts the controller and the strip if Accessibility is trusted and Stage One is not paused.
    static func startIfReady() {
        guard Permissions.accessibility, !Preferences.shared.paused else { return }
        if !StageController.shared.isRunning {
            StageController.shared.start()
            activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                             reason: "Managing windows")
        }
        StripManager.shared.start()
        MenuBarController.shared.refreshIcon()
    }

    /// Pause Stage One: puts every window back and hides the strip until resumed.
    static func pause() {
        Preferences.shared.paused = true
        stop()
        StripManager.shared.stop()
        MenuBarController.shared.refreshIcon()
    }

    /// Resume after a pause. Without Accessibility, reopens the walkthrough at that step.
    static func resume() {
        Preferences.shared.paused = false
        startIfReady()
        MenuBarController.shared.refreshIcon()
        if !Permissions.accessibility { OnboardingWindow.shared.show(from: .accessibility) }
    }

    /// Follows Accessibility for as long as the app runs: starts the engine when access is
    /// given and stops it when access is taken away. No relaunch needed either way.
    static func watchAccessibility() {
        guard watcher == nil else { return }
        let t = Timer(timeInterval: 1, repeats: true) { _ in
            MainActor.assumeIsolated { Engine.checkAccessibility() }
        }
        t.tolerance = 0.5
        RunLoop.main.add(t, forMode: .common)
        watcher = t
    }

    private static func checkAccessibility() {
        let running = StageController.shared.isRunning
        if running, !Permissions.accessibility {
            // The rescan notices the missing access, so the strip (left up) explains it.
            StageController.shared.inventory.rescan()
            stop()
            MenuBarController.shared.refreshIcon()
            Lifecycle.note("Accessibility access was taken away")
        } else if !running, Permissions.accessibility, !Preferences.shared.paused {
            startIfReady()
            Lifecycle.note("Accessibility access is on")
        }
    }

    private static func stop() {
        if StageController.shared.isRunning { StageController.shared.stop() }
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
    }
}
