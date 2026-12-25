import AppKit
import StageOneCore
import WindowKit

/// SO-052: windows a scene wants that aren't open are brought back by opening their
/// document with its app, or by launching the app. `SessionRestore` places them as they
/// appear, however long the app takes. A progress chip reads "Opening 3 apps…" for at most
/// 10 seconds.
@MainActor
enum SceneRelaunch {
    static func install() {
        SceneRestore.relaunchMissing = { scene, missing in SceneRelaunch.relaunch(scene, missing) }
    }

    /// SO-062: reopens one window from a snapshot and puts it in the group it was in,
    /// recreating that group (same name and colour) if it's gone.
    static func bringBack(_ gone: SnapshotDiff.Gone, from scene: StageScene) {
        guard let gi = scene.groups.firstIndex(where: { $0.name == gone.group }) else { return }
        let title = gone.window.title.isEmpty ? (gone.window.appName ?? gone.window.bundleId) : gone.window.title
        relaunch(scene, [(group: gi, window: gone.window)], done: { placed in
            placed > 0 ? "Brought back “\(title)” to \(gone.group)" : "Couldn't bring back “\(title)”"
        })
    }

    static func relaunch(_ scene: StageScene, _ missing: [(group: Int, window: StageScene.Window)],
                         done: (@Sendable (Int) -> String)? = nil) {
        let ws = NSWorkspace.shared
        // Windows of apps that aren't installed here can't come back.
        let wanted = missing.filter { ws.urlForApplication(withBundleIdentifier: $0.window.bundleId) != nil }
        let unavailable = missing.count - wanted.count
        guard !wanted.isEmpty else {
            if !missing.isEmpty { report(.ended, placed: 0, waiting: 0, unavailable: unavailable, slow: false, scene: scene, done: done) }
            return
        }
        let byApp = Dictionary(grouping: wanted, by: { $0.window.bundleId })
        let apps = byApp.keys.sorted()
        Toast.shared.show("Opening \(apps.count) app\(apps.count == 1 ? "" : "s")…", detail: apps.compactMap(appName).joined(separator: ", "),
                          duration: 0, progress: true)
        var slow = false
        SessionRestore.shared.follow(scene, missing: wanted) { stage, placed in
            report(stage, placed: placed, waiting: wanted.count - placed, unavailable: unavailable, slow: slow, scene: scene, done: done)
            slow = true
        }
        for bundle in apps {
            guard let appURL = ws.urlForApplication(withBundleIdentifier: bundle) else { continue }
            let docs = (byApp[bundle] ?? []).compactMap { $0.window.document }.compactMap(URL.init(string:)).filter(\.isFileURL)
                .filter { FileManager.default.fileExists(atPath: $0.path) }
            let config = NSWorkspace.OpenConfiguration()
            config.activates = false
            if docs.isEmpty {
                ws.openApplication(at: appURL, configuration: config, completionHandler: nil)
            } else {
                ws.open(docs, withApplicationAt: appURL, configuration: config, completionHandler: nil)
            }
        }
    }

    /// `slow`: the 10-second message has already been shown.
    private static func report(_ stage: SessionRestore.Stage, placed: Int, waiting: Int, unavailable: Int, slow: Bool,
                               scene: StageScene, done: (@Sendable (Int) -> String)?) {
        if let done {
            let text = stage == .slow ? "Still opening. It joins its group when it's ready." : done(placed)
            Toast.shared.show(text, duration: 3)
            return
        }
        // Stragglers slide into place without another message.
        guard !slow else { return }
        var notes: [String] = []
        if waiting > 0 { notes.append("\(waiting) still opening") }
        if unavailable > 0 { notes.append("\(unavailable) couldn't be found") }
        Toast.shared.show("“\(scene.name)” is ready", detail: notes.isEmpty ? nil : notes.joined(separator: ", "), duration: 3)
        Preferences.shared.sceneEdited = false
    }

    private static func appName(_ bundle: String) -> String? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle).map { $0.deletingPathExtension().lastPathComponent }
    }
}
