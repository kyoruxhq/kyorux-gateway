local declarative = require "kong.db.declarative"
local constants = require "kong.constants"
-- Kyorux: coordinate bounded database probes across workers.
local concurrency = require "kong.concurrency"

local ngx = ngx
local ngx_log = ngx.log
local ngx_NOTICE = ngx.NOTICE
local ngx_DEBUG = ngx.DEBUG

local tonumber = tonumber
local kong = kong
local fmt = string.format

local get_current_hash = declarative.get_current_hash


local worker_count = ngx.worker.count()
local kong_shm     = ngx.shared.kong

local is_dbless = kong.configuration.database == "off"
local is_control_plane = kong.configuration.role == "control_plane"

local PLUGINS_REBUILD_COUNTER_KEY = constants.PLUGINS_REBUILD_COUNTER_KEY
local ROUTERS_REBUILD_COUNTER_KEY = constants.ROUTERS_REBUILD_COUNTER_KEY
local DECLARATIVE_EMPTY_CONFIG_HASH = constants.DECLARATIVE_EMPTY_CONFIG_HASH

local KONG_STATUS_READY = "kong:status:ready"

-- Kyorux: use the transport peer, before any real-IP header processing.
-- An explicitly bound local interface is also usable by the local CLI.
local function is_local_request()
  local peer = ngx.var.realip_remote_addr or ngx.var.remote_addr
  return peer and (peer == "unix:" or peer == "::1"
                   or peer:match("^127%.%d+%.%d+%.%d+$")
                   or peer:match("^::ffff:127%.%d+%.%d+%.%d+$")
                   or peer == ngx.var.server_addr)
end

local function is_dbless_ready(router_rebuilds, plugins_iterator_rebuilds)
  if router_rebuilds < worker_count then
    return false, fmt("router builds not yet complete, router ready"
      .. " in %d of %d workers", router_rebuilds, worker_count)
  end

  if plugins_iterator_rebuilds < worker_count then
    return false, fmt("plugins iterator builds not yet complete, "
      .. "plugins iterator ready in %d of %d workers",
      plugins_iterator_rebuilds, worker_count)
  end

  local current_hash = get_current_hash()

  if not current_hash then
    return false, "no configuration available (configuration hash is not initialized)"
  end

  if current_hash == DECLARATIVE_EMPTY_CONFIG_HASH then
    return false, "no configuration available (empty configuration present)"
  end

  return true
end


local function is_traditional_ready(router_rebuilds, plugins_iterator_rebuilds)
    -- traditional mode builds router from database once inside `init` phase
    if router_rebuilds == 0 then
      return false, "router builds not yet complete"
    end

    if plugins_iterator_rebuilds == 0 then
      return false, "plugins iterator build not yet complete"
    end

    return true
end

-- Kyorux: only opt-in PostgreSQL readiness checks have a total deadline.
local function database_ready()
  local timeout = kong.configuration.kyorux_readiness_pg_timeout
  if not is_dbless and timeout > 0 then
    local key = "kong:status:ready:database"
    local ready = kong_shm:get(key)
    if ready ~= nil then
      return ready
    end
    local result, err = concurrency.with_worker_mutex({
      name = key,
      timeout = 0,
      exptime = timeout / 1000 + 1,
    }, function()
      -- Another worker may have finished between the read and the lock.
      local cached = kong_shm:get(key)
      if cached ~= nil then
        return cached
      end
      local ok = not not kong.db.connector:check_readiness(timeout)
      kong_shm:safe_set(key, ok, 1)
      return ok
    end)
    -- Kyorux: a concurrent request waits for the running probe's result,
    -- within its own database budget.
    if err == "timeout" then
      local deadline = ngx.now() + timeout / 1000
      repeat
        result = kong_shm:get(key)
        if result ~= nil then
          return result
        end
        local remaining = deadline - ngx.now()
        if remaining <= 0 then
          break
        end
        ngx.sleep(math.min(0.01, remaining))
      until false
    end
    return result
  end

  local ok = kong.db:connect() -- for dbless, always ok
  if ok then
    kong.db:close()
  end
  return ok
end


--[[
Checks if Kong is ready to serve.

@return boolean indicating if Kong is ready to serve.
@return string|nil an error message if Kong is not ready, or nil otherwise.
--]]
local function is_ready()
  local ok = database_ready()
  if not ok then
    return false, "failed to connect to database"
  end

  if is_control_plane then
    return true
  end

  local router_rebuilds =
      tonumber(kong_shm:get(ROUTERS_REBUILD_COUNTER_KEY)) or 0
  local plugins_iterator_rebuilds =
      tonumber(kong_shm:get(PLUGINS_REBUILD_COUNTER_KEY)) or 0

  local err
  -- full check for dbless mode
  if is_dbless then
    ok, err = is_dbless_ready(router_rebuilds, plugins_iterator_rebuilds)

  else
    ok, err = is_traditional_ready(router_rebuilds, plugins_iterator_rebuilds)
  end

  return ok, err
end

return {
  ["/status/ready"] = {
    GET = function(self, dao, helpers)
      local ready = kong_shm:get(KONG_STATUS_READY)
      if ready == false then
        return kong.response.exit(503, { message = "draining" })
      end

      local ok, err = is_ready()
      if ok then
        ngx_log(ngx_DEBUG, "ready for proxying")
        return kong.response.exit(200, { message = "ready" })

      else
        ngx_log(ngx_NOTICE, "not ready for proxying: ", err)
        return kong.response.exit(503, { message = err })
      end
    end,

    POST = function(self, dao, helpers)
      -- Kyorux: only local callers can change readiness. A drain expires
      -- unless explicitly made persistent; resuming restores normal checks.
      if not is_local_request() then
        return kong.response.exit(403)
      end

      local params = self.params or {}
      if params.status == "ready" then
        kong_shm:delete(KONG_STATUS_READY)
        return kong.response.exit(204)
      end

      if params.status == "draining" then
        local ttl = params.ttl == nil and 3600 or tonumber(params.ttl)
        if not ttl or ttl < 0 or ttl > 2147483 or ttl % 1 ~= 0 then
          return kong.response.exit(400, { message = "Invalid drain TTL" })
        end

        local ok, err = kong_shm:safe_set(KONG_STATUS_READY, false, ttl)
        if not ok then
          kong.log.err("could not set drain status: ", err)
          return kong.response.exit(500)
        end
        return kong.response.exit(204)
      end

      return kong.response.exit(400)
    end
  },
}
