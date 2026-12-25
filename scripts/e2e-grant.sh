#!/usr/bin/env bash
# SO-159: gives a built app Accessibility and Screen Recording access on a throwaway GitHub
# runner by writing the system TCC database, the way the runner images grant their own agent
# (actions/runner-images, configure-tccdb-macos.sh). Only possible there: SIP is off.
#   scripts/e2e-grant.sh "/Applications/Stage One.app" [--no-csreq]
# --no-csreq matches the app by bundle id only, without its code signature.
set -euo pipefail

# RUNNER_ENVIRONMENT keeps this away from a self-hosted runner, which is somebody's real Mac.
if [ "${CI:-}" != "true" ] || [ "${GITHUB_ACTIONS:-}" != "true" ] || [ "${RUNNER_ENVIRONMENT:-}" != "github-hosted" ]; then
    echo "error: this changes system privacy settings and only runs on a GitHub-hosted runner" >&2
    exit 64
fi

APP="$1"
DB="/Library/Application Support/com.apple.TCC/TCC.db"
BUNDLE_ID="$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$APP/Contents/Info.plist")"
case "$BUNDLE_ID" in
    *[!A-Za-z0-9.-]*|"") echo "error: unexpected bundle id '$BUNDLE_ID'" >&2; exit 1 ;;
esac

# The stored requirement is the app's own designated one. For an ad-hoc signature that is the
# code hash of each architecture, so the row only fits this exact build.
CSREQ="NULL"
if [ "${2:-}" != "--no-csreq" ]; then
    REQUIREMENT="$(codesign -d -r- "$APP" 2>/dev/null | sed -n 's/^#* *designated => //p' || true)"
    if [ -n "$REQUIREMENT" ]; then
        BLOB="$(mktemp)"
        csreq -r- -b "$BLOB" <<< "$REQUIREMENT"
        CSREQ="X'$(xxd -p "$BLOB" | tr -d '\n')'"
        rm -f "$BLOB"
    fi
    echo "Requirement: ${REQUIREMENT:-none found, matching by bundle id}"
fi

csrutil status || true
echo "TCC access columns: $(sudo sqlite3 "$DB" "SELECT group_concat(name, ',') FROM pragma_table_info('access');")"

# client_type 0 = bundle id, auth_value 2 = allowed, auth_reason 4 = system set, auth_version 1.
for service in kTCCServiceAccessibility kTCCServiceScreenCapture; do
    sudo sqlite3 "$DB" "INSERT OR REPLACE INTO access
        (service, client, client_type, auth_value, auth_reason, auth_version, csreq,
         indirect_object_identifier_type, indirect_object_identifier, flags, last_modified)
        VALUES ('$service', '$BUNDLE_ID', 0, 2, 4, 1, $CSREQ, 0, 'UNUSED', 0, CAST(strftime('%s','now') AS INTEGER));"
    COUNT="$(sudo sqlite3 "$DB" "SELECT count(*) FROM access WHERE service='$service' AND client='$BUNDLE_ID' AND auth_value=2;")"
    if [ "$COUNT" != "1" ]; then
        echo "error: $service was not recorded for $BUNDLE_ID" >&2
        exit 1
    fi
    echo "Granted $service to $BUNDLE_ID"
done

# macOS 15 also asks every month about apps that record without the system picker.
APPROVALS="$HOME/Library/Group Containers/group.com.apple.replayd/ScreenCaptureApprovals.plist"
mkdir -p "$(dirname "$APPROVALS")"
for key in "$BUNDLE_ID" "$APP/Contents/MacOS/StageOne"; do
    defaults write "$APPROVALS" "$key" -date "3024-01-01 00:00:00 +0000" || true
done

# Make the daemons read the new rows; launchd restarts them on demand.
sudo killall tccd 2>/dev/null || true
killall cfprefsd replayd 2>/dev/null || true
sleep 1
