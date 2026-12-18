#!/bin/sh
set -eu

certs=$(mktemp -d)
cp /pg-tls/ca.crt /pg-tls/server.crt /pg-tls/server.key "$certs/"
chown -R postgres:postgres "$certs"
chmod 600 "$certs/server.key"

# The image runs initdb over a local socket before listening on TCP.
exec docker-entrypoint.sh postgres \
  -c hba_file=/fixture/pg_hba.conf \
  -c ssl=on -c ssl_ca_file="$certs/ca.crt" \
  -c ssl_cert_file="$certs/server.crt" -c ssl_key_file="$certs/server.key"
