-- Kyorux: OpenID Connect plugin (#182). Spec: docs/specs/kyorux-oidc.md
local kong_meta = require "kong.meta"
local provider = require "kong.plugins.kyorux-oidc.provider"
local token = require "kong.plugins.kyorux-oidc.token"
local introspection = require "kong.plugins.kyorux-oidc.introspection"
local bearer = require "kong.plugins.kyorux-oidc.bearer"
local identity = require "kong.plugins.kyorux-oidc.identity"
local login = require "kong.plugins.kyorux-oidc.login"
local log = require "kong.plugins.kyorux-oidc.log"
local schema = require "kong.plugins.kyorux-oidc.schema"


local ngx = ngx
local kong = kong
local ipairs = ipairs
local concat = table.concat
local match = string.match
local sub = string.sub


local KyoruxOidcHandler = {
  VERSION = kong_meta.version,
  -- after key-auth (1250) and jwt (1450), before acl (950) and rate-limiting (910)
  PRIORITY = 1050,
}


local function has(list, value)
  for _, v in ipairs(list or {}) do
    if v == value then
      return true
    end
  end
  return false
end


-- Short, non-reversible token identifier for logs (§9.3).
local function token_id(access_token)
  return sub(introspection.token_hash(access_token), 1, 12)
end


-- RFC 6750 responses with fixed strings only (§9.1).
local function www_authenticate(conf, err, scope)
  local v = 'Bearer realm="' .. conf.realm .. '"'
  if err then
    v = v .. ', error="' .. err .. '"'
  end
  if scope then
    v = v .. ', scope="' .. scope .. '"'
  end
  return v
end


local function fail_unauthorized(conf, err)
  return { status = 401, message = "Unauthorized",
           headers = { ["WWW-Authenticate"] = www_authenticate(conf, err) } }
end


local function fail_forbidden(conf)
  local scope = conf.required_scopes and concat(conf.required_scopes, " ") or nil
  return { status = 403, message = "Forbidden", final = true,
           headers = { ["WWW-Authenticate"] = www_authenticate(conf, "insufficient_scope", scope) } }
end


-- final: an outage never downgrades to the anonymous consumer (D4)
local function fail_unavailable(conf)
  return { status = conf.provider_unavailable_status, message = "Service Unavailable", final = true }
end


local function fail_error()
  return { status = 500, message = "An unexpected error occurred", final = true }
end


-- At most once per minute per worker, plugin instance and method (§7.3).
-- Kyorux (#228): an LRU with a TTL, so plugin instances replaced over time do
-- not stay in it for the worker's lifetime; with more than 1,000 pairs, an
-- evicted one can log again within the minute.
local unavailable_logged = assert(require("resty.lrucache").new(1000))

local function log_unavailable(method, err)
  -- Kyorux (#217): the provider client logs TLS handshake failures.
  if provider.is_tls_failure(err) then
    return
  end
  local key = (kong.plugin.get_id() or "") .. "|" .. method
  if not unavailable_logged:get(key) then
    unavailable_logged:set(key, true, 60)
    log.err("provider unavailable (", method, "): ", err)
  end
end


-- Failure for a login-flow result (login.lua): kind "unauthorized",
-- "unavailable", "error", "forbidden" or "response". `final` keeps the callback and
-- logout from ever falling back to the anonymous consumer.
local function flow_failure(conf, kind, err, final)
  if kind == "response" then
    return { response = err }
  end
  if kind == "unavailable" then
    log_unavailable("session", err)
    return fail_unavailable(conf)
  end
  if kind == "error" then
    log.err(err)
    return fail_error()
  end
  -- Kyorux: a logout from another site (#203)
  if kind == "forbidden" then
    -- already logged at warn level by login.lua
    return { status = 403, message = "Forbidden", final = true }
  end
  if err then
    log.info(err)
  end
  local failure = fail_unauthorized(conf)
  failure.final = final
  return failure
end


-- The bearer token from the client's Authorization header value, or nil.
-- Returns token, or nil, failure for malformed values.
local function get_bearer(conf, value)
  if value == nil or value == "" then
    return nil
  end
  local scheme = match(value, "^(%S+)")
  if not scheme or scheme:lower() ~= "bearer" then
    -- another scheme: left for other authentication plugins
    return nil
  end
  local credentials = match(value, "^%S+ +(%S+) *$")
  if not credentials then
    -- "Bearer" with a malformed value is never passed on as another scheme
    return nil, fail_unauthorized(conf, "invalid_request")
  end
  if #credentials > conf.max_token_size then
    return nil, fail_unauthorized(conf, "invalid_token")
  end
  -- b64token (RFC 6750 §2.1)
  if not match(credentials, "^[%w%-%._~%+/]+=*$") then
    return nil, fail_unauthorized(conf, "invalid_token")
  end
  return credentials
end


-- Validates a bearer token. Returns claims, method, or nil, failure.
local function authenticate_bearer(conf, access_token)
  local methods = conf.auth_methods
  local claims, kind, err, method

  if has(methods, "bearer") and token.is_jwt(access_token) and not conf.introspect_jwts then
    method = "bearer"
    claims, kind, err = bearer.verify(conf, access_token)
  elseif has(methods, "introspection") then
    method = "introspection"
    claims, kind, err = introspection.introspect(conf, access_token)
  else
    return nil, fail_unauthorized(conf, "invalid_token")
  end

  if not claims then
    if kind == provider.UNAVAILABLE then
      log_unavailable(method, err)
      return nil, fail_unavailable(conf)
    end
    log.info("token ", token_id(access_token), " rejected (", method, "): ", err)
    return nil, fail_unauthorized(conf, "invalid_token")
  end

  return claims, method
end


local function authorize_and_map(conf, claims, method, scopes)
  scopes = scopes or token.scopes(claims, conf.scope_claims)
  if not token.scopes_ok(scopes, conf.required_scopes, conf.scopes_match) then
    return nil, fail_forbidden(conf)
  end

  local ok, kind, err = identity.apply(conf, claims, scopes, method)
  if not ok then
    if kind == "no_consumer" then
      log.info(err)
      return nil, fail_unauthorized(conf, "invalid_token")
    end
    log.err("consumer lookup failed: ", err)
    return nil, fail_error()
  end

  identity.set_upstream_headers(conf, claims)
  return true
end


local function authenticate_session(conf)
  local result, kind, err = login.authenticate(conf)
  if not result then
    return nil, flow_failure(conf, kind, err, false)
  end

  local ok, failure = authorize_and_map(conf, result.claims, "session", result.scopes)
  if not ok then
    return nil, failure
  end

  local access_token = result.access_token
  -- checked again here: consumer mapping may have waited on the database
  if conf.forward_access_token and access_token and type(result.access_expires) == "number"
     and ngx.time() >= result.access_expires
  then
    if not result.access_optional then
      log_unavailable("session", "the access token expired while the request was authenticated")
      return nil, fail_unavailable(conf)
    end
    access_token = nil
  end
  if conf.forward_access_token and access_token then
    local value = access_token
    if conf.forward_access_token:lower() == "authorization" then
      value = "Bearer " .. value
    end
    kong.service.request.set_header(conf.forward_access_token, value)
  end
  if conf.forward_id_token and result.id_token then
    kong.service.request.set_header(conf.forward_id_token, result.id_token)
  end
  return true
end


local function do_authentication(conf, authorization)
  local access_token, failure = get_bearer(conf, authorization)
  if failure then
    return nil, failure
  end

  if access_token then
    local claims, method_or_failure = authenticate_bearer(conf, access_token)
    if not claims then
      return nil, method_or_failure
    end
    local ok, afailure = authorize_and_map(conf, claims, method_or_failure)
    if not ok then
      return nil, afailure
    end
    return true
  end

  if has(conf.auth_methods, "session") then
    return authenticate_session(conf)
  end

  return nil, fail_unauthorized(conf)
end


local function set_anonymous(conf)
  local consumer, err = identity.load_anonymous(conf.anonymous)
  if err then
    log.err("cannot load anonymous consumer: ", err)
    return kong.response.error(500, "An unexpected error occurred")
  end
  if not consumer then
    log.err("anonymous consumer ", conf.anonymous, " is configured but doesn't exist")
    return kong.response.error(500, "An unexpected error occurred")
  end
  identity.set_consumer(consumer, nil)
  -- Kyorux (#229): groups a plugin that ran earlier set on this request
  -- without authenticating it never carry over to the anonymous consumer;
  -- acl then uses the anonymous consumer's own groups
  kong.ctx.shared.authenticated_groups = nil
  ngx.ctx.authenticated_groups = nil
end


-- Insecure settings are allowed for development, but never silently (§5.1).
local warned = setmetatable({}, { __mode = "k" })


-- Kyorux (#225): the schema's main rules, checked again once per
-- configuration object (a new one after every change), as the plugin runs
-- it. A configuration stored while a vault reference turned these rules off
-- (or stored by an earlier build, before a rule existed) is refused instead
-- of running with a setting the schema never accepts. The verdict is kept
-- for the configuration object, so it reads only what cannot change under
-- it: not the two secrets nor the fallback secrets, which Kong resolves in
-- place before each request when they are vault references (a failed
-- resolution writes "", a later one the value) and whose resolved lengths
-- are checked where they are used (login.lua; a short one is logged and
-- ignored). Not the plugin's `protocols` either: the plugin does not
-- receive them. Returns the broken rule, or nil.
local main_check
for _, check in ipairs(schema.entity_checks) do
  local custom = check.custom_entity_check
  for _, source in ipairs(custom and custom.field_sources or {}) do
    if source == "config.issuer" then
      main_check = custom.fn
    end
  end
end
assert(main_check, "kyorux-oidc: main configuration check not found")

local config_errors = setmetatable({}, { __mode = "k" })

local function config_error(conf)
  local known = config_errors[conf]
  if known ~= nil then
    return known or nil
  end
  local stored = {}
  for k, v in pairs(conf) do
    stored[k] = v
  end
  stored.session_secret_fallbacks = nil
  local ok, valid, err = pcall(main_check, { config = stored })
  if not ok then
    err = "the configuration check failed: " .. tostring(valid)
  elseif valid then
    err = nil
  end
  config_errors[conf] = err or false
  if err then
    log.err("refusing every request: the stored configuration breaks a rule ",
            "the schema enforces (save it again to see it): ", err)
  end
  return err
end

KyoruxOidcHandler._config_error = config_error

local function warn_insecure(conf)
  if warned[conf] then
    return
  end
  warned[conf] = true
  if not conf.ssl_verify then
    log.warn("ssl_verify is off; the provider's TLS certificate is not verified")
  end
  if not conf.pkce and has(conf.auth_methods, "authorization_code") then
    log.warn("pkce is off for the authorization code flow")
  end
  if conf.session_cookie_samesite == "Strict" and has(conf.auth_methods, "authorization_code") then
    log.warn("session_cookie_samesite = Strict breaks the return from the provider in most browsers")
  end
end


local function is_bearer(value)
  local scheme = value and match(value, "^(%S+)")
  return scheme ~= nil and scheme:lower() == "bearer"
end


-- hide_credentials (§9.2): the client's credentials never reach the
-- upstream, whatever path the request takes (success, skipped preflight,
-- logical OR, anonymous). Called after authentication, which reads them.
--   authorization: the client's Authorization header value
--   verified: the bearer token in it was verified by this plugin
local function hide_credentials(conf, authorization, verified)
  local forwards_authorization = conf.forward_access_token
                                 and conf.forward_access_token:lower() == "authorization"
  if not conf.hide_credentials then
    -- the header was cleared because the plugin owns it upstream; a token
    -- this plugin verified is put back, as hide_credentials = false asks
    if forwards_authorization and verified then
      kong.service.request.set_header("Authorization", authorization)
    end
    return
  end
  if is_bearer(authorization) and not forwards_authorization then
    kong.service.request.clear_header("Authorization")
  end
  login.strip_session_cookie()
end


-- Callback and logout: answered by the plugin, never proxied, never the
-- anonymous consumer, whatever else the request carries (§6.3, §6.5).
local function reserved(conf, endpoint)
  local _, kind, err
  if endpoint == "callback" then
    _, kind, err = login.callback(conf)
  else
    _, kind, err = login.logout(conf)
  end
  local failure = flow_failure(conf, kind, err, true)
  if failure.response then
    return failure.response()
  end
  return kong.response.error(failure.status, failure.message, failure.headers)
end


function KyoruxOidcHandler:access(conf)
  -- first of all: on the callback, every log line (the configuration
  -- warnings too) is written from a timer, so nginx never adds the request
  -- line with the code and state (§9.3)
  local endpoint = login.reserved_endpoint(conf)
  if endpoint == "callback" then
    log.defer()
  end

  warn_insecure(conf)

  -- Kyorux (#225): a configuration the schema would refuse never runs
  if config_error(conf) then
    return kong.response.error(500, "An unexpected error occurred")
  end

  -- read before any header is cleared: forward_access_token may be
  -- Authorization. The variable, not get_headers(): that one stops after
  -- 100 headers. nginx itself rejects duplicated Authorization headers.
  local authorization = ngx.var.http_authorization

  -- before anything else, so a client can never set these headers: not on
  -- skipped preflight requests, not when another plugin authenticated
  identity.clear_upstream_headers(conf)

  if endpoint then
    return reserved(conf, endpoint)
  end

  if not conf.run_on_preflight and kong.request.get_method() == "OPTIONS" then
    if not kong.client.get_consumer() and not kong.client.get_credential() then
      identity.clear_consumer_headers()
    else
      identity.clear_client_group_headers()
    end
    return hide_credentials(conf, authorization, false)
  end

  -- logical OR with other authentication plugins: already authenticated
  if conf.anonymous and kong.client.get_credential() then
    -- the identity is the earlier plugin's; group headers a client sent
    -- still never reach the upstream
    identity.clear_client_group_headers()
    return hide_credentials(conf, authorization, false)
  end

  local ok, failure = do_authentication(conf, authorization)
  if ok then
    return hide_credentials(conf, authorization, is_bearer(authorization))
  end

  if failure.response then
    -- a complete response prepared by a flow (redirect to the provider)
    return failure.response()
  end

  if conf.anonymous and not failure.final then
    hide_credentials(conf, authorization, false)
    return set_anonymous(conf)
  end

  return kong.response.error(failure.status, failure.message, failure.headers)
end


-- the login flow can end a request early while holding the per-session
-- refresh lock
function KyoruxOidcHandler:log()
  login.release_lock()
end


return KyoruxOidcHandler
