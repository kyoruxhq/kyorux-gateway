#!/usr/bin/env bash
# Go plugin (go-pdk / pluginserver) check (#68, Kong/kong#14260).
#
# Builds a minimal go-pdk plugin, starts Kyorux DB-less with ONE worker (worker 0
# owns the pluginserver process, which is what broke `GET /`), and checks that
# the Admin API root, decK and proxied traffic through the Go plugin all work.
#
# Usage: kyorux/test/go-plugin-e2e.sh <kyorux-image>
set -euo pipefail

IMAGE="${1:?usage: $0 <image>}"
if ! GOARCH="$(docker image inspect --format '{{.Architecture}}' "$IMAGE" 2>/dev/null)"; then
  docker pull "$IMAGE" >/dev/null
  GOARCH="$(docker image inspect --format '{{.Architecture}}' "$IMAGE")"
fi
NAME="kyorux-go-$$"
DIR="$(cd "$(dirname "$0")" && pwd)"
BUILD="$(mktemp -d "$HOME/.kyorux-go-XXXXXX")"   # under $HOME: colima does not share /tmp
# decK version tested with Kyorux (#148): pinned by digest so results are reproducible
DECK_IMAGE="${DECK_IMAGE:-kong/deck:v1.70.1@sha256:63eff8fbb61e891e1be440b0985bac8ade58680c1351d9494153d82bea052e23}"
CURL_IMAGE="curlimages/curl:8.11.1"
GO_IMAGE="${GO_IMAGE:-golang:1.23}"

cleanup() { docker rm -f "$NAME" >/dev/null 2>&1 || true; rm -rf "$BUILD"; }
trap cleanup EXIT
fail() { echo "FAIL: $*"; docker logs "$NAME" 2>&1 | tail -30; exit 1; }

cp "$DIR"/go-plugin/* "$BUILD"/
# Build as the calling user so chmod works on Linux bind mounts. Match the
# gateway image's architecture when the Docker host is running it in emulation.
docker run --rm -v "$BUILD:/w" -w /w --user "$(id -u):$(id -g)" -e HOME=/tmp \
  -e GOCACHE=/tmp/go-cache -e GOPATH=/tmp/go -e CGO_ENABLED=0 \
  -e GOARCH="$GOARCH" "$GO_IMAGE" go build -o go-hello . >/dev/null
chmod 0755 "$BUILD/go-hello"

ENV=(-e KONG_DATABASE=off -e KONG_DECLARATIVE_CONFIG=/kong.yml
     -e KONG_PLUGINS=bundled,go-hello -e KONG_PLUGINSERVER_NAMES=go-hello
     -e KONG_PLUGINSERVER_GO_HELLO_START_CMD=/plugins/go-hello
     -e "KONG_PLUGINSERVER_GO_HELLO_QUERY_CMD=/plugins/go-hello -dump"
     -e KONG_ADMIN_LISTEN=0.0.0.0:8001 -e KONG_NGINX_WORKER_PROCESSES=1)
[ -n "${OPENSSL_armcap:-}" ] && ENV+=(-e OPENSSL_armcap="$OPENSSL_armcap")

docker run -d --name "$NAME" "${ENV[@]}" -v "$BUILD/go-hello:/plugins/go-hello:ro" \
  -v "$DIR/go-plugin-kong.yml:/kong.yml:ro" "$IMAGE" >/dev/null

curl_() { docker run --rm --network "container:$NAME" "$CURL_IMAGE" -s "$@"; }
for _ in $(seq 1 60); do curl_ -f -o /dev/null http://127.0.0.1:8001/status && break; sleep 1; done
sleep 2   # let worker 0 spawn the pluginserver

for i in $(seq 1 10); do
  code=$(curl_ -o /dev/null -w '%{http_code}' http://127.0.0.1:8001/)
  [ "$code" = 200 ] || fail "GET / returned $code (attempt $i)"
done
echo "ok: Admin API GET / x10"

docker run --rm --network "container:$NAME" "$DECK_IMAGE" gateway ping \
  --kong-addr http://127.0.0.1:8001 >/dev/null || fail "deck gateway ping"
echo "ok: deck gateway ping"

for i in $(seq 1 10); do
  hdr=$(curl_ -D - -o /dev/null http://127.0.0.1:8000/go | tr -d '\r' | grep -i '^x-go-hello:' || true)
  [ "$hdr" = "x-go-hello: hi" ] || fail "Go plugin did not run on request $i"
done
echo "ok: proxied traffic through the Go plugin x10"

docker logs "$NAME" 2>&1 | grep -q 'Cannot serialise cdata' && fail "cdata serialisation errors in the log"
echo "PASS"
