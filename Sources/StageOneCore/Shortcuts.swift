import Foundation

/// A key combination as Carbon's RegisterEventHotKey takes it. Pure so it can be tested
/// and stored; the modifier bits are Carbon's (cmdKey, shiftKey, optionKey, controlKey).
public struct Shortcut: Codable, Sendable, Equatable, Hashable {
    public var keyCode: UInt32
    public var modifiers: UInt32

    public static let command: UInt32 = 0x0100
    public static let shift: UInt32 = 0x0200
    public static let option: UInt32 = 0x0800
    public static let control: UInt32 = 0x1000

    public init(keyCode: UInt32, modifiers: UInt32) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    /// A global shortcut needs ⌃, ⌥ or ⌘, or it would swallow ordinary typing.
    public var isUsable: Bool { modifiers & (Self.command | Self.option | Self.control) != 0 }

    /// "⌃⌥←", in the order macOS menus use.
    public var display: String { Self.display(modifiers: modifiers) + KeyNames.name(keyCode) }

    static func display(modifiers: UInt32) -> String {
        var s = ""
        if modifiers & control != 0 { s += "⌃" }
        if modifiers & option != 0 { s += "⌥" }
        if modifiers & shift != 0 { s += "⇧" }
        if modifiers & command != 0 { s += "⌘" }
        return s
    }
}

/// Names for ANSI virtual key codes (kVK_*).
public enum KeyNames {
    static let table: [UInt32: String] = {
        var t: [UInt32: String] = [
            0: "A", 11: "B", 8: "C", 2: "D", 14: "E", 3: "F", 5: "G", 4: "H", 34: "I", 38: "J", 40: "K",
            37: "L", 46: "M", 45: "N", 31: "O", 35: "P", 12: "Q", 15: "R", 1: "S", 17: "T", 32: "U",
            9: "V", 13: "W", 7: "X", 16: "Y", 6: "Z",
            29: "0", 18: "1", 19: "2", 20: "3", 21: "4", 23: "5", 22: "6", 26: "7", 28: "8", 25: "9",
            123: "←", 124: "→", 125: "↓", 126: "↑",
            36: "↩", 48: "⇥", 49: "Space", 51: "⌫", 53: "⎋", 117: "⌦", 115: "↖", 119: "↘", 116: "⇞", 121: "⇟",
            27: "-", 24: "=", 33: "[", 30: "]", 41: ";", 39: "'", 43: ",", 47: ".", 44: "/", 42: "\\", 50: "`", 10: "§",
        ]
        let fkeys: [UInt32] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111]
        for (i, code) in fkeys.enumerated() { t[code] = "F\(i + 1)" }
        return t
    }()

    public static func name(_ keyCode: UInt32) -> String { table[keyCode] ?? "Key \(keyCode)" }
}

/// SO-042: the shortcuts that can be changed. SO-080 adds the command bar's and SO-155 the
/// group ones, which share the storage and the conflict check.
public enum LayoutShortcut: String, Codable, Sendable, CaseIterable {
    case leftHalf, rightHalf, fill, grid, commandBar, meetingMode, stageshot, pasteShelf
    case nextGroup, previousGroup, lastGroup, moveToNewGroup, cycleWindows, groupApps

    /// The window layout shortcuts.
    public static let layouts: [LayoutShortcut] = [.leftHalf, .rightHalf, .fill, .grid]
    /// SO-155: moving between groups, and between the windows on stage.
    public static let groups: [LayoutShortcut] = [.nextGroup, .previousGroup, .lastGroup, .moveToNewGroup, .cycleWindows, .groupApps]

    public var title: String {
        switch self {
        case .leftHalf: return "Left half"
        case .rightHalf: return "Right half"
        case .fill: return "Fill the stage"
        case .grid: return "Grid"
        case .commandBar: return "Command bar"
        case .meetingMode: return "Meeting mode"
        case .stageshot: return "Stageshot"
        case .pasteShelf: return "Paste shelf"
        case .nextGroup: return "Next group"
        case .previousGroup: return "Previous group"
        case .lastGroup: return "Last group"
        case .moveToNewGroup: return "Move window to a new group"
        case .cycleWindows: return "Next window on stage"
        case .groupApps: return "Group apps"
        }
    }

    public var defaultShortcut: Shortcut {
        let m = Shortcut.control | Shortcut.option
        switch self {
        case .leftHalf: return Shortcut(keyCode: 123, modifiers: m)
        case .rightHalf: return Shortcut(keyCode: 124, modifiers: m)
        case .fill: return Shortcut(keyCode: 126, modifiers: m)
        case .grid: return Shortcut(keyCode: 5, modifiers: m)
        // ⌘K clashes with many apps; ⌃Space is free unless several input sources are on.
        case .commandBar: return Shortcut(keyCode: 49, modifiers: Shortcut.control)
        // SO-110: ⌃⌥M (the prototype's ⌘⇧M is taken by Chrome and others).
        case .meetingMode: return Shortcut(keyCode: 46, modifiers: m)
        // SO-141: ⌃⌥S copies the stage (double-tap ⌥ does too).
        case .stageshot: return Shortcut(keyCode: 1, modifiers: m)
        // SO-145: only registered while the shelf is on, because Finder uses ⌥⌘V to move files.
        case .pasteShelf: return Shortcut(keyCode: 9, modifiers: Shortcut.option | Shortcut.command)
        // SO-155: ⌃⌥ types nothing on any layout, and macOS itself only uses ⌃⌥Space.
        // Tab is the switching key people know: ⌘⇥ is macOS's, ⌃⇥ changes browser tabs and
        // ⌥⇥ is AltTab's.
        case .nextGroup: return Shortcut(keyCode: 48, modifiers: m)
        case .previousGroup: return Shortcut(keyCode: 48, modifiers: m | Shortcut.shift)
        // L for last and W for window: Rectangle and Magnet use neither with ⌃⌥. Not ⌃⌥`,
        // because that key sits elsewhere on ISO keyboards.
        case .lastGroup: return Shortcut(keyCode: 37, modifiers: m)
        case .cycleWindows: return Shortcut(keyCode: 13, modifiers: m)
        // Next to ⌃⌥1 to ⌃⌥9, which move the window to an existing group. ⌃⌥N runs code in VS Code.
        case .moveToNewGroup: return Shortcut(keyCode: 29, modifiers: m)
        // SO-160: A for apps.
        case .groupApps: return Shortcut(keyCode: 0, modifiers: m)
        }
    }

