# Kyorux runtime image: the Kong .deb built from source, unpacked onto Wolfi.
#
# Wolfi: minimal, glibc-based (Kong's LuaJIT / Rust router do not support musl),
# patched daily. The .deb is built on Debian 12 (glibc 2.36), older than Wolfi's
# glibc, so the binaries are compatible.
#
# Build context: a directory containing the .deb.
#   docker build -f kyorux/docker/Dockerfile --build-arg KONG_DEB=kyorux-oss.amd64.deb <ctx>
#
# No BuildKit-only features, so it also builds with the legacy builder.

ARG WOLFI_BASE=cgr.dev/chainguard/wolfi-base@sha256:08fde33c72c0d405d41a7176291e445d12572ce9adc8fe494aa0be6e92f826a5

# --- stage 1: unpack the .deb (no dpkg on Wolfi) ------------------------------
FROM debian:bookworm-slim AS unpack
ARG KONG_DEB=kyorux-oss.deb
COPY ${KONG_DEB} /tmp/kyorux-oss.deb
RUN dpkg-deb -x /tmp/kyorux-oss.deb /rootfs \
 && rm -rf /rootfs/lib /rootfs/etc/kong/kong.logrotate \
 && ls /rootfs

# --- stage 2: runtime ---------------------------------------------------------
FROM ${WOLFI_BASE}

ARG VERSION=dev
ARG REVISION=unknown
ARG BUILD_DATE
ARG KYORUX_BUILD_CACHE=development
# Repository that built the image; GHCR links the package to it.
ARG SOURCE_REPOSITORY=https://github.com/kyoruxhq/kyorux-gateway

# Only for local builds on Apple M4 VMs, where Wolfi's OpenSSL probes CPU
# features the VM does not expose ("Illegal instruction"). Unset in CI.
ARG OPENSSL_armcap

# Runtime dependencies declared by the Kong package plus what Wolfi does not
# ship by default. Select libyaml by the SONAME required by Debian's lyaml.
# Use Wolfi's public repository directly to avoid the package download redirects
# from apk.cgr.dev.
# Set the security floor for the system OpenSSL libraries in the pinned base.
RUN apk --repositories-file /dev/null --repository https://packages.wolfi.dev/os \
      add --no-cache \
      bash ca-certificates-bundle libgcc pcre perl tzdata 'so:libyaml-0.so.2' zlib \
      'openssl-4.0-libcrypto>=4.0.4-r0' 'openssl-4.0-libssl>=4.0.4-r0' \
 && addgroup -g 1000 kong \
 && adduser -u 1000 -G kong -s /bin/sh -D -H -h /usr/local/kong kong

COPY --from=unpack /rootfs/ /
COPY kong-entrypoint.sh /entrypoint.sh

RUN chown -R kong:kong /usr/local/kong /etc/kong \
 && chmod -R g=u /usr/local/kong \
 && ln -sf /usr/local/openresty/bin/resty /usr/local/bin/resty \
 && ln -sf /usr/local/openresty/nginx/sbin/nginx /usr/local/bin/nginx \
 && chmod 0755 /entrypoint.sh

ENV KONG_PREFIX=/usr/local/kong

LABEL org.opencontainers.image.title="Kyorux OSS API Gateway" \
      org.opencontainers.image.vendor="Kyorux" \
      org.opencontainers.image.authors="Kyorux maintainers" \
      org.opencontainers.image.description="Kyorux OSS API Gateway, based on Kong Gateway OSS 3.9.4" \
      org.opencontainers.image.source="${SOURCE_REPOSITORY}" \
      org.opencontainers.image.licenses="Apache-2.0" \
      org.opencontainers.image.version="${VERSION}" \
      org.opencontainers.image.revision="${REVISION}" \
      org.opencontainers.image.created="${BUILD_DATE}" \
      io.kyorux.build-cache="${KYORUX_BUILD_CACHE}"

USER kong
ENTRYPOINT ["/entrypoint.sh"]
EXPOSE 8000 8443 8001 8444 8100
STOPSIGNAL SIGQUIT
HEALTHCHECK --interval=30s --timeout=5s --retries=5 CMD kong health
CMD ["kong", "docker-start"]
