-- Kyorux: OpenID Connect plugin (#182), browser login and sessions.
-- Spec: docs/specs/kyorux-oidc.md §6.3-§6.5
--
-- The authorization code flow, refresh and logout are implemented here on
-- top of lua-resty-session. Every call to the provider goes through
-- provider.request (TLS settings, size cap) and ID tokens are verified with
-- the same code and key cache as bearer tokens.
local cjson = require "cjson.safe"
local url = require "socket.url"
local resty_session = require "resty.session"
local redis = require "resty.redis"
local digest = require "resty.openssl.digest"
local cipher = require "resty.openssl.cipher"
local rand = require "resty.openssl.rand"
local base64 = require "ngx.base64"
local to_hex = require("resty.string").to_hex
local provider = require "kong.plugins.kyorux-oidc.provider"
local token = require "kong.plugins.kyorux-oidc.token"
local log = require "kong.plugins.kyorux-oidc.log"
local state = require "kong.plugins.kyorux-oidc.state"
local urls = require "kong.plugins.kyorux-oidc.urls"
local presets = require "kong.plugins.kyorux-oidc.presets"


local ngx = ngx
local kong = kong
local type = type
local pairs = pairs
local ipairs = ipairs
local tostring = tostring
local tonumber = tonumber
local concat = table.concat
local remove = table.remove
local find = string.find
local match = string.match
local lower = string.lower
local sub = string.sub
local gsub = string.gsub
local byte = string.byte
local format = string.format
local min = math.min
local max = math.max
local floor = math.floor
local unescape_uri = ngx.unescape_uri
local encode_args = ngx.encode_args
local encode_base64url = base64.encode_base64url
local decode_base64url = base64.decode_base64url


local _M = {}


local SHM = "kyorux_oidc"
local PENDING_TTL = 300       -- a login must come back within 5 minutes
local MAX_PENDING = 3         -- parallel logins per browser (tabs)
local MAX_TARGET = 512        -- longer original URLs return to "/"
local LOGIN_COOKIE_SUFFIX = "_login"
local LID_COOKIE_SUFFIX = "_lid"     -- Redis storage: which login the browser holds
local GRANT_COOKIE_SUFFIX = "_g"     -- the session's tokens, apart from its idle activity
local FAILED_TTL = 5          -- a failed refresh is not retried for this long
local REDIS_STORAGE = "kong.plugins.kyorux-oidc.session_redis"
local DEFAULT_LIFETIME = 300  -- access tokens with no known expiry
local REFRESHED_TTL = 30      -- §6.4: requests with the old cookie reuse the refresh
local REFRESH_MARGIN = 10     -- refresh this many seconds before the access token expires


local RESERVED_PARAMS = {
  client_id = true, response_type = true, scope = true, redirect_uri = true,
  state = true, nonce = true, code_challenge = true, code_challenge_method = true,
  response_mode = true, request = true, request_uri = true, dpop_jkt = true,
}


local function has(list, value)
  for _, v in ipairs(list or {}) do
    if v == value then
      return true
    end
  end
  return false
end


-- a configured value: not nil and not the schema's null
local function is_set(v)
  return v ~= nil and v ~= ngx.null and v ~= ""
end


local function sha256_hex(s)
  return to_hex(digest.new("sha256"):final(s))
end


local function random(n)
  local b, err = rand.bytes(n)
  if not b then
    return nil, err
  end
  return encode_base64url(b)
end


-- Failure results understood by the handler.
local function unauthorized(err)
  return nil, "unauthorized", err
end

local function unavailable(err)
  return nil, "unavailable", err
end

local function failed(err)
  return nil, "error", err
end

-- Kyorux: a request the plugin refuses outright (#203)
local function forbidden(err)
  return nil, "forbidden", err
end

-- not a usable answer from the provider: a provider fault, never a
-- verdict on the grant or the login
local function invalid(err)
  return nil, "invalid", err
end

-- a complete response; the handler sends it as is
local function respond(status, headers, body)
  return nil, "response", function()
    return kong.response.exit(status, body, headers)
  end
end


-- §6.3: only the request's own path, as a relative URL. Anything a browser
-- or nginx could resolve differently from the plain path (encoded slashes,
-- backslashes or dots, dot segments) falls back to "/".
function _M.sanitize_target(target)
  if type(target) ~= "string" or target == "" or #target > MAX_TARGET then
    return "/"
  end
  if find(target, "^/[^/\\]") == nil and target ~= "/" then
    return "/"
  end
  local path = match(target, "^([^?#]*)")
  local lpath = lower(path)
  if find(lpath, "%%2f") or find(lpath, "%%5c") or find(lpath, "%%2e") or find(path, "\\", 1, true) then
    return "/"
  end
  if find(path, "/%.%.?/") or find(path, "/%.%.?$") then
    return "/"
  end
  local decoded = unescape_uri(unescape_uri(target))
  if find(decoded, "^//") or find(decoded, "^/\\") or find(decoded, "%c") then
    return "/"
  end
  return target
end


local function callback_path(conf)
  local parsed = conf.redirect_uri and url.parse(conf.redirect_uri)
  return parsed and parsed.path or nil
end
_M._callback_path = callback_path


-- "callback", "logout" or nil: paths the plugin answers itself, whatever
-- credential the request carries (§6.3, §6.5).
function _M.reserved_endpoint(conf)
  local path = ngx.var.uri
  if has(conf.auth_methods, "authorization_code") and path == callback_path(conf) then
    return "callback"
  end
  if has(conf.auth_methods, "session") and conf.logout_path and path == conf.logout_path
     and kong.request.get_method() == "POST"
  then
    return "logout"
  end
  return nil
end


-- Session secrets (§5.5). A vault reference that cannot be resolved arrives
-- as an empty string; a session key derived from it would be public, so a
-- primary secret under 32 bytes stops the request, and such fallbacks are
-- left out.
local fallback_warned = setmetatable({}, { __mode = "k" })

local function secrets(conf)
  local secret = conf.session_secret
  if type(secret) ~= "string" or #secret < 32 then
    return nil
  end
  local fallbacks
  for _, f in ipairs(conf.session_secret_fallbacks or {}) do
    if type(f) == "string" and #f >= 32 then
      fallbacks = fallbacks or {}
      fallbacks[#fallbacks + 1] = f
    elseif not fallback_warned[conf] then
      fallback_warned[conf] = true
      log.err("a session_secret_fallbacks value is shorter than 32 bytes or did not resolve; it is ignored")
    end
  end
  return secret, fallbacks
end
_M._secrets = secrets


-- The name a verified Redis certificate is checked against: server_name,
-- or else the host (nginx checks the peer's name only when one is given;
-- nginx 1.31.8 ngx_ssl_check_host matches an IPv4 address, or an IPv6 one
-- in brackets, against the certificate's IP addresses).
local function redis_server_name(r)
  if type(r.server_name) == "string" and r.server_name ~= "" then
    return r.server_name
  end
  if r.ssl and r.ssl_verify and type(r.host) == "string" and r.host ~= "" then
    if find(r.host, ":", 1, true) and not find(r.host, "^%[") then
      return "[" .. r.host .. "]"
    end
    return r.host
  end
  return nil
end
_M._redis_server_name = redis_server_name


-- Connection pool per Redis endpoint, database, user, password and TLS
-- settings: a pooled connection keeps the AUTH and SELECT state it was
-- opened with, so it is never shared with a different configuration.
local function redis_pool(r)
  return concat({
    "kyorux-oidc", tostring(r.host), tostring(r.port), tostring(r.database or 0),
    tostring(r.username or ""), sha256_hex(tostring(r.password or "")),
    tostring(r.ssl), tostring(r.ssl_verify), tostring(redis_server_name(r) or ""),
  }, "|")
end
_M._redis_pool = redis_pool


-- The session belongs to an issuer, a client and the policy that admitted
-- it (where the keys come from, TLS verification, proxies, algorithms,
-- clock leeway, PKCE): a route with a weaker policy never shares sessions
-- with a stricter one. Routes that differ only in authorization
-- requirements, or in refresh_tokens, do share sessions (a route that does
-- not refresh still follows the refreshes of the others, see authenticate).
local audiences = setmetatable({}, { __mode = "k" })

local function audience(conf)
  local cached = audiences[conf]
  if cached then
    return cached
  end
  local algs = {}
  for i, a in ipairs(conf.allowed_algs or {}) do
    algs[i] = a
  end
  table.sort(algs)
  local policy = sha256_hex(concat({
    conf.discovery_url or "", conf.jwks_uri or "", tostring(conf.ssl_verify),
    conf.http_proxy or "", conf.https_proxy or "", concat(algs, ","),
    tostring(conf.leeway), tostring(conf.pkce),
  }, "|"))
  cached = "kyorux-oidc|" .. conf.issuer .. "|" .. (conf.client_id or "") .. "|" .. sub(policy, 1, 16)
  audiences[conf] = cached
  return cached
end


-- Each session (issuer, client and policy) has its own cookie,
-- <session_cookie_name>_oidc_<8 hex>: lua-resty-session keeps one creation
-- time and one set of cookies for everything in a cookie, so sessions of
-- different instances in one cookie would overwrite each other's refreshed
-- tokens and share their absolute timeout. Routes with the same issuer,
-- client and policy share the session. The fixed "_oidc_" part lets every
-- instance recognize every other instance's cookies, whatever their prefix
-- (hide_credentials).
local COOKIE_INFIX = "_oidc_"

local function cookie_name(conf)
  return conf.session_cookie_name .. COOKIE_INFIX .. sub(sha256_hex(audience(conf)), 1, 8)
end
_M._cookie_name = cookie_name


-- The Secure flag of the cookies the plugin writes itself: lua-resty-session
-- 4.2.0 forces it with SameSite=None (session.lua:2694), and a browser
-- refuses a SameSite=None cookie without it.
local function cookie_secure(conf)
  return conf.session_cookie_secure or conf.session_cookie_samesite == "None"
end
_M._cookie_secure = cookie_secure


local function rolling_timeout(conf)
  return min(conf.session_absolute_timeout, max(3600, 4 * conf.session_idle_timeout))
end


-- A login is two lua-resty-session sessions under one audience policy:
--   the session (<cookie>): who is logged in, { lid, n, t, dl }; idle
--     activity touches it, and its idle and absolute timeouts apply;
--   the grant (<cookie>_g): the tokens, { lid, idr, at, ae, ax, rt, sc, rs };
--     written only at login and with a refresh's result (by the request
--     that refreshed, and by those that found its shared result), never
--     touched.
-- So a response that only extends the idle time, also one that reaches the
-- browser after a refresh's response, never brings back older tokens; and
-- with Redis storage the session's ID no longer changes on a refresh.
--
-- `retire`: a configuration that opens a session whatever its idle,
-- rolling and absolute times, only to end it (logout, a new login). Routes
-- that share a session can have different timeouts, and a session that one
-- of them no longer accepts may still be valid on another.
local function session_config(conf, secret, fallbacks, retire)
  local idle = conf.session_idle_timeout
  local o = {
    audience = audience(conf),
    secret = secret,
    secret_fallbacks = fallbacks,
    cookie_name = cookie_name(conf),
    cookie_path = "/",
    cookie_secure = conf.session_cookie_secure,
    cookie_same_site = conf.session_cookie_samesite,
    cookie_http_only = true,
    remember = false,
    idling_timeout = idle,
    -- the session is saved (rolling offset reset) only after 3/4 of the
    -- rolling timeout, so it must be well above the idle timeout
    rolling_timeout = rolling_timeout(conf),
    absolute_timeout = conf.session_absolute_timeout,
    -- Record activity whenever the cookie clock advances (whole seconds).
    touch_threshold = 0,
    -- with Redis storage, a rolling save keeps the previous record this
    -- long: it holds no tokens, and a request with the older cookie (a
    -- touch that reached the browser after the rolling save) still opens it
    -- and saves it again, so the browser gets a current cookie back
    stale_ttl = max(REFRESHED_TTL, idle),
  }
  if retire then
    -- 0 disables each check (lua-resty-session 4.2.0 session.lua:676-757);
    -- the cookie is still authenticated, and the login's own deadline (dl)
    -- still decides whether there is anything left to end
    o.idling_timeout, o.rolling_timeout, o.absolute_timeout = 0, 0, 0
  end
  if conf.session_storage == "redis" then
    local r = conf.redis
    o.storage = REDIS_STORAGE
    o[REDIS_STORAGE] = {
      host = r.host,
      port = r.port,
      -- an empty value means none (lua-resty-session would send AUTH "")
      username = r.username ~= "" and r.username or nil,
      password = r.password ~= "" and r.password or nil,
      database = r.database,
      ssl = r.ssl,
      ssl_verify = r.ssl_verify,
      server_name = redis_server_name(r),
      connect_timeout = r.timeout,
      send_timeout = r.timeout,
      read_timeout = r.timeout,
      pool = redis_pool(r),
    }
  end
  return o
end
_M._session_config = session_config


-- The grant: same policy, storage and cookie attributes; no idle or rolling
-- timeout (the session's apply), the same absolute timeout counted from the
-- login (a save keeps the creation time).
local function grant_config(conf, secret, fallbacks, retire)
  local o = session_config(conf, secret, fallbacks, retire)
  o.audience = "kyorux-oidc-grant|" .. o.audience
  o.cookie_name = o.cookie_name .. GRANT_COOKIE_SUFFIX
  local lifetime = o.rolling_timeout
  o.idling_timeout = 0
  o.rolling_timeout = 0
  -- with Redis storage, a refreshed grant keeps its previous record this
  -- long, as long as requests with the old cookie reuse the refresh
  o.stale_ttl = REFRESHED_TTL
  local store = o[REDIS_STORAGE]
  if store and not retire then
    -- the record lives as long as the session's would (its rolling
    -- timeout) after it was last read, never past the login's deadline;
    -- one a refresh replaced is not kept alive (session_redis.lua). Not
    -- when only opening it to end it (logout, a new login)
    store.keep_alive = ngx.ctx.kyorux_oidc_grant_lifetime or lifetime
    -- A predecessor shortened by the previous implementation has no
    -- retirement marker. Keep its original 30-second bound during upgrade.
    store.legacy_floor = ngx.ctx.kyorux_oidc_legacy_login and REFRESHED_TTL
  end
  return o
end
_M._grant_config = grant_config


local function new_session(conf, retire, config)
  local secret, fallbacks = secrets(conf)
  if not secret then
    return failed("session_secret is shorter than 32 bytes or did not resolve")
  end
  return resty_session.new((config or session_config)(conf, secret, fallbacks, retire))
end


local function new_grant(conf, retire)
  return new_session(conf, retire, grant_config)
end


local TOKEN_FIELDS = { "idr", "at", "ae", "ax", "rt", "sc", "rs" }


-- What each of the two sessions stores of a user.
local function identity_of(user)
  return { lid = user.lid, n = user.n, t = user.t, dl = user.dl, rolling = user.rolling }
end


local function tokens_of(user)
  local g = { lid = user.lid }
  for _, k in ipairs(TOKEN_FIELDS) do
    g[k] = user[k]
  end
  return g
end


-- The user of a login: identity from the session, tokens from the grant of
-- the same login; nil when either is missing or they do not belong together.
local function merged(identity, grant)
  if type(identity) ~= "table" or type(grant) ~= "table" or type(identity.lid) ~= "string"
     or grant.lid ~= identity.lid
  then
    return nil
  end
  local user = identity_of(identity)
  for _, k in ipairs(TOKEN_FIELDS) do
    user[k] = grant[k]
  end
  return user
end
_M._merged = merged


-- Pending logins live in their own short-lived cookie (<cookie>_login),
-- never in the session store: a request that starts a login writes nothing
-- to Redis, and the cookie's size is bounded (MAX_PENDING, MAX_TARGET).
-- It is always rebuilt from a new session, so its 5-minute lifetime counts
-- from the latest login (each entry also carries its own time).
local function login_session_config(conf, secret, fallbacks)
  return {
    -- the same admission policy as the session it leads to: a pending
    -- login from a route without PKCE never completes on one with it
    audience = "kyorux-oidc-login|" .. audience(conf),
    secret = secret,
    secret_fallbacks = fallbacks,
    cookie_name = cookie_name(conf) .. LOGIN_COOKIE_SUFFIX,
    cookie_path = "/",
    cookie_secure = conf.session_cookie_secure,
    cookie_same_site = conf.session_cookie_samesite,
    cookie_http_only = true,
    remember = false,
    idling_timeout = PENDING_TTL,
    rolling_timeout = PENDING_TTL,
    absolute_timeout = PENDING_TTL,
  }
end


-- Clears a cookie that no longer opens (expired, or from an old secret):
-- the browser keeps sending it (no Max-Age) until it is cleared.
-- Its chunks (<name>2 to <name>9, lua-resty-session) go too.
local function clear_cookie(conf, name)
  for i = 1, 9 do
    local n = i == 1 and name or name .. i
    if ngx.var["cookie_" .. n] then
      kong.response.add_header("Set-Cookie", n .. "=; Path=/; Max-Age=0; HttpOnly"
                               .. (cookie_secure(conf) and "; Secure" or "")
                               .. "; SameSite=" .. conf.session_cookie_samesite)
    end
  end
end


-- Returns the pending entries still in their 5 minutes, and a function
-- that writes a new pending-login cookie with the given entries (or clears
-- it when there are none); or nil, kind, err.
local function login_cookie(conf)
  local secret, fallbacks = secrets(conf)
  if not secret then
    return failed("session_secret is shorter than 32 bytes or did not resolve")
  end
  local config = login_session_config(conf, secret, fallbacks)
  local current = resty_session.new(config)
  local opened = current:open()
  local now = ngx.time()
  local pending = {}
  local stored = opened and current:get("p")
  if type(stored) == "table" then
    for _, e in ipairs(stored) do
      if type(e) == "table" and type(e.t) == "number" and now - e.t < PENDING_TTL then
        pending[#pending + 1] = e
      end
    end
  end
  local function write(entries)
    if #entries == 0 then
      if opened then
        return current:destroy()
      end
      clear_cookie(conf, config.cookie_name)
      return true
    end
    -- a new session: new creation time, so the cookie lives 5 minutes from now
    local fresh = resty_session.new(config)
    fresh:set("p", entries)
    return fresh:save()
  end
  return pending, write
end


-- Opens the browser session, or its grant (`retire`: see session_config).
-- Returns session, opened; or nil, kind, err.
local function open_session(conf, retire, config)
  local session, kind, nerr = new_session(conf, retire, config)
  if not session then
    return nil, kind, nerr
  end
  local ok, err = session:open()
  if ok then
    return session, true
  end
  if err and find(err, "unable to load session (", 1, true) then
    -- the session store (Redis) failed; not the same as "no session"
    return unavailable("session storage: " .. err)
  end
  return session, false
end


local function open_grant(conf, retire)
  return open_session(conf, retire, grant_config)
end


-- Session data for this plugin's audience:
--   p: pending logins { s = state, n = nonce, v = code_verifier, t = time, r = target, c = scope,
--      e = started on a route with the entra preset }
--   u (session): the logged-in user { lid = login id, n = nonce of the login, t = login
--      time, dl = the login's absolute deadline }
--   g (grant): its tokens { lid, idr = raw ID token, at = access token, ae = when to
--      refresh it, ax = when it expires, rt = refresh token, sc = granted scope,
--      rs = scope requested at login, sent on refresh (entra preset) }


-- Cookie header without any kyorux-oidc cookie, of this instance or of
-- any other (another prefix, another issuer or client on the same host):
-- <prefix>_oidc_<8 hex> (sessions) and <prefix>_oidc_<8 hex>_login
-- (pending logins), each with its chunks (lua-resty-session names them
-- <cookie>2 to <cookie>9, no separator). Returns nil when nothing else is
-- left. nginx matches cookie names case-insensitively, and so does this.
local function is_plugin_cookie(ln)
  -- chunk suffix
  local base = match(ln, "^(.-)[2-9]$")
  for _, n in ipairs({ ln, base }) do
    if match(n, "_oidc_%x%x%x%x%x%x%x%x$") or match(n, "_oidc_%x%x%x%x%x%x%x%x" .. LOGIN_COOKIE_SUFFIX .. "$")
       or match(n, "_oidc_%x%x%x%x%x%x%x%x" .. LID_COOKIE_SUFFIX .. "$")
       or match(n, "_oidc_%x%x%x%x%x%x%x%x" .. GRANT_COOKIE_SUFFIX .. "$")
    then
      return true
    end
  end
  return false
end


function _M.filter_session_cookies(cookie)
  local kept = {}
  for pair in cookie:gmatch("[^;]+") do
    local n = pair:match("^%s*([^=%s]+)")
    if not (n and is_plugin_cookie(lower(n))) then
      kept[#kept + 1] = pair:gsub("^%s+", "")
    end
  end
  return #kept > 0 and concat(kept, "; ") or nil
end


-- Removes the session cookies from the upstream request (§9.2 hide_credentials).
function _M.strip_session_cookie()
  -- every Cookie header the client sent (nginx joins them with "; "), not
  -- only the first one get_header returns; the session itself is read from
  -- all of them
  local cookie = ngx.var.http_cookie
  if not cookie then
    return
  end
  local rest = _M.filter_session_cookies(cookie)
  if rest == cookie then
    return
  end
  if rest then
    kong.service.request.set_header("Cookie", rest)
  else
    kong.service.request.clear_header("Cookie")
  end
end


---------------------------------------------------------------------------
-- Coordination: refresh lock, refreshed-session markers and used states.
-- Per node with cookie storage: locks in the kyorux_oidc_state dictionary
-- (never evicted, state.lua), refresh results and used states in the
-- kyorux_oidc cache. Through Redis with Redis storage, so every node
-- sees the same lock (§6.4).
---------------------------------------------------------------------------

local function redis_connect(conf)
  local r = conf.redis
  local red = redis:new()
  red:set_timeouts(r.timeout, r.timeout, r.timeout)
  local ok, err = red:connect(r.host, r.port, {
    ssl = r.ssl,
    ssl_verify = r.ssl_verify,
    server_name = redis_server_name(r),
    username = r.username,
    password = r.password,
    db = r.database,
    pool = redis_pool(r),
  })
  if not ok then
    return nil, err
  end
  return red
end


local function redis_done(red)
  red:set_keepalive(60000, 100)
end


-- A lease counts as held only with more than state.MARGIN seconds left,
-- in Redis as in the shared dictionary.
local MARGIN_MS = tostring(state.MARGIN * 1000)

local UNLOCK_SCRIPT = [[
if redis.call("get", KEYS[1]) == ARGV[1] then
  return redis.call("del", KEYS[1])
end
return 0
]]

local OWNS_SCRIPT = [[
if redis.call("get", KEYS[1]) == ARGV[1] and redis.call("pttl", KEYS[1]) > tonumber(ARGV[2]) then
  return 1
end
return 0
]]

local SET_IF_OWNER_SCRIPT = [[
if redis.call("get", KEYS[1]) == ARGV[1] and redis.call("pttl", KEYS[1]) > tonumber(ARGV[4]) then
  redis.call("set", KEYS[2], ARGV[2], "EX", ARGV[3])
  return 1
end
return 0
]]


local coord = {}


-- true when the key was added (first use), false when it already existed
function coord.add_once(conf, key, ttl)
  if conf.session_storage == "redis" then
    local red, err = redis_connect(conf)
    if not red then
      return nil, err
    end
    local res, rerr = red:set("kyorux_oidc:" .. key, "1", "NX", "EX", ttl)
    redis_done(red)
    if rerr then
      return nil, rerr
    end
    return res == "OK"
  end
  -- in the cache, not in kyorux_oidc_state: anyone can reach the callback,
  -- and these must never crowd out logout records or locks. A forcible add
  -- never fails for lack of room; an entry evicted before its pending
  -- login expires only weakens a second line of defence (the provider accepts a code
  -- once, and the nonce binds the ID token to this login)
  local dict = ngx.shared[SHM]
  if not dict then
    return nil, "lua_shared_dict " .. SHM .. " is not defined"
  end
  local ok, err = dict:add(key, true, ttl)
  if not ok and err ~= "exists" then
    return nil, err
  end
  return ok == true
end


-- Cached values (refresh results, failure backoff): Redis, or the
-- kyorux_oidc cache, where losing one only costs another provider call.
function coord.get(conf, key)
  if conf.session_storage == "redis" then
    local red, err = redis_connect(conf)
    if not red then
      return nil, err
    end
    local v, rerr = red:get("kyorux_oidc:" .. key)
    redis_done(red)
    if rerr then
      return nil, rerr
    end
    return v ~= ngx.null and v or nil
  end
  local dict = ngx.shared[SHM]
  return dict and dict:get(key) or nil
end


function coord.set(conf, key, value, ttl)
  if conf.session_storage == "redis" then
    local red, err = redis_connect(conf)
    if not red then
      return nil, err
    end
    local _, rerr = red:set("kyorux_oidc:" .. key, value, "EX", ttl)
    redis_done(red)
    if rerr then
      return nil, rerr
    end
    return true
  end
  local dict = ngx.shared[SHM]
  if not dict then
    return nil, "lua_shared_dict " .. SHM .. " is not defined"
  end
  return dict:set(key, value, ttl)
end


local function redis_unlock(premature, conf, handle)
  if premature then
    return
  end
  local red = redis_connect(conf)
  if red then
    red:eval(UNLOCK_SCRIPT, 1, "kyorux_oidc:" .. handle.key, handle.owner)
    redis_done(red)
  end
end


-- Takes the lock for key, waiting up to `wait` seconds. The lock lives
-- `hold` seconds, longer than any refresh, and only its owner releases it.
-- Returns a handle, or nil, err ("timeout" when another request kept it).
function coord.lock(conf, key, wait, hold)
  if conf.session_storage ~= "redis" then
    -- in their own dictionary (#228); the state dictionary when a custom
    -- nginx template does not declare it
    return state.lock(key, wait, hold, ngx.shared[state.LOCKS] and state.LOCKS or nil)
  end
  local owner = random(16)
  if not owner then
    return nil, "cannot generate a lock owner"
  end
  local lock_key = "lock|" .. key
  local deadline = ngx.now() + wait
  repeat
    local red, cerr = redis_connect(conf)
    if not red then
      return nil, cerr
    end
    -- Kyorux (#227): the lease starts when Redis runs the SET, at the
    -- earliest when it is sent; its local expiry is counted from then, so a
    -- slow reply never makes this request think it holds the lock longer
    ngx.update_time()
    local sent = ngx.now()
    local res, rerr = red:set("kyorux_oidc:" .. lock_key, owner, "NX", "PX", floor(hold * 1000))
    redis_done(red)
    if rerr then
      -- the SET may have run before its reply was lost: release a lock this
      -- owner may hold (best effort), rather than block the login's refresh
      -- for the whole hold
      local handle = { key = lock_key, owner = owner }
      redis_unlock(false, conf, handle)
      return nil, rerr
    end
    if res == "OK" then
      return { key = lock_key, owner = owner, expires = sent + hold }
    end
    ngx.sleep(0.05)
  until ngx.now() >= deadline
  return nil, "timeout"
end


-- Writes key only while the lock is held by this handle, with more than
-- the margin left: atomically with the check in Redis; in the shared
-- dictionary with nothing that yields in between (state.lua). Returns
-- true, false (lock lost), or nil, err.
function coord.set_if_owner(conf, handle, key, value, ttl)
  if conf.session_storage == "redis" then
    local red, err = redis_connect(conf)
    if not red then
      return nil, err
    end
    local res, rerr = red:eval(SET_IF_OWNER_SCRIPT, 2, "kyorux_oidc:" .. handle.key,
                               "kyorux_oidc:" .. key, handle.owner, value, ttl, MARGIN_MS)
    redis_done(red)
    if rerr then
      return nil, rerr
    end
    return res == 1
  end
  local dict = ngx.shared[SHM]
  if not dict then
    return nil, "lua_shared_dict " .. SHM .. " is not defined"
  end
  if not state.held(handle) then
    return false
  end
  return dict:set(key, value, ttl)
end


-- Whether the lock is still held by this handle, with more than the
-- margin left.
function coord.owns(conf, handle)
  if conf.session_storage ~= "redis" then
    return state.held(handle)
  end
  local red = redis_connect(conf)
  if not red then
    return false
  end
  local res, err = red:eval(OWNS_SCRIPT, 1, "kyorux_oidc:" .. handle.key, handle.owner, MARGIN_MS)
  redis_done(red)
  return not err and res == 1
end


function coord.unlock(conf, handle)
  if not handle or handle.released then
    return
  end
  if conf.session_storage ~= "redis" then
    return state.unlock(handle)
  end
  handle.released = true
  if ngx.get_phase() == "log" then
    -- no cosockets in the log phase; the lock also expires on its own
    ngx.timer.at(0, redis_unlock, conf, handle)
    return
  end
  redis_unlock(false, conf, handle)
end


-- Held refresh lock of the current request, released in the log phase too
-- in case the request ends early.
function _M.release_lock()
  ngx.ctx.kyorux_oidc_deadline = nil
  local held = ngx.ctx.kyorux_oidc_lock
  if held then
    ngx.ctx.kyorux_oidc_lock = nil
    coord.unlock(held.conf, held.handle)
  end
end


-- Refreshed session data shared with requests that still carry the old
-- cookie, encrypted with a key derived from the session secret
-- (AES-256-GCM), so neither the shared dictionary nor Redis hold tokens in
-- clear.
local function marker_key(secret)
  return digest.new("sha256"):final("kyorux-oidc refreshed-session marker|" .. secret)
end


local function seal(secret, data, aad)
  local plain = cjson.encode(data)
  local iv = rand.bytes(12)
  local c = cipher.new("aes-256-gcm")
  local enc, err = c:encrypt(marker_key(secret), iv, plain, false, aad)
  if not enc then
    return nil, err
  end
  local tag = c:get_aead_tag(16)
  return encode_base64url(iv .. tag .. enc)
end


local function unseal_one(secret, sealed, aad)
  local raw = type(sealed) == "string" and decode_base64url(sealed)
  if not raw or #raw < 29 then
    return nil
  end
  local iv, tag, enc = sub(raw, 1, 12), sub(raw, 13, 28), sub(raw, 29)
  local plain = cipher.new("aes-256-gcm"):decrypt(marker_key(secret), iv, enc, false, aad, tag)
  local data = plain and cjson.decode(plain)
  return type(data) == "table" and data or nil
end
-- Tries every accepted secret (primary and fallbacks), so a marker sealed
-- by a node that has not rotated yet is still read. Returns data; nil when
-- there is no marker; or nil, err when one exists but cannot be read.
local function unseal(keys, sealed, aad)
  if sealed == nil then
    return nil
  end
  if type(keys) == "string" then
    keys = { keys }
  end
  for _, k in ipairs(keys) do
    local data = unseal_one(k, sealed, aad)
    if data then
      return data
    end
  end
  return nil, "unreadable marker"
end
_M._seal, _M._unseal = seal, unseal


---------------------------------------------------------------------------
-- ID tokens
---------------------------------------------------------------------------

-- `aud` must contain client_id; any other audience must be one this
-- instance trusts (`audiences`); with several audiences, or whenever it is
-- present, `azp` must be client_id (OIDC Core §3.1.3.7 steps 3 to 5).
local function id_token_audience_ok(conf, claims)
  local aud = claims and claims.aud
  if type(aud) == "string" then
    aud = { aud }
  end
  if type(aud) ~= "table" or #aud == 0 then
    return false
  end
  local mine = false
  for _, a in ipairs(aud) do
    if type(a) ~= "string" then
      return false
    end
    if a == conf.client_id then
      mine = true
    elseif not has(conf.audiences, a) then
      return false
    end
  end
  if not mine then
    return false
  end
  if #aud > 1 or token.present(claims.azp) then
    return claims.azp == conf.client_id
  end
  return true
end
_M._id_token_audience_ok = id_token_audience_ok


-- Verifies a raw ID token. `expect` holds nonce (required at login) and,
-- after a refresh, the subject and nonce of the original token (OIDC Core
-- §12.2). Returns claims, or nil, kind, err with kind "unauthorized" (the
-- token does not fit: signature, issuer, audience, subject, nonce, times),
-- "invalid" (not a usable token at all, or an algorithm this instance does
-- not accept: a provider fault) or "unavailable".
-- Revokes tokens at the provider (logout, and a refresh that finds the
-- login logged out); defined with logout below.
local revoke_tokens


local function verify_id_token(conf, raw, expect)
  local jwt, err = token.parse(raw)
  if not jwt then
    return invalid("ID token: " .. err)
  end
  local ok, herr = token.check_header(jwt, { allowed_algs = conf.allowed_algs })
  if not ok then
    return invalid("ID token: " .. herr)
  end
  local key, kind, kerr = provider.signing_key(conf, jwt.header.alg, jwt.header.kid)
  if not key then
    if kind == provider.UNAVAILABLE then
      return unavailable(kerr)
    end
    if expect.sub ~= nil then
      -- Kyorux (#227): a refresh. The ID token comes straight from the
      -- token endpoint; a key this node cannot find yet (a rotation its JWKS
      -- cache has not caught up with: forced refresh rate limited or
      -- failed) is a provider-side condition, not a token that does not
      -- fit: the refresh backs off and the login stays
      return invalid("ID token: " .. tostring(kerr))
    end
    return unauthorized("ID token: " .. tostring(kerr))
  end
  if not token.verify_signature(jwt, key) then
    return unauthorized("ID token: invalid signature")
  end

  local claims = jwt.claims
  local now = ngx.time()
  local leeway = conf.leeway
  if claims.iss ~= conf.issuer then
    return unauthorized("ID token: issuer mismatch")
  end
  if not id_token_audience_ok(conf, claims) then
    return unauthorized("ID token: audience or azp mismatch")
  end
  if type(claims.sub) ~= "string" or claims.sub == "" then
    return unauthorized("ID token: missing sub")
  end
  if type(claims.exp) ~= "number" or now >= claims.exp + leeway then
    return unauthorized("ID token: missing or past exp")
  end
  if type(claims.iat) ~= "number" or now + leeway < claims.iat then
    return unauthorized("ID token: missing or future iat")
  end
  if claims.nbf ~= nil and (type(claims.nbf) ~= "number" or now + leeway < claims.nbf) then
    return unauthorized("ID token: not valid yet")
  end
  if expect.nonce ~= nil and claims.nonce ~= expect.nonce then
    return unauthorized("ID token: nonce mismatch")
  end
  if expect.sub ~= nil and claims.sub ~= expect.sub then
    return unauthorized("ID token: subject changed")
  end
  if expect.refreshed_nonce ~= nil and token.present(claims.nonce) and claims.nonce ~= expect.refreshed_nonce then
    return unauthorized("ID token: nonce changed")
  end
  return claims
end
_M._verify_id_token = verify_id_token


---------------------------------------------------------------------------
-- Calls to the token endpoint
---------------------------------------------------------------------------

local function endpoint(conf, name)
  local discovery, err = provider.discovery(conf)
  if not discovery then
    return unavailable(err)
  end
  local value = discovery[name]
  if type(value) ~= "string" or value == "" then
    return nil, "missing", "discovery has no " .. name
  end
  return value
end


local function safe_code(v)
  -- an OAuth error code: short, from a fixed alphabet; anything else is not logged
  if type(v) == "string" and #v <= 64 and find(v, "^[%w_%-%.]+$") then
    return v
  end
  return "-"
end


-- POST to the token endpoint. Returns the decoded JSON object, or nil,
-- kind, err: "unavailable" (transport, 5xx, not JSON), "unauthorized" (the
-- provider rejected the grant: 400 or 401 with an OAuth error) or
-- "invalid" (a 200 answer that is not a usable token response: a provider
-- fault, never a verdict on the grant).
-- `uri`: the token endpoint when the caller already resolved it.
local function token_request(conf, params, deadline, uri)
  local kind, err
  if not uri then
    uri, kind, err = endpoint(conf, "token_endpoint")
    if not uri then
      return nil, kind == "missing" and "unavailable" or kind, err
    end
  end
  local headers = {
    ["Content-Type"] = "application/x-www-form-urlencoded",
    Accept = "application/json",
  }
  provider.client_auth(conf, params, headers)
  local status, body = provider.request(conf, "POST", uri, encode_args(params), headers, deadline)
  if not status then
    return unavailable("token endpoint: " .. tostring(body))
  end
  local json = cjson.decode(body)
  local error_code = type(json) == "table" and type(json.error) == "string" and json.error or nil
  if (status == 400 or status == 401) and error_code then
    -- RFC 6749 §5.2: the provider rejected the grant or the client
    return unauthorized("token endpoint returned " .. status .. " " .. safe_code(error_code))
  end
  if status ~= 200 then
    -- 5xx, throttling (429), redirects, missing endpoint...: not a verdict
    -- on the grant
    return unavailable("token endpoint returned " .. status .. " " .. safe_code(error_code))
  end
  if type(json) ~= "table" then
    return unavailable("token endpoint returned an invalid response")
  end
  if type(json.access_token) ~= "string" or json.access_token == ""
     or type(json.token_type) ~= "string" or lower(json.token_type) ~= "bearer"
  then
    return invalid("token response without a bearer access_token")
  end
  for _, name in ipairs({ "id_token", "refresh_token", "scope" }) do
    if json[name] ~= nil and type(json[name]) ~= "string" then
      return invalid("token response has an invalid " .. name)
    end
  end
  if json.expires_in ~= nil then
    -- some providers send it as a string
    local n = tonumber(json.expires_in)
    -- LuaJIT's tonumber also accepts "nan" and "inf"
    if not n or n ~= n or n < 0 or n == math.huge then
      return invalid("token response has an invalid expires_in")
    end
    json.expires_in = n
  end
  return json
end


-- When to refresh the access token: shortly before it expires (a quarter
-- of its lifetime, at most REFRESH_MARGIN seconds), from expires_in or the
-- `exp` of a JWT access token (read without verification, only to time the
-- refresh), or DEFAULT_LIFETIME when the response says neither.
local function token_lifetime(json, now)
  if type(json.expires_in) == "number" then
    return floor(json.expires_in)
  end
  local jwt = token.is_jwt(json.access_token) and token.parse(json.access_token)
  if jwt and type(jwt.claims.exp) == "number" then
    return floor(jwt.claims.exp) - now
  end
  return DEFAULT_LIFETIME
end


-- When the access token actually expires: it is never forwarded after that.
local function access_expiry(json, now)
  return now + max(0, token_lifetime(json, now))
end


local function refresh_after(json, now)
  local lifetime
  if type(json.expires_in) == "number" then
    lifetime = floor(json.expires_in)
  else
    local jwt = token.is_jwt(json.access_token) and token.parse(json.access_token)
    if jwt and type(jwt.claims.exp) == "number" then
      lifetime = floor(jwt.claims.exp) - now
    end
  end
  if not lifetime then
    -- unknown expiry: assume a short one rather than forwarding the token
    -- until the session ends
    lifetime = DEFAULT_LIFETIME
  end
  if lifetime <= 0 then
    return now
  end
  return now + lifetime - min(REFRESH_MARGIN, floor(lifetime / 4))
end
_M._refresh_after = refresh_after


---------------------------------------------------------------------------
-- Login start (§6.3 step 1)
---------------------------------------------------------------------------

local function start_login(conf)
  local pending, write_or_kind, oerr = login_cookie(conf)
  if not pending then
    return nil, write_or_kind, oerr
  end
  local authorize, kind, err = endpoint(conf, "authorization_endpoint")
  if not authorize then
    return nil, kind == "missing" and "unavailable" or kind, err
  end

  local state, nonce = random(32), random(32)
  local verifier = conf.pkce and random(32) or nil
  if not state or not nonce or (conf.pkce and not verifier) then
    return failed("cannot generate random values")
  end
  local scope = concat(conf.scopes, " ")
  local now = ngx.time()

  -- e: the route that starts the login uses the entra preset; the callback
  -- may be handled by another route of the session
  pending[#pending + 1] = { s = state, n = nonce, v = verifier, t = now,
                            r = _M.sanitize_target(ngx.var.request_uri), c = scope,
                            e = conf.provider == "entra" or nil }
  while #pending > MAX_PENDING do
    remove(pending, 1)
  end
  local ok, serr = write_or_kind(pending)
  if not ok then
    return failed("cannot save the pending login: " .. tostring(serr))
  end

  local args = {}
  for k, v in pairs(conf.extra_auth_params or {}) do
    if not RESERVED_PARAMS[k] then
      args[k] = v
    end
  end
  args.response_type = "code"
  args.client_id = conf.client_id
  args.redirect_uri = conf.redirect_uri
  args.scope = scope
  args.state = state
  args.nonce = nonce
  if verifier then
    args.code_challenge = encode_base64url(digest.new("sha256"):final(verifier))
    args.code_challenge_method = "S256"
  end

  local location = authorize .. (find(authorize, "?", 1, true) and "&" or "?") .. encode_args(args)
  return respond(302, { Location = location, ["Cache-Control"] = "no-store" })
end


-- Only browser navigations start a login: background requests (fetch,
-- XHR, images) would otherwise replace the pending login of the tab where
-- the user is signing in. Browsers send Sec-Fetch-Mode; without it the
-- request is treated as a navigation. gRPC clients cannot follow redirects.
local function can_redirect()
  local ct = kong.request.get_header("content-type")
  if type(ct) == "string" and find(lower(ct), "^application/grpc") then
    return false
  end
  local mode = kong.request.get_header("sec-fetch-mode")
  return mode == nil or mode == "navigate"
end


local function unauthenticated(conf)
  if has(conf.auth_methods, "authorization_code")
     and has(conf.unauth_redirect_methods, kong.request.get_method())
     and can_redirect()
  then
    return start_login(conf)
  end
  return unauthorized()
end


-- Logout records (§6.5): a login ended by logout stays ended for every
-- copy of its cookie and for a refresh that was already in progress, until
-- the login's own absolute deadline. With cookie storage they live in the
-- kyorux_oidc_state dictionary, which never evicts (state.lua); with Redis
-- storage in Redis, which must not evict them either (maxmemory-policy
-- noeviction). Each login has at most one record, with a lifetime bounded
-- by its original absolute deadline.
local function login_key(conf, user)
  return "revoked|" .. sha256_hex(audience(conf) .. "|" .. tostring(user.lid or user.n))
end


-- The login's absolute deadline: fixed at login, enforced by every route.
local function login_deadline(conf, user)
  if type(user.dl) == "number" then
    return user.dl
  end
  return (tonumber(user.t) or 0) + conf.session_absolute_timeout
end


_M._login_deadline = login_deadline


local last_state_warning = 0

local function revoke_login(conf, user)
  local ttl = login_deadline(conf, user) - ngx.time() + 5
  if ttl <= 5 then
    return true
  end
  if conf.session_storage == "redis" then
    return coord.set(conf, login_key(conf, user), "1", ttl)
  end
  local ok, err = state.write("set", login_key(conf, user), true, ttl)
  local dict = ngx.shared[state.DICT]
  local now = ngx.time()
  -- free_space measures free slab pages, a conservative capacity estimate.
  if dict and now - last_state_warning >= 60 and dict:free_space() <= dict:capacity() * 0.2 then
    last_state_warning = now
    log.warn("kyorux_oidc_state has less than 20% free slab space; consider increasing its size")
  end
  return ok, err
end


local function is_revoked(conf, user)
  if conf.session_storage == "redis" then
    local v, err = coord.get(conf, login_key(conf, user))
    if err then
      return nil, err
    end
    return v ~= nil
  end
  local v, err = state.get(login_key(conf, user))
  if err then
    return nil, err
  end
  return v ~= nil
end


-- Redis storage: which login the browser holds, in its own small cookie
-- (<session cookie>_lid), sealed like refresh results and bound to the
-- session audience. A session record is replaced only by a rolling save,
-- and kept for the idle timeout after that; a session record can also end
-- before its cookie does (Redis expiry). An old copy of the cookie then
-- still authenticates but opens nothing, and this cookie is what lets a
-- logout (or a new login) still end that login everywhere.
local function lid_cookie_name(conf)
  return cookie_name(conf) .. LID_COOKIE_SUFFIX
end


local function lid_aad(conf)
  return "kyorux-oidc login id|" .. audience(conf)
end


local function write_lid_cookie(conf, user)
  if conf.session_storage ~= "redis" then
    return true
  end
  local secret = secrets(conf)
  if not secret then
    return nil, "session_secret is shorter than 32 bytes or did not resolve"
  end
  local sealed, err = seal(secret, { lid = user.lid, dl = user.dl }, lid_aad(conf))
  if not sealed then
    return nil, err
  end
  kong.response.add_header("Set-Cookie", lid_cookie_name(conf) .. "=" .. sealed .. "; Path=/; HttpOnly"
                           .. (cookie_secure(conf) and "; Secure" or "")
                           .. "; SameSite=" .. conf.session_cookie_samesite)
  return true
end


-- The login that cookie names ({ lid, dl }), or nil.
local function lid_from_cookie(conf)
  if conf.session_storage ~= "redis" then
    return nil
  end
  local raw = ngx.var["cookie_" .. lid_cookie_name(conf)]
  local primary, fallbacks = secrets(conf)
  if not raw or not primary then
    return nil
  end
  local keys = { primary }
  for _, f in ipairs(fallbacks or {}) do
    keys[#keys + 1] = f
  end
  local data = unseal(keys, raw, lid_aad(conf))
  if type(data) == "table" and type(data.lid) == "string" and type(data.dl) == "number" then
    return data
  end
  return nil
end


---------------------------------------------------------------------------
-- Callback (§6.3 step 2). Every failure here is final: the callback never
-- reaches the upstream and never falls back to the anonymous consumer.
---------------------------------------------------------------------------

local CALLBACK_ARGS = { "code", "state", "error", "iss" }


local function find_pending(pending, state)
  for i, e in ipairs(pending) do
    if e.s == state then
      return e, i
    end
  end
  return nil
end


-- A failed save: a Redis store that fails is an outage (503); a cookie
-- that cannot be written (too large) is an error (500).
local function save_failed(conf, what, err)
  local msg = "cannot save the " .. what .. ": " .. tostring(err)
  if conf.session_storage == "redis" then
    return unavailable(msg)
  end
  return failed(msg)
end


function _M.callback(conf)
  log.defer()

  if kong.request.get_method() ~= "GET" then
    return respond(405, { Allow = "GET" }, { message = "Method Not Allowed" })
  end

  local args, aerr = ngx.req.get_uri_args(32)
  if aerr then
    return respond(400, nil, { message = "Bad Request" })
  end
  for _, name in ipairs(CALLBACK_ARGS) do
    if args[name] ~= nil and type(args[name]) ~= "string" then
      -- repeated or valueless parameters
      return respond(400, nil, { message = "Bad Request" })
    end
  end

  local pending, write_or_kind, perr = login_cookie(conf)
  if not pending then
    return nil, write_or_kind, perr
  end

  local state = args.state
  local entry, index
  if state then
    entry, index = find_pending(pending, state)
  end
  if not entry then
    return unauthorized("callback state does not match a pending login")
  end

  -- Answers that need no call to the provider are refused before anything
  -- is recorded, so a request that forges a callback (with its own pending
  -- cookie) stores nothing; the pending-login cookie is left as it is (a
  -- stale copy must not rewrite it), and its entry expires with it.
  local now = ngx.time()
  if type(entry.t) ~= "number" or now - entry.t >= PENDING_TTL then
    return unauthorized("callback state expired")
  end
  if args.error then
    return unauthorized("provider returned error " .. safe_code(args.error))
  end
  if type(args.code) ~= "string" or args.code == "" then
    return unauthorized("callback without a code")
  end
  if conf.pkce and type(entry.v) ~= "string" then
    return unauthorized("pending login without a PKCE verifier")
  end

  -- RFC 9207, and where the code goes: also before anything is recorded,
  -- so a discovery outage leaves the pending login for a retry
  local discovery, derr = provider.discovery(conf)
  if not discovery then
    return unavailable(derr)
  end
  if args.iss ~= nil and args.iss ~= conf.issuer then
    return unauthorized("callback iss does not match the issuer")
  end
  if args.iss == nil and discovery.authorization_response_iss_parameter_supported == true then
    return unauthorized("callback without the iss parameter")
  end
  if type(discovery.token_endpoint) ~= "string" or discovery.token_endpoint == "" then
    return unavailable("discovery has no token_endpoint")
  end

  -- single use, also for copies of the pending-login cookie; claimed right
  -- before the code is exchanged
  -- kept only while the pending login could still come back (#228): with
  -- Redis storage these keys share the store with the logout records
  -- The marker lives at least until the pending login expires: its TTL is
  -- counted from a time no later than the write. Discovery and the store
  -- can yield, so the age is checked again after the claim: a claim that
  -- succeeds was written before the pending login expired, while any earlier
  -- claim's marker was still there.
  ngx.update_time()
  local fresh, cerr = coord.add_once(conf, "state|" .. sha256_hex(state),
                                     max(1, PENDING_TTL - (ngx.time() - entry.t)))
  if fresh == nil then
    return unavailable("cannot record the used state: " .. tostring(cerr))
  end
  if not fresh then
    -- a replay: its cookie is stale, so it never rewrites the pending logins
    return unauthorized("callback state was already used")
  end
  ngx.update_time()
  if ngx.time() - entry.t >= PENDING_TTL then
    return unauthorized("callback state expired")
  end
  -- only this login is removed: other tabs keep theirs
  remove(pending, index)
  local wok, werr = write_or_kind(pending)
  if not wok then
    log.warn("cannot update the pending logins: ", werr)
  end

  local json, kind, err = token_request(conf, {
    grant_type = "authorization_code",
    code = args.code,
    redirect_uri = conf.redirect_uri,
    code_verifier = entry.v,
  }, nil, discovery.token_endpoint)
  if not json then
    if kind == "invalid" then
      return unauthorized(err)
    end
    return nil, kind, err
  end
  if type(json.id_token) ~= "string" then
    return unauthorized("token response without an id_token")
  end

  local claims, vkind, verr = verify_id_token(conf, json.id_token, { nonce = entry.n })
  if not claims then
    if vkind == "invalid" then
      return unauthorized(verr)
    end
    return nil, vkind, verr
  end

  -- Count only verified logins, across routes for the same issuer, client
  -- and subject. The counter expires one minute after its first increment.
  -- Keep it in the evictable cache, apart from the logout records.
  local limit = conf.session_login_rate_limit or 20
  if limit > 0 then
    local key = "login-rate|" .. sha256_hex(conf.issuer .. "\0" .. conf.client_id .. "\0" .. claims.sub)
    local dict = ngx.shared[SHM]
    local count, err
    if dict then
      count, err = dict:incr(key, 1, 0, 60)
    end
    if not count then
      log.warn("cannot count the login: ", err or "OIDC cache unavailable")
    elseif count > limit then
      return respond(429, { ["Cache-Control"] = "no-store", ["Retry-After"] = "60" },
                     { message = "Too many logins; try again in a minute" })
    end
  end

  -- A new login starts a new session (new creation time, so a full
  -- absolute timeout); an older one in the browser is ended first, also
  -- one this route's timeouts no longer accept, so with Redis its record is
  -- deleted too.
  local old, opened_or_kind, serr = open_session(conf, true)
  if not old then
    return nil, opened_or_kind, serr
  end
  -- and its tokens, whether or not the session still opens (with Redis
  -- their record is deleted)
  local old_grant, gopened_or_kind, gerr = open_grant(conf, true)
  if not old_grant then
    return nil, gopened_or_kind, gerr
  end
  if opened_or_kind then
    -- Record the previous login's end for every copy of its cookie.
    local previous = old:get("u")
    if type(previous) == "table" then
      local rok, rerr = revoke_login(conf, previous)
      if not rok then
        log.warn("cannot record the end of the previous login: ", rerr)
      end
    end
    local dok, derr = old:destroy()
    if not dok then
      return save_failed(conf, "previous session", derr)
    end
  else
    -- Redis: a previous session whose record is gone still names its login
    local held = lid_from_cookie(conf)
    if held then
      local rok, rerr = revoke_login(conf, held)
      if not rok then
        log.warn("cannot record the end of the previous login: ", rerr)
      end
    end
  end
  if gopened_or_kind then
    local dok, derr = old_grant:destroy()
    if not dok then
      return save_failed(conf, "previous session", derr)
    end
  end
  local session, nkind, nerr = new_session(conf)
  if not session then
    return nil, nkind, nerr
  end
  local grant
  grant, nkind, nerr = new_grant(conf)
  if not grant then
    return nil, nkind, nerr
  end
  local lid = random(16)
  if not lid then
    return failed("cannot generate a login id")
  end
  local user = {
    idr = json.id_token,
    at = json.access_token,
    ae = refresh_after(json, now),
    ax = access_expiry(json, now),
    rt = json.refresh_token,
    -- RFC 6749 §5.1: an omitted scope means the requested one
    sc = json.scope or entry.c,
    -- Kyorux: Entra needs the original resource-qualified scope on refresh,
    -- when the route that starts or completes the login uses the preset.
    rs = (entry.e or conf.provider == "entra") and entry.c or nil,
    n = entry.n,
    lid = lid,
    t = now,
    -- the absolute deadline of this login, the same for every route
    dl = ngx.time() + conf.session_absolute_timeout,
    rolling = rolling_timeout(conf),
  }
  -- a Redis record saved for this login never outlives it (session_redis.lua)
  ngx.ctx.kyorux_oidc_login_deadline = user.dl
  -- the tokens first: a session without its grant is no login (it only
  -- starts a new one)
  grant:set("g", tokens_of(user))
  local ok, save_err = grant:save()
  if not ok then
    return save_failed(conf, "session", save_err)
  end
  session:set("u", identity_of(user))
  -- saving issues a new session ID (no fixation)
  ok, save_err = session:save()
  if not ok then
    return save_failed(conf, "session", save_err)
  end
  local lok, lerr = write_lid_cookie(conf, user)
  if not lok then
    -- the login works; only a logout with a copy of the cookie older than
    -- its record cannot end it everywhere
    log.err("cannot write the login id cookie: ", lerr)
  end

  return respond(302, { Location = _M.sanitize_target(entry.r), ["Cache-Control"] = "no-store" })
end


---------------------------------------------------------------------------
-- Refresh (§6.4)
---------------------------------------------------------------------------

-- Scopes of a refresh response, never wider than the session's grant.
local function narrowed_scope(new, old)
  if new == nil then
    return old
  end
  if type(old) ~= "string" then
    return new
  end
  local granted = {}
  for _, sc in ipairs(token.split_scopes(old)) do
    granted[sc] = true
  end
  local out = {}
  for _, sc in ipairs(token.split_scopes(new)) do
    if granted[sc] then
      out[#out + 1] = sc
    end
  end
  return concat(out, " ")
end
_M._narrowed_scope = narrowed_scope


local function refreshed_user(conf, user, json, now)
  local new = {
    idr = user.idr,
    at = json.access_token,
    ae = refresh_after(json, now),
    ax = access_expiry(json, now),
    -- providers that do not rotate refresh tokens omit it
    rt = json.refresh_token or user.rt,
    sc = narrowed_scope(json.scope, user.sc),
    rs = user.rs,
    n = user.n,
    lid = user.lid,
    t = user.t,
    dl = user.dl,
    rolling = user.rolling,
  }
  if json.id_token then
    local old = token.parse(user.idr)
    local claims, kind, err = verify_id_token(conf, json.id_token, {
      sub = old and old.claims.sub or "",
      refreshed_nonce = user.n,
    })
    if not claims then
      return nil, kind, err
    end
    new.idr = json.id_token
  end
  return new
end


-- The Set-Cookie entry a grant's save added to this response (with Redis
-- storage a single cookie: the record's header, no chunks), or nil.
local function grant_set_cookie(conf)
  local name = cookie_name(conf) .. GRANT_COOKIE_SUFFIX .. "="
  local header = ngx.header["Set-Cookie"]
  if type(header) == "string" then
    header = { header }
  end
  if type(header) ~= "table" then
    return nil
  end
  for _, entry in ipairs(header) do
    if sub(entry, 1, #name) == name then
      return entry
    end
  end
  return nil
end


-- The longest a refresh may hold its lock: discovery, the token call and
-- up to two JWKS fetches, each with several socket operations.
local function lock_hold(conf)
  return max(60, 12 * conf.timeout / 1000)
end


-- Refresh coordination is keyed by the login, its refresh token and the
-- refresh deadline of the session being refreshed: every copy of the
-- cookie that carries them (also one an idle touch rewrote) shares the
-- lock, the result and the failure backoff, while the next refresh cycle
-- (a provider that does not rotate refresh tokens sends the same one) and
-- other logins never do.
local function refresh_key(conf, user)
  return sha256_hex(concat({ audience(conf), tostring(user.lid or user.n), user.rt, tostring(user.ae) }, "|"))
end
_M._refresh_key = refresh_key


-- A shared result is followed this many refreshes forward at most (each
-- result lives 30 s; short-lived tokens can be refreshed again within it).
local MAX_SHARED_HOPS = 8


-- Shared result of a refresh another request made, or nil. When that
-- result has been refreshed again since (its own marker exists), the
-- latest one is returned: a request with an older cookie never gets
-- tokens or scopes a later refresh replaced or narrowed. Errors reading
-- it (including a marker no accepted secret opens) are returned, so a
-- request never refreshes again by mistake; the third value is true when
-- the session is known to be superseded all the same (a result that no
-- accepted secret opens, or a step after the first that cannot be read,
-- or too many steps): never its own, older grant then.
local function shared_refresh(conf, marker, keys, need_cookie)
  local latest
  local wait_until
  for hop = 1, MAX_SHARED_HOPS + 1 do
    if hop > MAX_SHARED_HOPS then
      -- still newer results: never stop at one that is not the latest
      local sealed, err = coord.get(conf, marker)
      if err then
        return nil, err, true
      end
      if sealed ~= nil then
        -- known to be superseded, the latest result unknown: final
        return nil, "more than " .. MAX_SHARED_HOPS .. " refreshes in a row", true
      end
      break
    end
    local sealed, err = coord.get(conf, marker)
    if err then
      -- past the first step this session is known to be superseded
      return nil, err, hop > 1
    end
    local data, uerr = unseal(keys, sealed, marker)
    if uerr then
      -- a result exists that no accepted secret opens: superseded all the same
      return nil, uerr, true
    end
    if not data then
      break
    end
    -- Redis publishes the rotated tokens before saving the record. A
    -- sibling may only accept that generation once it can deliver its cookie.
    while need_cookie and conf.session_storage == "redis" and not data.gc do
      wait_until = wait_until or ngx.now() + min(5, conf.timeout / 1000)
      if ngx.now() >= wait_until then
        return nil, "refreshed grant cookie is not ready", true
      end
      ngx.sleep(0.05)
      sealed, err = coord.get(conf, marker)
      if not sealed then
        return nil, err or "refresh result expired before publication", true
      end
      data, uerr = unseal(keys, sealed, marker)
      if not data then
        return nil, uerr or "invalid refresh result", true
      end
    end
    latest = data
    marker = "refreshed|" .. refresh_key(conf, data)
  end
  return latest
end
_M._shared_refresh = shared_refresh
_M._coord = coord


-- `grant` is the session's grant: the request that refreshes saves the new
-- tokens there, and only there. Returns user, wrote_cookie; or nil, kind,
-- err with kind "rejected", "unavailable", "superseded" (a later refresh
-- replaced this session's result, and the latest one cannot be found or
-- read) or "error". `keys` are the accepted session secrets, primary first.
local function refresh(conf, grant, user, keys)
  local id = refresh_key(conf, user)
  local marker = "refreshed|" .. id
  local failed_key = "refresh_failed|" .. id

  -- Another request already refreshed this refresh token, or failed to
  -- moments ago (a throttling provider is not called on every request).
  local function settled()
    local shared, gerr = shared_refresh(conf, marker, keys, true)
    if gerr then
      -- a result that cannot be read: whether this session is current is
      -- unknown, so never its own, possibly older grant
      return nil, "superseded", "refresh marker: " .. tostring(gerr)
    end
    if shared then
      return shared, false
    end
    local recent, ferr = coord.get(conf, failed_key)
    if ferr then
      return nil, "unavailable", "refresh failure marker: " .. tostring(ferr)
    end
    if recent then
      return nil, "unavailable", "the last refresh failed less than " .. FAILED_TTL .. " s ago"
    end
    return nil
  end

  local done, kind, err = settled()
  if done or kind then
    return done, kind, err
  end

  local wait = min(30, 6 * conf.timeout / 1000 + 1)
  local hold = lock_hold(conf)
  local handle, lerr = coord.lock(conf, id, wait, hold)
  if not handle then
    if lerr == "timeout" then
      return nil, "unavailable", "refresh in progress did not finish"
    end
    return nil, "unavailable", "refresh lock: " .. tostring(lerr)
  end
  ngx.ctx.kyorux_oidc_lock = { conf = conf, handle = handle }
  -- every provider call of this refresh (token endpoint, discovery, JWKS)
  -- ends before this; nothing is published or saved after it
  local deadline = handle.expires - 5
  ngx.ctx.kyorux_oidc_deadline = deadline

  -- the failure backoff, written only while this request owns the lock: a
  -- request that lost it never overrides the result of the next owner
  local function backoff()
    local sok, serr = coord.set_if_owner(conf, handle, failed_key, "1", FAILED_TTL)
    if sok == nil then
      log.warn("cannot record the failed refresh: ", serr)
    end
  end

  done, kind, err = settled()
  if done or kind then
    _M.release_lock()
    return done, kind, err
  end

  local now = ngx.time()
  local json
  -- Kyorux: use the issuing grant's scope even if another route refreshes it.
  json, kind, err = token_request(conf, {
    grant_type = "refresh_token",
    refresh_token = user.rt,
    scope = user.rs,
  }, deadline)
  if not json then
    ngx.ctx.kyorux_oidc_deadline = nil
    if kind == "invalid" then
      -- a provider fault: the login stays, as for any other failure
      kind = "unavailable"
    end
    if kind == "unavailable" then
      backoff()
    end
    _M.release_lock()
    return nil, kind == "unauthorized" and "rejected" or kind, err
  end
  -- logged out while the provider answered: the tokens it issued are never
  -- used, and are revoked when this route revokes tokens on logout (#227);
  -- checked before the ID token too, so no early return skips it
  local function logged_out_meanwhile()
    local revoked, verr = is_revoked(conf, user)
    if revoked == false then
      return nil
    end
    _M.release_lock()
    if verr then
      return "unavailable", "logout record: " .. tostring(verr)
    end
    if conf.revoke_tokens_on_logout then
      revoke_tokens(conf, { rt = json.refresh_token, at = json.access_token })
    end
    return "rejected", "logged out during the refresh"
  end
  local lkind, lerr = logged_out_meanwhile()
  if lkind then
    ngx.ctx.kyorux_oidc_deadline = nil
    return nil, lkind, lerr
  end

  local new, rkind, rerr = refreshed_user(conf, user, json, now)
  ngx.ctx.kyorux_oidc_deadline = nil
  -- and again after the ID token check (it may have fetched keys), before
  -- any return on its result
  lkind, lerr = logged_out_meanwhile()
  if lkind then
    return nil, lkind, lerr
  end
  if not new then
    if rkind == "invalid" then
      -- an ID token that is not a usable token: a provider fault, the
      -- login stays
      rkind = "unavailable"
    end
    if rkind ~= "unauthorized" then
      backoff()
    end
    _M.release_lock()
    return nil, rkind == "unauthorized" and "rejected" or rkind, rerr
  end

  -- The marker below is published only while this request still owns the
  -- lock (checked atomically with the write, with a margin), so a late
  -- answer is kept when it can be and dropped when another request may
  -- already be refreshing. A published marker is the committed result:
  -- the next owner of the lock reads it instead of calling the provider,
  -- so saving the same result in this session afterwards is always safe.
  local function in_time()
    return ngx.now() < deadline
  end


  local function outlived()
    _M.release_lock()
    log.err("a refresh outlived its lock; its tokens are dropped")
    return nil, "unavailable", "the refresh outlived its lock"
  end
  if not in_time() then
    return outlived()
  end

  -- shared before the session is saved: if the save fails, requests with
  -- the old cookie still use the rotated refresh token for REFRESHED_TTL
  local mark, merr = seal(keys[1], new, marker)
  if mark then
    local sok, serr_marker = coord.set_if_owner(conf, handle, marker, mark, REFRESHED_TTL)
    if sok == false then
      return outlived()
    end
    if not sok then
      merr = serr_marker
    end
  end
  if merr then
    log.warn("cannot share the refreshed session: ", merr)
    -- nothing committed: this result is only this request's while it
    -- still owns the lock
    if not in_time() or not coord.owns(conf, handle) then
      return outlived()
    end
  end

  grant:set("g", tokens_of(new))
  local ok, serr = grant:save()
  if not ok then
    _M.release_lock()
    log.err("refreshed tokens could not be saved in the session (the provider may see the old refresh token again): ", serr)
    local _, skind, smsg = save_failed(conf, "session", serr)
    if skind == "unavailable" then
      -- Kyorux (#227): never the earlier grant either: the refresh may have
      -- narrowed its scopes, so no route goes on with it (outage, as for a
      -- superseded grant), whatever forward_access_token says
      skind = "superseded"
    end
    return nil, skind, smsg
  end
  if mark and conf.session_storage == "redis" then
    -- with Redis, the shared result also carries this grant's cookie: a
    -- request that finds it gives its browser that same cookie, so every
    -- answer points at this one record (none is created per request, and
    -- a logout deletes it); sealed like the rest of the result
    local gc = grant_set_cookie(conf)
    if gc then
      local shared = {}
      for k, v in pairs(new) do
        shared[k] = v
      end
      shared.gc = gc
      local sealed = seal(keys[1], shared, marker)
      if sealed then
        local sok, gerr = coord.set_if_owner(conf, handle, marker, sealed, REFRESHED_TTL)
        if sok == nil then
          log.warn("cannot share the refreshed grant cookie: ", gerr)
        end
      end
    end
  end
  _M.release_lock()
  return new, true
end


---------------------------------------------------------------------------
-- Session authentication (§6.4)
---------------------------------------------------------------------------

-- The session's ID token claims, if they still fit this configuration.
local function session_claims(conf, user)
  if type(user) ~= "table" or type(user.idr) ~= "string" then
    return nil
  end
  local jwt = token.parse(user.idr)
  local claims = jwt and jwt.claims
  if not claims or claims.iss ~= conf.issuer or not id_token_audience_ok(conf, claims) then
    return nil
  end
  return claims
end


-- Ends this instance's session and its grant (either may be nil, or not
-- open); other instances' sessions stay.
local function end_session(session, grant)
  local first_err
  for _, s in ipairs({ grant or false, session or false }) do
    if s and s.state == "open" then
      local ok, err = s:logout()
      if not ok then
        first_err = first_err or err or "session logout failed"
      end
    end
  end
  if first_err then
    return nil, first_err
  end
  return true
end


-- A request that found another request's refresh result gives its
-- browser that result's grant too: if the answer of the request that
-- refreshed reaches the browser late (a slow upstream, a long poll) or
-- never, the browser still holds the new tokens. With Redis it is the
-- refreshing request's own grant cookie (carried by the result), so no
-- record is created per request; with cookie storage the same tokens are
-- saved into this answer's grant cookie. Never for a login that ended
-- meanwhile (this request may have waited for the refresh).
local function keep_shared(conf, grant, latest)
  local ended, err = is_revoked(conf, latest)
  if ended == nil then
    return unavailable("logout record: " .. tostring(err))
  end
  if ended then
    return unauthenticated(conf)
  end
  if conf.session_storage == "redis" then
    kong.response.add_header("Set-Cookie", latest.gc)
    return true
  end
  grant:set("g", tokens_of(latest))
  local ok, serr = grant:save()
  if not ok then
    return save_failed(conf, "refreshed grant", serr)
  end
  return true
end
_M._keep_shared = keep_shared


-- Returns { claims, scopes, access_token, id_token }, or nil, kind, err:
-- kind "unauthorized", "unavailable", "error" or "response" (err is then a
-- function that sends the prepared response).
function _M.authenticate(conf)
  local session, opened_or_kind, serr = open_session(conf)
  if not session then
    return nil, opened_or_kind, serr
  end

  -- who is logged in, from the session; the tokens, from its grant
  local identity = opened_or_kind and session:get("u")
  local grant, user
  if type(identity) == "table" then
    -- a Redis record read or saved from here on never outlives the login
    -- (session_redis.lua)
    ngx.ctx.kyorux_oidc_login_deadline = login_deadline(conf, identity)
    -- Keep the issuing route's retention policy when a sibling refreshes.
    -- Older identity cookies have no rolling field and use the route default.
    ngx.ctx.kyorux_oidc_grant_lifetime = identity.rolling
    -- Kyorux (#227): the session record too: a rolling save by a route with
    -- a shorter timeout keeps it at least as long as the issuing route needs
    -- (session_redis.lua); each route still applies its own timeouts
    ngx.ctx.kyorux_oidc_session_lifetime = identity.rolling
    ngx.ctx.kyorux_oidc_legacy_login = identity.rolling == nil
    local gopened_or_kind, gerr
    grant, gopened_or_kind, gerr = open_grant(conf)
    if not grant then
      return nil, gopened_or_kind, gerr
    end
    user = merged(identity, gopened_or_kind and grant:get("g"))
  end
  -- checked on every request: the configuration may have changed since login
  local claims = session_claims(conf, user)
  if not claims then
    return unauthenticated(conf)
  end
  if ngx.time() >= login_deadline(conf, user) then
    return unauthenticated(conf)
  end
  local revoked, verr = is_revoked(conf, user)
  if revoked == nil then
    return unavailable("logout record: " .. tostring(verr))
  end
  if revoked then
    return unauthenticated(conf)
  end

  local now = ngx.time()
  local access_token = user.at

  -- the session's idle time is extended on every request that keeps it,
  -- also one answered 503 (an outage of the provider never idles out a
  -- session in use): it holds no tokens, so a touch is always safe
  local function touched()
    local ok, rerr = session:refresh()
    if not ok then
      log.warn("cannot extend the session: ", rerr)
    end
  end
  local function outage(err)
    touched()
    return unavailable(err)
  end

  -- a session this route cannot refresh keeps its access token until it
  -- actually expires (the early refresh time only decides when to refresh),
  -- and goes on without it after that
  local refreshable = conf.refresh_tokens and type(user.rt) == "string"
  if type(user.ae) == "number" and now >= user.ae then
    if not refreshable and type(user.rt) == "string" then
      -- a route that does not refresh still follows what another route's
      -- refresh of this session produced (shared for 30 s), never asking
      -- the provider: never the grant a later refresh replaced or narrowed
      local primary, fallbacks = secrets(conf)
      local keys = { primary }
      for _, f in ipairs(fallbacks or {}) do
        keys[#keys + 1] = f
      end
      local latest, lerr = shared_refresh(conf, "refreshed|" .. refresh_key(conf, user), keys, true)
      if lerr then
        -- unreadable, or superseded more times than can be followed: never
        -- the older grant
        return outage("refresh marker: " .. tostring(lerr))
      end
      if latest then
        claims = session_claims(conf, latest)
        if not claims then
          return unauthorized("refreshed session does not fit this configuration")
        end
        local kept, kkind, kerr = keep_shared(conf, grant, latest)
        if not kept then
          return nil, kkind, kerr
        end
        user, access_token = latest, latest.at
      end
    end
    if not refreshable and (type(user.ax) ~= "number" or ngx.time() >= user.ax) then
      -- (no known expiry: the refresh time is the limit)
      access_token = nil
    end
    if refreshable then
      access_token = nil
      local primary, fallbacks = secrets(conf)
      local keys = { primary }
      for _, f in ipairs(fallbacks or {}) do
        keys[#keys + 1] = f
      end
      local new, wrote_or_kind, err = refresh(conf, grant, user, keys)
      local kind = not new and wrote_or_kind or nil
      if new then
        -- the same checks as for the stored session
        claims = session_claims(conf, new)
        if not claims then
          return unauthorized("refreshed session does not fit this configuration")
        end
        if not wrote_or_kind then
          -- another request's result: kept here too (see keep)
          local kept, kkind, kerr = keep_shared(conf, grant, new)
          if not kept then
            return nil, kkind, kerr
          end
        end
        user, access_token = new, new.at
      elseif kind == "rejected" then
        -- End the login, like a logout, and record its end for every copy
        -- of its cookie.
        local rok, rerr = revoke_login(conf, user)
        if not rok then
          log.warn("cannot record the end of the rejected login: ", rerr)
        end
        log.info("refresh rejected, session ended: ", err)
        local ok, lerr = end_session(session, grant)
        if not ok then
          log.warn("cannot end the session: ", lerr)
          clear_cookie(conf, cookie_name(conf))
          clear_cookie(conf, cookie_name(conf) .. GRANT_COOKIE_SUFFIX)
          clear_cookie(conf, lid_cookie_name(conf))
        end
        return unauthenticated(conf)
      elseif kind == "superseded" then
        -- never the grant of an older generation, on any route
        return outage(err)
      elseif kind == "unavailable" then
        if conf.forward_access_token then
          -- the upstream needs a valid access token
          return outage(err)
        end
        -- Kyorux (#227): the login may have been logged out while the
        -- refresh waited for the provider: checked again before going on
        -- with the earlier identity
        local again, aerr = is_revoked(conf, user)
        if again == nil then
          return unavailable("logout record: " .. tostring(aerr))
        end
        if again then
          return unauthenticated(conf)
        end
        log.warn("refresh failed, the session continues without a fresh access token: ", err)
      else
        return failed(err)
      end
    end
  end

  -- never forward an access token past its expiry (a shared refresh result
  -- can outlive a short-lived token)
  if access_token and type(user.ax) == "number" and ngx.time() >= user.ax then
    access_token = nil
    if conf.forward_access_token and refreshable then
      return outage("the access token from the provider is already expired")
    end
  end

  -- a pending-login cookie left from an earlier login is cleared once it is
  -- empty or expired
  if ngx.var["cookie_" .. cookie_name(conf) .. LOGIN_COOKIE_SUFFIX] then
    local pending, write = login_cookie(conf)
    if pending and #pending == 0 then
      write(pending)
    end
  end

  -- extends the idle timeout; writes the session cookie only when needed
  -- (see touched)
  local ok, rerr = session:refresh()
  if not ok then
    if conf.session_storage == "redis" then
      -- a failed rolling save is a storage outage like any other save
      return unavailable("cannot extend the session: " .. tostring(rerr))
    end
    log.warn("cannot extend the session: ", rerr)
  end

  return {
    claims = claims,
    scopes = type(user.sc) == "string" and token.split_scopes(user.sc) or {},
    access_token = access_token,
    access_expires = user.ax,
    -- past its expiry the request goes on without it, rather than 503
    access_optional = not refreshable,
    id_token = user.idr,
  }
end


---------------------------------------------------------------------------
-- Logout (§6.5)
---------------------------------------------------------------------------

local function revoke(conf, uri, value, hint)
  local params = { token = value, token_type_hint = hint }
  local headers = { ["Content-Type"] = "application/x-www-form-urlencoded" }
  provider.client_auth(conf, params, headers)
  local status, body = provider.request(conf, "POST", uri, encode_args(params), headers)
  if status == 200 then
    return
  end
  -- RFC 7009 §2.2.1: a provider can revoke refresh tokens and reject access tokens.
  local doc = status == 400 and type(body) == "string" and cjson.decode(body)
  if type(doc) == "table" and doc.error == "unsupported_token_type" then
    log.info("the provider does not revoke ", hint, "s; leave it out of config.revoke_token_types")
    return
  end
  log.warn("token revocation failed: ", status or body)
end


-- once per configuration object
local invalid_logout_warned = setmetatable({}, { __mode = "k" })


-- The managed login domain can differ from the issuer. Use the validated
-- authorization endpoint's origin when discovery omits the logout URL.
local function end_session_endpoint(conf, discovery)
  if is_set(conf.end_session_endpoint) then
    -- Kyorux (#225): checked again, as provider calls are, before the browser
    -- is sent there with an ID token hint (a stored configuration may predate
    -- the schema rule)
    if urls.check_provider_url(conf.end_session_endpoint, conf.ssl_verify) then
      return conf.end_session_endpoint
    end
    if not invalid_logout_warned[conf] then
      invalid_logout_warned[conf] = true
      log.warn("config.end_session_endpoint is not a valid provider URL; the provider logout is skipped")
    end
    return nil
  end
  if not discovery or discovery.end_session_endpoint then
    return discovery and discovery.end_session_endpoint
  end
  if conf.provider == "cognito" and discovery.authorization_endpoint then
    local authorization = url.parse(discovery.authorization_endpoint)
    if authorization.path == "/oauth2/authorize" and urls.parse_authority(authorization.authority) then
      return authorization.scheme .. "://" .. authorization.authority .. "/logout"
    end
  end
end
_M._end_session_endpoint = end_session_endpoint


-- `discovery`: the document already fetched, if any (fetched here when the
-- endpoint is not configured). `fetched`: the caller fetched it, so a
-- missing endpoint is the provider's.
revoke_tokens = function(conf, tokens, discovery, fetched)
  if not fetched and not is_set(conf.revocation_endpoint) then
    discovery = provider.discovery(conf)
  end
  local uri = is_set(conf.revocation_endpoint) and conf.revocation_endpoint
              or discovery and discovery.revocation_endpoint
  if type(uri) ~= "string" then
    if not fetched and not discovery then
      log.warn("token revocation skipped: no discovery document")
    elseif discovery then
      log.warn("revoke_tokens_on_logout is set but the provider has no revocation_endpoint; "
               .. "set config.revocation_endpoint")
    end
    return
  end
  local types = presets.get(conf, "revoke_token_types")
  if type(tokens.rt) == "string" and has(types, "refresh_token") then
    revoke(conf, uri, tokens.rt, "refresh_token")
  end
  if type(tokens.at) == "string" and has(types, "access_token") then
    revoke(conf, uri, tokens.at, "access_token")
  end
end


-- Kyorux: a header value for a log line: control characters escaped, cut
-- short (#203).
local function log_value(v)
  if v == nil then
    return "-"
  end
  v = sub(tostring(v), 1, 200)
  return (gsub(v, "[%c\127]", function(c)
    return format("\\x%02x", byte(c))
  end))
end


-- Kyorux: cross-site logout protection (#203). `req` holds the raw request
-- facts (see logout_request); returns true, or false, the reason and the
-- warning to log.
--
-- A browser sends Sec-Fetch-Site and Origin with a POST; a request from
-- another site is refused before the session is opened, so it changes
-- nothing. Clients that send neither header (server-side, curl) are not
-- browsers on another site and go on.
--
-- Origin is compared with the public origin of the request:
-- - From a client in trusted_ips that sends X-Forwarded-Host, only the
--   forwarded authority (with X-Forwarded-Port) counts, never the internal
--   Host; X-Forwarded-Proto gives the scheme. Lists or repeated headers are
--   refused: which entry is the public one is not knowable here.
-- - Otherwise the Host header as received, and the scheme is known only
--   with TLS on the connection itself or a trusted X-Forwarded-Proto.
-- When the scheme is not known (a load balancer that terminates TLS and
-- is not in trusted_ips: the gateway sees http on its own port while the
-- browser sends https://host), only host and port are compared. That is
-- still safe: browsers that send Sec-Fetch-Site mark a request between
-- http://host and https://host as same-site, which the first check
-- refuses, and an opaque Origin ("null") never matches. When the scheme is
-- known it must match too.
local function check_logout_origin(conf, req)
  local origin, site = req.origin, req.site
  if not origin and not site then
    return true
  end

  local oscheme, ohost, oport = urls.parse_origin(origin)
  if oscheme then
    local canonical = urls.serialize_origin(oscheme, ohost, oport)
    for _, allowed in ipairs(conf.logout_allowed_origins or {}) do
      if canonical == allowed then
        return true
      end
    end
  end

  local reason, expected
  local scheme, host, port
  if req.trusted and (find(req.xf_host or "", ",", 1, true) or find(req.xf_proto or "", ",", 1, true)
                      or find(req.xf_port or "", ",", 1, true)) then
    reason = "X-Forwarded-Host, -Proto or -Port carries more than one value"
  else
    if req.trusted and req.xf_proto then
      scheme = lower(req.xf_proto)
      if not urls.DEFAULT_PORT[scheme] then
        reason = "X-Forwarded-Proto is not http or https"
      end
    elseif req.https then
      scheme = "https"
    end
    if req.trusted and req.xf_host then
      host, port = urls.parse_authority(req.xf_host)
    else
      host, port = urls.parse_authority(req.host)
    end
    -- a trusted X-Forwarded-Port gives the public port when the host has none
    if host and not port and req.trusted and req.xf_port then
      local digits = match(req.xf_port, "^%d+$") and #req.xf_port <= 5 and req.xf_port
      port = digits and tonumber(digits)
      if not port or port < 1 or port > 65535 then
        host, port = nil, nil
        reason = "X-Forwarded-Port is not a port"
      end
    end
    -- the default port of the scheme, or of either when it is not known
    if port and ((scheme and port == urls.DEFAULT_PORT[scheme])
                 or (not scheme and (port == 80 or port == 443))) then
      port = nil
    end
    if host then
      expected = (scheme or "*") .. "://" .. host .. (port and ":" .. port or "")
    end
  end

  if not reason then
    local lsite = site and lower(site)
    if lsite and lsite ~= "same-origin" and lsite ~= "none" then
      reason = "Sec-Fetch-Site is not same-origin"
    elseif origin and not (oscheme and host and ohost == host and oport == port
                           and (not scheme or scheme == oscheme)) then
      reason = "Origin does not match this request's origin"
    end
  end
  if not reason then
    return true
  end

  -- the headers and the compared origin, never cookies or tokens
  return false, reason, "logout refused (" .. reason .. "): Origin=" .. log_value(origin)
    .. " Sec-Fetch-Site=" .. log_value(site) .. " Host=" .. log_value(req.host)
    .. " X-Forwarded-Host=" .. log_value(req.trusted and req.xf_host or nil)
    .. " compared with=" .. log_value(expected)
    .. "; behind a proxy, configure trusted_ips or logout_allowed_origins"
end
_M._check_logout_origin = check_logout_origin


-- The raw request facts for the check. ngx.var joins repeated headers
-- with ", ", so a repeated header shows up as a list.
-- Kyorux (#229): the browser sent this session's cookie but the logout
-- found no live login in it. That is expected after the session ended (it
-- timed out, or the record expired with its login), but it is also what a
-- logout route sees when its session_secret, session_storage or Redis
-- settings differ from those of the route that issued the session: it then
-- records the logout where that route never looks, and copies of the cookie
-- stay valid there. Logged once a minute per configuration.
local unopened_logout_logged = setmetatable({}, { __mode = "k" })
local function warn_unopened_logout(conf, login)
  if not ngx.var["cookie_" .. cookie_name(conf)] then
    return
  end
  ngx.update_time()
  local now = ngx.now()
  if login and type(login.dl) == "number" and login.dl <= now then
    return
  end
  local last = unopened_logout_logged[conf]
  if last and now - last < 60 then
    return
  end
  unopened_logout_logged[conf] = now
  log.warn("logout: the session cookie did not open", login and " (only its login id did)" or "",
           "; if the routes that log in use another session_secret, session_storage or ",
           "Redis server or database, this logout does not end the session there")
end
_M._warn_unopened_logout = warn_unopened_logout


local function logout_request()
  local var = ngx.var
  return {
    origin = var.http_origin,
    site = var.http_sec_fetch_site,
    host = var.http_host,
    https = var.https == "on",
    trusted = kong.ip.is_trusted(kong.client.get_ip()),
    xf_host = var.http_x_forwarded_host,
    xf_proto = var.http_x_forwarded_proto,
    xf_port = var.http_x_forwarded_port,
  }
end


function _M.logout(conf)
  -- Kyorux: before anything else, so a refused request never touches the
  -- session or sets a cookie (#203)
  local same_site, origin_err, warning = check_logout_origin(conf, logout_request())
  if not same_site then
    log.warn(warning)
    return forbidden(origin_err)
  end

  -- whatever this route's timeouts: a session it no longer accepts may
  -- still be valid on another route that shares it
  local session, opened_or_kind, serr = open_session(conf, true)
  if not session then
    return nil, opened_or_kind, serr
  end

  local identity = opened_or_kind and session:get("u")
  if type(identity) ~= "table" then
    identity = nil
  end
  -- its tokens, for revocation and the provider's logout (a grant of
  -- another login is ignored)
  local grant, gopened_or_kind, gerr = open_grant(conf, true)
  if not grant then
    return nil, gopened_or_kind, gerr
  end
  -- with Redis, a copy of the cookie whose session record is already gone
  -- still names its login in the login id cookie
  local login = identity or lid_from_cookie(conf)
  if not identity then
    warn_unopened_logout(conf, login)
  end
  local user = merged(login, gopened_or_kind and grant:get("g"))

  -- End every copy of the login when possible. Even if recording fails,
  -- continue ending the local session and clearing the browser's cookies.
  local record_failed
  if login then
    local tok, terr = revoke_login(conf, login)
    if not tok then
      record_failed = true
      log.warn("cannot record the logout: ", terr)
    end
  end

  local revoke_on = user and conf.revoke_tokens_on_logout
  local discovery
  if (revoke_on and not is_set(conf.revocation_endpoint)) or not is_set(conf.end_session_endpoint) then
    local derr
    discovery, derr = provider.discovery(conf)
    if not discovery then
      log.warn("logout without the provider's discovery document: ", derr)
    end
  end

  if revoke_on then
    -- a copy of the cookie from before a refresh: the tokens that refresh
    -- issued (still shared for 30 s) are the ones to revoke
    local tokens = user
    if type(user.rt) == "string" then
      local primary, fallbacks = secrets(conf)
      local keys = { primary }
      for _, f in ipairs(fallbacks or {}) do
        keys[#keys + 1] = f
      end
      local latest = primary and shared_refresh(conf, "refreshed|" .. refresh_key(conf, user), keys)
      if type(latest) == "table" then
        tokens = latest
      end
    end
    revoke_tokens(conf, tokens, discovery, true)
  end

  local ok, err = end_session(opened_or_kind and session, gopened_or_kind and grant)
  if not ok then
    log.warn("cannot end the session: ", err)
  end
  -- cookies that no longer open at all (another secret, tampered, or their
  -- Redis record is gone)
  if not ok or not opened_or_kind then
    clear_cookie(conf, cookie_name(conf))
  end
  if not ok or not gopened_or_kind then
    clear_cookie(conf, cookie_name(conf) .. GRANT_COOKIE_SUFFIX)
  end
  clear_cookie(conf, lid_cookie_name(conf))

  local headers = { ["Cache-Control"] = "no-store" }
  local partial_logout
  if record_failed or not ok then
    headers["X-Kyorux-Logout-Status"] = "partial"
    partial_logout = { message = "Browser logged out; other copies of the session may remain valid" }
  end
  local end_session_uri = end_session_endpoint(conf, discovery)
  if type(end_session_uri) == "string" and end_session_uri ~= "" then
    local args = { [presets.get(conf, "logout_client_id_param")] = conf.client_id }
    if is_set(conf.post_logout_redirect_uri) then
      args[presets.get(conf, "logout_redirect_param")] = conf.post_logout_redirect_uri
    end
    if user and type(user.idr) == "string" and presets.get(conf, "logout_id_token_hint") then
      args.id_token_hint = user.idr
    end
    headers.Location = end_session_uri .. (find(end_session_uri, "?", 1, true) and "&" or "?") .. encode_args(args)
    return respond(302, headers, partial_logout)
  end
  if partial_logout then
    return respond(not ok and conf.session_storage ~= "redis" and 500 or 503, headers, partial_logout)
  end
  if user and conf.provider == "cognito" and discovery then
    log.warn("no end_session_endpoint: the provider session was not ended; "
             .. "set config.end_session_endpoint to https://<user pool domain>/logout")
  end
  if conf.post_logout_redirect_uri then
    headers.Location = conf.post_logout_redirect_uri
    return respond(302, headers)
  end
  return respond(200, headers, { message = "Logged out" })
end


return _M
