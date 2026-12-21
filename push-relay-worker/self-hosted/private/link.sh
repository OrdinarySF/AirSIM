#!/bin/sh
# Run offline, with OUT in a protected, non-backed-up temporary filesystem.
set -eu
umask 077
test "$#" = 1 && test "${1#/}" != "$1" || { echo "Usage: $0 /absolute/new-directory" >&2; exit 2; }
mkdir -m 700 "$1"
cd "$1"
mkdir edge relay
tmp=$(mktemp -d ./ca.XXXXXXXX)
trap 'rm -rf "$tmp"' EXIT
for role in server client; do
  case "$role" in
    server) cn=airsim-private-relay; dest=relay; peer=edge ;;
    client) cn=airsim-private-caddy; dest=edge; peer=relay ;;
  esac
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -sha256 \
    -days 100 -subj "/CN=AirSIM $role issuing CA" -keyout "$tmp/$role.key" -out "$peer/$role-ca.pem" \
    -addext 'basicConstraints=critical,CA:TRUE,pathlen:0' -addext 'keyUsage=critical,keyCertSign'
  openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -sha256 \
    -subj "/CN=$cn" -keyout "$dest/$role.key" -out "$tmp/$role.csr"
  printf '%s\n' "subjectAltName=DNS:$cn" "extendedKeyUsage=${role}Auth" \
    'basicConstraints=critical,CA:FALSE' 'keyUsage=critical,digitalSignature' > "$tmp/ext"
  openssl x509 -req -days 90 -sha256 -in "$tmp/$role.csr" -CA "$peer/$role-ca.pem" \
    -CAkey "$tmp/$role.key" -set_serial "0x$(openssl rand -hex 16)" -extfile "$tmp/ext" -out "$dest/$role.pem"
  openssl verify -purpose "ssl$role" -verify_hostname "$cn" -CAfile "$peer/$role-ca.pem" "$dest/$role.pem"
done
cp edge/server-ca.pem relay/server-ca.pem
