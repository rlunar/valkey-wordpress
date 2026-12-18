#!/usr/bin/env bash
# Deploy the WordPress + Valkey CDK app with the credentials of an AWS CLI profile.
#
#   ./deploy.sh            # diff, confirm, deploy
#   ./deploy.sh -y         # diff and deploy without asking (-y / --yes answers every confirmation)
#   ./deploy.sh diff       # show changes only
#   ./deploy.sh outputs    # print stack outputs
#   ./deploy.sh password   # print the WordPress admin password
#   ./deploy.sh check      # verify the HTTP/HTTPS gates from this machine
#   ./deploy.sh apply      # wait for the three nodes, then re-apply secrets and manifests (from node a)
#   ./deploy.sh az-bench   # GET latency from zone slot b: shard primaries vs same-zone Valkey nodes
#   ./deploy.sh kubectl get pods -A   # run kubectl on node a (via SSM Run Command)
#   ./deploy.sh shell [b|c]  # interactive shell on node a (or b, c); Session Manager plugin required
#   ./deploy.sh headlamp [b|c] [--admin]  # Headlamp over an SSM port-forward, 1-hour token (read-only unless --admin)
#   ./deploy.sh valkey-admin [b|c]  # Valkey Admin GUI on 127.0.0.1:8081 (kubectl + SSM port-forward, 1 hour)
#   ./deploy.sh replace c  # replace one node with a new instance, then rebuild its share from the peers
#
# Settings are read from infra/.env (see .env.example) and prompted for when missing.
set -euo pipefail
cd "$(dirname "$0")"

APP_STACK=WordPressValkey
EDGE_STACK=WordPressValkeyEdge

usage() { sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

# -y / --yes may come before or after the command. Arguments after "kubectl" pass through untouched.
YES=false
HEADLAMP_ADMIN=false
while [ $# -gt 0 ]; do
  case $1 in
    -y|--yes) YES=true; shift ;;
    -h|--help) usage ;;
    -*) echo "unknown option: $1" >&2; usage 1 ;;
    *) break ;;
  esac
done
CMD=${1:-deploy}
[ $# -gt 0 ] && shift
if [ "$CMD" != kubectl ]; then
  rest=()
  for a in "$@"; do
    case $a in
      -y|--yes) YES=true ;;
      -h|--help) usage ;;
      a|b|c) [[ $CMD == shell || $CMD == replace || $CMD == headlamp || $CMD == valkey-admin ]] && rest+=("$a") || { echo "unexpected argument for $CMD: $a" >&2; usage 1; } ;;
      --admin) [[ $CMD == headlamp ]] && HEADLAMP_ADMIN=true || { echo "--admin only applies to headlamp" >&2; usage 1; } ;;
      *) echo "unexpected argument for $CMD: $a" >&2; usage 1 ;;
    esac
  done
  set -- "${rest[@]}"
fi

die()  { gum style --foreground 196 "✗ $*"; exit 1; }
ok()   { gum style --foreground 42 "✓ $*"; }
info() { gum style --foreground 245 "$*"; }
confirm() { # confirm "question": yes without asking when -y / --yes was given
  if $YES; then info "$1 yes (--yes)"; else gum confirm "$1"; fi
}

command -v gum >/dev/null || { echo "gum is required: brew install gum" >&2; exit 1; }
for bin in aws docker curl; do command -v "$bin" >/dev/null || die "$bin is not on PATH"; done
# headlamp and valkey-admin run where the browser runs (usually a laptop): no Docker or Node needed there.
if [ "$CMD" != headlamp ] && [ "$CMD" != valkey-admin ]; then
docker info >/dev/null 2>&1 || die "Docker is not running (images are built locally during deploy)"

# Node 20+ for the CDK CLI (mise.toml pins node 24 in this folder).
if command -v mise >/dev/null; then eval "$(mise env -s bash)"; fi
node_major=$(node -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0)
[ "$node_major" -ge 20 ] || die "Node 20+ required (found $(node -v 2>/dev/null || echo none)); run: mise install"
fi

