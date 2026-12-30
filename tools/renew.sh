#!/usr/bin/env bash
# Rebuild and reinstall the iPhone app, so its 7-day free signature starts again.
#
#   tools/renew.sh
#
# Optional environment variables:
#   PG_DEVICE         the iPhone to install on (name, UDID or identifier)
#   PG_IOS_BUNDLE_ID  override the bundle ID in Config/Local.xcconfig
#   PG_DISPLAY_NAME   override the home-screen name
set -euo pipefail

cd "$(dirname "$0")/.."

die() { echo "error: $*" >&2; exit 1; }

work="$(mktemp -d "${TMPDIR:-/tmp}/renew.XXXXXX")"
keep=0
cleanup() {
    if [ "$keep" = 1 ]; then echo "Logs kept in $work" >&2; else rm -rf "$work"; fi
}
trap cleanup EXIT

# Find the iPhone. xcodebuild needs its hardware UDID, whatever PG_DEVICE was given as.
xcrun devicectl list devices --json-output "$work/devices.json" >"$work/devices.log" 2>&1 \
    || { cat "$work/devices.log" >&2; die "could not list devices"; }
device="$(/usr/bin/python3 -I - "$work/devices.json" "${PG_DEVICE:-}" <<'PY'
import json, sys

wanted = sys.argv[2]
with open(sys.argv[1]) as f:
    devices = json.load(f)["result"]["devices"]

found = []
for d in devices:
    hardware = d.get("hardwareProperties", {})
    link = d.get("connectionProperties", {})
    udid = hardware.get("udid")
    if wanted:
        names = (udid, d.get("identifier"), d.get("deviceProperties", {}).get("name"))
        if wanted in names:
            found.append(udid or wanted)
    elif (hardware.get("deviceType") == "iPhone" and udid
          and link.get("pairingState") == "paired" and link.get("tunnelState") != "unavailable"):
        found.append(udid)

if wanted:
    print(found[0] if found else wanted)
elif len(found) == 1:
    print(found[0])
else:
    sys.exit("error: found %d available paired iPhones; set PG_DEVICE to choose one" % len(found))
PY
)"

# The project file is generated and not in git, so refresh it to pick up new source files.
if command -v xcodegen >/dev/null 2>&1; then
    xcodegen generate --quiet || die "xcodegen failed"
elif [ ! -d PrivateGram.xcodeproj ]; then
    die "PrivateGram.xcodeproj is missing; install XcodeGen"
fi

settings=()
if [ -n "${PG_IOS_BUNDLE_ID:-}" ]; then settings+=("PG_IOS_BUNDLE_ID=$PG_IOS_BUNDLE_ID"); fi
if [ -n "${PG_DISPLAY_NAME:-}" ]; then settings+=("PG_DISPLAY_NAME=$PG_DISPLAY_NAME"); fi

echo "Building..."
# The odd-looking expansion keeps an empty list from tripping "set -u" on macOS's old bash.
if ! xcodebuild -project PrivateGram.xcodeproj -scheme PrivateGram -configuration Release \
        -destination "id=$device" -derivedDataPath "$work/build" -allowProvisioningUpdates \
        ${settings[@]+"${settings[@]}"} build >"$work/build.log" 2>&1; then
    keep=1
    # Show Xcode's own words; fall back to the end of the log if no line is marked as an error.
    grep -E '(^|[ :])(fatal )?error:' "$work/build.log" | sort -u >&2 || tail -n 30 "$work/build.log" >&2
    die "build failed"
fi

app="$work/build/Build/Products/Release-iphoneos/PrivateGram.app"
[ -f "$app/embedded.mobileprovision" ] || die "the built app has no provisioning profile"
security cms -D -i "$app/embedded.mobileprovision" -o "$work/profile.plist" 2>/dev/null \
    || die "could not read the provisioning profile"
expires="$(plutil -extract ExpirationDate raw -o - "$work/profile.plist")" \
    || die "the provisioning profile has no expiry date"
seconds="$(date -j -u -f '%Y-%m-%dT%H:%M:%SZ' "$expires" +%s)" || die "unreadable expiry date: $expires"

if [ $((seconds - $(date +%s))) -le $((5 * 86400)) ]; then
    die "the expiry date did not move: still $expires. Xcode reused the old profile, so nothing was installed."
fi

echo "Installing (good until $expires)..."
attempt=0
until xcrun devicectl device install app --device "$device" "$app" >"$work/install.log" 2>&1; do
    attempt=$((attempt + 1))
    # Only a lost connection is worth another try.
    if [ "$attempt" -gt 3 ] || ! grep -qiE 'connection|tunnel|timed out|disconnected|network|CoreDeviceError error 4000' "$work/install.log"; then
        keep=1
        cat "$work/install.log" >&2
        die "install failed"
    fi
    echo "Connection dropped; trying again ($attempt of 3)..."
    sleep 5
done

echo "Done. The app works until $expires."
