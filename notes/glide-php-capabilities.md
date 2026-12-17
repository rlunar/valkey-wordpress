# valkey-glide-php capability inventory (for a WordPress object-cache RFC)

Source: `upstream/valkey-glide-php` at commit `ea907c9` "chore(php): release 1.2.0 (#317)" (`git log -1`).
The `v1.2.0` tag is not in the local clone (newest local tag `v1.2.0-rc5`). `common.h:98` sets
`VALKEY_GLIDE_PHP_VERSION "1.2.0"` and `package.xml:18` has `<release>1.2.0</release>`.
The 1.2.0 changes sit under `## Unreleased` in `CHANGELOG.md:3-103`, because the release commit did not
rename that heading.
The `valkey-glide` core submodule (pinned at `bdc8aadf0`, `git submodule status`) is **not checked out**,
so nothing about core (Rust) behaviour could be checked in-repo. Those claims are marked *to verify* or
cite the upstream wiki.

All paths are relative to `upstream/valkey-glide-php/`.

---

## 1. Install, build, platform

| Topic | Fact | Source |
|---|---|---|
| Extension name | `valkey_glide`; enable with `extension=valkey_glide` | README.md:195-199, package.xml:3 |
| PIE / Packagist | `pie install valkey-io/valkey-glide-php:$VERSION`; composer `type: php-ext`, `download-url-method: pre-packaged-source` | README.md:151-181, composer.json:4-11 |
| PIE asset | Release asset `php_valkey_glide-{VERSION}-src.tgz` is a **source** tarball (built by the PECL action) | .github/workflows/publish-pie.yml:13-24,52-59 |
| PECL | README installs from a GitHub release tgz (`pecl install valkey_glide-1.0.0.tgz`), not from pecl.php.net by name. `package.xml` channel is `pecl.php.net`. | README.md:183-193, package.xml:4 |
| Source build | `git clone --recurse-submodules`; `python3 utils/patch_proto_and_rust.py`; `cargo build --release` in `valkey-glide/ffi`; `phpize && ./configure --enable-valkey-glide && make build-modules-pre && make install` | README.md:208-239 |
| Rust compiled at install time | Makefile builds `valkey-glide/ffi/target/release/libglide_ffi.a` with `cargo build --release` if it is missing. On musl/Alpine it sets `-C target-feature=-crt-static`. | Makefile.frag:23,29,77-99 |
| Prebuilt binaries | **None found.** The PECL and PIE artifacts are source tgz. No `.so`/DLL release asset in the publish workflows. Every install needs a Rust toolchain on the target. | publish-pie.yml:22-24, publish-pecl.yml:291-309, Makefile.frag:77-99 |
| Build deps | php-dev, gcc/make/autotools, git, pkg-config, python3, protoc >= 3.20.0, protobuf-c lib + compiler (`libprotobuf-c-dev`, `protobuf-c-compiler`), libffi-dev, openssl-dev, rustup, cbindgen (`cargo install cbindgen`). php-bcmath is needed only for tests. | README.md:65-127 |
| Extra dev deps | ziglang + zigbuild "for GNU Linux only", clang-format 18 | DEVELOPER.md:35-38 |
| Protobuf-c link | Linked on Linux; macOS uses rpath | config.m4:75-80 |
| PHP versions | README: 8.2, 8.3, 8.4, 8.5, 8.6. CI matrix: same five versions. | README.md:53-61, .github/json_matrices/supported-languages-versions.json:4 |
| PHP version inconsistencies | composer.json says `"php": ">=8.1"`. package.xml notes say "PHP 8.1 or higher". Neither matches the README/CI floor of 8.2. | composer.json:20-21, package.xml:37-38 |
| OS / libc | Tested: Ubuntu 20 x86_64/arm64 (glibc), Alpine 3.19+ x86_64/arm64 (musl), macOS 14.7 arm64. CI hosts: ubuntu-24.04 x64/arm64, macos-15 arm64, amazonlinux container. | README.md:37-51, .github/json_matrices/build-matrix.json |
| Windows | No build support: config.m4/Makefile only. Only `#ifdef _WIN32` mutex shims exist, and a TODO wraps them. **Unsupported in practice (to verify with maintainers).** | valkey_glide_pubsub_common.c:19,27, valkey_glide_pubsub_common.h:91 |
| ZTS | The code is ZTS-aware: persistent list, resolvers, OTel init and pub/sub each have per-thread handling. README names FrankenPHP. **No ZTS build in the CI matrix (to verify).** | README.md:514, valkey_glide_persistent.h:40-41, valkey_glide_otel.c:38, CHANGELOG.md:34,37, common.h:519 |
| ini settings | Only one: `valkey_glide.max_persistent_clients`, default `32`, `PHP_INI_SYSTEM`. `0` disables persistent clients. Limit is per process (per thread under ZTS), with LRU eviction of idle clients. | valkey_glide.c:789-795, valkey_glide_persistent.h:45-46, README.md:514 |
| Supply chain | Sigstore attestation for PECL packages | CHANGELOG.md:110 |
| Server compat | Valkey 7.2–9.0, Redis OSS 6.2–7.2 | README.md:26-33 |

