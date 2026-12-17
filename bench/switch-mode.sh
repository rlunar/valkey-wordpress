#!/usr/bin/env bash
# Switch the lab between object cache configurations for benchmarks.
#   bench/switch-mode.sh roc-standalone | roc-persistent | roc-cluster | voc-standalone | voc-cluster | none
# Writes wordpress/wp-content/bench-config.php (included by wp-config.php) and swaps plugins/drop-ins.
set -euo pipefail
cd "$(dirname "$0")/.."
export COMPOSE_FILE=compose.yaml:compose.valkey.yaml
mode=${1:?mode}
W() { docker compose exec -T -u www-data -e HOME=/tmp php wp "$@" 2>&1; }
cfg=wordpress/wp-content/bench-config.php
cluster_seeds="'tcp://vk-c1:6379', 'tcp://vk-c2:6379', 'tcp://vk-c3:6379'"

case "$mode" in
  roc-standalone) printf '<?php\n// bench: %s\n' "$mode" > "$cfg" ;;
  roc-persistent) printf "<?php\n// bench: %s\ndefine( 'WP_REDIS_PERSISTENT', true );\n" "$mode" > "$cfg" ;;
  roc-cluster)    printf "<?php\n// bench: %s\ndefine( 'WP_REDIS_PERSISTENT', true );\ndefine( 'WP_REDIS_CLUSTER', array( %s ) );\n" "$mode" "$cluster_seeds" > "$cfg" ;;
  voc-standalone) printf '<?php\n// bench: %s\n' "$mode" > "$cfg" ;;
  voc-cluster)    printf "<?php\n// bench: %s\ndefine( 'WP_VALKEY_TIMEOUT_MS', ${VOC_TIMEOUT_MS:-250} );\ndefine( 'WP_VALKEY_MODE', 'cluster' );\ndefine( 'WP_VALKEY_SERVERS', 'vk-c1:6379,vk-c2:6379,vk-c3:6379' );\n" "$mode" > "$cfg" ;;
  none)           printf '<?php\n// bench: none\n' > "$cfg" ;;
  *) echo "unknown mode $mode" >&2; exit 2 ;;
esac

# Drop-in and plugins. Never use plugin deactivation hooks here (Redis Object Cache's runs FLUSHDB).
case "$mode" in
  roc-*)
    W plugin activate redis-cache >/dev/null
    W eval 'deactivate_plugins("valkey-object-cache/valkey-object-cache.php", true);' >/dev/null
    docker compose exec -T -u www-data php cp /var/www/html/wp-content/plugins/redis-cache/includes/object-cache.php /var/www/html/wp-content/object-cache.php
    ;;
  voc-*)
    W plugin activate valkey-object-cache >/dev/null
    W eval 'deactivate_plugins("redis-cache/redis-cache.php", true);' >/dev/null
    W valkey enable --force >/dev/null
    ;;
  none)
    docker compose exec -T -u www-data php rm -f /var/www/html/wp-content/object-cache.php
    ;;
esac
docker compose restart php >/dev/null   # fresh workers: no persistent clients from the previous mode
sleep 2
echo "mode=$mode drop-in=$(W eval 'echo get_dropins()["object-cache.php"]["Name"] ?? "none";' | tail -1)"
