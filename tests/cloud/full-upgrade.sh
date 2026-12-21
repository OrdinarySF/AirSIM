#!/bin/bash
# Run from the repository root only. Both copies are generated from Git objects.
set -euo pipefail
out="$(cd "$(dirname "$0")" && pwd)"
legacy=$(git rev-parse --verify --end-of-options "${AIRSIM_LEGACY_REVISION:?Set AIRSIM_LEGACY_REVISION to a locally available migration fixture revision}^{commit}")
upgrade=$(git rev-parse --verify --end-of-options "${AIRSIM_UPGRADE_REVISION:?Set AIRSIM_UPGRADE_REVISION to a locally available migration fixture revision}^{commit}")
[[ "$legacy" != "$upgrade" ]] || { echo "Expected two distinct migration revisions" >&2; exit 1; }
work=$(mktemp -d)
mkdir -p "$work"
sim=$(xcrun simctl create "AirSIM-FullUpgrade-$(uuidgen)" "iPhone 16 Pro" com.apple.CoreSimulator.SimRuntime.iOS-18-5)
trap 'xcrun simctl shutdown "$sim" || true; xcrun simctl delete "$sim"; rm -rf "$work"' EXIT
xcrun simctl bootstatus "$sim" -b -d >"$work/boot.log"
grep 'Status=4294967295, isTerminal=YES' "$work/boot.log"
for revision in "$legacy" "$upgrade"; do
  location="$work/app-$revision"
  mkdir -p "$location"
  git archive "$revision" iOS LICENSE NOTICE THIRD_PARTY_NOTICES.md | tar -xf - -C "$location"
  # Keep gateways, probes and background work out of both XCTest hosts.
  scheme="$location/iOS/AirSIM.xcodeproj/xcshareddata/xcschemes/AirSIM.xcscheme"
  python3 - "$scheme" <<'PY'
from pathlib import Path
import sys
path = Path(sys.argv[1])
s = path.read_text().replace('shouldUseLaunchSchemeArgsEnv="YES"', 'shouldUseLaunchSchemeArgsEnv="NO"', 1)
path.write_text(s.replace('</TestAction>', '<EnvironmentVariables><EnvironmentVariable key="AIRSIM_UI_FIXTURE" value="sms-navigation" isEnabled="YES"/></EnvironmentVariables></TestAction>'))
PY
  if [[ $revision == "$legacy" ]]; then
    sed '/VoiceKeyStore.reserveRing/d' "$out/FullUpgrade.swift" >> "$location/iOS/AirSIMTests/AirSIMTests.swift"
  else
    cat "$out/FullUpgrade.swift" >> "$location/iOS/AirSIMTests/AirSIMTests.swift"
  fi
  function testFixture() {
    xcodebuild -project "$location/iOS/AirSIM.xcodeproj" -scheme AirSIM \
       -destination "platform=iOS Simulator,id=$sim" -derivedDataPath "$location/dd" \
       -parallel-testing-enabled NO -jobs 3 CODE_SIGN_IDENTITY=- CODE_SIGNING_ALLOWED=YES DEVELOPMENT_TEAM= \
       AIRSIM_BASE_BUNDLE=org.example.airsim.personal AIRSIM_WIDGET_APP_GROUP=group.org.example.airsim.personal.widgets \
       ARCHS=arm64 ONLY_ACTIVE_ARCH=YES \
       -only-testing:AirSIMTests/FullUpgradeIntegrationTests "$1" >"$location/$1.log" 2>&1 || {
       grep -E ': error:|TEST.*FAILED' "$location/$1.log" |head -7 |cut -c1-200
       return 1
    }
    grep -m 1 'Executed 1 test, with 0 failures' "$location/$1.log"
  }
  testFixture test
  xcrun simctl get_app_container "$sim" org.example.airsim.personal group.org.example.airsim.personal.widgets > "$location/widget-path"
  python3 - "$location/widget-path" <<'PY'
from pathlib import Path
import sys, json
f=Path(Path(sys.argv[1]).read_text().strip())/'widget-snapshot-v1.json'
print("widget:",f.exists(),f.exists() and f.read_bytes().startswith(b'ASL1.'), len(json.loads(f.read_text()).get('devices',[])) if f.exists() and f.read_bytes().startswith(b'{') else '-')
PY
  if [[ $revision == "$upgrade" ]]; then
    testFixture test-without-building
    # Same secure schema on a higher build number. Disposable ad hoc simulator only.
    sed -i '' 's/CURRENT_PROJECT_VERSION = 220;/CURRENT_PROJECT_VERSION = 221;/g' "$location/iOS/AirSIM.xcodeproj/project.pbxproj"
    sed -i '' '/final class FullUpgradeIntegrationTests/,$ s/"220"/"221"/g' "$location/iOS/AirSIMTests/AirSIMTests.swift"
    testFixture test
  fi
done
