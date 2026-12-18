#!/usr/bin/env bash
# Two-host benchmark: run on the GATEWAY host (see README.md).
#   LOAD_SSH=ubuntu@10.0.0.2 UPSTREAM_IP=10.0.0.2 KYORUX_IMAGE=kyorux:local \
#     ./run.sh warm|vs|cold [rounds] [seconds]
# The mock upstream (nginx) and wrk run on the load host, driven over SSH.
# Contenders: Kong 3.9.4, Kong 3.9.5, Kyorux, Kyorux with credential
# encryption (GWS="..." selects a subset). Every pass records the busy share of
# the gateway's core from /proc/stat and the ENA allowance counters; a pass is
# INVALID (and rerun, up to twice) with any non-2xx or transport error, or a
# gateway core under 90 % busy.
set -euo pipefail
cd "$(dirname "$0")"
MODE=${1:?warm|vs|cold}; ROUNDS=${2:-3}; DUR=${3:-60}
: "${LOAD_SSH:?}" "${UPSTREAM_IP:?}" "${KYORUX_IMAGE:?}"
export UPSTREAM_IP KYORUX_IMAGE
export ENC_KEY=${ENC_KEY:-$(openssl rand -base64 32)}
export GW_CPUS=${GW_CPUS:-2} DB_CPUS=${DB_CPUS:-3}
WRK_CPUS=${WRK_CPUS:-0-5}; UP_CPUS=${UP_CPUS:-6-7}
GW_IP=${GW_IP:-$(hostname -I | awk '{print $1}')}
GWS=(${GWS:-kong394 kong395 kyorux kyorux-enc})
declare -A PROXY=([kong394]=8100 [kong395]=8200 [kyorux]=8300 [kyorux-enc]=8400)
declare -A ADMIN=([kong394]=8101 [kong395]=8201 [kyorux]=8301 [kyorux-enc]=8401)
FILES=(-f compose.yml); [ "$MODE" = vs ] && FILES+=(-f compose-vs.yml)
dc() { docker compose -p kyorux-perf-aws "${FILES[@]}" "$@"; }
rem() { ssh -o StrictHostKeyChecking=no -o LogLevel=ERROR "$LOAD_SSH" "$@"; }
IFACE=$(ip route get 1.1.1.1 | awk '{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1)}')
mkdir -p results; OUT=results/$MODE.txt; : > "$OUT"

wait_healthy() {
  for _ in $(seq 1 120); do dc exec -T "$1" kong health >/dev/null 2>&1 && return 0; sleep 1; done
  echo "ABORT: $1 not healthy"; dc logs --tail 30 "$1"; exit 1
}
probe() {   # gw path -> http code
  curl -s -o /dev/null -w '%{http_code}' -H 'apikey: bench-key-00001-0123456789abcdef' -H 'x-client: sdk-x' \
    "http://127.0.0.1:${PROXY[$1]}$2"
}
wait_route() {
  local code=000
  for _ in $(seq 1 "${ROUTER_WAIT:-600}"); do code=$(probe "$1" "$2" || true); [ "$code" = 200 ] && return 0; sleep 1; done
  echo "ABORT: $1 $2 returned $code"; exit 1
}

case $MODE in
  warm) CONF=../kong.yml; UPCONF=../upstream.conf; PROBE=/full ;;
  vs)   CONF=../vs/kong.yml; UPCONF=../vs/upstream.conf; PROBE=/api/v1/items/abc ;;
  cold) [ -f ../kong-20k.yml ] || (cd .. && python3 gen-20k.py); CONF=../kong-20k.yml; UPCONF=../upstream.conf; PROBE=/full ;;
esac

# Load host: mock upstream on its own cores, wrk gets the rest.
rem "docker rm -f upstream >/dev/null 2>&1 || true; docker run -d --name upstream --network host --cpuset-cpus $UP_CPUS -v \$HOME/perf/${UPCONF#../}:/etc/nginx/conf.d/default.conf:ro nginx:1.27-alpine >/dev/null"