    /// The shortcut in effect, given the user's overrides.
    public func shortcut(in overrides: [String: Shortcut]) -> Shortcut { overrides[rawValue] ?? defaultShortcut }
}

/// SO-155: the modifier held with 1 to 9.
public enum DigitModifier: String, Codable, Sendable, CaseIterable {
    case option, control, controlOption, optionShift, optionCommand, controlCommand

    public var modifiers: UInt32 {
        switch self {
        case .option: return Shortcut.option
        case .control: return Shortcut.control
        case .controlOption: return Shortcut.control | Shortcut.option
        case .optionShift: return Shortcut.option | Shortcut.shift
        case .optionCommand: return Shortcut.option | Shortcut.command
        case .controlCommand: return Shortcut.control | Shortcut.command
        }
    }

    public var display: String { Shortcut.display(modifiers: modifiers) }

    /// The number row's key codes. They name positions, so the same keys work on layouts that
    /// need ⇧ for digits (French AZERTY). The order isn't numeric: 5 is 23 and 6 is 22.
    static let digitKeyCodes: [UInt32] = [18, 19, 20, 21, 23, 22, 26, 28, 25]

    /// The shortcuts for 1 to 9, in order.
    public var shortcuts: [Shortcut] { Self.digitKeyCodes.map { Shortcut(keyCode: $0, modifiers: modifiers) } }

    /// The digits whose keys type something people need, given what each one types with this
    /// modifier. ⌥5 to ⌥9 are [ ] | { } on a German keyboard, and ⌥3 is # on a British one.
    public static func neededCharacters(typed: [String]) -> [(digit: Int, character: String)] {
        typed.enumerated().compactMap { i, s -> (digit: Int, character: String)? in
            guard let c = s.unicodeScalars.first, s.unicodeScalars.count == 1,
                  (0x21...0x7e).contains(c.value) || s == "€" else { return nil }
            return (digit: i + 1, character: s)
        }
    }
}

/// SO-155: what a shortcut does, for registering it and for naming conflicts.
public enum ShortcutOwner: Sendable, Hashable {
    case action(LayoutShortcut)
    case group(Int)
    case moveToGroup(Int)
    case saveScene

    public var title: String {
        switch self {
        case .action(let a): return a.title
        case .group(let n): return "Switch to group \(n)"
        case .moveToGroup(let n): return "Move window to group \(n)"
        case .saveScene: return "Save scene"
        }
    }
}

/// SO-155: which shortcuts to register. Each key combination goes to one owner; the others are
/// listed in `blocked` so Settings can say so.
public struct ShortcutPlan: Sendable, Equatable {
    public struct Entry: Sendable, Equatable {
        public var owner: ShortcutOwner
        public var shortcut: Shortcut
    }

    public static let saveScene = Shortcut(keyCode: 1, modifiers: Shortcut.command | Shortcut.shift)

    public private(set) var active: [Entry] = []
    /// The owner that lost its shortcut, and the one that has it.
    public private(set) var blocked: [ShortcutOwner: ShortcutOwner] = [:]

    /// Shortcuts the user picked come first, so a default added by an update never takes them.
    public init(overrides: [String: Shortcut], groupKeys: DigitModifier?, moveKeys: DigitModifier?) {
        var picked: [Entry] = [], defaults: [Entry] = []
        for action in LayoutShortcut.allCases {
            let entry = Entry(owner: .action(action), shortcut: action.shortcut(in: overrides))
            if overrides[action.rawValue] != nil { picked.append(entry) } else { defaults.append(entry) }
        }
        let groups = (groupKeys?.shortcuts ?? []).enumerated().map { Entry(owner: .group($0.offset + 1), shortcut: $0.element) }
        let moves = (moveKeys?.shortcuts ?? []).enumerated().map { Entry(owner: .moveToGroup($0.offset + 1), shortcut: $0.element) }

        var taken: [Shortcut: ShortcutOwner] = [:]
        var wanted = picked
        wanted.append(Entry(owner: .saveScene, shortcut: Self.saveScene))
        wanted += groups
        wanted += defaults
        wanted += moves
        for entry in wanted {
            if let winner = taken[entry.shortcut] {
                blocked[entry.owner] = winner
            } else {
                taken[entry.shortcut] = entry.owner
                active.append(entry)
            }
        }
    }

    /// What already uses `shortcut`, leaving out the owner being changed.
    public func conflict(for shortcut: Shortcut, except owner: ShortcutOwner) -> ShortcutOwner? {
        active.first { $0.shortcut == shortcut && $0.owner != owner }?.owner
    }
}
