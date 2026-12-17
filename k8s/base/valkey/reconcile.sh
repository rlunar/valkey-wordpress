#!/bin/bash
# Keeps the 3-shard Valkey cluster whole. Idempotent; runs at deploy time and every minute.
#
# Layout: shard i (0-2) = valkey-a-i, valkey-b-i, valkey-c-i (one node per zone slot).
# On a fresh cluster the first primaries are valkey-a-0, valkey-b-1 and valkey-c-2 (one per zone).
#
# Each run, using only the nodes that answer:
#   1. no slots anywhere      -> assign the three slot ranges to the first primaries
#   2. MEET every node from an anchor (also repairs pod IP changes)
#   3. shard has no live primary -> CLUSTER FAILOVER TAKEOVER on a live replica of it,
#                                   or assign the range to a live empty member
#   4. members that are empty or replicate the wrong primary -> CLUSTER REPLICATE the shard primary
#   5. forget failed node IDs that no current pod uses
set -uo pipefail

NS=${POD_NAMESPACE:-wordpress}
SVC=valkey-nodes
SLOTS=(a b c)
RANGE_START=(0 5461 10923)
RANGE_END=(5460 10922 16383)
FIRST_PRIMARY=(a b c)   # shard i starts with its primary in slot FIRST_PRIMARY[i]

log() { echo "valkey-reconcile: $*"; }
host() { echo "valkey-$1-$2.$SVC.$NS.svc.cluster.local"; }   # slot shard
cli() { local h=$1; shift; timeout 10 valkey-cli --tls --insecure -a "$VALKEY_PASSWORD" --no-auth-warning -h "$h" -p 6379 "$@" 2>/dev/null; }

declare -A ID=() IP=()           # key: "<slot><shard>" for nodes that answer
# A new pod's IP reaches the NetworkPolicy allow lists on other nodes a few seconds after it
# starts, so early connections are refused. Retry the missing nodes for up to 30 s.
for attempt in $(seq 1 15); do
  for s in "${SLOTS[@]}"; do
    for i in 0 1 2; do
      [ -n "${ID[$s$i]:-}" ] && continue
      h=$(host "$s" "$i")
      [ "$(cli "$h" PING)" = PONG ] || continue
      line=$(cli "$h" CLUSTER NODES | grep myself)
      ID[$s$i]=$(awk '{print $1}' <<<"$line")
      IP[$s$i]=$(awk '{split($2,a,":"); print a[1]}' <<<"$line")
    done
  done
  [ "${#ID[@]}" -eq 9 ] && break
  [ "$attempt" -lt 15 ] && sleep 2
done
for s in "${SLOTS[@]}"; do for i in 0 1 2; do
  [ -n "${ID[$s$i]:-}" ] || log "$(host "$s" "$i") not answering"
done; done
[ "${#ID[@]}" -gt 0 ] || { log "no Valkey node answers"; exit 1; }

# Anchor: a live node that owns slots, else any live node.
anchor=""
for k in "${!ID[@]}"; do
  s=${k:0:1}; i=${k:1}
  if cli "$(host "$s" "$i")" CLUSTER NODES | grep myself | grep -q master && \
     [ "$(cli "$(host "$s" "$i")" CLUSTER INFO | tr -d '\r' | awk -F: '/^cluster_slots_assigned/{print $2}')" != 0 ]; then
    anchor=$k; break
  fi
done

# 1. Fresh cluster, proven rather than assumed: every answering node knows only itself and
#    owns no slots. Anything else without an anchor is a transient state; wait for the next run.
if [ -z "$anchor" ]; then
  for k in "${!ID[@]}"; do
    info=$(cli "$(host "${k:0:1}" "${k:1}")" CLUSTER INFO | tr -d '\r')
    known=$(awk -F: '/^cluster_known_nodes/{print $2}' <<<"$info")
    assigned=$(awk -F: '/^cluster_slots_assigned/{print $2}' <<<"$info")
    if [ "$known" != 1 ] || [ "$assigned" != 0 ]; then
      log "no live slot owner answers, but $k is already part of a cluster; waiting"
      exit 1
    fi
  done
  for i in 0 1 2; do
    k=${FIRST_PRIMARY[$i]}$i
    [ -n "${ID[$k]:-}" ] || { log "fresh cluster but $(host "${k:0:1}" "$i") is down; waiting"; exit 1; }
  done
  for i in 0 1 2; do
    k=${FIRST_PRIMARY[$i]}$i
    cli "$(host "${k:0:1}" "$i")" CLUSTER ADDSLOTSRANGE "${RANGE_START[$i]}" "${RANGE_END[$i]}" >/dev/null
    log "shard $i: slots ${RANGE_START[$i]}-${RANGE_END[$i]} -> $k"
  done
  anchor=${FIRST_PRIMARY[0]}0
