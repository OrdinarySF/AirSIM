#!/bin/sh
# Synthetic fixtures only. "relay" also runs the private, disposable HTTPS/WSS test.
set -eu
cd "$(dirname "$0")/../.."
out=$(mktemp -d "${TMPDIR:-/tmp}/airsim-voice.XXXXXX")
trap 'rm -rf "$out"' EXIT
swiftc -O iOS/AirSIM/VoiceCrypto.swift iOS/AirSIM/CloudBox.swift tests/voice/main.swift -o "$out/voice"
"$out/voice" tests/voice/vector.json
android/phone-control-app/test-voice.sh tests/voice/vector.json
if [ "${1:-}" = relay ]; then
    AIRSIM_VOICE_TEST="$out/voice" ./tests/cloud/test.sh relay
fi
