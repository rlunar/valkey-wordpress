#!/bin/bash
# Creates or updates the Kubernetes Secrets the base expects, from one file per value in DIR:
#   db-username db-password db-root-password valkey-password salt-seed admin-password
#   rustfs-root-access rustfs-root-secret rustfs-writer-access rustfs-writer-secret
#   rustfs-reader-access rustfs-reader-secret
# Writes valkey.conf from the password, and a self-signed Valkey TLS certificate once (kept in
# the valkey-tls Secret, which etcd replicates to every server). Used by the AWS deploy
# (infra/assets/wpv-apply.sh, values from Secrets Manager) and the local lab.
#   apply-secrets.sh DIR [NAMESPACE]
set -euo pipefail
dir=${1:?directory with secret values}
ns=${2:-wordpress}
# KUBECTL may be a command line, e.g. "docker exec -i k3s-a kubectl" for the local lab.
kubectl() { ${KUBECTL:-command kubectl} "$@"; }
for f in db-username db-password db-root-password valkey-password salt-seed admin-password \
         rustfs-root-access rustfs-root-secret rustfs-writer-access rustfs-writer-secret \
         rustfs-reader-access rustfs-reader-secret; do
  [ -s "$dir/$f" ] || { echo "apply-secrets: $dir/$f is missing or empty" >&2; exit 1; }
done

work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
umask 077
pw=$(cat "$dir/valkey-password")
cat > "$work/valkey.conf" <<EOF
port 0
tls-port 6379
tls-cert-file /tls/tls.crt
tls-key-file /tls/tls.key
tls-ca-cert-file /tls/tls.crt
tls-auth-clients no
tls-replication yes
tls-cluster yes
requirepass $pw
primaryauth $pw
cluster-enabled yes
cluster-config-file /data/nodes.conf
cluster-node-timeout 5000
cluster-require-full-coverage no
cluster-replica-validity-factor 0
maxmemory 64mb
maxmemory-policy allkeys-lru
save ""
appendonly no
dir /data
EOF

# Secret manifests are written here (base64 of each file), so only `kubectl apply` is needed.
secret_yaml() { # NAME TYPE KEY=FILE...
  local name=$1 type=$2; shift 2
  printf 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: %s\n  namespace: %s\ntype: %s\ndata:\n' "$name" "$ns" "$type"
  for kv in "$@"; do printf '  %s: %s\n' "${kv%%=*}" "$(base64 < "${kv#*=}" | tr -d '\n')"; done
}
apply() { secret_yaml "$1" Opaque "${@:2}" | kubectl apply -f - >/dev/null; }
printf 'apiVersion: v1\nkind: Namespace\nmetadata:\n  name: %s\n' "$ns" | kubectl apply -f - >/dev/null
apply mariadb-credentials username="$dir/db-username" password="$dir/db-password" root-password="$dir/db-root-password"
apply wordpress-secrets salt-seed="$dir/salt-seed" valkey-password="$dir/valkey-password"
apply wordpress-admin password="$dir/admin-password"
apply valkey-config valkey.conf="$work/valkey.conf"
apply rustfs-root access-key="$dir/rustfs-root-access" secret-key="$dir/rustfs-root-secret"
apply rustfs-users \
  writer-access-key="$dir/rustfs-writer-access" writer-secret-key="$dir/rustfs-writer-secret" \
  reader-access-key="$dir/rustfs-reader-access" reader-secret-key="$dir/rustfs-reader-secret"

if ! kubectl -n "$ns" get secret valkey-tls >/dev/null 2>&1; then
  openssl req -x509 -newkey rsa:3072 -nodes -days 3650 -subj "/CN=valkey-nodes.$ns.svc" \
    -addext "subjectAltName=DNS:*.valkey-nodes.$ns.svc.cluster.local,DNS:*.valkey-nodes.$ns.svc,DNS:*.valkey-nodes" \
    -keyout "$work/tls.key" -out "$work/tls.crt" 2>/dev/null
  secret_yaml valkey-tls kubernetes.io/tls tls.crt="$work/tls.crt" tls.key="$work/tls.key" | kubectl apply -f - >/dev/null
fi
echo "apply-secrets: secrets updated in $ns"
