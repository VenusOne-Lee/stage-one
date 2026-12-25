import AppKit

// Before anything touches windows: a second copy hands over to the first (SO-158).
guard Lifecycle.claim() else { exit(0) }

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