## 2. Client classes and connection options

Classes: `ValkeyGlide` (standalone, valkey_glide.stub.php:80), `ValkeyGlideCluster` (valkey_glide_cluster.stub.php:80),
`ClusterScanCursor` (cluster_scan_cursor.stub.php:15), `ValkeyGlideMonitor`/`ValkeyGlideMonitorLine`
(valkey_glide_monitor.stub.php:16,59), `ValkeyGlideException extends RuntimeException`, `CircuitBreakerException extends ValkeyGlideException`
(valkey_glide.stub.php:5639,5643). Logger functions `valkey_glide_logger_*` (logger.stub.php:22-141).

### Standalone: `new ValkeyGlide()` then `connect()` / `pconnect()`
Signature: valkey_glide.stub.php:530-556 (connect), 570-596 (pconnect). Parameter docs: 459-529.

| Param | Notes | Source |
|---|---|---|
| `host`, `port` | PHPRedis style. Cannot be combined with `addresses` (throws). | stub:461-462, valkey_glide.c:1569-1575 |
| `timeout` (float s) | **Mapped to `request_timeout`** (ms), not to a connection timeout. Cannot be combined with `request_timeout`. | valkey_glide.c:1577-1613 |
| `persistent_id` | Keeps the client across requests. An empty string is ignored for `connect()`. | stub:464-470 |
| `retry_interval`, `read_timeout` | Documented "(not implemented)" | stub:470-471 |
| `addresses` | `[['host'=>..,'port'=>..], ...]` | stub:472 |
| `use_tls` | default false. TLS options go in `advanced_config['tls_config']`: `root_certs`, `use_insecure_tls`, `client_cert`/`client_key` or `client_cert_path`/`client_key_path` + `cert_reload_interval_seconds` (mTLS). Stream `context` supports only `verify_peer` and `cafile`. | stub:473,481-504, README.md:366-434, common.h:205-219 |
| `credentials` | `['username'=>..,'password'=>..]` or IAM `['username'=>..,'iamConfig'=>[IAM_CONFIG_CLUSTER_NAME, IAM_CONFIG_REGION, IAM_CONFIG_SERVICE => IAM_SERVICE_ELASTICACHE\|IAM_SERVICE_MEMORYDB, IAM_CONFIG_REFRESH_INTERVAL (default 300)]]`. IAM requires a username and requires TLS. | stub:253-283,474, README.md:339-364, valkey_glide.c:500-507, CHANGELOG.md:33 |
| Password rotation | `updateConnectionPassword($pw, $immediateAuth=false)`, `clearConnectionPassword()`, `refreshIamToken()` | stub:940,949,976 |
| `read_from` | `READ_FROM_PRIMARY=0` (default), `READ_FROM_PREFER_REPLICA=1`, `READ_FROM_AZ_AFFINITY=2`, `READ_FROM_AZ_AFFINITY_REPLICAS_AND_PRIMARY=3`, `READ_FROM_AZ_AFFINITY_ALL_NODES=4` | stub:174-207, valkey_glide.c:1561-1563 |
| `client_az` | Required for the three AZ strategies. Missing, empty, whitespace-only or NUL-containing values **throw** at client creation; before 1.2.0 the strategy was silently downgraded. | stub:200-206, CHANGELOG.md:8, valkey_glide.c:244-262 |
| `request_timeout` (ms) | Unset → core default (5 s per cluster stub) | valkey_glide.c:214-215, valkey_glide_cluster.stub.php:333 |
| `reconnect_strategy` | keys `num_of_retries` (default 5), `factor` (100), `exponent_base` (2), `jitter_percent` (20). Exponential backoff in core. | common.h:193-202, valkey_glide.c:512-555 |
| `database_id` | standalone 0-15 per doc | stub:477 |
| `client_name` | Do not set it with `NODE_DISCOVERY_MODE_STATIC` behind a proxy | stub:224, README.md:441 |
| `advanced_config` | `connection_timeout` (ms, default 250), `tls_config`, `otel` (OpenTelemetryConfig object) | common.h:197,203, valkey_glide.c:2501-2551 |
| `lazy_connect` | Defers connecting until the first command | stub:505 |
| `compression` | **Experimental.** `['enabled'=>bool,'backend'=>COMPRESSION_BACKEND_ZSTD(0)\|COMPRESSION_BACKEND_LZ4(1),'compression_level'=>int,'min_compression_size'=>int (default 64),'max_decompressed_size'=>int]`. Stats via `getStatistics()`. | README.md:22-24, stub:293-299,510, common.h:221-227, valkey_glide.c:594-650, stub:850-867 |
| `client_side_cache` | Array from `ClientSideCache::toArray()` (see §2.3) | stub:511-513 |
| `address_resolver` | `fn(string $host, int $port): ['host'=>..,'port'=>..]`, called only on the PHP thread. Persistent clients are **not kept** when it is set. | stub:514-517, README.md:512, CHANGELOG.md:71,103 |
| `circuit_breaker` | `window_size_ms` (10000), `failure_rate_threshold` (0.5), `min_errors` (50), `open_timeout_ms` (5000), `count_timeouts` (false), `consecutive_successes` (3). An open breaker raises `CircuitBreakerException`. | stub:518-521, common.h:258-263, valkey_glide_commands_common.h:67-73 |
| `node_discovery_mode` | Standalone only: `NODE_DISCOVERY_MODE_STANDARD=0` (default), `_STATIC=1` (proxies such as Envoy/HAProxy), `_DISCOVER_ALL=2` | stub:214-231, README.md:436-458 |
| `lib_name`, `client_info_tag` | Sent via CLIENT SETINFO as `GlidePHP(<tag>)`; usable for "WordPress" attribution | stub:523-532, CHANGELOG.md:102 |
| Inflight limit | Set to -1 (unset), since the API is synchronous | valkey_glide.c:224-226 |

