// A small app whose only job is to own real windows for the end-to-end test (SO-159).
// scripts/e2e.sh compiles it once and wraps it in several bundles with different ids.
//
//   --state <file>                  where to report the pid, window numbers and moves
//   --window "<title>|x,y,w,h"      a window to open at launch (repeatable, first one in front)
//   --extra "<title>|x,y,w,h"       a window to open on SIGUSR1
//   --toolbar yes                   give windows a toolbar in their title bar, like Finder's
//   --poke "x,y"                    where SIGUSR2 moves the first window
//
// Frames use the top-left global space, like the rest of the project.
import AppKit

struct Spec {
    var title: String
    var frame: CGRect

    init?(_ text: String) {
        let parts = text.split(separator: "|", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return nil }
        let n = parts[1].split(separator: ",").compactMap { Double($0) }
        guard n.count == 4 else { return nil }
        title = parts[0]
        frame = CGRect(x: n[0], y: n[1], width: n[2], height: n[3])
    }
}

@MainActor
final class WindowsApp: NSObject, NSApplicationDelegate {
    private var specs: [Spec] = []
    private var extra: Spec?
    private var poke: CGPoint?
    private var toolbar = false
    private var stateFile = ""
    private var windows: [NSWindow] = []
    private var moves = 0
    private var signals: [DispatchSourceSignal] = []

    func parse(_ args: [String]) {
        var i = 0
        while i + 1 < args.count {
            let value = args[i + 1]
            switch args[i] {
            case "--state": stateFile = value
            case "--window": if let s = Spec(value) { specs.append(s) }
            case "--toolbar": toolbar = value == "yes"
            case "--extra": extra = Spec(value)
            case "--poke":
                let n = value.split(separator: ",").compactMap { Double($0) }
                if n.count == 2 { poke = CGPoint(x: n[0], y: n[1]) }
            default:
                i += 1
                continue
            }
            i += 2
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        for spec in specs.reversed() { windows.insert(open(spec), at: 0) }
        NSApp.activate(ignoringOtherApps: true)
        on(SIGUSR1) { app in
            guard let spec = app.extra else { return }
            app.extra = nil
            app.windows.append(app.open(spec))
        }
        on(SIGUSR2) { app in
            guard let p = app.poke, let w = app.windows.first else { return }
            w.setFrameTopLeftPoint(NSPoint(x: p.x, y: app.primaryHeight - p.y))
            app.moves += 1
        }
        report()
    }

    private var primaryHeight: CGFloat { NSScreen.screens.first?.frame.height ?? 0 }

    private func on(_ number: Int32, _ action: @escaping @MainActor (WindowsApp) -> Void) {
        signal(number, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                action(self)
                self.report()
            }
        }
        source.resume()
        signals.append(source)
    }

    private func open(_ spec: Spec) -> NSWindow {
        let f = spec.frame
        let frame = NSRect(x: f.minX, y: primaryHeight - f.maxY, width: f.width, height: f.height)
        let w = NSWindow(contentRect: frame, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                         backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.isRestorable = false
        w.title = spec.title
        let label = NSTextField(labelWithString: spec.title)
        label.font = NSFont.systemFont(ofSize: 28, weight: .bold)
        label.frame = NSRect(x: 20, y: 20, width: 340, height: 40)
        w.contentView?.addSubview(label)
        if toolbar {
            w.toolbar = NSToolbar(identifier: "e2e")
            w.toolbarStyle = .unified
        }
        w.setFrame(frame, display: true)
        w.makeKeyAndOrderFront(nil)
        return w
    }

    private func report() {
        let list: [[String: Any]] = windows.map { ["title": $0.title, "id": $0.windowNumber] }
        let state: [String: Any] = ["pid": Int(ProcessInfo.processInfo.processIdentifier), "moves": moves, "windows": list]
        guard let data = try? JSONSerialization.data(withJSONObject: state) else { return }
        try? data.write(to: URL(fileURLWithPath: stateFile), options: .atomic)
    }
}

@main
struct Main {
    @MainActor static let delegate = WindowsApp()

    @MainActor static func main() {
        let app = NSApplication.shared
        delegate.parse(Array(CommandLine.arguments.dropFirst()))
        app.setActivationPolicy(.regular)
        app.delegate = delegate
        app.run()
    }
}
