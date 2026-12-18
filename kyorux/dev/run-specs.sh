#!/usr/bin/env bash
# Run Kong specs inside the builder container (see README.md).
# Usage (inside the container): run-specs.sh <tag> <spec-list-file | spec path | suite:<name>> [rounds]
# suite:integration and suite:dbless: the suites from .ci/test_suites.json
# (kyorux/dev/integration-specs.py), with their database and excluded tags.
# SPLIT=1: one busted process per spec path, reports in /logs/<tag>-NN.tap,
# each stopped after SPEC_TIMEOUT seconds (default 1200).
# Results: /logs/<tag>.tap (and /logs/<tag>-rN.tap per round when rounds > 1).
set -o pipefail
TAG=$1; TARGET=$2; ROUNDS=${3:-1}; cd /src
# UseSVE=0: JVM on Apple Silicon VMs (aarch64 only: x86 JVMs reject the flag)
JVM=; [ "$(uname -m)" = aarch64 ] && JVM="--host_jvm_args=-XX:UseSVE=0"
B="bazel --output_user_root=/bazel $JVM"
F="--//:skip_webui=true --jobs=${BAZEL_JOBS:-8} --action_env=BUILD_NAME=kong-dev"
sha=${KYORUX_SPEC_SHA:-$(git rev-parse --short HEAD 2>/dev/null)}
echo "[$TAG] start $(date -u +%T) ${sha:-unknown}"
# .requirements and the patch list are cached by repository rules: resync them
$B sync --only=kong_bindings > /logs/$TAG-sync.log 2>&1
# transient failures (downloads) get retries; the trace profile is not needed
# (the profiler crash on fresh builds was an empty progress message, #85)
for attempt in 1 2 3; do
  $B build //build:venv $F --generate_json_trace_profile=false >> /logs/$TAG-venv.log 2>&1 && break
  [ "$attempt" = 3 ] && { echo "[$TAG] FAILED venv"; exit 1; }
  echo "[$TAG] venv attempt $attempt failed, retrying"; sleep 20
done
set -- ; . bazel-bin/build/kong-dev-venv.sh
export RUSTUP_HOME=/bazel/rustup CARGO_HOME=/bazel/cargo PATH=/bazel/cargo/bin:$PATH
command -v cargo >/dev/null || curl -sSf https://sh.rustup.rs | sh -s -- -y --no-modify-path --profile minimal > /logs/$TAG-rust.log 2>&1
LIB=$(pwd)/bazel-bin/build/kong-dev/kong; export OPENSSL_DIR=$LIB OPENSSL_LIB_DIR=$LIB/lib OPENSSL_INCLUDE_DIR=$LIB/include
# a job killed while installing (runner stopped mid-run) leaves luarocks' lock
# behind in the shared Bazel tree, and every later install refuses to run; this
# container is the only suite on the tree (never two in parallel), so a lock
# here is always stale
rm -f bazel-bin/build/kong-dev/lockfile.lfs
for rock in "busted 2.2.0" "busted-hjtest 0.0.5" "luacov 0.15.0" "lua-llthreads2 0.1.6" "lua-reqwest 0.1.2"; do
  luarocks list --porcelain $rock | grep -q installed || luarocks install $rock OPENSSL_DIR=$LIB CRYPTO_DIR=$LIB YAML_DIR=/usr >> /logs/$TAG-rocks.log 2>&1 || { echo "[$TAG] FAILED rock $rock"; exit 1; }
done
# spec list: one path per line; "#" comments and blank lines are ignored
if [ "${TARGET#suite:}" != "$TARGET" ]; then
  python3 kyorux/dev/integration-specs.py list "${TARGET#suite:}" > /logs/$TAG-files.txt || exit 1
  exports=$(python3 kyorux/dev/integration-specs.py env "${TARGET#suite:}") || exit 1
  eval "$exports"
  # without these the suite would run against the wrong database and the
  # excluded tags would skip most tests, leaving "1..0" reports
  [ -n "${KONG_TEST_DATABASE:-}" ] && [ -n "${BUSTED_ARGS:-}" ] || { echo "[$TAG] FAILED suite settings"; exit 1; }
  # The container runs as root, so nginx would drop its workers to "nobody",
  # which cannot write to the root-owned prefix (09-node-id-persistence writes
  # there from the log phase). Keep the workers on the master's user, as when
  # the specs run as a regular user. Not for unit specs: they check the default.
  export KONG_TEST_NGINX_MAIN_USER="root root"
  SPECS=$(cat /logs/$TAG-files.txt)
