#!/bin/bash
# Desktop tools only. No LAN, adb, Apple accounts, real credentials, or modem.
set -eu
cd "$(dirname "$0")/../.."
export JAVA_HOME=${JAVA_HOME:-$(/usr/libexec/java_home -v 17)}
export PATH="$JAVA_HOME/bin:$PATH"
export ANDROID_SDK_ROOT=${ANDROID_SDK_ROOT:-$HOME/Library/Android/sdk}
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
export AIRSIM_SMS_TEST="$out"
app=android/phone-control-app
jar="$app/build/dependencies/json-20240303.jar"
bc=$(sh "$app/crypto-dependency.sh")
if [ ! -f "$jar" ]; then sh "$app/test-voice.sh"; fi
test "$(shasum -a 256 "$jar" | awk '{print $1}')" = 3cf6cd6892e32e2b4c1c39e0f52f5248a2f5b37646fdfbb79a66b46b618414ed
sdk="$ANDROID_SDK_ROOT/platforms/android-35/android.jar"
src=com/airsim/phonecontrol
# Compile the production gateway and dependencies separately, against the real framework ABI.
javac --release 17 -cp "$sdk:$bc:$jar:$app/build/dependencies/*" -d "$out/host" \
  -sourcepath "android-standalone/personal/src:$app/src:android/phone-audio-bridge/src" \
  "$app/src/$src/StandaloneAgentGateway.java" "$app/src/$src/SMSCommandExecutor.java"
javac --release 17 -d "$out/fakes" -cp "$out/host:$jar:$bc:$sdk" tests/sms-out/java/*.java \
  "$app/test/cloud-call/$src/BridgeLog.java" "$app/test/cloud-call/android/os/SystemClock.java"
export AIRSIM_SMS_CP="$out/fakes:$out/host:$jar:$bc:$sdk"
swiftc iOS/Shared/PersonalStorage.swift iOS/AirSIM/{VoiceCrypto,CloudBox,SealedSMS}.swift tests/sms-out/main.swift -o "$out/duo"
node tests/sms-out/check.mjs "${1:-}"
if [ "${1:-}" = simulator ]; then
  export AIRSIM_SMS_RUN=$(uuidgen)
  sim=$(xcrun simctl create "AirSIM-Disposable-$AIRSIM_SMS_RUN" "${AIRSIM_SMS_DEVICE:-iPhone 16 Pro}" "${AIRSIM_SMS_RUNTIME:-com.apple.CoreSimulator.SimRuntime.iOS-18-5}")
  trap 'xcrun simctl shutdown "$sim" || true; xcrun simctl delete "$sim"; rm -rf "$out"' EXIT
  export AIRSIM_SMS_SIM="$sim" AIRSIM_SMS_DD="$out/SMSOutSim"
  xcrun simctl bootstatus "$sim" -b > "$out/boot"
  grep -q "Status=4294967295, isTerminal=YES" "$out/boot"
  (cd iOS && xcodebuild -quiet -project AirSIM.xcodeproj -scheme AirSIM \
    -destination "platform=iOS Simulator,id=$sim" -derivedDataPath "$AIRSIM_SMS_DD" \
    -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= -jobs 4 ARCHS=arm64 ONLY_ACTIVE_ARCH=YES AIRSIM_BASE_BUNDLE=org.example.airsim.personal AIRSIM_WIDGET_APP_GROUP=group.org.example.airsim.personal.widgets build-for-testing)
  xcrun simctl install "$sim" "$AIRSIM_SMS_DD/Build/Products/Debug-iphonesimulator/AirSIM.app"
fi
if [ "${1:-}" = relay ] || [ "${1:-}" = simulator ]; then ./tests/voice/test.sh relay; fi