# ---------- settings ----------
[ -f .env ] && { set -a; . ./.env; set +a; }
ask() { # ask VAR "prompt" "default"
  local var=$1 prompt=$2 def=${3:-}
  if [ -z "${!var:-}" ]; then
    printf -v "$var" '%s' "$(gum input --header "$prompt" --value "$def" --placeholder "$def")"
  fi
  [ -n "${!var}" ] || die "$var is required"
}
ask AWS_ACCOUNT_ID "AWS account ID" ""
[[ $AWS_ACCOUNT_ID =~ ^[0-9]{12}$ ]] || die "AWS_ACCOUNT_ID must be 12 digits"
ask AWS_REGION "App region (WAF is always us-east-1)" "us-west-2"
ask AWS_PROFILE "AWS CLI profile name for these credentials" "wordpress-valkey"
ask ADMIN_EMAIL "WordPress admin email" "you@example.com"
if [ -z "${ALLOWED_CIDRS:-}" ]; then
  info "Only these IPv4 CIDRs get through WAF. Use the IP of the machine you browse from"
  info "(open https://checkip.amazonaws.com on your laptop). This host is $(curl -fsS https://checkip.amazonaws.com || echo unknown)."
  ask ALLOWED_CIDRS "Allowed CIDRs, comma-separated (e.g. 203.0.113.10/32)" ""
fi
IFS=',' read -ra cidrs <<<"${ALLOWED_CIDRS// /}"
normalized=()
for c in "${cidrs[@]}"; do
  if [[ $c == *:* ]]; then
    # IPv6: a bare address becomes its /64 (privacy addresses rotate inside the /64).
    if [[ $c != */* ]]; then
      c=$(python3 -c 'import ipaddress,sys; print(ipaddress.ip_network(sys.argv[1]+"/64", strict=False))' "$c") || die "Not an IPv6 address: $c"
    fi
    python3 -c 'import ipaddress,sys; ipaddress.IPv6Network(sys.argv[1], strict=True)' "$c" 2>/dev/null || die "Not an IPv6 CIDR (host bits must be zero): $c"
    [[ $c == ::/0 ]] && die "::/0 is not an allow list"
  else
    [[ $c == */* ]] || c="$c/32"   # a bare IPv4 address means that single address
    [[ $c =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/([0-9]|[12][0-9]|3[0-2])$ ]] || die "Not an IPv4 address or CIDR: $c"
    [[ $c == 0.0.0.0/0 ]] && die "0.0.0.0/0 is not an allow list; set public=true in cdk context deliberately instead"
  fi
  normalized+=("$c")
done
ALLOWED_CIDRS=$(IFS=','; echo "${normalized[*]}")
ok "WAF allow list: $ALLOWED_CIDRS"

if [ ! -f .env ] && confirm "Save these settings to infra/.env?"; then
  umask 077
  cat > .env <<EOF
AWS_ACCOUNT_ID=$AWS_ACCOUNT_ID
AWS_REGION=$AWS_REGION
AWS_PROFILE=$AWS_PROFILE
ADMIN_EMAIL=$ADMIN_EMAIL
ALLOWED_CIDRS=$ALLOWED_CIDRS
EOF
  ok "Saved infra/.env"
fi

# ---------- credentials ----------
# Use the profile as is when it already holds credentials for this account. Otherwise run
# AWS_CREDENTIALS_CMD from infra/.env (optional, e.g. a command that refreshes the profile),
# or ask for `aws sso login` / `aws configure --profile`.
current=$(AWS_PROFILE=$AWS_PROFILE aws sts get-caller-identity --query Account --output text 2>/dev/null || true)
if [ "$current" = "$AWS_ACCOUNT_ID" ]; then
  info "Profile $AWS_PROFILE already has credentials for $AWS_ACCOUNT_ID"
elif [ -n "${AWS_CREDENTIALS_CMD:-}" ]; then
  gum spin --title "Refreshing credentials for profile $AWS_PROFILE (AWS_CREDENTIALS_CMD)" -- \
    bash -c "$AWS_CREDENTIALS_CMD" || die "AWS_CREDENTIALS_CMD failed"
else
  die "Profile $AWS_PROFILE has no credentials for $AWS_ACCOUNT_ID: run aws sso login --profile $AWS_PROFILE (or aws configure), or set AWS_CREDENTIALS_CMD in infra/.env"
