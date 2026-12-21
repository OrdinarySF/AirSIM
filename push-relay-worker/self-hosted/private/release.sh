#!/usr/bin/env bash
# Produce a private offline bundle from a committed source tree only. No registry push.
set -euo pipefail
umask 077
cd "$(dirname "$0")/../../.."
revision=$(git rev-parse --verify HEAD)
platform=${AIRSIM_PLATFORM:-linux/amd64}
case "$platform" in linux/amd64|linux/arm64) ;; *) exit 2 ;; esac
tag="0.9.11-${revision:0:12}-${platform##*/}"
image="airsim-private-relay:$tag"
target="${AIRSIM_RELEASE_ROOT:-$HOME/.local/share/airsim-private-releases}/$tag"
mkdir -p "$(dirname "$target")"
mkdir "$target"
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
# Docker COPY preserves modes. Only the tracked source inside the private stage
# must be readable by the unprivileged runtime user.
git archive "$revision" LICENSE NOTICE THIRD_PARTY_NOTICES.md push-relay-worker/src push-relay-worker/self-hosted |
  (umask 022; tar -xf - -C "$stage")
private="$stage/push-relay-worker/self-hosted/private"
docker build --platform "$platform" -t "$image" -f "$private/Dockerfile" "$stage"
test "$(docker image inspect -f '{{.Os}}/{{.Architecture}}' "$image")" = "$platform"
docker run --rm --network none --platform "$platform" --read-only --cap-drop ALL "$image" sh -ec '
  test "$(id -u)" = 1000
  test ! -e private/mock.mjs && test ! -e private/setup.mjs && test ! -e private/e2e.mjs
  test ! -e /settings && test ! -e /run/airsim
  for file in private/*.mjs; do node --check "$file"; done
'
docker save "$image" | gzip -n > "$target/image.tar.gz"
cp "$stage"/{LICENSE,NOTICE,THIRD_PARTY_NOTICES.md} "$target/"
cp "$private"/{compose.yaml,config.example.json,relay.caddy,site.caddy.example,README.md,link.sh,vault.sh} "$target/"
cd "$target"
printf 'AIRSIM_IMAGE=%s\nAIRSIM_PLATFORM=%s\n' "$image" "$platform" > release.env
printf '%s\n' "$revision" > REVISION
shasum -a 256 * > SHA256SUMS
shasum -a 256 -c SHA256SUMS
printf 'Offline bundle at %s\n' "$target"
