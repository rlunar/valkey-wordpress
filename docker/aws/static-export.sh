#!/bin/sh
# Copies the static assets (CSS, JS, images, fonts) of WordPress core, themes and plugins
# from this image to a directory, for the static-sync Job to mirror into the bucket.
set -eu
dest=${1:?destination directory}
cd /var/www/html
find wp-includes wp-content/themes wp-content/plugins -type f \( \
  -name '*.css' -o -name '*.js' -o -name '*.map' -o -name '*.gif' -o -name '*.ico' -o -name '*.jpg' -o -name '*.jpeg' \
  -o -name '*.png' -o -name '*.svg' -o -name '*.webp' -o -name '*.avif' -o -name '*.woff' -o -name '*.woff2' \
  -o -name '*.ttf' -o -name '*.eot' \) -print | while read -r f; do
  mkdir -p "$dest/$(dirname "$f")"
  cp "$f" "$dest/$f"
done
echo "wpv-static-export: $(find "$dest" -type f | wc -l) files"
