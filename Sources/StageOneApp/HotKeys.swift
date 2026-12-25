import AppKit
import Carbon.HIToolbox
import StageOneCore

/// Global hotkeys through Carbon's RegisterEventHotKey (no extra permission needed).
@MainActor
final class HotKeys: ObservableObject {
    static let shared = HotKeys()

    /// SO-155: shortcuts that don't work, or not reliably, and why. Shown in Settings › Shortcuts.
    @Published private var refusals: [Shortcut: String] = [:]
    @Published private var systemShortcuts: Set<Shortcut> = []

    private var refs: [UInt32: EventHotKeyRef] = [:]
    private var actions: [UInt32: () -> Void] = [:]
    private var nextID: UInt32 = 1
    private var handler: EventHandlerRef?
    private static let signature: OSType = 0x5354_4731 // "STG1"

    private init() {}

    private func installHandler() {
        guard handler == nil else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let callback: EventHandlerUPP = { _, event, _ in
            guard let event else { return OSStatus(eventNotHandledErr) }
            var hk = EventHotKeyID()
            let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                           nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
            guard status == noErr else { return status }
            let id = hk.id
            MainActor.assumeIsolated { HotKeys.shared.fire(id) }
            return noErr
        }
        InstallEventHandler(GetApplicationEventTarget(), callback, 1, &spec, nil, &handler)
    }

    /// Registers a hotkey and returns its id (for unregistering), or nil when macOS refuses it.
    @discardableResult
    func register(_ shortcut: Shortcut, action: @escaping () -> Void) -> UInt32? {
        installHandler()
        let id = nextID
        nextID += 1
        // A plain registration succeeds even when another app has the same keys. Asking for them
        // exclusively first finds that out; they're given back at once so other apps can use them.
        let (probe, probeStatus) = carbonRegister(shortcut, id: id, options: OptionBits(kEventHotKeyExclusive))
        if let probe { UnregisterEventHotKey(probe) }
        let (ref, status) = carbonRegister(shortcut, id: id, options: OptionBits(kEventHotKeyNoOptions))

        var problem: String?
        if probeStatus == OSStatus(eventHotKeyExistsErr) || status == OSStatus(eventHotKeyExistsErr) {
            problem = "Another app uses this"
        } else if ref == nil {
            problem = "macOS refused this"
        }
        if refusals[shortcut] != problem { refusals[shortcut] = problem }

        guard let ref else { return nil }
        refs[id] = ref
        actions[id] = action
        return id
    }

    private func carbonRegister(_ s: Shortcut, id: UInt32, options: OptionBits) -> (EventHotKeyRef?, OSStatus) {
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(s.keyCode, s.modifiers, EventHotKeyID(signature: Self.signature, id: id),
                                         GetApplicationEventTarget(), options, &ref)
        return (status == noErr ? ref : nil, status)
    }

    func unregister(_ id: UInt32) {
        if let ref = refs.removeValue(forKey: id) { UnregisterEventHotKey(ref) }
        actions[id] = nil
    }

    fileprivate func fire(_ id: UInt32) { actions[id]?() }

    static let command = UInt32(cmdKey)
    static let shift = UInt32(shiftKey)

    // MARK: Conflicts (SO-155)

    /// Why a registered shortcut may not work, or nil.
    func problem(with shortcut: Shortcut) -> String? {
        if let refusal = refusals[shortcut] { return refusal }
        return systemShortcuts.contains(shortcut) ? "macOS uses this" : nil
    }

    /// RegisterEventHotKey accepts macOS's own shortcuts, but macOS handles the keys first and
    /// the hotkey never fires, so they have to be looked up.
    func refreshSystemShortcuts() {
        var list: Unmanaged<CFArray>?
        guard CopySymbolicHotKeys(&list) == noErr,
              let entries = list?.takeRetainedValue() as? [[String: Any]] else { return }
        let modifierBits = Shortcut.command | Shortcut.shift | Shortcut.option | Shortcut.control
        var found: Set<Shortcut> = []
        for e in entries {
            guard e[kHISymbolicHotKeyEnabled as String] as? Bool == true,
                  let code = e[kHISymbolicHotKeyCode as String] as? Int, (0..<0xffff).contains(code),
                  let mods = e[kHISymbolicHotKeyModifiers as String] as? Int else { continue }
            found.insert(Shortcut(keyCode: UInt32(code), modifiers: UInt32(truncatingIfNeeded: mods) & modifierBits))
        }
        // ⌃Space and ⌃⌥Space switch input sources, which does nothing with only one.
        if !KeyboardLayout.hasSeveralInputSources {
            found.remove(Shortcut(keyCode: 49, modifiers: Shortcut.control))
            found.remove(Shortcut(keyCode: 49, modifiers: Shortcut.control | Shortcut.option))
        }
        if found != systemShortcuts { systemShortcuts = found }
    }
}

