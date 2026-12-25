import AppKit
import StageOneCore
import WindowKit

/// SO-004: the orange ring in the menu bar and its menu. The menu is rebuilt each
/// time it opens, so the scene name, edited flag and pause state are always current.
@MainActor
final class MenuBarController: NSObject, NSMenuDelegate {
    static let shared = MenuBarController()
    private var statusItem: NSStatusItem?

    func install() {
        guard statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.toolTip = "Stage One"
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
        statusItem = item
        refreshIcon()
    }

    /// The ring is dimmed while Stage One isn't managing windows. `Engine` calls this on every change.
    func refreshIcon() {
        let state = Engine.state
        statusItem?.button?.image = Mark.image(size: 18, color: state == .running ? Theme.nsSpot : Theme.nsSpot.withAlphaComponent(0.4))
        statusItem?.button?.toolTip = "Stage One\(Self.suffix(state))"
    }

    private static func suffix(_ state: Engine.State) -> String {
        switch state {
        case .running: return ""
        case .paused: return " (paused)"
        case .needsAccess: return " (needs Accessibility)"
        }
    }

    // MARK: NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let prefs = Preferences.shared
        let state = Engine.state
        // Items that need live windows are off while the engine is stopped.
        let live = state == .running

        menu.addItem(headerItem(prefs, state))
        menu.addItem(.separator())

        menu.addItem(item("Save scene…", #selector(saveScene), key: "s", modifiers: [.command, .shift], enabled: live))
        menu.addItem(item("Scenes", #selector(scenes)))
        menu.addItem(item("Rewind", #selector(rewind)))
        menu.addItem(item("View", #selector(showView)))
        menu.addItem(item("Rules", #selector(rules)))
        menu.addItem(item("Group apps…  \(LayoutShortcut.groupApps.shortcut(in: prefs.layoutShortcuts).display)", #selector(groupApps), enabled: live))
        menu.addItem(item("Tidy into one group per app", #selector(tidyByApp), enabled: live))
        menu.addItem(item("Command bar  \(LayoutShortcut.commandBar.shortcut(in: prefs.layoutShortcuts).display)", #selector(commandBar)))
        // SO-141.
        menu.addItem(item("Copy stage for AI  \(LayoutShortcut.stageshot.shortcut(in: prefs.layoutShortcuts).display)", #selector(stageshot), enabled: live))
        // SO-145.
        let shelfKey = prefs.pasteShelf ? "  \(LayoutShortcut.pasteShelf.shortcut(in: prefs.layoutShortcuts).display)" : "…"
        menu.addItem(item("Paste shelf\(shelfKey)", #selector(pasteShelf), enabled: live))
        // SO-110.
        let meeting = item("Meeting mode  \(LayoutShortcut.meetingMode.shortcut(in: prefs.layoutShortcuts).display)", #selector(toggleMeeting), enabled: live)
        meeting.state = MeetingMode.shared.on ? .on : .off
        menu.addItem(meeting)
        menu.addItem(.separator())

        menu.addItem(item("Settings…", #selector(settings), key: ","))
        switch state {
        case .running: menu.addItem(item("Pause Stage One", #selector(pause)))
        case .paused: menu.addItem(item("Resume Stage One", #selector(resume)))
        case .needsAccess: menu.addItem(item("Turn on Accessibility…", #selector(resume)))
        }
        // SO-135: Help › Send feedback.
        let help = NSMenuItem(title: "Help", action: nil, keyEquivalent: "")
        let helpMenu = NSMenu(title: "Help")
        helpMenu.addItem(item("Send feedback…", #selector(sendFeedback)))
        helpMenu.addItem(item("Stage One on GitHub", #selector(openGitHub)))
        help.submenu = helpMenu
        menu.addItem(help)
        menu.addItem(.separator())

        let quit = NSMenuItem(title: "Quit Stage One", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.keyEquivalentModifierMask = [.command]
        menu.addItem(quit)
    }

    /// First line: the scene on stage, with "· edited" once the desk has changed.
    private func headerItem(_ prefs: Preferences, _ state: Engine.State) -> NSMenuItem {
        let title: String
        if let scene = prefs.currentScene, !scene.isEmpty {
            title = prefs.sceneEdited ? "\(scene) · edited" : scene
        } else {
            title = "No scene yet"
        }
        let header = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        header.isEnabled = false
        header.attributedTitle = NSAttributedString(string: title + Self.suffix(state), attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.systemFontSize, weight: .semibold),
            .foregroundColor: NSColor.labelColor,
        ])
        header.image = Mark.image(size: 14)
        return header
    }

    private func item(_ title: String, _ action: Selector, key: String = "",
                      modifiers: NSEvent.ModifierFlags = [.command], enabled: Bool = true) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.target = self
        i.isEnabled = enabled
        if !key.isEmpty { i.keyEquivalentModifierMask = modifiers }
        return i
    }

    // MARK: Actions

    @objc private func saveScene() { Panels.shared.show(.saveScene) }
    @objc private func scenes() { Panels.shared.show(.scenes) }
    @objc private func rewind() { Panels.shared.show(.rewind) }
    @objc private func showView() { Panels.shared.show(.view) }
    @objc private func rules() { Panels.shared.show(.rules) }
    @objc private func groupApps() { Panels.shared.show(.groupApps) }
    @objc private func tidyByApp() { StageController.shared.tidy() }
    @objc private func commandBar() { Panels.shared.show(.commandBar) }
    @objc private func toggleMeeting() { MeetingMode.shared.toggle() }
    @objc private func pasteShelf() { PasteShelfService.shared.show() }
    @objc private func stageshot() { Task { await StageshotService.shared.copyStage() } }
    @objc private func sendFeedback() { FeedbackService.send() }
    @objc private func openGitHub() {
        if let url = URL(string: "https://github.com/\(Feedback.repository)") { NSWorkspace.shared.open(url) }
    }

    @objc private func settings() { MenuBarController.openSettings() }

    static func openSettings() {
        SettingsWindow.shared.show(tab: .general)
    }

    @objc private func pause() { Engine.pause() }
    @objc private func resume() { Engine.resume() }
}