dc down -v >/dev/null 2>&1 || true
dc up -d postgres redis >/dev/null
for _ in $(seq 1 60); do [ "$(dc ps postgres --format '{{.Health}}')" = healthy ] && break; sleep 1; done
for gw in "${GWS[@]}"; do dc run --rm "$gw" kong migrations bootstrap >/dev/null 2>&1 || { echo "ABORT: migrations $gw"; exit 1; }; done
# One gateway runs at a time (they share the host network and the pinned core):
# set each one up (migrations, decK sync) and stop it again.
gw_start() { dc up -d "$1" >/dev/null 2>&1; wait_healthy "$1"; wait_route "$1" "$PROBE"; }
gw_stop() { dc stop "$1" >/dev/null 2>&1; }
for gw in "${GWS[@]}"; do
  dc up -d "$gw" >/dev/null 2>&1; wait_healthy "$gw"
  docker run --rm --network host -v "$PWD/..:/w:ro" kong/deck:latest gateway sync "/w/${CONF#../}" \
    --kong-addr "http://127.0.0.1:${ADMIN[$gw]}" --parallelism 8 >/dev/null
  # a 20k sync overflows the worker events queue (Kong/kong#14997): restart, load from the DB
  dc restart "$gw" >/dev/null 2>&1; wait_healthy "$gw"; wait_route "$gw" "$PROBE"; gw_stop "$gw"
done

cpu_sample() { awk -v c="cpu$GW_CPUS" '$1==c{idle=$5+$6; t=0; for(i=2;i<=NF;i++) t+=$i; print t, idle}' /proc/stat; }
ena_sum() { ethtool -S "$IFACE" 2>/dev/null | awk '/allowance_exceeded/{s+=$2} END{print s+0}'; }

bench() {   # gw tag conns script keys body_kb path label
  local gw=$1 tag=$2 conns=$3 script=$4 keys=$5 body=$6 path=$7 label=$8 try out busy ena0 ena1 a b
  for try in 1 2 3; do
    ena0=$(ena_sum)
    ( sleep 5; a=$(cpu_sample); sleep $((DUR - 10)); b=$(cpu_sample)
      echo "$a $b" | awk '{printf "%.1f", 100*(($3-$1)-($4-$2))/($3-$1)}' > results/.busy ) &
    out=$(rem "docker run --rm --network host --cpuset-cpus $WRK_CPUS -e KEYS=$keys -e BODY_KB=$body -v \$HOME/perf/wrk:/scripts:ro kyorux-perf/wrk -t4 -c$conns -d${DUR}s -s /scripts/$script http://$GW_IP:${PROXY[$gw]}$path" 2>&1 | grep RESULT || true)
    wait; busy=$(cat results/.busy); ena1=$(ena_sum)
    local flag=""
    case "$out" in *errors=0\ non2xx=0*) ;; *) flag=" INVALID(errors)";; esac
    awk -v b="$busy" 'BEGIN{exit !(b<90)}' && flag="$flag INVALID(cpu)"
    echo "$tag $gw $label ${out#RESULT } gw_core_busy=$busy ena_exceeded_delta=$((ena1 - ena0)) try=$try$flag" | tee -a "$OUT"
    [ -z "$flag" ] && return 0
  done
  return 0
}
# Warm-up and rounds with rotating order.
order() { local off=$(( ($1 - 1) % ${#GWS[@]} )); echo "${GWS[@]:off} ${GWS[@]:0:off}"; }
DUR_SAVE=$DUR
case $MODE in
  warm)
    for r in $(seq 1 "$ROUNDS"); do for gw in $(order "$r"); do
      gw_start "$gw"
      DUR=15; bench "$gw" warmup 64 open.lua 200 0 /open open; bench "$gw" warmup 64 keys.lua 200 0 /key key; bench "$gw" warmup 64 keys.lua 200 0 /full full >/dev/null; DUR=$DUR_SAVE
      bench "$gw" "r$r" 64 open.lua 200 0 /open open; bench "$gw" "r$r" 64 keys.lua 200 0 /key key; bench "$gw" "r$r" 64 keys.lua 200 0 /full full
      gw_stop "$gw"
    done; done ;;
  vs)
    for r in $(seq 1 "$ROUNDS"); do for gw in $(order "$r"); do
      gw_start "$gw"
      DUR=15; bench "$gw" warmup 64 vs.lua 200 0 / get >/dev/null; DUR=$DUR_SAVE
      bench "$gw" "r$r" 64 vs.lua 200 0 / get
      [ -z "${POST1M:-}" ] || bench "$gw" "r$r" 16 vs.lua 200 1024 / post1m   # network-bound on small instances: off by default
      gw_stop "$gw"
    done; done ;;
  cold)
    for r in $(seq 1 "$ROUNDS"); do for gw in $(order "$r"); do
      gw_start "$gw"   # empty in-memory cache
      bench "$gw" "r$r" 64 keys.lua 20000 0 /key cold
      bench "$gw" "r$r" 64 keys.lua 20000 0 /key warm-after
      gw_stop "$gw"
    done; done ;;
esac
dc down -v >/dev/null 2>&1
rem "docker rm -f upstream >/dev/null 2>&1 || true"
echo "done $MODE"
