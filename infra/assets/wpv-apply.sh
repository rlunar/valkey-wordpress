#!/bin/bash
# Applies the WordPress stack to the k3s cluster. Runs on any server node; safe to repeat.
#   wpv-apply.sh            secrets, platform (mariadb-operator), manifests, then wait for each part
#   wpv-apply.sh az-bench   GET latency from zone slot b: shard primaries vs same-zone nodes
# Reads the app config (image URIs, site URL, manifests, secret ARNs) from SSM and the passwords
# from Secrets Manager; k3s encrypts the resulting Kubernetes Secrets at rest.
set -euo pipefail
. /etc/wpv.env
export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
kubectl() { /usr/local/bin/k3s kubectl "$@"; }
log() { echo "wpv-apply: $*"; }

cfg=$(aws ssm get-parameter --region "$REGION" --name "$CONFIG_PARAM" --query Parameter.Value --output text)
eval "$(python3 - "$cfg" <<'PY'
import json, shlex, sys
for k, v in json.loads(sys.argv[1]).items():
    print(f"{k}={shlex.quote(str(v))}")
PY
)"   # siteUrl adminEmail phpImage webImage manifestsBucket manifestsKey *SecretArn

work=$(mktemp -d /run/wpv-apply.XXXXXX); trap 'rm -rf "$work"' EXIT
umask 077

# ---- manifests (k8s/ from the S3 asset) ----
aws s3 cp --region "$REGION" --only-show-errors "s3://${manifestsBucket}/${manifestsKey}" "$work/manifests.zip"
rm -rf /opt/wpv/manifests && mkdir -p /opt/wpv/manifests
unzip -q "$work/manifests.zip" -d /opt/wpv/manifests

# ---- zones: each node labels itself with its slot and availability-zone ID ----
zone_of_slot() {
  kubectl get nodes -l "wpv/slot=$1" -o jsonpath='{range .items[*]}{.metadata.labels.topology\.kubernetes\.io/zone}{"\n"}{end}' | head -1
}
ZONE_A=$(zone_of_slot a); ZONE_B=$(zone_of_slot b); ZONE_C=$(zone_of_slot c)

if [ "${1:-}" = "az-bench" ]; then
  [ -n "$ZONE_B" ] || { log "no node in slot b"; exit 1; }
  kubectl -n wordpress delete job az-read-bench --ignore-not-found >/dev/null
  sed "s#image: wordpress-valkey/php#image: ${phpImage}#" /opt/wpv/manifests/bench/az-read-bench.yaml | kubectl apply -f - >/dev/null
  kubectl -n wordpress wait --for=condition=complete job/az-read-bench --timeout=10m >/dev/null || true
  echo "zones: a=$ZONE_A b=$ZONE_B c=$ZONE_C (client in slot b)"
  kubectl -n wordpress logs job/az-read-bench
  exit 0
fi

# ---- replaced nodes ----
# 1. A NotReady node whose slot already has a Ready replacement is gone for good: delete it
#    (k3s then removes its etcd member). k3s may already have deleted it once the instance ended.
for node in $(kubectl get nodes --no-headers | awk '$2 ~ /NotReady/ {print $1}'); do
  slot=$(kubectl get node "$node" -o jsonpath='{.metadata.labels.wpv/slot}')
  ready_peer=$(kubectl get nodes -l "wpv/slot=$slot" --no-headers | awk -v n="$node" '$1 != n && $2 == "Ready" {print $1}' | head -1)
  [ -n "$ready_peer" ] || continue   # a node that is only down (not replaced) keeps its volumes
  log "node $node was replaced by $ready_peer; removing it"
  kubectl delete node "$node"
