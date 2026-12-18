# Builder image for local builds and Kong's test suite (Debian 12, like CI).
#   docker build -f kyorux/dev/Dockerfile.builder -t kyorux-builder:bookworm .
FROM debian:bookworm
ARG BAZELISK_VERSION=v1.20.0
# lua-resty-lmdb's submodule points at git.openldap.org, which goes down; the
# last git config sends it to GitHub's LMDB mirror, which has the same commits
# (git checks out the SHA pinned by the submodule).
# procps: the spec helpers use ps and pkill to wait for and signal nginx.
# net-tools: the spec helpers use netstat to detect occupied fixture ports.
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      automake build-essential ca-certificates curl file git libyaml-dev m4 perl pkg-config \
      net-tools procps python3 unzip wget socat zlib1g-dev cpanminus libprotobuf-dev \
 && rm -rf /var/lib/apt/lists/* \
 && arch=$(dpkg --print-architecture) \
 && curl -fsSL -o /usr/local/bin/bazel "https://github.com/bazelbuild/bazelisk/releases/download/${BAZELISK_VERSION}/bazelisk-linux-${arch}" \
 && chmod +x /usr/local/bin/bazel \
 && git config --global --add safe.directory '*' \
 && git config --global url."https://github".insteadOf git://github \
 && git config --global url."https://github.com/LMDB/lmdb.git".insteadOf https://git.openldap.org/openldap/openldap.git
