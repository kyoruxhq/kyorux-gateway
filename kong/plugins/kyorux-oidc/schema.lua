-- Kyorux: OpenID Connect plugin (#182). Spec: docs/specs/kyorux-oidc.md
local typedefs = require "kong.db.schema.typedefs"
local presets = require "kong.plugins.kyorux-oidc.presets"
local constants = require "kong.constants"
local redis_schema = require "kong.tools.redis.schema"
local url = require "socket.url"
local urls = require "kong.plugins.kyorux-oidc.urls"


local type = type
local ipairs = ipairs
local find = string.find


local ASYMMETRIC_ALGS = {
  "RS256", "RS384", "RS512",
  "PS256", "PS384", "PS512",
  "ES256", "ES384", "ES512",
  "EdDSA",
}


local METHODS = { "bearer", "introspection", "session", "authorization_code" }


local function contains(list, value)
  if type(list) ~= "table" then
    return false
  end
  for _, v in ipairs(list) do
    if v == value then
      return true
    end
  end
  return false
end


local function is_set(v)
  return v ~= nil and v ~= ngx.null and v ~= ""
end


-- the same test Kong uses to skip a reference (kong.pdk.vault is_reference:
-- "{vault://" first, "}" last): anything else is a literal, length checked
local function is_vault_reference(v)
  return type(v) == "string" and find(v, "^{vault://.*}$") ~= nil
end


-- A literal secret must be long enough; a vault reference is checked when
-- it is resolved (the plugin refuses a resolved secret under 32 bytes).
local function short_secret(v)
  return type(v) == "string" and #v < 32 and not is_vault_reference(v)
end


-- Identity headers set by authentication plugins (this one included, and
-- acl): a configured destination never replaces or clears them.
local IDENTITY_HEADERS = {}
for _, name in ipairs({ "CONSUMER_ID", "CONSUMER_CUSTOM_ID", "CONSUMER_USERNAME",
                        "CREDENTIAL_IDENTIFIER", "ANONYMOUS", "CONSUMER_GROUPS",
                        "AUTHENTICATED_GROUPS" }) do
  IDENTITY_HEADERS[constants.HEADERS[name]:lower()] = true
end

-- Kyorux (#225): headers the proxy sets itself after the plugins ran
-- (proxy_set_header in the nginx template, from values computed by the
-- runloop): a value written by the plugin would be replaced, often with a
-- client-derived one.
local PROXY_HEADERS = {
  ["te"] = true, ["via"] = true, ["upgrade"] = true, ["connection"] = true,
  ["x-forwarded-for"] = true, ["x-forwarded-proto"] = true, ["x-forwarded-host"] = true,
  ["x-forwarded-port"] = true, ["x-forwarded-path"] = true, ["x-forwarded-prefix"] = true,
  ["x-real-ip"] = true, ["x-kong-request-id"] = true,
  -- Host is copied from the client on preserve_host routes, and clearing an
  -- absent claim does not clear it; Proxy and Proxy-Connection are removed
  -- by the runloop after the plugins ran
  ["host"] = true, ["proxy"] = true, ["proxy-connection"] = true,
  -- nginx's proxy module sets these from the request it sends (body length,
  -- chunking) or removes them: a value written here never arrives, and one
  -- that did would change how the body is framed
  ["content-length"] = true, ["transfer-encoding"] = true, ["keep-alive"] = true,
  ["expect"] = true,
}


-- Header destinations the plugin writes. Authorization is reserved for
-- forward_access_token (it is read for bearer tokens), Cookie for the
-- session, the identity headers above for the consumer and credential, and
-- no two destinations may be the same header.
local function check_destinations(c)
  local seen = {}
  local function add(field, name, allow_authorization)
    if not is_set(name) then
      return true
    end
    local lname = name:lower():gsub("_", "-")
    if lname == "cookie" or (lname == "authorization" and not allow_authorization)
       or IDENTITY_HEADERS[lname] or PROXY_HEADERS[lname]
    then
      return nil, "config." .. field .. " cannot be " .. name
    end
    if seen[lname] then
      return nil, "config." .. field .. " uses header " .. name .. " already set by config." .. seen[lname]
    end
    seen[lname] = field
    return true
  end
  local ok, err = add("forward_access_token", c.forward_access_token, true)
  if not ok then
    return nil, err
  end
  ok, err = add("forward_id_token", c.forward_id_token, false)
  if not ok then
    return nil, err
  end
  if type(c.upstream_headers) == "table" then
    for _, h in ipairs(c.upstream_headers) do
      if type(h) == "table" then
        ok, err = add("upstream_headers", h.header, false)
        if not ok then
          return nil, err
        end
      end
    end
  end
  return true
end


local check_provider_url = urls.check_provider_url


-- The pinned HTTP client reaches a proxy over plain HTTP only (https
-- destinations go through CONNECT), and keeps the whole proxy URL in its
-- connection-pool name, which it logs at debug level: no user info, query
-- or fragment.
local function check_proxy_url(value)
  if find(value, "[?#@]") then
    -- LuaSocket leaves a query without a path inside the port
    return nil, "must not have user info, a query or a fragment"
  end
  local parsed = url.parse(value)
  if not parsed or parsed.scheme ~= "http" or not parsed.host then
    return nil, "must be an http:// URL (the proxy is reached over HTTP; https destinations go through CONNECT)"
  end
  if parsed.userinfo or parsed.user or parsed.password or parsed.query or parsed.fragment
     or parsed.params
  then
    return nil, "must not have user info, a query or a fragment"
  end
  return true
end


-- A path the plugin compares with nginx's normalized request path ($uri):
-- only plain characters, so it reads the same on both sides (no percent
-- escapes, `;` parameters, `//` or dot segments).
-- Kyorux: an origin exactly as a browser serializes it: lowercase, no path,
-- no default port, no trailing dot, a port in 1-65535, IPv6 in brackets
-- (#203).
local function check_origin(value)
  local scheme, host, port = urls.parse_origin(value)
  if not scheme then
    return nil, "must be an origin such as https://app.example.com (http or https, a port in 1-65535, no path)"
  end
  if urls.serialize_origin(scheme, host, port) ~= value then
    return nil, "must be written as browsers send it: " .. urls.serialize_origin(scheme, host, port)
  end
  return true
end


local function plain_path(path)
  return type(path) == "string"
         and find(path, "^/[%w%-%._~!$&'()*+,=:@/]*$") ~= nil
         and not find(path, "//", 1, true)
         and not find(path, "/%.%.?/") and not find(path, "/%.%.?$")
end



local function entity_check(entity)
  local c = entity.config
  if type(c) ~= "table" then
    return true
  end

  local dok, derr = check_destinations(c)
  if not dok then
    return nil, derr
  end

  local methods = c.auth_methods or {}
  local bearer = contains(methods, "bearer")
  local introspection = contains(methods, "introspection")
  local session = contains(methods, "session")
  local code = contains(methods, "authorization_code")

  if introspection and not presets.supports_introspection(c.provider) then
    return nil, "config.provider '" .. c.provider .. "' does not support RFC 7662 introspection"
  end

  local redirect_param = presets.get(c, "logout_redirect_param")
  local client_id_param = presets.get(c, "logout_client_id_param")
  if redirect_param == client_id_param or redirect_param == "id_token_hint"
     or client_id_param == "id_token_hint"
  then
    return nil, "config.logout_redirect_param and config.logout_client_id_param must be distinct and cannot be id_token_hint"
  end

  for _, field in ipairs({ "issuer", "discovery_url", "jwks_uri", "introspection_endpoint",
                           "end_session_endpoint", "revocation_endpoint" }) do
    if is_set(c[field]) then
      local ok, err = check_provider_url(c[field], c.ssl_verify)
      if not ok then
        return nil, "config." .. field .. " " .. err
      end
    end
  end

  for _, field in ipairs({ "http_proxy", "https_proxy" }) do
    if is_set(c[field]) then
      local ok, err = check_proxy_url(c[field])
      if not ok then
        return nil, "config." .. field .. " " .. err
      end
    end
  end

  if (bearer or introspection) and (type(c.audiences) ~= "table" or #c.audiences == 0) then
    return nil, "config.audiences must list at least one audience when 'bearer' or 'introspection' is enabled"
  end

  if (introspection or session or code) and not is_set(c.client_id) then
    return nil, "config.client_id is required for 'introspection', 'session' and 'authorization_code'"
  end

  if c.client_auth_method == "none" and not c.pkce then
    return nil, "config.client_auth_method 'none' (public client) requires config.pkce = true"
  end

  if c.introspect_jwts and not introspection then
    return nil, "config.introspect_jwts requires 'introspection' in config.auth_methods"
  end

  if code and not session then
    return nil, "'authorization_code' requires 'session' in config.auth_methods"
  end

  -- The managed logout endpoint requires one of the client's sign-out URLs.
  if c.provider == "cognito" and session and is_set(c.logout_path) and not is_set(c.post_logout_redirect_uri) then
    return nil, "config.provider 'cognito' with config.logout_path needs config.post_logout_redirect_uri "
                .. "(one of the app client's allowed sign-out URLs)"
  end

  if session then
    if type(c.session_secret_fallbacks) == "table" then
      for _, f in ipairs(c.session_secret_fallbacks) do
        if short_secret(f) or not is_set(f) then
          return nil, "config.session_secret_fallbacks values must be at least 32 bytes"
        end
      end
    end
    -- browser sessions need HTTP: a route that only accepts gRPC cannot use them
    local protocols = entity.protocols
    if type(protocols) == "table" and not contains(protocols, "http") and not contains(protocols, "https") then
      return nil, "'session' and 'authorization_code' need the http or https protocol"
    end
    if c.session_storage == "redis" and (type(c.redis) ~= "table" or not is_set(c.redis.host)) then
      return nil, "config.redis.host is required when config.session_storage is 'redis'"
    end
    if is_set(c.logout_path) and not plain_path(c.logout_path) then
      return nil, "config.logout_path must be a plain path (no percent escapes, ';', '//' or dot segments)"
    end
  end

  if code then
    if not is_set(c.redirect_uri) then
      return nil, "config.redirect_uri is required for 'authorization_code'"
    end
    local parsed = url.parse(c.redirect_uri)
    if not parsed or not parsed.scheme or not parsed.host then
      return nil, "config.redirect_uri must be an absolute URL"
    end
    if not parsed.path or parsed.path == "" or parsed.path == "/" then
      -- the callback path is reserved by the plugin; never the site root
      return nil, "config.redirect_uri must have a path other than /"
    end
    if parsed.params or not plain_path(parsed.path) then
      -- compared with nginx's normalized request path: both must read the same
      return nil, "config.redirect_uri must have a plain path (no percent escapes, ';', '//' or dot segments)"
    end
    if not contains(c.scopes, "openid") then
      return nil, "config.scopes must include 'openid'"
    end
    if is_set(c.logout_path) and c.logout_path == (parsed.path or "/") then
      return nil, "config.logout_path and the path of config.redirect_uri must differ"
    end
  end

  return true
end


-- Kyorux (#225): the rules on the two referenceable secrets, apart from the
-- main check and from each other. Kong skips an entity check whose field
-- sources hold a vault reference in a referenceable string field
-- (kong/db/schema/init.lua, run_entity_check); with the secrets among the
-- main check's sources, a vault reference turned every rule above off.
-- Skipping one of these for a reference is fine: that secret is set, and
-- its resolved value is checked when the plugin uses it (login.lua checks
-- the session secret's length).
local function client_secret_check(entity)
  local c = entity.config
  if type(c) ~= "table" then
    return true
  end
  local methods = c.auth_methods or {}
  if (contains(methods, "introspection") or contains(methods, "session")
      or contains(methods, "authorization_code"))
     and c.client_auth_method ~= "none" and not is_set(c.client_secret)
  then
    return nil, "config.client_secret is required unless config.client_auth_method is 'none'"
  end
  return true
end


local function session_secret_check(entity)
  local c = entity.config
  if type(c) ~= "table" or not contains(c.auth_methods or {}, "session") then
    return true
  end
  if not is_set(c.session_secret) then
    return nil, "config.session_secret is required for 'session'"
  end
  if short_secret(c.session_secret) then
    return nil, "config.session_secret must be at least 32 bytes"
  end
  return true
end


return {
  name = "kyorux-oidc",
  fields = {
    { consumer = typedefs.no_consumer },
    { protocols = typedefs.protocols_http },
    { config = {
        type = "record",
        fields = {
          -- provider
          { provider = { type = "string", required = true, default = "generic", one_of = presets.NAMES,
              description = "Identity provider preset: fills the provider-specific settings left unset with the provider's values or the standard default (`audience_claim`, `groups_claim`, `logout_redirect_param`, `logout_client_id_param`, `logout_id_token_hint`, `revoke_token_types`) and refuses `introspection` for providers without RFC 7662. Explicit settings always win. `generic` follows the standards." } },
          { issuer = typedefs.url { required = true, description = "Expected `iss`, compared exactly. Discovery is read from `<issuer>/.well-known/openid-configuration` unless `discovery_url` is set." } },
          { discovery_url = typedefs.url { description = "Discovery document URL, when the provider does not publish it under the issuer." } },
          { jwks_uri = typedefs.url { description = "JWKS URL. Overrides discovery; enough on its own for plain OAuth 2.0 issuers without discovery." } },
          { introspection_endpoint = typedefs.url { description = "RFC 7662 introspection endpoint. Overrides discovery." } },
          { end_session_endpoint = typedefs.url { description = "Provider logout URL the browser is sent to after `logout_path`. Overrides discovery and the preset fallback (with `cognito`, `/logout` on the domain of the discovered `/oauth2/authorize`, that is `https://<user pool domain>/logout`)." } },
          { revocation_endpoint = typedefs.url { description = "RFC 7009 revocation endpoint used by `revoke_tokens_on_logout`. Overrides discovery." } },
          { client_id = { type = "string", description = "Client ID at the provider. Required for introspection and the login flow." } },
          { client_secret = { type = "string", encrypted = true, referenceable = true, description = "Client secret. Required unless `client_auth_method` is `none`." } },
          { client_auth_method = { type = "string", required = true, default = "client_secret_basic",
              one_of = { "client_secret_basic", "client_secret_post", "none" },
              description = "How the plugin authenticates to the token and introspection endpoints. `none` is a public client and requires `pkce`." } },
          { ssl_verify = { type = "boolean", required = true, default = true,
              description = "Verify the provider's TLS certificate against `lua_ssl_trusted_certificate`." } },
          { timeout = { type = "integer", required = true, default = 5000, between = { 1, 60000 },
              description = "Timeout in milliseconds for each call to the provider." } },
          { http_proxy = typedefs.url { description = "Proxy for calls to http:// provider URLs: an http:// URL without user info, query or fragment." } },
          { https_proxy = typedefs.url { description = "Proxy for calls to https:// provider URLs (through CONNECT): an http:// URL without user info, query or fragment." } },
          { provider_unavailable_status = { type = "integer", required = true, default = 503, between = { 500, 599 },
              description = "Status returned when the provider cannot be reached and nothing usable is cached." } },

          -- methods and token validation
          { auth_methods = { type = "array", required = true, default = { "bearer" }, len_min = 1,
              elements = { type = "string", one_of = METHODS },
              description = "Authentication methods: `bearer` (JWT against the JWKS), `introspection` (RFC 7662), `session` (cookie) and `authorization_code` (browser login)." } },
          { audiences = { type = "array", elements = { type = "string" },
              description = "Accepted audiences. At least one must appear in `audience_claim`. Required with `bearer` and `introspection`." } },
          { audience_claim = { type = "string",
              description = "Claim compared with `audiences`. Default: `aud`; the `cognito` preset uses `client_id` (its access tokens have no `aud` unless they are bound to a resource)." } },
          { allowed_algs = { type = "array", required = true, len_min = 1,
              default = { "RS256", "PS256", "ES256" },
              elements = { type = "string", one_of = ASYMMETRIC_ALGS },
              description = "Accepted JWT signature algorithms. HMAC algorithms and `none` are never accepted." } },
          { token_types = { type = "array", elements = { type = "string" },
              description = "Accepted values of the JWT `typ` header, for example `at+jwt`. Empty: not checked." } },
          { leeway = { type = "integer", required = true, default = 30, between = { 0, 300 },
              description = "Allowed clock skew in seconds for `exp`, `nbf` and `iat`." } },
          { required_claims = { type = "array", required = true, default = { "exp" },
              elements = { type = "string" },
              description = "Claims that must be present in the token." } },
          { max_token_size = { type = "integer", required = true, default = 8192, between = { 512, 65536 },
              description = "Maximum size in bytes of a bearer token." } },
          { jwks_cache_ttl = { type = "integer", required = true, default = 3600, between = { 60, 86400 },
              description = "Seconds a fetched discovery document or JWKS is used before it is refreshed." } },
          { jwks_refresh_min_interval = { type = "integer", required = true, default = 30, between = { 1, 3600 },
              description = "Minimum seconds between forced JWKS refreshes triggered by an unknown `kid`." } },
          { jwt_cache_ttl = { type = "integer", required = true, default = 60, between = { 0, 3600 },
              description = "Maximum seconds a verified JWT bearer token is remembered per worker, so its signature is not checked again; never beyond the token's `exp`, and only until the next stored JWKS refresh, so a removed key stops being trusted. Claims are checked on every request. `0` disables the cache." } },
          { introspection_cache_ttl = { type = "integer", required = true, default = 60, between = { 0, 3600 },
              description = "Seconds an active introspection result is cached, never beyond the token's `exp`. `0` disables the cache." } },
          { introspection_negative_ttl = { type = "integer", required = true, default = 5, between = { 0, 300 },
              description = "Seconds an inactive introspection result is cached." } },
          { introspect_jwts = { type = "boolean", required = true, default = false,
              description = "Introspect JWT access tokens too, instead of validating them locally." } },

          -- scopes
          { required_scopes = { type = "array", elements = { type = "string" },
              description = "Scopes the token must carry." } },
          { scopes_match = { type = "string", required = true, default = "all", one_of = { "all", "any" },
              description = "Whether all `required_scopes` or at least one are needed." } },
          { scope_claims = { type = "array", required = true, default = { "scope", "scp" },
              elements = { type = "string" },
              description = "Claims scopes are read from; the first one present is used." } },

          -- identity and upstream
          { consumer_claim = { type = "array", elements = { type = "string" },
              description = "Claims to find a consumer: the first one present (not absent or null) is looked up, the next ones only when it is missing. Empty: no consumer mapping." } },
          { consumer_by = { type = "array", required = true, default = { "username", "custom_id" },
              elements = { type = "string", one_of = { "id", "username", "custom_id" } },
              description = "Consumer fields matched against the claim value." } },
          { consumer_required = { type = "boolean", required = true, default = true,
              description = "With `consumer_claim` set, reject the request when no consumer matches." } },
          { anonymous = { type = "string",
              description = "Consumer `id` or `username` used when authentication fails." } },
          { groups_claim = { type = "string",
              description = "Claim copied into the authenticated groups, usable by `acl`. Default: none; `groups` with the `keycloak`, `okta` and `entra` presets (present only if the provider is configured to issue it), `cognito:groups` with `cognito`." } },
          { upstream_headers = { type = "array",
              elements = { type = "record", fields = {
                { header = typedefs.header_name { required = true } },
                { claim = { type = "string", required = true } },
              } },
              description = "Claims sent to the upstream as headers. Matching client headers are always removed first, case-insensitively and with hyphens and underscores treated as equivalent. Not `Authorization` or `Cookie`." } },
          { forward_access_token = typedefs.header_name {
              description = "Session methods: send the access token to the upstream in this header. With `Authorization`, the plugin owns that header upstream: the client's value is always removed first." } },
          { forward_id_token = typedefs.header_name {
              description = "Session methods: send the ID token to the upstream in this header. Not `Authorization` or `Cookie`." } },
          { hide_credentials = { type = "boolean", required = true, default = true,
              description = "Remove the `Authorization` header and the session cookie before proxying." } },
          { run_on_preflight = { type = "boolean", required = true, default = true,
              description = "Authenticate `OPTIONS` preflight requests too." } },
          { realm = { type = "string", required = true, default = "kyorux",
              description = "Realm in the `WWW-Authenticate` header." } },

          -- browser login and session
          { redirect_uri = { type = "string",
              description = "Absolute callback URL registered at the provider. Required with `authorization_code`." } },
          { scopes = { type = "array", required = true, default = { "openid" },
              elements = { type = "string" },
              description = "Scopes requested at login. Must include `openid`." } },
          { pkce = { type = "boolean", required = true, default = true,
              description = "Use PKCE (S256) in the authorization code flow." } },
          -- Kyorux: extra authorization parameters can contain credentials.
          { extra_auth_params = { type = "map", encrypted = true, keys = { type = "string" }, values = { type = "string" },
              description = "Extra authorization request parameters, such as `prompt` or `login_hint`. They are sent to the provider but not checked in the answer: `acr_values` or `max_age` here do not require that authentication level or age." } },
          { session_secret = { type = "string", encrypted = true, referenceable = true,
              description = "Secret that protects the session cookie, at least 32 bytes, the same on every node." } },
          { session_secret_fallbacks = { type = "array", encrypted = true,
              elements = { type = "string", referenceable = true },
              description = "Previous secrets still accepted when reading sessions, for rotation. Each at least 32 bytes." } },
          { session_storage = { type = "string", required = true, default = "cookie", one_of = { "cookie", "redis" },
              description = "Where session data is kept." } },
          { redis = redis_schema.config_schema },
          { session_cookie_name = typedefs.cookie_name { required = true, default = "kyorux",
              description = "Prefix of the session cookie names: each issuer, client and verification policy gets `<name>_oidc_<8 hex>`." } },
          { session_cookie_secure = { type = "boolean", required = true, default = true } },
          { session_cookie_samesite = { type = "string", required = true, default = "Lax",
              one_of = { "Lax", "Strict", "None" } } },
          { session_idle_timeout = { type = "integer", required = true, default = 900, between = { 60, 2592000 } } },
          { session_absolute_timeout = { type = "integer", required = true, default = 86400, between = { 60, 31536000 } } },
          { session_login_rate_limit = { type = "integer", required = true, default = 20, between = { 0, 1000000 },
              description = "Maximum verified logins per issuer, client and subject per minute on each node. 0 disables the limit." } },
          { refresh_tokens = { type = "boolean", required = true, default = true,
              description = "Use the refresh token when the session's access token has expired." } },
          { logout_path = typedefs.path {
              description = "Path that ends the session (POST only). Empty: no logout endpoint." } },
          { post_logout_redirect_uri = typedefs.url {
              description = "Where the provider sends the browser after logout." } },
          { revoke_tokens_on_logout = { type = "boolean", required = true, default = false } },
          { revoke_token_types = { type = "array", len_min = 1,
              elements = { type = "string", one_of = { "refresh_token", "access_token" } },
              description = "Tokens revoked with `revoke_tokens_on_logout`, refresh token first. Defaults to both, or refresh only with `cognito` and `auth0`." } },
          { logout_redirect_param = { type = "string", match = "^[%w_%-%.]+$",
              description = "Logout parameter for the redirect URI. Defaults to `post_logout_redirect_uri` (`logout_uri` with `cognito`)." } },
          { logout_client_id_param = { type = "string", match = "^[%w_%-%.]+$",
              description = "Logout parameter for the client ID. Defaults to `client_id`." } },
          { logout_id_token_hint = { type = "boolean",
              description = "Send an `id_token_hint` when available. Defaults to true except with `cognito`." } },
          -- Kyorux: other origins allowed to post to the logout path (#203)
          { logout_allowed_origins = { type = "array", required = true, default = {},
              elements = { type = "string", custom_validator = check_origin },
              description = "Other origins (`scheme://host[:port]`, exactly as browsers send them) "
                .. "allowed to post to `logout_path`. The gateway's own origin is always allowed." } },
          { unauth_redirect_methods = { type = "array", required = true, default = { "GET", "HEAD" },
              elements = { type = "string", one_of = { "GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS" } },
              description = "Methods that may be redirected to the provider's login page; others get 401." } },
        },
    } },
  },
  entity_checks = {
    { custom_entity_check = {
        field_sources = {
          "config.auth_methods", "config.issuer", "config.discovery_url", "config.jwks_uri",
          "config.introspection_endpoint", "config.end_session_endpoint", "config.revocation_endpoint",
          -- never a referenceable string field here (client_secret,
          -- session_secret): a vault reference would skip the whole check
          "config.audiences", "config.client_id",
          "config.client_auth_method", "config.pkce", "config.ssl_verify",
          "config.introspect_jwts", "config.session_storage", "config.redis",
          "config.redirect_uri", "config.scopes", "config.logout_path",
          "config.session_secret_fallbacks", "config.forward_access_token", "config.forward_id_token",
          "config.upstream_headers", "config.http_proxy", "config.https_proxy", "config.provider",
          "config.post_logout_redirect_uri", "config.logout_redirect_param", "config.logout_client_id_param", "protocols",
        },
        fn = entity_check,
    } },
    { custom_entity_check = {
        field_sources = { "config.auth_methods", "config.client_auth_method", "config.client_secret" },
        fn = client_secret_check,
    } },
    { custom_entity_check = {
        field_sources = { "config.auth_methods", "config.session_secret" },
        fn = session_secret_check,
    } },
  },
}
