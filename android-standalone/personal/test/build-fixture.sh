#!/bin/bash
# Separate same-certificate instrumentation for a disposable API 36 emulator only.
set -euo pipefail
cd "$(dirname "$0")"
out=${1:?temporary output directory with assets/loopback.crt required}
tools="$ANDROID_SDK_ROOT/build-tools/35.0.0"
android="$ANDROID_SDK_ROOT/platforms/android-35/android.jar"
mkdir -p "$out/classes" "$out/dex"
javac --release 17 -classpath "$android:../../build/personal/classes" -d "$out/classes" *.java
"$tools/d8" --min-api 29 --lib "$android" --classpath ../../build/personal/classes --output "$out/dex" "$out"/classes/com/airsim/phonecontrol/*.class
"$tools/aapt2" link -I "$android" --manifest AndroidManifest.xml -A "$out/assets" -o "$out/fixture.apk"
(cd "$out" && zip -qj fixture.apk dex/classes.dex)
"$tools/apksigner" sign --ks "$AIRSIM_ANDROID_KEYSTORE" --ks-key-alias "$AIRSIM_ANDROID_KEY_ALIAS" \
    --ks-pass env:AIRSIM_ANDROID_KEYSTORE_PASSWORD --key-pass env:AIRSIM_ANDROID_KEY_PASSWORD "$out/fixture.apk"
