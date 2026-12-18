# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

A lab for building and measuring **Valkey Object Cache**, a WordPress persistent object cache on Valkey GLIDE PHP (`valkey_glide` extension). Two git repositories share this tree:

| Path | Repo | Contents |
|---|---|---|
| `.` | `rlunar/valkey-wordpress` (public) | Local compose stack, benchmarks, AWS CDK infra, k8s manifests, notes |
| `plugin/valkey-object-cache/` | `rlunar/valkey-php-wordpress` (public) | The plugin. A **separate repo**, gitignored by the lab; commit inside that directory |

`wordpress/` (WordPress core, downloaded) and `upstream/` (reference clones of wordpress-develop, redis-cache, valkey-glide-php) are gitignored and not part of either repo.

Both repos are public: keep internal hostnames, AWS account IDs, and employer-internal tooling out of tracked files and commit history. Per-user values go in gitignored `.env` / `infra/.env` (templates: `.env.example`, `infra/.env.example`).

## Commands

### Local stack (compose)
```bash
cp .env.example .env                       # UID/GID = $(id -u)/$(id -g)
docker compose up -d --build
docker compose exec -u www-data php wp …   # WP-CLI
docker compose --profile admin up -d valkey-admin   # Valkey Admin GUI on 127.0.0.1:8081 (browse wp keys)
# Extra Valkey topologies (replicas or a 3x3 cluster with simulated zones az-a/b/c):
docker compose -f compose.yaml -f compose.valkey.yaml --profile cluster up -d
```
Only OpenResty (`127.0.0.1:${HTTP_PORT:-8080}`) and the opt-in valkey-admin (`127.0.0.1:${VALKEY_ADMIN_PORT:-8081}`) publish ports, both on loopback; keep it that way (valkey-admin has no login). Everything else is compose-network only. The plugin is bind-mounted read-only into `wp-content/plugins/valkey-object-cache`.

### Plugin (`cd plugin/valkey-object-cache`)
There is no PHP or Composer on the host; run the tooling in the compose-built PHP image:
```bash
P() { docker run --rm --network none -u "$(id -u):$(id -g)" -v "$PWD":/app -w /app --entrypoint php wordpress-php:latest "$@"; }
P vendor/bin/phpcs                                   # WPCS (phpcs.xml.dist)
P vendor/bin/phpstan analyse --memory-limit=1G       # level set in phpstan.neon.dist
P vendor/bin/phpunit --testsuite unit                # unit tests: no WordPress, no Valkey
P vendor/bin/phpunit --testsuite unit --filter DropInTest   # single test class/method
bin/build-zip.sh                                     # WordPress.org zip from HEAD (git archive, export-ignore)
```
`composer test` = lint + analyse + unit. CI (`.github/workflows/ci.yml`) runs lint + analyse on PHP 8.4 and unit tests on 8.2–8.5. Integration checks run inside a live WordPress with Valkey:
`docker compose exec -u www-data php wp eval-file wp-content/plugins/valkey-object-cache/tests/integration/contract.php`.
GLIDE classes come from `tests/stubs/` for static analysis.

### Benchmarks (`bench/`, results in `bench/results/`, write-up in `bench/README.md`)
`bench/switch-mode.sh roc-standalone|roc-persistent|roc-cluster|voc-standalone|voc-cluster|none` swaps plugin/drop-in and writes `wordpress/wp-content/bench-config.php`; `bench/run-pages.sh <modes…>` runs the k6 page mix and counts Valkey commands per page.

### AWS (`cd infra`, Node from `mise.toml`)
```bash
npx tsc --noEmit                                       # type-check
npx cdk synth --strict -c allowedCidrs=203.0.113.10/32 -o /tmp/synth   # app refuses to synth without allowedCidrs or -c public=true
./deploy.sh [-y] | diff | apply | outputs | password | check
./deploy.sh kubectl -n wordpress get pods -o wide      # kubectl on node a via SSM Run Command
./deploy.sh shell [a|b|c]                              # Session Manager shell
./deploy.sh headlamp [a|b|c] [--admin]                 # Headlamp over SSM port-forward, 1-hour SA token
./deploy.sh replace a|b|c                              # bump NODE_GENERATIONS to replace one node
```
Credentials come from `AWS_PROFILE`; if it has none, `deploy.sh` runs optional `AWS_CREDENTIALS_CMD` from `infra/.env`.

### Local k3s (tests the AWS manifests without AWS)
`k8s/local/k3s-lab.sh up | secrets | import IMAGE… | apply | kubectl … | stop|start a|b|c | down` — three k3s server containers (zones az-a/b/c) using `k8s/overlays/local`. Lab secrets are generated into `k8s/local/.secrets/` (gitignored).

## Plugin architecture

