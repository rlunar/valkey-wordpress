#!/usr/bin/env bash
# Gate 1: everything that can be checked on this machine, without deploying anything.
#   plugin lint + static analysis + unit tests, shellcheck, CDK type-check + synth,
#   no lab secrets in the manifests asset, Kubernetes manifests render, both images build (ARM64).
# Runs every check, then exits 1 if any failed. Reads infra/.env for the synth context
# (KEY=VALUE lines are parsed, never sourced). Makes no AWS calls: CDK lookups come from the
# local cdk.context.json cache.
set -euo pipefail
root=$(git -C "$(dirname "$0")" rev-parse --show-toplevel)
cd "$root"
command -v gum >/dev/null || { echo "gum is required" >&2; exit 1; }
command -v docker >/dev/null && docker info >/dev/null 2>&1 || { gum style --foreground 196 "✗ Docker is not running"; exit 1; }

failed=()
ok()   { gum style --foreground 42 "✓ $*"; }
bad()  { gum style --foreground 196 "✗ $*"; failed+=("$1"); }
info() { gum style --foreground 245 "$*"; }
# check "name" cmd...: run with a spinner; on failure print the tail of the output.
check() {
  local name=$1 log; shift
  log=$(mktemp)
  if gum spin --title "$name" -- bash -c '"$@" >"$0" 2>&1' "$log" "$@"; then ok "$name"
  else bad "$name"; tail -n 40 "$log" | sed 's/^/    /'; fi
  rm -f "$log"
}
envval() { [ -f infra/.env ] && sed -n "s/^$1=//p" infra/.env | tail -n 1 | sed "s/^['\"]//; s/['\"]$//" || true; }

# ---------- plugin ----------
plugin=plugin/valkey-object-cache
if [ ! -d "$plugin/vendor" ]; then
  bad "plugin: $plugin/vendor is missing (composer install in the plugin repo)"
else
  docker image inspect wordpress-php:latest >/dev/null 2>&1 || check "build wordpress-php image (compose)" docker compose build php
  P() { docker run --rm --network none -u "$(id -u):$(id -g)" -v "$root/$plugin":/app -w /app --entrypoint php wordpress-php:latest "$@"; }
  export -f P; export root plugin   # check runs commands in a child bash (gum spin)
  check "plugin: phpcs" P vendor/bin/phpcs -q
  check "plugin: phpstan" P vendor/bin/phpstan analyse --memory-limit=1G --no-progress
  check "plugin: phpunit (unit)" P vendor/bin/phpunit --testsuite unit
fi

# ---------- shell scripts ----------
# SC2154: variables come from eval'd SSM/JSON config. SC3040: setup.sh runs in an ash that has pipefail.
mapfile -t scripts < <(git ls-files '*.sh'; ls .claude/skills/php-wordpress-deploy/scripts/*.sh)
check "shellcheck (${#scripts[@]} scripts)" docker run --rm --network none -v "$root":/mnt:ro -w /mnt \
  koalaman/shellcheck:stable -S warning -e SC2154,SC3040 "${scripts[@]}"

# ---------- CDK ----------
account=$(envval AWS_ACCOUNT_ID); region=$(envval AWS_REGION); cidrs=$(envval ALLOWED_CIDRS)
email=$(envval ADMIN_EMAIL); gens=$(envval NODE_GENERATIONS); ami=$(envval HOST_AMI)
if [ -z "$account" ] || [ -z "$cidrs" ]; then
  bad "cdk: infra/.env needs AWS_ACCOUNT_ID and ALLOWED_CIDRS (see infra/.env.example)"
else
  ctx=(-c "account=$account" -c "region=${region:-us-west-2}" -c "allowedCidrs=$cidrs" -c "adminEmail=${email:-admin@example.com}")
  [ -n "$gens" ] && ctx+=(-c "nodeGenerations=$gens")
  [ -n "$ami" ] && ctx+=(-c "hostAmi=$ami")
  out=$(mktemp -d "${TMPDIR:-/tmp}/wpv-synth.XXXXXX")
  check "cdk: tsc" bash -c 'cd infra && eval "$(mise env -s bash 2>/dev/null)"; npx --no-install tsc --noEmit'
  check "cdk: synth --strict (cdk-nag)" bash -c 'cd infra && eval "$(mise env -s bash 2>/dev/null)"; npx --no-install cdk synth --strict --quiet -o "$0" "${@}"' "$out" "${ctx[@]}"
  # The manifests asset (has base/ and overlays/) must not carry k8s/local secrets.
  leaks=0; found=0
  for d in "$out"/asset.*/; do
    [ -d "$d/base" ] && [ -d "$d/overlays" ] || continue
    found=1
    leaks=$(find "$d" \( -name '.env' -o -name '.env.*' -o -name '.secrets' -o -path '*/local/*' -name '.*' \) | wc -l)
  done
  if [ "$found" = 0 ]; then bad "cdk: manifests asset not found in synth output"
  elif [ "$leaks" -gt 0 ]; then bad "cdk: manifests asset contains $leaks secret files (check the Asset exclude)"
  else ok "cdk: manifests asset has no lab secrets"; fi
  rm -rf -- "$out"
fi

# ---------- Kubernetes manifests ----------
k3s_image=$(sed -n 's/^K3S_IMAGE=//p' k8s/local/k3s-lab.sh)
K() { docker run --rm --network none -v "$root/k8s":/k8s:ro --entrypoint /bin/kubectl "${k3s_image:-rancher/k3s:latest}" "$@"; }
export -f K; export root k3s_image
check "k8s: kustomize overlays/aws" K kustomize /k8s/overlays/aws
check "k8s: kustomize overlays/local" K kustomize /k8s/overlays/local

# ---------- images (what CDK builds and pushes on deploy) ----------
for target in php web; do
  check "image: docker/aws/Dockerfile --target $target (linux/arm64)" \
    docker build -q --platform linux/arm64 -f docker/aws/Dockerfile --target "$target" -t "wpv-local/$target:check" .
done

echo
if [ ${#failed[@]} -gt 0 ]; then
  gum style --foreground 196 --bold "Gate 1 failed: ${#failed[@]} check(s)"; printf '  - %s\n' "${failed[@]}"; exit 1
fi
gum style --foreground 42 --bold "Gate 1 passed: local build is good"