fi
export AWS_PROFILE AWS_REGION CDK_DEFAULT_ACCOUNT=$AWS_ACCOUNT_ID CDK_DEFAULT_REGION=$AWS_REGION
caller=$(aws sts get-caller-identity --query Arn --output text) || die "credentials do not work"
[[ $caller == *":$AWS_ACCOUNT_ID:"* ]] || die "credentials are for a different account: $caller"
ok "Using $caller"

# Node generations (infra/.env NODE_GENERATIONS, e.g. "c:1"): bumping one replaces that node.
NODE_GENERATIONS=${NODE_GENERATIONS:-}
if [ "$CMD" = replace ]; then
  slot=${1:-}; [[ $slot =~ ^[abc]$ ]] || die "replace takes a, b or c"
  current=$(tr ',' '\n' <<<"$NODE_GENERATIONS" | sed -n "s/^$slot://p" || true)
  next=$(( ${current:-0} + 1 ))
  NODE_GENERATIONS=$(tr ',' '\n' <<<"$NODE_GENERATIONS" | { grep -v -e "^$slot:" -e '^$' || true; } | { cat; echo "$slot:$next"; } | sort | paste -sd, -)
  info "Node $slot: generation ${current:-0} -> $next. CloudFormation creates the new instance, then deletes the old one;"
  info "the apply removes the old Kubernetes node and its local volumes, and the peers rebuild its Galera member, RustFS drive and Valkey nodes."
  confirm "Replace node $slot in account $AWS_ACCOUNT_ID?" || die "cancelled"
  [ -f .env ] || : > .env
  if grep -q '^NODE_GENERATIONS=' .env; then sed -i "s/^NODE_GENERATIONS=.*/NODE_GENERATIONS=$NODE_GENERATIONS/" .env
  else echo "NODE_GENERATIONS=$NODE_GENERATIONS" >> .env; fi
  ok "infra/.env: NODE_GENERATIONS=$NODE_GENERATIONS"
  CMD=deploy; YES=true   # already confirmed
fi
CTX=(-c "account=$AWS_ACCOUNT_ID" -c "region=$AWS_REGION" -c "allowedCidrs=$ALLOWED_CIDRS" -c "adminEmail=$ADMIN_EMAIL")
[ -n "$NODE_GENERATIONS" ] && CTX+=(-c "nodeGenerations=$NODE_GENERATIONS")
cdk() { npx --no-install cdk "$@"; }
output() { aws cloudformation describe-stacks --region "$AWS_REGION" --stack-name "$APP_STACK" --query "Stacks[0].Outputs[?OutputKey=='$1'].OutputValue" --output text; }

# Pin the node AMI so a new Amazon Linux release never replaces all three nodes on a routine deploy
# (they keep fixed private IPs, so a simultaneous replacement fails and rolls back).
# HOST_AMI in infra/.env wins; otherwise keep the AMI node a runs now; first deploy: latest AL2023.
if [[ $CMD == deploy || $CMD == diff ]]; then
  if [ -z "${HOST_AMI:-}" ]; then
    node_a=$(output NodeAId 2>/dev/null || true)
    if [ -n "$node_a" ] && [ "$node_a" != None ]; then
      HOST_AMI=$(aws ec2 describe-instances --region "$AWS_REGION" --instance-ids "$node_a" \
        --query 'Reservations[0].Instances[0].ImageId' --output text) || die "could not read the AMI of node a ($node_a)"
    fi
  fi
  if [ -n "${HOST_AMI:-}" ]; then CTX+=(-c "hostAmi=$HOST_AMI"); info "Node AMI pinned: $HOST_AMI"; fi
fi