There is no `periodic_checks` parameter on standalone. Sentinel has no option anywhere: a grep for "sentinel" finds nothing in the PHP layer.
Unix domain sockets have no option either; the only `unix` matches are timestamp comments. **UDS support in core: to verify.**

### Persistent clients (PHP-FPM)
- `connect(persistent_id: 'x')`, `pconnect(...)` (standalone only), `new ValkeyGlideCluster(persistent: true)`. README.md:491-514, CHANGELOG.md:66-67.
- Clients are keyed by type + persistent_id + the serialized connection request, and are reused only for an identical config. One object uses a kept client at a time. valkey_glide_persistent.h:27-31.
- After `select()` the configured DB is selected again at request end, and an active WATCH gets `UNWATCH`. The client is closed instead of kept after `reset()`, CLIENT SETNAME, subscribe, `updateConnectionPassword()`, or raw SELECT/AUTH/HELLO/MULTI/WATCH. README.md:507-512.
- Fork-safe: a child never closes the parent's client. Calls on an inherited client throw. A new client works in the child. CHANGELOG.md:41-42.

### 2.1 Cluster: `new ValkeyGlideCluster(...)` (constructor connects)
Signature: valkey_glide_cluster.stub.php:440-466. Parameter docs: 321-437.
- PHPRedis-style positions 0-6: `$name` (unused), `$seeds`, `$timeout` (connection timeout, default 250 ms), `$read_timeout` (request timeout, default 5 s),
  `$persistent`, `$auth` (string, `[pw]`, `[user,pw]`, `['user'=>,'pass'=>]`), `$context`. stub:324-347.
- ValkeyGlide-style: `addresses, use_tls, credentials, read_from, request_timeout, reconnect_strategy, client_name, periodic_checks,
  client_az, advanced_config, lazy_connect, database_id, compression, client_side_cache, address_resolver, circuit_breaker, lib_name, client_info_tag`. stub:350-432.
