-- Kyorux: redact secrets from Admin API responses for read-only tokens (#62).
--
-- Spec: docs/specs/admin-api-auth.md §5.4
--
-- Read-only (`ro`) tokens are what dashboards, IDP integrations and KyUI get.
-- They must not be able to read credentials. Every JSON response served to a
-- `ro` token is walked and any field whose name is a secret field is replaced
-- with "<redacted>". Redaction is by field name, so it also covers custom and
-- third-party plugin endpoints; it over-redacts a few
-- non-secret fields that share a name (e.g. the jwt credential `key`, which is
-- the issuer), which is the safe direction.
--
-- Non-JSON responses are withheld from `ro` tokens unless the route is listed
-- in TEXT_ROUTES (the assumptions a third-party endpoint must meet are in
-- docs/specs/admin-api-auth.md §5.4).
--
-- Secret field names = every schema field marked `encrypted = true` (core
-- entities and plugin configs, recursively; a Kong Enterprise marker that Kong
-- OSS ignores), their legacy shorthand names, and credentials Kong does not
-- mark (EXTRA_FIELDS). Context-specific values are masked separately.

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


-- Admin API routes a `ro` token cannot read at all: they return free text or
-- opaque stored values that cannot be redacted by field name.
_M.DENIED_ROUTES = {
  ["/config"] = true,
  ["/cache/:key"] = true,
  ["/acme_storage"] = true,
  ["/acme_storage/:acme_storage"] = true,
  ["/sessions"] = true,
  ["/sessions/:sessions"] = true,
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


local function encrypted_value(def)
  return def.encrypted
      or (def.elements and encrypted_value(def.elements))
      or (def.keys and encrypted_value(def.keys))
      or (def.values and encrypted_value(def.values))
end


local function collect(schema, out, shorthands)
  for _, f in ipairs(schema.fields or {}) do
    local name, def = next(f)
    if type(name) == "string" and type(def) == "table" then
      if encrypted_value(def) then
        out[name] = true
      end
      collect(def, out, shorthands)
    end
  end
  if schema.elements then
    collect(schema.elements, out, shorthands)
  end
  if schema.values then
    collect(schema.values, out, shorthands)
  end
  for _, f in ipairs(schema.shorthand_fields or {}) do
    local name, def = next(f)
    shorthands[#shorthands + 1] = { name = name, def = def, schema = schema }
  end
end


local function secret_path(schema, path, fields)
  for _, name in ipairs(path or {}) do
    local target
    for _, f in ipairs(schema.fields or {}) do
      if f[name] then
        target = f[name]
        break
      end
    end
    if not target then
      return false
    end
    if fields[name] then
      return true
    end
    schema = target
  end
  return false
end


local function collect_shorthands(shorthands, out)
  -- The DAO can materialize deprecated fields on select. Resolve their
  -- replacement paths relative to the record that declares the shorthand.
  for _, shorthand in ipairs(shorthands) do
    local def = shorthand.def
    if encrypted_value(def) then
      out[shorthand.name] = true
    end
    local replacements = def.deprecation and def.deprecation.replaced_with
    for _, replacement in ipairs(replacements or {}) do
      if secret_path(shorthand.schema, replacement.path, out) then
        out[shorthand.name] = true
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
  local shorthands = {}
  for name in pairs(EXTRA_FIELDS) do
    out[name] = true
  end

  local db = kong and kong.db
  if db and db.daos then
    for _, dao in pairs(db.daos) do
      local schema = dao.schema
      if schema then
        collect(schema, out, shorthands)
        for _, sub in pairs(schema.subschemas or {}) do
          collect(sub, out, shorthands)
        end
      end
    end
    collect_shorthands(shorthands, out)
    secret_fields = out
  end

  return out
end


local TRANSFORM_OPERATIONS = { "add", "append", "replace" }
local REQUEST_TRANSFORM_FIELDS = { "headers", "querystring", "body" }
local RESPONSE_TRANSFORM_FIELDS = { "headers", "json" }


local function redact_values(values)
  if type(values) == "table" then
    for k, value in pairs(values) do
      if value ~= null then
        values[k] = _M.REDACTED
      end
    end
  end
end


local function redact_plugin_config(plugin)
  local config = plugin.config
  if type(config) ~= "table" then
    return
  end

  if plugin.name == "http-log" or plugin.name == "opentelemetry" then
    redact_values(config.headers)

  elseif plugin.name == "request-transformer" or plugin.name == "response-transformer" then
    local transform_fields = plugin.name == "request-transformer" and REQUEST_TRANSFORM_FIELDS
                                                                   or RESPONSE_TRANSFORM_FIELDS
    for _, name in ipairs(TRANSFORM_OPERATIONS) do
      local operation = config[name]
      if type(operation) == "table" then
        for _, field in ipairs(transform_fields) do
          local entries = operation[field]
          if type(entries) == "table" then
            for i, entry in ipairs(entries) do
              if entry ~= null then
                local prefix = type(entry) == "string" and entry:match("^([^:]+:)")
                entries[i] = (prefix or "") .. _M.REDACTED
              end
            end
          end
        end
      end
    end
    if type(config.replace) == "table" and config.replace.uri and config.replace.uri ~= null then
      config.replace.uri = _M.REDACTED
    end

  elseif plugin.name == "pre-function" or plugin.name == "post-function" then
    -- All configured phases contain Lua source. Keep phase names and array
    -- lengths available to viewers without returning the source itself.
    for phase, code in pairs(config) do
      if type(code) == "table" then
        redact_values(code)
      elseif code ~= null then
        config[phase] = _M.REDACTED
      end
    end
  end
end


local function redact_healthcheck_headers(entity)
  local healthchecks = entity.healthchecks
  local active = type(healthchecks) == "table" and healthchecks.active
  local headers = type(active) == "table" and active.headers
  if type(headers) == "table" then
    for name, values in pairs(headers) do
      if type(values) == "table" then
        redact_values(values)
      elseif values ~= null then
        headers[name] = _M.REDACTED
      end
    end
  end
end


local function walk(value, fields)
  if type(value) ~= "table" then
    return
  end

  redact_plugin_config(value)
  redact_healthcheck_headers(value)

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