extension Shortcut {
    /// Carbon modifier bits for AppKit flags. Caps Lock and fn are left out.
    static func modifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var m: UInt32 = 0
        if flags.contains(.command) { m |= command }
        if flags.contains(.shift) { m |= shift }
        if flags.contains(.option) { m |= option }
        if flags.contains(.control) { m |= control }
        return m
    }
}

/// SO-155: what the current keyboard layout does with a key.
@MainActor
enum KeyboardLayout {
    static var hasSeveralInputSources: Bool {
        let filter: [String: Any] = [
            kTISPropertyInputSourceCategory as String: kTISCategoryKeyboardInputSource as String,
            kTISPropertyInputSourceIsSelectCapable as String: true,
        ]
        let sources = TISCreateInputSourceList(filter as CFDictionary, false)?.takeRetainedValue()
        return sources.map { CFArrayGetCount($0) > 1 } ?? false
    }

    /// What each shortcut would type if it weren't a hotkey ("" for nothing).
    static func typed(by shortcuts: [Shortcut]) -> [String] {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let property = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return [] }
        let data = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue() as Data
        let keyboard = UInt32(LMGetKbdType())
        return data.withUnsafeBytes { raw -> [String] in
            guard let layout = raw.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return [] }
            return shortcuts.map { s in
                guard s.modifiers & (Shortcut.command | Shortcut.control) == 0 else { return "" }
                var deadKeys: UInt32 = 0
                var length = 0
                var chars = [UniChar](repeating: 0, count: 4)
                let status = UCKeyTranslate(layout, UInt16(s.keyCode), UInt16(kUCKeyActionDown), (s.modifiers >> 8) & 0xff,
                                            keyboard, OptionBits(kUCKeyTranslateNoDeadKeysMask), &deadKeys,
                                            chars.count, &length, &chars)
                return status == noErr ? String(utf16CodeUnits: chars, count: length) : ""
            }
        }
    }
}

/// SO-021: ⌥1 to ⌥9 switch groups; holding ⌥ shows number badges on the strip.
/// SO-155: ⌃⌥1 to ⌃⌥9 move the focused window. Both modifiers can be changed or turned off.
@MainActor
final class GroupHotKeys {
    static let shared = GroupHotKeys()
    private var ids: [UInt32] = []
    private var monitors: [Any] = []
    private var releaseCheck: Timer?

    func install() {
        uninstall()
        let prefs = Preferences.shared
        for entry in prefs.shortcutPlan.active {
            let action: () -> Void
            switch entry.owner {
            case .group(let n): action = { StageController.shared.switchTo(index: n - 1) }
            case .moveToGroup(let n): action = { LayoutHotKeys.moveFocusedWindow(toGroup: n) }
            case .action, .saveScene: continue
            }
            if let id = HotKeys.shared.register(entry.shortcut, action: action) { ids.append(id) }
        }
        guard prefs.groupKeys != nil else { return }
        if let g = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged, handler: { e in
            let held = Shortcut.modifiers(from: e.modifierFlags)
            MainActor.assumeIsolated { GroupHotKeys.shared.modifiersChanged(held) }
        }) { monitors.append(g) }
        if let l = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged, handler: { e in
            let held = Shortcut.modifiers(from: e.modifierFlags)
            MainActor.assumeIsolated { GroupHotKeys.shared.modifiersChanged(held) }
            return e
        }) { monitors.append(l) }
    }

    private func modifiersChanged(_ held: UInt32) {
        showBadges(held == Preferences.shared.groupKeys?.modifiers)
    }

    /// The key-up can be missed (a password field, a switcher or another Space takes it), so
    /// while the badges show, the keyboard itself is checked too.
    private func showBadges(_ show: Bool) {
        let model = StripManager.shared.model
        guard model.showNumbers != show else { return }
        model.showNumbers = show
        releaseCheck?.invalidate()
        releaseCheck = nil
        guard show else { return }
        let t = Timer(timeInterval: 0.25, repeats: true) { _ in
            MainActor.assumeIsolated {
                GroupHotKeys.shared.modifiersChanged(Shortcut.modifiers(from: NSEvent.modifierFlags))
            }
        }
        RunLoop.main.add(t, forMode: .common)
        releaseCheck = t
    }

    func uninstall() {
        ids.forEach { HotKeys.shared.unregister($0) }
        ids.removeAll()
        monitors.forEach { NSEvent.removeMonitor($0) }
        monitors.removeAll()
        showBadges(false)
    }
}
