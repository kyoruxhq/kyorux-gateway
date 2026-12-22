#!/usr/bin/env bash
# Install only a checksum-verified Bazelisk release asset.
set -euo pipefail

version=$1
arch=$2
destination=$3
# SHA-256 of the official Linux assets from the pinned Bazelisk release.
case "$version/$arch" in
  v1.20.0/amd64) checksum=d9af1fa808c0529753c3befda75123236a711d971d3485a390507122148773a3 ;;
  v1.20.0/arm64) checksum=467ec3821aca5e278c8570b7c25e0dfc1a061d2873be89e4a266aaf488148426 ;;
  *) checksum=${BAZELISK_SHA256:-} ;;
esac
[[ "$arch" == amd64 || "$arch" == arm64 ]] || { echo "Unsupported Bazelisk architecture" >&2; exit 1; }
[[ "$checksum" =~ ^[0-9a-f]{64}$ ]] || { echo "Bazelisk requires a pinned SHA-256 checksum" >&2; exit 1; }

download=$(mktemp)
trap 'rm -f "$download"' EXIT
curl -fsSL -o "$download" "https://github.com/bazelbuild/bazelisk/releases/download/$version/bazelisk-linux-$arch"
printf '%s  %s\n' "$checksum" "$download" | sha256sum --check --strict
install -m 0755 "$download" "$destination"
