#!/usr/bin/env bash
# Reproduce the release checks from a disposable copy of the current commit.
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: kyorux/dev/release-checks.sh [specs|ci|integration|pg-tls]
       kyorux/dev/release-checks.sh image <local-image>

specs (default) runs the CI selection and full integration in sequence.
integration runs the integration (PostgreSQL) and dbless suites.
ci, integration and pg-tls use the same services as CI.
image runs smoke, Go, decK and Trivy against an already loaded image.
Reports are stored under your home directory.
EOF
}

mode=${1:-specs}
case "$mode:$#" in
  specs:0|specs:1|ci:1|integration:1|pg-tls:1|image:2) ;;
  -h:1|--help:1) usage; exit 0 ;;
  *) usage >&2; exit 2 ;;
esac

repo=$(git -C "$(dirname "$0")" rev-parse --show-toplevel)
sha=$(git -C "$repo" rev-parse HEAD)
docker_version=$(docker version --format '{{.Server.Version}} {{.Server.Os}}/{{.Server.Arch}}') || {
  echo "Docker is unavailable. Check the active context and daemon (see kyorux/dev/README.md)." >&2
  exit 1
}
docker_environment=$(docker info --format '{{.NCPU}} CPUs, {{.MemTotal}} bytes of memory')
builder=kyorux-builder:bookworm
bazel_volume=${KYORUX_BAZEL_VOLUME:-kyorux-bazel-cache}

if [ "$mode" = image ]; then
  image_id=$(docker image inspect --format '{{.Id}}' "$2")
  image_info=$(docker image inspect --format '{{.Os}}/{{.Architecture}} {{index .Config.Labels "org.opencontainers.image.revision"}}' "$image_id")
else
  command -v python3 >/dev/null
  builder_info=$(docker image inspect --format '{{.Os}}/{{.Architecture}} {{.Id}}' "$builder") || {
    echo "Prepare the builder image first (see kyorux/dev/README.md)." >&2
    exit 1
  }
fi