- The two styles cannot be mixed (`$timeout` with `connection_timeout`, `$read_timeout` with `request_timeout`, `$auth` with `credentials`). stub:436-437, CHANGELOG.md:16.
- `read_from` default: primary. **Breaking in 1.2.0**: the PHPRedis-style constructor used to default to PREFER_REPLICA. CHANGELOG.md:7, stub:361.
- `periodic_checks`: `PERIODIC_CHECK_ENABLED_DEFAULT_CONFIGS=0`, `PERIODIC_CHECK_DISABLED=1`. The 60 s interval bug (0 s interval burned CPU) is fixed in 1.2.0. stub:180-186, CHANGELOG.md:68.
- `advanced_config['refresh_topology_from_initial_nodes']` (`ADVANCED_CONFIG_REFRESH_TOPOLOGY_FROM_INITIAL_NODES`). stub:174, 389-390.
- `database_id` in cluster requires Valkey 9.0+ with `cluster-databases > 1`. `select()`, `move()` and `copy(..., ['DB'=>n])` work in cluster. stub:401-404,707-711, README.md:470-475, CHANGELOG.md:156.
- `OPT_SLAVE_FAILOVER` + `FAILOVER_NONE|ERROR|DISTRIBUTE|DISTRIBUTE_SLAVES`. Changing it recreates the client, and is refused on persistent clients, while watching, in a batch, or while subscribed. stub:265-319, CHANGELOG.md:74.

### 2.2 Runtime options (`setOption`/`getOption`), both classes
Accepted options only (valkey_glide_commands_common.h:920-953, common.h:430-438):
`OPT_REPLY_LITERAL` (8), `OPT_PREFIX` (2), `OPT_SCAN` (4: `SCAN_NORETRY|SCAN_RETRY|SCAN_PREFIX|SCAN_NOPREFIX`), `OPT_SLAVE_FAILOVER` (5, cluster).
Legacy option 1 accepts only a bool (deprecated REPLY_LITERAL). Any other option returns `false`. `_prefix($key)` exists. stub:375-439,637.

### 2.3 Client-side cache (ClientSideCache.php)
- `ValkeyGlide\Cache\ClientSideCache::builder()` sets `maxCacheKb` (required, >0), `entryTtlMs` (required, 0 = none), eviction `EVICTION_LRU=0` / `EVICTION_LFU=1`, `enableMetrics`. ClientSideCache.php:29-65,123-137, ClientSideCacheBuilder.php:31,50,96,109.
- **TTL-only, no server invalidation**: "Server-side key changes are not propagated to the cache, so values may become stale before TTL expires". Expiration is lazy. **Only GET, HGETALL and SMEMBERS are cached.** ClientSideCache.php:10-19.
- Clients share a cache only if they were built from the same instance, the same DB and the same ACL user. ClientSideCache.php:21-27.
- Metrics: `getCacheHitRate/MissRate/EntryCount/Evictions/Expirations/TotalLookups()`. These throw if caching or metrics are disabled. valkey_glide.stub.php:869-915.
- Packaging gap: `ClientSideCache*.php` are in neither `package.xml` contents nor composer `autoload.files` (only the OTel files are, composer.json:37-44, package.xml:115-120). A plugin should build the `client_side_cache` array itself (keys in valkey_glide.c:654-665). The shipped status of these files is *to verify*.

### 2.4 OpenTelemetry / metrics / logging
- `advanced_config['otel'] = OpenTelemetryConfig::builder()->traces(TracesConfig::builder()->endpoint(..)->samplePercentage(0-100)->build())->metrics(MetricsConfig::builder()->endpoint(..)->build())->flushIntervalMs(>0)->build()`.
  valkey_glide_cluster.stub.php:391-399, OpenTelemetryConfigBuilder.php:24-60, TracesConfigBuilder.php:23-45, MetricsConfigBuilder.php:22-55.
- OTel is initialized **once per process**, and later configs are ignored. valkey_glide_otel.c:34-50. `ValkeyGlide::setOtelSamplePercentage()` / `getOtelSamplePercentage()`. stub:923,930. A PHP-FPM memory bug was fixed in 1.2.0. CHANGELOG.md:52.
- Endpoint schemes beyond the `grpc://` example: *to verify* (the PHP layer only checks non-empty).
- Logger: `valkey_glide_logger_init(?level, ?filename)`, `valkey_glide_logger_set_config()`, `_log/_error/_warn/_info/_debug`, `_is_initialized()`, `_get_level()`. Levels: error, warn (default), info, debug, trace, off. Output goes to the console or a file. logger.stub.php:9-141. A bad file path now returns false instead of a SIGABRT. CHANGELOG.md:24.
- `ValkeyGlideMonitor` (MONITOR, standalone). CHANGELOG.md:82.

