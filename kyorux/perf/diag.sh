#!/usr/bin/env bash
# DB transactions per gateway during 10 s of load on each route (warm cache).
set -euo pipefail
COMPOSE=$(command -v docker-compose >/dev/null && echo docker-compose || echo "docker compose")
cd "$(dirname "$0")"
sed -n "/^MODE=/,/^bench()/p" run.sh | sed "\$d" > .lib.sh; source .lib.sh
setup kong.yml
x() { dc exec -T postgres psql -U kong -tAc "select xact_commit+xact_rollback from pg_stat_database where datname='$1'"; }
for gw in kyorux kyorux-enc kong; do
  db=$gw; [ $gw = kyorux-enc ] && db=kyoruxenc
  for r in key full; do
    s=key.lua
    dc run --rm wrk -t4 -c64 -d5s -s /scripts/keys.lua "http://$gw:8000/$r" >/dev/null 2>&1
    a=$(x $db); out=$(dc run --rm wrk -t4 -c64 -d10s -s /scripts/keys.lua "http://$gw:8000/$r" 2>&1 | grep RESULT); b=$(x $db)
    echo "$gw $r db_tx=$((b-a)) ${out#RESULT }"
  done
done
