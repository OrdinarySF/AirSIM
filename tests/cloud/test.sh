#!/bin/bash
# Local only. SDK/JDK and the pinned dependencies must be available already.
set -euo pipefail
cd "$(dirname "$0")/../.."
export JAVA_HOME=${JAVA_HOME:-$(/usr/libexec/java_home -v 17)}
export PATH="$JAVA_HOME/bin:$PATH"
export OUT="$(mktemp -d "${TMPDIR:-/tmp}/airsim-cloud.XXXXXX")"
trap 'rm -rf "$OUT"' EXIT
A=android/phone-control-app
S=com/airsim/phonecontrol
D="$A/build/dependencies"
JAR="${ANDROID_SDK_ROOT:-$HOME/Library/Android/sdk}/platforms/android-35/android.jar"
export HOST_CP="$OUT/fakes:$OUT/classes:$D/*:$JAR"
javac --release 17 -cp "$JAR:$D/*" -d "$OUT/classes" \
  -sourcepath "android-standalone/personal/src:$A/src:android/phone-audio-bridge/src" \
  "$A/src/$S"/{StandaloneAgentService,StandaloneAgentGateway}.java
# Compile shared preference callers against the in-memory Android ABI.
javac --release 17 -cp "$OUT/classes:$D/*:$JAR" -d "$OUT/fakes" \
  "$A/test/android/content"/{Context,SharedPreferences,Intent,IntentFilter,ComponentName}.java \
  "$A/test/android/content/pm/"*.java "$A/test/cloud-call/$S/VoiceWrappingKey.java" \
  "$A/src/$S"/{HostPreferences,VoiceKeyStore,StandaloneSMSStore,E2EKeyStore}.java tests/cloud/Fixture.java
swiftc -suppress-warnings iOS/AirSIM/{CloudBox,CloudInbox,VoiceCrypto,E2ESMS,E2EKeyStore,PrivateCloud,RelayEgressGate}.swift \
   tests/cloud/main.swift -o "$OUT/swift"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 -subj /CN=localhost \
   -addext extendedKeyUsage=serverAuth -addext subjectAltName=IP:127.0.0.1 -out "$OUT/server.crt" -keyout "$OUT/server.key" 2>/dev/null
if [ "${1:-}" = relay ]; then
  node --test --test-reporter spec push-relay-worker/self-hosted/private/e2e.mjs
else
  node tests/cloud/relay.mjs
fi
