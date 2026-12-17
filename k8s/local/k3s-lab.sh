#!/usr/bin/env bash
# Local three-zone k3s cluster for testing the AWS manifests (k8s/overlays/local) before a deploy.
# Three privileged rancher/k3s server containers with embedded etcd, one per zone (az-a, az-b, az-c),
# on a private Docker network. Nothing is published on the host; use `kubectl port-forward` to look.
#
#   k8s/local/k3s-lab.sh up              start (or resume) the cluster
#   k8s/local/k3s-lab.sh import IMAGE..  load local images into every node
#   k8s/local/k3s-lab.sh kubectl ARGS    run kubectl on node a
#   k8s/local/k3s-lab.sh stop NODE       stop one node (a|b|c), to test a zone outage
#   k8s/local/k3s-lab.sh start NODE      start it again
#   k8s/local/k3s-lab.sh secrets         create the Kubernetes Secrets (values in .secrets/, generated once)
#   k8s/local/k3s-lab.sh apply           apply k8s/platform and k8s/overlays/local
#   k8s/local/k3s-lab.sh down            remove the cluster and its volumes
set -euo pipefail
cd "$(dirname "$0")"
command -v gum >/dev/null || { echo "gum is required" >&2; exit 1; }

K3S_IMAGE=rancher/k3s:v1.37.2-k3s1
NET=wpv-k3s-lab
NODES=(a b c)
ok()  { gum style --foreground 42 "✓ $*"; }
die() { gum style --foreground 196 "✗ $*"; exit 1; }

token() { # generated once, kept in a gitignored .env next to this script
  if [ ! -s .env ]; then umask 077; printf 'K3S_LAB_TOKEN=%s\n' "$(openssl rand -hex 24)" > .env; fi
  grep '^K3S_LAB_TOKEN=' .env | cut -d= -f2
}

up() {
  local t; t=$(token)
  # Pods can't reach Docker's embedded DNS (127.0.0.11), so CoreDNS forwards to the host's resolvers.
  grep '^nameserver' /etc/resolv.conf | grep -v '127\.' > .resolv.conf || true
  [ -s .resolv.conf ] || echo 'nameserver 1.1.1.1' > .resolv.conf
  docker network inspect "$NET" >/dev/null 2>&1 || docker network create "$NET" >/dev/null
  for n in "${NODES[@]}"; do
    if docker inspect "k3s-$n" >/dev/null 2>&1; then docker start "k3s-$n" >/dev/null; continue; fi
    local join=(--cluster-init); [ "$n" = a ] || join=(--server "https://k3s-a:6443")
    docker run -d --name "k3s-$n" --hostname "k3s-$n" --network "$NET" --privileged \
      --tmpfs /run --tmpfs /var/run -v "k3s-lab-$n:/var/lib/rancher/k3s" -v "k3s-lab-data-$n:/data" -v "$PWD/.resolv.conf:/etc/k3s-resolv.conf:ro" \
      -e K3S_TOKEN="$t" "$K3S_IMAGE" server "${join[@]}" \
      --node-name "k3s-$n" --node-label "topology.kubernetes.io/zone=az-$n" \
      --disable traefik --disable metrics-server --write-kubeconfig-mode 0600 \
      --resolv-conf /etc/k3s-resolv.conf --default-local-storage-path /data/local-path >/dev/null
    [ "$n" = a ] && gum spin --title "waiting for k3s-a" -- sh -c 'until docker exec k3s-a kubectl get --raw=/readyz >/dev/null 2>&1; do sleep 3; done'
  done
  gum spin --title "waiting for 3 Ready nodes" -- sh -c \
    'until [ "$(docker exec k3s-a kubectl get nodes --no-headers 2>/dev/null | grep -c " Ready")" = 3 ]; do sleep 3; done'
  docker exec k3s-a kubectl get nodes -L topology.kubernetes.io/zone
  ok "cluster up"
}

secrets() { # random values, generated once and kept in .secrets/ (gitignored)
  install -d -m 0700 .secrets
  for f in db-password db-root-password valkey-password salt-seed admin-password rustfs-root-secret \
           rustfs-writer-secret rustfs-reader-secret; do
    [ -s ".secrets/$f" ] || (umask 077; openssl rand -hex 32 | tr -d '\n' > ".secrets/$f")
  done
  for f in rustfs-root-access:wpvadmin rustfs-writer-access:wordpress-writer rustfs-reader-access:wordpress-reader db-username:wordpress; do
    [ -s ".secrets/${f%%:*}" ] || (umask 077; printf '%s' "${f#*:}" > ".secrets/${f%%:*}")
  done
  KUBECTL="docker exec -i k3s-a kubectl" bash ../scripts/apply-secrets.sh .secrets
}

apply() {
  tar -C .. -cf - base overlays platform | docker exec -i k3s-a sh -c 'rm -rf /tmp/k8s && mkdir -p /tmp/k8s && tar -C /tmp/k8s -xf -'
  docker exec k3s-a kubectl apply -f /tmp/k8s/platform/
  for s in a b c; do docker exec k3s-a kubectl label node "k3s-$s" "wpv/slot=$s" --overwrite >/dev/null; done
  docker exec k3s-a kubectl -n wordpress delete job wordpress-install static-sync rustfs-setup --ignore-not-found >/dev/null 2>&1 || true
  docker exec k3s-a kubectl apply -k /tmp/k8s/overlays/local
}

case "${1:-}" in
  up) up ;;
  secrets) secrets; ok "secrets applied" ;;
  apply) apply ;;
  import)
    shift
    for img in "$@"; do
      for n in "${NODES[@]}"; do
        docker save "$img" | docker exec -i "k3s-$n" ctr -n k8s.io images import - >/dev/null
      done
      ok "imported $img"
    done ;;
  kubectl) shift; docker exec -i k3s-a kubectl "$@" ;;
  stop)  docker stop "k3s-${2:?node a|b|c}" >/dev/null; ok "stopped k3s-$2" ;;
  start) docker start "k3s-${2:?node a|b|c}" >/dev/null; ok "started k3s-$2" ;;
  down)
    [ "${2:-}" = -y ] || gum confirm "Remove the local k3s lab and its volumes?" || exit 0
    for n in "${NODES[@]}"; do docker rm -f "k3s-$n" >/dev/null 2>&1 || true; docker volume rm "k3s-lab-$n" "k3s-lab-data-$n" >/dev/null 2>&1 || true; done
    docker network rm "$NET" >/dev/null 2>&1 || true
    ok "removed" ;;
  *) sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
