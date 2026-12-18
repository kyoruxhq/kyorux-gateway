-- Kyorux: redact secrets from Admin API responses for read-only tokens (#62).
--
-- Spec: docs/specs/admin-api-auth.md §5.4
--
-- Read-only (`ro`) tokens are what dashboards, IDP integrations and KyUI get.
-- They must not be able to read credentials. Every JSON response served to a
-- `ro` token is walked and any field whose name is a secret field is replaced
-- with "<redacted>". Redaction is by field name, so it also covers custom and
-- third-party plugin endpoints and `/cache/:key`; it over-redacts a few
-- non-secret fields that share a name (e.g. the jwt credential `key`, which is
-- the issuer), which is the safe direction.
--
-- Non-JSON responses are withheld from `ro` tokens unless the route is listed
-- in TEXT_ROUTES (the assumptions a third-party endpoint must meet are in
-- docs/specs/admin-api-auth.md §5.4).
--
-- Secret field names = every schema field marked `encrypted = true` (core
-- entities and plugin configs, recursively; a Kong Enterprise marker that Kong
-- OSS ignores) plus credentials Kong does not mark (EXTRA_FIELDS).
-- Known credential-bearing plugin header values are masked separately.

local cjson = require "kong.tools.cjson"


local type     = type
local pairs    = pairs
local ipairs   = ipairs
local next     = next
local concat   = table.concat
local null     = ngx.null


local _M = {}


_M.REDACTED = "<redacted>"


-- Credentials Kong OSS stores without the `encrypted` marker.
local EXTRA_FIELDS = {
  key = true,            -- key-auth key (also jwt `key`, the issuer: over-redacted)
  secret = true,         -- jwt and hmac-auth secrets
  password = true,       -- basic-auth (hashed, still a credential)
  client_secret = true,  -- oauth2 applications
  provision_key = true,  -- oauth2 plugin config
  access_token = true,   -- oauth2 tokens
  refresh_token = true,
  code = true,           -- oauth2 authorization codes
  private_key = true,
  gcp_service_account_json = true,
}


-- Admin API routes a `ro` token cannot read at all: they return free text
-- (the declarative config as YAML, cached upstream responses) that cannot be
-- redacted by field name.
_M.DENIED_ROUTES = {
  ["/config"] = true,
  ["/proxy-cache"] = true,
  ["/proxy-cache/:cache_key"] = true,
  ["/proxy-cache/:plugin_id/caches/:cache_key"] = true,
}


-- Admin API routes whose non-JSON responses a `ro` token may read: plain text
-- known to carry no secrets. Every other non-JSON response to a `ro` token is
-- withheld (#106): redaction works on JSON field names only, and a third-party
-- endpoint can answer in any format.
_M.TEXT_ROUTES = {
  ["/metrics"] = true,   -- prometheus plugin, text exposition format
}


local WITHHELD = '{"message":"response withheld for a read-only token"}'


local secret_fields  -- built lazily per worker, once schemas are loaded


local function collect(fields, out)
  for _, f in ipairs(fields or {}) do
    local name, def = next(f)
    if type(name) == "string" and type(def) == "table" then
      if def.encrypted then
        out[name] = true
      end
      if def.type == "record" then
        collect(def.fields, out)
      end
      if def.elements and def.elements.type == "record" then
        collect(def.elements.fields, out)
      end
      if def.values and def.values.type == "record" then
        collect(def.values.fields, out)
      end
    end
  end
end


--- Set of secret field names (exposed for tests).
function _M.secret_fields()
  if secret_fields then
    return secret_fields
  end

  local out = {}
  for name in pairs(EXTRA_FIELDS) do
    out[name] = true
  end

  local db = kong and kong.db
  if db and db.daos then
    for _, dao in pairs(db.daos) do
      local schema = dao.schema
      if schema then
        collect(schema.fields, out)
        for _, sub in pairs(schema.subschemas or {}) do
          collect(sub.fields, out)
        end
      end
    end
  end

  secret_fields = out
  return out
end


local TRANSFORM_HEADER_OPERATIONS = { "add", "append", "replace" }


local function redact_plugin_headers(plugin)
  local config = plugin.config
  if type(config) ~= "table" then
    return
  end

  if plugin.name == "http-log" or plugin.name == "opentelemetry" then
    local headers = config.headers
    if type(headers) == "table" then
      for name, value in pairs(headers) do
        if value ~= null then
          headers[name] = _M.REDACTED
        end
      end
    end

  elseif plugin.name == "request-transformer" then
    for _, name in ipairs(TRANSFORM_HEADER_OPERATIONS) do
      local operation = config[name]
      local headers = type(operation) == "table" and operation.headers
      if type(headers) == "table" then
        for i, entry in ipairs(headers) do
          if entry ~= null then
            local prefix = type(entry) == "string" and entry:match("^([^:]+:)")
            headers[i] = (prefix or "") .. _M.REDACTED
          end
        end
      end
    end
  end
end


local function walk(value, fields)
  if type(value) ~= "table" then
    return
  end

  redact_plugin_headers(value)

  for k, v in pairs(value) do
    if type(k) == "string" and fields[k] and v ~= null then
      value[k] = _M.REDACTED

    else
      walk(v, fields)
    end
  end
end


--- Redacts a decoded JSON value in place.
function _M.redact_value(value)
  walk(value, _M.secret_fields())
  return value
end


--- Redacts a JSON document. Returns the new document, or nil when the input
-- is not JSON (the caller then leaves the body untouched).
function _M.redact_json(body)
  local value = cjson.decode_with_array_mt(body)
  if type(value) ~= "table" then
    return nil
  end

  _M.redact_value(value)
  return cjson.encode(value)
end


--- Admin API header_filter: the body may change size.
function _M.header_filter()
  local ctx = ngx.ctx
  if not ctx.kyorux_redact then
    return
  end

  local ct = ngx.header["Content-Type"]
  if type(ct) == "string" and ct:find("json", 1, true) then
    ngx.header["Content-Length"] = nil
    ctx.kyorux_redact_body = true
    return
  end

  -- not JSON: only known plain-text routes, and responses without a body
  local status = ngx.status
  if _M.TEXT_ROUTES[ctx.kyorux_redact_route] or ngx.req.get_method() == "HEAD"
     or status == 204 or status == 304
  then
    return
  end

  ngx.status = 403
  ngx.header["Content-Type"] = "application/json; charset=utf-8"
  ngx.header["Content-Length"] = nil
  ctx.kyorux_withhold_body = true
end


--- Admin API body_filter: buffer the JSON body, redact it at EOF.
function _M.body_filter()
  local ctx = ngx.ctx
  if ctx.kyorux_withhold_body then
    if ngx.arg[2] then
      ngx.arg[1] = WITHHELD
    else
      ngx.arg[1] = nil
    end
    return
  end

  if not ctx.kyorux_redact_body then
    return
  end

  local chunk, eof = ngx.arg[1], ngx.arg[2]
  local buf = ctx.kyorux_redact_buf
  if not buf then
    buf = {}
    ctx.kyorux_redact_buf = buf
  end

  if chunk and chunk ~= "" then
    buf[#buf + 1] = chunk
  end

  if not eof then
    ngx.arg[1] = nil
    return
  end

  local body = concat(buf)
  ctx.kyorux_redact_buf = nil

  local redacted = _M.redact_json(body)
  -- fail closed: a JSON content type with a body we cannot parse is not
  -- passed through to a read-only token
  ngx.arg[1] = redacted or (body == "" and body or WITHHELD)
end


-- test helper
function _M._reset()
  secret_fields = nil
end


return _M
