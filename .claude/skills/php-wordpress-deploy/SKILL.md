---
name: php-wordpress-deploy
description: Deploy the WordPress + Valkey site to AWS through three gates - local build (plugin tests, shellcheck, CDK synth, manifests, images), a CDK deploy against AWS Emulator, then the real ./deploy.sh after explicit approval. Use when asked to deploy, ship or release the website or the infra.
---

# Deploy the WordPress + Valkey site

Three gates, in order. A gate that fails stops the run: report what failed, fix the root cause
(never skip or weaken a check), and start again from gate 1. Run everything from the lab root.

## Gate 1: local build

```bash
.claude/skills/php-wordpress-deploy/scripts/local-build.sh
```

It runs every check and exits 1 if any failed:
- the plugin's phpcs, PHPStan and unit tests, in the `wordpress-php` image;
- shellcheck on every tracked `*.sh`;
- `tsc` and `cdk synth --strict` with cdk-nag, using the context from `infra/.env`;
- the manifests asset contains no `k8s/local` secrets;
- `kustomize` renders `overlays/aws` and `overlays/local`;
- `docker build` of the `php` and `web` targets for linux/arm64.

It makes no AWS calls. Needs Docker, `gum`, `mise`, `infra/node_modules`, the plugin's `vendor/`,
and `infra/.env` with at least `AWS_ACCOUNT_ID` and `ALLOWED_CIDRS`.

## Gate 2: AWS Emulator

1. **Installed?** If `aws-emulator` is not on `PATH` or in `/opt/aws-emulator/bin`, the script
   exits 3. Load the `aws-emulator` skill and follow its Linux install section: always install
   the `LTS/latest` package, and **ask before running `sudo`**. If an older version is
   installed, ask whether to upgrade it, as that skill says.
2. **Run:**
   ```bash
   .claude/skills/php-wordpress-deploy/scripts/emulator-deploy.sh [port]   # default 9297
   ```
   - **Start:** a fresh emulator on `127.0.0.1`, with telemetry off. Tell the user telemetry is
     off for this run, and that `-t off` / `EMULATOR_TELEMETRY=off` controls it.
   - **Credentials:** the script unsets the real AWS credentials, then stops unless
     `sts get-caller-identity` returns `000000000000`.
   - **Deploy:** `cdk bootstrap` in us-east-1 and the app Region, then `cdk deploy --all`.
     Placeholder context: CIDR `203.0.113.10/32`, a dummy AMI, termination protection off.
   - **Check:** both stacks must be `CREATE_COMPLETE`.
   - **Clean up:** the script restores `infra/cdk.context.json` and stops the emulator.
3. **Failures.**
   - **`NotImplemented` (HTTP 501):** a coverage gap in the installed emulator build, not a bug
     in this app. Name the operation and resource from `~/.aws/emulator/<port>.cdk.log`, and
     offer the `aws-emulator` skill's compatibility check for that operation.
   - **Any other error:** treat it as a real defect: fix it and go back to gate 1.
   - **Docker image asset push:** this goes to the registry host the emulator's ECR returns. If
     that host is not reachable, report it as an emulator limitation.
4. **Coverage gaps:** gate 2 counts as passed only when the deploy succeeded. If it failed on
   coverage gaps only, say so plainly, list them, and ask the user whether to continue to
   gate 3 anyway. Continue only on an explicit yes in this conversation.

## Gate 3: deploy to AWS

This is the real AWS account, so treat every resource as production.

1. **Credentials.** Run `aws sts get-caller-identity` with `AWS_PROFILE` from `infra/.env`.
   - The account must equal `AWS_ACCOUNT_ID`.
   - If the profile has no credentials, ask the user to refresh them (`AWS_CREDENTIALS_CMD` in
     `infra/.env`, or `aws sso login`). Do not improvise a login.
2. **Diff.** Run `(cd infra && ./deploy.sh diff)`, which pins the node AMI to the one node A runs
   now, then read the change set.
   - **Stop and report** if any `AWS::EC2::Instance` (`K3sNode*`) would be replaced and the user
     didn't ask for a node replacement. The nodes have fixed private IPs, so a simultaneous
     replacement fails and rolls back. Look for the AMI, user data or launch template changes
     that cause it.
   - **Stop and report** any delete or replace of stateful resources: `BackupVault`, KMS key,
     Secrets Manager secrets, the log bucket, EBS volumes.
3. **Approval.** Summarise the diff (added, changed and replaced resources per stack). Then ask
   the user with `AskUserQuestion`: "Deploy these changes to account `<id>`?".
   - Without an explicit yes, stop.
   - Approval covers this diff only. If anything changes afterwards, ask again.
4. **Deploy.** Run `(cd infra && ./deploy.sh -y)`, in the background, since it takes 10–25
   minutes.
   - `-y` is only there because `gum confirm` needs a TTY. The approval from step 3 replaces it.
   - Never pass `-y` without that approval.
5. **Verify.**
   - `./deploy.sh check`: HTTP returns 403, and HTTPS returns 200 from an allowed IP.
   - `./deploy.sh kubectl get nodes`: all three nodes `Ready`.
   - `./deploy.sh kubectl get pods -A`: everything `Running` or `Completed`.
   - Report the site URL from `./deploy.sh outputs`.
6. **If the stack fails or rolls back:** read the first `UPDATE_FAILED` event's reason
   (`aws cloudformation describe-stack-events`). Report it, and do not retry blindly.

## Rules

- **Allowed AWS actions:** gate 3 is the only gate that touches real AWS. Never run
  `cdk destroy`, delete stacks or resources, or disable termination protection.
- **Credentials:** no real credentials in gate 2 commands. Never print secrets: use
  `./deploy.sh password` only when the user asks.
- **Report:** after the run, give the gate results and the site URL.
