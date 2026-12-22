local key = "kong:status:ready:database"
local status_key = "kong:status:ready"

describe("bounded PostgreSQL readiness", function()
  local ready, checks, result, old_kong, old_ready
  local shm = ngx.shared.kong

  before_each(function()
    old_kong = _G.kong
    old_ready = package.loaded["kong.status.ready"]
    shm:delete(key)
    shm:delete(status_key)
    checks = 0
    _G.kong = {
      configuration = {
        database = "postgres",
        role = "control_plane",
        kyorux_readiness_pg_timeout = 500,
      },
      db = {
        connector = {
          check_readiness = function()
            checks = checks + 1
            ngx.sleep(0.05)
            return result
          end,
        },
      },
      response = {
        exit = function(status)
          return status
        end,
      },
    }
    package.loaded["kong.status.ready"] = nil
    ready = require("kong.status.ready")["/status/ready"].GET
  end)

  after_each(function()
    _G.kong = old_kong
    package.loaded["kong.status.ready"] = old_ready
    shm:delete(key)
    shm:delete(status_key)
  end)

  for _, expected in ipairs({ 200, 503 }) do
    it("shares an in-flight " .. expected .. " result with concurrent probes", function()
      result = expected == 200
      local first = ngx.thread.spawn(ready)
      assert.equal(1, checks)
      local second = ngx.thread.spawn(ready)
      local third = ngx.thread.spawn(ready)
      for _, thread in ipairs({ first, second, third }) do
        local ok, status = ngx.thread.wait(thread)
        assert.is_true(ok, status)
        assert.equal(expected, status)
      end
      assert.equal(expected, ready())
      assert.equal(1, checks)
    end)
  end

  it("fails within its budget when the running probe publishes no result", function()
    kong.configuration.kyorux_readiness_pg_timeout = 20
    local lock = assert(require("resty.lock"):new("kong_locks", {
      timeout = 0,
      exptime = 2,
    }))
    assert(lock:lock(key))
    local started = ngx.now()
    local status = ready()
    local elapsed = ngx.now() - started
    assert(lock:unlock())
    assert.equal(503, status)
    assert.equal(0, checks)
    assert.is_true(elapsed >= 0.015 and elapsed < 1)
  end)
end)
