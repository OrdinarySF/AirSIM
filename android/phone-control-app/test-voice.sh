#!/bin/sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
OUT="$ROOT/build/jvm-test/voice"
BC=$(sh "$ROOT/crypto-dependency.sh")
JSON="$ROOT/build/dependencies/json-20240303.jar"
if [ ! -f "$JSON" ]; then
  curl -fsSL https://repo.maven.apache.org/maven2/org/json/json/20240303/json-20240303.jar -o "$JSON"
fi
test "$(shasum -a 256 "$JSON" | awk '{print $1}')" = 3cf6cd6892e32e2b4c1c39e0f52f5248a2f5b37646fdfbb79a66b46b618414ed
mkdir -p "$OUT"
SRC="$ROOT/src/com/airsim/phonecontrol"
TEST="$ROOT/test/com/airsim/phonecontrol"
CP="$OUT:$JSON:$BC"
javac --release 17 -cp "$CP" -d "$OUT" "$SRC/PairingCrypto.java" "$SRC/VoiceCrypto.java" "$SRC/PairingSession.java" "$SRC/VoiceSession.java" "$TEST/VoiceInterop.java"
if [ "${1:-}" = cli ]; then
  exec java -cp "$CP" com.airsim.phonecontrol.VoiceInterop
fi
javac --release 17 -cp "$CP" -d "$OUT" "$TEST/VoiceTests.java"
exec java -cp "$CP" com.airsim.phonecontrol.VoiceTests "${1:-$ROOT/../../tests/voice/vector.json}"
