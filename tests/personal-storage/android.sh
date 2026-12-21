#!/bin/bash
# Requires a disposable, offline API 35+ AVD and independent adb server.
set -euo pipefail
cd "$(dirname "$0")/../.."
: "${ANDROID_SDK_ROOT:?}" "${ANDROID_SERIAL:?}" "${ANDROID_ADB_SERVER_PORT:?}"
[[ $ANDROID_SERIAL == emulator-* && $ANDROID_ADB_SERVER_PORT != 5037 ]]
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
tools="$ANDROID_SDK_ROOT/build-tools/35.0.0"
sdk="$ANDROID_SDK_ROOT/platforms/android-35/android.jar"
package="com.airsim.storage.fixture$(date +%s)"
fixture_adb() { "$ANDROID_SDK_ROOT/platform-tools/adb" -P "$ANDROID_ADB_SERVER_PORT" -s "$ANDROID_SERIAL" "$@"; }
wait_for_step() {
    for attempt in {1..45}; do
        fixture_adb logcat -d -s StorageFixture > "$out/events"
        if grep -Fq "$1 passed" "$out/events"; then return 0; fi
        if grep -Fq "$1 failed" "$out/events"; then break; fi
        sleep 0.5
    done
    cat "$out/events"
    return 1
}
mkdir -p "$out/classes" "$out/dex"
cat > "$out/AndroidManifest.xml" <<MANIFEST
<manifest xmlns:android="http://schemas.android.com/apk/res/android" package="$package">
<uses-sdk android:minSdkVersion="29" android:targetSdkVersion="35"/>
<application android:allowBackup="false" android:debuggable="true">
<activity android:name="com.airsim.phonecontrol.StorageFixture" android:exported="true"/>
<activity android:name="com.airsim.phonecontrol.StorageFixture\$Peer" android:exported="true" android:process=":peer"/>
</application></manifest>
MANIFEST
p=android-standalone/personal/src/com/airsim/phonecontrol
s=android/phone-control-app/src/com/airsim/phonecontrol
echo 'package com.airsim.phonecontrol; final class LocalMMS { static final int LIMIT = 1024 * 1024; }' > "$out/LocalMMS.java"
echo "package com.airsim.phonecontrol; final class AndroidAgentIdentity { static String agentID(android.content.Context c) { return c.getPackageName(); } }" > "$out/AndroidAgentIdentity.java"
javac --release 17 -cp "$sdk" -d "$out/classes" "$p"/{HostPreferences,PrivateVault,HostMMS,JournalStorage,SMSJournal,HostScreen,BridgeLog}.java "$s/E2EKeyStore.java" "$out/AndroidAgentIdentity.java" "$out/LocalMMS.java" tests/personal-storage/StorageFixture.java
"$tools/d8" --lib "$sdk" --min-api 29 --output "$out/dex" "$out"/classes/com/airsim/phonecontrol/*.class
"$tools/aapt2" link -o "$out/fixture.apk" -I "$sdk" --manifest "$out/AndroidManifest.xml"
(cd "$out/dex" && zip -q -j "$out/fixture.apk" classes.dex)
keytool -genkeypair -keystore "$out/test.jks" -storepass android -keypass android -alias local -dname CN=fixture -keyalg RSA -validity 1 >/dev/null 2>&1
"$tools/apksigner" sign --ks "$out/test.jks" --ks-pass pass:android "$out/fixture.apk"
fixture_adb install "$out/fixture.apk"
for step in seed interrupt legacy-damage credentials reinstall credentials concurrent damage credentials downgrade credentials revoke revoked keyloss; do
    if [[ $step == reinstall ]]; then fixture_adb install -r "$out/fixture.apk"; continue; fi
    fixture_adb shell am force-stop "$package"
    fixture_adb logcat -c
    if [[ $step == concurrent ]]; then
        fixture_adb shell am start -W -n "$package/com.airsim.phonecontrol.StorageFixture" --es step writer-one >/dev/null &
        writer=$!
        fixture_adb shell am start -W -n "$package/com.airsim.phonecontrol.StorageFixture\\\$Peer" --es step writer-two > /dev/null
        wait "$writer"
        wait_for_step writer-one
        wait_for_step writer-two
    fi
    fixture_adb shell am start -W -n "$package/com.airsim.phonecontrol.StorageFixture" --es step "$step" > /dev/null
    wait_for_step "$step"
    cat "$out/events"
    if [[ $step != seed && $step != interrupt && $step != legacy-damage ]]; then
        test -z "$(fixture_adb shell run-as "$package" ls -A shared_prefs)"
        fixture_adb exec-out run-as "$package" tar -cf - files cache no_backup > "$out/archive"
        test -s "$out/archive"
        python3 - "$out/archive" <<'PY'
import sys
data = open(sys.argv[1],"rb").read()
assert b"standalone_sms.local" in data and b"e2e_sms_keys.local" in data
import base64
key = bytes([47]) * 32
assert key not in data and base64.urlsafe_b64encode(key).rstrip(b'=') not in data
for enc in ("ascii","utf-16-le","utf-16-be"):
    assert "SYNTHETIC-STORAGE-DATA".encode(enc) not in data
PY
    fi
    if fixture_adb logcat -d | grep -aF SYNTHETIC-STORAGE-DATA > "$out/leak"; then exit 1; fi
done
echo "Android storage migration and marker scan passed"
