#!/bin/sh
# Kyorux: generate a local provider chain with verification depth 2 (#217).
set -eu
umask 077
cd "$1"

run_openssl() {
  if ! openssl "$@" 2>openssl.log; then
    cat openssl.log >&2
    return 1
  fi
}

issue_cert() {
  name=$1
  issuer=$2
  shift 2
  printf '%s\n' "$@" > extensions.conf
  run_openssl req -new -newkey rsa:2048 -nodes -subj "/CN=$name" \
    -keyout "$name.key" -out "$name.csr"
  run_openssl x509 -req -in "$name.csr" -CA "$issuer.crt" -CAkey "$issuer.key" \
    -CAcreateserial -days 2 -sha256 -extfile extensions.conf -out "$name.crt"
}

run_openssl req -new -x509 -newkey rsa:2048 -nodes -days 2 -sha256 \
  -subj '/CN=OIDC test root' -addext 'basicConstraints=critical,CA:TRUE,pathlen:2' \
  -addext 'keyUsage=critical,keyCertSign' -keyout root.key -out root.crt
issue_cert intermediate-1 root 'basicConstraints=critical,CA:TRUE,pathlen:1' 'keyUsage=critical,keyCertSign'
issue_cert intermediate-2 intermediate-1 'basicConstraints=critical,CA:TRUE,pathlen:0' 'keyUsage=critical,keyCertSign'
issue_cert provider intermediate-2 'basicConstraints=critical,CA:FALSE' 'extendedKeyUsage=serverAuth' \
  'subjectAltName=IP:127.0.0.1,DNS:127.0.0.1'
cat provider.crt intermediate-2.crt intermediate-1.crt > provider-chain.crt
