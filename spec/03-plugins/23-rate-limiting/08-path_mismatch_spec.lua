local cjson = require "cjson"
local helpers = require "spec.helpers"


for _, strategy in helpers.all_strategies() do
  describe("Plugin: rate-limiting (path mismatch) [#" .. strategy .. "]", function()
    local client, db

    lazy_setup(function()
      local bp
      bp, db = helpers.get_db_utils(strategy, {
        "routes", "services", "plugins", "ratelimiting_metrics",
      })

      local function add_route(host, mode, limit_by, policy, path)
        local route = bp.routes:insert {
          hosts = { host },
          paths = path == "/" and { "/" } or { "/request", "/anything" },
          strip_path = false,
        }

        return bp.plugins:insert {
          name = "rate-limiting",
          route = { id = route.id },
          config = {
            year = 2,
            policy = policy,
            fault_tolerant = false,
            limit_by = limit_by,
            path = path or "/request",
            path_mismatch = mode,
          },
        }
      end

      add_route("skip.test", "skip", "path", "local")
      add_route("normalized.test", "skip", "path", "local", "/re%71uest/child/;v/")
      add_route("root.test", "skip", "path", "local", "/")
      local fallback_plugin = add_route("fallback.test", nil, "path", "local")
      assert.equal("fallback", fallback_plugin.config.path_mismatch)
      add_route("ip.test", "skip", "ip", "local")
      if strategy == "postgres" then
        add_route("cluster.test", "skip", "path", "cluster")
        -- Simulate a plugin stored before path_mismatch was introduced.
        assert(db.connector:query("UPDATE plugins SET config = config - 'path_mismatch' WHERE id = " ..
                                  db.connector:escape_literal(fallback_plugin.id)))
      end

      local declarative_config
      if strategy == "off" then
        local config = bp.done()
        for _, plugin in ipairs(config.plugins) do
          if plugin.id == fallback_plugin.id then
            -- Exercise loading an existing declarative config without the new field.
            plugin.config.path_mismatch = nil
          end
        end
        declarative_config = cjson.encode(config)
      end

      assert(helpers.start_kong({
        database = strategy,
        nginx_conf = "spec/fixtures/custom_nginx.template",
        nginx_worker_processes = 1,
        declarative_config_string = declarative_config,
      }))
    end)

    lazy_teardown(function()
      helpers.stop_kong()
    end)

    before_each(function()
      client = helpers.proxy_client()
    end)

    after_each(function()
      if client then
        client:close()
      end
    end)

    local function request(host, path, status)
      local res = assert(client:get(path, { headers = { host = host } }))
      assert.res_status(status, res)
      helpers.wait_timer("rate-limiting", true, "all-finish")
      return res.headers
    end

    local function assert_limit(headers, remaining)
      assert.equal(2, tonumber(headers["X-RateLimit-Limit-Year"]))
      assert.equal(remaining, tonumber(headers["X-RateLimit-Remaining-Year"]))
    end

    local function assert_skipped(headers)
      assert.is_nil(headers["X-RateLimit-Limit-Year"])
      assert.is_nil(headers["X-RateLimit-Remaining-Year"])
      assert.is_nil(headers["RateLimit-Limit"])
      assert.is_nil(headers["RateLimit-Remaining"])
      assert.is_nil(headers["RateLimit-Reset"])
      assert.is_nil(headers["Retry-After"])
    end

    it("only limits the matching path on a multi-path route when opted in", function()
      for _ = 1, 3 do
        assert_skipped(request("skip.test", "/anything", 200))
      end

      assert_limit(request("skip.test", "/request", 200), 1)
      assert_skipped(request("skip.test", "/request/child", 200))
      assert_limit(request("skip.test", "/request?key=value", 200), 0)
      assert_limit(request("skip.test", "/request", 429), 0)

      for _, path in ipairs({
        "/request/",
        "/request;v=1",
        "/request;v=%2fvalue",
        "/request/;v=1",
        "/%72equest",
        "/request%3bv=1",
        "/request%2f",
        "//request///",
        "/anything/../request",
        "/anything/%2e%2e/request",
        "/request/.;v=1",
      }) do
        assert_limit(request("skip.test", path, 429), 0)
      end

      assert_skipped(request("skip.test", "/anything", 200))
      assert_skipped(request("skip.test", "/request/child", 200))
      assert_skipped(request("skip.test", "/request-other", 200))
    end)

    it("normalizes the configured path and keeps distinct paths separate", function()
      assert_limit(request("normalized.test", "/request/child", 200), 1)
      assert_limit(request("normalized.test", "/request;v=1//%63hild/", 200), 0)
      assert_limit(request("normalized.test", "/request/child;v=2", 429), 0)
      assert_skipped(request("normalized.test", "/request/Child", 200))
      assert_skipped(request("normalized.test", "/request/childish", 200))
      assert_skipped(request("normalized.test", "/request/child/grandchild", 200))
      assert_skipped(request("normalized.test", "/request", 200))
    end)

    it("keeps the root path in its own counter", function()
      assert_limit(request("root.test", "/", 200), 1)
      assert_limit(request("root.test", "//", 200), 0)
      assert_limit(request("root.test", "/;v=1", 429), 0)
      assert_skipped(request("root.test", "/anything", 200))
    end)

    it("uses the same IP counter for non-matching paths by default", function()
      assert_limit(request("fallback.test", "/anything", 200), 1)
      assert_limit(request("fallback.test", "/request/", 200), 0)
      assert_limit(request("fallback.test", "/anything", 429), 0)
      assert_limit(request("fallback.test", "/request/child", 429), 0)

      assert_limit(request("fallback.test", "/request", 200), 1)
      assert_limit(request("fallback.test", "/request", 200), 0)
      assert_limit(request("fallback.test", "/request", 429), 0)
    end)

    it("continues to limit by IP when limit_by is ip and path_mismatch is skip", function()
      assert_limit(request("ip.test", "/anything", 200), 1)
      assert_limit(request("ip.test", "/request", 200), 0)
      assert_limit(request("ip.test", "/anything", 429), 0)
    end)

    if strategy == "postgres" then
      it("does not write counters for skipped requests with the cluster policy", function()
        for _ = 1, 3 do
          assert_skipped(request("cluster.test", "/anything", 200))
        end
        assert_limit(request("cluster.test", "/request;v=1/", 200), 1)
        assert_skipped(request("cluster.test", "/request/child", 200))

        local rows = assert(db.ratelimiting_metrics:page(100))
        assert.equal(1, #rows)
        assert.equal("/request", rows[1].identifier)
        assert.equal(1, rows[1].value)
      end)
    end
  end)
end
