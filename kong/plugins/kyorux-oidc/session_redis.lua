-- Kyorux: OpenID Connect plugin (#182), Redis session storage.
-- Spec: docs/specs/kyorux-oidc.md §6.4
--
-- lua-resty-session's Redis storage saves an existing session with a
-- pipeline (SET of the new record, EXPIRE of the old one) and returns the
-- pipeline's reply table as is. lua-resty-redis marks a command that Redis
-- rejected (for example SET under maxmemory) with { false, err } inside
-- that table, which is truthy, so the save looked successful while the new
-- record was never stored, and the pipeline had already shortened the old
-- record to stale_ttl. This wrapper writes with its own connection: a save
-- that replaces a record retires the old one and stores the new one in one
-- script (#227), and any rejected command is an error. It also caps every record at the login's deadline, and keeps a
-- grant record (`keep_alive` in its configuration) alive only while it is
-- read: it never outlives the session's rolling timeout after its last use.
local redis = require "resty.session.redis"
local resty_redis = require "resty.redis"
local get_name = require("resty.session.utils").get_name


local type = type
local ipairs = ipairs
local tostring = tostring
local setmetatable = setmetatable


local _M = {}


local function checked(res, err)
  if not res then
    return nil, err
  end
  if type(res) == "table" then
    for _, reply in ipairs(res) do
      if type(reply) == "table" and reply[1] == false then
        return nil, "redis command failed: " .. tostring(reply[2])
      end
    end
  end
  return res
end
_M._checked = checked


local metatable = {}
metatable.__index = metatable


-- Shortens a record to ARGV[1] seconds, never lengthens it: one script,
-- so a concurrent save cannot slip between the TTL read and the EXPIRE.
local EXPIRE_SCRIPT = [[
local ttl = redis.call("ttl", KEYS[1])
if ARGV[2] == "grant" and ttl ~= -2 then
  redis.call("set", "kyorux_oidc:retired:" .. KEYS[1], "1", "EX", tonumber(ARGV[1]) + 1)
end
if ttl > tonumber(ARGV[1]) or ttl == -1 then
  return redis.call("expire", KEYS[1], ARGV[1])
end
return 0
]]


-- Kyorux (#227): saves a record and retires the one it replaces in one
-- script, so a failure between the two can never leave the old record
-- current (renewable, with the scopes a refresh removed). The old record is
-- retired first (as EXPIRE_SCRIPT does): if the save then fails, neither
-- record looks current and the request fails as a storage outage.
-- KEYS: new record, old record. ARGV: value, ttl, stale ttl, "grant" or
-- "session".
local SAVE_SCRIPT = [[
local ttl = redis.call("ttl", KEYS[2])
if ARGV[4] == "grant" and ttl ~= -2 then
  redis.call("set", "kyorux_oidc:retired:" .. KEYS[2], "1", "EX", tonumber(ARGV[3]) + 1)
end
if ttl > tonumber(ARGV[3]) or ttl == -1 then
  redis.call("expire", KEYS[2], ARGV[3])
end
return redis.call("set", KEYS[1], ARGV[1], "EX", ARGV[2])
]]


-- Extend only current grants below half their lifetime. The retirement
-- marker expires after the shortened record. Writes are best effort.
local GET_KEEP_SCRIPT = [[
local value = redis.call("get", KEYS[1])
if value then
  local ttl = redis.call("ttl", KEYS[1])
  if ttl > tonumber(ARGV[3]) and ttl < tonumber(ARGV[2])
     and redis.call("exists", "kyorux_oidc:retired:" .. KEYS[1]) == 0 then
    redis.pcall("expire", KEYS[1], ARGV[1])
  end
end
return value
]]


local function connect(self)
  local c = self.config
  local red = self.redis_new()
  red:set_timeouts(c.connect_timeout, c.send_timeout, c.read_timeout)
  local ok, err = red:connect(c.host, c.port, {
    ssl = c.ssl, ssl_verify = c.ssl_verify, server_name = c.server_name,
    username = c.username, password = c.password, db = c.database, pool = c.pool,
  })
  if not ok then
    return nil, err or "cannot connect"
  end
  return red
end


-- What is left of the login's absolute deadline (set by the plugin for the
-- request), or nil.
local function left_of_login()
  local deadline = ngx.ctx.kyorux_oidc_login_deadline
  if type(deadline) == "number" then
    return math.floor(deadline - ngx.time())
  end
  return nil
end


-- The longest a record of this storage may live from now: the login's
-- deadline and, for a record kept alive while in use, `keep_alive`.
function metatable:max_ttl()
  local max = left_of_login()
  local keep = self.config.keep_alive
  if type(keep) == "number" and keep > 0 and (not max or keep < max) then
    max = keep
  end
  return max
end


-- Shortens the previous record to stale_ttl. Returns true, or nil, err.
function metatable:expire_old(name, old_key, stale_ttl)
  local red, err = connect(self)
  if not red then
    return nil, err
  end
  local res
  res, err = red:eval(EXPIRE_SCRIPT, 1, get_name(self.inner, name, old_key), stale_ttl,
                      self.config.keep_alive and "grant" or "session")
  if res == nil or res == false then
    red:close()
    return nil, err or "expire failed"
  end
  red:set_keepalive(60000, 100)
  return true
end


-- The TTL of a record written now, or nil when the login has ended.
-- lua-resty-session 4.2.0 computes the TTL of a saved session with its time
-- arguments swapped (session.lua:1233 against :356), so a late save could
-- outlive the login: the plugin sets the login's absolute deadline, and
-- what is left of it is taken at the write (after connecting, #227). A
-- record kept alive while in use (the grant) starts with its keep-alive
-- time. The session record keeps at least the issuing route's retention
-- (#227): a rolling save by a route with a shorter timeout would otherwise
-- end it early for the routes that allow more.
function metatable:record_ttl(ttl)
  if not self.config.keep_alive then
    local floor = ngx.ctx.kyorux_oidc_session_lifetime
    if type(floor) == "number" and (type(ttl) ~= "number" or ttl < floor) then
      ttl = floor
    end
  end
  local max = self:max_ttl()
  if max then
    if max < 1 then
      return nil
    end
    if self.config.keep_alive or (type(ttl) == "number" and ttl > max) then
      ttl = max
    end
  end
  return ttl
end


function metatable:set(name, key, value, ttl, current_time, old_key, stale_ttl, metadata, ...)
  if metadata then
    -- not used by the plugin (no session metadata): the library's own path
    ttl = self:record_ttl(ttl)
    if not ttl then
      return nil, "the login has ended"
    end
    return checked(self.inner:set(name, key, value, ttl, current_time, old_key, stale_ttl, metadata, ...))
  end
  local red, err = connect(self)
  if not red then
    return nil, err
  end
  ttl = self:record_ttl(ttl)
  if not ttl then
    red:set_keepalive(60000, 100)
    return nil, "the login has ended"
  end
  local res
  if old_key then
    res, err = red:eval(SAVE_SCRIPT, 2, get_name(self.inner, name, key), get_name(self.inner, name, old_key),
                        value, ttl, stale_ttl, self.config.keep_alive and "grant" or "session")
  else
    res, err = red:set(get_name(self.inner, name, key), value, "EX", ttl)
  end
  if res ~= "OK" then
    red:close()
    return nil, "redis command failed: " .. tostring(err or res)
  end
  red:set_keepalive(60000, 100)
  return true
end


function metatable:get(name, key, ...)
  local keep = self.config.keep_alive
  if type(keep) ~= "number" or keep <= 0 then
    return self.inner:get(name, key, ...)
  end
  local red, err = connect(self)
  if not red then
    return nil, err
  end
  local ttl = math.max(1, self:max_ttl() or keep)
  local res
  res, err = red:eval(GET_KEEP_SCRIPT, 1, get_name(self.inner, name, key),
                      ttl, math.ceil(ttl / 2), self.config.legacy_floor or -1)
  if err then
    red:close()
    return nil, err
  end
  red:set_keepalive(60000, 100)
  if res == ngx.null or res == false then
    return nil
  end
  return res
end


function metatable:delete(...)
  return checked(self.inner:delete(...))
end


function metatable:read_metadata(...)
  return self.inner:read_metadata(...)
end


function _M.new(configuration)
  return setmetatable({
    inner = redis.new(configuration),
    config = configuration or {},
    redis_new = function() return resty_redis:new() end,
  }, metatable)
end


return _M
