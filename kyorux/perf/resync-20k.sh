#!/usr/bin/env bash
# Lost worker events, acceptance check (#58, #106): two nodes on one database,
# a decK sync of N consumers (default 20,000) on node 1 that also adds a route,
# revokes a credential and removes a target. Records how long each node takes
# to serve all three changes on every check, without a restart.
#   GW_IMAGE=kyorux:local ./resync-20k.sh <label> [consumers]
set -euo pipefail
cd "$(dirname "$0")/resync"
mkdir -p ../results

LABEL=${1:?label}; N=${2:-20000}; TIMEOUT=${TIMEOUT:-300}; SAMPLES=12
OUT=../results/resync-$LABEL.txt
P=kyorux-resync
dc() { docker compose -p "$P" -f compose.yml "$@"; }
log() { echo "$*" | tee -a "$OUT"; }
code() { curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$@" || true; }

# every one of SAMPLES requests (new connections, any worker) must match
all() {  # port path expected [curl args]
  local port=$1 path=$2 want=$3; shift 3
  for _ in $(seq $SAMPLES); do [ "$(code "$@" "localhost:$port$path")" = "$want" ] || return 1; done
}
some() { # port path expected: at least one of 2*SAMPLES requests
  local port=$1 path=$2 want=$3
  for _ in $(seq $((2 * SAMPLES))); do [ "$(code "localhost:$port$path")" = "$want" ] && return 0; done
  return 1
}
base_ok() { all "$1" /key 200 -H apikey:victim-key && all "$1" /late 404 && some "$1" /lb 502; }
big_ok()  { all "$1" /late 200 && all "$1" /key 401 -H apikey:victim-key && all "$1" /lb 200; }

deck_sync() {
  docker run --rm --network "${P}_default" -v "$PWD":/w kong/deck:latest \
    gateway sync "/w/$1" --kong-addr http://gw1:8001 --silence-events >/dev/null
}

: > "$OUT"
log "image=$GW_IMAGE consumers=$N date=$(date -u +%FT%TZ)"
python3 gen.py "$N"
dc down -v --remove-orphans >/dev/null 2>&1 || true
dc up -d postgres upstream >/dev/null 2>&1
dc run --rm gw1 kong migrations bootstrap >/dev/null 2>&1
dc up -d gw1 gw2 >/dev/null 2>&1
for _ in $(seq 60); do [ "$(code localhost:47001/status)" = 200 ] && [ "$(code localhost:47100/)" = 404 ] && break; sleep 1; done

deck_sync base.yml
for port in 47000 47100; do
  for _ in $(seq 60); do base_ok $port && break; sleep 1; done
  base_ok $port || { log "ABORT: node on $port never served the base state"; exit 1; }
done
log "base state served and cached on both nodes"

start=$(date +%s.%N)
deck_sync big.yml
synced=$(date +%s.%N)
log "$(printf 'deck sync of %s consumers: %.0f s' "$N" "$(echo "$synced - $start" | bc)")"

declare -A done_at=()
while :; do
  now=$(date +%s.%N)
  for node in 1:47000 2:47100; do
    name=${node%%:*}; port=${node#*:}
    [ -n "${done_at[$name]:-}" ] && continue
    big_ok "$port" && done_at[$name]=$(echo "$(date +%s.%N) - $synced" | bc)
  done
  [ -n "${done_at[1]:-}" ] && [ -n "${done_at[2]:-}" ] && break
  [ "$(echo "$now - $synced > $TIMEOUT" | bc)" = 1 ] && break
  sleep 0.5
done

for name in 1 2; do
  if [ -n "${done_at[$name]:-}" ]; then
    log "$(printf 'node %s: new state served %.1f s after the sync ended' "$name" "${done_at[$name]}")"
  else
    port=$([ $name = 1 ] && echo 47000 || echo 47100)
    log "node $name: STALE after ${TIMEOUT} s:" \
        "late=$(code localhost:$port/late) key=$(code -H apikey:victim-key localhost:$port/key)" \
        "lb=$(for _ in $(seq 6); do printf '%s,' "$(code localhost:$port/lb)"; done)"
  fi
done

for gw in gw1 gw2; do
  logs=$(dc logs --no-log-prefix $gw 2>&1)
  log "$gw: queue overflow=$(grep -c 'queue overflow' <<<"$logs" || true)" \
      "events lost warnings=$(grep -c 'worker events were lost' <<<"$logs" || true)" \
      "node purges=$(grep -c 'node caches purged' <<<"$logs" || true)" \
      "restarts=$(dc ps --format '{{.Name}} {{.Status}}' $gw | grep -c Restarting || true)"
done

[ "${KEEP:-0}" = 1 ] || dc down -v >/dev/null 2>&1
