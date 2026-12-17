#!/usr/bin/env bash
# Soak with failovers against the Valkey Object Cache on the lab cluster.
#   bench/soak.sh [duration-seconds]   (default 300; the plan's full run is 7200)
# Timeline (scaled to the duration): graceful CLUSTER FAILOVER at 20%, hard stop of a primary
# container at 50%, restart at 80%. Reports HTTP errors and latency from k6 and the number of
# requests that fell back to the runtime cache (from the PHP error log).
set -euo pipefail
cd "$(dirname "$0")/.."
export COMPOSE_FILE=compose.yaml:compose.valkey.yaml
PW=$(grep -E '^VALKEY_PASSWORD=' .env | cut -d= -f2-)
D=${1:-300}
vcli() { docker compose exec -T -e REDISCLI_AUTH="$PW" "$1" valkey-cli "${@:2}"; }
node_of() { # node service name for an IP
  for n in vk-c1 vk-c2 vk-c3 vk-c4 vk-c5 vk-c6 vk-c7 vk-c8 vk-c9; do
    [ "$(docker compose exec -T "$n" hostname -i | tr -d '\r' | awk '{print $1}')" = "$1" ] && { echo "$n"; return; }
  done
}

bench/switch-mode.sh voc-cluster
since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
docker run --rm -u "$(id -u):$(id -g)" --network wordpress_default -v "$PWD/bench:/bench" -e RATE=100 -e DURATION="${D}s" \
  grafana/k6:latest run --quiet --summary-export /bench/results/soak.json /bench/pages.js >/dev/null 2>&1 &
k6pid=$!

sleep $((D * 20 / 100))
replica=$(vcli vk-c1 cluster nodes | awk '$3 ~ /slave/ {print $2; exit}' | cut -d: -f1)
rnode=$(node_of "$replica")
echo "$(date -u +%T) graceful CLUSTER FAILOVER on replica $rnode"
vcli "$rnode" cluster failover

sleep $((D * 30 / 100))
primary=$(vcli vk-c1 cluster nodes | awk '$3 ~ /master/ && $3 !~ /myself/ {print $2; exit}' | cut -d: -f1)
pnode=$(node_of "$primary")
echo "$(date -u +%T) hard stop of primary $pnode"
docker compose stop "$pnode" >/dev/null

sleep $((D * 30 / 100))
echo "$(date -u +%T) restart $pnode (rejoins as a replica)"
docker compose start "$pnode" >/dev/null

wait $k6pid || true
fallbacks=$(docker compose logs --since "$since" php 2>&1 | grep -c 'Valkey Object Cache:' || true)
python3 - "$fallbacks" <<'PY' | tee -a bench/results/soak.txt
import json, sys
d = json.load(open("bench/results/soak.json"))["metrics"]
dur, reqs, chk = d["http_req_duration"], d["http_reqs"], d["checks"]
total = chk["passes"] + chk["fails"]
print(f"requests={reqs['count']} non200={chk['fails']} ({chk['fails']/max(1,total)*100:.3f}%) p50={dur['p(50)']:.1f}ms p95={dur['p(95)']:.1f}ms p99={dur['p(99)']:.1f}ms max={dur['max']:.0f}ms runtime_fallbacks={sys.argv[1]}")
PY
vcli vk-c1 cluster info | tr -d '\r' | grep -E 'cluster_state|cluster_size'
