# Shared by the bucket locations in default.conf; wpv_s3.sign() set the variables.
proxy_pass http://rustfs$s3_path;
proxy_http_version 1.1;
# Send RustFS only the signed headers plus a safe list. S3 rejects any x-amz-* header that is not
# signed, and CloudFront adds X-Amz-Cf-Id to every request; client headers never pass through.
proxy_pass_request_headers off;
proxy_set_header Connection "";
proxy_set_header Range $http_range;
proxy_set_header If-Range $http_if_range;
proxy_set_header If-None-Match $http_if_none_match;
proxy_set_header If-Modified-Since $http_if_modified_since;
proxy_set_header Host $s3_host;
proxy_set_header x-amz-date $s3_date;
proxy_set_header x-amz-content-sha256 $s3_sha;
proxy_set_header Authorization $s3_auth;
proxy_hide_header x-amz-request-id;
proxy_hide_header x-amz-id-2;
proxy_hide_header Set-Cookie;
proxy_ignore_headers Set-Cookie;
proxy_connect_timeout 2s;
proxy_read_timeout 30s;
expires 7d;
access_log off;
