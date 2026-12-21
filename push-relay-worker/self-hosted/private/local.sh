#!/bin/sh
set -eu
cd "$(dirname "$0")"
export AIRSIM_LOCAL_PORT=${AIRSIM_LOCAL_PORT:-18443}
export AIRSIM_LOCAL_DIR=${AIRSIM_LOCAL_DIR:-"$HOME/.local/share/airsim-private-relay"}
export AIRSIM_SETTINGS="$AIRSIM_LOCAL_DIR/settings"
export AIRSIM_RELAY_KEYS="$AIRSIM_LOCAL_DIR/link/relay"
export AIRSIM_PLATFORM=${AIRSIM_PLATFORM:-linux/amd64}
export AIRSIM_IMAGE="airsim-private-local:0.9.11-${AIRSIM_PLATFORM##*/}-$AIRSIM_LOCAL_PORT"
project="airsim-local-$AIRSIM_LOCAL_PORT"
compose() {
  docker compose -p "$project" -f compose.yaml -f local.yaml "$@"
}
case "${1:-}" in
  up|renew)
    if [ "$1" = renew ]; then node setup.mjs --renew; else node setup.mjs; fi
    docker build --platform "$AIRSIM_PLATFORM" -t "$AIRSIM_IMAGE" -f Dockerfile ../../..
    if [ "$1" = renew ]; then compose down; fi
    compose run --rm --no-deps airsim-private-relay node private/vault.mjs local-init
    compose up -d --wait --wait-timeout 75
    curl --noproxy '*' -fsS --retry 5 --retry-all-errors --cacert "$AIRSIM_LOCAL_DIR/ca.pem" "https://127.0.0.1:$AIRSIM_LOCAL_PORT/healthz"
    echo
    ;;
  start) compose start --wait --wait-timeout 75 ;;
  restart) compose restart && compose start --wait --wait-timeout 75 ;;
  stop|down|ps|logs) compose "$1" ;;
  *) echo "Usage: $0 up|start|restart|stop|down|ps|logs|renew" >&2; exit 2 ;;
esac
