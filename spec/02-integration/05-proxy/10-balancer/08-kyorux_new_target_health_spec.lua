-- Kyorux: a target added to an upstream with passive health checks must not
-- be reported UNHEALTHY without traffic (issue #317).
--
-- Every worker rebuilds its balancer and health checker on each upstream and
-- target change, and the checkers of one upstream share their shm state. A
-- target added by one worker could be stored as unhealthy by another worker
-- whose checker had not seen it yet, and every later rebuild kept that state.
-- The race needs two workers applying the same events at once; each round
-- repeats the issue's sequence on several upstreams to make it likely.

local helpers = require "spec.helpers"
local cjson = require "cjson"
local pl_file = require "pl.file"
local pl_path = require "pl.path"


local WORKERS = 4
local ROUNDS = 12
local UPSTREAMS_PER_ROUND = 6


local function admin(method, path, body)
  -- a new connection each time, so requests reach different workers
  local client = helpers.admin_client()
  local res = assert(client:send {
    method = method,
    path = path,
    body = body,
    headers = { ["Content-Type"] = "application/json" },
  })
  local raw = res:read_body()
  client:close()
  return res.status, raw and raw ~= "" and cjson.decode(raw) or nil
end


local function health_by_target(upstream_id)
  local status, json = admin("GET", "/upstreams/" .. upstream_id .. "/health")
  assert.equal(200, status)
  local result = {}
  for _, t in ipairs(json.data) do
    result[t.target] = t.health
  end
  return result
end


local function healthcheck_log()
  local log = pl_file.read(pl_path.join(helpers.test_conf.prefix, "logs", "error.log")) or ""
  local lines = {}
  for line in log:gmatch("[^\n]+") do
    if line:find("[healthcheck", 1, true) and not line:find("[debug]", 1, true) then
      lines[#lines + 1] = line
    end
  end
  return table.concat(lines, "\n", math.max(1, #lines - 40))
end


local function proxy_get(host)
  local client = helpers.proxy_client()
  local res = assert(client:send {
    method = "GET",
    path = "/",
    headers = { Host = host },
  })
  res:read_body()
  client:close()
  return res.status
end


for _, strategy in helpers.each_strategy() do
  if strategy ~= "off" then

describe("Kyorux new target health with " .. WORKERS .. " workers [#" .. strategy .. "]", function()
  lazy_setup(function()
    helpers.get_db_utils(strategy, { "routes", "services", "upstreams", "targets" })

    assert(helpers.start_kong({
      database = strategy,
      nginx_conf = "spec/fixtures/custom_nginx.template",
      nginx_main_worker_processes = WORKERS,
      -- the default outside the test configuration: each worker applies
      -- upstream and target events from its own timer. A short period makes
      -- two workers apply the same events at the same time more often.
      worker_consistency = "eventual",
      worker_state_update_frequency = 0.05,
    }))
  end)

  lazy_teardown(function()
    helpers.stop_kong()
  end)

  it("targets added after a health check update stay HEALTHY on every worker", function()
    local stuck = {}

    for round = 1, ROUNDS do
      local ids = {}
      for i = 1, UPSTREAMS_PER_ROUND do
        -- back to back, so that workers often apply the three events together
        local status, up = admin("POST", "/upstreams", {
          name = "hc317-" .. round .. "-" .. i,
        })
        assert.equal(201, status)
        status = admin("PATCH", "/upstreams/" .. up.id, {
          healthchecks = { passive = { unhealthy = { tcp_failures = 3 } } },
        })
        assert.equal(200, status)
        assert.equal(201, (admin("POST", "/upstreams/" .. up.id .. "/targets", {
          target = "127.0.0.1:" .. helpers.mock_upstream_port, weight = 40,
        })))
        ids[i] = up.id
      end
      ngx.sleep(0.5)
      for _, id in ipairs(ids) do
        assert.equal(201, (admin("POST", "/upstreams/" .. id .. "/targets", {
          target = "127.0.0.2:" .. helpers.mock_upstream_port,
        })))
      end

      -- all targets HEALTHY, sampled over many connections (several workers)
      for _, id in ipairs(ids) do
        local ok = pcall(helpers.wait_until, function()
          for _ = 1, 3 * WORKERS do
            local h = health_by_target(id)
            local n = 0
            for _, v in pairs(h) do
              if v ~= "HEALTHY" then
                return false
              end
              n = n + 1
            end
            if n ~= 2 then
              return false
            end
          end
          return true
        end, 12, 0.5)
        if not ok then
          local samples = {}
          for k = 1, 2 * WORKERS do
            samples[k] = cjson.encode(health_by_target(id))
          end
          stuck[#stuck + 1] = id .. " " .. table.concat(samples, " ")
        end
        assert.equal(204, (admin("DELETE", "/upstreams/" .. id)))
      end
    end

    assert.same({}, stuck, healthcheck_log())
  end)

  it("a target marked unhealthy by passive checks stays UNHEALTHY after a rebuild", function()
    -- a closed port: each try is a TCP failure, reported when the gateway
    -- retries (default retries)
    local bad_target = "127.0.0.1:" .. helpers.get_available_port()
    local status, up = admin("POST", "/upstreams", {
      name = "hc317-failing",
      healthchecks = { passive = { unhealthy = { tcp_failures = 1 } } },
    })
    assert.equal(201, status)
    assert.equal(201, (admin("POST", "/upstreams/" .. up.id .. "/targets", {
      target = bad_target,
    })))
    local service
    status, service = admin("POST", "/services", {
      name = "hc317-failing", host = "hc317-failing",
    })
    assert.equal(201, status)
    assert.equal(201, (admin("POST", "/services/" .. service.id .. "/routes", {
      hosts = { "hc317-failing.test" },
    })))

    local function all_workers_report(target, expected)
      for _ = 1, 3 * WORKERS do
        if health_by_target(up.id)[target] ~= expected then
          return false
        end
      end
      return true
    end

    -- the failure is reported to the shared state and reaches every worker
    local last_proxy_status
    local ok = pcall(helpers.wait_until, function()
      last_proxy_status = proxy_get("hc317-failing.test")
      return all_workers_report(bad_target, "UNHEALTHY")
    end, 15)
    assert(ok, "proxy status " .. tostring(last_proxy_status) .. ", health " ..
               cjson.encode(health_by_target(up.id)) .. "\n" .. healthcheck_log())

    -- rebuild the balancer and its checker on every worker, twice, with a
    -- new target in between
    assert.equal(200, (admin("PATCH", "/upstreams/" .. up.id, {
      healthchecks = { passive = { unhealthy = { tcp_failures = 2 } } },
    })))
    local good_target = "127.0.0.2:" .. helpers.mock_upstream_port
    assert.equal(201, (admin("POST", "/upstreams/" .. up.id .. "/targets", {
      target = good_target,
    })))

    helpers.wait_until(function()
      return all_workers_report(good_target, "HEALTHY")
    end, 15)
    assert.is_true(all_workers_report(bad_target, "UNHEALTHY"))
  end)
end)

  end
end
