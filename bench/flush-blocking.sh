#!/usr/bin/env bash
# Group flush cost at 1M and 10M keys: duration and how long the server stops answering.
# Uses a dedicated Valkey container (no published port) on the lab network.
#   bench/flush-blocking.sh [key counts...]   (default: 1000000 10000000)
set -euo pipefail
cd "$(dirname "$0")/.."
PW=$(grep -E '^VALKEY_PASSWORD=' .env | cut -d= -f2-)
SIZES=("${@:-1000000 10000000}"); [ $# -eq 0 ] && SIZES=(1000000 10000000)
NET=wordpress_default
IMG=wordpress-php
run_php() { docker run --rm --network "$NET" -v "$PWD/bench:/bench" "$IMG" php "$@"; }
vk() { docker exec -e REDISCLI_AUTH="$PW" vk-flush valkey-cli "$@"; }

docker rm -f vk-flush >/dev/null 2>&1 || true
docker run -d --rm --name vk-flush --network "$NET" valkey/valkey:9.2 valkey-server \
  --requirepass "$PW" --enable-debug-command yes --maxmemory 3gb --maxmemory-policy allkeys-lru \
  --save '' --appendonly no --latency-monitor-threshold 5 --busy-reply-threshold 60000 >/dev/null
sleep 2

for total in "${SIZES[@]}"; do
  group=$((total / 10))   # the flushed group holds 10% of the keys
  for method in lua scan generation; do
    vk flushall >/dev/null
    vk debug populate $((total - group)) wp:1:other >/dev/null
    vk debug populate "$group" wp:1:posts >/dev/null
    vk latency reset >/dev/null
    rm -f bench/results/probe.json bench/results/probe.json.stop
    docker run -d --rm -u "$(id -u):$(id -g)" --name vk-probe --network "$NET" -v "$PWD/bench:/bench" "$IMG" php /bench/ping-probe.php vk-flush "$PW" 600 /bench/results/probe.json >/dev/null
    sleep 1
    line=$(run_php /bench/flush-group.php vk-flush "$PW" "$method" 'wp:1:posts:')
    sleep 1; touch bench/results/probe.json.stop
    docker wait vk-probe >/dev/null 2>&1 || true
    probe=$(cat bench/results/probe.json)
    event=$(vk latency latest | tr '\n' ' ')
    printf "keys=%d\tgroup=%d\t%s\tprobe=%s\tlatency_latest=[%s]\n" "$total" "$group" "$line" "$probe" "$event" | tee -a bench/results/flush.tsv
  done
done
docker rm -f vk-flush >/dev/null
