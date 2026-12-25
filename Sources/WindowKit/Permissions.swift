import AppKit
import ApplicationServices
import CoreGraphics

/// Accessibility and Screen Recording access (used by onboarding, SO-001).
@MainActor
public enum Permissions {
    public static var accessibility: Bool { AXIsProcessTrusted() }

    /// Shows the system prompt that adds Stage One to the Accessibility list.
    public static func requestAccessibility() {
        let key = "AXTrustedCheckOptionPrompt" as CFString
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    public static var screenRecording: Bool { CGPreflightScreenCaptureAccess() }

    public static func requestScreenRecording() { _ = CGRequestScreenCaptureAccess() }

    /// Clears Stage One's own Accessibility and Screen Recording rows in Privacy & Security.
    ///
    /// After an update to a build signed differently, macOS keeps the old row switched on but no
    /// longer matches it to the app, so calls are refused while the switch still looks on.
    /// Removing the stale rows lets the next grant create a fresh one that matches this build,
    /// without the user hunting for the − button. Only touches this app's bundle id.
    @discardableResult
    public static func resetStaleGrants() -> Bool {
        guard let bundleID = Bundle.main.bundleIdentifier else { return false }
        var ok = true
        for service in ["Accessibility", "ScreenCapture"] {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
            p.arguments = ["reset", service, bundleID]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            do {
                try p.run()
                p.waitUntilExit()
                ok = ok && p.terminationStatus == 0
            } catch {
                ok = false
            }
        }
        return ok
    }

    public static func openAccessibilitySettings() {
        open("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
    }

    public static func openScreenRecordingSettings() {
        open("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
    }

    private static func open(_ s: String) {
        if let url = URL(string: s) { NSWorkspace.shared.open(url) }
    }
}
