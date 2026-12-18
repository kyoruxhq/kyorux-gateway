#!/usr/bin/env bash
# decK compatibility check for credential encryption (#23) and Admin API
# authentication (#2, #62, #106).
#
# Starts Kyorux with Postgres, credential encryption and Admin API
# authentication on, applies kyorux/test/deck-kong.yml with decK (rw token),
# and checks that a second `deck diff` reports no changes (encrypt mode), that
# the key authenticates, and that `deck dump` returns the secrets to a rw token
# and only "<redacted>" to a ro token. A sync with the ro token must reject
# an attempted service creation with HTTP 403.
#
# Usage: kyorux/test/deck-e2e.sh <kyorux-image> [encrypt|hash]
set -euo pipefail

IMAGE="${1:?usage: $0 <image> [mode]}"
MODE="${2:-encrypt}"
NET="kyorux-deck-$$"
DIR="$(cd "$(dirname "$0")" && pwd)"
MASTER_KEY="$(head -c 32 /dev/urandom | base64)"
RW_TOKEN="rw-$(head -c 24 /dev/urandom | base64 | tr -dc 'A-Za-z0-9')"
RO_TOKEN="ro-$(head -c 24 /dev/urandom | base64 | tr -dc 'A-Za-z0-9')"
sha() { printf %s "$1" | sha256sum | cut -d' ' -f1; }
OUT="$(mktemp -d "$HOME/.kyorux-deck-XXXXXX")"   # under $HOME: shared with Docker everywhere
# decK version tested with Kyorux (#148): pinned by digest so results are reproducible
DECK_IMAGE="${DECK_IMAGE:-kong/deck:v1.70.1@sha256:63eff8fbb61e891e1be440b0985bac8ade58680c1351d9494153d82bea052e23}"
CURL_IMAGE="curlimages/curl:8.11.1"

cleanup() { docker rm -f "$NET-kong" "$NET-pg" >/dev/null 2>&1 || true; docker network rm "$NET" >/dev/null 2>&1 || true; rm -rf "$OUT"; }
trap cleanup EXIT
fail() { echo "FAIL: $*"; docker logs "$NET-kong" 2>&1 | tail -30; exit 1; }

docker network create "$NET" >/dev/null
docker run -d --name "$NET-pg" --network "$NET" -e POSTGRES_USER=kong -e POSTGRES_DB=kong \
  -e POSTGRES_HOST_AUTH_METHOD=trust postgres:16-alpine >/dev/null
# The entrypoint initially starts PostgreSQL on a Unix socket for setup.
for _ in $(seq 1 30); do
  if docker exec "$NET-pg" pg_isready -q -h 127.0.0.1 -U kong -d kong; then
    break
  fi
  sleep 1
done
docker exec "$NET-pg" pg_isready -h 127.0.0.1 -U kong -d kong || {
  echo "FAIL: PostgreSQL did not become ready" >&2
  docker logs "$NET-pg" >&2
  exit 1
}

ENV=(-e KONG_DATABASE=postgres -e KONG_PG_HOST="$NET-pg" -e KONG_PG_USER=kong
     -e KONG_KYORUX_CREDENTIAL_ENCRYPTION=on -e KONG_KYORUX_CREDENTIAL_ENCRYPTION_KEY="$MASTER_KEY"
     -e KONG_KYORUX_CREDENTIAL_ENCRYPTION_MODE="$MODE" -e KONG_ADMIN_LISTEN=0.0.0.0:8001
     -e KONG_KYORUX_ADMIN_AUTH=on
     -e KONG_KYORUX_ADMIN_AUTH_TOKENS="deck:rw:$(sha "$RW_TOKEN"),dashboard:ro:$(sha "$RO_TOKEN")"
     -e KONG_STATUS_LISTEN=0.0.0.0:8100)
[ -n "${OPENSSL_armcap:-}" ] && ENV+=(-e OPENSSL_armcap="$OPENSSL_armcap")

docker run --rm --network "$NET" "${ENV[@]}" "$IMAGE" kong migrations bootstrap >/dev/null
docker run -d --name "$NET-kong" --network "$NET" "${ENV[@]}" "$IMAGE" >/dev/null