elif [ -f "/logs/$TARGET" ]; then SPECS=$(grep -v -E "^[[:space:]]*(#|$)" "/logs/$TARGET"); else SPECS=$TARGET; fi
# Run from a container-local copy: nginx cannot chown its temp dirs inside a
# host mount (virtiofs on macOS), which breaks every test that starts Kong.
mkdir -p /work && tar -C /src --exclude=./.git --exclude='./servroot*' -cf - . | tar -C /work -xf -
sed 's|workspace_path="/src"|workspace_path="/work"|' /src/bazel-bin/build/kong-dev-venv.sh > /tmp/venv-work.sh
cd /work; set -- ; deactivate 2>/dev/null; . /tmp/venv-work.sh
# Services by IPv4 address: specs that point the gateway at a mock DNS server cannot
# resolve Docker names, and Docker may return IPv6 addresses first.
svc=$(getent ahostsv4 kyorux-svc | awk '{print $1; exit}')
pg=$(getent ahostsv4 kyorux-pg | awk '{print $1; exit}')
[ -n "$svc" ] && [ -n "$pg" ] || { echo "[$TAG] FAILED resolving kyorux-svc/kyorux-pg"; exit 1; }
# gRPC on localhost:15002/15003 and PostgreSQL on localhost:5432: some specs connect to localhost or expect DNS stats for 127.0.0.1
socat TCP-LISTEN:15002,fork,reuseaddr TCP:$svc:9000 >/dev/null 2>&1 &
socat TCP-LISTEN:15003,fork,reuseaddr TCP:$svc:9001 >/dev/null 2>&1 &
socat TCP-LISTEN:5432,bind=127.0.0.1,fork,reuseaddr TCP:$pg:5432 >/dev/null 2>&1 &
# Keycloak for the kyorux-oidc specs, when services.sh started it (--with-oidc)
if getent hosts kyorux-keycloak >/dev/null 2>&1; then
  socat TCP-LISTEN:18080,fork,reuseaddr TCP:kyorux-keycloak:8080 >/dev/null 2>&1 &
  export KYORUX_TEST_KEYCLOAK_URL=http://localhost:18080
fi
make bin/grpcurl bin/h2client > /logs/$TAG-tools.log 2>&1 || echo "[$TAG] warning: grpcurl/h2client not installed"
export KONG_SPEC_TEST_REDIS_HOST=$svc KONG_SPEC_TEST_GRPCBIN_PORT=15002 KONG_SPEC_TEST_GRPCBIN_SSL_PORT=15003
export KONG_TEST_PG_HOST=127.0.0.1 KONG_TEST_PG_PORT=5432 KONG_TEST_PG_USER=kong KONG_TEST_PG_PASSWORD=kong KONG_TEST_PG_DATABASE=kong
echo "[$TAG] tests $(date -u +%T) nofile=$(ulimit -n) database=${KONG_TEST_DATABASE:-default} ${BUSTED_ARGS:-}"
if [ -n "${SPLIT:-}" ]; then
  # one busted process per spec path (CI, #77): unit specs patch globals (e.g.
  # the DNS resolver) and break the specs that run after them in one process
  n=0
  for spec in $SPECS; do
    n=$((n + 1)); out=/logs/$TAG-$(printf '%02d' $n).tap
    for p in /proc/[0-9]*; do grep -qs nginx $p/comm && kill -9 ${p#/proc/} 2>/dev/null; done
    rm -rf servroot* 2>/dev/null
    # a hung spec must not hold the whole run: record it as a failure
    timeout --kill-after=30 "${SPEC_TIMEOUT:-1200}" bin/busted -o TAP ${BUSTED_ARGS:-} "$spec" > "$out" 2>&1
    rc=$?
    case $rc in
      0) ;;
      124|137) printf 'not ok 99999 - TIMEOUT or killed (exit %s, limit %ss): %s\n' "$rc" "${SPEC_TIMEOUT:-1200}" "$spec" >> "$out" ;;
      # busted exits non-zero when a test fails; a non-zero exit with no
      # failed test means the process itself failed (for example on exit)
      *) grep -q '^not ok ' "$out" || printf 'not ok 99998 - busted exited with status %s: %s\n' "$rc" "$spec" >> "$out" ;;
    esac
    echo "[$TAG] $spec: ok=$(grep -c '^ok ' "$out") notok=$(grep -c '^not ok ' "$out")"
  done
  echo "[$TAG] end $(date -u +%T)"
elif [ "$ROUNDS" -le 1 ]; then
  bin/busted -o TAP ${BUSTED_ARGS:-} $SPECS > /logs/$TAG.tap 2>&1
  result=$?
  echo "[$TAG] exit=$result ok=$(grep -c '^ok ' /logs/$TAG.tap) notok=$(grep -c '^not ok ' /logs/$TAG.tap) end $(date -u +%T)"
  exit "$result"
else
  for i in $(seq 1 "$ROUNDS"); do
    # a crashed round can leave nginx running and break the next one
    for p in /proc/[0-9]*; do grep -qs nginx $p/comm && kill -9 ${p#/proc/} 2>/dev/null; done
    rm -rf servroot* 2>/dev/null; sleep 2
    bin/busted -o TAP ${BUSTED_ARGS:-} $SPECS > /logs/$TAG-r$i.tap 2>&1
    echo "[$TAG] round $i: ok=$(grep -c '^ok ' /logs/$TAG-r$i.tap) notok=$(grep -c '^not ok ' /logs/$TAG-r$i.tap)"
  done
fi
