#!/bin/sh
set -eu
if [ "$#" -gt 0 ]; then set -- "$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"; fi
cd "$(dirname "$0")"
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
javac --release 17 -d "$out" ../android/phone-control-app/src/com/airsim/phonecontrol/SMSPushStatus.java \
    personal/src/com/airsim/phonecontrol/HostState.java personal/test/HostStateTest.java
java -cp "$out" com.airsim.phonecontrol.HostStateTest
if [ "$#" = 0 ]; then exit 0; fi
apkanalyzer=${APKANALYZER:-apkanalyzer}
"$apkanalyzer" manifest print "$1" > "$out/manifest"
python3 test/verify_dialer_manifest.py < "$out/manifest"
grep -q 'com.airsim.phonecontrol.standalone.personal.shizuku' "$out/manifest"
grep -q 'android:versionCode="161"' "$out/manifest"
grep -Fq 'android:versionName="0.9.11-personal.5"' "$out/manifest"
if grep -Eq 'debuggable="true"|BLUETOOTH|READ_CONTACTS|CALL_LOG|VoBLEGateway|DiagnosticExportProvider' "$out/manifest"; then exit 1; fi
unzip -p "$1" classes.dex | strings > "$out/dex"
for cls in StandaloneAgentService VoWLANControlGateway VoiceSession HostSMS SMSJournal SealedSMS PrivateCloud CloudBox RelayProof E2ESMSCrypto CloudSMSDelivery SMSPushStatus RootBridgeMain RootSmsMain PhoneAudioBridge ShizukuBridgeUserService MainActivity HostState; do
  grep -q "/$cls;" "$out/dex"
done
if grep -Eq '/(voble/|LocalPhonePanel;|LocalContactsActivity;|NotificationForwarder;|AgentWatchdogService;|AgentReleaseManager;|DebugCommandReceiver;|DiagnosticExportProvider;|FeedbackUploader;|AppUpdatePresenter;|UpgradeTest;|HostStateTest;)' "$out/dex"; then exit 1; fi
echo 'Personal APK manifest and DEX verified'