# Run a shell command on a k3s node with SSM Run Command and print its output.
#   run_on_host "cmd" [NodeAId|NodeBId|NodeCId]   (default: node a)
run_on_host() {
  local host_id cmd_id status target=${2:-NodeAId}
  host_id=$(output "$target")
  [ -n "$host_id" ] && [ "$host_id" != "None" ] || die "no $target output; deploy first"
  cmd_id=$(aws ssm send-command --region "$AWS_REGION" --instance-ids "$host_id" \
    --document-name AWS-RunShellScript --timeout-seconds 3600 \
    --parameters "$(python3 -c 'import json,sys; print(json.dumps({"commands": [sys.argv[1]], "executionTimeout": ["3600"]}))' "$1")" \
    --query Command.CommandId --output text) || die "send-command failed (is the SSM agent online?)"
  status=InProgress
  while [[ $status == InProgress || $status == Pending || $status == Delayed ]]; do
    sleep 10
    status=$(aws ssm get-command-invocation --region "$AWS_REGION" --command-id "$cmd_id" --instance-id "$host_id" \
      --query Status --output text 2>/dev/null || echo Pending)
  done
  aws ssm get-command-invocation --region "$AWS_REGION" --command-id "$cmd_id" --instance-id "$host_id" \
    --query '[StandardOutputContent,StandardErrorContent]' --output text | tail -n 60
  [[ $status == Success ]] || die "command on host finished with status $status"
}
# Wait for the boot service (k3s install and join). A failed boot is retried once (for example when
# node a was still starting while b or c looked for a peer).
WAIT_ON_HOST='if systemctl is-failed -q wpv-host; then echo "wpv-host failed earlier; retrying"; systemctl reset-failed wpv-host; systemctl start --no-block wpv-host; sleep 5; fi; until systemctl is-active -q wpv-host; do if systemctl is-failed -q wpv-host; then journalctl -u wpv-host --no-pager | tail -n 60; exit 1; fi; sleep 10; done'
# Wait for all three nodes to join (each boots on its own), then apply from node a.
apply_all() {
  local n
  for n in A B C; do
    run_on_host "$WAIT_ON_HOST" "Node${n}Id"
    ok "Node ${n,,} ready"
  done
  # k3s settings that changed since the first boot, one node at a time (etcd keeps quorum).
  for n in A B C; do
    run_on_host "/usr/local/sbin/wpv-boot tune" "Node${n}Id"
  done
  run_on_host "/usr/local/sbin/wpv-boot apply"
  ok "Manifests and secrets applied"
}

[ -d node_modules ] || gum spin --title "npm ci" -- npm ci

case "$CMD" in
  diff)
    cdk diff --all "${CTX[@]}"
    ;;
  outputs)
    aws cloudformation describe-stacks --region "$AWS_REGION" --stack-name "$APP_STACK" \
      --query 'Stacks[0].Outputs[].[OutputKey,OutputValue]' --output text | gum table --separator $'\t' --columns Output,Value --print
    ;;
  password)
    aws secretsmanager get-secret-value --region "$AWS_REGION" --secret-id "$(output AdminPasswordSecret)" --query SecretString --output text
    ;;
  apply)
    apply_all
    ok "Applied"
    ;;
  az-bench)
    run_on_host "/usr/local/sbin/wpv-boot az-bench"
    ;;
  kubectl)
    args=$(printf '%q ' "$@")
    run_on_host "/usr/local/bin/k3s kubectl $args"
    ;;
  shell)
    command -v session-manager-plugin >/dev/null || die "install the AWS Session Manager plugin first"
    node=$(printf '%s' "${1:-a}" | tr '[:lower:]' '[:upper:]')
    [[ $node =~ ^[ABC]$ ]] || die "shell takes a, b or c"
    aws ssm start-session --region "$AWS_REGION" --target "$(output "Node${node}Id")"
    ;;
  headlamp)
    # Headlamp on this machine -> 127.0.0.1:$HEADLAMP_PORT -> SSM port-forward -> node's API server (6443).
    # Credential: a 1-hour ServiceAccount token (read-only "view" unless --admin), never the node's admin cert.
    # The token passes through SSM Run Command output, which the account keeps; it expires after an hour.
    command -v session-manager-plugin >/dev/null || die "install the AWS Session Manager plugin first"
    node=$(printf '%s' "${1:-a}" | tr '[:lower:]' '[:upper:]')
    [[ $node =~ ^[ABC]$ ]] || die "headlamp takes a, b or c"
    role="view"; $HEADLAMP_ADMIN && role="admin"
    port=${HEADLAMP_PORT:-16443}
    if $HEADLAMP_ADMIN; then confirm "Open a cluster-admin Headlamp session (full control for 1 hour)?" || die "cancelled"; fi
    rbac=$(cat ../k8s/platform/headlamp-rbac.yaml)
    creds=$(run_on_host "set -e
/usr/local/bin/k3s kubectl apply -f - >/dev/null <<'RBAC'
$rbac
RBAC
echo \"WPV_CA=\$(base64 -w0 /var/lib/rancher/k3s/server/tls/server-ca.crt)\"
echo \"WPV_TOKEN=\$(/usr/local/bin/k3s kubectl -n kube-system create token headlamp-$role --duration=1h)\"" "Node${node}Id")
    ca=$(sed -n 's/^WPV_CA=//p' <<<"$creds" | tr -d '[:space:]')
    token=$(sed -n 's/^WPV_TOKEN=//p' <<<"$creds" | tr -d '[:space:]')
    unset creds
    [ -n "$ca" ] && [ -n "$token" ] || die "could not get a token from node $node"

    kubeconfig=$(umask 077; mktemp "${TMPDIR:-/tmp}/wpv-headlamp.XXXXXX")
    pf_pid=""
    cleanup() { [ -n "$pf_pid" ] && kill "$pf_pid" 2>/dev/null; rm -f "$kubeconfig"; }
    trap cleanup EXIT INT TERM
    cat > "$kubeconfig" <<KUBECONFIG
