#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
out=$(mktemp -d "${TMPDIR:-/tmp}/airsim-watch.XXXXXXXX")
trap 'rm -rf "$out"' EXIT
swiftc -parse-as-library -module-cache-path "$out/modules" iOS/Shared/CompanionChannel.swift tests/watch/main.swift -o "$out/test"
"$out/test"
