#!/bin/bash
# One-time migration of a running Valkey cluster from the old self-signed certificate (CA:TRUE,
# rejected by verifying clients) to a private CA plus a server certificate it signs, without
# restarting Valkey: each step changes the valkey-tls Secret, waits until every pod's mounted
# copy matches, then reloads TLS on every node with CONFIG SET.
#   1. trust:   ca.crt = new CA + old certificate       (every node trusts both)
#   2. present: tls.crt/tls.key = new server certificate (each node now presents the new one)
#   3. drop:    ca.crt = new CA only
# At every point each node trusts what every other node presents, so cluster bus and
# replication links keep working. Also switches cluster-preferred-endpoint-type to hostname, and
# updates valkey.conf (Secret valkey-config) the same way apply-secrets.sh writes it now.
# Safe to re-run: it exits when tls.crt is already signed by ca.crt.
#   rotate-valkey-tls.sh [NAMESPACE]     (on a node: KUBECTL="/usr/local/bin/k3s kubectl")
set -euo pipefail
ns=${1:-wordpress}
kubectl() { ${KUBECTL:-command kubectl} "$@"; }
log() { echo "rotate-valkey-tls: $*"; }
# shellcheck source=valkey-tls-issue.sh
. "$(dirname "$0")/valkey-tls-issue.sh"

work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
umask 077
field() { kubectl -n "$ns" get secret valkey-tls -o jsonpath="{.data.$1}" | base64 -d; }
field 'tls\.crt' > "$work/old.crt"
field 'tls\.key' > "$work/old.key"
field 'ca\.crt' > "$work/cur-ca.crt" 2>/dev/null || :
if [ -s "$work/cur-ca.crt" ] && ! openssl x509 -in "$work/old.crt" -noout -text | grep -q 'CA:TRUE' \
   && openssl verify -CAfile "$work/cur-ca.crt" "$work/old.crt" >/dev/null 2>&1; then
  log "tls.crt is already a CA-signed server certificate; nothing to do"; exit 0
fi

mapfile -t pods < <(kubectl -n "$ns" get pods -l app.kubernetes.io/name=valkey -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}')
[ ${#pods[@]} -gt 0 ] || { log "no Valkey pods in $ns" >&2; exit 1; }
pw=$(kubectl -n "$ns" get secret wordpress-secrets -o jsonpath='{.data.valkey-password}' | base64 -d)
vcli() { # vcli POD ARGS...: valkey-cli on the pod's own node (password via env, not argv)
  local p=$1; shift
  kubectl -n "$ns" exec -i "$p" -c valkey -- env REDISCLI_AUTH="$pw" valkey-cli --tls --insecure "$@"
}
health() {
  local p bad=0
  for p in "${pods[@]}"; do
    vcli "$p" CLUSTER INFO | grep -q 'cluster_state:ok' || { log "$p: cluster_state not ok"; bad=1; }
  done
  return $bad
}
put() { # put [SECRET] KEY=FILE...: replace those keys of the Secret (default valkey-tls), keep the others
  local secret=valkey-tls patch="" kv
  case $1 in *=*) ;; *) secret=$1; shift ;; esac
  for kv in "$@"; do patch="$patch\"${kv%%=*}\":\"$(base64 < "${kv#*=}" | tr -d '\n')\","; done
  kubectl -n "$ns" patch secret "$secret" --type merge -p "{\"data\":{${patch%,}}}" >/dev/null
}
wait_mounted() { # wait_mounted FILE LOCAL: every pod's /tls/FILE equals LOCAL (kubelet sync, ~1-2 min)
  local p want
  want=$(sha256sum < "$2" | cut -d' ' -f1)
  for p in "${pods[@]}"; do
    for _ in $(seq 60); do
      [ "$(kubectl -n "$ns" exec "$p" -c valkey -- cat "/tls/$1" 2>/dev/null | sha256sum | cut -d' ' -f1)" = "$want" ] && continue 2
      sleep 5
    done
    log "$p: /tls/$1 did not update within 5 minutes" >&2; exit 1
  done
}
reload() { # reload CONFIG-SET-ARGS...: on every node, then check the cluster
  local p
  for p in "${pods[@]}"; do vcli "$p" CONFIG SET "$@" | grep -q OK || { log "$p: CONFIG SET $* failed" >&2; exit 1; }; done
  sleep 3; health || { log "cluster unhealthy after CONFIG SET $*" >&2; exit 1; }
}

health || { log "cluster is not healthy; not rotating" >&2; exit 1; }
valkey_tls_issue "$work" "$ns"
cat "$work/ca.crt" "$work/old.crt" > "$work/bundle.crt"

log "1/3 trust the new CA and the old certificate"
put ca.crt="$work/bundle.crt"; wait_mounted ca.crt "$work/bundle.crt"
reload tls-ca-cert-file /tls/ca.crt
reload cluster-preferred-endpoint-type hostname
# valkey.conf must match before step 2: after it, /tls/tls.crt is no longer a trust anchor,
# so a pod that restarted with the old file would reject its peers. (Same change as apply-secrets.sh.)
kubectl -n "$ns" get secret valkey-config -o jsonpath='{.data.valkey\.conf}' | base64 -d > "$work/valkey.conf"
sed -i 's#^tls-ca-cert-file .*#tls-ca-cert-file /tls/ca.crt#' "$work/valkey.conf"
grep -q '^cluster-preferred-endpoint-type' "$work/valkey.conf" || printf 'cluster-preferred-endpoint-type hostname\n' >> "$work/valkey.conf"
grep -q '^tls-ca-cert-file /tls/ca.crt$' "$work/valkey.conf" || { log "could not update valkey.conf" >&2; exit 1; }
put valkey-config valkey.conf="$work/valkey.conf"

log "2/3 present the CA-signed certificate"
put tls.crt="$work/tls.crt" tls.key="$work/tls.key"; wait_mounted tls.crt "$work/tls.crt"
reload tls-cert-file /tls/tls.crt tls-key-file /tls/tls.key

log "3/3 trust the new CA only"
put ca.crt="$work/ca.crt"; wait_mounted ca.crt "$work/ca.crt"
reload tls-ca-cert-file /tls/ca.crt

# Every node must now present a certificate that verifies against the CA, with hostname check.
for p in "${pods[@]}"; do
  host="$p.valkey-nodes.$ns.svc.cluster.local"
  kubectl -n "$ns" exec "$p" -c valkey -- env REDISCLI_AUTH="$pw" valkey-cli --tls --cacert /tls/ca.crt --sni "$host" -h "$host" PING \
    | grep -q PONG || { log "$p: verified TLS PING failed" >&2; exit 1; }
done
log "done: ${#pods[@]} nodes present the CA-signed certificate; cluster_state ok"
