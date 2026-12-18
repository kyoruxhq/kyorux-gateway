#!/usr/bin/env bash
# Upgrade and recovery rehearsal: Kong OSS (source) -> Kyorux (target) -> back.
# Usage: rehearsal.sh --source <image[@digest]> --target <image[@digest]> --mode postgres|dbless
# Writes a report (and the configurations it used) under results/. See README.md.
set -euo pipefail
# decK version tested with Kyorux (#148): pinned by digest so results are reproducible
DECK_IMAGE="${DECK_IMAGE:-kong/deck:v1.70.1@sha256:63eff8fbb61e891e1be440b0985bac8ade58680c1351d9494153d82bea052e23}"
HERE="$(cd "$(dirname "$0")" && pwd)"
SOURCE_IMAGE=""; TARGET_IMAGE=""; MODE=""
while [ $# -gt 0 ]; do case "$1" in
  --source) SOURCE_IMAGE=$2; shift 2;; --target) TARGET_IMAGE=$2; shift 2;; --mode) MODE=$2; shift 2;;
  *) echo "unknown argument $1"; exit 2;; esac; done
[ -n "$SOURCE_IMAGE" ] && [ -n "$TARGET_IMAGE" ] && { [ "$MODE" = postgres ] || [ "$MODE" = dbless ]; } || { sed -n 3p "$0"; exit 2; }

for ref in "$SOURCE_IMAGE" "$TARGET_IMAGE"; do
  if [[ "$ref" =~ @sha256:[0-9a-f]{64}$ ]]; then
    docker pull -q "$ref" >/dev/null
  elif [[ "${REHEARSAL_DEVELOPMENT:-}" != 1 || "${CI:-}" == true || "$ref" != "$TARGET_IMAGE" ]]; then
    echo "Use a platform digest for each image" >&2
    exit 2
  fi
