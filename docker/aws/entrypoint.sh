#!/bin/sh
# Installs WordPress on first start (idempotent), then starts PHP-FPM.
# The admin password is only in this shell; it is unset before PHP-FPM starts.
set -eu

wp() {
  if [ "$(id -u)" = 0 ]; then
    HOME=/tmp runuser -u www-data -- /usr/local/bin/wp --path=/var/www/html "$@"
  else
    HOME=/tmp /usr/local/bin/wp --path=/var/www/html "$@"   # already www-data (Kubernetes runAsUser 33)
  fi
}

if [ -n "${WP_ADMIN_PASSWORD:-}" ]; then
  i=0
  until wp core is-installed >/dev/null 2>&1 || [ "$i" -ge 30 ]; do
    if wp core install --url="${WP_HOME}" --title="${WP_TITLE:-WordPress + Valkey}" \
        --admin_user="${WP_ADMIN_USER:-admin}" --admin_password="${WP_ADMIN_PASSWORD}" \
        --admin_email="${WP_ADMIN_EMAIL}" --skip-email >/dev/null 2>&1; then
      echo "wp-entrypoint: WordPress installed"
      break
    fi
    i=$((i + 1)); sleep 5   # database or a sibling task not ready yet
  done
  wp plugin is-active valkey-object-cache || wp plugin activate valkey-object-cache || echo "wp-entrypoint: could not activate valkey-object-cache" >&2
fi

unset WP_ADMIN_PASSWORD
exec docker-php-entrypoint "$@"
