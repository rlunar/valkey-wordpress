#!/bin/bash
# Static bootstrap kept in user data (so script changes never replace the instance).
# Fetches the current node scripts from the S3 asset named in the SSM boot config, then runs
# k3s-host.sh for this node's zone slot. Runs on every boot (wpv-host.service) and on demand:
#   wpv-boot            # mount the data volume, install and join k3s
#   wpv-boot apply      # apply the manifests (wpv-apply)
#   wpv-boot az-bench   # run the AZ read benchmark Job
set -euo pipefail
. /etc/wpv.env   # NODE REGION BOOT_PARAM CONFIG_PARAM
cfg=""
for _ in $(seq 1 120); do
  cfg=$(aws ssm get-parameter --region "$REGION" --name "$BOOT_PARAM" --query Parameter.Value --output text 2>/dev/null) || cfg=""
  [ -n "$cfg" ] && [ "$cfg" != "pending" ] && break
  sleep 15
done
[ -n "$cfg" ] || { echo "wpv-boot: $BOOT_PARAM not available" >&2; exit 1; }
read -r bucket key < <(python3 -c 'import json,sys; c=json.loads(sys.argv[1]); print(c["scriptsBucket"], c["scriptsKey"])' "$cfg")
command -v unzip >/dev/null || dnf install -y unzip >/dev/null
tmp=$(mktemp -d)
aws s3 cp --region "$REGION" --only-show-errors "s3://$bucket/$key" "$tmp/scripts.zip"
install -d -m 0700 /usr/local/lib/wpv
unzip -oq "$tmp/scripts.zip" -d /usr/local/lib/wpv
rm -rf "$tmp"
exec bash /usr/local/lib/wpv/k3s-host.sh "$@"