done
HOST_ARCH=$(docker info -f '{{.Architecture}}'); case "$HOST_ARCH" in x86_64) HOST_ARCH=amd64;; aarch64) HOST_ARCH=arm64;; esac
img() {
  if [[ "$1" == *@sha256:* ]]; then
    printf '%s %s\n' "$1" "$(docker image inspect -f '{{.Architecture}}' "$1")"
  else
    docker image inspect -f '{{.Id}} (local build, no registry digest) {{.Architecture}}' "$1"
  fi
}
SRC_VER=$(docker run --rm --entrypoint kong "$SOURCE_IMAGE" version 2>/dev/null | tr -d '\r')
[[ "$SRC_VER" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
STAMP=$(date -u +%Y%m%dT%H%M%SZ)
for ref in "$SOURCE_IMAGE" "$TARGET_IMAGE"; do
  test "$(docker image inspect -f '{{.Architecture}}' "$ref")" = "$HOST_ARCH"
done
umask 077
mkdir -p "$HERE/results"
WORK=$(mktemp -d "${REHEARSAL_RESULTS:-$HERE/results}/$STAMP-kong$SRC_VER-$MODE-$HOST_ARCH.XXXXXX")
export WORK
chmod 755 "$WORK" # non-root gateways and decK read the disposable fixture
export SOURCE_IMAGE TARGET_IMAGE
P="rehearsal-${STAMP,,}-$$"; NET=${P}_default
REPORT="$WORK/report.md"
dc() { docker compose -p "$P" -f "$HERE/compose.yml" --project-directory "$HERE" "$@"; }
cu() { docker run --rm --network "$NET" -v "$WORK:/w:ro" curlimages/curl:8.17.0@sha256:935d9100e9ba842cdb060de42472c7ca90cfe9a7c96e4dacb55e79e560b3ff40 -sS "$@"; }
log() { echo "$*" | tee -a "$REPORT"; }
PASS=0; FAIL=0
res() { if [ "$1" = ok ]; then PASS=$((PASS+1)); log "- PASS $2"; else FAIL=$((FAIL+1)); log "- **FAIL** $2 ($3)"; fi; }
healthy() {
  for _ in $(seq 1 90); do
    if cu --connect-timeout 2 --max-time 4 --fail -o /dev/null "http://$1:8001/status" 2>/dev/null &&
       cu --connect-timeout 2 --max-time 4 -o /dev/null "http://$1:8000/" 2>/dev/null; then
      return 0
    fi
    sleep 1
  done
  log "- $1 Admin API or proxy did not become ready"
  return 1
}
cleanup() { dc down -v >/dev/null; }
trap cleanup EXIT
scenario() { log "- SCENARIO $1"; }

b64() { python3 -c "import base64,sys; print(base64.urlsafe_b64encode(sys.stdin.buffer.read()).rstrip(b'=').decode())"; }
jwt() { local h p s; h=$(printf '{"alg":"HS256","typ":"JWT"}' | b64); p=$(printf '{"iss":"alice-iss"}' | b64)
  s=$(printf '%s.%s' "$h" "$p" | openssl dgst -sha256 -hmac "$1" -binary | b64); echo "$h.$p.$s"; }
JWT_OK=$(jwt alice-jwt-secret-0123456789abcdef); JWT_BAD=$(jwt wrong-secret-0123456789abcdefghij)

expect() { local l=$1 want=$2; shift 2; local got; got=$(cu -o /dev/null -w '%{http_code}' "$@")
  [ "$got" = "$want" ] && res ok "$l" || res fail "$l" "want $want, got $got"; }

# checks <service> [extra "path|apikey|code" ...]: the fixture's proxy assertions
checks() {
  local h=$1; shift; local u="http://$h:8000"
  local headers forwarded
  log ""; log "Checks on \`$h\`:"
  expect "$h open route 200" 200 "$u/open"
  headers=$(cu -D - -o /dev/null "$u/open")
  grep -qi '^x-ratelimit-limit-minute: 100000' <<<"$headers" && res ok "$h rate-limiting active" || res fail "$h rate-limiting active" "no header"
  expect "$h key-auth without key 401" 401 "$u/key"
  expect "$h key-auth alice 200" 200 -H "apikey: alice-key" "$u/key"
  expect "$h key-auth wrong key 401" 401 -H "apikey: nope" "$u/key"
  forwarded=$(cu -H "apikey: alice-key" "$u/key")
  grep -q '"apikey": "alice-key"' <<<"$forwarded" && res ok "$h stored hide_credentials=false kept (key forwarded)" || res fail "$h stored hide_credentials=false kept" "key not forwarded"
  expect "$h jwt valid 200" 200 -H "Authorization: Bearer $JWT_OK" "$u/jwt"
  expect "$h jwt bad signature 401" 401 -H "Authorization: Bearer $JWT_BAD" "$u/jwt"
  expect "$h acl alice (gold) 200" 200 -H "apikey: alice-key" "$u/acl"
  expect "$h acl bob" "${BOB_STATUS:-403}" -H "apikey: bob-key" "$u/acl"
  expect "$h upstream with target 200" 200 "$u/up"
  expect "$h verified HTTPS upstream 200" 200 "$u/secure-upstream"
  local tls; tls=$(cu -k -v --connect-to "app.example.test:8443:$h:8443" -o /dev/null https://app.example.test:8443/open 2>&1 | grep -c 'subject: CN=app.example.test' || true)
  [ "$tls" -ge 1 ] && res ok "$h TLS certificate selected by SNI" || res fail "$h TLS certificate selected by SNI" "wrong certificate"
  local x p k c; for x in "$@"; do IFS='|' read -r p k c <<<"$x"
    if [ "$k" = - ]; then expect "$h $p $c" "$c" "$u$p"; else expect "$h $p with $k $c" "$c" -H "apikey: $k" "$u$p"; fi; done
}

post() { local c; c=$(cu -o /dev/null -w '%{http_code}' -X POST "$@"); [ "$c" = 201 ] || { log "- config: POST $1 -> $c"; return 1; }; }
configure() { local A="http://$1:8001"
  post "$A/services" -d name=echo -d url=http://echo:8080
  for r in open key jwt acl; do post "$A/services/echo/routes" -d name=$r -d "paths[]=/$r"; done
  post "$A/routes/open/plugins" -d name=rate-limiting -d config.minute=100000 -d config.policy=local
  post "$A/routes/key/plugins" -d name=key-auth
  post "$A/routes/acl/plugins" -d name=key-auth
  post "$A/routes/acl/plugins" -d name=acl -d "config.allow[]=gold"
  post "$A/routes/jwt/plugins" -d name=jwt
  for u in alice bob; do post "$A/consumers" -d username=$u; post "$A/consumers/$u/key-auth" -d key=$u-key; done
  post "$A/consumers/alice/acls" -d group=gold; post "$A/consumers/bob/acls" -d group=silver
  post "$A/consumers/alice/jwt" -d key=alice-iss -d algorithm=HS256 -d secret=alice-jwt-secret-0123456789abcdef
  post "$A/upstreams" -d name=up1; post "$A/upstreams/up1/targets" -d target=echo:8080
  post "$A/services" -d name=svc-up -d host=up1 -d port=8080; post "$A/services/svc-up/routes" -d name=up -d "paths[]=/up"
  local ca_id
  ca_id=$(cu --fail "$A/ca_certificates" -F cert=@/w/echo-ca.crt | python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])')
  post "$A/services" -d name=echo-tls -d url=https://echo:8443 -d tls_verify=true -d "ca_certificates[]=$ca_id"
  post "$A/services/echo-tls/routes" -d name=secure-upstream -d 'paths[]=/secure-upstream'
  local c; c=$(cu -o /dev/null -w '%{http_code}' -X POST "$A/certificates" -F cert=@/w/app.crt -F key=@/w/app.key -F "snis[]=app.example.test")
  [ "$c" = 201 ] || { log "- config: certificate -> $c"; return 1; }; }
# the later change applied after the upgrade: a new route and a new consumer
update() { local A="http://$1:8001"
  post "$A/services/echo/routes" -d name=new -d "paths[]=/new"; post "$A/routes/new/plugins" -d name=key-auth
  post "$A/consumers" -d username=carol; post "$A/consumers/carol/key-auth" -d key=carol-key; }

deck() {
  docker run --rm --user "$(id -u):$(id -g)" --network "$NET" -v "$WORK:/w" "$DECK_IMAGE" gateway "$@" >/dev/null
}

dump() { deck dump --kong-addr "http://$1:8001" --format json -o "/w/$2"; }
sync() { deck sync "/w/$2" --kong-addr "http://$1:8001"; }
compare() { deck diff "/w/$2" --kong-addr "http://$1:8001" --non-zero-exit-code; }
export_yaml() {
  dc exec -T "$1" sh -c 'kong config db_export "/tmp/$1" >/dev/null && cat "/tmp/$1"' _ "$2" > "$WORK/$2"
  test -s "$WORK/$2"
}
backup() {
  dc exec -T postgres pg_dump -U kong -d "${PG_DATABASE:-kong}" > "$WORK/$1"
  test -s "$WORK/$1"
  log "- Backup checksum: $(sha256sum "$WORK/$1" | cut -d' ' -f1)"
}
restore() {
  dc stop source target >/dev/null
  dc exec -T postgres createdb -U kong "$2"
  dc exec -T postgres psql -q -v ON_ERROR_STOP=1 -U kong -d "$2" < "$WORK/$1" >/dev/null
  export PG_DATABASE=$2
}
start() { dc up -d --force-recreate "$1" >/dev/null && healthy "$1"; }
start_database() {
  dc up -d postgres echo >/dev/null
  for _ in $(seq 1 45); do
    dc exec -T postgres pg_isready -h 127.0.0.1 -U kong >/dev/null 2>&1 && return 0
    sleep 1
  done
  return 1
}
revoke_bob() {
  local admin="http://$1:8001" credential
  credential=$(cu --fail "$admin/consumers/bob/key-auth" | python3 -c 'import json,sys; print(json.load(sys.stdin)["data"][0]["id"])')
  test "$(cu -o /dev/null -w '%{http_code}' -X DELETE "$admin/consumers/bob/key-auth/$credential")" = 204
}
migrate() { dc run --rm "$1" kong migrations "$2" >/dev/null; }

# ---- report header
{ echo "# Upgrade rehearsal: Kong $SRC_VER -> Kyorux ($MODE, $HOST_ARCH)"; echo
  echo "| | |"; echo "|---|---|"
  echo "| Date (UTC) | $STAMP |"
  echo "| Host | $(uname -sm), Docker $(docker version -f '{{.Server.Version}}') |"
  echo "| Source | \`$(img "$SOURCE_IMAGE")\` |"
  echo "| Target | \`$(img "$TARGET_IMAGE")\` ($(docker run --rm --entrypoint kong "$TARGET_IMAGE" version 2>/dev/null | tr -d '\r')) |"
  echo "| Execution | $( [ "$(docker image inspect -f '{{.Architecture}}' "$TARGET_IMAGE")" = "$HOST_ARCH" ] && echo native || echo emulated ) |"
  echo "| Mode | $MODE |"
  echo "| Configuration delivery | $( [ "$MODE" = postgres ] && echo 'decK gateway sync' || echo 'persisted declarative file' ) |"
  echo "| Harness | kyorux/test/upgrade-rehearsal (git $(git -C "$HERE" rev-parse --short HEAD 2>/dev/null)) |"; } > "$REPORT"

openssl req -x509 -newkey rsa:2048 -nodes -days 1 \
  -subj "/CN=app.example.test" -keyout "$WORK/app.key" -out "$WORK/app.crt" >/dev/null 2>&1
openssl req -x509 -newkey rsa:2048 -nodes -days 1 \
  -subj '/CN=Rehearsal CA' -addext 'basicConstraints=critical,CA:TRUE' \
  -keyout "$WORK/echo-ca.key" -out "$WORK/echo-ca.crt" >/dev/null 2>&1
openssl req -new -newkey rsa:2048 -nodes -subj '/CN=echo' \
  -keyout "$WORK/echo.key" -out "$WORK/echo.csr" >/dev/null 2>&1
openssl x509 -req -days 1 -in "$WORK/echo.csr" -CA "$WORK/echo-ca.crt" \
  -CAkey "$WORK/echo-ca.key" -out "$WORK/echo.crt" \
  -extfile <(printf '%s\n' 'subjectAltName=DNS:echo' 'extendedKeyUsage=serverAuth') >/dev/null 2>&1
chmod 644 "$WORK"/app.* "$WORK"/echo-ca.crt
start_database
migrate source bootstrap
start source
configure source

if [ "$MODE" = postgres ]; then
  log "## Source and desired configuration"
  dump source baseline.json
  update source
  revoke_bob source
  dump source later.json

  dc down -v >/dev/null
  start_database
  migrate source bootstrap
  start source
  sync source baseline.json
  compare source baseline.json
  sleep 6
  checks source
  backup backup.sql

  log "## Migrations and blue-green operation"
  migrate target up
  start target
  checks source
  checks target
  dc stop source >/dev/null
  migrate target finish
  start target
  compare target baseline.json
  sync target baseline.json
  checks target

  log "## Later decK sync and backup recovery"
  sync target later.json
  compare target later.json
  sleep 6
  BOB_STATUS=401 checks target "/new|carol-key|200"
  restore backup.sql restored
  start source
  checks source "/new|carol-key|404" "/key|carol-key|401"
  sync source later.json
  compare source later.json
  sleep 6
  BOB_STATUS=401 checks source "/new|carol-key|200"

  log "## Restore the pre-encryption backup into a clean database"
  backup pre-encryption.sql
  dc stop source >/dev/null
  export ENC=on
  ENC_KEY=$(openssl rand -base64 32)
  export ENC_KEY
  migrate target up
  migrate target finish
  start target
  post http://target:8001/consumers -d username=dave
  post http://target:8001/consumers/dave/key-auth -d key=dave-key
  sleep 6
  stored=$(dc exec -T postgres psql -At -U kong -d "$PG_DATABASE" -c "select count(*) from keyauth_credentials where key like '\$kyorux%'")
  [ "$stored" -gt 0 ] && res ok "key encryption verified in PostgreSQL" || res fail "key encryption verified in PostgreSQL" "no encrypted credential"
  expect "target encrypted key remains usable" 200 -H "apikey: dave-key" http://target:8000/key
  restore pre-encryption.sql restored_pre_encryption
  start source
  BOB_STATUS=401 checks source "/new|carol-key|200" "/key|dave-key|401"
  mode_scenarios=(migrations-up blue-green migrations-finish deck-sync backup-restore post-backup-revocation credential-encryption)
else
  log "## Declarative fixtures from the source"
  export_yaml source baseline.yml
  update source
  revoke_bob source
  export_yaml source later.yml
  log "- Configuration checksums: $(sha256sum "$WORK/baseline.yml" "$WORK/later.yml" | cut -d' ' -f1 | paste -sd ' ' -)"
  install -m 644 "$WORK/baseline.yml" "$WORK/active.yml"
  dc stop source >/dev/null
  start source-dbless
  checks source-dbless "/new|carol-key|404"

  log "## Upgrade, persist the declarative update and restart"
  dc stop source-dbless >/dev/null
  start target-dbless
  checks target-dbless "/new|carol-key|404"
  install -m 644 "$WORK/later.yml" "$WORK/active.yml"
  test "$(cu -o /dev/null -w '%{http_code}' -X POST http://target-dbless:8001/config -H 'content-type: application/yaml' --data-binary @/w/active.yml)" = 201
  sleep 6
  BOB_STATUS=401 checks target-dbless "/new|carol-key|200" "/new|-|401"
  dc restart target-dbless >/dev/null
  healthy target-dbless
  BOB_STATUS=401 checks target-dbless "/new|carol-key|200"

  log "## Restore the previous image and reconcile the configuration"
  dc stop target-dbless >/dev/null
  install -m 644 "$WORK/baseline.yml" "$WORK/active.yml"
  start source-dbless
  checks source-dbless "/new|carol-key|404" "/key|carol-key|401"
  install -m 644 "$WORK/later.yml" "$WORK/active.yml"
  dc restart source-dbless >/dev/null
  healthy source-dbless
  BOB_STATUS=401 checks source-dbless "/new|carol-key|200"
  mode_scenarios=(declarative-load declarative-update restart-persistence previous-image-config)
fi

if [ "$FAIL" = 0 ]; then
  for name in baseline configuration proxy valid-invalid-credentials upstream-tls recovery change-reconciliation "${mode_scenarios[@]}"; do
    scenario "$name"
  done
fi
log "## Result"
log "**$PASS passed, $FAIL failed.**"
echo "report: $REPORT"
[ "$FAIL" = 0 ]
