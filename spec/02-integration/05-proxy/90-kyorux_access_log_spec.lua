-- Kyorux: credentials carried in URLs must not reach the access logs (#61)

local helpers = require "spec.helpers"
local pl_file = require "pl.file"
local pl_path = require "pl.path"


local SECRET = "kyorux-secret-0123456789abcdef"


local function log_content(name)
  return pl_file.read(pl_path.join(helpers.test_conf.prefix, "logs", name)) or ""
end


local function request(client, path)
  local res = assert(client:send { method = "GET", path = path })
  res:read_body()
  return res.status
end


for _, strategy in helpers.each_strategy() do

describe("Kyorux access logs [#" .. strategy .. "]", function()

  local function setup(extra)
    -- dbless: the blueprint collects the entities and start_kong writes them
    -- to a declarative file
    local bp = helpers.get_db_utils(strategy, { "routes", "services", "consumers" })
    local service = assert(bp.services:insert {
      url = helpers.mock_upstream_url,
    })
    assert(bp.routes:insert {
      paths = { "/logged" },
      service = { id = service.id },
    })

    -- A refused connection makes nginx generate a 502 via error_page.
    local unreachable = assert(bp.services:insert {
      url = "http://127.0.0.1:" .. helpers.get_available_port(),
      retries = 0,
    })
    assert(bp.routes:insert {
      paths = { "/unreachable" },
      service = { id = unreachable.id },
    })

    local conf = {
      database = strategy,
      -- the fixtures template adds the mock upstream used above
      nginx_conf = "spec/fixtures/custom_nginx.template",
      proxy_access_log = "logs/access.log",
      admin_access_log = "logs/admin_access.log",
    }
    for k, v in pairs(extra or {}) do
      conf[k] = v
    end
    assert(helpers.start_kong(conf))
  end


  describe("defaults", function()
    lazy_setup(function() setup() end)
    lazy_teardown(function() helpers.stop_kong() end)

    it("proxy log has the path but not the query string", function()
      local client = helpers.proxy_client()
      assert.equal(200, request(client, "/logged/request?apikey=" .. SECRET))
      client:close()

      helpers.wait_until(function()
        return log_content("access.log"):find("GET /logged/request HTTP/1.1", 1, true) ~= nil
      end, 10)
      -- access.log is shared with the mock upstream (it inherits nginx's
      -- default access_log and receives the query string, see #17): only
      -- check the lines written by Kong's proxy format
      local proxy_lines = 0
      for line in log_content("access.log"):gmatch("[^\n]+") do
        if line:find("kong_request_id:", 1, true) then
          proxy_lines = proxy_lines + 1
          assert.is_nil(line:find(SECRET, 1, true), line)
        end
      end
      assert.is_true(proxy_lines > 0)
    end)

    it("proxy log keeps the original path without the query on a gateway 502", function()
      local client = helpers.proxy_client()
      assert.equal(502, request(client, "/unreachable/request?apikey=" .. SECRET))
      client:close()

      local line
      helpers.wait_until(function()
        line = log_content("access.log"):match('[^\n]*"GET /unreachable/request HTTP/1%.1" 502 [^\n]*')
        return line ~= nil
      end, 10)
      assert.is_nil(line:find("?apikey=", 1, true), line)
      assert.is_nil(line:find(SECRET, 1, true), line)
      assert.is_nil(line:find("/kong_error_handler", 1, true), line)
    end)

    it("admin log has the route pattern, not the raw path or query", function()
      local client = helpers.admin_client()
      request(client, "/consumers/" .. SECRET .. "/key-auth?x=" .. SECRET)
      client:close()

      helpers.wait_until(function()
        return log_content("admin_access.log")
               :find("GET /consumers/:consumers/key-auth HTTP/1.1", 1, true) ~= nil
      end, 10)
      assert.is_nil(log_content("admin_access.log"):find(SECRET, 1, true))
    end)

    it("admin log does not leak unmatched paths either", function()
      local client = helpers.admin_client()
      request(client, "/no-such-endpoint/" .. SECRET)
      client:close()

      -- whatever Lapis names the route, the logged line must not be the raw path
      helpers.wait_until(function()
        return log_content("admin_access.log"):find('"GET [^"]* HTTP/1.1" 404') ~= nil
      end, 10)
      assert.is_nil(log_content("admin_access.log"):find(SECRET, 1, true))
    end)
  end)


  describe("kyorux_access_log_query = on", function()
    lazy_setup(function() setup({ kyorux_access_log_query = "on" }) end)
    lazy_teardown(function() helpers.stop_kong() end)

    it("logs Kong's full request line on a gateway 502", function()
      local client = helpers.proxy_client()
      assert.equal(502, request(client, "/unreachable/request?apikey=" .. SECRET))
      client:close()

      helpers.wait_until(function()
        return log_content("access.log")
               :find('"GET /unreachable/request?apikey=' .. SECRET .. ' HTTP/1.1" 502 ', 1, true) ~= nil
      end, 10)
    end)
  end)
end)

end
