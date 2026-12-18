#!/usr/bin/env bash
# Start or stop the PostgreSQL TLS fixture on the existing spec network.
set -euo pipefail

net=${KYORUX_TEST_NET:-kyorux-test}
prefix=${KYORUX_SVC_PREFIX:-}
db=${prefix}kyorux-pg-tls-db
proxy=${prefix}kyorux-pg-tls-proxy
certs=${prefix}kyorux-pg-tls-certs
fixture=$(cd "$(dirname "$0")/../../spec/fixtures/pg-tls" && pwd)
builder=kyorux-builder:bookworm

stop() {
  docker rm -fv "$proxy" "$db" >/dev/null 2>&1 || true
  docker volume rm "$certs" >/dev/null 2>&1 || true
}

case "${1:-up}" in
  down)
    stop
    exit 0
    ;;
  up) ;;
  *)
    echo "Usage: $0 [up|down]" >&2
    exit 2
    ;;
esac

if docker container inspect "$db" >/dev/null 2>&1 ||
   docker container inspect "$proxy" >/dev/null 2>&1; then
  echo "Stop the existing PostgreSQL TLS fixture before starting it again." >&2
  exit 1
fi

trap 'docker logs "$db" >&2 || true; docker logs "$proxy" >&2 || true; stop' ERR
docker volume create "$certs" >/dev/null
docker run --rm --mount "type=volume,src=$certs,dst=/pg-tls" \
  --mount "type=bind,src=$fixture,dst=/fixture,readonly" \
  "$builder" sh /fixture/certs.sh

docker run -d --name "$db" --network "$net" --network-alias kyorux-pg-tls-db \
  --mount "type=volume,src=$certs,dst=/pg-tls,readonly" \
  --mount "type=bind,src=$fixture,dst=/fixture,readonly" \
  -e POSTGRES_USER=kong_tls -e POSTGRES_DB=kong_tls \
  -e POSTGRES_PASSWORD=fixture-only \
  --entrypoint sh postgres:16-alpine /fixture/postgres.sh >/dev/null

for ((attempt = 0; attempt < 30; attempt++)); do
  if docker exec "$db" pg_isready -q -h 127.0.0.1; then
    break
  fi
  sleep 1
done
docker exec "$db" pg_isready -h 127.0.0.1
docker exec "$db" psql -X -v ON_ERROR_STOP=1 -U kong_tls -d kong_tls \
  -c 'CREATE ROLE kong_tls_reader LOGIN' \
  -c 'ALTER ROLE kong_tls_reader SET default_transaction_read_only = on'

docker run -d --name "$proxy" --network "$net" \
  --network-alias kyorux-pg-tls --network-alias kyorux-pg-tls-ro \
  --network-alias kyorux-pg-tls-wrong \
  --mount "type=bind,src=$fixture,dst=/fixture,readonly" \
  "$builder" python3 -u /fixture/sni-proxy.py >/dev/null

for ((attempt = 0; attempt < 10; attempt++)); do
  if docker exec "$proxy" python3 -c \
      'import socket; socket.create_connection(("127.0.0.1", 5432), 1).close()' \
      >/dev/null 2>&1; then
    echo "PostgreSQL TLS fixture ready on network $net"
    exit 0
  fi
  sleep 1
done
false  # Report fixture logs and clean up through the error trap.
