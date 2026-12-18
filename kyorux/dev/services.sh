#!/usr/bin/env bash
# Start the services Kong's test suite expects, like Kong's CI:
# PostgreSQL (trust auth), and on one shared host "kyorux-svc": Redis (6379 and
# TLS 6380), Redis with password (6385) and grpcbin (9000/9001).
# Usage: kyorux/dev/services.sh [up|down] [--with-oidc]   (from the repository root)
# --with-oidc also starts Keycloak ("kyorux-keycloak", realm from
# spec/fixtures/kyorux-oidc/realm.json) for the kyorux-oidc Keycloak specs;
# run-specs.sh exposes it in the builder as http://localhost:18080.
# KYORUX_TEST_NET / KYORUX_SVC_PREFIX: another network and container names, so
# a CI runner on a developer machine does not clash with local runs. The specs
# find the services through their aliases, kyorux-pg and kyorux-svc
# (run-specs.sh resolves them to IPv4 addresses).
set -euo pipefail
NET=${KYORUX_TEST_NET:-kyorux-test}
P=${KYORUX_SVC_PREFIX:-}
if [ "${1:-up}" = down ]; then
  docker rm -fv ${P}kyorux-pg ${P}kyorux-svc ${P}kyorux-redis-tls ${P}kyorux-redis-auth ${P}kyorux-grpcbin \
    ${P}kyorux-keycloak >/dev/null 2>&1 || true
  docker network rm $NET >/dev/null 2>&1 || true
  exit 0
fi
docker network inspect $NET >/dev/null 2>&1 || docker network create --ipv6 $NET >/dev/null 2>&1 || docker network create $NET >/dev/null
# conf_loader_spec unsets KONG_PG_PASSWORD, so PostgreSQL must trust connections.
# The specs use the "kong" database (02-cmd/09-prepare_spec.lua starts the
# gateway on it by name); kong_tests is the default in spec/kong_tests.conf and some
# fixtures.
docker run -d --name ${P}kyorux-pg --network $NET --network-alias kyorux-pg -e POSTGRES_USER=kong -e POSTGRES_PASSWORD=kong \
  -e POSTGRES_DB=kong -e POSTGRES_HOST_AUTH_METHOD=trust --entrypoint sh postgres:16-alpine \
  -c 'echo "CREATE DATABASE kong_tests;" > /docker-entrypoint-initdb.d/kong_tests.sql && exec docker-entrypoint.sh postgres' >/dev/null
docker run -d --name ${P}kyorux-svc --network $NET --network-alias kyorux-svc --sysctl net.ipv6.conf.all.disable_ipv6=0 alpine:3 sleep infinity >/dev/null
docker run -d --name ${P}kyorux-redis-tls --network container:${P}kyorux-svc \
  -v "$PWD/spec/fixtures/redis:/workspace/spec/fixtures/redis:ro" \
  --entrypoint sh redis:7 /workspace/spec/fixtures/redis/docker-entrypoint.sh >/dev/null
docker run -d --name ${P}kyorux-redis-auth --network container:${P}kyorux-svc \
  -e REDIS_ARGS="--requirepass passdefault --port 6385" redis/redis-stack-server >/dev/null
docker run -d --name ${P}kyorux-grpcbin --network container:${P}kyorux-svc kong/grpcbin >/dev/null
if [ "${2:-}" = --with-oidc ]; then
  # Kyorux (#182): Keycloak 26.8.2, pinned by digest. The hostname is what the
  # builder sees through run-specs.sh's local forward, so issuer URLs match.
  docker run -d --name ${P}kyorux-keycloak --network $NET --network-alias kyorux-keycloak \
    -e KC_BOOTSTRAP_ADMIN_USERNAME=admin -e KC_BOOTSTRAP_ADMIN_PASSWORD=admin -e KC_HEALTH_ENABLED=true \
    -v "$PWD/spec/fixtures/kyorux-oidc/realm.json:/opt/keycloak/data/import/kyorux.json:ro" \
    quay.io/keycloak/keycloak@sha256:7e66a96e4739239070aeaf72e4c5decf0f7f682cfc725b9f7ea2b336eaba38b3 \
    start-dev --import-realm --http-port=8080 --hostname=http://localhost:18080 >/dev/null
  # the image has bash but no curl or grep: plain HTTP over /dev/tcp
  for _ in $(seq 1 90); do
    if docker exec ${P}kyorux-keycloak bash -c \
      'exec 3<>/dev/tcp/127.0.0.1/9000 && printf "GET /health/ready HTTP/1.0\r\n\r\n" >&3 && read -r -t 5 status <&3 && [[ $status == *" 200 "* ]]' 2>/dev/null
    then
      break
    fi
    sleep 2
  done
  docker exec ${P}kyorux-keycloak bash -c \
    'exec 3<>/dev/tcp/127.0.0.1/9000 && printf "GET /health/ready HTTP/1.0\r\n\r\n" >&3 && read -r -t 5 status <&3 && [[ $status == *" 200 "* ]]' \
    || { docker logs --tail 50 ${P}kyorux-keycloak; echo "Keycloak did not become ready" >&2; exit 1; }
fi
echo "services up on network $NET"
