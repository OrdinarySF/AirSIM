#!/bin/bash
# Offline simulator fixture. Never install, erase or alter an existing device.
set -euo pipefail
cd "$(dirname "$0")/../.."
legacy=$(git rev-parse --verify --end-of-options "${AIRSIM_LEGACY_REVISION:?Set AIRSIM_LEGACY_REVISION to a locally available migration fixture revision}^{commit}")
out=$(mktemp -d)
id=com.airsim.fixture.storage.$(uuidgen | tr -d - | tr A-Z a-z)
sim=
cleanup() {
    if [[ -n "$sim" ]]; then
        xcrun simctl shutdown "$sim" >/dev/null 2>&1 || true
        xcrun simctl delete "$sim"
    fi
    rm -rf "$out"
}
trap cleanup EXIT
sdk=$(xcrun --sdk iphonesimulator --show-sdk-path)
target=arm64-apple-ios17.0-simulator
git archive "$legacy" iOS/AirSIM iOS/Shared | tar -xf - -C "$out"

# Build actual legacy store code separately. Only the model declarations are
# extracted, as in test-sms-identity.sh, to avoid starting any network client.
compile_stores() {
    local root=$1 label=$2
    shift 2
    python3 - "$root/AirSIM/APIModels.swift" "$out/Models.swift" <<'PY'
from pathlib import Path
import sys
s = Path(sys.argv[1]).read_text()
models = s[s.index("struct CallRecord:"):s.index("struct CallStatus:")]
models += s[s.index("enum SMSDirection:"):s.index("struct SMSStatus:")]
Path(sys.argv[2]).write_text("import Foundation\nimport CryptoKit\n" + models)
PY
    xcrun --sdk iphonesimulator swiftc -sdk "$sdk" -target "$target" -whole-module-optimization \
        -emit-object "$root"/Shared/{AirSIMWidgetSnapshot,CallerNumber}.swift "$out/Models.swift" \
        "$root"/AirSIM/{ContactStore,LocalHistoryStore,SealedSMS,VoiceCrypto,E2EKeyStore,E2ESMS,E2ESMSPush}.swift \
        "$@" tests/personal-storage/main.swift -o "$out/$label.o"
}
compile_stores "$out/iOS" old -D LEGACY
compile_stores iOS new iOS/AirSIM/CloudBox.swift iOS/Shared/PersonalStorage.swift iOS/AirSIM/AgentVerboseTrace.swift

# The two reader apps run in distinct processes and have only the corresponding
# shared group. No device provisioning profiles, personal identities or APNs.
package() {
    local name=$1 bundle=$2 version=$3 object=$4
    local app="$out/$1.app"
    mkdir "$app"
    python3 - "$app/Info.plist" "$out/entitlements.plist" "$name" "$bundle" "$version" "$id" <<'PY'
import sys, plistlib
info, ent, name, bundle, version, base = sys.argv[1:]
metadata = dict(CFBundleExecutable="Fixture", CFBundleIdentifier=bundle, CFBundleName=name,
                CFBundleSupportedPlatforms=["iPhoneSimulator"], UIDeviceFamily=[1],
                CFBundleShortVersionString="1.0", CFBundleVersion=version,
                CFBundlePackageType="APPL", MinimumOSVersion="17.0")
app_id = "TEST123456." + bundle
rights = {"application-identifier": app_id, "keychain-access-groups": [app_id]}
if name != "Notification":
    metadata["AirSIMWidgetAppGroup"] = "group." + base + ".widgets"
    rights["com.apple.security.application-groups"] = [metadata["AirSIMWidgetAppGroup"]]
if name != "Widget":
    metadata["AirSIME2EKeychainGroup"] = "TEST123456." + base + ".sms"
    if name != "Denied":
        rights["keychain-access-groups"].append(metadata["AirSIME2EKeychainGroup"])
for target, data in [(info, metadata), (ent, rights)]:
    with open(target, "wb") as f: plistlib.dump(data, f)
PY
    xcrun --sdk iphonesimulator swiftc -sdk "$sdk" -target "$target" \
        -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __entitlements -Xlinker "$out/entitlements.plist" \
        "$out/$object.o" -o "$app/Fixture"
    codesign --force -s - "$app"
}
package Legacy "$id" 219 old
package Upgrade "$id" 221 new
package Widget "$id.widget" 221 new
package Notification "$id.notification" 221 new
package Denied "$id.denied" 221 new

