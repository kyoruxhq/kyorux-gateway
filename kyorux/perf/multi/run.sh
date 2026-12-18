#!/usr/bin/env bash
# Many-backends benchmark: Kong 3.9.4 vs Kyorux main vs a Kyorux build under test.
#   KYORUX_NEW_IMAGE=kyorux:or131 ./run.sh [backends] [rounds] [duration] [connections...]
#   e.g. ./run.sh 200 3 20s 64 256      ./run.sh 1000 3 20s 256 512
# Every request goes to a random backend (one nginx port each, so one keepalive
# pool each), over HTTP (h) and HTTPS (s). Besides rps and latency it records
# how many NEW connections the upstream accepted per 1,000 requests: the
# number that shows whether upstream keepalive reuses connections.
set -euo pipefail
COMPOSE=$(command -v docker-compose >/dev/null && echo docker-compose || echo "docker compose")
cd "$(dirname "$0")"
N=${1:-200}; ROUNDS=${2:-3}; DUR=${3:-20s}
shift $(( $# < 3 ? $# : 3 )); CONNS=("$@"); [ ${#CONNS[@]} -gt 0 ] || CONNS=(64 256)
GWS=(kong kyorux kyorux-new)
OUT=../results/multi-$N.txt
dc() { $COMPOSE -p kyorux-perf-multi "$@"; }
mkdir -p ../results certs

[ -f certs/up.crt ] || openssl req -x509 -newkey rsa:2048 -nodes -days 30 -subj "/CN=upstream" \
  -keyout certs/up.key -out certs/up.crt >/dev/null 2>&1
python3 gen.py "$N"
docker build -q -t kyorux-perf/wrk ../wrk >/dev/null

accepted() {   # upstream: total accepted connections so far
  dc exec -T upstream wget -qO- http://127.0.0.1:9999/status | awk 'NR==3{print $1}'
}
wait_healthy() {
  for i in $(seq 1 90); do dc exec -T "$1" kong health >/dev/null 2>&1 && return 0; sleep 1; done
  echo "ABORT: $1 not healthy"; dc logs --tail 20 "$1"; exit 1
}

dc down -v >/dev/null 2>&1 || true
dc up -d postgres upstream >/dev/null 2>&1; sleep 4
for gw in "${GWS[@]}"; do dc run --rm "$gw" kong migrations bootstrap >/dev/null 2>&1 || true; done
dc up -d "${GWS[@]}" >/dev/null 2>&1
for gw in "${GWS[@]}"; do
  wait_healthy "$gw"
  docker run --rm --network kyorux-perf-multi_default -v "$PWD:/w" kong/deck:latest \
    gateway sync /w/kong.yml --kong-addr "http://$gw:8001" --parallelism 8 >/dev/null
done
sleep 10   # router rebuild after the sync

bench() {   # gw kind conns duration tag
  local gw=$1 kind=$2 c=$3 dur=$4 tag=$5 a0 a1 out gwcpu reqs
  a0=$(accepted)
  ( sleep 5; docker stats --no-stream --format '{{.CPUPerc}}' kyorux-perf-multi-$gw-1 > ../results/.mstats ) &
  out=$(dc run --rm -e N="$N" -e KIND="$kind" wrk -t4 -c"$c" -d"$dur" -s /scripts/multi.lua "http://$gw:8000" 2>&1 | grep RESULT || true)
  wait
  a1=$(accepted); gwcpu=$(cat ../results/.mstats)
  reqs=$(echo "$out" | sed -E 's/.*rps=([0-9]+).*/\1/'); reqs=$(( ${reqs:-0} * ${dur%s} ))
  # valid only with no transport errors or timeouts (errors), no 4xx/5xx
  # (non2xx) and every answer a 2xx (sother counts 1xx/3xx/4xx/5xx)
  case "$out" in *errors=0\ *non2xx=0\ *sother=0*) ;; *) out="$out INVALID";; esac
  printf '%s %s %s c=%s %s upstream_new_conns=%s per_1k_req=%s gw_cpu=%s\n' "$tag" "$gw" "$kind" "$c" "${out#RESULT }" \
    "$((a1 - a0))" "$(awk -v n=$((a1 - a0)) -v r="$reqs" 'BEGIN{printf "%.1f", r ? n*1000/r : 0}')" "$gwcpu" | tee -a "$OUT"
}

: > "$OUT"
echo "# $N backends, pool size ${POOL_SIZE:-512}, new=$KYORUX_NEW_IMAGE, $(date -u +%FT%TZ)" | tee -a "$OUT"
for gw in "${GWS[@]}"; do for k in h s; do bench "$gw" "$k" "${CONNS[0]}" 5s warmup >/dev/null; done; done
for round in $(seq 1 "$ROUNDS"); do
  off=$(( (round - 1) % 3 )); order=("${GWS[@]:off}" "${GWS[@]:0:off}")
  for gw in "${order[@]}"; do for k in h s; do for c in "${CONNS[@]}"; do bench "$gw" "$k" "$c" "$DUR" "r$round"; done; done; done
done
dc stop "${GWS[@]}" >/dev/null 2>&1