fi
A=$(host "${anchor:0:1}" "${anchor:1}")

# 2. MEET everyone from the anchor (harmless for nodes it already knows).
for k in "${!ID[@]}"; do
  [ "$k" = "$anchor" ] || cli "$A" CLUSTER MEET "${IP[$k]}" 6379 >/dev/null
done
for _ in $(seq 1 20); do   # wait until the anchor sees every live node
  known=$(cli "$A" CLUSTER NODES | awk '{print $1}')
  missing=0; for k in "${!ID[@]}"; do grep -q "${ID[$k]}" <<<"$known" || missing=1; done
  [ $missing = 0 ] && break; sleep 1
done

nodes() { cli "$A" CLUSTER NODES; }
# Live primary that owns RANGE_START[i]: prints its node ID.
owner() {
  nodes | awk -v start="${RANGE_START[$1]}" '
    $3 ~ /master/ && $3 !~ /fail/ { for (f = 9; f <= NF; f++) { split($f, r, "-"); if (r[1] == start) print $1 } }'
}

for i in 0 1 2; do
  own=$(owner "$i")
  # 3. No live primary for this shard.
  if [ -z "$own" ]; then
    for s in "${SLOTS[@]}"; do
      k=$s$i; [ -n "${ID[$k]:-}" ] || continue
      if nodes | grep "^${ID[$k]} " | grep -q slave; then
        log "shard $i: no live primary; CLUSTER FAILOVER TAKEOVER on $k"
        cli "$(host "$s" "$i")" CLUSTER FAILOVER TAKEOVER >/dev/null; sleep 3; break
      fi
    done
    own=$(owner "$i")
  fi
  if [ -z "$own" ] && ! nodes | grep -q -E " ${RANGE_START[$i]}-[0-9]+"; then
    for s in "${SLOTS[@]}"; do
      k=$s$i; [ -n "${ID[$k]:-}" ] || continue
      log "shard $i: slots unassigned; assigning them to $k (cache starts empty)"
      cli "$(host "$s" "$i")" CLUSTER ADDSLOTSRANGE "${RANGE_START[$i]}" "${RANGE_END[$i]}" >/dev/null
      sleep 2; break
    done
    own=$(owner "$i")
  fi
  [ -n "$own" ] || { log "shard $i: no primary yet (waiting for the cluster to fail over)"; continue; }

  # 4. Every other live member replicates the shard primary.
  for s in "${SLOTS[@]}"; do
    k=$s$i; [ -n "${ID[$k]:-}" ] || continue
    [ "${ID[$k]}" = "$own" ] && continue
    line=$(nodes | grep "^${ID[$k]} ")
    if ! awk -v o="$own" '$3 ~ /slave/ && $4 == o {ok=1} END {exit !ok}' <<<"$line"; then
      if awk '$3 ~ /master/ && NF > 8 {has=1} END {exit !has}' <<<"$line"; then
        log "shard $i: $k is a primary with slots; leaving it"
        continue
      fi
      log "shard $i: $k replicates $own"
      cli "$(host "$s" "$i")" CLUSTER REPLICATE "$own" >/dev/null
    fi
  done
done

# 5. Forget failed IDs no live pod uses.
current=" ${ID[*]} "
for dead in $(nodes | awk '$3 ~ /fail/ && $3 !~ /fail\?/ {print $1}'); do
  [[ $current == *" $dead "* ]] && continue
  log "forgetting failed node $dead"
  for k in "${!ID[@]}"; do cli "$(host "${k:0:1}" "${k:1}")" CLUSTER FORGET "$dead" >/dev/null; done
done

state=$(cli "$A" CLUSTER INFO | tr -d '\r' | awk -F: '/^cluster_state/{print $2}')
log "cluster_state=$state, live nodes ${#ID[@]}/9, anchor $anchor"
