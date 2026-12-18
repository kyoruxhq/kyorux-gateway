#!/usr/bin/env bash
# Memory held by idle upstream connections, HTTP vs HTTPS (#141 review).
#   KYORUX_NEW_IMAGE=kyorux:or131 ./idle-tls.sh [backends] [rounds] [connections]
#   e.g. ./idle-tls.sh 1000 3 512
# For each gateway and protocol, on a freshly started gateway: memory at idle,
# then a load over every backend (which leaves idle keepalive connections in
# the cache), then memory again a few seconds after the load, with the
# upstream's open connections at that moment. The difference divided by the
# open connections is the memory cost per idle upstream connection; HTTPS
# minus HTTP is the extra cost of keeping a TLS session per connection.
set -euo pipefail
COMPOSE=$(command -v docker-compose >/dev/null && echo docker-compose || echo "docker compose")
cd "$(dirname "$0")"
N=${1:-1000}; ROUNDS=${2:-3}; C=${3:-512}
GWS=(kong kyorux kyorux-new)
OUT=../results/idle-tls-$N.txt
dc() { $COMPOSE -p kyorux-perf-multi "$@"; }
mkdir -p ../results certs

[ -f certs/up.crt ] || openssl req -x509 -newkey rsa:2048 -nodes -days 30 -subj "/CN=upstream" \
  -keyout certs/up.key -out certs/up.crt >/dev/null 2>&1
python3 gen.py "$N"
docker build -q -t kyorux-perf/wrk ../wrk >/dev/null

open_conns() {   # upstream: connections open now, minus this probe
  echo $(( $(dc exec -T upstream wget -qO- http://127.0.0.1:9999/status | awk 'NR==1{print $3}') - 1 ))
}
mem() {   # gateway memory in MiB, median of 5 samples 1 s apart
  for i in 1 2 3 4 5; do
    docker stats --no-stream --format '{{.MemUsage}}' "kyorux-perf-multi-$1-1" | awk '{print $1}'; sleep 1
  done | python3 -c '
import re, statistics, sys
v = []
for s in sys.stdin:
    m = re.match(r"([0-9.]+)([KMG]i?B)", s.strip())
    if m: v.append(float(m.group(1)) * {"K": 1/1024, "M": 1, "G": 1024}[m.group(2)[0]])
print("%.1f" % statistics.median(v))'
}
fresh() {   # restart one gateway and load the configuration
  dc up -d --force-recreate "$1" >/dev/null 2>&1
  for i in $(seq 1 90); do dc exec -T "$1" kong health >/dev/null 2>&1 && break; sleep 1; done
  docker run --rm --network kyorux-perf-multi_default -v "$PWD:/w" kong/deck:latest \
    gateway sync /w/kong.yml --kong-addr "http://$1:8001" --parallelism 8 >/dev/null
  sleep 10   # router rebuild after the sync
}

dc down -v >/dev/null 2>&1 || true
dc up -d postgres upstream >/dev/null 2>&1; sleep 4
for gw in "${GWS[@]}"; do dc run --rm "$gw" kong migrations bootstrap >/dev/null 2>&1 || true; done

: > "$OUT"
echo "# idle upstream connections, $N backends, c=$C, new=$KYORUX_NEW_IMAGE, $(date -u +%FT%TZ)" | tee -a "$OUT"
for round in $(seq 1 "$ROUNDS"); do
  for gw in "${GWS[@]}"; do for kind in h s; do
    fresh "$gw"
    # a short warmup (JIT, router caches) so the baseline is not a cold process
    dc run --rm -e N="$N" -e KIND=h wrk -t4 -c16 -d3s -s /scripts/multi.lua "http://$gw:8000" >/dev/null 2>&1
    sleep 5; base=$(mem "$gw")
    out=$(dc run --rm -e N="$N" -e KIND="$kind" wrk -t4 -c"$C" -d20s -s /scripts/multi.lua "http://$gw:8000" 2>&1 | grep RESULT || true)
    case "$out" in *errors=0\ *non2xx=0\ *sother=0*) ;; *) out="$out INVALID";; esac
    sleep 3; conns=$(open_conns); after=$(mem "$gw")
    printf 'r%s %s %s base=%sMiB after=%sMiB open_upstream=%s per_conn_KiB=%s %s\n' "$round" "$gw" "$kind" \
      "$base" "$after" "$conns" "$(awk -v a="$after" -v b="$base" -v n="$conns" 'BEGIN{printf "%.1f", n ? (a-b)*1024/n : 0}')" \
      "${out#RESULT }" | tee -a "$OUT"
    dc stop "$gw" >/dev/null 2>&1
  done; done
done
