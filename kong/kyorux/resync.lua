-- Kyorux: recover from lost worker events (#58, #106, Kong/kong#14997).
--
-- Worker events are delivered through bounded queues (lua-resty-events). When
-- a queue overflows, events are dropped with no retry. Cache invalidations,
-- router and plugins "version" changes, and the cluster broadcast of those
-- invalidations can all be lost. The cluster broadcast is lost because the
-- worker that handles a "dao:crud" event is the one that sends it. The node's
-- workers then keep serving the previous configuration: missing routes,
-- revoked credentials still accepted, deleted targets still used. Other nodes
-- (traditional mode) can be affected too. This lasts until a restart, because
-- those cache entries never expire (db_cache_ttl 0).
--
-- Recovery cannot travel through the same queues. Whoever detects a loss calls
-- request(), which only bumps a counter in the node's shared memory (cheap: it
-- may be called thousands of times during a large sync). Every worker polls
-- every second. One worker per node, under a short lock, then:
--   1. purges the node's shared caches (L2: kong.cache and kong.core_cache, hit
--      and miss dictionaries), so later lookups read the database;
--   2. bumps the resync generation;
--   3. for losses detected on this node, broadcasts a cluster event (stored in
--      the database, not in the worker events queues) so every other node runs
--      the same resync.
-- Each worker that sees a new generation flushes its own L1 (per-worker)
-- caches and rebuilds its balancers (targets live in worker memory). The router
-- and plugins iterator are rebuilt with a new version, because their version
-- keys were purged with the rest of L2.
-- During a burst of losses this runs at most once per POLL_INTERVAL per node,
-- and always once after the burst ends.

local _M = {}


local ngx       = ngx
local kong      = kong
local ipairs    = ipairs
local pcall     = pcall
local tostring  = tostring
local now       = ngx.now
local timer_at  = ngx.timer.at


local POLL_INTERVAL   = 1     -- seconds
local WARN_INTERVAL   = 5     -- seconds between warnings per worker
local CLUSTER_CHANNEL = "kyorux:events:resync"

-- shared memory keys (ngx.shared.kong)
local GENERATION_KEY  = "kyorux:events:resync"            -- bumped after each purge
local REQ_LOCAL_KEY   = "kyorux:events:resync:req:local"  -- losses seen on this node
local REQ_REMOTE_KEY  = "kyorux:events:resync:req:remote" -- resyncs asked by other nodes
local DONE_LOCAL_KEY  = "kyorux:events:resync:done:local"
local DONE_REMOTE_KEY = "kyorux:events:resync:done:remote"
local LOCK_KEY        = "kyorux:events:resync:lock"


local last_generation   -- generation this worker last flushed its L1 for
local last_warn = 0


local function shm()
  return ngx.shared.kong
end


local function log_from_timer(level, msg)
  -- from a timer: nginx appends the request line (which can carry secrets in
  -- Admin API paths) to logs written in request context
  local ok = timer_at(0, function()
    ngx.log(level, msg)
  end)
  if not ok then
    ngx.log(level, "[kyorux] worker events were lost; resyncing caches")
  end
end


--- Called when a worker event could not be queued (sent or received), and
-- when another node asks for a resync (remote = true). Safe to call from any
-- phase, any number of times; never raises.
function _M.request(reason, remote)
  local dict = shm()
  if dict then
    dict:incr(remote and REQ_REMOTE_KEY or REQ_LOCAL_KEY, 1, 0)
  end

  local t = now()
  if not remote and t - last_warn >= WARN_INTERVAL then
    last_warn = t
    log_from_timer(ngx.WARN, "[kyorux] worker events were lost (" .. tostring(reason) ..
                   "): this node resyncs its caches, router and plugins, " ..
                   "and asks the other nodes to do the same (Kong/kong#14997)")
  end
end


local function purge_l2()
  for _, cache in ipairs({ kong.core_cache, kong.cache }) do
    local mlcache = cache and cache.mlcache
    if mlcache then
      if mlcache.dict then
        mlcache.dict:flush_all()
      end
      if mlcache.dict_miss then
        mlcache.dict_miss:flush_all()
      end
    end
  end
end


local function flush_l1()
  for _, cache in ipairs({ kong.core_cache, kong.cache }) do
    local lru = cache and cache.mlcache and cache.mlcache.lru
    if lru then
      lru:flush_all()
    end
  end

  -- balancers keep their targets in worker memory, outside the caches
  local ok, err = pcall(function()
    require("kong.runloop.balancer.balancers").kyorux_resync()
  end)
  if not ok then
    ngx.log(ngx.ERR, "[kyorux] could not rebuild the balancers: ", err)
  end
end


local function broadcast()
  local cluster_events = kong.cluster_events
  if not cluster_events then
    return
  end
  local ok, res, err = pcall(cluster_events.broadcast, cluster_events, CLUSTER_CHANNEL,
                             tostring(ngx.worker.pid()))
  if not ok or not res then
    ngx.log(ngx.ERR, "[kyorux] could not ask the other nodes to resync: ",
            tostring(ok and err or res))
  end
end


-- One worker per node, at most once per POLL_INTERVAL: purge L2 and bump the
-- generation if a resync was requested since the last one.
local function run_pending(dict)
  local req_local   = dict:get(REQ_LOCAL_KEY) or 0
  local req_remote  = dict:get(REQ_REMOTE_KEY) or 0
  local done_local  = dict:get(DONE_LOCAL_KEY) or 0
  local done_remote = dict:get(DONE_REMOTE_KEY) or 0
  if req_local == done_local and req_remote == done_remote then
    return
  end

  if not dict:add(LOCK_KEY, true, POLL_INTERVAL) then
    return -- another worker of this node is on it (or did it < 1 s ago)
  end

  -- record what this run covers before purging: requests arriving from now
  -- on trigger the next run
  dict:set(DONE_LOCAL_KEY, req_local)
  dict:set(DONE_REMOTE_KEY, req_remote)

  purge_l2()
  dict:incr(GENERATION_KEY, 1, 0)

  local detected_here = req_local ~= done_local
  if detected_here then
    broadcast()
  end

  ngx.log(ngx.NOTICE, "[kyorux] node caches purged after lost worker events (",
          detected_here and "detected on this node" or "requested by another node", ")")
end


local function poll(premature)
  if premature then
    return
  end

  local dict = shm()
  if not dict then
    return
  end

  run_pending(dict)

  local generation = dict:get(GENERATION_KEY) or 0
  if last_generation and generation ~= last_generation then
    flush_l1()
    ngx.log(ngx.NOTICE, "[kyorux] worker caches resynced after lost worker events")
  end
  last_generation = generation
end


--- Per-worker start (Kong.init_worker, after the caches exist).
function _M.init_worker()
  local dict = shm()
  last_generation = dict and dict:get(GENERATION_KEY) or 0

  -- every worker subscribes: the one that polls the cluster events runs it
  local cluster_events = kong.cluster_events
  if cluster_events then
    local pok, ok, err = pcall(cluster_events.subscribe, cluster_events, CLUSTER_CHANNEL,
                               function()
                                 _M.request("requested by another node", true)
                               end)
    if not pok or not ok then
      err = pok and err or ok
      ngx.log(ngx.ERR, "[kyorux] could not subscribe to cluster resync events: ", err)
    end
  end

  local ok, err = ngx.timer.every(POLL_INTERVAL, poll)
  if not ok then
    ngx.log(ngx.ERR, "[kyorux] could not start the events resync timer: ", err)
  end
end


-- test helpers
_M._poll = poll
_M.GENERATION_KEY = GENERATION_KEY


return _M
