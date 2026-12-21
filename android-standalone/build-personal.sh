#!/bin/sh
# Separate application data and providers. Never attempt to replace the upstream APK.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
mkdir -p "$ROOT/build"
MANIFEST="$ROOT/build/PersonalManifest.xml"
python3 "$ROOT/personal/manifest.py" "$ROOT/AndroidManifest.xml" "$MANIFEST"
grep -q 'package="com.airsim.phonecontrol.standalone.personal"' "$MANIFEST"
grep -q 'android:debuggable="false"' "$MANIFEST"
AIRSIM_ANDROID_MANIFEST="$MANIFEST" \
AIRSIM_ANDROID_OUTPUT_DIR="$ROOT/build/personal" \
AIRSIM_ANDROID_OUTPUT_BASENAME="AirSIM-Personal-ASV1" \
exec "$ROOT/../android/phone-control-app/build.sh" --personal
