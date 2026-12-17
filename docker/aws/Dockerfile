# Production images (k3s on AWS). Build context: the lab root (see ../../.dockerignore).
#   target "php": PHP-FPM with WordPress, valkey_glide and the Valkey Object Cache plugin + drop-in
#   target "web": OpenResty serving the same files, FastCGI to 127.0.0.1:9000
# Every download is pinned and checksum-verified.

# Base images pinned by digest (reproducible builds; no registry lookups for cached images).
ARG PHP_IMAGE=php:8.4-fpm@sha256:89598ce2b089ebe8dd3772f7188a2d47300145fbcea6578de2db96c8e8f026bb
ARG COMPOSER_IMAGE=composer:2@sha256:0049ce90b432795bf413a738b073963ada1a689e1a8708104684baafe94586ec
ARG OPENRESTY_IMAGE=openresty/openresty:alpine@sha256:67f5110f14e1f51038f0adc19505a01b6868588692d22e291ccb3dd1dfcbeb04
ARG IPE_VERSION=2.13.4
ARG IPE_SHA256=2f9a863fcf606b8180893334724f6bd5cb1581fbbe168d433432334d250b3161
ARG WP_VERSION=7.1.5
ARG WP_SHA256=053857d980eaee8702c617c685948becb9be2523ba0dcbc98e4dbb2300367c79
ARG WP_CLI_VERSION=2.12.0
ARG WP_CLI_SHA256=ce34ddd838f7351d6759068d09793f26755463b4a4610a5a5c0a97b68220d85c
ARG GLIDE_VERSION=1.2.0
ARG GLIDE_SHA256=1e90d9090c03b8864638e4d489c2416bde4134626461cf5463dea6508070f3a6

