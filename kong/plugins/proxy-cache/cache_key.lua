local fmt = string.format
local ipairs = ipairs
local type = type
local pairs = pairs
local sort = table.sort
local insert = table.insert
local concat = table.concat

local sha256_hex = require("kong.tools.sha256").sha256_hex
local cjson = require "cjson.safe"

-- Kyorux: keep keys and response formats from earlier releases separate.
local _M = { VERSION = 2 }


local EMPTY = require("kong.tools.table").EMPTY


local function keys(t)
  local res = {}
  for k, _ in pairs(t) do
    res[#res+1] = k
  end

  return res
end


-- Return a string with the format "key=value(:key=value)*" of the
-- actual keys and values in args that are in vary_fields.
--
-- The elements are sorted so we get consistent cache actual_keys no matter
-- the order in which params came in the request
local function generate_key_from(args, vary_fields)
  local cache_key = {}

  for _, field in ipairs(vary_fields or {}) do
    local arg = args[field]
    if arg then
      if type(arg) == "table" then
        sort(arg)
        insert(cache_key, field .. "=" .. concat(arg, ","))

      elseif arg == true then
        insert(cache_key, field)

      else
        insert(cache_key, field .. "=" .. tostring(arg))
      end
    end
  end

  return concat(cache_key, ":")
end


-- Return the component of cache_key for vary_query_params in params
--
-- If no vary_query_params are configured in the plugin, return
-- all of them.
local function params_key(params, plugin_config)
  if not (plugin_config.vary_query_params or EMPTY)[1] then
    local actual_keys = keys(params)
    sort(actual_keys)
    return generate_key_from(params, actual_keys)
  end

  return generate_key_from(params, plugin_config.vary_query_params)
end
_M.params_key = params_key


-- Return the component of cache_key for vary_headers in params
--
-- If no vary_query_params are configured in the plugin, return
-- the empty string.
local function headers_key(headers, plugin_config)
  if not (plugin_config.vary_headers or EMPTY)[1] then
    return ""
  end

  return generate_key_from(headers, plugin_config.vary_headers)
end
_M.headers_key = headers_key


local function prefix_uuid(consumer_id, route_id)

  -- authenticated route
  if consumer_id and route_id then
    return fmt("%s:%s", consumer_id, route_id)
  end

  -- unauthenticated route
  if route_id then
    return route_id
  end

  -- global default
  return "default"
end
_M.prefix_uuid = prefix_uuid


-- Kyorux: use only server-side authentication state. Encode the individual
-- identity components before hashing so their boundaries are unambiguous.
local function stable_id(id)
  return type(id) == "string" and id ~= ""
end


function _M.identity_key(consumer, credential, groups, shared)
  if consumer and not stable_id(consumer.id) then
    return nil
  end

  if credential and not stable_id(credential.id) then
    return nil
  end

  if credential and credential.issuer and not stable_id(credential.subject) then
    return nil
  end

  if groups and type(groups) ~= "table" then
    return nil
  end

  if not consumer and not credential then
    if (groups and next(groups)) or shared.oauth2_userid or shared.kyorux_oidc then
      return nil
    end
    return "anonymous"
  end

  local oidc = shared.kyorux_oidc
  local encoded = cjson.encode({
    consumer and consumer.id or ngx.null,
    credential and credential.id or ngx.null,
    credential and credential.username or ngx.null,
    credential and credential.issuer or ngx.null,
    credential and credential.subject or ngx.null,
    credential and credential.subject_kind or ngx.null,
    shared.oauth2_userid or ngx.null,
    shared.oauth2_scope or ngx.null,
    groups or ngx.null,
    oidc and oidc.scopes or ngx.null,
  })
  if encoded then
    return sha256_hex(encoded)
  end
end


function _M.build_cache_key(consumer_id, route_id, method, uri,
                            params_table, headers_table, conf, identity, authorization)

  -- obtain cache key components
  local prefix_digest  = prefix_uuid(consumer_id, route_id)
  local params_digest  = params_key(params_table, conf)
  local headers_digest = headers_key(headers_table, conf)

  -- Kyorux: partition the key by identity and caching policy, including when
  -- the request's authorization header was removed before reaching this plugin.
  return sha256_hex(fmt("v%d|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s",
                        _M.VERSION, identity or "", tostring(authorization == true),
                        tostring(conf.respect_authorization ~= false),
                        tostring(conf.cache_set_cookie == true),
                        tostring(conf.cache_control == true),
                        prefix_digest, method, uri, params_digest, headers_digest))
end


return _M
