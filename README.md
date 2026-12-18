# WordPress + OpenResty + PHP-FPM + MariaDB + Valkey

Local WordPress stack used to study object caching for a first-party Valkey plugin built on [valkey-glide-php](https://github.com/valkey-io/valkey-glide-php). The RFC lives in `valkey-sandbox/valkey-projects/wordpress-valkey-glide-plugin-rfc.md`.

| Service | Image | Reachable from |
|---|---|---|
| openresty | `openresty/openresty:alpine` | `http://127.0.0.1:8080` (loopback only) |
| php | `php:8.4-fpm` + bcmath exif gd imagick intl mysqli opcache redis zip, WP-CLI | compose network |
| mariadb | `mariadb:11.8` | compose network |
| valkey | `valkey/valkey:9.2` (password, 256 MB LRU, no persistence) | compose network |

Layout:

- `wordpress/` WordPress 7.1.5 downloaded from wordpress.org (gitignored), with an env-driven `wp-config.php`.
- `docker/` Dockerfile, `php.ini`, OpenResty server block.
- `upstream/` clones (gitignored): `WordPress/wordpress-develop`, `rhubarbgroup/redis-cache`, `valkey-io/valkey-glide-php`.
- `notes/` research notes that feed the RFC.

## Run

```bash
cp .env.example .env   # then set real values; UID/GID = $(id -u)/$(id -g)
docker compose up -d --build
W() { docker compose exec -u www-data php wp "$@"; }
set -a; . ./.env; set +a
W config shuffle-salts
W core install --url="http://localhost:$HTTP_PORT" --title="WordPress + Valkey" \
  --admin_user="$WP_ADMIN_USER" --admin_password="$WP_ADMIN_PASSWORD" \
  --admin_email="$WP_ADMIN_EMAIL" --skip-email
W plugin install redis-cache --activate
W redis enable
W redis status
```

From your laptop (the site URL is `http://localhost:8080`, so the tunnel must use local port 8080):

```bash
ssh -N -L 8080:127.0.0.1:8080 you@your-dev-host
# then open http://localhost:8080/wp-admin  (user and password: WP_ADMIN_USER / WP_ADMIN_PASSWORD in .env)
```

AWS deployment: see [infra/README.md](infra/README.md).

Inspect the cache in a browser with [Valkey Admin](https://github.com/valkey-io/valkey-admin) (opt-in, loopback only, no login of its own):

```bash
docker compose --profile admin up -d valkey-admin   # http://127.0.0.1:8081 (VALKEY_ADMIN_PORT)
ssh -N -L 8081:127.0.0.1:8081 you@your-dev-host     # from your laptop
```

Or from the command line:

```bash
docker compose exec -e REDISCLI_AUTH="$VALKEY_PASSWORD" valkey valkey-cli --scan --pattern 'wp:*' | head
```
