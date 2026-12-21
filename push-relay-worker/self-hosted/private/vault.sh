#!/usr/bin/env bash
# Offline only. No APNs or TLS private keys, inherited env or network.
set -euo pipefail
umask 077
: "${AIRSIM_IMAGE:?}" "${AIRSIM_SETTINGS:?}" "${AIRSIM_RELAY_KEYS:?}" "${AIRSIM_VOLUME:?}"
stopped() {
  [[ "$1" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]] || exit 2
  docker volume inspect "$1" >/dev/null
  local owners
  owners=$(docker ps -q --filter "volume=$1")
  if [[ -n "$owners" ]]; then echo "Volume in use" >&2; exit 1; fi
}
stopped "$AIRSIM_VOLUME"
mode=rw
args=(--rm --pull never --network none --log-driver none --read-only --init --user 1000:1000
  --platform "${AIRSIM_PLATFORM:-linux/amd64}" --security-opt no-new-privileges --cap-drop ALL
  --ulimit core=0 --memory 384m --memory-swap 384m --pids-limit 128 --cpus 1
  --tmpfs /tmp:uid=1000,gid=1000,mode=0700,size=128m,nosuid,nodev,noexec
  --mount "type=bind,src=$AIRSIM_SETTINGS/config.json,dst=/settings/config.json,readonly")
for k in store.key receipt.key; do
  args+=(--mount "type=bind,src=$AIRSIM_RELAY_KEYS/$k,dst=/run/airsim/$k,readonly")
done
case "${1:-}" in
  init) ;;
  verify) mode=ro ;;
  migrate)
    stopped "${AIRSIM_LEGACY_VOLUME:?}"
    [[ "$AIRSIM_LEGACY_VOLUME" != "$AIRSIM_VOLUME" ]] || exit 2
    args+=(-v "$AIRSIM_LEGACY_VOLUME:/legacy:ro") ;;
  backup|restore)
    args+=(--mount "type=bind,src=${AIRSIM_BACKUP_KEY:?},dst=/run/backup.key,readonly")
    : "${2:?Specify backup file}"
    if [[ "$1" = backup ]]; then mode=ro; else args+=(-i); fi ;;
  *) echo "Usage: $0 init|verify|migrate|backup FILE|restore FILE" >&2; exit 2 ;;
esac
operate() {
  docker run "${args[@]}" -v "$AIRSIM_VOLUME:/data:$mode" "$AIRSIM_IMAGE" node private/vault.mjs "$1"
}
case "$1" in
  backup)
    test ! -e "$2"
    tmp=$(mktemp "$2.partial.XXXXXXXX")
    trap 'rm -f "$tmp"' EXIT
    operate backup > "$tmp"
    test -s "$tmp"
    ln "$tmp" "$2" ;;
  restore) operate restore < "$2" ;;
  *) operate "$1" ;;
esac
