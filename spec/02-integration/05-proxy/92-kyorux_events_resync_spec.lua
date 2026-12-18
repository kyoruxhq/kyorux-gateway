-- Kyorux: recover from worker events lost to queue overflow (#58,
-- Kong/kong#14997).
--
-- A route inserted straight into the database (no events) leaves every worker
-- with a stale router: that is the state a lost crud event produces. Flooding
-- the worker events queue (small queue, test plugin) must make Kyorux detect
-- the loss and resync, so the route appears without a restart.

local helpers = require "spec.helpers"
local pl_file = require "pl.file"
local pl_path = require "pl.path"


local function get(path)
  local client = helpers.proxy_client()
  local res = assert(client:send { method = "GET", path = path })
  res:read_body()
  client:close()
  return res.status
end


local function error_log()
  return pl_file.read(pl_path.join(helpers.test_conf.prefix, "logs", "error.log")) or ""
end


for _, strategy in helpers.each_strategy() do
  if strategy ~= "off" then

describe("Kyorux worker events resync [#" .. strategy .. "]", function()
  local bp, service

  lazy_setup(function()
    bp = helpers.get_db_utils(strategy, { "routes", "services", "plugins" },
                              { "kyorux-events-flood" })

    service = assert(bp.services:insert { url = helpers.mock_upstream_url })
    assert(bp.routes:insert { paths = { "/ready" }, service = { id = service.id } })
    local flood = assert(bp.routes:insert { paths = { "/flood" }, service = { id = service.id } })
    assert(bp.plugins:insert {
      name = "kyorux-events-flood",
      route = { id = flood.id },
      config = { count = 2000 },
    })

    assert(helpers.start_kong({
      database = strategy,
      nginx_conf = "spec/fixtures/custom_nginx.template",
      plugins = "bundled,kyorux-events-flood",
      nginx_worker_processes = 2,
      kyorux_worker_events_max_queue_len = 200,
    }))
  end)

  lazy_teardown(function()
    helpers.stop_kong()
  end)

  it("a route written without events stays invisible until events are lost, then appears", function()
    -- not /flood: every request to it floods the queue
    assert.equal(200, get("/ready/request"))

    -- written straight to the database: no crud event reaches any worker
    assert(bp.routes:insert { paths = { "/late" }, service = { id = service.id } })

    -- stale: Kong 3.9.4 would keep answering 404 until a restart
    ngx.sleep(6)
    assert.equal(404, get("/late/request"))
    assert.is_nil(error_log():find("[kyorux] worker events were lost", 1, true))

    -- overflow the bounded queue: the lost events trigger a resync
    for _ = 1, 5 do
      get("/flood")
    end

    helpers.wait_until(function()
      return get("/late/request") == 200
    end, 15)

    assert.matches("[kyorux] worker events were lost", error_log(), nil, true)
  end)

  it("the queue length is configurable", function()
    local conf = pl_file.read(pl_path.join(helpers.test_conf.prefix, ".kong_env"))
    assert.matches("kyorux_worker_events_max_queue_len = 200", conf, nil, true)
  end)
end)

  end
end
