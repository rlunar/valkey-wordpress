#!/usr/bin/env bash
# Gate 2: deploy the CDK app (both stacks) to AWS Emulator on this machine.
#   emulator-deploy.sh [port]    (default 9297)
# Starts a fresh emulator on 127.0.0.1 with telemetry off, points the AWS CLI and the CDK CLI at it
# with this run's credentials only (real AWS credentials are unset), bootstraps us-east-1 and the
# app Region, deploys --all, prints both stack statuses, then stops the emulator (all state is gone).
# One emulator serves both Regions: it does not separate resources by Region, which is what lets
# the cross-Region reference (WAF ARN, us-east-1 -> app Region) resolve.
# Exit codes: 0 deployed, 1 failed, 3 emulator not installed (install needs sudo: ask first).
set -euo pipefail
root=$(git -C "$(dirname "$0")" rev-parse --show-toplevel)
cd "$root/infra"
command -v gum >/dev/null || { echo "gum is required" >&2; exit 1; }
ok()   { gum style --foreground 42 "✓ $*"; }
die()  { gum style --foreground 196 "✗ $*"; exit 1; }
info() { gum style --foreground 245 "$*"; }

emu=$(command -v aws-emulator || true)
[ -z "$emu" ] && [ -x /opt/aws-emulator/bin/aws-emulator ] && emu=/opt/aws-emulator/bin/aws-emulator
[ -n "$emu" ] || { gum style --foreground 214 "! aws-emulator is not installed (Linux: the LTS/latest RPM or DEB, needs sudo)"; exit 3; }
info "$("$emu" -v 2>&1 | tr '\n' ' ')"

port=${1:-9297}
dir=$HOME/.aws/emulator
if (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null; then die "port $port is in use: pass another port"; fi
mkdir -p "$dir"
nohup "$emu" -p "$port" -t off > "$dir/$port.log" 2>&1 &
pid=$!
ctxfile=cdk.context.json; ctxbak=$(mktemp)
[ -f "$ctxfile" ] && cp -p "$ctxfile" "$ctxbak"
out=$(mktemp -d "${TMPDIR:-/tmp}/wpv-emu-synth.XXXXXX")
cleanup() {
  kill "$pid" 2>/dev/null || true
  # Emulator lookups (account 000000000000) must not end up in the real context cache.
  if [ -s "$ctxbak" ]; then cp -p "$ctxbak" "$ctxfile"; else rm -f "$ctxfile"; fi
  rm -f "$ctxbak"; rm -rf -- "$out"
}
trap cleanup EXIT
info "AWS Emulator started on 127.0.0.1:$port (pid $pid, telemetry off; state is in memory and goes away when it stops)"

for _ in $(seq 30); do
  curl -sf --cacert "$dir/$port/ca.pem" "https://127.0.0.1:$port/__admin/health" >/dev/null 2>&1 && break
  kill -0 "$pid" 2>/dev/null || { tail -n 20 "$dir/$port.log"; die "emulator exited"; }
  sleep 1
done
curl -sf --cacert "$dir/$port/ca.pem" "https://127.0.0.1:$port/__admin/health" >/dev/null || die "emulator not healthy"

envfile=$dir/$port.env
cat > "$envfile" <<ENV
export AWS_ENDPOINT_URL=https://127.0.0.1:$port
export AWS_SHARED_CREDENTIALS_FILE=$dir/$port/emulator_credentials
export AWS_CONFIG_FILE=$dir/$port/config
export AWS_EC2_METADATA_DISABLED=true
export AWS_REGION=us-east-1
export AWS_DEFAULT_REGION=us-east-1
unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_PROFILE AWS_DEFAULT_PROFILE \\
  AWS_WEB_IDENTITY_TOKEN_FILE AWS_ROLE_ARN AWS_ROLE_SESSION_NAME AWS_CONTAINER_CREDENTIALS_RELATIVE_URI \\
  AWS_CONTAINER_CREDENTIALS_FULL_URI AWS_CONTAINER_AUTHORIZATION_TOKEN
export AWS_CA_BUNDLE=$dir/$port/ca.pem
export NODE_EXTRA_CA_CERTS=$dir/$port/ca.pem
export AWS_PAGER=""
ENV
chmod 600 "$envfile"
# shellcheck disable=SC1090
. "$envfile"

acct=$(aws sts get-caller-identity --query Account --output text) || die "sts get-caller-identity failed against the emulator"
[ "$acct" = 000000000000 ] || die "requests reach account $acct, not the emulator: stopping before any other call"
ok "AWS CLI and CDK point at the emulator (account 000000000000)"

eval "$(mise env -s bash 2>/dev/null)" || true
region=$(sed -n 's/^AWS_REGION=//p' .env 2>/dev/null | tail -n 1); region=${region:-us-west-2}
ctx=(-c account=000000000000 -c "region=$region" -c allowedCidrs=203.0.113.10/32 -c adminEmail=admin@example.com
     -c terminationProtection=false -c hostAmi=ami-0123456789abcdef0)

log=$dir/$port.cdk.log; : > "$log"
run() { # run "title" cmd...: output to the log; on failure show its tail and stop
  local title=$1; shift
  if gum spin --title "$title" -- bash -c '"$@" >>"$0" 2>&1' "$log" "$@"; then ok "$title"
  else tail -n 40 "$log" | sed 's/^/    /'; die "$title failed (full log: $log)"; fi
}
for r in us-east-1 "$region"; do
  run "cdk bootstrap aws://000000000000/$r" npx --no-install cdk bootstrap "aws://000000000000/$r" "${ctx[@]}" -o "$out"
done
run "cdk deploy --all (edge + app)" npx --no-install cdk deploy --all --require-approval never --progress events -o "$out" "${ctx[@]}"

for s in WordPressValkeyEdge:us-east-1 "WordPressValkey:$region"; do
  st=$(aws cloudformation describe-stacks --region "${s#*:}" --stack-name "${s%%:*}" --query 'Stacks[0].StackStatus' --output text 2>&1 || true)
  info "${s%%:*}: $st"
  [[ $st == CREATE_COMPLETE || $st == UPDATE_COMPLETE ]] || die "${s%%:*} is $st"
done
gum style --foreground 42 --bold "Gate 2 passed: both stacks deployed on AWS Emulator"
