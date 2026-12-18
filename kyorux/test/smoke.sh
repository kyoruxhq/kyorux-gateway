#!/usr/bin/env bash
# Starts the image in DB-less mode and checks the proxy, the Admin API and plugins.
# Usage: kyorux/test/smoke.sh <image>
set -euo pipefail

IMAGE="${1:?usage: $0 <image>}"
NAME="kyorux-smoke-$$"
DIR="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$DIR/../.." && pwd)"

CURL_IMAGE="curlimages/curl:8.11.1"
PYTHON_IMAGE="python:3.12-slim"

CONFIG="$DIR/kong.yml"
if [[ ! -f "$CONFIG" ]]; then
  printf 'FAIL: smoke fixture is missing or is not a regular file: %s\n' "$CONFIG" >&2
  exit 1
fi

TMP="$(mktemp -d)"
cleanup() { docker rm -f "$NAME" "$NAME-tokens" >/dev/null 2>&1 || true; rm -rf "$TMP"; }
trap cleanup EXIT
fail() { echo "FAIL: $*"; docker logs "$NAME" 2>&1 | tail -50; exit 1; }

docker run -d --name "$NAME" \
  -e KONG_DATABASE=off \
  -e KONG_DECLARATIVE_CONFIG=/smoke/kong.yml \
  -v "$CONFIG:/smoke/kong.yml:ro" \
  "$IMAGE" >/dev/null

echo "Waiting for Kong..."
for _ in $(seq 1 30); do
  if docker exec "$NAME" kong health >/dev/null 2>&1; then break; fi
  [ "$(docker inspect -f '{{.State.Running}}' "$NAME")" = true ] ||
    fail "gateway stopped before becoming healthy"
  sleep 2
done
docker exec "$NAME" kong health || fail "gateway did not become healthy"

# The image ships without curl: requests are made from a helper container.
# "inside" shares Kong's network namespace (sees its loopback); "outside" is
# another container on the default network.
inside()  { docker run --rm --network "container:$NAME" "$CURL_IMAGE" "$@"; }
outside() { docker run --rm "$CURL_IMAGE" "$@"; }

# Proxy: the test route answers 200
response=$(inside -s -D - -o /dev/null -w '%{http_code}' http://127.0.0.1:8000/smoke/health)
code=${response##*$'\n'}
[ "$code" = "200" ] || fail "proxy returned $code"
printf '%s\n' "$response" | grep -Ei '^X-Kong-Request-Id: [[:xdigit:]]{32}[[:space:]]*$' >/dev/null \
  || fail "proxy response has no request ID"
printf '%s\n' "$response" | grep -Ei '^Server: kong/[^[:space:]]+[[:space:]]*$' >/dev/null \
  || fail "proxy response has no Kong server token"
printf '%s\n' "$response" | grep -Ei '^X-Kong-Response-Latency: [[:digit:]]+[[:space:]]*$' >/dev/null \
  || fail "proxy response has no response latency token"

# Admin API on loopback only
inside -sf http://127.0.0.1:8001/status >/dev/null || fail "Admin API not answering on loopback"
cip=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$NAME")
if outside -s --max-time 3 "http://$cip:8001/status" >/dev/null 2>&1; then
  fail "Admin API reachable outside loopback ($cip)"
fi

# Plugins declared in KONG_PLUGINS are loaded
inside -sf http://127.0.0.1:8001/ \
  | grep -q '"request-termination"' || fail "plugins not loaded"

# Kyorux: every path in the published Admin API spec is served by this build
# (docs/specs/admin-api-openapi.md 6.4).
inside -sf http://127.0.0.1:8001/endpoints > "$TMP/endpoints.json" || fail "GET /endpoints failed"
# The JSON goes through stdin: on a containerized self-hosted runner the Docker
# daemon cannot see this script's temp dir, only the workspace.
docker run --rm -i -v "$REPO:/repo:ro" -w /repo "$PYTHON_IMAGE" \
  sh -c 'pip install -q --disable-pip-version-check --root-user-action=ignore PyYAML==6.0.3 &&
         python3 tools/api/check_endpoints.py docs/api/kyorux-admin-api.yaml - \
           --overlay docs/api/kyorux-overlay.yaml' < "$TMP/endpoints.json" \
  || fail "Admin API spec documents paths this build does not serve"

# Kyorux: Admin API tokens from a file with comments and several tokens (the
# Docker secret layout). The gateway must start and pass `kong health` (#260).
TOKENS="$NAME-tokens"
admin_token() { docker run --rm --entrypoint kong "$IMAGE" kyorux admin-token --name "$1" --role "$2" 2>/dev/null; }
ci=$(admin_token smoke-ci rw)
ro=$(admin_token smoke-ro ro)
{
  echo "# smoke test tokens"
  printf '%s\n' "$ci" | grep 'smoke-ci:rw:' | tr -d ' '
  echo
  printf '%s\n' "$ro" | grep 'smoke-ro:ro:' | tr -d ' '
} > "$TMP/tokens"
chmod 644 "$TMP/tokens"
ro_token=$(printf '%s\n' "$ro" | sed -n 3p | tr -d ' ')
# docker cp streams the file from this client: works when the daemon cannot see $TMP.
docker create --name "$TOKENS" -e KONG_DATABASE=off -e KONG_KYORUX_ADMIN_AUTH=on \
  -e KONG_KYORUX_ADMIN_AUTH_TOKENS_FILE=/tmp/kyorux-admin-tokens "$IMAGE" >/dev/null
docker cp "$TMP/tokens" "$TOKENS:/tmp/kyorux-admin-tokens"
docker start "$TOKENS" >/dev/null
for _ in $(seq 1 30); do
  if docker exec "$TOKENS" kong health >/dev/null 2>&1; then break; fi
  [ "$(docker inspect -f '{{.State.Running}}' "$TOKENS")" = true ] || {
    docker logs "$TOKENS" 2>&1 | tail -20; fail "gateway with a tokens file stopped before becoming healthy"; }
  sleep 2
done
docker exec "$TOKENS" kong health >/dev/null || { docker logs "$TOKENS" 2>&1 | tail -20; fail "kong health fails with a tokens file"; }
in_tokens() { docker run --rm --network "container:$TOKENS" "$CURL_IMAGE" "$@"; }
code=$(in_tokens -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8001/services)
[ "$code" = "401" ] || fail "Admin API without a token returned $code with a tokens file"
code=$(in_tokens -s -o /dev/null -w '%{http_code}' -H "Kong-Admin-Token: $ro_token" http://127.0.0.1:8001/services)
[ "$code" = "200" ] || fail "second token in the tokens file returned $code"
docker rm -f "$TOKENS" >/dev/null

echo "OK: smoke test passed"
