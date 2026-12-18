#!/usr/bin/env bash
# Build a local Kyorux image from the current checkout (native arch).
# Usage: kyorux/dev/build-image.sh <tag>   (run from the repository root)
set -euo pipefail
TAG=${1:-kyorux:local}
CANDIDATE=${KYORUX_CANDIDATE:-false}
case "${GITHUB_REF:-}" in refs/tags/*) CANDIDATE=true ;; esac
case "$CANDIDATE" in true|false) ;; *) echo 'KYORUX_CANDIDATE must be true or false' >&2; exit 2 ;; esac
IDENTITY_ARGS=(--image-version)
if [ "$CANDIDATE" = true ]; then IDENTITY_ARGS+=(--candidate); fi
VERSION=$(python3 kyorux/dev/release-version.py "${IDENTITY_ARGS[@]}")
REVISION=$(git rev-parse HEAD)
VOLUME=${KYORUX_BAZEL_VOLUME:-kyorux-bazel-cache}
# Candidate builds do not mount the warm host Bazel volume at all.
DOCKER_RUN=(docker run --rm -e "BAZEL_JOBS=${BAZEL_JOBS:-}" -e "KYORUX_CANDIDATE=$CANDIDATE"
  -e KYORUX_BAZEL_ROOT=/bazel -e KYORUX_REPOSITORY_CACHE=/bazel/cache/repos
  -e "GITHUB_REF=${GITHUB_REF:-}" -v "$PWD:/src")
if [ "$CANDIDATE" = false ]; then DOCKER_RUN+=(-v "$VOLUME:/bazel"); fi
"${DOCKER_RUN[@]}" -w /src kyorux-builder:bookworm \
  bash kyorux/dev/build-deb.sh /src/kyorux-oss.deb
CTX=$(mktemp -d)
mv kyorux-oss.deb "$CTX/kyorux-oss.deb"
cp build/dockerfiles/entrypoint.sh "$CTX/kong-entrypoint.sh"
# OPENSSL_armcap=0: Wolfi's apk crashes probing CPU features on Apple Silicon VMs
# (build only; ignored on x86)
DOCKER_BUILD=(docker build)
CACHE_POLICY=development
if [ "$CANDIDATE" = true ]; then
  DOCKER_BUILD+=(--no-cache)
  CACHE_POLICY=isolated
fi
# In CI, label the image with the repository that builds it.
if [ -n "${GITHUB_REPOSITORY:-}" ]; then
  DOCKER_BUILD+=(--build-arg "SOURCE_REPOSITORY=${GITHUB_SERVER_URL:-https://github.com}/$GITHUB_REPOSITORY")
fi
# This label records construction policy; it is not maintainer release approval.
"${DOCKER_BUILD[@]}" -f kyorux/docker/Dockerfile --build-arg OPENSSL_armcap=0 \
  --build-arg VERSION="$VERSION" --build-arg REVISION="$REVISION" \
  --build-arg KYORUX_BUILD_CACHE="$CACHE_POLICY" -t "$TAG" "$CTX"
rm -rf "$CTX"
docker run --rm --entrypoint sh "$TAG" -c 'kong version; ls /usr/local/share/lua/5.1/kong/kyorux/'
