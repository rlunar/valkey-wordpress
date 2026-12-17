#!/bin/sh
# Bucket, policies and the two WordPress users. Idempotent; run by the rustfs-setup Job.
set -euo pipefail
export HOME=/tmp
rc alias set root "http://rustfs.${POD_NAMESPACE}.svc.cluster.local:9000" "$(cat /root-creds/access-key)" "$(cat /root-creds/secret-key)" >/dev/null
for _ in $(seq 1 60); do rc admin info cluster root >/dev/null 2>&1 && break; sleep 5; done
rc bucket list root 2>/dev/null | grep -q " wordpress/" || rc bucket create root/wordpress
cat > /tmp/write.json <<'JSON'
{"Version":"2012-10-17","Statement":[
 {"Effect":"Allow","Action":["s3:GetObject","s3:PutObject","s3:DeleteObject","s3:AbortMultipartUpload"],"Resource":["arn:aws:s3:::wordpress/uploads/*","arn:aws:s3:::wordpress/static/*"]},
 {"Effect":"Allow","Action":["s3:ListBucket","s3:GetBucketLocation","s3:ListBucketMultipartUploads"],"Resource":["arn:aws:s3:::wordpress"]}]}
JSON
cat > /tmp/read.json <<'JSON'
{"Version":"2012-10-17","Statement":[
 {"Effect":"Allow","Action":["s3:GetObject"],"Resource":["arn:aws:s3:::wordpress/uploads/*","arn:aws:s3:::wordpress/static/*"]}]}
JSON
rc admin policy rm root wordpress-write >/dev/null 2>&1 || true
rc admin policy rm root wordpress-read >/dev/null 2>&1 || true
rc admin policy create root wordpress-write /tmp/write.json
rc admin policy create root wordpress-read /tmp/read.json
user() { # user ACCESS_KEY SECRET_FILE POLICY
  export RC_USER_SECRET; RC_USER_SECRET=$(cat "$2")
  if rc admin user info root "$1" >/dev/null 2>&1; then
    rc admin user passwd root "$1" --password-from-env RC_USER_SECRET >/dev/null
  else
    rc admin user add root "$1" "$RC_USER_SECRET" >/dev/null
  fi
  rc admin policy attach root "$3" --user "$1" >/dev/null 2>&1 || true
  echo "user $1 -> $3"
}
user "$(cat /users/writer-access-key)" /users/writer-secret-key wordpress-write
user "$(cat /users/reader-access-key)" /users/reader-secret-key wordpress-read
rc admin info cluster root | grep -E 'Servers|Disks'