Request path: `drop-in/object-cache.php` (copied to `wp-content/object-cache.php`) defines the `wp_cache_*` API → `Bootstrap::create()` → `Config::from_environment()` → `Connection\Factory` builds a lazy, persistent `ValkeyGlide` / `ValkeyGlideCluster` → `ObjectCache` (runtime array cache in front of Valkey) using `KeySpace` and `Serializer`.

- **Config** reads `WP_VALKEY_*` constants or env vars, falling back to `WP_REDIS_*` (seconds → ms for timeouts) so Redis Object Cache sites migrate in place. Invalid config never breaks the site: the cache starts runtime-only and reports the error in Site Health / WP-CLI.
- **Keys**: `{prefix}:{scope}:{group}:{key}`; scope is `g` for global groups, else the blog ID. Groups are percent-encoded for `%` and `:`. No hash tags (GLIDE splits multi-key commands per slot). Generation mode inserts `{site gen}.{group gen}:` before the key; counters live in hash `{prefix}:gens`; locks in `{prefix}:lock:*` (untouched by flushes).
- **Flush modes** (`WP_VALKEY_FLUSH`): `prefix` (default: cluster-wide SCAN + batched UNLINK of this site's keys), `database` (`FLUSHDB`; Site Health warns), `generation` (one `HINCRBY`; old keys expire via `WP_VALKEY_ORPHAN_TTL`). Never Lua scans.
- **Serializer**: ints stored as decimal strings (so INCRBY works); everything else `"\0P"`+serialize or `"\0I"`+igbinary. Also decodes legacy Redis Object Cache values.
- **Failure handling**: first error in a request → `fail()` → runtime-only for the rest of the request, one `error_log` line, and a host-wide backoff marker file (`Config::backoff_file()`) so other PHP-FPM workers skip Valkey for `WP_VALKEY_BACKOFF_SECONDS`, except 1 in `WP_VALKEY_BACKOFF_PROBE` requests. Never `wp_die()`.
- **Read-your-writes**: with replica/AZ reads configured, admin, WP-CLI, cron and non-GET/HEAD/OPTIONS requests use a primary-only client (`Bootstrap::needs_read_your_writes()`).
- `Health` produces findings shared by `SiteHealth`, `Admin` (Tools page, nonce + capability-checked POST actions) and `Cli` (`wp valkey status|enable|disable|flush|keys|nodes|migrate-from-redis-cache`).
- **Drop-in ownership**: `DropIn` recognizes its own drop-in by the `Plugin URI` header against `PLUGIN_URIS`. Keep every URI ever shipped in that list (the repo is planned to move to the valkey-io org); otherwise installed drop-ins turn "foreign".
- Version must match in the plugin header, `VALKEY_OBJECT_CACHE_VERSION`, the drop-in header, and `readme.txt` `Stable tag` (checked by `PluginHeaderTest` and `bin/build-zip.sh`). A drop-in whose version differs is auto-updated on `admin_init`.
- Requires PHP 8.2, WordPress 6.1, Valkey 8.0+ (CAS needs 8.1, `DELIFEQ` 9.0 with a Lua fallback, cluster databases 9.0).

## AWS architecture (see `infra/README.md` for detail)

CloudFront + WAF (`lib/edge-stack.ts`, us-east-1, default-block with an IP allowlist) → VPC origin → internal NLB → three EC2 instances (`lib/wordpress-stack.ts`, one per AZ, no ASG), each a k3s server with embedded etcd. Workloads: WordPress per zone (OpenResty + PHP-FPM, image from `docker/aws/Dockerfile` targets `php`/`web`), MariaDB Galera via mariadb-operator, a 3-shard Valkey cluster with one node of every shard in every zone (`valkey-reconcile` CronJob manages topology), RustFS (S3) for uploads and static assets.

- **Zone pinning** is the core idea: each WordPress slot reads Valkey with `az_affinity_replicas_and_primary` and its own zone ID; NLB cross-zone is off and the Service uses `externalTrafficPolicy: Local`. Per-zone resources come from `k8s/base/*/slot-{a,b,c}` kustomizations over a shared `node/` base.
- **Boot/apply flow**: user data holds only `infra/assets/wpv-boot.sh`, which downloads the `HostScripts` asset and runs `k3s-host.sh` on every boot (script changes never replace instances). `wpv-apply.sh` on node a copies Secrets Manager values into Kubernetes Secrets (`k8s/scripts/apply-secrets.sh`), applies `k8s/platform/` then `kubectl apply -k` the overlay, and waits for each store.
- The `Manifests` CDK Asset zips `k8s/` with `exclude` for `local/`, `.env` and `.secrets` — keep those excludes when changing the asset, or lab secrets get uploaded to the CDK bucket and unpacked on every node.
- `cdk.context.json` is gitignored (it holds the account ID).

## Conventions

- Bash scripts use `gum` for output, prompts and spinners.
- Plugin code follows WordPress Coding Standards; phpcs ignores carry a `--` reason.
