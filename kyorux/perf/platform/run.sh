#!/usr/bin/env bash
# Multi-service platform benchmark: Kong 3.9.4 vs Kyorux main vs a build under test.
#   KYORUX_NEW_IMAGE=kyorux:or131 ./run.sh [rounds] [duration] [connections...]
#   e.g. ./run.sh 3 60s 64 256
# Records rps, latency (ms), non-2xx, MB received, the backends' new
# connections per 1,000 requests (proxy traffic only: http-log goes to its
# own sink), the gateway's CPU at mid-run and its memory sampled every 5 s
# (min/median/max).
set -euo pipefail
COMPOSE=$(command -v docker-compose >/dev/null && echo docker-compose || echo "docker compose")
cd "$(dirname "$0")"
ROUNDS=${1:-3}; DUR=${2:-60s}
shift $(( $# < 2 ? $# : 2 )); CONNS=("$@"); [ ${#CONNS[@]} -gt 0 ] || CONNS=(64 256)
GWS=(kong kyorux kyorux-new)
OUT=../results/platform.txt
dc() { $COMPOSE -p kyorux-perf-platform "$@"; }
mkdir -p ../results

python3 gen.py
docker image inspect kyorux-perf/wrk >/dev/null 2>&1 || docker build -q -t kyorux-perf/wrk ../wrk >/dev/null

accepted() {   # backends: total accepted connections so far (stub_status)
  docker run --rm --network kyorux-perf-platform_default alpine:3 wget -qO- http://backends:9000/status | awk 'NR==3{print $1}'
}
mem_summary() {   # min/median/max of the samples, in MiB
  python3 -c '
import re, statistics, sys
v = []
for s in open(sys.argv[1]):
    m = re.match(r"([0-9.]+)([KMG]i?B)", s.strip())
    if m: v.append(float(m.group(1)) * {"K": 1/1024, "M": 1, "G": 1024}[m.group(2)[0]])
print("%.0f/%.0f/%.0fMiB(n=%d)" % (min(v), statistics.median(v), max(v), len(v)) if v else "n/a")' ../results/.pmem
}
wait_healthy() {
  for i in $(seq 1 90); do dc exec -T "$1" kong health >/dev/null 2>&1 && return 0; sleep 1; done
  echo "ABORT: $1 not healthy"; dc logs --tail 20 "$1"; exit 1
}

dc down -v >/dev/null 2>&1 || true
dc up -d postgres redis backends logsink >/dev/null 2>&1; sleep 4
for gw in "${GWS[@]}"; do dc run --rm "$gw" kong migrations bootstrap >/dev/null 2>&1 || true; done
dc up -d "${GWS[@]}" >/dev/null 2>&1
for gw in "${GWS[@]}"; do
  wait_healthy "$gw"
  docker run --rm --network kyorux-perf-platform_default -v "$PWD:/w" kong/deck:latest \
    gateway sync /w/kong.yml --kong-addr "http://$gw:8001" --parallelism 8 >/dev/null
done
sleep 10   # router and plugins iterator rebuild after the sync

bench() {   # gw conns duration tag
  local gw=$1 c=$2 dur=$3 tag=$4 a0 a1 out stats reqs
  a0=$(accepted)
  # CPU at mid-run; memory sampled every 5 s over the whole run (min/median/max)
  ( sleep $(( ${dur%s} / 2 )); docker stats --no-stream --format '{{.CPUPerc}}' kyorux-perf-platform-$gw-1 > ../results/.pcpu ) &
  ( : > ../results/.pmem; end=$(( SECONDS + ${dur%s} - 2 ))
    while [ $SECONDS -lt $end ]; do sleep 5
      docker stats --no-stream --format '{{.MemUsage}}' kyorux-perf-platform-$gw-1 | awk '{print $1}' >> ../results/.pmem
    done ) &
  out=$(dc run --rm -e CONSUMERS=200 wrk -t4 -c"$c" -d"$dur" --timeout 30s -s /scripts/platform.lua "http://$gw:8000" 2>&1 | grep RESULT || true)
  wait
  # a1 - a0 - 1: the a1 probe's own connection is already counted in a1
  a1=$(( $(accepted) - 1 )); stats="$(cat ../results/.pcpu) mem=$(mem_summary)"
  reqs=$(echo "$out" | sed -E 's/.*rps=([0-9.]+).*/\1/'); reqs=$(awk -v r="${reqs:-0}" -v d="${dur%s}" 'BEGIN{printf "%d", r*d}')
  # valid only with no transport errors or timeouts (errors), no 4xx/5xx
  # (non2xx) and every answer a 2xx (sother counts 1xx/3xx/4xx/5xx)
  case "$out" in *errors=0\ *non2xx=0\ *sother=0*) ;; *) out="$out INVALID";; esac
  printf '%s %s c=%s %s upstream_new_conns=%s per_1k_req=%s gw_cpu_mem=%s\n' "$tag" "$gw" "$c" "${out#RESULT }" \
    "$((a1 - a0))" "$(awk -v n=$((a1 - a0)) -v r="$reqs" 'BEGIN{printf "%.1f", r ? n*1000/r : 0}')" "${stats// /,}" | tee -a "$OUT"
}

: > "$OUT"
echo "# platform, workers ${GW_WORKERS:-2}, pool ${POOL_SIZE:-512}, main=${KYORUX_IMAGE:-kyorux:ci} new=$KYORUX_NEW_IMAGE, $(date -u +%FT%TZ)" | tee -a "$OUT"
for gw in "${GWS[@]}"; do bench "$gw" "${CONNS[0]}" 15s warmup >/dev/null; done
for round in $(seq 1 "$ROUNDS"); do
  off=$(( (round - 1) % 3 )); order=("${GWS[@]:off}" "${GWS[@]:0:off}")
  for gw in "${order[@]}"; do for c in "${CONNS[@]}"; do bench "$gw" "$c" "$DUR" "r$round"; done; done
done
dc stop "${GWS[@]}" >/dev/null 2>&1
