#!/bin/bash
# Build the Personal debug APK first. This runs only JVM/macOS processes on ephemeral loopback ports.
set -euo pipefail
cd "$(dirname "$0")/../.."
out=$(mktemp -d "${TMPDIR:-/tmp}/airsim-lan.XXXXXXXX")
trap 'rm -rf "$out"' EXIT
a=android/phone-control-app
built=android-standalone/build/personal/classes
sdk=${ANDROID_SDK_ROOT:-"$HOME/Library/Android/sdk"}/platforms/android-35/android.jar
test -f "$built/com/airsim/phonecontrol/LanSession.class"
test -f "$sdk"
crypto=$(sh "$a/crypto-dependency.sh")
json=$a/build/dependencies/json-20240303.jar
if [[ ! -f "$json" ]]; then
    curl -fsSL https://repo.maven.apache.org/maven2/org/json/json/20240303/json-20240303.jar -o "$json"
fi
test "$(shasum -a 256 "$json" | awk '{print $1}')" = 3cf6cd6892e32e2b4c1c39e0f52f5248a2f5b37646fdfbb79a66b46b618414ed
cp="$out:$json:$crypto:$built:$sdk"
cat > "$out/Context.java" <<'JAVA'
package android.content;
public class Context {
    public static final int MODE_PRIVATE = 0;
    private final SharedPreferences values = new SharedPreferences();
    public Context getApplicationContext() { return this; }
    public SharedPreferences getSharedPreferences(String file, int mode) {
        if (!file.equals("vowlan_pairing")) throw new AssertionError();
        return values;
    }
}
JAVA
echo 'package android.os; public class SystemClock { public static long elapsedRealtime() {return System.nanoTime()/1_000_000;} }' > "$out/SystemClock.java"
echo 'package android.os; public class Build { public static String MODEL="secret-model", MANUFACTURER="secret-maker"; }' > "$out/Build.java"
javac --release 17 -cp "$cp" -d "$out" "$out"/*.java \
    "$a"/src/com/airsim/phonecontrol/{HostPreferences,VoWLANPairingStore}.java "$a"/test/android/content/SharedPreferences.java "$a"/test/android/util/Base64.java \
    "$a"/test/pcm/com/airsim/phonecontrol/RemoteAudioSessionRegistry.java \
    "$a"/test/owned-dial/com/airsim/phonecontrol/AgentClient.java \
    "$a"/test/gateway-lifecycle/com/airsim/phonecontrol/RuntimeMode.java \
    "$a"/test/com/airsim/phonecontrol/BridgeLog.java tests/lan/Gateway.java
swiftc -parse-as-library iOS/AirSIM/{LANSession,SamsungPairingCrypto}.swift tests/lan/Interop.swift -o "$out/interop"
"$out/interop" "$cp"
