# WordPress object cache + Redis Object Cache (ROC): analysis for a Valkey/GLIDE-PHP drop-in RFC

Path abbreviations:
- `WP/` = `upstream/wordpress-develop`
- `RC/` = `upstream/redis-cache`

Sources as checked out:
- **WP:** trunk @ `f608a2c502`. `WP/src/wp-includes/version.php:19` says `7.3-alpha-65762-src`, not 7.1.x.
- **ROC:** branch `develop` @ `d9e103a`, header `Version: 3.0.2-dev` (`RC/redis-cache.php:6`, `RC/includes/object-cache.php:6`). It is 8 commits past tag `3.0.1` (`git log 3.0.1..HEAD`): mobile admin bar, FAQ edits, PHP 8.6 deprecation fix, and RedisArray AUTH (#653). The user's original brief named tag 2.8.0; per the later correction, these notes analyse develop/3.0.1. The changes that matter in 3.x are listed in B.13.
- **Live check:** the local `wordpress-valkey-1` container runs Valkey 9.2.1. `INFO server` returns `redis_version:7.2.4`, `server_name:valkey`, `valkey_version:9.2.1`. The local PHP container has phpredis 6.3.0.

---

## A. The WordPress object cache contract

### A.1 How the drop-in loads
- `WP/src/wp-settings.php:151` and `WP/src/wp-includes/ms-settings.php:109` call `wp_start_object_cache()`, which is defined at `WP/src/wp-includes/load.php:840`.
- On first init, if the filter `enable_loading_object_cache_dropin` (default true, added in 5.8.0, `load.php:857`) allows it:
  - Core does `require_once WP_CONTENT_DIR . '/object-cache.php'` (`load.php:867-868`).
  - Only if the drop-in defines `wp_cache_init()` does core call `wp_using_ext_object_cache( true )` (`load.php:870-872`).
  - Core then rebuilds hooks the drop-in added early (`WP_Hook::build_preinitialized_hooks`, `load.php:874-877`).
- Edge case: if `advanced-cache.php` already loaded the drop-in, core still sets the ext flag (`load.php:879-887`).
- If no external cache is active, core loads `wp-includes/cache.php` (`load.php:890-892`). It always loads `cache-compat.php` afterwards (`load.php:894`). The compat file only defines functions the drop-in has not.
- On re-init (not first), core calls `wp_cache_switch_to_blog( get_current_blog_id() )` if that function exists, otherwise `wp_cache_init()` (`load.php:901-905`).
- Core then registers these global groups (`load.php:907-933`): blog-details, blog-id-cache, blog-lookup, blog_meta, global-posts, image_editor, networks, network-queries, rss, sites, site-details, site-options, site-queries, site-transient, theme_files, translation_files, users, user-queries, user_meta, useremail, userlogins, userslugs.
- Core registers these non-persistent groups (`load.php:935`): `counts`, `plugins`, `theme_json`.
- `wp_using_ext_object_cache()` is a getter/setter for the global `$_wp_using_ext_object_cache` (`load.php:817-827`).
- Admin lists the drop-in as "External object cache" (`WP/src/wp-admin/includes/plugin.php:507`).

### A.2 Function API

Core implementations are in `WP/src/wp-includes/cache.php`, backed by `WP_Object_Cache` in `class-wp-object-cache.php`. Fallbacks in `cache-compat.php` are wrapped in `if ( ! function_exists() )`.

| Function | Since | cache.php | compat fallback (cache-compat.php) |
|---|---|---|---|
| `wp_cache_init()` | 2.0 | :21 | — |
| `wp_cache_add($key,$data,$group='',$expire=0)` | 2.0 | :41 | — |
| `wp_cache_add_multiple(array $data,$group,$expire)` | 6.0 | :62 | :29 (loops `wp_cache_add`) |
| `wp_cache_replace` | 2.0 | :84 | — |
| `wp_cache_set` | 2.0 | :108 | — |
| `wp_cache_set_multiple` | 6.0 | :129 | :60 (loops) |
| `wp_cache_get($key,$group,$force,&$found)` | 2.0 | :151 | — |
| `wp_cache_get_multiple($keys,$group,$force)` | 5.5 | :172 | :89 (loops) |
| `wp_cache_delete` | 2.0 | :190 | — |
| `wp_cache_delete_multiple(array $keys,$group)` | 6.0 | :209 | :116 (loops) |
| `wp_cache_incr` / `wp_cache_decr` `($key,$offset=1,$group)` | 3.3 | :229 / :249 | — |
| `wp_cache_flush()` | 2.0 | :265 | — |
| `wp_cache_flush_runtime()` | 6.0 | :280 | :140. Without `flush_runtime` support it calls `_doing_it_wrong` and returns false; otherwise it calls `wp_cache_flush()` |
| `wp_cache_flush_group($group)` | 6.1 | :298 | :170. Without `flush_group` support it calls `_doing_it_wrong` and returns false |
| `wp_cache_supports($feature)` | 6.1 | :314 | :198 (always false) |
| `wp_cache_close()` | 2.0 | :342 | — |
| `wp_cache_add_global_groups($groups)` | 2.6 | :356 | — |
| `wp_cache_add_non_persistent_groups($groups)` | 2.6 | :369 | — |
| `wp_cache_switch_to_blog($blog_id)` | 3.5 | :385 | :330 (**new in 7.0**, see A.3) |
| `wp_cache_reset()` | 3.0, deprecated 3.5 | :409 | — |
| `wp_cache_get_salted` / `set_salted` / `get_multiple_salted` / `set_multiple_salted` | 6.9 | — | :214 / :244 / :269 / :303 (compat-only wrappers that store `['data'=>…,'salt'=>…]`) |

- **Exact `wp_cache_supports()` feature names** (`cache.php:316-321`): `add_multiple`, `set_multiple`, `get_multiple`, `delete_multiple`, `flush_runtime`, `flush_group`. Any other name returns false.
- Core callers of `wp_cache_supports('flush_group')`: `WP/src/wp-includes/ai-client/adapters/class-wp-ai-client-cache.php:113` (7.0 AI client cache `clear()`).
- Salted getters are used by the query classes, for example `class-wp-query.php:3287`, `class-wp-term-query.php:797`, `class-wp-comment-query.php:467/1072`, `class-wp-user-query.php:836`, `class-wp-site-query.php:367`, `class-wp-network-query.php:269`, `canonical.php:1025`. The effect is stable keys that get overwritten in place, instead of one key per `last_changed` value (commit `e3ba953a67`, trunk@60697; no ticket number in the commit body). Fewer orphaned keys means less pressure on eviction.
- `wp_suspend_cache_addition()` is at `WP/src/wp-includes/functions.php:6639`. The `last_changed` helpers are at `functions.php:8427/8445`.

### A.3 Multisite
- In the core class, the key prefix is `"{blog_id}:"` for non-global groups when `is_multisite()` (`class-wp-object-cache.php:83-84`, `:219-220`). `switch_to_blog()` resets that prefix (`:610-612`).
- `switch_to_blog()` and `restore_current_blog()` call `wp_cache_switch_to_blog()` (`WP/src/wp-includes/ms-blogs.php:542`, `:591`).
- New in 7.0 (#23290): a compat `wp_cache_switch_to_blog()` calls `$wp_object_cache->switch_to_blog()` if the method exists, else `wp_cache_switch_to_blog_fallback()` (`cache-compat.php:330-345`, `ms-blogs.php:615+`). The fallback re-inits the cache and restores `global_groups` (it accepts either keyed or numeric arrays, `d45dc6b673`) plus `no_mc_groups`/`cache` keys.
- Implication: a drop-in must implement `switch_to_blog()` and expose a public `global_groups` property.
- Global groups (A.1) must not carry a blog prefix. Everything else must.

### A.4 Core features that check for a persistent object cache
Every check below uses `wp_using_ext_object_cache()`.

**Site Health test `persistent_object_cache`:**
- Registered only when `wp_get_environment_type() === 'production'` (`WP/src/wp-admin/includes/class-wp-site-health.php:2979`, `:2987-2990`).
- Test method: `get_test_persistent_object_cache()` at `:2558`. It returns "good" when an external cache is in use (`:2593`).
- Filters:
  - `site_status_persistent_object_cache_url` (`:2567`)
  - `site_status_persistent_object_cache_notes` (`:2628`)
  - `site_status_should_suggest_persistent_object_cache` (short-circuit, `:3767`)
  - `site_status_persistent_object_cache_thresholds` (`:3784`). Defaults: alloptions_count 500, alloptions_bytes 100000, comments/options/posts/terms/users 1000. Multisite always suggests (`:3772`).
  - `site_status_available_object_cache_services` (`:3859`)
- Detected service extensions are hard-coded as APCu, `redis`, `relay`, `memcache`, `memcached` (`:3836-3845`). **No `valkey_glide` entry.** A GLIDE plugin would add one through `site_status_available_object_cache_services`.

**Transients:**
- Stored in the object cache, not in options, when an ext cache is in use (`WP/src/wp-includes/option.php:1395`, `:1457`, `:1541`, `:2526`, `:2590`, `:2671`).
- `delete_expired_transients()` does nothing unless `$force_db` (`option.php:1641`). TTL handling therefore moves entirely to the server.

**Other:**
- Cron lock re-fetch: `WP/src/wp-cron.php:66`.
- Split-query heuristic: `class-wp-query.php:3395`.
- `dirsize_cache` expiration: `functions.php:9221`, `:9258`.
- `WP_Network`: `class-wp-network.php:369`.

### A.5 Recent core changes (from `git log -- src/wp-includes/cache*.php class-wp-object-cache.php` plus a grep on messages)
- `cc80c3a34d` (2026-08-26): Cache API treats an unusable cached value as a miss (`WP_Site`/`WP_Network`/`WP_Post`/`WP_Comment`/`WP_Term::get_instance`). Refetched rows are now written with `wp_cache_set` instead of `add` (Fixes #65962, trunk@63354). The lesson: never return non-objects from corrupted or mis-serialized data.
- `6f2091196e`, `d45dc6b673`, `530fe2e551` (2026-02/03): `wp_cache_switch_to_blog()` fallback (#23290, #64238).
- `13eac41110` (2026-01-30): Site Health threshold test tweaks (tests only).
- `e3ba953a67` (2025-08-31): salted query-cache helpers (6.9).
- `0aa29fd973` (2025-04-29): `$expire` is always passed as int (#63364).
- `87a5738363`: `wp_ai_client_cache_group` filter (#65127).
- Older: `832b6c35f3` `wp_cache_supports` (#56605), `40768e4ebe` `flush_group` (#4476), `c98f4c04db` `flush_runtime` (#55080), `4689322d44` `*_multiple` (#54574), `d4d78e4ae7` `get_multiple` (#20875).

---

## B. Redis Object Cache plugin (develop / 3.0.1)

### B.1 File layout
- `RC/redis-cache.php`: bootstrap. Defines `WP_REDIS_FILE/BASENAME/PLUGIN_DIR/PLUGIN_PATH/VERSION` (`:22-33`) and registers `wp redis` CLI (`:39-46`; skipped when Object Cache Pro is present).
- `RC/includes/object-cache.php` (3246 lines): the drop-in. Defines `wp_cache_*` functions (`:31-355`) and `class WP_Object_Cache` (`:357+`). The whole file is wrapped in `if ( ! WP_REDIS_DISABLED )` (`:19`), so when disabled core falls back to its own runtime cache.
- `RC/includes/class-plugin.php`: admin, drop-in lifecycle, notices, admin bar, transients cleanup.
- `RC/includes/class-predis.php`: standalone Predis helper, used only for FLUSHDB/probe outside the drop-in.
- `RC/includes/class-metrics.php`: metrics stored in Redis.
- `RC/includes/cli/class-commands.php`: WP-CLI.
- `RC/includes/diagnostics.php`: diagnostics text.
- `RC/includes/class-qm-*.php`, `RC/includes/ui/*`: Query Monitor panel and settings tabs.
- `RC/dependencies/`: bundled Predis 2.4.1 (`dependencies/predis/predis/src/Client.php:56`) and Credis.

### B.2 Drop-in install and update
- **Enable** (admin action, `class-plugin.php:927-936`): copy `includes/object-cache.php` to `WP_CONTENT_DIR/object-cache.php` via `WP_Filesystem`, then `(new Predis())->flush()`, which is a **full FLUSHDB** (`class-predis.php:161-210`).
- **Disable:** delete the file (`:963`), then flush.
- **Deactivation:** flush and delete (`:1574-1590`).
- **Validation:** compares the `Plugin URI` header of the installed drop-in with the bundled one (`:495-517`). Filter: `redis_cache_validate_dropin`.
- **Outdated check:** compares `Version` headers (`:524-537`).
- **Auto-update** on `admin_init` → `shutdown` (`:92`, `:1500-1509`). Opt out with `WP_REDIS_DISABLE_DROPIN_AUTOUPDATE`. The write test is at `:1427+`. `DISALLOW_FILE_MODS` is respected unless `WP_REDIS_DISABLE_DROPIN_MODS_CHECK` (`:1414`).
- After a successful enable, it deletes all DB transients through `redis_object_cache_enable` → `maybe_delete_transients` (`:126`, `:1198-1258`).
- It disables competing object caches: `perflab_disable_object_cache_dropin`, `w3tc_config_item_objectcache.enabled`, LiteSpeed (`:132-134`, `:1662`).
- ROC maintainer position (PR #635): the full FLUSHDB in the helper is intentional; selective flush is deprecated.

### B.3 Clients (`WP_REDIS_CLIENT`)
- `determine_client()` (`object-cache.php:605-616`):
  - Default is `predis`. It becomes `phpredis` if `class_exists('Redis')`.
  - Value is lower-cased; `pecl` maps to `phpredis`.
- Dispatch (`:543-555`): `phpredis`, `relay`, `credis` (deprecated, triggers `E_USER_DEPRECATED`, `:1052`), and `predis`/anything else.
- README documents `phpredis`, `predis`, `relay` (`RC/README.md:42`).
- **Compatibility hazard:** `class_exists('Redis')` becomes true when GLIDE's `ValkeyGlide::registerPHPRedisAliases()` is called (GLIDE README, PHP ≥ 8.3). ROC would then pick `phpredis` and call phpredis-style `connect(host,port,…)`. GLIDE's constructor and connect take named `addresses:` arrays, so this is likely incompatible. To verify.

### B.4 Connection modes
- **Standalone** phpredis/Relay (`:793-851`, `:874-938`):
  - Uses `connect`, or `pconnect` when `WP_REDIS_PERSISTENT` (persistent id defaults to `wp-db{N}`, `:725-731`).
  - Schemes: `tls://` (with `WP_REDIS_SSL_CONTEXT` as `others.stream`), and `unix` (`WP_REDIS_PATH`, port -1).
  - Then `auth()` and `select()` only if database ≠ 0.
- **Shards** (`WP_REDIS_SHARDS`):
  - phpredis only, via `RedisArray` with `auth` option (`:751-759`).
  - Predis treats it as a plain server array (`:962-964`).
  - Relay and Credis throw (`:869`, `:1095`).
- **Cluster** (`WP_REDIS_CLUSTER`):
  - phpredis: `new RedisCluster(name)` when given a string (php.ini named cluster), else `new RedisCluster(null, seeds, timeout, read_timeout, persistent, auth, ssl)` (`:760-791`).
  - Predis: `options['cluster']='redis'` (`:973-976`).
  - Relay throws "Relay does not cluster connections" (`:871`).
  - Credis uses `Credis_Cluster`.
  - Seed URLs are normalised by `build_cluster_connection_array()` (`:3191-3223`), which respects `WP_REDIS_SCHEME`.
- **Replication** (`WP_REDIS_SERVERS`, Predis only): `options['replication']='predis'` (`:969-972`). Credis also handles it.
- **Sentinel** (`WP_REDIS_SENTINEL` service name plus `WP_REDIS_SERVERS` sentinel list): Predis `replication=sentinel` (`:965-968`). Credis supports a single sentinel only (`:1101-1106`).
- **Ping on connect:**
  - Cluster: `ping($connectionId)`, or Predis `getClientBy('id',…)->ping()` (`:557-565`).
  - Standalone: `ping()` (`:566`).
- **INFO is lazy since 3.0.1** (`redis_version()` `:1244-1254`, PR #640).
- **No read-from-replica in cluster mode.** Issue #573: the maintainer says Object Cache Pro offers it. Issue #88: read-only endpoints "can't be used".

### B.5 Every `WP_REDIS_*` constant
Locations are first-use file:line. Meanings come from `RC/README.md:34-85` unless noted.

| Constant | Default | Meaning | Where |
|---|---|---|---|
| `WP_REDIS_HOST` / `PORT` / `PATH` / `SCHEME` | 127.0.0.1 / 6379 / – / tcp | endpoint (`tcp`, `tls`, `unix`) | `object-cache.php:625-664` (generic `WP_REDIS_%s` loop) |
| `WP_REDIS_DATABASE` | 0 | `SELECT` index | same |
| `WP_REDIS_PASSWORD` | – | string, or `[user, pass]` ACL array; empty is ignored | `:666-677`, `:689-712` |
| `WP_REDIS_USERNAME` | – | ACL user (3.0 fixed it for phpredis/Relay) | `:705` |
| `WP_REDIS_TIMEOUT` / `READ_TIMEOUT` | 1 / 1 | connect / read timeout in seconds | `:625-664` |
| `WP_REDIS_RETRY_INTERVAL` | null | ms between retries (phpredis) | same |
| `WP_REDIS_PERSISTENT` | false | true or a pool-id string (**3.0**) | `:725-731` |
| `WP_REDIS_SSL_CONTEXT` | [] | TLS stream context | `:776`, `:813`, `:1018-1024` |
| `WP_REDIS_CLIENT` | auto | phpredis, predis, relay, credis | `:605-616` |
| `WP_REDIS_CLUSTER` | – | seed array or named-cluster string | `:557`, `:760`, `:973` |
| `WP_REDIS_SHARDS` | – | RedisArray shards | `:751`, `:962` |
| `WP_REDIS_SERVERS` | – | replication or sentinel servers | `:966`, `:969` |
| `WP_REDIS_SENTINEL` | – | sentinel service name | `:965` |
| `WP_REDIS_PREFIX` | – | key prefix. Also read from `getenv` (`:233-235`), from `WP_CACHE_KEY_SALT` (`:242-244`), and set automatically on Cloudways (`:247-249`) | `:2757` |
| `WP_CACHE_KEY_SALT` | – | deprecated alias of PREFIX | `:242` |
| `WP_REDIS_SELECTIVE_FLUSH` | false | flush only `PREFIX*` via Lua SCAN. "Unsupported", deprecated per maintainer | `:237`, `:1805` |
| `WP_REDIS_MAXTTL` | 0 | cap on TTL; also applied when TTL is 0 (`validate_expiration`) | `:2939-2951` |
| `WP_REDIS_IGBINARY` | false | igbinary serialize (requires ext) | `:535` |
| `WP_REDIS_SERIALIZER` | — | **removed in 2.7.0** (CHANGELOG.md:48). There is no client-side `OPT_SERIALIZER` or compression anywhere | — |
| `WP_REDIS_GLOBAL_GROUPS` | built-in list | replaces default global groups | `:519-521` |
| `WP_REDIS_IGNORED_GROUPS` | [] | runtime-only groups | `:525` |
| `WP_REDIS_UNFLUSHABLE_GROUPS` | [] | groups skipped by flush ("unsupported") | `:529` |
| `WP_REDIS_GRACEFUL` | false | log instead of die on errors ("unsupported") | `:252` |
| `WP_REDIS_FLUSH_TIMEOUT` | 5 | read timeout during flush | `:1683` |
| `WP_REDIS_DISABLE_GROUP_FLUSH` | false | `flush_group()` → full `flush()` | `:1878-1880` |
| `WP_REDIS_DISABLED` | false | bypass the drop-in | `object-cache.php:19`, `class-plugin.php:547` |
| `WP_REDIS_DISABLE_METRICS` / `METRICS_MAX_TIME` | false / 3600 | metrics | `class-metrics.php:95`, `:119` |
| `WP_REDIS_DISABLE_ADMINBAR` / `DISABLE_MOBILE_ADMINBAR` (unreleased) | false | admin bar | `class-plugin.php:741`, `:759` |
| `WP_REDIS_DISABLE_BANNERS` / `DISABLE_DROPIN_BANNERS` | false | promo/notice banners | `:392`, `:702` |
| `WP_REDIS_DISABLE_COMMENT` | false | HTML footer comment | `:1186` |
| `WP_REDIS_DISABLE_DROPIN_CHECK` / `DROPIN_AUTOUPDATE` / `DROPIN_MODS_CHECK` | false | drop-in write test / auto-update / `DISALLOW_FILE_MODS` override | `:1443`, `:1501`, `:1415` |
| `WP_REDIS_MANAGER_CAPABILITY` | – | capability to manage (filter `redis_cache_manager_capability`) | `:1633` |
| `WP_REDIS_CHART_COLOR` / `LOAD_APEXCHARTS` | – / true | admin chart (3.0) | `:388`, `:427` |
| `WP_REDIS_PLUGIN_PATH` | plugin dir | drop-in uses it to find bundled Predis | `object-cache.php:950` |
| `WP_REDIS_TRACE` | — | added in an old version (CHANGELOG.md:313), **no longer referenced in code** (grep). To verify | — |
| `WP_REDIS_DIR` | — | renamed to `WP_REDIS_PLUGIN_DIR` (CHANGELOG.md:238) | — |

### B.6 Key schema and serialization
- **Key format:** `"{PREFIX}{blog_or_global_prefix}:{group}:{key}"` (`fast_build_key`, `object-cache.php:2751-2762`).
  - `:` inside key and group parts is replaced with `-` (`:2770-2772`).
  - Single site: both prefixes are `$table_prefix`.
  - Multisite: global prefix is `''` and blog prefix is `$blog_id` (`:577-581`).
  - `switch_to_blog()` sets `blog_prefix = (int) $id` (`:2877-2885`).
- **No hash tags.** Keys spread across all slots. That balances load, but every multi-key operation is cross-slot.
- **Serialization** (`maybe_serialize`/`maybe_unserialize`, `:2959-3011`): PHP `serialize()` for arrays and objects; scalars stored raw. With `WP_REDIS_IGBINARY`, everything goes through `igbinary_serialize`. Objects are cloned on write and read. **No compression option.**
- **incr/decr:** native `INCRBY` without igbinary. With igbinary it does GET + PTTL + SET PX, which is not atomic (`:2537-2561`, `:2616-2640`).
- `add_global_groups()` adds groups as *ignored* (runtime-only) when not connected (`:2892-2902`). `handle_exception()` makes all global groups runtime-only (`:3091-3095`). After an error, the plugin dies unless graceful (`:3110-3112`); a custom `wp-content/redis-error.php` is supported (`:3142`).
- `wp_cache_supports()` returns true for all six features (`object-cache.php:31-44`).

### B.7 Multi-key operations
- **`get_multiple`:** one `MGET` of all keys not already in the runtime cache (`:2236-2241`).
  - phpredis `RedisCluster::mget`: phpredis splits by slot internally. To verify on 6.3.
  - **Predis cluster:** throws `NotSupportedException "Cannot use 'MGET' with redis-cluster"` when keys span slots (`dependencies/predis/predis/src/Connection/Cluster/RedisCluster.php:360-365`, `Cluster/ClusterStrategy.php:64`, `:258-267`). `handle_exception` then marks Redis as disconnected for the request, or dies.
- **`set_multiple`, `add_multiple`, `delete_multiple`:**
  - Only use `$redis->pipeline()` if `method_exists($redis,'pipeline')` (`:1287-1293`, `:1575-1580`, `:2392-2397`).
  - The pipelines are SET/SETEX, SET NX [EX], DEL, run with `exec()`/`execute()` (`:1319-1366`, `:1604-1617`, `:2428-2465`).
  - **phpredis `RedisCluster` has no `pipeline()`.** Checked in the container: `method_exists('RedisCluster','pipeline') === false`; `multi` and `mget` exist. So on a phpredis cluster these operations fall back to N sequential round-trips.
  - Relay `pipeline()` returning false caused fatals (#628, fixed in 3.0.0 per CHANGELOG "bulk cache methods leaving the connection stuck in pipeline mode", to verify).

### B.8 Flush, flush_group and selective flush
- **`flush()`** (`:1798-1870`):
  - With `PREFIX` and `SELECTIVE_FLUSH`: runs a Lua script.
  - Cluster: `FLUSHDB` per primary. phpredis uses `$redis->flushdb($master)` over `_masters()`; Predis iterates `getIterator()` (`:1815-1829`).
  - Otherwise: plain `FLUSHDB` (`:1833`). Note this is FLUSHDB, not FLUSHALL.
- **`flush_group($group)`** (`:1877-1933`):
  - Always uses a Lua SCAN+DEL script with pattern `{prefix}{blog}:{group}:*`. On multisite non-global groups it becomes `*:{group}:` for all blogs (`:1884-1888`).
  - Unflushable groups return false.
  - With `WP_REDIS_DISABLE_GROUP_FLUSH` it falls back to a full flush.
- **Lua scripts** (`lua_flush_closure` `:1977-2010`, `lua_flush_extended_closure` `:2017-2073`):
  - Loop `redis.call('SCAN', cur, 'MATCH', '<salt>*')` + `redis.call('del', v)` inside one EVAL, with `numkeys=0`.
  - The extended version passes unflushable patterns as KEYS[].
  - Prepends `redis.replicate_commands()` only for server versions 3.2 to below 5 (`:2001-2003`). The version comes from `redis_version`.
  - Effect: one EVAL walks the entire node keyspace and blocks the server (single-threaded) for the whole scan. Issue #420: 35M keys took more than 6.7 s ("Slow script detected"), and Sentinel failed over.
- **Execution targets** (`execute_lua_script*`, `:1672-1790`):
  - Standalone: the script runs with read timeout set to `WP_REDIS_FLUSH_TIMEOUT`.
  - Shards: runs per RedisArray host.
  - **Cluster + phpredis:** for each `_masters()` entry it opens `new Redis()` and calls `connect($host,$port,0,null,0,$flushTimeout)` **with no AUTH, no TLS, no persistent options** (`:1773-1776`). This breaks on ACL/TLS clusters such as ElastiCache Serverless (#569, #641, both closed NOT_PLANNED).
  - Cluster + Predis: runs per primary via `getIterator()`.
- **Cluster semantics:** SCAN is per node, so per-primary execution is required. The script DELs keys it never declared in KEYS. In cluster mode, a no-shebang (compat-mode) EVAL that touches undeclared keys in several slots on one node may hit cross-slot or "non-local key" checks depending on server version and flags. To verify on Valkey 8/9 cluster.
- **Valkey detection:** `redis_version` reads `INFO.redis_version` (`:1214-1218`). On Valkey this is the fixed compatibility value `7.2.4`, so `wp redis status` shows "Redis Version: 7.2.4" against Valkey 9.2.1 (confirmed live). It never reads `valkey_version` or `server_name`. The version gate only matters for 3.2 to below 5, so it is harmless for scripts but misleading in diagnostics.

### B.9 Metrics and diagnostics
- **Metrics:**
  - On every request `shutdown`: one `ZADD` of a PHP-serialized `Metrics` object into `{prefix}:redis-cache:metrics`, a global-group key (`class-metrics.php:85`, `:131-139`, `:212-225`).
  - `ZRANGEBYSCORE` for charts (`:166-205`).
  - `ZREMRANGEBYSCORE` via cron `rediscache_discard_metrics` (`:233-247`).
  - That is one extra write per page view plus a hot single-slot key. Disable with `WP_REDIS_DISABLE_METRICS`.
- **Counters:** `cache_hits/misses/calls/time/bytes` (`object-cache.php:470-505`), reported through `info()` and `stats()` (`:2675-2725`).
- **Diagnostics** (`includes/diagnostics.php`): Status, Client, Drop-in, Ping, errors, extension versions (PhpRedis/Relay/Predis/Credis, `:44-47`), "Redis Version" (`:54`), prefixes, timeouts, and all relevant constants.
- **Hooks:**
  - `redis_object_cache_get`, `_get_multiple`, `_set`, `_delete`, `_flush`, `_flush_group`, `_error`, `_enable`, `_disable`, `_update_dropin`
  - Filters: `redis_cache_expiration`, `redis_object_cache_get_value`, `redis_cache_add_non_persistent_groups` (`object-cache.php:1331`, `:2083-2165`, `:2286-2309`, `:1865`, `:1925`, `:3107`, `:2915`).
- **Query Monitor** collector: `class-qm-collector.php`. It lists object-cache extensions without GLIDE (`:114-122`).

### B.10 WP-CLI (`RC/includes/cli/class-commands.php`)
- `wp redis status` (`:34`, prints diagnostics.php)
- `wp redis enable` (`:50`)
- `wp redis disable` (`:106`)
- `wp redis update-dropin` (`:155`)
- Enable and update do a full flush through the Predis helper `flushOrFail()` (`:194-201`). This path used to break on Predis cluster (`_MASTERS` not registered, #514/#527; fixed in #509/#529).
- `wp cache flush` is core WP-CLI and calls `wp_cache_flush()`.

### B.11 Admin UI
- Settings page under Settings or Network Settings, with tabs Overview, Metrics, Diagnostics (`class-plugin.php:148`, `:186-200`).
- Also: dashboard widget (`:212`), admin-bar flush node (`:740+`), AJAX `roc_flush_cache` and `roc_dismiss_notice` (`:118-119`).
- Object Cache Pro promotion and "meets Pro requirements" box (`ui/settings.php:108-120`).

### B.12 Relay specifics
- Standalone only. Shards and cluster throw (`object-cache.php:869-871`).
- Same connect/auth/select path as phpredis (`:874-938`).
- README says each install **must** use its own DB and a unique prefix, and recommends igbinary (`README.md:137-152`).
- Plugin code does not configure Relay's client-side cache.

### B.13 What is new in 3.x (CHANGELOG.md:3-35)
- 3.0.0: `WP_REDIS_PERSISTENT`, `WP_REDIS_CHART_COLOR`, `WP_REDIS_LOAD_APEXCHARTS`, Predis 2.4.1 bundled with v3 allowed, `wp_cache_replace()` fix, bulk-method pipeline-stuck fix, ACL username fixes for phpredis/Relay/shards/cluster diagnostics, `WP_REDIS_DISABLED` shown in UI.
- 3.0.1: lazy `INFO` (#639/#640), skip `SELECT 0` when probing (#644), CSP nonce, lower metrics memory, `WP_REDIS_DISABLE_DROPIN_MODS_CHECK`, shard group-flush fix.
- Unreleased (develop): mobile admin bar plus `WP_REDIS_DISABLE_MOBILE_ADMINBAR`, PHP 8.6 Predis fix, `WP_REDIS_SHARDS` auth (#653).
- readme: Requires at least 4.6, Tested up to 7.1, Requires PHP 7.2 (`RC/readme.txt:5-7`).

### B.14 Valkey mentions
- `grep -ri valkey` outside `.git` and `dependencies/` finds **nothing** in ROC code, docs or changelog.
- The only hits are in bundled Predis (`dependencies/predis/predis/README.md:10`, `composer.json:4`: "Redis/Valkey client").

### B.15 What breaks or is suboptimal on a Valkey cluster (ElastiCache/MemoryDB/self-hosted)
1. **Cross-slot MGET:** fatal or disconnect under Predis (B.7). Under phpredis it relies on client-side splitting (to verify). Issue #558 (ElastiCache Serverless, CROSSSLOT).
2. **No pipelining on phpredis `RedisCluster`:** `*_multiple` degrade to N round-trips (B.7).
3. **Flush and group flush:**
   - Each per-node Lua SCAN blocks that primary for the full keyspace walk.
   - The phpredis cluster path reconnects without AUTH or TLS (`object-cache.php:1774-1775`).
   - The helper path always runs FLUSHDB on every primary, which wipes every tenant sharing the cluster (cluster has DB 0 only; #642 asked for prefix-scoped invalidation and was told to use Sentinel or Object Cache Pro).
4. **ElastiCache Serverless / prefix ACLs:** SCAN/KEYS may be restricted (#596 asked for a "serverless workaround" and was closed in favour of #627). FLUSHDB may be disallowed by ACL. To verify for Serverless.
5. **No replica reads or AZ affinity** (#573, #88).
6. **Version reporting** reads `redis_version` and gets 7.2.4 (B.8).
7. **Per-request PING plus a metrics ZADD to a single hot key.**
8. **Relay** cannot do cluster at all.
9. Non-atomic igbinary `incr`.

---

## C. GitHub (read-only `gh search issues` / `gh pr list --search` / `gh issue view`)

### C.1 rhubarbgroup/redis-cache issues and PRs
"TK" is tillkruss, the maintainer. "yatsukhnenko" is a collaborator.

| # | Type | State | Title | Gist of the maintainer response |
|---|---|---|---|---|
| 573 | issue | closed | Cluster Mode reads sent only to the Master Shard | Reporter on ElastiCache Valkey 8.0.1 (`server_name:valkey`). TK: raise it with phpredis; Object Cache Pro supports replica reads (`none`/`error`/`distribute`). |
| 558 | issue | closed (not planned) | CROSSSLOT … AWS ElastiCache Redis OSS | Serverless is cluster-only. TK first said "cluster mode is overkill, disable it". User fixed it by patching SSL options into cluster connections, which led to #614/#615. |
| 569 | issue | closed (not planned) | `execute_lua_script_on_cluster` doesn't support authentication | TK: selective flush is deprecated and unsupported; PRs welcome. |
| 641 | issue | closed (not planned) | ROC 3.0.0: authenticated PhpRedis Cluster selective flush reconnects without AUTH | TK: "Selective flushing is a deprecated feature." |
| 642 | issue | closed (not planned) | Namespace flushing for shared DB0 and strict prefix ACLs without keyspace scans | TK: use Sentinel, or Object Cache Pro, which supports sharing a single DB. |
| 596 | PR | closed | WP_REDIS_SERVERLESS_WORKAROUND (AWS Valkey serverless, tenant prefixes; scan/keys not working) | TK asked for details, then closed in favour of #627. |
| 627 | issue | closed | persistent connection parameter never used in `connect_using_phpredis()` | Reporter: ElastiCache Serverless Valkey + TLS + ACL connect cost measured in New Relic. TK asked for a PR; shipped as `WP_REDIS_PERSISTENT` in 3.0.0 (PR #633). |
| 639 | issue | closed | Skip the per-request PING + full INFO | Reporter runs Valkey 9.1, one ACL user per site. TK: `INFO SERVER` only is risky across clients; made INFO lazy instead (#640, 3.0.1). |
| 628 | issue | closed | Relay: `pipeline()` returns false in `*_multiple_at_once` → fatal | Acknowledged and fixed. |
| 632 | issue | closed | `persistent` built but unused except on PhpRedis clusters | Folded into the 3.0.0 persistent work. |
| 614 / 615 | issue / PR merged | closed | Predis: `WP_REDIS_SSL_CONTEXT` not merged into cluster nodes | Fixed in 2.8.0. |
| 635 | PR | closed | Respect `WP_REDIS_PREFIX` when flushing via Predis helper | TK: the full FLUSHDB is intentional; selective flush has been deprecated for years. |
| 543 | issue | closed | `wp cache flush` breaks with cluster/replication on 2.5.3 (Predis) | Fixed through #541/#544. A Sentinel read-distribution regression followed; TK: "outside the scope I can provide support for", PRs welcome. |
| 514, 527 | issue | closed | ``Command `_MASTERS` is not a registered Redis command`` (Predis cluster, CLI) | Fixed by #509/#529. TK's interim advice: use phpredis. |
| 519 | issue | closed | `wp_cache_flush_group` fails on 2.5.2 | Fixed (details not pulled, to verify). |
| 420 | issue | closed | Flushing in keys/scan mode on Sentinel causes failover (long script) | 35M keys. TK: Lua SCAN does not scale; discussed prefix-versioned invalidation with short TTL; moved to email (Object Cache Pro customer). |
| 88 | issue | closed | Use AWS cluster with read-only replicas | TK: read-only endpoints can't be used; the business version would support it. |
| 337, 331, 148, 412, 311 | issue | closed | Predis cluster connection ID / PING not supported / RedisCluster AUTH / ACL username / cluster params | Historical cluster-support fixes. |
| 529, 509, 546, 518, 532, 491 | PR merged | — | Predis cluster flush fix; `WP_REDIS_FLUSH_TIMEOUT`; `WP_REDIS_SCHEME` for cluster; SSL context for clusters; `WP_REDIS_DISABLE_GROUP_FLUSH`; flush timeouts | Ongoing patching of flush and cluster edge cases. |

- Searches for `glide`, `"cluster flush"`, `"flush cluster"` returned **0** issues and PRs.
- `valkey` hits (#573, #596, #597, #627, #628, #639) mention Valkey only in body text. None asks for official Valkey support, and none got a Valkey-specific maintainer statement.
- `"availability zone"` only hit #573.

### C.2 Existing WordPress plugins and repos targeting Valkey
From `gh search repos`; "pushed" is the last push date.

| Repo | ★ | Last push | What |
|---|---|---|---|
| MilliPress/MilliCache | 79 | 2026-11-09 | **Full-page** cache on Redis/Valkey, not an object cache |
| mincemeat-id/object-cache | 0 | 2026-08-08 | Redis/Valkey object-cache drop-in on phpredis |
| AceMedia/Ace-Redis-Cache | 0 | 2026-11-23 | Redis caching plugin (Valkey only in readme) |
| onepush-dev/wordpress | 0 | 2026-10-19 | Railway WP 7.1 template, phpredis + Valkey object cache |
| zerops-recipe-apps/wordpress-app | 0 | 2026-10-12 | Zerops WP recipe with Valkey object cache |
| webstudiobond/wordpress-docker | 2 | 2026-11-21 | Hardened stack incl. Valkey |
| sitepilot/stack | 2 | 2025-02-28 | LXC stack for WP/Laravel incl. Valkey |
| derrickschoen/valkey-glide-compat | 0 | 2026-02-25 | phpredis-compatible wrapper for the `valkey_glide` extension (not WP-specific) |
| valkey-io/valkey-glide-php | 36 | 2026-11-26 | GLIDE-PHP. Latest releases v1.2.0 (2026-11-17), v1.2.1 drafted |

- **No GLIDE-based WordPress object cache found.**
- No Valkey-first object-cache plugin has meaningful adoption (all ≤ 2★, except MilliCache, which is page cache).
- Queries `"wordpress valkey-glide"` and `"object-cache valkey"` (quoted) returned 0.

### C.3 GLIDE-PHP capabilities relevant to the design
From the repo README and `valkey_glide*.stub.php` on the default branch. Verify against the pinned release.
- **Cluster-aware commands:** MGET, MSET, DEL, FLUSHALL across slots, plus Cluster Scan via `ClusterScanCursor` (README "Key Features"; `valkey_glide_cluster.stub.php:1171`, `:1176`, `:753`, `:1459`).
- **Batching:** `ValkeyGlideCluster::pipeline()` and `multi()` exist (`:1186`, `:1191`), unlike phpredis `RedisCluster`.
- **Routed commands:** `flushDB(route, async)`, `flushAll(route, async)`, `info(route, …sections)`, `ping(route)` (`:815`, `:820`, `:1111`, `:1248`). `eval`, `evalsha`, `fcall` (`:1969-1989`).
- **Constructor options** (`:340-440`): `addresses`, `use_tls`, `credentials` (incl. IAM for ElastiCache/MemoryDB, README `:339-358`), `read_from` (`READ_FROM_PRIMARY`, `PREFER_REPLICA`, `AZ_AFFINITY`, `AZ_AFFINITY_REPLICAS_AND_PRIMARY`, `AZ_AFFINITY_ALL_NODES`; `valkey_glide.stub.php:174-207`), `client_az`, `request_timeout`, `reconnect_strategy`, `lazy_connect`, `database_id`, `compression` (zstd/lz4, experimental), `client_side_cache`, `circuit_breaker`, `lib_name`, `client_info_tag`.
- **No phpredis-style `OPT_SERIALIZER`.** Option value 1 is deprecated, and 8 is `OPT_REPLY_LITERAL` (`valkey_glide_cluster.stub.php:188-200`). Serialization must happen in PHP.
- Supports PHP 8.2-8.6. phpredis aliases need PHP ≥ 8.3. Engine support: Valkey 7.2-9.0, Redis 6.2-7.2 (README tables).
- Persistence across PHP-FPM requests (is the connection reused per worker?): **to verify**. This is the key performance question for a per-request PHP model.

---

## D. Design implications for a Valkey/GLIDE drop-in

1. **Implement the whole contract natively.**
   - Implement every `wp_cache_*` from A.2, including `flush_runtime`, `flush_group`, all `*_multiple`, `switch_to_blog`, `add_global_groups`, `add_non_persistent_groups`, `incr`/`decr`, `close`.
   - `wp_cache_supports()` returns true for the six names exactly.
   - Leave the salted helpers to core compat, which builds them on `get_multiple`/`set_multiple`.
   - Expose public `global_groups`, `cache`, `switch_to_blog()`, `stats()`, and `info()` so the 7.0 fallback, Query Monitor and admin tools work (A.3).
2. **Choose the key schema for cluster from day one.**
   - Prefix: `{site-prefix}:{blog}:{group}:{key}`.
   - Decide whether to use hash tags. Per-group tags (`{prefix:blog:group}`) make group MGET single-slot and allow per-slot invalidation, but they create hot slots for big groups (`options`, `posts`).
   - Recommendation: no hash tags by default. Rely on GLIDE's cluster-aware MGET, MSET and DEL, which split by slot internally, and benchmark that against tags.
3. **Flush without keyspace Lua.**
   - `flush()`: `FLUSHDB` routed to all primaries (`flushDB(route: all primaries, async: true)`) when the cluster is dedicated.
   - For shared clusters or ACL tenants, use **namespace versioning**: a per-site or per-group generation counter (`INCR {prefix}:gen:{group}`) folded into the key, with old keys expiring via TTL or `maxmemory` eviction. This makes `flush_group` O(1) and avoids SCAN, KEYS and EVAL, which ACL setups and ElastiCache Serverless may restrict (#642, #596, #420).
   - Offer cluster SCAN + `UNLINK` in batches only as an opt-in background or CLI path, never in-request.
4. **Batch every multi-op.**
   - `get_multiple` → MGET.
   - `set_multiple` → MSET when no TTL; otherwise a pipeline/batch of `SET EX`.
   - `add_multiple` → a batch of `SET NX EX`.
   - `delete_multiple` → `UNLINK`/`DEL` multi-key.
   - This must also work in cluster mode, which phpredis `RedisCluster` cannot (B.7).
5. **Connection model.**
   - One config surface for standalone, cluster, TLS, ACL user/password and IAM auth (ElastiCache/MemoryDB).
   - `read_from` + `client_az` for AZ-affinity replica reads. This is the gap behind #573/#88.
   - `lazy_connect`, so pages that hit only the runtime cache never connect.
   - Do not PING or INFO per request (#639).
   - Persistent or reused connections under FPM: to verify for GLIDE.
6. **Server identification.**
   - Read `server_name`, `valkey_version` and `redis_mode` from `INFO server`, falling back to `redis_version`. Show "Valkey 9.2.1", not "Redis 7.2.4".
   - Gate features on the real Valkey version.
7. **Serialization and compression.**
   - PHP `serialize`, optional igbinary, optional GLIDE compression (zstd/lz4, experimental).
   - Store a format marker or version prefix so switching formats does not corrupt reads. Core now treats unusable values as misses (`cc80c3a34d`), but drop-ins should not rely on that.
   - Keep raw ints for `incr`/`decr` so `INCRBY` stays atomic, unlike ROC's igbinary path.
8. **Failure behaviour.**
   - Default to degrading to runtime-only for the rest of the request and logging, not `wp_die`.
   - Surface errors in Site Health and diagnostics. ROC's default (die unless `WP_REDIS_GRACEFUL`, B.6) is the wrong default for a cache.
9. **Drop-in lifecycle.**
   - Copy to `wp-content/object-cache.php` with a distinct `Plugin URI` header and version.
   - Auto-update when outdated, and respect `DISALLOW_FILE_MODS`.
   - Do **not** FLUSHDB on enable or disable in shared deployments; bump the namespace generation instead (B.2, PR #635).
   - Provide a `*_DISABLED` kill switch that makes the drop-in define nothing, so core falls back (`load.php:870`).
10. **Site Health and tooling.**
    - Hook `site_status_available_object_cache_services` to add "Valkey GLIDE".
    - Add a Site Health test for connectivity, cluster topology, AZ match, eviction policy and memory.
    - Provide WP-CLI `status|enable|disable|update-dropin|flush [--group] [--site]`.
    - Make metrics opt-in or sampled, not one ZADD per request to one hot key (B.9).
11. **Multisite.**
    - Merge, never replace, core's global groups (A.1). ROC's hard-coded list lacks `blog_meta`, `image_editor`, `network-queries`, `site-queries`, `theme_files`, `translation_files`, `user-queries`, which core adds at runtime.
    - Make `flush_group` respect per-blog versus global scope.
12. **Compatibility.**
    - Do not register phpredis aliases globally. ROC's client detection would grab them (B.3).
    - Detect and refuse or coexist with ROC and Object Cache Pro drop-ins by checking the `Plugin URI` header.

Not checked: Valkey 8/9 cluster behaviour of no-shebang EVAL touching undeclared keys; phpredis 6.3 `RedisCluster::mget` slot splitting; GLIDE-PHP connection reuse across FPM requests; ElastiCache Serverless ACL limits on SCAN/FLUSHDB; issue #519 details. All are marked "to verify" above.