## 3. Cluster-specific behaviour

- **Multi-slot commands** (core): the core splits MSET, MGET, DEL, UNLINK, EXISTS, TOUCH, WATCH and JSON.MGET per slot and runs the parts concurrently. They are **atomic only per slot**; on partial failure the call returns the first error while other slots may have succeeded. Source: GLIDE wiki "General-Concepts → Multi-Slot Command Handling" (https://github.com/valkey-io/valkey-glide/wiki/General-Concepts), linked from README.md:19. The wiki list does **not** include MSETNX; its cluster behaviour is *to verify*.
- PHP signatures: `del(array|string, ...)`, `unlink(...)`, `exists(mixed, ...)`, `touch(mixed, ...)`, `mget(array)`, `mset(array)`, `msetnx(array)`. valkey_glide_cluster.stub.php:753,1723,785,790,1171,1176,1181.
- **FLUSHALL/FLUSHDB** take `mixed $route` plus an optional `$async`. They are **rejected inside multi()/pipeline() on cluster**. The default fan-out when no route is given (all primaries) is *to verify* in core. valkey_glide_cluster.stub.php:815,820, valkey_glide_commands.c:173,214-247.
- **Routes** (`$route` arg on dbSize, echo, flushAll/DB, info, ping, config, client, lastSave, randomKey, rawcommand, script, time, memory*/latency*, bgSave, save, ...):
  `"randomNode"`, `"allPrimaries"`, `"allNodes"`, a key string (slot of that key), `['type'=>'primarySlotKey'|'slotKey','key'=>k]`, `['type'=>'routeByAddress','host'=>h,'port'=>p]`.
  command_response.c:60-140, valkey_glide_cluster.stub.php:691-702. Multi-node routes return arrays keyed by node address. stub:825-826,853-854.
- **Cluster SCAN**: `scan(ClusterScanCursor $it, ?string $pattern=null, int $count=0, ?string $type=null): bool|array`. valkey_glide_cluster.stub.php:1459.
  The cursor is **not advanced in place**: `getCursor()` keeps the input id and `next_cursor_id` is stored separately. Loop with `$c = new ClusterScanCursor($c->getNextCursor())` until `$c->isFinished()`. cluster_scan_cursor.stub.php:22-51, valkey_glide_s_common.c:2096-2155, tests/ValkeyGlideClusterTest.php:1681-1693.
  COUNT defaults to 10 when omitted. MATCH gets OPT_PREFIX only with `SCAN_PREFIX`. `SCAN_RETRY` is honoured. TYPE is supported. valkey_glide_s_common.c:1893-1950,2117-2141.
  No `allow_non_covered_slots` option is exposed (grep finds none). Throws inside multi()/pipeline(). CHANGELOG.md:10.
- **Batches**: `multi()` (atomic), `pipeline()` / `multi(PIPELINE)` (non-atomic). Both go through the FFI `batch()` with `is_atomic = (batch_type == MULTI)`, `raise_on_error=false`, `options=NULL`. No per-batch timeout/retry options are exposed. valkey_glide_commands_3.c:1145-1156.
  - A cluster MULTI must be single-slot: a "cross-slot transaction" is rejected before EXEC. valkey_glide_commands_3.c:993-999. A cluster pipeline is split across nodes by the core (*to verify*, core).
  - In a cluster, EXEC ends WATCH only on its node, so call `unwatch()` afterwards. valkey_glide_commands_3.c:994-997, valkey_glide_cluster.stub.php:276-277.
  - Refused in a batch: SELECT, FLUSHALL/FLUSHDB (cluster), TIME, SCAN family, raw node routes and raw SELECT/AUTH/HELLO/CLIENT SETNAME/RESET. valkey_glide_commands.c:173,227,1335,2035, CHANGELOG.md:10,27.
  - Many queued-command crash and leak bugs were fixed in 1.2.0 (eval, hGetEx, rawcommand, empty exec). Treat batch support as recently hardened. CHANGELOG.md:27-29,43-46.

## 4. PHPRedis compatibility

- `ValkeyGlide::registerPHPRedisAliases()` aliases `Redis`, `RedisCluster` and `RedisException`. It requires **PHP 8.3+** (warning + false otherwise) and fails if a `Redis` class already exists, i.e. phpredis is loaded. valkey_glide.stub.php:345-361, valkey_glide.c:1186-1208, README.md:288-337.
- **No serializers**: there is no `OPT_SERIALIZER` and no `SERIALIZER_PHP/IGBINARY/MSGPACK/JSON` constants. Grep finds no "igbinary" or "msgpack" outside comments. Option 1 (phpredis OPT_SERIALIZER) is treated as a deprecated REPLY_LITERAL and accepts only a bool. common.h:430-438, valkey_glide_commands_common.h:888-899, CHANGELOG.md:72.
  The aliased `Redis` class therefore lacks `Redis::OPT_SERIALIZER`, so phpredis-targeted code that references it fails. *Exact error to verify.*
- **Values must be scalars**: `set()` converts string/int/float/true→"1"/false→"0"/null→"". An array or object **returns false**. valkey_glide_core_commands.c:1166-1204. (phpredis without a serializer sends `false` as `""`: *to verify*.) The WP plugin must `serialize()`/`igbinary_serialize()` in userland.
- **No phpredis compression options**: no `OPT_COMPRESSION`/`COMPRESSION_LZF/ZSTD/LZ4` setOption. GLIDE's own compression is a constructor option, and its on-wire format is GLIDE-specific (*to verify*: not readable by phpredis-compressed data and vice versa). With compression on, `set(..., ['IFEQ'=>..])` and `delIfEq()` are rejected. valkey_glide.stub.php:1110-1123,3567-3568, CHANGELOG.md:22.
- **OPT_PREFIX** is supported and applies to all key args, multi-key commands, EVAL/FCALL KEYS, queued batch commands and pub/sub channels. Replies are not unprefixed. valkey_glide.stub.php:377-389, CHANGELOG.md:70.
- **OPT_SCAN** semantics match phpredis numerically. The standalone iterator is `null|string &$iterator` (a string cursor, `"0"` at the end), while phpredis uses `?int`. valkey_glide.stub.php:3357-3378, common.h:443-448.
- **getLastError()/clearLastError()** are implemented. The message is recorded on failures and is not cleared by successes. valkey_glide.stub.php:639-655, CHANGELOG.md:101.
- **Error surfacing differs**: most data commands return `false` on any command error (connection and timeout included) and record `getLastError()` instead of throwing. valkey_glide_core_common.c:146-160. Some paths do throw `ValkeyGlideException`/`CircuitBreakerException` (valkey_glide_commands_common.h:67-95). phpredis throws `RedisException` on connection loss. *Per-command behaviour to verify.*
- **Methods missing** from the stubs (grep `public function NAME(`): `isConnected`, `getHost`, `getPort`, `getDBNum`, `getTimeout`, `getReadTimeout`, `getPersistentID`, `getAuth`, `getMode`, `auth`, `open`, `popen`, `swapdb`, `_serialize`, `_unserialize`, `_pack`, `_unpack`, `_compress`, `_uncompress`, and **`keys`** (only an example comment at valkey_glide.stub.php:3956). Standalone `ssubscribe`/`sunsubscribe` are TODO (valkey_glide.stub.php:3822,3891, valkey_glide.c:1771).
- **Signature differences** tracked by the project: hExpire/hPExpire/hExpireAt/hPExpireAt, hTtl/hPTtl/hExpireTime/hPExpireTime, hPersist, hGetEx, hSetEx (variadic fields; mode before fields). compatibility_check.php:172-194,392-401.
- `connect()` differences: `timeout` maps to the request timeout, and `retry_interval`/`read_timeout` are not implemented (§2). `pipeline()`/`multi()` buffer client-side and send on `exec()`. An empty exec returns `[]`. CHANGELOG.md:44.
- Other "not supported" / TODO strings found: `set` OK-string TODO (valkey_glide.stub.php:3394); mTLS via stream context is not supported (stub:505).

## 5. Valkey-specific / newer server features exposed

| Feature | API | Server | Source |
|---|---|---|---|
| Conditional SET | `set($k,$v,['IFEQ'=>$old])` | Valkey 8.1+ (*version to verify*) | valkey_glide.stub.php:3567-3568 |
| Conditional delete | `delIfEq($k,$v)` | Valkey 9.0 | valkey_glide.stub.php:1105-1133, CHANGELOG.md:73 |
| Hash field TTL | `hSetEx`, `hPSetEx`, `hGetEx`, `hGetDel`, `hExpire*`, `hPExpire*`, `hTtl`, `hPTtl`, `hExpireTime`, `hPersist` | Valkey 9.0 (*to verify*) | valkey_glide.stub.php:1767,1977-2168, CHANGELOG.md:75 |
| Multi-DB cluster | `database_id`, `select`, `move`, `copy` with DB | Valkey 9.0, `cluster-databases > 1` | valkey_glide_cluster.stub.php:401-404,707-711 |
| `sIsMemberIfExists` (SISMEMBER XX) | | Valkey 9.2 | valkey_glide.stub.php:3653-3669, CHANGELOG.md:96 |
| BGSAVE CANCEL | `bgSave($route,'CANCEL')` | Valkey 8.1+ | valkey_glide.stub.php:1409-1412 |
| AZ-affinity reads | `READ_FROM_AZ_AFFINITY*` + `client_az` | Valkey 8.0+ (*to verify*) | valkey_glide.stub.php:188-207 |
| Sharded pub/sub (cluster) | `ssubscribe/sunsubscribe/spublish` | 7.0+ | CHANGELOG.md:76 |
| JSON / Search modules | `json*`, `ft*` + builders in `Json/`, `Search/` | modules | valkey_glide.stub.php:5496+, CHANGELOG.md:114-116 |
| CLIENT CAPA (redirect) | **Not found** (grep `capa` gives no API) | n/a | — |

## 6. Gaps relevant to a WordPress object cache

1. **No built-in serializer.** The plugin must serialize in PHP. igbinary or msgpack works only through userland `igbinary_serialize()`, which needs ext-igbinary. Arrays and objects passed to `set()` return false. (§4)
2. **No prebuilt binaries.** PECL and PIE both compile Rust and the C extension at install time (rustup, cbindgen, protoc, protobuf-c, libffi). On shared hosting without shell or compiler access the extension is effectively **unavailable**. The plugin needs a fallback client (phpredis/Predis) or must refuse to activate. (§1)
3. **PHP floor 8.2**, and aliases need 8.3. No Windows support. musl is supported. ZTS is code-supported but missing from CI. (§1)
4. **Cannot coexist with phpredis' `Redis` class name** when using aliases. Prefer the native `ValkeyGlide` classes in a first-party plugin. (§4)
5. **No Sentinel** and no UDS option. Standalone HA relies on `NODE_DISCOVERY_MODE_DISCOVER_ALL` or a proxy (`_STATIC`). (§2)
6. **No `keys()` method.** Group flush and pattern delete must use `scan()` (standalone, string cursor) or the `ClusterScanCursor` loop (cluster, new cursor per page). (§3, §4)
7. **Cluster multi-key ops are non-atomic across slots.** MGET/MSET/DEL/UNLINK are split per slot and partial success is possible. Cluster `multi()` must be single-slot, so use hash tags (`{group}`) for atomic group ops. FLUSHALL/FLUSHDB cannot run inside a batch. (§3)
8. **Pipelines**: available and recently hardened, with no per-batch timeout/retry options. Errors inside a pipeline come back per command because `raise_on_error=false`. (§3)
9. **Client-side cache is TTL-only, without invalidation**, and covers only GET/HGETALL/SMEMBERS. Stale reads are possible across PHP-FPM workers, so it is unsafe for WP's coherent cache semantics unless the TTL is short. (§2.3)
10. **Compression is experimental** and GLIDE-specific. It disables IFEQ/DELIFEQ. Keep it off by default. (§4)
11. **Persistent clients** (`persistent_id` / `persistent: true`) avoid per-request connects and cluster discovery under FPM. Bound them with `valkey_glide.max_persistent_clients`. They are disabled when `address_resolver` is used. (§2)
12. **Error model**: commands mostly return `false` and set `getLastError()` rather than throw, so plugin failure detection must check return values. *To verify for timeouts.* (§4)
13. **Version churn**: 1.2.0 has many breaking fixes and crash fixes (CHANGELOG.md:5-61). Pin `>=1.2.0`.

Not checked: Rust core source (submodule absent), runtime behaviour (nothing was executed), and pecl.php.net/Packagist listing status.