apiVersion: v1
kind: Config
clusters:
  - name: wpv
    cluster:
      server: https://127.0.0.1:$port
      certificate-authority-data: $ca
users:
  - name: headlamp-$role
    user:
      token: $token
contexts:
  - name: wpv-$role
    context: {cluster: wpv, user: headlamp-$role}
current-context: wpv-$role
KUBECONFIG
    unset token

    aws ssm start-session --region "$AWS_REGION" --target "$(output "Node${node}Id")" \
      --document-name AWS-StartPortForwardingSession \
      --parameters "{\"portNumber\":[\"6443\"],\"localPortNumber\":[\"$port\"]}" >/dev/null &
    pf_pid=$!
    cafile=$(umask 077; mktemp "${TMPDIR:-/tmp}/wpv-ca.XXXXXX"); base64 -d <<<"$ca" > "$cafile"
    gum spin --title "Opening the SSM port-forward to node $node on 127.0.0.1:$port" -- \
      bash -c 'for i in $(seq 30); do curl -s -o /dev/null --max-time 2 --cacert "$1" "https://127.0.0.1:$2/livez" && exit 0; sleep 1; done; exit 1' _ "$cafile" "$port" \
      || { rm -f "$cafile"; die "port-forward did not come up"; }
    rm -f "$cafile"
    ok "API server reachable on 127.0.0.1:$port ($role token, valid 1 hour)"

    app=""
    for c in headlamp /Applications/Headlamp.app/Contents/MacOS/Headlamp "$HOME/Applications/Headlamp.app/Contents/MacOS/Headlamp"; do
      if command -v "$c" >/dev/null 2>&1 || [ -x "$c" ]; then app=$c; break; fi
    done
    if [ -n "$app" ]; then
      KUBECONFIG=$kubeconfig "$app" >/dev/null 2>&1 &
      info "Started Headlamp with context wpv-$role."
    else
      info "Headlamp not found (https://headlamp.dev). Start it with KUBECONFIG=$kubeconfig, or load that file in Headlamp."
    fi
    info "Ctrl-C closes the tunnel and deletes the kubeconfig."
    wait "$pf_pid" || true
    ;;
  valkey-admin)
    # Browser -> 127.0.0.1:$VALKEY_ADMIN_PORT -> SSM port-forward -> node 127.0.0.1:18081
    #   -> kubectl port-forward (a 1-hour systemd unit on the node) -> pod loopback :8080.
    # The pod has no Service or listener on its network; Valkey Admin has no login of its own.
    command -v session-manager-plugin >/dev/null || die "install the AWS Session Manager plugin first"
    node=$(printf '%s' "${1:-a}" | tr '[:lower:]' '[:upper:]')
    [[ $node =~ ^[ABC]$ ]] || die "valkey-admin takes a, b or c"
    port=${VALKEY_ADMIN_PORT:-8081}
    run_on_host "set -e