done
# 2. Local volumes pinned to a node that no longer exists can never be mounted again: delete them
#    and their claims, so the StatefulSet creates fresh ones on the new node and the peers resync.
orphans=$(kubectl get pv -o json | python3 -c '
import json, subprocess, sys
nodes = set(subprocess.run(["/usr/local/bin/k3s", "kubectl", "get", "nodes", "-o", "name"],
                           capture_output=True, text=True, check=True).stdout.replace("node/", "").split())
for pv in json.load(sys.stdin)["items"]:
    for t in pv["spec"].get("nodeAffinity", {}).get("required", {}).get("nodeSelectorTerms", []):
        for e in t.get("matchExpressions", []):
            if e.get("key") == "kubernetes.io/hostname" and not set(e.get("values", [])) & nodes:
                ref = pv["spec"].get("claimRef", {})
                print(":".join([pv["metadata"]["name"], ref.get("namespace", ""), ref.get("name", "")]))')
for pv in $orphans; do
  IFS=: read -r name pvc_ns pvc <<<"$pv"
  log "volume $name ($pvc_ns/$pvc) is on a node that no longer exists; removing it"
  [ -n "$pvc" ] && kubectl -n "$pvc_ns" delete pvc "$pvc" --wait=false
  kubectl delete pv "$name" --wait=false
  # local-path cannot clean a directory on a node that is gone; release the finalizer
  kubectl patch pv "$name" --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1 || true
done
# StatefulSet pods that wait on a removed claim stay Pending; recreating them makes the StatefulSet
# create a fresh claim on the new node.
if [ -n "$orphans" ]; then
  for _ in $(seq 1 24); do
    [ -z "$(kubectl -n wordpress get pvc --no-headers 2>/dev/null | awk '$2 == "Terminating"')" ] && break
    sleep 5
  done
  for pod in $(kubectl -n wordpress get pods --field-selector=status.phase=Pending -o json | python3 -c '
import json, subprocess, sys
pvcs = set(subprocess.run(["/usr/local/bin/k3s", "kubectl", "-n", "wordpress", "get", "pvc", "-o", "name"],
                          capture_output=True, text=True).stdout.replace("persistentvolumeclaim/", "").split())
for p in json.load(sys.stdin)["items"]:
    claims = [v["persistentVolumeClaim"]["claimName"] for v in p["spec"].get("volumes", []) if "persistentVolumeClaim" in v]
    if any(c not in pvcs for c in claims):
        print(p["metadata"]["name"])'); do
    log "pod $pod waits for a removed claim; recreating it"
    kubectl -n wordpress delete pod "$pod" --wait=false
  done
fi

# ---- secrets: Secrets Manager -> tmpfs files -> Kubernetes Secrets ----
# printf '%s' "$(...)" drops the trailing newline the CLI prints, so files equal the secret exactly.
secret() { printf '%s' "$(aws secretsmanager get-secret-value --region "$REGION" --secret-id "$1" --query SecretString --output text)"; }
s="$work/secrets"; mkdir "$s"
secret "$dbSecretArn" > "$work/db.json"
python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); open(sys.argv[2],"w").write(d["username"]); open(sys.argv[3],"w").write(d["password"])' \
  "$work/db.json" "$s/db-username" "$s/db-password"
secret "$rootSecretArn"         > "$s/db-root-password"
secret "$valkeySecretArn"       > "$s/valkey-password"
secret "$saltSecretArn"         > "$s/salt-seed"
secret "$adminSecretArn"        > "$s/admin-password"
secret "$rustfsRootSecretArn"   > "$s/rustfs-root-secret"
secret "$rustfsWriterSecretArn" > "$s/rustfs-writer-secret"
secret "$rustfsReaderSecretArn" > "$s/rustfs-reader-secret"
printf 'wpvadmin' > "$s/rustfs-root-access"
printf 'wordpress-writer' > "$s/rustfs-writer-access"
printf 'wordpress-reader' > "$s/rustfs-reader-access"
KUBECTL="/usr/local/bin/k3s kubectl" bash /opt/wpv/manifests/scripts/apply-secrets.sh "$s" wordpress

# ---- cluster DNS: k3s ships one CoreDNS replica; one per node keeps DNS up when a zone is lost ----
kubectl -n kube-system scale deployment coredns --replicas=3 >/dev/null

# ---- platform: mariadb-operator (k3s Helm controller), every component in every zone ----
kubectl apply -f /opt/wpv/manifests/platform/ >/dev/null
for _ in $(seq 1 60); do kubectl get crd mariadbs.k8s.mariadb.com >/dev/null 2>&1 && break; sleep 5; done
kubectl wait --for=condition=established crd/mariadbs.k8s.mariadb.com --timeout=5m >/dev/null
kubectl -n mariadb-operator rollout status deployment/mariadb-operator-webhook --timeout=10m
log "mariadb-operator ready"

# ---- manifests with this deployment's values ----
mkdir -p /opt/wpv/manifests/overlays/runtime
php_tag=${phpImage##*:}
cat > /opt/wpv/manifests/overlays/runtime/kustomization.yaml <<EOF
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - ../aws
images:
  - name: wordpress-valkey/php
    newName: ${phpImage%:*}
    newTag: ${php_tag}
  - name: wordpress-valkey/web
    newName: ${webImage%:*}
    newTag: ${webImage##*:}
configMapGenerator:
  - name: wordpress-config
    behavior: merge
    literals:
      - WP_HOME=${siteUrl}
      - WP_ADMIN_EMAIL=${adminEmail}
  - name: wordpress-s3
    behavior: merge
    literals:
      - static-version=${php_tag:0:16}
  - name: valkey-zones
    behavior: merge
    options:
      disableNameSuffixHash: true
    literals:
      - a=${ZONE_A:-none}
      - b=${ZONE_B:-none}
      - c=${ZONE_C:-none}
EOF

# Job pod templates are immutable; recreate them (each Job is idempotent).
kubectl -n wordpress delete job rustfs-setup static-sync wordpress-install valkey-reconcile-now --ignore-not-found >/dev/null
kubectl apply -k /opt/wpv/manifests/overlays/runtime >/dev/null

kubectl -n wordpress wait --for=condition=Ready mariadb/mariadb --timeout=20m
kubectl -n wordpress rollout status statefulset/rustfs --timeout=10m
kubectl -n wordpress wait --for=condition=complete job/rustfs-setup --timeout=10m
for s in a b c; do kubectl -n wordpress rollout status "statefulset/valkey-$s" --timeout=5m; done
# One run now; the CronJob repeats every minute, so a slow first run does not stop the apply.
kubectl -n wordpress create job valkey-reconcile-now --from=cronjob/valkey-reconcile >/dev/null 2>&1
kubectl -n wordpress wait --for=condition=complete job/valkey-reconcile-now --timeout=5m >/dev/null 2>&1 \
  || log "valkey-reconcile-now did not complete; the CronJob keeps trying"
kubectl -n wordpress logs job/valkey-reconcile-now 2>/dev/null | tail -1 || true
kubectl -n wordpress wait --for=condition=complete job/static-sync --timeout=10m
kubectl -n wordpress wait --for=condition=complete job/wordpress-install --timeout=15m
for s in a b c; do kubectl -n wordpress rollout status "deployment/wordpress-$s" --timeout=10m; done
log "applied: $siteUrl (zones a=$ZONE_A b=$ZONE_B c=$ZONE_C)"
