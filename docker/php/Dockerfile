ARG PHP_IMAGE=php:8.4-fpm
ARG GLIDE_VERSION=1.2.0
ARG GLIDE_SHA256=1e90d9090c03b8864638e4d489c2416bde4134626461cf5463dea6508070f3a6

# ---- Builder: valkey_glide extension (Rust core + C extension) ----
# GLIDE PHP ships no prebuilt binaries (valkey-glide-php#299), so compile it here
# and copy only the .so into the runtime image.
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
# configure clones the pinned valkey-glide core commit; make builds it with cargo.
RUN --mount=type=cache,target=/opt/cargo/registry \
    phpize && ./configure --enable-valkey-glide && make -j"$(nproc)" && make install \
    && cp "$(php-config --extension-dir)/valkey_glide.so" /valkey_glide.so

# ---- Runtime ----
FROM ${PHP_IMAGE}

# Extensions WordPress recommends, phpredis for Redis Object Cache, and valkey_glide.
COPY --from=mlocati/php-extension-installer:latest /usr/bin/install-php-extensions /usr/local/bin/
RUN install-php-extensions bcmath exif gd imagick intl mysqli opcache redis zip
COPY --from=glide /valkey_glide.so /tmp/valkey_glide.so
RUN apt-get update && apt-get install -y --no-install-recommends libprotobuf-c1 libffi8 mariadb-client less \
    && rm -rf /var/lib/apt/lists/* \
    && mv /tmp/valkey_glide.so "$(php-config --extension-dir)/" \
    && docker-php-ext-enable valkey_glide

# WP-CLI
RUN curl -fsSL -o /usr/local/bin/wp https://raw.githubusercontent.com/wp-cli/builds/gh-pages/phar/wp-cli.phar \
    && chmod +x /usr/local/bin/wp

# Run FPM workers as the host user so files written to the bind mount
# (plugins, uploads, object-cache.php drop-in) stay editable from the host.
ARG UID=1000
ARG GID=1000
RUN groupmod -o -g "${GID}" www-data && usermod -o -u "${UID}" -g "${GID}" www-data

COPY php.ini /usr/local/etc/php/conf.d/zz-wordpress.ini
COPY fpm-pool.conf /usr/local/etc/php-fpm.d/zzz-pool.conf

WORKDIR /var/www/html
