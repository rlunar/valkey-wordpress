# Benchmarks: Valkey Object Cache vs Redis Object Cache

Run in the local lab (`../compose.yaml` + `../compose.valkey.yaml`) on 2026-11-27. The host is an ARM64 dev desktop with 16 vCPUs, which other workloads also use. Everything ran on one host, with Valkey 9.2.1, PHP 8.4 (PHP-FPM static pool of 16 workers), valkey_glide 1.2.0, phpredis 6.3.0, WordPress 7.1.5 (twentytwentyfive), 2,001 posts in 41 categories and 3,000 comments.

| Script | What it measures |
|---|---|
| `run-pages.sh <modes…>` | k6 page mix at a constant 100 req/s (home 30%, single post 40%, category 15%, search 15%): latency, plus **Valkey commands per page view** (sum of `INFO commandstats` over all nodes) |
| `switch-mode.sh <mode>` | Switches the lab between `roc-standalone`, `roc-persistent`, `roc-cluster`, `voc-standalone`, `voc-cluster` |
| `flush-blocking.sh [sizes]` | Group flush at 1M and 10M keys, three ways, while a PING probe measures how long the server stops answering |
| `hashtag.php` | 100-key MGET/MSET on the cluster: keys spread over slots vs one hash tag |
| `soak.sh [seconds]` | Page load during a graceful failover, a hard primary stop and its return |
| `failover-timing.php` | Per-read latency on the dead and on a live shard while a primary is down |

## 1. Pages (100 req/s, 60 s after a 20 s warm-up)

| Mode | p50 | p95 | p99 | Valkey commands / page |
|---|---|---|---|---|
| Redis Object Cache, standalone | 40.5 ms | 45.9 ms | 51.3 ms | 60.4 |
| Redis Object Cache, standalone, persistent | 39.8 ms | 43.7 ms | 47.1 ms | 60.4 |
| **Valkey Object Cache, standalone** (2 runs) | 41.2 / 40.9 ms | 46.1 / 47.0 ms | 49.8 / 59.3 ms | **43.2 / 43.4** |
| Redis Object Cache, cluster 3×3 | 42.5 ms | 47.2 ms | 52.1 ms | 96.9 |
| **Valkey Object Cache, cluster 3×3** | 43.6 ms | 53.9 ms | 65.1 ms | **75.5** |

- **Latency doesn't separate the plugins at this load.** Rendering the page in PHP takes about 40 ms. The p99 varies by up to 15 ms between identical runs. In a first run the Valkey Object Cache standalone p99 was 425 ms, and it didn't reproduce.
- **Commands per page are stable: 28% fewer on standalone and 22% fewer on cluster.** The per-command breakdown (standalone, steady state) shows where the savings come from:

  | Command | Redis Object Cache | Valkey Object Cache |
  |---|---|---|
  | GET | 27.8 | 26.7 |
  | MGET | 15.1 | 15.0 |
  | SET | **16.7** | **3.9** |
  | AUTH + PING + ECHO + ZADD | 4.0 | 0 |

  - **12 to 13 `SET NX` per page:** WordPress calls `wp_cache_add_multiple()` from `update_post_cache()` for posts it has just read from the cache. Valkey Object Cache skips keys already in its runtime cache, as core's `WP_Object_Cache::add()` does. Redis Object Cache 3.0.1 sends a `SET … NX` for every key anyway (`add_multiple_at_once()`, `object-cache.php:1310-1348`), and each one fails because the key exists.
  - **4 per-request extras in Redis Object Cache:** `AUTH`, `PING` and `ECHO` on every request even with persistent connections, and one metrics `ZADD`. Valkey Object Cache uses persistent, lazy connections and sends none of these.
- **Cluster counts are per node.** GLIDE splits a multi-key command into one sub-command per slot, so one client `MGET` becomes several server commands, still in a single client round trip.

## 2. Group flush and server blocking (group = 10% of keys)

| Keys | Method | Duration | Longest PING stall during the flush |
|---|---|---|---|
| 1M | Redis Object Cache Lua `SCAN`+`DEL` (one `EVAL`) | 273 ms | **273 ms** |
| 1M | Valkey Object Cache: scan + batched `UNLINK` (client side) | 314 ms | 1.2 ms |
| 1M | Valkey Object Cache: generation counter (`HINCRBY`) | 0.2 ms | 0.7 ms |
| 10M | Redis Object Cache Lua | 2,903 ms | **2,903 ms** |
| 10M | Valkey Object Cache: scan + `UNLINK` | 2,955 ms | 9.7 ms |
| 10M | Valkey Object Cache: generation | 1.0 ms | 0.6 ms |

