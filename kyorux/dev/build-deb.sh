#!/usr/bin/env bash
# Build and validate the Debian package. Run on Debian from the repository root.
# Candidate builds use an isolated Bazel tree; this script never publishes.
set -euo pipefail
DEST=${1:?usage: build-deb.sh output.deb}
CANDIDATE=${KYORUX_CANDIDATE:-false}
case "${GITHUB_REF:-}" in refs/tags/*) CANDIDATE=true ;; esac
case "$CANDIDATE" in true|false) ;; *) echo 'KYORUX_CANDIDATE must be true or false' >&2; exit 2 ;; esac
python3 kyorux/dev/release-version.py --check
STARTUP=(--nosystem_rc --nohome_rc)
BUILD=(--config=release --verbose_failures)
# Apple Silicon VMs can expose SVE features unsupported by their host JVM.
if [ "$(uname -m)" = aarch64 ]; then STARTUP+=(--host_jvm_args=-XX:UseSVE=0); fi
if [ "$CANDIDATE" = true ]; then
  CANDIDATE_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/kyorux-candidate-bazel.XXXXXX")
  STARTUP+=("--output_user_root=$CANDIDATE_ROOT")
  BUILD+=(--repository_cache= --disk_cache= --remote_cache= --remote_executor=
    --noremote_accept_cached --noremote_upload_local_results)
  echo "Candidate build: fresh Bazel tree $CANDIDATE_ROOT; reusable caches disabled"
else
  if [ -n "${KYORUX_BAZEL_ROOT:-}" ]; then STARTUP+=("--output_user_root=$KYORUX_BAZEL_ROOT"); fi
  BUILD+=("--repository_cache=${KYORUX_REPOSITORY_CACHE:-$HOME/.cache/bazel-repo}")
fi
if [ -n "${BAZEL_JOBS:-}" ]; then BUILD+=("--jobs=$BAZEL_JOBS"); fi
# Refresh generated bindings, including requirements values and patch inputs.
SYNC=(--only=kong_bindings --only=openresty)
if [ "$CANDIDATE" = true ]; then SYNC+=(--repository_cache=); fi
bazel "${STARTUP[@]}" sync "${SYNC[@]}"
if [ "$CANDIDATE" = false ]; then bazel "${STARTUP[@]}" clean; fi
for attempt in 1 2 3; do
  if bazel "${STARTUP[@]}" build "${BUILD[@]}" //build:kong; then break; fi
  if [ "$attempt" = 3 ]; then exit 1; fi
  sleep 20
done
bazel "${STARTUP[@]}" build "${BUILD[@]}" :kong_deb
ARCH=$(dpkg --print-architecture)
PACKAGE="bazel-bin/pkg/kyorux-oss.$ARCH.deb"
# Inspect the actual result, not merely the source value or image label.
python3 kyorux/dev/release-version.py --check-deb "$PACKAGE"
mkdir -p "$(dirname "$DEST")"
cp -L "$PACKAGE" "$DEST"
if [ "$CANDIDATE" = true ]; then
  printf 'Candidate Debian package (%s): ' "$ARCH"
  sha256sum "$DEST"
fi
