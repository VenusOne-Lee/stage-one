import StageOneCore
import SwiftUI

/// SO-155: Settings › Shortcuts › Groups.
struct GroupShortcutsCard: View {
    @ObservedObject var prefs: Preferences
    @ObservedObject var hotKeys = HotKeys.shared

    var body: some View {
        StageCard {
            Text("Groups").font(.system(size: 13.5, weight: .semibold)).foregroundStyle(Theme.ink)
            digitRow("Switch to group 1 to 9", selection: groupKeys, other: prefs.moveHotkeyModifier,
                     problem: digitProblem(prefs.groupKeys) { .group($0) })
            if let typing = typingNote { Note(text: typing) }
            Divider().opacity(0.5)
            digitRow("Move window to group 1 to 9", selection: moveKeys, other: prefs.groupKeys,
                     problem: digitProblem(prefs.moveHotkeyModifier) { .moveToGroup($0) })
            ForEach(LayoutShortcut.groups, id: \.self) { action in
                Divider().opacity(0.5)
                HStack {
                    Text(action.title).font(.system(size: 13.5))
                    Spacer()
                    ShortcutRecorder(action: action, prefs: prefs)
                }
            }
            Note(text: "Last group jumps back and forth between two groups. Next window on stage goes through every app's windows, which ⌘` can't.")
        }
    }

    private func digitRow(_ title: String, selection: Binding<DigitModifier?>, other: DigitModifier?, problem: String?) -> some View {
        HStack(spacing: 6) {
            Text(title).font(.system(size: 13.5))
            Spacer()
            if let problem { Text(problem).font(.system(size: 11)).foregroundStyle(Theme.danger) }
            Picker(title, selection: selection) {
                ForEach(DigitModifier.allCases.filter { $0 != other }, id: \.self) { m in
                    Text("\(m.display)1 – \(m.display)9").tag(Optional(m))
                }
                Text("Off").tag(DigitModifier?.none)
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .fixedSize()
        }
    }

    private var groupKeys: Binding<DigitModifier?> {
        Binding(get: { prefs.groupKeys }, set: { new in
            prefs.groupHotkeysEnabled = new != nil
            if let new { prefs.groupHotkeyModifier = new }
            LayoutHotKeys.refresh()
        })
    }

    private var moveKeys: Binding<DigitModifier?> {
        Binding(get: { prefs.moveHotkeyModifier }, set: { new in
            prefs.moveHotkeyModifier = new
            LayoutHotKeys.refresh()
        })
    }

    /// The first of the nine shortcuts that doesn't work.
    private func digitProblem(_ keys: DigitModifier?, owner: (Int) -> ShortcutOwner) -> String? {
        guard let keys else { return nil }
        let blocked = prefs.shortcutPlan.blocked
        for (i, shortcut) in keys.shortcuts.enumerated() {
            if let winner = blocked[owner(i + 1)] { return "\(shortcut.display): used by \(winner.title)" }
            if let problem = hotKeys.problem(with: shortcut) { return "\(shortcut.display): \(problem)" }
        }
        return nil
    }

    private var typingNote: String? {
        guard let keys = prefs.groupKeys else { return nil }
        let needed = DigitModifier.neededCharacters(typed: KeyboardLayout.typed(by: keys.shortcuts))
        guard !needed.isEmpty else { return nil }
        let list = needed.map { "\(keys.display)\($0.digit) types \($0.character)" }.joined(separator: ", ")
        return "On your keyboard \(list). Pick other keys to type these again."
    }
}