admin() { docker run --rm --network "$NET" "$CURL_IMAGE" -s "$@"; }
for _ in $(seq 1 60); do admin -f -o /dev/null "http://$NET-kong:8100/status" && break; sleep 1; done
[ "$(admin -o /dev/null -w '%{http_code}' "http://$NET-kong:8001/")" = 401 ] || fail "Admin API answers without a token"

deck() {
  local token=$1
  shift
  docker run --rm --network "$NET" -v "$DIR:/w:ro" "$DECK_IMAGE" gateway "$@" \
    --kong-addr "http://$NET-kong:8001" --headers "Kong-Admin-Token:$token"
}
dump() { docker run --rm --network "$NET" -v "$OUT:/out" --user "$(id -u):$(id -g)" "$DECK_IMAGE" gateway dump -o "/out/$1.yaml" --yes \
           --kong-addr "http://$NET-kong:8001" --headers "Kong-Admin-Token:$2" >/dev/null; }

deck "$RW_TOKEN" sync /w/deck-kong.yml >/dev/null || fail "deck sync with the rw token"
summary=$(deck "$RW_TOKEN" diff /w/deck-kong.yml 2>&1 | tr -s ' \n' ' ')
echo "deck diff after sync: $summary"
if [ "$MODE" = encrypt ]; then
  echo "$summary" | grep -q "Created: 0 Updated: 0 Deleted: 0" || fail "decK sees changes after sync"
fi

proxy() { docker run --rm --network "container:$NET-kong" "$CURL_IMAGE" -s -o /dev/null -w '%{http_code}' "$@" http://127.0.0.1:8000/echo; }
# every worker picks up the synced route and plugin within a few seconds
# (eventual consistency): wait until 10 requests in a row agree
steady() {  # expected-code [curl args]
  local want=$1 ok=0; shift
  for _ in $(seq 1 60); do
    if [ "$(proxy "$@")" = "$want" ]; then ok=$((ok + 1)); [ $ok -ge 10 ] && return 0
    else ok=0; sleep 1; fi
  done
  return 1
}
steady 401 || fail "request without key is not 401"
steady 200 -H 'apikey: alice-secret-key-123' || fail "request with key is not 200"

stored=$(docker exec "$NET-pg" psql -U kong -d kong -tAc "select key from keyauth_credentials")
case "$stored" in
  '$kyorux-det$'*|'$kyorux-bi$'*) ;;
  *) fail "key stored in plaintext: $stored" ;;
esac

# deck dump: a rw token gets the full configuration (backups), a ro token
# never gets a credential (#62, #106)
dump rw "$RW_TOKEN" || fail "deck dump with the rw token"
dump ro "$RO_TOKEN" || fail "deck dump with the ro token"
if [ "$MODE" = encrypt ]; then
  grep -q 'alice-secret-key-123' "$OUT/rw.yaml" || fail "rw dump lacks the key"
fi
grep -q 'alice-secret-key-123' "$OUT/ro.yaml" && fail "ro dump leaks the key"
grep -q '<redacted>' "$OUT/ro.yaml" || fail "ro dump has no redacted key"
echo "ok: deck dump (rw full, ro redacted)"

# Scope the write to a separate tag so the check also works when hashed
# credentials would otherwise appear as changes in a full sync.
if sync_output=$(deck "$RO_TOKEN" sync --yes /w/deck-ro-write.yml 2>&1); then
  fail "deck sync with the ro token unexpectedly succeeded"
fi
if ! grep -Fq 'service deck-ro-write failed: HTTP status 403' <<< "$sync_output"; then
  printf '%s\n' "$sync_output" >&2
  fail "deck sync with the ro token did not report HTTP 403"
fi
status=$(admin -o /dev/null -w '%{http_code}' -H "Kong-Admin-Token:$RW_TOKEN" \
  "http://$NET-kong:8001/services/deck-ro-write")
[ "$status" = 404 ] || fail "service after denied sync returned HTTP $status (expected 404)"
echo "ok: deck sync with the ro token rejected with HTTP 403; service not created"

echo "OK: decK e2e ($MODE)"
