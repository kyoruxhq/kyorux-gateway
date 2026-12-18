-- Kyorux: recovery from lost worker events on every worker and every node
-- (#58, #106, Kong/kong#14997).
--
-- Changes written straight to the database produce no events at all. That is
-- the state a lost event leaves behind: no worker invalidates its caches or
-- balancers, and no other node hears about it. Overflowing the worker events
-- queue on node 1 must then bring both nodes up to date, without a restart:
--   - a new route is served;
--   - a revoked credential is rejected (it lives in the node's shared cache);
--   - a removed target is no longer used (it lives in each worker's balancer).

local helpers = require "spec.helpers"
local pl_file = require "pl.file"
local pl_path = require "pl.path"


local NODES = {
  { name = "node 1", port = 9000, prefix = "servroot1" },
  { name = "node 2", port = 9100,     prefix = "servroot2" },
}
local SAMPLES = 20   -- requests per check: new connections, spread over both workers
local API_KEY = "kyorux-resync-key"


local function get(port, path, headers)
  local client = helpers.http_client("127.0.0.1", port)
  local res = assert(client:send { method = "GET", path = path, headers = headers })
  res:read_body()
  client:close()
  return res.status
end


-- statuses of SAMPLES requests, as a set
local function statuses(port, path, headers)
  local seen = {}
  for _ = 1, SAMPLES do
    seen[get(port, path, headers)] = true
  end
  return seen
end


local function only(seen, status)
  for s in pairs(seen) do
    if s ~= status then
      return false
    end
  end
  return seen[status] == true
end


local function error_log(prefix)
  return pl_file.read(pl_path.join(prefix, "logs", "error.log")) or ""
end


for _, strategy in helpers.each_strategy() do
  if strategy ~= "off" then

describe("Kyorux worker events resync, every worker and node [#" .. strategy .. "]", function()
  local bp, db, service, credential, bad_target

  lazy_setup(function()
    bp, db = helpers.get_db_utils(strategy, { "routes", "services", "plugins", "consumers",
                                              "keyauth_credentials", "upstreams", "targets" },
                                  { "kyorux-events-flood" })

    service = assert(bp.services:insert { url = helpers.mock_upstream_url })

    -- credential
    local auth = assert(bp.routes:insert { paths = { "/auth" }, service = { id = service.id } })
    assert(bp.plugins:insert { name = "key-auth", route = { id = auth.id } })
    local consumer = assert(bp.consumers:insert { username = "resync" })
    credential = assert(bp.keyauth_credentials:insert { key = API_KEY, consumer = { id = consumer.id } })

    -- targets: one good (mock upstream), one refusing connections
    local upstream = assert(bp.upstreams:insert { name = "kyorux-resync-up" })
    assert(bp.targets:insert { upstream = { id = upstream.id },
                               target = helpers.mock_upstream_host .. ":" .. helpers.mock_upstream_port })
    bad_target = assert(bp.targets:insert { upstream = { id = upstream.id }, target = "127.0.0.1:1" })
    local lb = assert(bp.services:insert { host = "kyorux-resync-up", path = "/request", retries = 0 })
    assert(bp.routes:insert { paths = { "/lb" }, service = { id = lb.id } })

    -- queue flood (only requested on node 1)
    local flood = assert(bp.routes:insert { paths = { "/flood" }, service = { id = service.id } })
    assert(bp.plugins:insert { name = "kyorux-events-flood", route = { id = flood.id },
                               config = { count = 2000 } })

    assert(helpers.start_kong({
      prefix = NODES[1].prefix,
      database = strategy,
      nginx_conf = "spec/fixtures/custom_nginx.template",
      plugins = "bundled,kyorux-events-flood",
      proxy_listen = "0.0.0.0:" .. NODES[1].port,
      admin_listen = "0.0.0.0:9001",
      nginx_worker_processes = 2,
      db_update_frequency = 1,
      kyorux_worker_events_max_queue_len = 200,
    }))
    assert(helpers.start_kong({
      prefix = NODES[2].prefix,
      database = strategy,
      plugins = "bundled,kyorux-events-flood",
      proxy_listen = "0.0.0.0:" .. NODES[2].port,
      admin_listen = "off",
      nginx_worker_processes = 2,
      db_update_frequency = 1,
    }))
  end)

  lazy_teardown(function()
    helpers.stop_kong(NODES[1].prefix)
    helpers.stop_kong(NODES[2].prefix)
  end)

  it("a new route, a revoked credential and a removed target recover on both nodes", function()
    local key = { apikey = API_KEY }

    -- warm the caches and balancers of every worker
    for _, node in ipairs(NODES) do
      assert.is_true(only(statuses(node.port, "/auth/request", key), 200), node.name)
      assert.is_true(statuses(node.port, "/lb")[502] ~= nil,
                     node.name .. ": the bad target should be in rotation")
    end

    -- written straight to the database: no worker event, no cluster event
    assert(bp.routes:insert { paths = { "/late" }, service = { id = service.id } })
    assert(db.keyauth_credentials:delete({ id = credential.id }))
    assert(db.targets:delete({ id = bad_target.id }))

    -- stale on both nodes (Kong 3.9.4 stays like this until a restart)
    ngx.sleep(6)
    for _, node in ipairs(NODES) do
      assert.equal(404, get(node.port, "/late/request"), node.name)
      assert.is_true(only(statuses(node.port, "/auth/request", key), 200), node.name)
      assert.is_true(statuses(node.port, "/lb")[502] ~= nil, node.name)
    end

    -- overflow node 1's worker events queue
    local started = ngx.now()
    for _ = 1, 5 do
      get(NODES[1].port, "/flood")
    end

    for _, node in ipairs(NODES) do
      helpers.wait_until(function()
        ngx.update_time()
        return get(node.port, "/late/request") == 200
           and only(statuses(node.port, "/late/request"), 200)
           and only(statuses(node.port, "/auth/request", key), 401)
           and only(statuses(node.port, "/lb"), 200)
      end, 30)
      ngx.update_time()
      print(string.format("[kyorux resync] %s up to date %.1f s after the flood",
                          node.name, ngx.now() - started))
    end

    assert.matches("[kyorux] worker events were lost", error_log(NODES[1].prefix), nil, true)
    assert.matches("requested by another node", error_log(NODES[2].prefix), nil, true)
  end)
end)

  end
end
