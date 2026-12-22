-- Kyorux: the `not in` operator of the expressions router accepts any
-- whitespace between `not` and `in` (as the atc-router grammar does) and a
-- malformed expression gets a clean 400 without taking down the worker.
-- Covered by build/openresty/atc_router/patches/.

local helpers = require "spec.helpers"

local BAD_SPELLINGS = {
  ["notin"] = "http.host notin \"a\"",
  ["double space"] = "http.host not  in \"a\"",
  ["tab"] = "http.host not\tin \"a\"",
  ["newline"] = "http.host not\nin \"a\"",
}

local OK_SPELLINGS = {
  ["one space"] = "net.src.ip not in 10.0.0.0/8",
  ["notin"] = "net.src.ip notin 10.0.0.0/8",
  ["double space"] = "net.src.ip not  in 10.0.0.0/8",
  ["tab"] = "net.src.ip not\tin 10.0.0.0/8",
  ["newline"] = "net.src.ip not\nin 10.0.0.0/8",
}

local function post_route(name, expression)
  local client = helpers.admin_client()
  local res = assert(client:send {
    method = "POST",
    path = "/routes",
    headers = { ["Content-Type"] = "application/json" },
    body = { name = name, expression = expression, priority = 1 },
  })
  local status, body = res.status, res:read_body()
  client:close()
  return status, body
end

for _, strategy in helpers.each_strategy({ "postgres" }) do
  do
    describe("router `not in` spellings [#" .. strategy .. "]", function()
      lazy_setup(function()
        helpers.get_db_utils(strategy, { "routes", "services" })
        assert(helpers.start_kong({
          database = strategy,
          router_flavor = "expressions",
          nginx_conf = "spec/fixtures/custom_nginx.template",
        }))
      end)

      lazy_teardown(function()
        helpers.stop_kong()
      end)

      for label, expression in pairs(OK_SPELLINGS) do
        it("accepts an IP `not in` written with " .. label, function()
          local name = "ok-" .. label:gsub("%W", "-")
          local status, body = post_route(name, expression)
          assert.equal(201, status, body)
        end)
      end

      for label, expression in pairs(BAD_SPELLINGS) do
        it("rejects a string `not in` written with " .. label .. " with a 400", function()
          local status, body = post_route("bad-" .. label:gsub("%W", "-"), expression)
          assert.equal(400, status, body)
          -- The JSON body escapes "/" as "\/"; match the part without it.
          assert.matches("NotIn operators only supports IP in CIDR", body, nil, true)
        end)
      end

      it("rejects uppercase `NOT IN` with a 400", function()
        local status = post_route("bad-upper", "http.host NOT IN \"a\"")
        assert.equal(400, status)
      end)

      it("keeps serving after all of the above", function()
        local client = helpers.admin_client()
        local res = assert(client:send { method = "GET", path = "/status" })
        assert.res_status(200, res)
        client:close()
        assert.logfile().has.no.line("exited on signal", true)
      end)
    end)
  end
end