# ---- Builder: valkey_glide (no prebuilt binaries exist; valkey-glide-php#299) ----
FROM ${PHP_IMAGE} AS glide
ARG GLIDE_VERSION GLIDE_SHA256
RUN apt-get update && apt-get install -y --no-install-recommends \
      git gcc g++ make autoconf pkg-config curl ca-certificates python3 \
      libssl-dev libffi-dev libprotobuf-c-dev protobuf-c-compiler protobuf-compiler \
    && rm -rf /var/lib/apt/lists/*
ENV RUSTUP_HOME=/opt/rustup CARGO_HOME=/opt/cargo PATH=/opt/cargo/bin:$PATH
RUN curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal --default-toolchain stable \
    && cargo install cbindgen --locked
WORKDIR /src
RUN curl -fsSL -o glide.tgz "https://github.com/valkey-io/valkey-glide-php/releases/download/v${GLIDE_VERSION}/valkey_glide-${GLIDE_VERSION}.tgz" \
    && echo "${GLIDE_SHA256}  glide.tgz" | sha256sum -c - \
    && tar -xzf glide.tgz --strip-components=1 && rm glide.tgz
RUN --mount=type=cache,target=/opt/cargo/registry \
    phpize && ./configure --enable-valkey-glide && make -j"$(nproc)" && make install \
    && cp "$(php-config --extension-dir)/valkey_glide.so" /valkey_glide.so

# ---- S3-Uploads (GPL-2.0): WordPress uploads go to the RustFS bucket ----
# Installed with Composer (it bundles the AWS SDK) outside the web root.
FROM ${COMPOSER_IMAGE} AS s3uploads
ARG S3_UPLOADS_VERSION=3.0.14
WORKDIR /opt/wpv/s3-uploads
# composer/installers is disabled so the plugin stays in vendor/ (outside the web root).
RUN composer init --no-interaction --name wpv/s3-uploads \
    && composer config --no-plugins allow-plugins.composer/installers false \
    && composer require --no-interaction --no-progress --update-no-dev --prefer-dist --ignore-platform-reqs \
      --optimize-autoloader "humanmade/s3-uploads:${S3_UPLOADS_VERSION}" \
    && composer audit --no-interaction --locked

# ---- PHP-FPM ----
FROM ${PHP_IMAGE} AS php
ARG WP_VERSION WP_SHA256 WP_CLI_VERSION WP_CLI_SHA256 IPE_VERSION IPE_SHA256

# install-php-extensions (mlocati, MIT): one shell script, pinned by version and checksum.
RUN curl -fsSL -o /usr/local/bin/install-php-extensions \
      "https://github.com/mlocati/docker-php-extension-installer/releases/download/${IPE_VERSION}/install-php-extensions" \
    && echo "${IPE_SHA256}  /usr/local/bin/install-php-extensions" | sha256sum -c - \
    && chmod 0755 /usr/local/bin/install-php-extensions
RUN install-php-extensions bcmath exif gd imagick intl mysqli opcache zip \
    && apt-get update && apt-get install -y --no-install-recommends libprotobuf-c1 libffi8 \
    && rm -rf /var/lib/apt/lists/*
COPY --from=glide /valkey_glide.so /tmp/valkey_glide.so
RUN mv /tmp/valkey_glide.so "$(php-config --extension-dir)/" && docker-php-ext-enable valkey_glide

RUN curl -fsSL -o /usr/local/bin/wp "https://github.com/wp-cli/wp-cli/releases/download/v${WP_CLI_VERSION}/wp-cli-${WP_CLI_VERSION}.phar" \
    && echo "${WP_CLI_SHA256}  /usr/local/bin/wp" | sha256sum -c - \
    && chmod 0755 /usr/local/bin/wp

# WordPress core, owned by root so PHP cannot rewrite its own code.
RUN curl -fsSL -o /tmp/wp.tgz "https://wordpress.org/wordpress-${WP_VERSION}.tar.gz" \
    && echo "${WP_SHA256}  /tmp/wp.tgz" | sha256sum -c - \
    && tar -xzf /tmp/wp.tgz -C /var/www/html --strip-components=1 \
    && rm -f /tmp/wp.tgz /var/www/html/wp-config-sample.php \
    && mkdir -p /var/www/html/wp-content/uploads

# Valkey Object Cache plugin and its drop-in.
COPY plugin/valkey-object-cache/ /var/www/html/wp-content/plugins/valkey-object-cache/
RUN cp /var/www/html/wp-content/plugins/valkey-object-cache/drop-in/object-cache.php /var/www/html/wp-content/object-cache.php \
    && chown -R root:root /var/www/html \
    && chown www-data:www-data /var/www/html/wp-content/uploads

COPY docker/aws/wp-config.php /var/www/html/wp-config.php
COPY docker/aws/wpv-loopback.php /var/www/html/wp-content/mu-plugins/wpv-loopback.php
COPY docker/aws/wpv-s3-uploads.php /var/www/html/wp-content/mu-plugins/wpv-s3-uploads.php
COPY --from=s3uploads /opt/wpv/s3-uploads/vendor /opt/wpv/s3-uploads/vendor
COPY --chmod=0755 docker/aws/static-export.sh /usr/local/bin/wpv-static-export
COPY docker/php/php.ini /usr/local/etc/php/conf.d/zz-wordpress.ini
COPY docker/aws/php-prod.ini /usr/local/etc/php/conf.d/zzz-prod.ini
COPY docker/aws/fpm-pool.conf /usr/local/etc/php-fpm.d/zzz-aws.conf
COPY --chmod=0755 docker/aws/entrypoint.sh /usr/local/bin/wp-entrypoint

WORKDIR /var/www/html
ENTRYPOINT ["wp-entrypoint"]
CMD ["php-fpm"]

FROM ${OPENRESTY_IMAGE} AS web
COPY --from=php /var/www/html /var/www/html
COPY docker/aws/default.conf /etc/nginx/conf.d/default.conf
COPY docker/aws/s3-proxy.inc /etc/nginx/conf.d/s3-proxy.inc
COPY docker/aws/wpv_s3.lua /usr/local/openresty/site/lualib/wpv_s3.lua
