#!/usr/bin/env bash
# Page benchmark for one or more modes: warm-up, reset server stats, measured run, then
# server-side Valkey commands per page view (sum of INFO commandstats over all nodes).
#   bench/run-pages.sh voc-standalone roc-standalone ...
# Env: RATE (req/s, default 100), DURATION (default 60s), WARMUP (default 20s).
set -euo pipefail
cd "$(dirname "$0")/.."
export COMPOSE_FILE=compose.yaml:compose.valkey.yaml
VALKEY_PASSWORD=$(grep -E '^VALKEY_PASSWORD=' .env | cut -d= -f2-)
RATE=${RATE:-100}; DURATION=${DURATION:-60s}; WARMUP=${WARMUP:-20s}
out=bench/results; mkdir -p "$out"

nodes_for() { case "$1" in *cluster) echo "vk-c1 vk-c2 vk-c3 vk-c4 vk-c5 vk-c6 vk-c7 vk-c8 vk-c9" ;; *) echo valkey ;; esac; }
vcli() { docker compose exec -T -e REDISCLI_AUTH="$VALKEY_PASSWORD" "$1" valkey-cli "${@:2}"; }
k6() { docker run --rm -u "$(id -u):$(id -g)" --network wordpress_default -v "$PWD/bench:/bench" -e RATE="$RATE" -e DURATION="$1" grafana/k6:latest run --quiet --summary-export "/bench/results/$2" /bench/pages.js >/dev/null 2>&1; }

for mode in "$@"; do
  bench/switch-mode.sh "$mode"
  nodes=$(nodes_for "$mode")
  # Start from an empty cache, then warm it.
  for n in $nodes; do vcli "$n" flushall >/dev/null 2>&1 || true; done
  k6 "$WARMUP" "warmup-$mode.json"
  for n in $nodes; do vcli "$n" config resetstat >/dev/null; done
  k6 "$DURATION" "$mode.json"
  calls=0
  for n in $nodes; do
    c=$(vcli "$n" info commandstats | tr -d '\r' | grep -E '^cmdstat_' | grep -vE '^cmdstat_(info|config|ping|client|hello|auth|select|cluster|command|readonly)[:|]' \
        | sed -E 's/^cmdstat_[^:]+:calls=([0-9]+).*/\1/' | awk '{s+=$1} END {print s+0}')
    calls=$((calls + ${c:-0}))
  done
  python3 - "$out/$mode.json" "$mode" "$calls" <<'PY' | tee -a "$out/summary.tsv"
import json, sys
d = json.load(open(sys.argv[1]))["metrics"]
dur, reqs = d["http_req_duration"], d["http_reqs"]
ok = d["checks"]["passes"] / max(1, d["checks"]["passes"] + d["checks"]["fails"])
n = reqs["count"]
print(f"{sys.argv[2]}\trps={reqs['rate']:.1f}\tp50={dur['p(50)']:.1f}ms\tp95={dur['p(95)']:.1f}ms\tp99={dur['p(99)']:.1f}ms\tok={ok*100:.2f}%\tvalkey_cmds_per_page={int(sys.argv[3])/max(1,n):.1f}")
PY
done
