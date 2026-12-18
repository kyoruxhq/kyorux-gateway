#!/bin/sh
set -eu
umask 077

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"

run_openssl() {
  if ! openssl "$@" 2>openssl.log; then
    cat openssl.log >&2
    return 1
  fi
}

make_ca() {
  run_openssl req -new -x509 -newkey rsa:2048 -nodes -days 2 -sha256 \
    -subj "/CN=$1" -addext "basicConstraints=critical,CA:TRUE" \
    -addext "keyUsage=critical,keyCertSign" \
    -keyout "$1.key" -out "$1.crt"
}

make_cert() {
  name=$1
  ca=$2
  subject=$3
  usage=$4
  shift 4
  printf '%s\n' "extendedKeyUsage=$usage" "$@" > extensions.conf
  run_openssl req -new -newkey rsa:2048 -nodes -sha256 -subj "/CN=$subject" \
    -keyout "/pg-tls/$name.key" -out request.csr
  run_openssl x509 -req -in request.csr -CA "$ca.crt" -CAkey "$ca.key" \
    -CAcreateserial -days 2 -sha256 -extfile extensions.conf \
    -out "/pg-tls/$name.crt"
}

make_ca trusted
make_ca untrusted
make_cert server trusted kyorux-pg-tls serverAuth \
  "subjectAltName=DNS:kyorux-pg-tls,DNS:kyorux-pg-tls-ro,DNS:kyorux-pg-tls-wrong"
make_cert client trusted kong_tls clientAuth
make_cert reader trusted kong_tls_reader clientAuth
make_cert untrusted-client untrusted kong_tls clientAuth
cp trusted.crt /pg-tls/ca.crt
