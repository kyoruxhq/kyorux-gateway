local helpers = require "spec.helpers"
local cjson = require "cjson"
local sha256_hex = require("kong.tools.sha256").sha256_hex
local tokens = require "spec.fixtures.kyorux-oidc.tokens"
local mock_provider = require "spec.fixtures.kyorux-oidc.mock_provider"


for _, strategy in helpers.each_strategy() do
  describe("Kyorux proxy-cache identity and response policy [#" .. strategy .. "]", function()
    local client, provider, rsa
    local issuer
    local legacy_key

    local function get(host, headers, path)
      headers = headers or {}
      headers.Host = host
      local res = assert(client:get(path or "/request", { headers = headers }))
      local body = cjson.decode(assert.res_status(200, res))
      return res.headers, body.headers
    end

    local function bearer(claims)
      return { Authorization = "Bearer " .. tokens.sign(rsa, tokens.claims(issuer, claims)) }
    end

    local function check_identity(host, headers, expected_status, expected_user, previous_key)
      local response, upstream = get(host, headers)
      assert.equal(expected_status, response["X-Cache-Status"])
      assert.equal(expected_user, upstream["x-credential-identifier"])
      assert.is_nil(upstream["x-consumer-id"])
      local key = response["X-Cache-Key"]
      if previous_key then
        assert.equal(previous_key, key)
      end
      return key
    end

    lazy_setup(function()
      local provider_port = helpers.get_available_port()
      issuer = "http://127.0.0.1:" .. provider_port
      rsa = tokens.key("RS256", "proxy-cache")
      provider = mock_provider.new(provider_port)
      provider.start()
      provider.set({ jwks = tokens.jwks(rsa) })

      local ldap_port = helpers.get_available_port()
      -- A local LDAP bind fixture for the two test accounts. Keep the
      -- connection open for subsequent binds, as a real LDAP server does.
      local fixtures = {
        stream_mock = {
          ldap = string.format([[
            server {
              listen 127.0.0.1:%d;
              content_by_lua_block {
                local sock = assert(ngx.req.socket())
                while true do
                  local header = sock:receive(2)
                  if not header then
                    return
                  end
                  local payload = assert(sock:receive(header:byte(2)))
                  local id = payload:sub(1, 2 + payload:byte(2))
                  local valid = (payload:find("uid=alice,dc=example", 1, true)
                              or payload:find("uid=bob,dc=example", 1, true))
                              and payload:sub(-8) == "password"
                  local result = string.char(0x61, 7, 0x0a, 1, valid and 0 or 49, 4, 0, 4, 0)
                  assert(sock:send(string.char(0x30, #id + #result) .. id .. result))
                end
              }
            }
          ]], ldap_port),
        },
      }

      local bp = helpers.get_db_utils(strategy, {
        "routes", "services", "plugins", "consumers", "oauth2_credentials", "oauth2_tokens",
      })

      local function route_with(host, options)
        local route = assert(bp.routes:insert({ hosts = { host } }))
        local conf = {
          strategy = "memory",
          respect_authorization = true,
          cache_set_cookie = false,
        }
        for key, value in pairs(options or {}) do
          conf[key] = value
        end
        assert(bp.plugins:insert({
          name = "proxy-cache", route = { id = route.id }, config = conf,
        }))
        return route
      end

      local function pre_function(route, access, header_filter)
        assert(bp.plugins:insert({
          name = "pre-function", route = { id = route.id },
          config = { access = access, header_filter = header_filter },
        }))
      end

      local public = { [[kong.response.set_header("Cache-Control", "public, max-age=300")]] }
      local function oidc_route(host, options, response_headers)
        local route = route_with(host, options)
        assert(bp.plugins:insert({
          name = "kyorux-oidc", route = { id = route.id }, config = {
            issuer = issuer, ssl_verify = false, audiences = { "api" },
            hide_credentials = true, groups_claim = "groups",
          },
        }))
        if response_headers then
          pre_function(route, nil, response_headers)
        end
      end

      oidc_route("oidc-cache.test", nil, public)
      oidc_route("oidc-private.test")
      oidc_route("oidc-directives.test")
      oidc_route("oidc-compat.test", { respect_authorization = false })
      oidc_route("oidc-cookie.test", { cache_set_cookie = true }, {
        public[1],
        [[if not kong.ctx.shared.proxy_cache_hit then
            kong.response.set_header("Set-Cookie", "session=" .. kong.client.get_credential().subject)
          end]],
      })

      local oauth_route = route_with("oauth-cache.test")
      assert(bp.plugins:insert({
        name = "oauth2", route = { id = oauth_route.id }, config = {
          enable_authorization_code = true, global_credentials = true, hide_credentials = true,
        },
      }))
      pre_function(oauth_route, nil, public)
      local consumer = assert(bp.consumers:insert({ username = "application" }))
      local credential = assert(bp.oauth2_credentials:insert({
        consumer = { id = consumer.id }, name = "test-app", redirect_uris = { "https://example.test" },
      }))
      for _, user in ipairs({ "alice", "bob" }) do
        assert(bp.oauth2_tokens:insert({
          credential = { id = credential.id }, expires_in = 3600,
          access_token = "oauth-" .. user, authenticated_userid = user,
        }))
      end

      local ldap_route = route_with("ldap-cache.test")
      assert(bp.plugins:insert({
        name = "ldap-auth", route = { id = ldap_route.id }, config = {
          ldap_host = "127.0.0.1", ldap_port = ldap_port, base_dn = "dc=example",
          attribute = "uid", hide_credentials = true,
        },
      }))
      pre_function(ldap_route, nil, public)

      route_with("anonymous-cache.test")
      route_with("auth-header.test", { cache_control = true })
      route_with("auth-header-compat.test", { respect_authorization = false })

      local cookie_headers = {
        [[kong.response.set_headers({ ["sEt-CoOkIe"] = { "session=one", "other=two" } })]],
      }
      pre_function(route_with("cookie-cache.test"), nil, cookie_headers)
      local cookie_compat = route_with("cookie-compat.test", { cache_set_cookie = true })
      -- Set cookies on upstream responses only, so a hit can be checked for
      -- the absence of a cached cookie.
      pre_function(cookie_compat, nil, {
        [[if not kong.ctx.shared.proxy_cache_hit then
            kong.response.set_headers({ ["sEt-CoOkIe"] = { "session=one", "other=two" } })
          end]],
      })

      local late_cookie = route_with("late-cookie.test")
      assert(bp.plugins:insert({
        name = "post-function", route = { id = late_cookie.id },
        config = { header_filter = { [[kong.response.set_header("Set-Cookie", "session=late")]] } },
      }))

      local legacy_route = route_with("legacy-cache.test")
      legacy_key = assert(sha256_hex(legacy_route.id .. "|GET|GET /request HTTP/1.1||"))
      pre_function(legacy_route, { string.format([[
        assert(ngx.var.request == "GET /request HTTP/1.1")
        assert(ngx.shared.kong_db_cache:set(%q, %q, 300))
      ]], legacy_key, cjson.encode({
        version = 1, status = 200, timestamp = ngx.time(), ttl = 300,
        headers = { ["Content-Type"] = "application/json" },
        body = '{"headers":{"x-credential-identifier":"old"}}',
      })) })

      assert(helpers.start_kong({
        database = strategy,
        nginx_conf = "spec/fixtures/custom_nginx.template",
        stream_listen = "127.0.0.1:" .. helpers.get_available_port(),
        plugins = "bundled",
        untrusted_lua = "on",
      }, nil, nil, fixtures))
    end)

    lazy_teardown(function()
      helpers.stop_kong()
      provider.stop()
    end)

    before_each(function()
      client = helpers.proxy_client()
    end)

    after_each(function()
      client:close()
    end)

    it("stores separate memory entries for two OIDC subjects without consumers", function()
      local host = "oidc-cache.test"
      local alice = bearer({ sub = "alice" })
      local bob = bearer({ sub = "bob" })
      local key1 = check_identity(host, alice, "Miss", "alice")
      local key2 = check_identity(host, bob, "Miss", "bob")
      assert.not_equal(key1, key2)
      assert.equal(64, #key1)
      assert.equal(64, #key2)
      check_identity(host, alice, "Hit", "alice", key1)
      check_identity(host, bob, "Hit", "bob", key2)

      local admin = helpers.admin_client()
      finally(function() admin:close() end)
      for key, user in pairs({ [key1] = "alice", [key2] = "bob" }) do
        local entry = cjson.decode(assert.res_status(200, assert(admin:get("/proxy-cache/" .. key))))
        assert.equal(2, entry.version)
        assert.equal(user, cjson.decode(entry.body).headers["x-credential-identifier"])
      end
    end)

    it("does not share memory entries for different LDAP users", function()
      local function ldap(user)
        return { Authorization = "ldap " .. ngx.encode_base64(user .. ":password") }
      end
      local host = "ldap-cache.test"
      local key1 = check_identity(host, ldap("alice"), "Miss", "alice")
      local key2 = check_identity(host, ldap("bob"), "Miss", "bob")
      assert.not_equal(key1, key2)
      check_identity(host, ldap("alice"), "Hit", "alice", key1)
      check_identity(host, ldap("bob"), "Hit", "bob", key2)
    end)

    it("keeps OAuth2 end users of the same application separate", function()
      local keys = {}
      for _, user in ipairs({ "alice", "bob", "alice", "bob" }) do
        local headers, upstream = get("oauth-cache.test", { Authorization = "Bearer oauth-" .. user })
        assert.equal("application", upstream["x-consumer-username"])
        assert.equal(user, upstream["x-authenticated-userid"])
        if keys[user] then
          assert.equal("Hit", headers["X-Cache-Status"])
          assert.equal(keys[user], headers["X-Cache-Key"])
        else
          assert.equal("Miss", headers["X-Cache-Status"])
          keys[user] = headers["X-Cache-Key"]
        end
      end
      assert.not_equal(keys.alice, keys.bob)
    end)

    it("keeps different authenticated groups for the same OIDC subject separate", function()
      local host = "oidc-cache.test"
      local staff = bearer({ sub = "group-user", groups = { "staff" } })
      local admin = bearer({ sub = "group-user", groups = { "admin" } })
      local key1 = check_identity(host, staff, "Miss", "group-user")
      local key2 = check_identity(host, admin, "Miss", "group-user")
      assert.not_equal(key1, key2)
      check_identity(host, staff, "Hit", "group-user", key1)
      check_identity(host, admin, "Hit", "group-user", key2)
    end)

    it("does not cache an OIDC credential lacking a subject or client identifier", function()
      local token = bearer({ sub = false })
      assert.is_nil(check_identity("oidc-cache.test", token, "Bypass", nil))
      assert.is_nil(check_identity("oidc-cache.test", token, "Bypass", nil))
    end)

    it("requires a shared-cache directive even after Authorization is removed", function()
      local token = bearer({ sub = "private-user" })
      check_identity("oidc-private.test", token, "Bypass", "private-user")
      check_identity("oidc-private.test", token, "Bypass", "private-user")
    end)

    it("respects the shared-cache directives with cache_control disabled", function()
      local token = bearer({ sub = "directives-user" })
      for _, case in ipairs({
        { "public", "Miss", "Hit" },
        { "s-maxage=300", "Miss", "Hit" },
        { "must-revalidate", "Miss", "Hit" },
        { "max-age=300", "Bypass", "Bypass" },
        { "public, private", "Bypass", "Bypass" },
        { "public, no-store", "Bypass", "Bypass" },
      }) do
        local path = "/response-headers?Cache-Control=" .. ngx.escape_uri(case[1])
        local headers = get("oidc-directives.test", token, path)
        assert.equal(case[2], headers["X-Cache-Status"], case[1])
        headers = get("oidc-directives.test", token, path)
        assert.equal(case[3], headers["X-Cache-Status"], case[1])
      end
    end)

    it("permits caching verified identities without an explicit directive when configured", function()
      local token = bearer({ sub = "compat-user" })
      local key = check_identity("oidc-compat.test", token, "Miss", "compat-user")
      check_identity("oidc-compat.test", token, "Hit", "compat-user", key)
      local other = check_identity("oidc-compat.test", bearer({ sub = "other" }), "Miss", "other")
      assert.not_equal(key, other)
    end)

    it("keeps anonymous caching and skips Authorization without a verified identity", function()
      for _, host in ipairs({ "anonymous-cache.test", "auth-header.test", "auth-header-compat.test" }) do
        local path = host == "auth-header.test"
                     and "/response-headers?Cache-Control=public%2C%20max-age%3D300" or "/request"
        local headers = get(host, nil, path)
        assert.equal("Miss", headers["X-Cache-Status"])
        headers = get(host, { Authorization = "Bearer upstream-token" }, path)
        assert.equal("Bypass", headers["X-Cache-Status"])
        assert.is_nil(headers["X-Cache-Key"])
        headers = get(host, nil, path)
        assert.equal("Hit", headers["X-Cache-Status"])
      end
    end)

    it("does not store responses containing Set-Cookie by default", function()
      for _ = 1, 2 do
        local headers = get("cookie-cache.test")
        assert.equal("Bypass", headers["X-Cache-Status"])
        assert.same({ "session=one", "other=two" }, headers["Set-Cookie"])
        headers = get("anonymous-cache.test", nil, "/response-headers?Set-Cookie=session%3Done")
        assert.equal("Bypass", headers["X-Cache-Status"])
        assert.equal("session=one", headers["Set-Cookie"])
      end
    end)

    it("can store a cookie-setting response explicitly without replaying its cookies", function()
      local headers = get("cookie-compat.test")
      assert.equal("Miss", headers["X-Cache-Status"])
      assert.same({ "session=one", "other=two" }, headers["Set-Cookie"])
      headers = get("cookie-compat.test")
      assert.equal("Hit", headers["X-Cache-Status"])
      assert.is_nil(headers["Set-Cookie"])
    end)

    it("does not store a response with cookies added by a later header filter", function()
      for _ = 1, 2 do
        local headers = get("late-cookie.test")
        assert.equal("Miss", headers["X-Cache-Status"])
        assert.equal("session=late", headers["Set-Cookie"])
      end
    end)

    it("never sends a cached cookie from another OIDC identity", function()
      local headers = get("oidc-cookie.test", bearer({ sub = "alice" }))
      assert.equal("Miss", headers["X-Cache-Status"])
      assert.equal("session=alice", headers["Set-Cookie"])
      headers = get("oidc-cookie.test", bearer({ sub = "bob" }))
      assert.equal("Miss", headers["X-Cache-Status"])
      assert.equal("session=bob", headers["Set-Cookie"])
      headers = get("oidc-cookie.test", bearer({ sub = "alice" }))
      assert.equal("Hit", headers["X-Cache-Status"])
      assert.is_nil(headers["Set-Cookie"])
    end)

    it("does not reuse a cache key from the previous format", function()
      local headers, upstream = get("legacy-cache.test")
      assert.equal("Miss", headers["X-Cache-Status"])
      assert.not_equal(legacy_key, headers["X-Cache-Key"])
      assert.is_nil(upstream["x-credential-identifier"])
      headers = get("legacy-cache.test")
      assert.equal("Hit", headers["X-Cache-Status"])
    end)
  end)
end