logs=$(mktemp -d "$HOME/kyorux-release-logs.XXXXXX")
source_root=$(mktemp -d "$HOME/kyorux-release-src.XXXXXX")
source_dir="$source_root/src"
run_id=${logs##*.}
export KYORUX_TEST_NET="kyorux-release-$run_id" KYORUX_SVC_PREFIX="release-$run_id-"
spec_container="${KYORUX_SVC_PREFIX}specs"
services_started=false
service_suite=

stop_services() {
  local service containers
  docker rm -f "$spec_container" >/dev/null 2>&1 || true
  for service in kyorux-pg kyorux-redis-tls kyorux-redis-auth kyorux-grpcbin \
                 kyorux-pg-tls-db kyorux-pg-tls-proxy; do
    if docker container inspect "${KYORUX_SVC_PREFIX}$service" >/dev/null 2>&1; then
      docker logs "${KYORUX_SVC_PREFIX}$service" > "$logs/$service_suite-$service.log" 2>&1 || true
    fi
  done
  (cd "$source_dir" && kyorux/dev/pg-tls-services.sh down && kyorux/dev/services.sh down) || return 1
  containers=$(docker ps -a --format '{{.Names}}') || return 1
  if [[ "$containers" =~ (^|$'\n')$KYORUX_SVC_PREFIX ]] ||
     docker network inspect "$KYORUX_TEST_NET" >/dev/null 2>&1; then
    echo "Cleanup incomplete for $KYORUX_TEST_NET. See $logs." >&2
    return 1
  fi
  services_started=false
}

finish() {
  local status=$?
  trap - EXIT
  if $services_started && ! stop_services; then
    echo "Source snapshot retained at $source_dir" >&2
    exit 1
  fi
  rm -rf -- "$source_root"
  printf 'Result: %s\nReports: %s\n' "$status" "$logs"
  exit "$status"
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

printf '%s\n' "$sha" > "$logs/sha.txt"
{
  printf 'SHA: %s\nMode: %s\nStarted: %s\n' "$sha" "$mode" "$(date -u +%FT%TZ)"
  printf 'Host: %s\nDocker context: %s\nDocker server: %s\nDocker resources: %s\n' \
    "$(uname -srm)" "$(docker context show)" "$docker_version" "$docker_environment"
  if [ "$mode" = image ]; then
    printf 'Image: %s\nImage ID: %s\nImage platform and revision: %s\n' "$2" "$image_id" "$image_info"
  else
    printf 'Builder: %s\nBazel jobs: %s\nBazel volume: %s\nService network: %s\n' \
      "$builder_info" "${BAZEL_JOBS:-8}" "$bazel_volume" "$KYORUX_TEST_NET"
  fi
} | tee "$logs/environment.txt"
echo "Reports: $logs"
# The builder copies /src directory permissions to /work. Its nginx workers
# need to traverse /work. The private parent protects the snapshot on the host.
mkdir -m 0755 "$source_dir"
git -C "$repo" archive "$sha" | tar -xf - -C "$source_dir"
cd "$source_dir"

run_specs() {
  local suite=$1 target=$2
  shift 2
  # nofile: with Docker's default of 1024 the gateway warns on stderr, and some specs
  # expect an empty stderr
  docker run --rm --name "$spec_container" --network "$KYORUX_TEST_NET" \
    --ulimit nofile=65536:65536 \
    --sysctl net.ipv6.conf.all.disable_ipv6=0 --sysctl net.ipv6.conf.lo.disable_ipv6=0 \
    -e "KYORUX_SPEC_SHA=$sha" -e BAZEL_JOBS -e SPEC_TIMEOUT \
    -v "$source_dir:/src" -v "$bazel_volume:/bazel" -v "$logs:/logs" \
    -v "$source_dir/kyorux/dev/run-specs.sh:/run-specs.sh:ro" \
    "$@" "$builder" bash /run-specs.sh "$suite" "$target" 2>&1 | tee "$logs/$suite-run.log" &
  # Waiting for a background process lets the signal traps stop the container
  # even when Docker is still attached to a running spec.
  wait "$!"
}

start_services() {
  service_suite=$1
  services_started=true
  kyorux/dev/services.sh up 2>&1 | tee "$logs/$service_suite-services.log"
}

if [ "$mode" = image ]; then
  kyorux/test/smoke.sh "$image_id" 2>&1 | tee "$logs/smoke.log"
  kyorux/test/go-plugin-e2e.sh "$image_id" 2>&1 | tee "$logs/go-plugin.log"
  kyorux/test/deck-e2e.sh "$image_id" encrypt 2>&1 | tee "$logs/deck-encrypt.log"
  kyorux/test/deck-e2e.sh "$image_id" hash 2>&1 | tee "$logs/deck-hash.log"
  kyorux/test/scan-image.sh "$image_id" 2>&1 | tee "$logs/trivy.log"
  exit 0
fi

cp kyorux/dev/ci-specs.txt "$logs/specs.txt"
cp kyorux/dev/known-failures.txt "$logs/known-failures.txt"
if [ "$mode" = specs ] || [ "$mode" = ci ]; then
  start_services ci
  run_specs ci specs.txt -e SPLIT=1
  python3 kyorux/dev/check-specs.py "$logs/known-failures.txt" "$logs"/ci-*.tap \
    | tee "$logs/ci-summary.log"
  stop_services
fi

if [ "$mode" = pg-tls ]; then
  start_services pg-tls
  kyorux/dev/pg-tls-services.sh up 2>&1 | tee -a "$logs/pg-tls-services.log"
  status=0
  run_specs pg-tls spec/02-integration/03-db/10-kyorux_pg_tls_spec.lua \
    -v "${KYORUX_SVC_PREFIX}kyorux-pg-tls-certs:/pg-tls:ro" || status=$?
  if [ ! -f "$logs/pg-tls.tap" ]; then
    echo "Missing TAP report for pg-tls. See $logs/pg-tls-run.log." >&2
    exit 1
  fi
  python3 kyorux/dev/check-specs.py /dev/null "$logs/pg-tls.tap" | tee "$logs/pg-tls-summary.log"
  exit "$status"
fi

if [ "$mode" != ci ]; then
  # The two suites over spec/02-integration (.ci/test_suites.json), one
  # busted process per file, fresh services for each suite
  status=0
  for suite in integration dbless; do
    start_services "$suite"
    kyorux/dev/pg-tls-services.sh up 2>&1 | tee -a "$logs/$suite-services.log"
    run_specs "$suite" "suite:$suite" -e SPLIT=1 \
      -v "${KYORUX_SVC_PREFIX}kyorux-pg-tls-certs:/pg-tls:ro" || status=1
    python3 kyorux/dev/check-specs.py /dev/null "$logs/$suite"-*.tap \
      | tee "$logs/$suite-summary.log" || status=1
    stop_services
  done
  exit "$status"
fi
