// Reads the real desktop for the end-to-end test (SO-159), without any Stage One code, so the
// app is never the judge of its own work. Every answer is one line of JSON.
//
//   probe serve               reads lines of pids on stdin, answers each with those apps' windows
//   probe order               ids of the windows on screen, front to back
//   probe screens             display frames in the top-left global space, and Reduce Motion
//   probe front               the frontmost app
//   probe pids <bundle id>    running copies of an app
//   probe quit <pid>          asks an app to quit, like its Quit menu item
import AppKit
import CoreGraphics

func emit(_ value: Any) {
    guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]) else {
        print("null")
        return
    }
    print(String(decoding: data, as: UTF8.self))
}

func windowInfo(_ options: CGWindowListOption) -> [[String: Any]] {
    let info = CGWindowListCopyWindowInfo(options.union(.excludeDesktopElements), kCGNullWindowID) as? [[String: Any]]
    return (info ?? []).filter { ($0[kCGWindowLayer as String] as? Int) == 0 }
}

func windows(of pids: Set<Int>) -> [[String: Any]] {
    windowInfo(.optionAll).compactMap { w -> [String: Any]? in
        guard let pid = w[kCGWindowOwnerPID as String] as? Int, pids.contains(pid),
              let id = w[kCGWindowNumber as String] as? Int,
              let bounds = w[kCGWindowBounds as String] as? [String: Any],
              let x = bounds["X"] as? Double, let y = bounds["Y"] as? Double,
              let width = bounds["Width"] as? Double, let height = bounds["Height"] as? Double else { return nil }
        return ["id": id, "pid": pid, "frame": [x, y, width, height],
                "onscreen": (w[kCGWindowIsOnscreen as String] as? Bool) ?? false]
    }
}

@MainActor
func screens() -> [String: Any] {
    let all = NSScreen.screens
    let height = all.first?.frame.height ?? 0
    func flip(_ r: NSRect) -> [Double] {
        [Double(r.minX), Double(height - r.maxY), Double(r.width), Double(r.height)]
    }
    let list: [[String: Any]] = all.map { ["frame": flip($0.frame), "visible": flip($0.visibleFrame)] }
    return ["screens": list, "reduceMotion": NSWorkspace.shared.accessibilityDisplayShouldReduceMotion]
}

@main
struct Main {
    @MainActor static func main() {
        setvbuf(stdout, nil, _IOLBF, 0)
        let args = Array(CommandLine.arguments.dropFirst())
        switch args.first ?? "" {
        case "serve":
            while let line = readLine() {
                autoreleasepool { emit(windows(of: Set(line.split(separator: " ").compactMap { Int($0) }))) }
            }
        case "order":
            emit(windowInfo(.optionOnScreenOnly).compactMap { $0[kCGWindowNumber as String] as? Int })
        case "screens":
            emit(screens())
        case "front":
            let app = NSWorkspace.shared.frontmostApplication
            emit(["pid": Int(app?.processIdentifier ?? 0), "bundle": app?.bundleIdentifier ?? ""] as [String: Any])
        case "pids" where args.count == 2:
            emit(NSRunningApplication.runningApplications(withBundleIdentifier: args[1]).map { Int($0.processIdentifier) })
        case "quit" where args.count == 2:
            emit(Int32(args[1]).flatMap { NSRunningApplication(processIdentifier: $0) }?.terminate() ?? false)
        default:
            FileHandle.standardError.write(Data("usage: probe serve|order|screens|front|pids <bundle id>|quit <pid>\n".utf8))
            exit(64)
        }
    }
}