/usr/local/bin/k3s kubectl -n wordpress rollout status deploy/valkey-admin --timeout=180s
systemctl stop wpv-valkey-admin-pf 2>/dev/null || true
systemd-run --quiet --unit=wpv-valkey-admin-pf --collect -p RuntimeMaxSec=3600 \
  /usr/local/bin/k3s kubectl -n wordpress port-forward --address 127.0.0.1 deploy/valkey-admin 18081:8080
for i in \$(seq 30); do curl -s -o /dev/null http://127.0.0.1:18081/ && exit 0; sleep 1; done
journalctl -u wpv-valkey-admin-pf --no-pager | tail -n 20; exit 1" "Node${node}Id" >/dev/null
    pf_pid=""
    cleanup() {
      [ -n "$pf_pid" ] && kill "$pf_pid" 2>/dev/null
      run_on_host "systemctl stop wpv-valkey-admin-pf 2>/dev/null || true" "Node${node}Id" >/dev/null 2>&1 || true
    }
    trap cleanup EXIT INT TERM
    aws ssm start-session --region "$AWS_REGION" --target "$(output "Node${node}Id")" \
      --document-name AWS-StartPortForwardingSession \
      --parameters "{\"portNumber\":[\"18081\"],\"localPortNumber\":[\"$port\"]}" >/dev/null &
    pf_pid=$!
    gum spin --title "Opening the SSM port-forward to node $node on 127.0.0.1:$port" -- \
      bash -c 'for i in $(seq 30); do curl -s -o /dev/null --max-time 2 "http://127.0.0.1:$1/" && exit 0; sleep 1; done; exit 1' _ "$port" \
      || die "port-forward did not come up"
    ok "Valkey Admin: http://127.0.0.1:$port (pre-connected with WordPress's Valkey credentials; closes after 1 hour)"
    info "Ctrl-C closes the tunnel and stops the port-forward on the node."
    wait "$pf_pid" || true
    ;;
  check)
    host=$(output SiteUrl); host=${host#https://}
    http=$(curl -s -o /dev/null -w '%{http_code}' "http://$host/")
    https=$(curl -s -o /dev/null -w '%{http_code}' "https://$host/")
    gum style "http://$host/  -> $http (expect 403: HTTPS only)" "https://$host/ -> $https (200 from an allowed IP, 403 from anywhere else)"
    ;;
  deploy)
    for r in us-east-1 "$AWS_REGION"; do
      if ! aws cloudformation describe-stacks --region "$r" --stack-name CDKToolkit >/dev/null 2>&1; then
        confirm "CDK is not bootstrapped in $r. Bootstrap aws://$AWS_ACCOUNT_ID/$r now?" || die "bootstrap required"
        cdk bootstrap "aws://$AWS_ACCOUNT_ID/$r" "${CTX[@]}"
      fi
    done
    ok "CDK bootstrapped in us-east-1 and $AWS_REGION"

    gum style --border rounded --padding "0 1" "Changes to $EDGE_STACK (us-east-1) and $APP_STACK ($AWS_REGION):"
    cdk diff --all "${CTX[@]}" || true
    confirm "Deploy these changes to account $AWS_ACCOUNT_ID? (about 25 minutes the first time)" || die "cancelled"

    # Without --yes, CDK still asks before any IAM or security-group broadening.
    # With --yes, the diff printed above is the review and CDK does not ask again.
    if $YES; then approval=never; else approval=broadening; fi
    cdk deploy --all --require-approval "$approval" "${CTX[@]}"
    ok "Deployed infrastructure"
    info "Waiting for the k3s host and applying the Kubernetes manifests (first boot: ~10 minutes)"
    apply_all
    ok "Kubernetes workloads applied"
    gum style --border rounded --padding "0 1" \
      "Site:   $(output SiteUrl)" \
      "Login:  $(output AdminLoginUrl)  (user admin, password: ./deploy.sh password)" \
      "Pods: ./deploy.sh kubectl -n wordpress get pods"
    ;;
  *)
    die "unknown command: $CMD ([-y] deploy | diff | apply | replace a|b|c | az-bench | kubectl | shell | headlamp | valkey-admin | outputs | password | check)"
    ;;
esac
