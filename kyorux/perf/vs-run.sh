#!/usr/bin/env bash
# Production-like PoC. Usage: ./vs-run.sh [rounds] [duration]
set -euo pipefail
COMPOSE=$(command -v docker-compose >/dev/null && echo docker-compose || echo "docker compose")
cd "$(dirname "$0")"
mkdir -p results
ROUNDS=${1:-3}; DUR=${2:-20s}
export ENC_KEY=${ENC_KEY:-$(openssl rand -base64 32)}
GWS=(kong kyorux kyorux-enc)
NET=kyorux-vs_default
dc() { $COMPOSE -f vs/compose.yml -p kyorux-vs "$@"; }
curl_() { docker run --rm --network $NET curlimages/curl:8.10.1 -s "$@"; }
wait_healthy() {
  for i in $(seq 1 90); do dc exec -T "$1" kong health >/dev/null 2>&1 && return 0; sleep 1; done
  echo "ABORT: $1 not healthy"; dc logs --tail 30 "$1"; exit 1
}
dc down -v >/dev/null 2>&1 || true
dc up -d postgres redis upstream >/dev/null 2>&1; sleep 3
for gw in "${GWS[@]}"; do dc run --rm "$gw" kong migrations bootstrap >/dev/null 2>&1 || true; done
dc up -d "${GWS[@]}" >/dev/null 2>&1
for gw in "${GWS[@]}"; do
  wait_healthy "$gw"
  docker run --rm --network $NET -v "$PWD/vs:/w" kong/deck:latest gateway sync /w/kong.yml \
    --kong-addr "http://$gw:8001" --parallelism 8 >/dev/null
done
for gw in "${GWS[@]}"; do
  for i in $(seq 1 30); do
    code=$(curl_ -o /dev/null -w '%{http_code}' -H 'apikey: bench-key-00001-0123456789abcdef' -H 'x-client: sdk-x' \
      "http://$gw:8000/api/v1/items/abc")
    [ "$code" = 200 ] && break; sleep 1
  done
  [ "$code" = 200 ] || { echo "ABORT: $gw returned $code"; dc logs --tail 20 "$gw"; exit 1; }
  # Sanity: no key -> 401
  echo "$gw nokey=$(curl_ -o /dev/null -w '%{http_code}' "http://$gw:8000/api/v1/items/abc")"
done
bench() {   # gw case conns body_kb tag
  local out cpu
  ( sleep 5; docker stats --no-stream --format '{{.CPUPerc}}' kyorux-vs-$1-1 > results/.vstats ) &
  out=$(dc run --rm -e BODY_KB="$4" wrk -t4 -c"$3" -d"$DUR" -s /scripts/vs.lua "http://$1:8000" 2>&1 | grep RESULT || true)
  wait; cpu=$(cat results/.vstats)
  case "$out" in *non2xx=0*) ;; "") out="NO_RESULT INVALID";; *) out="$out INVALID";; esac
  echo "$5 $1 $2 ${out#RESULT } gw_cpu=$cpu" | tee -a results/vs.txt
}
: > results/vs.txt
for gw in "${GWS[@]}"; do bench "$gw" get 64 0 warmup >/dev/null; bench "$gw" post1m 16 1024 warmup >/dev/null; done
for round in $(seq 1 "$ROUNDS"); do
  off=$(( (round - 1) % 3 )); order=("${GWS[@]:off}" "${GWS[@]:0:off}")
  for gw in "${order[@]}"; do bench "$gw" get 64 0 "r$round"; bench "$gw" post1m 16 1024 "r$round"; done
done
dc stop "${GWS[@]}" >/dev/null 2>&1
