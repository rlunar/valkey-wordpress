#!/bin/bash
# Node setup (run by wpv-boot with the current scripts from S3). Every node is a k3s server with
# embedded etcd; NODE (a, b or c) is the node's zone slot.
#   1. mount the data volume on /data (local-path volumes: Galera member, RustFS drive)
#   2. install the pinned, checksum-verified k3s and ECR credential provider
#   3. join a running peer, or start the cluster (node a, only when no peer answers)
#   wpv-boot tune: re-apply the tuning drop-in to a running node (restart k3s if it changed)
# Manifests are applied separately (wpv-apply, run by deploy.sh once all three nodes are up).
set -euo pipefail
. /etc/wpv.env   # NODE REGION BOOT_PARAM CONFIG_PARAM
cfg=$(aws ssm get-parameter --region "$REGION" --name "$BOOT_PARAM" --query Parameter.Value --output text)
eval "$(python3 - "$cfg" <<'PY'
import json, shlex, sys
for k, v in json.loads(sys.argv[1]).items():
    print(f"{k}={shlex.quote(str(v))}")
PY
)"   # scriptsBucket scriptsKey tokenSecretArn nodeIps k3sVersion k3sSha256 k3sInstallSha256 ecrcpVersion ecrcpSha256

log() { echo "wpv-host[$NODE]: $*"; }
imds() {
  local t; t=$(curl -sS -X PUT -H 'X-aws-ec2-metadata-token-ttl-seconds: 60' http://169.254.169.254/latest/api/token)
  curl -sS -H "X-aws-ec2-metadata-token: $t" "http://169.254.169.254/latest/meta-data/$1"
}
ZONE_ID=$(imds placement/availability-zone-id)
INSTANCE_ID=$(imds instance-id)
MY_IP=$(imds local-ipv4)

if [ "${1:-}" = "az-bench" ] || [ "${1:-}" = "apply" ]; then
  exec bash /usr/local/lib/wpv/wpv-apply.sh "$@"
fi

# Settings that may change after the first boot live in a drop-in (config.yaml is written once).
# Faster node failure detection: a lost node's pods leave Service endpoints after ~20 s instead
# of ~50 s. The kubelet renews its lease every 10 s, so one missed renewal is tolerated.
write_tuning() { # prints "changed" when the drop-in changed
  local f=/etc/rancher/k3s/config.yaml.d/50-wpv-tuning.yaml new
  new=$(printf '%s\n' \
    '# Written by k3s-host.sh (wpv-boot tune).' \
    'kube-controller-manager-arg:' \
    '  - node-monitor-grace-period=20s' \
    '  - node-monitor-period=2s')
  install -d -m 0700 /etc/rancher/k3s/config.yaml.d
  if [ "$(cat "$f" 2>/dev/null)" != "$new" ]; then
    (umask 077; printf '%s\n' "$new" > "$f"); echo changed
  fi
}

# `wpv-boot tune`: apply the drop-in to a running node, restarting k3s only if it changed.
# k3s restarts keep containers running (KillMode=process). deploy.sh runs this one node at a time.
if [ "${1:-}" = "tune" ]; then
  if [ "$(write_tuning)" = changed ] && systemctl is-active -q k3s; then
    log "tuning changed; restarting k3s"
    systemctl restart k3s
    for _ in $(seq 1 60); do
      /usr/local/bin/k3s kubectl get node "wpv-$NODE-${INSTANCE_ID: -6}" 2>/dev/null | grep -q ' Ready' && break
      sleep 5
    done
  fi
  log "tuning: $(tr '\n' ' ' < /etc/rancher/k3s/config.yaml.d/50-wpv-tuning.yaml | sed 's/# Written[^:]*)\. //')"
  exit 0
fi

# ---- 1. data volume -> /data ----
root_disk=$(lsblk -no PKNAME "$(findmnt -no SOURCE /)")
data_disk=""
for _ in $(seq 1 60); do
  data_disk=$(lsblk -dn -o NAME,TYPE | awk -v r="$root_disk" '$2 == "disk" && $1 != r {print $1; exit}')
  [ -n "$data_disk" ] && break; sleep 5
done
[ -n "$data_disk" ] || { log "data volume not attached"; exit 1; }
dev=/dev/$data_disk
blkid "$dev" >/dev/null 2>&1 || mkfs.xfs -q "$dev"
mkdir -p /data
uuid=$(blkid -s UUID -o value "$dev")
grep -q "$uuid" /etc/fstab || echo "UUID=$uuid /data xfs defaults,nofail 0 2" >> /etc/fstab
mountpoint -q /data || mount /data
install -d -m 0711 /data/local-path

# ---- 2. k3s ----
if [ ! -x /usr/local/bin/k3s ] || ! /usr/local/bin/k3s --version | grep -q "$k3sVersion"; then
  tmp=$(mktemp -d)
  curl -fsSL -o "$tmp/k3s" "https://github.com/k3s-io/k3s/releases/download/${k3sVersion//+/%2B}/k3s-arm64"
  echo "$k3sSha256  $tmp/k3s" | sha256sum -c -
  curl -fsSL -o "$tmp/install.sh" "https://raw.githubusercontent.com/k3s-io/k3s/${k3sVersion//+/%2B}/install.sh"
  echo "$k3sInstallSha256  $tmp/install.sh" | sha256sum -c -
  install -m 0755 "$tmp/k3s" /usr/local/bin/k3s

  # Kubelet pulls private images from ECR with the instance role (no stored registry password).
  install -d /usr/local/lib/k8s-credential-providers
  curl -fsSL -o "$tmp/ecr" "https://artifacts.k8s.io/binaries/cloud-provider-aws/${ecrcpVersion}/linux/arm64/ecr-credential-provider-linux-arm64"
  echo "$ecrcpSha256  $tmp/ecr" | sha256sum -c -
  install -m 0755 "$tmp/ecr" /usr/local/lib/k8s-credential-providers/ecr-credential-provider
  INSTALL_K3S_SKIP_DOWNLOAD=true INSTALL_K3S_SKIP_SELINUX_RPM=true INSTALL_K3S_SKIP_START=true \
    INSTALL_K3S_VERSION="$k3sVersion" INSTALL_K3S_EXEC=server sh "$tmp/install.sh"
  rm -rf "$tmp"
fi

# ---- 3. cluster membership (decided once; config.yaml stays after the first boot) ----
if [ ! -s /etc/rancher/k3s/config.yaml ]; then
  install -d -m 0700 /etc/rancher/k3s
  cat > /etc/rancher/k3s/ecr-credential-provider.yaml <<'EOF'
apiVersion: kubelet.config.k8s.io/v1
kind: CredentialProviderConfig
providers:
  - name: ecr-credential-provider
    matchImages: ["*.dkr.ecr.*.amazonaws.com"]
    defaultCacheDuration: 12h
    apiVersion: credentialprovider.kubelet.k8s.io/v1
EOF
  # A peer that already runs k3s answers /cacerts without credentials.
  IFS=, read -ra ips <<<"$nodeIps"
  join=""
  for _ in $(seq 1 60); do
    for ip in "${ips[@]}"; do
      [ "$ip" = "$MY_IP" ] && continue
      if curl -sk --max-time 3 "https://$ip:6443/cacerts" | grep -q 'BEGIN CERTIFICATE'; then join=$ip; break 2; fi
    done
    [ "$NODE" = a ] && break   # node a starts the cluster when nobody else runs yet
    sleep 10
  done
  [ -n "$join" ] || [ "$NODE" = a ] || { log "no peer answers on 6443"; exit 1; }

  token=$(aws secretsmanager get-secret-value --region "$REGION" --secret-id "$tokenSecretArn" --query SecretString --output text)
  umask 077
  {
    echo "token: \"$token\""
    if [ -n "$join" ]; then echo "server: https://$join:6443"; else echo "cluster-init: true"; fi
    # Unique per instance: a replacement registers as a new node, and wpv-apply removes the old one
    # (k3s then drops its etcd member).
    echo "node-name: wpv-$NODE-${INSTANCE_ID: -6}"
    echo "node-ip: $MY_IP"
    echo "node-label:"
    echo "  - topology.kubernetes.io/zone=$ZONE_ID"
    echo "  - wpv/slot=$NODE"
    echo "tls-san:"
    for ip in "${ips[@]}"; do echo "  - $ip"; done
    echo "flannel-backend: wireguard-native   # pod traffic between zones is encrypted"
    echo "secrets-encryption: true"
    echo 'write-kubeconfig-mode: "0600"'
    echo "default-local-storage-path: /data/local-path"
    echo "disable:"
    echo "  - traefik          # OpenResty in the WordPress pods is the web server; ServiceLB exposes 8080"
    echo "  - metrics-server"
    echo "kubelet-arg:"
    echo "  - image-credential-provider-bin-dir=/usr/local/lib/k8s-credential-providers"
    echo "  - image-credential-provider-config=/etc/rancher/k3s/ecr-credential-provider.yaml"
  } > /etc/rancher/k3s/config.yaml
  log "k3s config written ($([ -n "$join" ] && echo "joins $join" || echo "starts the cluster"))"
fi

write_tuning >/dev/null
systemctl enable --now k3s
for _ in $(seq 1 90); do
  /usr/local/bin/k3s kubectl get node "wpv-$NODE-${INSTANCE_ID: -6}" 2>/dev/null | grep -q ' Ready' && break
  sleep 5
done
log "k3s $(/usr/local/bin/k3s --version | head -1) ready in $ZONE_ID"
