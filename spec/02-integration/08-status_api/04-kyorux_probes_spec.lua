-- Kyorux: interrupt only this gateway's path to PostgreSQL (Kong/kong#13680).
local helpers = require "spec.helpers"
local socket = require "socket"
local cjson = require "cjson"


for _, strategy in helpers.each_strategy({ "postgres" }) do
  describe("Kyorux gateway probes [#" .. strategy .. "]", function()
    local prefix = helpers.test_conf.prefix .. "2"
    local pg_port = helpers.get_available_port()
    local status_port = helpers.get_available_port()
    local proxy_port = helpers.get_available_port()
    local stalled

    local function start_pg_proxy()
      assert(helpers.start_kong({
        database = strategy,
        stream_listen = "127.0.0.1:" .. pg_port,
        nginx_worker_processes = 1,
      }))
    end

    lazy_setup(function()
      local bp = helpers.get_db_utils(strategy, { "routes", "services", "plugins" })
      local db = bp.services:insert {
        protocol = "tcp",
        host = helpers.test_conf.pg_host,
        port = helpers.test_conf.pg_port,
      }
      bp.routes:insert {
        protocols = { "tcp" },
        destinations = { { ip = "127.0.0.1", port = pg_port } },
        service = { id = db.id },
      }
      local service = bp.services:insert { url = helpers.mock_upstream_url }
      bp.routes:insert { paths = { "/warm" }, service = { id = service.id } }

      start_pg_proxy()
      assert(helpers.start_kong({
        prefix = prefix,
        database = strategy,
        pg_host = "127.0.0.1",
        pg_port = pg_port,
        pg_timeout = 5000,
        kyorux_readiness_pg_timeout = 500,
        nginx_worker_processes = 1,
        admin_listen = "off",
        proxy_listen = "127.0.0.1:" .. proxy_port,
        status_listen = "127.0.0.1:" .. status_port,
        nginx_conf = "spec/fixtures/custom_nginx.template",
      }))
    end)

    lazy_teardown(function()
      if stalled then
        stalled:close()
      end
      helpers.stop_kong(prefix)
      helpers.stop_kong()
    end)

    local function get(port, path, status)
      local client = helpers.http_client("127.0.0.1", port, 2000)
      local body = assert.res_status(status, client:get(path))
      client:close()
      return cjson.decode(body)
    end

    it("stays live, fails readiness within the probe timeout and recovers without a restart", function()
      get(proxy_port, "/warm/request", 200)
      get(status_port, "/status/ready", 200)
      assert(helpers.stop_kong())
      ngx.sleep(1.1) -- the cached database result has expired
      get(status_port, "/status/ready", 503)
      assert.is_false(get(status_port, "/status", 200).database.reachable)

      -- TCP connects, but PostgreSQL never answers the startup packet.
      stalled = assert(socket.bind("127.0.0.1", pg_port))
      ngx.sleep(1.1)
      local body = get(status_port, "/status/ready", 503)
      assert.equal("failed to connect to database", body.message)
      assert(helpers.execute("bin/kong-health --prefix " .. prefix))
      get(proxy_port, "/warm/request", 200)

      stalled:close()
      stalled = nil
      start_pg_proxy()
      ngx.sleep(1.1)
      get(status_port, "/status/ready", 200)
    end)
  end)
end
