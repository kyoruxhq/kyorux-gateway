#!/usr/bin/env bash
# Local PoC: Kong 3.9.4 vs Kyorux vs Kyorux+encryption.
#   ./run.sh warm [rounds] [duration]   200 keys, warm cache, rounds with rotating order
#   ./run.sh cold [duration]            20k keys, gateway restarted, no warm-up, /key only
set -euo pipefail
COMPOSE=$(command -v docker-compose >/dev/null && echo docker-compose || echo "docker compose")
cd "$(dirname "$0")"
mkdir -p results
MODE=${1:-warm}
export ENC_KEY=${ENC_KEY:-$(openssl rand -base64 32)}
GWS=(kong kyorux kyorux-enc)
dc() { $COMPOSE -p kyorux-perf "$@"; }
curl_() { docker run --rm --network kyorux-perf_default curlimages/curl:8.10.1 -s "$@"; }

wait_healthy() {
  for i in $(seq 1 90); do dc exec -T "$1" kong health >/dev/null 2>&1 && return 0; sleep 1; done
  echo "ABORT: $1 not healthy"; dc logs --tail 20 "$1"; exit 1
}

setup() {   # $1 = decK file
  dc down -v >/dev/null 2>&1 || true
  dc up -d postgres upstream >/dev/null 2>&1
  sleep 3
  for gw in "${GWS[@]}"; do dc run --rm "$gw" kong migrations bootstrap >/dev/null 2>&1 || true; done
  dc up -d "${GWS[@]}" >/dev/null 2>&1
  for gw in "${GWS[@]}"; do
    wait_healthy "$gw"
    docker run --rm --network kyorux-perf_default -v "$PWD:/w" kong/deck:latest \
      gateway sync /w/"$1" --kong-addr "http://$gw:8001" --parallelism 8 >/dev/null
  done
  # A large sync (20k consumers) overflows the worker events queue and Kong can
  # drop the router rebuild event (Kong/kong#14997): restart to load from the DB.
  if [ "$MODE" = cold ]; then
    for gw in "${GWS[@]}"; do dc restart "$gw" >/dev/null 2>&1; wait_healthy "$gw"; done
  fi
  for gw in "${GWS[@]}"; do
    for i in $(seq 1 "${ROUTER_WAIT:-600}"); do   # router rebuild after sync is async (100-160 s for 20k keys on x86)
      code=$(curl_ -o /dev/null -w '%{http_code}' -H 'apikey: bench-key-00001-0123456789abcdef' "http://$gw:8000/full")
      [ "$code" = 200 ] && break; sleep 1
    done
    [ "$code" = 200 ] || { echo "ABORT: $gw /full returned $code"; exit 1; }
  done
}

bench() {   # gw route duration keys tag
  local gw=$1 route=$2 dur=$3 keys=$4 tag=$5 script=keys.lua out gwcpu
  [ "$route" = open ] && script=open.lua
  ( sleep 5; docker stats --no-stream --format '{{.Name}} {{.CPUPerc}}' kyorux-perf-$gw-1 > results/.stats ) &
  out=$(dc run --rm -e KEYS="$keys" wrk -t4 -c64 -d"$dur" -s /scripts/$script "http://$gw:8000/$route" 2>&1 | grep RESULT || true)
  wait
  gwcpu=$(awk '{print $2}' results/.stats)
  case "$out" in *non2xx=0*) ;; *) out="$out INVALID";; esac
  echo "$tag $gw $route ${out#RESULT } gw_cpu=$gwcpu" | tee -a results/$MODE.txt
}

: > results/$MODE.txt
if [ "$MODE" = warm ]; then
  ROUNDS=${2:-3}; DUR=${3:-20s}
  setup kong.yml
  for gw in "${GWS[@]}"; do for r in open key full; do bench "$gw" "$r" 5s 200 warmup >/dev/null; done; done
  for round in $(seq 1 "$ROUNDS"); do
    off=$(( (round - 1) % 3 ))
    order=("${GWS[@]:off}" "${GWS[@]:0:off}")
    for gw in "${order[@]}"; do for r in open key full; do bench "$gw" "$r" "$DUR" 200 "r$round"; done; done
  done
else
  DUR=${2:-15s}
  [ -f kong-20k.yml ] || python3 gen-20k.py
  setup kong-20k.yml
  for gw in "${GWS[@]}"; do
    dc restart "$gw" >/dev/null 2>&1; wait_healthy "$gw"   # empty in-memory cache
    bench "$gw" key "$DUR" 20000 cold
    bench "$gw" key "$DUR" 20000 warm-after
  done
fi
dc stop "${GWS[@]}" >/dev/null 2>&1
