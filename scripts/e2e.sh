#!/usr/bin/env bash
# SO-159: runs a built Stage One against real windows on a GitHub-hosted macOS runner.
#   scripts/e2e.sh dist/StageOne-0.1.0.dmg     (or a path to Stage One.app)
# Sets the machine up, then hands over to scripts/e2e.py for the scenarios.
# Results, screenshots and logs go to e2e-results/.
set -euo pipefail
cd "$(dirname "$0")/.."

if [ "$(uname)" != "Darwin" ] || [ "${CI:-}" != "true" ] || [ "${GITHUB_ACTIONS:-}" != "true" ] \
    || [ "${RUNNER_ENVIRONMENT:-}" != "github-hosted" ]; then
    echo "error: this resets Stage One and changes privacy settings; it only runs on a GitHub-hosted macOS runner" >&2
    exit 64
fi

SOURCE="${1:?usage: scripts/e2e.sh <Stage One.dmg or Stage One.app>}"
RESULTS="$PWD/e2e-results"
WORK="$(mktemp -d)"
APP="/Applications/Stage One.app"
BUNDLE_ID="africa.venusone.StageOne"
mkdir -p "$RESULTS"

collect() {
    status=$?
    trap - EXIT
    if [ "$status" -ne 0 ]; then
        echo "Collecting logs"
        screencapture -x "$RESULTS/final.png" || true
        cp "$HOME/Library/Application Support/StageOne/parked.json" "$RESULTS/" 2>/dev/null || true
        defaults export "$BUNDLE_ID" "$RESULTS/preferences.plist" || true
        # macOS writes a crash report up to a minute after the crash.
        for _ in $(seq 1 45); do
            for reports in "$HOME/Library/Logs/DiagnosticReports" /Library/Logs/DiagnosticReports; do
                sudo find "$reports" -name "*tage*One*.ips" -exec cp {} "$RESULTS/" \; 2>/dev/null || true
            done
            sudo chown -R "$USER" "$RESULTS" || true
            ls "$RESULTS"/*.ips >/dev/null 2>&1 && break
            sleep 2
        done
        log show --last 8m --style compact \
            --predicate "process == \"StageOne\" OR process == \"stage\" OR (subsystem == \"com.apple.TCC\" AND eventMessage CONTAINS[c] \"StageOne\")" \
            > "$RESULTS/system.log" 2>&1 || true
        echo "== Stage One's own log"
        tail -40 "$HOME/Library/Application Support/StageOne/run.log" || true
        for log in "$RESULTS"/stage-one-*.err.log; do
            [ -s "$log" ] && echo "== $log" && tail -30 "$log"
        done
        echo "== Why it stopped, from the system log"
        grep -iE "fatal error|uncaught|terminating app|sigtrap|sigabrt|sigsegv|overlapping accesses" "$RESULTS/system.log" | tail -20 || true
        /usr/bin/log show --last 8m --style compact \
            --predicate 'process == "launchd" AND eventMessage CONTAINS "StageOne" AND eventMessage CONTAINS "exited"' 2>/dev/null | tail -10 || true
        ls "$RESULTS"/*.ips >/dev/null 2>&1 || { echo "No crash report. Reports on this machine:"; ls -t "$HOME/Library/Logs/DiagnosticReports" /Library/Logs/DiagnosticReports | head -30; }
        for report in "$RESULTS"/*.ips; do
            [ -e "$report" ] && python3 scripts/e2e-crash.py "$report"
        done
    fi
    exit "$status"
}
trap collect EXIT

echo "== Install"
rm -rf "$APP"
case "$SOURCE" in
    *.dmg)
        mkdir "$WORK/dmg"
        hdiutil attach -nobrowse -readonly -mountpoint "$WORK/dmg" "$SOURCE"
        ditto "$WORK/dmg/Stage One.app" "$APP"
        hdiutil detach "$WORK/dmg" || true
        ;;
    *) ditto "$SOURCE" "$APP" ;;
esac
codesign --verify --strict "$APP"

echo "== Test apps"
swiftc -swift-version 5 -parse-as-library -O Tests/E2E/Probe.swift -o "$WORK/probe"
swiftc -swift-version 5 -parse-as-library -O Tests/E2E/WindowsApp.swift -o "$WORK/windows"
for name in Alpha Beta Gamma; do
    bundle="$WORK/E2E $name.app"
    id="africa.venusone.e2e.$(echo "$name" | tr '[:upper:]' '[:lower:]')"
    mkdir -p "$bundle/Contents/MacOS"
    cp "$WORK/windows" "$bundle/Contents/MacOS/windows"
    cat > "$bundle/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>windows</string>
    <key>CFBundleIdentifier</key><string>$id</string>
    <key>CFBundleName</key><string>E2E $name</string>
    <key>CFBundleDisplayName</key><string>E2E $name</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST
    codesign --force --sign - "$bundle"
done

echo "== Settings"
defaults write com.apple.WindowManager GloballyEnabled -bool false
# The runner image turns Reduce Motion on; people have it off, so test the switch motion.
defaults write com.apple.universalaccess reduceMotion -bool false || echo "warning: could not turn Reduce Motion off"
rm -rf "$HOME/Library/Application Support/StageOne"
defaults delete "$BUNDLE_ID" 2>/dev/null || true
defaults write "$BUNDLE_ID" onboardingDone -bool true
defaults write "$BUNDLE_ID" paused -bool false
defaults write "$BUNDLE_ID" stripEdge left
defaults write "$BUNDLE_ID" overlapMode reserve
defaults write "$BUNDLE_ID" stripSize full
defaults write "$BUNDLE_ID" pasteShelf -bool true
# SO-142: one private window, which must never show up in what `stage context` and `find` read.
PRIVATE='{"apps":["com.apple.mail"],"titles":[{"pattern":"Gamma 2"}]}'
defaults write "$BUNDLE_ID" privateList -data "$(printf '%s' "$PRIVATE" | xxd -p | tr -d '\n')"

echo "== Privacy access"
if ! scripts/e2e-grant.sh "$APP"; then
    echo "::error title=End-to-end test BLOCKED::Could not grant Accessibility on this runner. No window behaviour was tested."
    exit 2
fi

echo "== Scenarios"
python3 scripts/e2e.py --app "$APP" --work "$WORK" --results "$RESULTS"