- **The Lua flush blocks every client of the server for its whole duration.** Valkey's `LATENCY LATEST` recorded `command` events of 272 ms and 2,902 ms for these runs. With the default `busy-reply-threshold` of 5 s, a keyspace about twice as large would make other clients get `BUSY` errors (the test raised the threshold to 60 s to measure the full stall).
- **The client-side scan takes the same total time but never stalls the server** (worst PING 9.7 ms at 10M keys).
- **The generation flush is constant time.**

## 3. Hash tags (cluster 3×3, 100 keys of 512 B, 3,000 iterations, 2 runs)

| Layout | MGET p50 / p99 | MSET p50 / p99 |
|---|---|---|
| Spread over slots (default) | 0.55 / 0.71-0.80 ms | 0.60-0.61 / 0.81-1.00 ms |
| One hash tag `{wp:1:posts}` | 0.11-0.12 / 0.18-0.19 ms | 0.17-0.19 / 0.27-0.28 ms |

- **Decision: no hash tags by default.** One page's MGETs carry 1 to 7 keys each (posts 7, post_meta 5, terms 5), not 100, so the per-slot split costs fractions of a millisecond per page.
- **Tagging moves a whole group to one shard,** which creates a hot spot for memory and traffic.
- **An opt-in `WP_VALKEY_HASH_TAG_GROUPS`** for sites with large batch reads is a follow-up.

## 4. Failover soak (Valkey Object Cache, cluster 3×3, 100 req/s, 5 minutes)

Timeline: a graceful `CLUSTER FAILOVER` at 1:00, a hard stop of a primary container at 2:30, and its restart at 4:00.

| Settings | Requests completed (of 30,000 offered) | Non-200 | p50 | p95 | p99 | Max | Requests logged as runtime-only |
|---|---|---|---|---|---|---|---|
| Request timeout 1,000 ms, circuit breaker after 20 errors | 28,444 | 0 | 42.9 ms | 54.1 ms | 6,764 ms | 13,525 ms | 324 |
| Same, circuit breaker after 5 errors | 28,269 | 0 | 43.0 ms | 63.3 ms | 7,463 ms | 14,880 ms | 325 |
| Request timeout 250 ms | 29,085 | 0 | 42.3 ms | 463.2 ms | 3,757 ms | 4,516 ms | 1,245 |
| **250 ms + shared backoff** (new defaults) | **30,001** | **0** | **42.3 ms** | **64.9 ms** | **309.5 ms** | **1,988 ms** | 556 |

- **No HTTP errors in any run.** A failing Valkey makes the request fall back to the runtime cache instead of failing.
- **The tail came from worker starvation.**
  - For about 19 s after the hard stop (`cluster-node-timeout` 15 s plus the election), every read on the dead shard waited the full request timeout. `failover-timing.php` showed 1,010 ms on the dead shard and 0 ms on live shards.
  - Each request stops using Valkey after its first error. But at 100 req/s, an extra second per request needs about 100 busy workers, and the pool has 16, so requests queued for seconds and k6 couldn't start all of them.
- **The circuit breaker can't fix this:**
  - It opens on the failure rate across all of a worker's commands. With one shard down, only about 1 command in 10 fails before a request switches to the runtime cache, so the 50% threshold is never reached.
  - It's a per-client, per-worker breaker, so other workers learn nothing.
- **The fix is a shared backoff marker in the plugin:**
  - The first connection error or timeout touches a file in the PHP temp directory, which every worker on the host sees.
  - For `WP_VALKEY_BACKOFF_SECONDS` (default 5) new requests start on the runtime cache without logging. One in `WP_VALKEY_BACKOFF_PROBE` (default 20) still tries Valkey, and the first success clears the marker.
  - Cost: one `stat()` per request. The page benchmark wasn't re-run after this change.
- **The request timeout default is now 250 ms** (was 1,000). A migrated site that keeps `WP_REDIS_READ_TIMEOUT` (seconds) uses that value instead.
- **Operators can shorten the outage window itself** by lowering `cluster-node-timeout` on the servers.
- **The 2-hour soak** in the plan: `bench/soak.sh 7200`.
