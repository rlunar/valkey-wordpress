-- Signs GET/HEAD requests to the private RustFS bucket with AWS Signature V4, so OpenResty can
-- serve uploads and static assets without making the bucket public. Uses the read-only user.
-- Credentials and settings are files mounted from Kubernetes (read once, in the master process).
local digest = require "resty.openssl.digest"
local hmac   = require "resty.openssl.hmac"

local M = {}
local cfg = {}

local function read(path)
  local f = io.open(path, "r")
  if not f then return nil end
  local v = f:read("*a"); f:close()
  return (v:gsub("%s+$", ""))
end

function M.init(dir)
  cfg.access_key = read(dir .. "/reader-access-key")
  cfg.secret_key = read(dir .. "/reader-secret-key")
  cfg.region     = read(dir .. "/region") or "us-east-1"
  cfg.host       = read(dir .. "/host") or "rustfs:9000"
  cfg.bucket     = read(dir .. "/bucket") or "wordpress"
  cfg.static_version = read(dir .. "/static-version") or "none"
end

local function hex(s)
  return (s:gsub(".", function(c) return string.format("%02x", string.byte(c)) end))
end
local function sha256_hex(s)
  local d = digest.new("sha256"); d:update(s); return hex(d:final())
end
local function hmac_raw(key, s)
  local h = hmac.new(key, "sha256"); h:update(s); return h:final()
end
-- RFC 3986 encoding of one path segment (S3 canonical URI rules).
local function encode_segment(s)
  return (s:gsub("[^A-Za-z0-9%-%._~]", function(c) return string.format("%%%02X", string.byte(c)) end))
end
local function encode_path(p)
  local out = {}
  for seg in (p .. "/"):gmatch("([^/]*)/") do out[#out + 1] = encode_segment(seg) end
  return table.concat(out, "/")
end

-- Sets $s3_path, $s3_host, $s3_date, $s3_sha, $s3_auth for proxy_pass to the object `key`.
-- Returns false (and the caller answers 404) when the key would leave the allowed prefix.
function M.sign(prefix, key)
  if not cfg.access_key or not cfg.secret_key then
    ngx.log(ngx.ERR, "wpv_s3: reader credentials missing")
    return ngx.exit(503)
  end
  if key == "" or key:find("%.%.") or key:find("//") then return ngx.exit(404) end
  if prefix == "static" then prefix = "static/" .. cfg.static_version end

  local path = "/" .. cfg.bucket .. "/" .. prefix .. "/" .. key
  local canonical_uri = encode_path(path)
  local amz_date = os.date("!%Y%m%dT%H%M%SZ", ngx.time())
  local day = amz_date:sub(1, 8)
  local payload = "UNSIGNED-PAYLOAD"
  local canonical = table.concat({
    ngx.req.get_method() == "HEAD" and "HEAD" or "GET",
    canonical_uri,
    "",
    "host:" .. cfg.host,
    "x-amz-content-sha256:" .. payload,
    "x-amz-date:" .. amz_date,
    "",
    "host;x-amz-content-sha256;x-amz-date",
    payload,
  }, "\n")
  local scope = day .. "/" .. cfg.region .. "/s3/aws4_request"
  local to_sign = "AWS4-HMAC-SHA256\n" .. amz_date .. "\n" .. scope .. "\n" .. sha256_hex(canonical)
  local k = hmac_raw("AWS4" .. cfg.secret_key, day)
  k = hmac_raw(k, cfg.region); k = hmac_raw(k, "s3"); k = hmac_raw(k, "aws4_request")
  local signature = hex(hmac_raw(k, to_sign))

  ngx.var.s3_path = canonical_uri
  ngx.var.s3_host = cfg.host
  ngx.var.s3_date = amz_date
  ngx.var.s3_sha  = payload
  ngx.var.s3_auth = "AWS4-HMAC-SHA256 Credential=" .. cfg.access_key .. "/" .. scope ..
    ", SignedHeaders=host;x-amz-content-sha256;x-amz-date, Signature=" .. signature
end

return M
