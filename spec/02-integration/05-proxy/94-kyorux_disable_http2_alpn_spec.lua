-- Kyorux (#141): kong.client.tls.disable_http2_alpn() is backed by a Kong 3.9
-- patch that Kong master dropped and Kyorux ported to OpenResty 1.31
-- (ngx_lua-0.10.32rc7_03-ssl-disable-h2-alpn.patch). The PDK function only
-- runs in the client_hello phase, which plugins cannot hook in Kong 3.9 OSS:
-- custom code reaches it from ssl_client_hello_by_lua* (here, a test server).
-- A client offering h2 and http/1.1 must get http/1.1 for the SNI where the
-- function was called, and h2 for any other SNI.
local helpers = require "spec.helpers"

local PORT = 16800

local fixtures = {
  http_mock = {
    alpn = string.format([[
      server {
          listen %d ssl;
          http2 on;
          ssl_certificate     ../spec/fixtures/kong_spec.crt;
          ssl_certificate_key ../spec/fixtures/kong_spec.key;
          ssl_client_hello_by_lua_block {
              Kong.ssl_client_hello()
              local name = require("ngx.ssl.clienthello").get_client_hello_server_name()
              if name == "noh2.test" then
                  assert(kong.client.tls.disable_http2_alpn())
              end
          }
          location / { return 200 "ok"; }
      }
    ]], PORT),
  },
}

local function alpn(sni)
  local cmd = string.format("echo | openssl s_client -connect 127.0.0.1:%d -servername %s " ..
                            "-alpn h2,http/1.1 2>/dev/null", PORT, sni)
  local handle = assert(io.popen(cmd))
  local out = handle:read("*a")
  handle:close()
  return out:match("ALPN protocol: ([%w/%.]+)") or out:match("No ALPN negotiated") or out
end

for _, strategy in helpers.each_strategy() do
  describe("kong.client.tls.disable_http2_alpn() [#" .. strategy .. "]", function()
    lazy_setup(function()
      helpers.get_db_utils(strategy, {})
      assert(helpers.start_kong({
        database = strategy,
        nginx_conf = "spec/fixtures/custom_nginx.template",
      }, nil, nil, fixtures))
    end)

    lazy_teardown(function()
      helpers.stop_kong()
    end)

    it("negotiates http/1.1 for the SNI where HTTP/2 was disabled", function()
      assert.equal("http/1.1", alpn("noh2.test"))
    end)

    it("still negotiates h2 for other SNIs", function()
      assert.equal("h2", alpn("h2.test"))
    end)
  end)
end