# bootstatus can exit zero even on terminal Status=3. Keep system results
# independent of storage assertions and fail the run if either failed.
system_ok=1
boot_fixture() {
    local round=$1 log="$out/$1.boot"
    echo "boot $round"
    xcrun simctl bootstatus "$sim" -b -d > "$log" 2>&1 || { cat "$log"; return 1; }
    grep -A1 'isTerminal=YES' "$log" || true
    grep -E 'KeychainMigrator|PreferencesMigrator|status: (failed|error)' "$log" || true
    if grep -q 'Data Migration Failed' "$log" || ! grep -q 'Status=4294967295, isTerminal=YES' "$log"; then
        system_ok=0
        echo "Boot did not finish cleanly. Checking app storage independently."
        grep -E "Reason:|status: (failed|error)" "$log" | tail -2 || true
        # Collect a second observation on the same boot. Keep the original failure.
        sleep 10
        xcrun simctl bootstatus "$sim" -d > "$log.followup" 2>&1 || true
        echo "boot $round follow-up"
        grep -E 'already booted|isTerminal=YES|Migration Failed|Finished' "$log.followup" || true
        xcrun simctl spawn "$sim" log show --last 3m --style compact \
            --predicate 'process == "com.apple.datamigrator" AND eventMessage CONTAINS "Reporting migration failure"' \
            2>/dev/null | grep -F 'Reporting migration failure' || true
    fi
}
launch() {
    local bundle=$1 step=$2
    xcrun simctl launch --console --terminate-running-process "$sim" "$bundle" "$step" > "$out/log" 2>&1 || { tail -8 "$out/log"; return 1; }
    grep -F "storage $step passed" "$out/log" || { tail -8 "$out/log"; return 1; }
}
check_legacy_disk() {
    local data
    data=$(xcrun simctl get_app_container "$sim" "$id" data)
    python3 - "$data/Library/Preferences/$id.plist" "$1" <<'PY'
import pathlib, plistlib, sys
p = pathlib.Path(sys.argv[1])
values = plistlib.loads(p.read_bytes()) if p.exists() else {}
token = "airsim.voip-push-token"
marker = "AIRSIM-SYNTHETIC-MARKER-908241"
if sys.argv[2] == "removed":
    assert token not in values and not any(k.startswith("airsim.sms-sim-slots.") for k in values)
else:
    assert values.get(token) == marker
    assert marker.encode() in values["airsim.sms-sim-slots." + marker]
print("storage legacy preferences", sys.argv[2], "passed")
PY
}
sim=$(xcrun simctl create "Storage-$(uuidgen)" "${STORAGE_DEVICE:-iPhone Duo}" "${STORAGE_RUNTIME:-com.apple.CoreSimulator.SimRuntime.iOS-27-1}")
boot_fixture initial
xcrun simctl install "$sim" "$out/Legacy.app"
launch "$id" seed
launch "$id" reopen
check_legacy_disk before-update
xcrun simctl install "$sim" "$out/Upgrade.app"
check_legacy_disk after-update
launch "$id" interrupt
launch "$id" migrate
xcrun simctl install "$sim" "$out/Widget.app"
xcrun simctl install "$sim" "$out/Notification.app"
xcrun simctl install "$sim" "$out/Denied.app"
launch "$id.denied" previewDenied
launch "$id.widget" widget
launch "$id.notification" notification
xcrun simctl shutdown "$sim"
boot_fixture restart
# Verify the shared readers before the host can re-create any records.
launch "$id.widget" widget
launch "$id.notification" notification
launch "$id" verify
check_legacy_disk removed
xcrun simctl install "$sim" "$out/Upgrade.app"
launch "$id" verify
launch "$id.notification" notification
launch "$id" previewLegacy
launch "$id.notification" previewOn
launch "$id" previewDeleted
launch "$id.notification" previewOn
launch "$id" previewOff
launch "$id.notification" notification
launch "$id" previewEnable
launch "$id.notification" previewOn
launch "$id" previewInterrupted
launch "$id.notification" notification
launch "$id" previewEnable
launch "$id" previewCorrupt
launch "$id.notification" notification
launch "$id" previewOff
launch "$id" rotate
launch "$id.notification" rotated
launch "$id" revoke
launch "$id.notification" revoked
launch "$id" keyloss
echo "Application upgrade assertions passed"
if [[ $system_ok != 1 ]]; then echo "Simulator reported an unhealthy boot" >&2; exit 1; fi
