-- Kyorux: kyorux-oidc bearer and introspection flows against a mock provider
-- (#182, #71, #105). Spec: docs/specs/kyorux-oidc.md §6.1, §6.2, §7, §8, §9
local helpers = require "spec.helpers"
local cjson = require "cjson"
local tokens = require "spec.fixtures.kyorux-oidc.tokens"
local mock_provider = require "spec.fixtures.kyorux-oidc.mock_provider"


local PLUGIN = "kyorux-oidc"
local MOCK_PORT = helpers.get_available_port()
local CLOSED_PORT = helpers.get_available_port()
local ISS = "http://127.0.0.1:" .. MOCK_PORT


for _, strategy in helpers.all_strategies() do
  describe("Plugin: kyorux-oidc (access) [#" .. strategy .. "]", function()
    local provider, proxy_client, cfg_plugin
    local rsa, rsa2, ec
    local anonymous, service_consumer

    local function base_conf(extra)
      local c = {
        issuer = ISS,
        audiences = { "api" },
        ssl_verify = false,
        allowed_algs = { "RS256", "ES256" },
      }
      for k, v in pairs(extra or {}) do c[k] = v end
      return c
    end

    lazy_setup(function()
      rsa = tokens.key("RS256", "rsa-1")
      rsa2 = tokens.key("RS256", "rsa-2")
      ec = tokens.key("ES256", "ec-1")

      provider = mock_provider.new(MOCK_PORT)
      provider.start()
      provider.set({ jwks = tokens.jwks(rsa, ec) })

      local bp = helpers.get_db_utils(strategy == "off" and "postgres" or strategy,
                                      { "routes", "services", "plugins", "consumers", "keyauth_credentials" },
                                      { PLUGIN })

      -- Consumer blueprints generate custom IDs unless explicitly overridden.
      anonymous = bp.consumers:insert { username = "anonymous", custom_id = ngx.null }
      service_consumer = bp.consumers:insert { username = "svc-a", custom_id = "svc-a-custom-id" }

      local function route_with(host, conf)
        local route = bp.routes:insert { hosts = { host } }
        bp.plugins:insert { name = PLUGIN, route = { id = route.id }, config = conf }
        return route
      end

      route_with("bearer.test", base_conf({
        groups_claim = "groups",
        upstream_headers = {
          { header = "X-User", claim = "sub" },
          { header = "X-Groups", claim = "groups" },
          { header = "X_User_Email", claim = "email" },
          { header = "X-User-Identity-For-This-Test-Header-Name", claim = "identity" },
        },
      }))
      route_with("scope.test", base_conf({ required_scopes = { "orders:write" } }))
      route_with("scope-any.test", base_conf({ required_scopes = { "orders:write", "orders:read" },
                                               scopes_match = "any" }))
      route_with("consumer.test", base_conf({ consumer_claim = { "azp" }, consumer_by = { "username" } }))
      route_with("consumer-optional.test", base_conf({ consumer_claim = { "azp" },
                                                       consumer_required = false }))
      route_with("anonymous.test", base_conf({ anonymous = anonymous.id }))
      -- #229: only the first claim present is looked up
      route_with("consumer-first.test", base_conf({ consumer_claim = { "azp", "client_id" },
                                                    consumer_by = { "username" } }))
      route_with("show.test", base_conf({ hide_credentials = false }))
      route_with("intro.test", base_conf({
        auth_methods = { "introspection" },
        client_id = "gw",
        client_secret = "secret",
        introspection_cache_ttl = 60,
      }))
      route_with("intro-nocache.test", base_conf({
        auth_methods = { "introspection" },
        client_id = "gw",
        client_secret = "secret",
        introspection_cache_ttl = 0,
      }))
      route_with("down.test", base_conf({ issuer = "http://127.0.0.1:" .. CLOSED_PORT, timeout = 500 }))
      route_with("down500.test", base_conf({ issuer = "http://127.0.0.1:" .. CLOSED_PORT, timeout = 500,
                                             provider_unavailable_status = 500 }))
      -- separate JWKS URL (own cache entry) with a short refresh interval
      route_with("rotate.test", base_conf({ jwks_uri = ISS .. "/jwks?rotate", jwks_refresh_min_interval = 1 }))
      route_with("typ.test", base_conf({ token_types = { "at+jwt" } }))
      -- The cognito preset uses client_id as the audience and cognito:groups for ACLs.
      local cognito_route = route_with("cognito.test", base_conf({
        provider = "cognito",
        audiences = { "app-client" },
        upstream_headers = { { header = "X-User", claim = "sub" } },
      }))
      bp.plugins:insert { name = "acl", route = { id = cognito_route.id },
                          config = { allow = { "admins" } } }
      local override_route = route_with("cognito-override.test", base_conf({
        provider = "cognito", audience_claim = "aud", groups_claim = "custom_groups",
      }))
      bp.plugins:insert { name = "acl", route = { id = override_route.id },
                          config = { allow = { "admins" } } }
      route_with("aud-other.test", base_conf({ audiences = { "other" } }))
      route_with("exp.test", base_conf({ leeway = 0 }))
      local cfg_route = bp.routes:insert { hosts = { "cfg.test" } }
      cfg_plugin = bp.plugins:insert { name = PLUGIN, route = { id = cfg_route.id }, config = base_conf() }
      route_with("small.test", base_conf({ max_token_size = 1024 }))
      route_with("anon-down.test", base_conf({ issuer = "http://127.0.0.1:" .. CLOSED_PORT, timeout = 500,
                                               anonymous = anonymous.id }))
      route_with("cookie.test", base_conf({
        auth_methods = { "bearer", "session" },
        client_id = "gw", client_secret = "secret",
        session_secret = string.rep("k", 32),
      }))
      route_with("intro-negonly.test", base_conf({
        auth_methods = { "introspection" },
        client_id = "gw",
        client_secret = "secret",
        introspection_cache_ttl = 0,
        introspection_negative_ttl = 30,
      }))
      -- same discovery URL as the other routes, different (wrong) issuer
      route_with("issuer-slash.test", base_conf({ issuer = ISS .. "/" }))
      route_with("preflight.test", base_conf({
        run_on_preflight = false,
        upstream_headers = { { header = "X-User", claim = "sub" } },
      }))

      -- logical OR: key-auth (higher priority) authenticates first
      local or_route = route_with("or.test", base_conf({
        anonymous = anonymous.id,
        upstream_headers = { { header = "X-User", claim = "sub" } },
      }))
      bp.plugins:insert { name = "key-auth", route = { id = or_route.id },
                          config = { anonymous = anonymous.id } }
      bp.keyauth_credentials:insert { key = "kong-key", consumer = { id = service_consumer.id } }
      -- the same, with preflight requests left to key-auth
      local or_preflight = route_with("or-preflight.test", base_conf({
        anonymous = anonymous.id, run_on_preflight = false,
      }))
      bp.plugins:insert { name = "key-auth", route = { id = or_preflight.id },
                          config = { anonymous = anonymous.id } }

      bp.plugins:insert { name = "pre-function", route = { id = or_preflight.id },
                          config = { access = { "kong.ctx.shared.authenticated_groups = { 'staff' }" } } }

      local acl_route = route_with("acl.test", base_conf({ groups_claim = "groups" }))
      bp.plugins:insert { name = "acl", route = { id = acl_route.id },
                          config = { allow = { "admins" } } }

      -- #229: an earlier plugin sets groups without a credential; the
      -- anonymous consumer does not inherit them
      local acl_anon = route_with("acl-anon.test", base_conf({ anonymous = anonymous.id }))
      bp.plugins:insert { name = "pre-function", route = { id = acl_anon.id },
                          config = { access = { "kong.ctx.shared.authenticated_groups = { 'admins' }" } } }
      bp.plugins:insert { name = "acl", route = { id = acl_anon.id },
                          config = { allow = { "admins" } } }

      -- an earlier plugin sets groups; the OIDC credential replaces them
      local chain_route = route_with("acl-chain.test", base_conf({ groups_claim = "groups" }))
      bp.plugins:insert { name = "pre-function", route = { id = chain_route.id },
                          config = { access = { "kong.ctx.shared.authenticated_groups = { 'admins' }" } } }
      bp.plugins:insert { name = "acl", route = { id = chain_route.id },
                          config = { allow = { "admins" } } }

      -- a later plugin compares the credential, then replaces it with a copy
      local credential_route = route_with("credential.test", base_conf())
      bp.plugins:insert { name = "post-function", route = { id = credential_route.id },
                          config = { access = { [[
                            local function same()
                              return tostring(rawequal(kong.ctx.shared.kyorux_oidc.credential,
                                                       kong.client.get_credential()))
                            end
                            local before = same()
                            local copy = {}
                            for k, v in pairs(kong.client.get_credential()) do copy[k] = v end
                            kong.client.authenticate(nil, copy)
                            kong.service.request.set_header("X-Same-Credential", before .. "," .. same())
                          ]] } } }

      -- the plugin owns Authorization upstream
      local fwd = {
        auth_methods = { "bearer", "session" },
        client_id = "gw", client_secret = "secret",
        session_secret = string.rep("k", 32),
        forward_access_token = "Authorization",
      }
      local fwd_anon = base_conf(fwd)
      fwd_anon.anonymous = anonymous.id
      route_with("fwd.test", fwd_anon)
      local fwd_show = base_conf(fwd)
      fwd_show.hide_credentials = false
      route_with("fwd-show.test", fwd_show)
      local fwd_headers = base_conf(fwd)
      fwd_headers.forward_access_token = "X-Access-Token"
      fwd_headers.forward_id_token = "X-Id-Token"
      route_with("fwd-headers.test", fwd_headers)

      assert(helpers.start_kong({
        database = strategy,
        nginx_conf = "spec/fixtures/custom_nginx.template",
        plugins = "bundled",
        declarative_config = strategy == "off" and helpers.make_yaml_file() or nil,
        nginx_worker_processes = 2,
        untrusted_lua = "on",
        lua_max_req_headers = 100,
      }))
    end)

    lazy_teardown(function()
      helpers.stop_kong()
      provider.stop()
    end)

    before_each(function()
      proxy_client = helpers.proxy_client()
    end)

    after_each(function()
      if proxy_client then
        proxy_client:close()
      end
    end)

    local function get(host, token, headers)
      headers = headers or {}
      headers.Host = host
      if token then
        headers.Authorization = "Bearer " .. token
      end
      return assert(proxy_client:send { method = "GET", path = "/request", headers = headers })
    end

    local function upstream_headers(res)
      local body = assert.res_status(200, res)
      return cjson.decode(body).headers
    end

    local function standard_header_aliases()
      return {
        ["X_Consumer-ID"] = "client",
        ["x-Consumer_Custom_Id"] = "client",
        ["X_Consumer_Username"] = "client",
        ["X-Credential_Identifier"] = "client",
        ["x_Anonymous-Consumer"] = "client",
        ["X_Consumer_Groups"] = "client",
        ["x-Authenticated_Groups"] = "client",
      }
    end

    local function assert_no_standard_aliases(headers)
      for name in pairs(standard_header_aliases()) do
        assert.is_nil(headers[name:lower()], name)
      end
    end

    describe("bearer", function()
      it("rejects a request without a token", function()
        local res = get("bearer.test")
        assert.res_status(401, res)
        assert.equal('Bearer realm="kyorux"', res.headers["WWW-Authenticate"])
      end)

      it("accepts a valid RS256 token and maps claims to headers", function()
        local t = tokens.sign(rsa, tokens.claims(ISS, { groups = { "admins", "ops" } }))
        local h = upstream_headers(get("bearer.test", t))
        assert.equal("user-1", h["x-user"])
        assert.equal("admins, ops", h["x-groups"])
        assert.equal("user-1", h["x-credential-identifier"])
        assert.is_nil(h["x-anonymous"])
        assert.is_nil(h["authorization"])
      end)

      it("accepts a valid ES256 token", function()
        local t = tokens.sign(ec, tokens.claims(ISS))
        assert.res_status(200, get("bearer.test", t))
      end)

      it("removes identity headers sent by the client", function()
        local t = tokens.sign(rsa, tokens.claims(ISS, { groups = false }))
        local h = upstream_headers(get("bearer.test", t, { ["X-User"] = "admin", ["X-Groups"] = "admins",
                                                           ["X-Consumer-Groups"] = "admins",
                                                           ["X-Authenticated-Groups"] = "admins" }))
        assert.equal("user-1", h["x-user"])
        assert.is_nil(h["x-groups"])
        assert.is_nil(h["x-consumer-groups"])
        assert.is_nil(h["x-authenticated-groups"])
      end)

      it("shares its credential so that other plugins can tell a replaced one", function()
        local res = get("credential.test", tokens.sign(rsa, tokens.claims(ISS)))
        assert.equal("true,false", upstream_headers(res)["x-same-credential"])
      end)

      it("clears every spelling of claim headers before mapping claims", function()
        local t = tokens.sign(rsa, tokens.claims(ISS, { email = "user@example.test" }))
        local h = upstream_headers(get("bearer.test", t, {
          ["X-User"] = "client",
          ["x_UsEr"] = { "client", "other" },
          ["X_Groups"] = "client",
          ["X-User-Email"] = "client",
          ["X_User-Email"] = "client",
          ["X_User_Email"] = "client",
          ["X_Custom"] = "keep",
        }))
        assert.equal("user-1", h["x-user"])
        assert.is_nil(h["x_user"])
        assert.is_nil(h["x_groups"])
        assert.is_nil(h["x-user-email"])
        assert.is_nil(h["x_user-email"])
        assert.equal("user@example.test", h["x_user_email"])
        assert.equal("keep", h["x_custom"])

        h = upstream_headers(get("bearer.test", tokens.sign(rsa, tokens.claims(ISS)), {
          ["X-User_Email"] = "client",
          ["X_User_Email"] = "client",
        }))
        assert.is_nil(h["x-user_email"])
        assert.is_nil(h["x_user_email"])
      end)

      it("clears aliases beyond the default request header limit", function()
        local names = { "X" }
        for _, part in ipairs({ "User", "Identity", "For", "This", "Test", "Header", "Name" }) do
          local expanded = {}
          for _, name in ipairs(names) do
            expanded[#expanded + 1] = name .. "-" .. part
            expanded[#expanded + 1] = name .. "_" .. part
          end
          names = expanded
        end
        -- Keep Host within the router's bounded header read while sending
        -- aliases beyond that limit in a deterministic order.
        local t = tokens.sign(rsa, tokens.claims(ISS, { identity = "gateway" }))
        local req = {
          "GET /request HTTP/1.1\r\nHost: bearer.test\r\nConnection: close\r\n",
          "Authorization: Bearer " .. t .. "\r\n",
        }
        for _, name in ipairs(names) do
          req[#req + 1] = name .. ": client\r\n"
        end
        req[#req + 1] = "\r\n"
        assert(proxy_client.sock:send(table.concat(req)))
        local h = upstream_headers(assert(proxy_client:read_response({
          method = "GET", headers = { Connection = "close" },
        })))
        local expected = "x-user-identity-for-this-test-header-name"
        assert.equal("gateway", h[expected])
        for _, name in ipairs(names) do
          if name:lower() ~= expected then
            assert.is_nil(h[name:lower()], name)
          end
        end
      end)

      it("keeps the Authorization header with hide_credentials = false", function()
        local t = tokens.sign(rsa, tokens.claims(ISS))
        local h = upstream_headers(get("show.test", t))
        assert.equal("Bearer " .. t, h["authorization"])
      end)

      for name, claims in pairs({
        expired = { exp = ngx.time() - 120 },
        ["wrong audience"] = { aud = "other" },
        ["wrong issuer"] = { iss = "https://evil.test" },
        ["missing exp"] = { exp = false },
        ["not yet valid"] = { nbf = ngx.time() + 600 },
      }) do
        it("rejects a token with " .. name, function()
          local c = tokens.claims(ISS, claims)
          if claims.iss then c.iss = claims.iss end
          local res = get("bearer.test", tokens.sign(rsa, c))
          assert.res_status(401, res)
          assert.equal('Bearer realm="kyorux", error="invalid_token"', res.headers["WWW-Authenticate"])
        end)
      end

      it("rejects alg none", function()
        assert.res_status(401, get("bearer.test", tokens.unsigned(tokens.claims(ISS)) .. "AAAA"))
      end)

      it("rejects HMAC tokens signed with the public key (algorithm confusion)", function()
        local t = tokens.hmac(rsa.pkey:tostring("public", "PEM"), tokens.claims(ISS), "HS256", "rsa-1")
        assert.res_status(401, get("bearer.test", t))
      end)

      it("rejects a token signed by an unknown key with a known kid", function()
        local t = tokens.sign(rsa2, tokens.claims(ISS), { kid = "rsa-1" })
        assert.res_status(401, get("bearer.test", t))
      end)

      it("rejects malformed and oversized tokens", function()
        assert.res_status(401, get("bearer.test", "not-a-token"))
        assert.res_status(401, get("bearer.test", "a.b"))
        -- above max_token_size, below nginx's header buffer
        local res = get("small.test", string.rep("a", 2000))
        assert.res_status(401, res)
        assert.matches("invalid_token", res.headers["WWW-Authenticate"], nil, true)
      end)

      it("never accepts duplicated Authorization headers", function()
        -- nginx rejects them (400) before any plugin runs; the plugin's own
        -- check stays as a second line of defense
        local t = tokens.sign(rsa, tokens.claims(ISS))
        local res = assert(proxy_client:send {
          method = "GET", path = "/request",
          headers = { Host = "bearer.test", Authorization = { "Bearer " .. t, "Bearer " .. t } },
        })
        assert.is_true(res.status == 400 or res.status == 401)
        res:read_body()
      end)

      it("answers 401 invalid_request to a malformed Bearer value", function()
        for _, v in ipairs({ "Bearer a b", "Bearer\tabc", "bearer" }) do
          local res = assert(proxy_client:send {
            method = "GET", path = "/request",
            headers = { Host = "bearer.test", Authorization = v },
          })
          assert.res_status(401, res)
          assert.matches("invalid_request", res.headers["WWW-Authenticate"], nil, true)
        end
      end)

      it("sees the Authorization header after more than 100 other headers", function()
        local headers = { Host = "bearer.test", Authorization = "Bearer " .. tokens.sign(rsa, tokens.claims(ISS)) }
        local list = {}
        for i = 1, 105 do list[#list + 1] = { "X-Filler-" .. i, "x" } end
        -- headers are sent in insertion order by the raw client below
        local sock = ngx.socket.tcp()
        assert(sock:connect(helpers.get_proxy_ip(false), helpers.get_proxy_port(false)))
        local req = { "GET /request HTTP/1.1\r\nHost: bearer.test\r\nConnection: close\r\n" }
        for _, h in ipairs(list) do req[#req + 1] = h[1] .. ": " .. h[2] .. "\r\n" end
        req[#req + 1] = "Authorization: " .. headers.Authorization .. "\r\n\r\n"
        assert(sock:send(table.concat(req)))
        local status_line = assert(sock:receive("*l"))
        sock:close()
        assert.matches(" 200 ", status_line, nil, true)
      end)

      it("never sends the session cookie upstream, also after a bearer success", function()
        local h = upstream_headers(get("cookie.test", tokens.sign(rsa, tokens.claims(ISS)),
                                       { Cookie = "kyorux_oidc_0a1b2c3d=abc; kyorux_oidc_0a1b2c3d2=def; other=1" }))
        assert.equal("other=1", h["cookie"])
        assert.is_nil(h["authorization"])
      end)

      it("never sends the session cookie upstream from a bearer-only route either", function()
        local h = upstream_headers(get("bearer.test", tokens.sign(rsa, tokens.claims(ISS)),
                                       { Cookie = "KYORUX_OIDC_0A1B2C3D=abc; app_oidc_deadbeef2=def; kyorux_oidc_0a1b2c3d=x; "
                                                  .. "kyorux_oidc_0a1b2c3d_login2=y; kyorux_oidc_0a1b2c3d_g=t; "
                                                  .. "kyorux_oidc_0a1b2c3d_g3=u; kyorux_oidc2024=keep" }))
        -- also the cookies of a web route with another prefix on this host
        assert.equal("kyorux_oidc2024=keep", h["cookie"])
      end)

      it("never sends a session cookie upstream from a second Cookie header either", function()
        local h = upstream_headers(get("bearer.test", tokens.sign(rsa, tokens.claims(ISS)),
                                       { Cookie = { "other=1", "kyorux_oidc_0a1b2c3d=x" } }))
        assert.equal("other=1", h["cookie"])
      end)

      it("never passes a client's Authorization header when the plugin forwards one", function()
        local h = upstream_headers(get("fwd.test", nil, { Authorization = "Basic Zm9vOmJhcg==" }))
        assert.equal("anonymous", h["x-consumer-username"])
        assert.is_nil(h["authorization"])
        -- a bearer token this plugin verified, with hide_credentials = false
        local t = tokens.sign(rsa, tokens.claims(ISS))
        h = upstream_headers(get("fwd-show.test", t))
        assert.equal("Bearer " .. t, h["authorization"])
      end)

      it("clears token header aliases when no session tokens are forwarded", function()
        local h = upstream_headers(get("fwd-headers.test", tokens.sign(rsa, tokens.claims(ISS)), {
          ["X-Access-Token"] = "client",
          ["X_Access-Token"] = "client",
          ["X-Id-Token"] = "client",
          ["x-Id_ToKeN"] = "client",
        }))
        assert.is_nil(h["x-access-token"])
        assert.is_nil(h["x_access-token"])
        assert.is_nil(h["x-id-token"])
        assert.is_nil(h["x-id_token"])
      end)

      it("leaves other Authorization schemes to other plugins (401 without error)", function()
        local res = assert(proxy_client:send {
          method = "GET", path = "/request",
          headers = { Host = "bearer.test", Authorization = "Basic Zm9vOmJhcg==" },
        })
        assert.res_status(401, res)
        assert.equal('Bearer realm="kyorux"', res.headers["WWW-Authenticate"])
      end)

      it("clears identity headers on skipped preflight requests", function()
        local res = assert(proxy_client:send {
          method = "OPTIONS", path = "/anything",
          headers = { Host = "preflight.test", ["X-User"] = "admin", ["X-Consumer-Username"] = "admin",
                      ["X-Consumer-ID"] = "x", ["X-Credential-Identifier"] = "admin",
                      ["X-Anonymous-Consumer"] = "false", ["X-Consumer-Groups"] = "admins",
                      ["X-Authenticated-Groups"] = "admins" },
        })
        local body = cjson.decode(assert.res_status(200, res))
        assert.is_nil(body.headers["x-consumer-groups"])
        assert.is_nil(body.headers["x-authenticated-groups"])
        assert.is_nil(body.headers["x-user"])
        assert.is_nil(body.headers["x-consumer-username"])
        assert.is_nil(body.headers["x-consumer-id"])
        assert.is_nil(body.headers["x-credential-identifier"])
        assert.is_nil(body.headers["x-anonymous-consumer"])
      end)

      it("clears identity header aliases on skipped preflight requests", function()
        local headers = standard_header_aliases()
        headers.Host = "preflight.test"
        headers["X_User"] = "client"
        local h = upstream_headers(assert(proxy_client:send {
          method = "OPTIONS", path = "/anything", headers = headers,
        }))
        assert_no_standard_aliases(h)
        assert.is_nil(h["x_user"])
      end)

      it("checks typ when token_types is set", function()
        assert.res_status(200, get("typ.test", tokens.sign(rsa, tokens.claims(ISS), { typ = "at+jwt" })))
        assert.res_status(401, get("typ.test", tokens.sign(rsa, tokens.claims(ISS))))
      end)

      it("never logs tokens", function()
        -- the test nginx runs at debug level, where nginx itself prints
        -- request headers; the plugin's own lines must never carry the token
        local t = tokens.sign(rsa, tokens.claims(ISS, { exp = ngx.time() - 600 }))
        assert.res_status(401, get("bearer.test", t))
        ngx.sleep(0.5)
        local f = assert(io.open(helpers.test_conf.prefix .. "/logs/error.log"))
        local seen = 0
        for line in f:lines() do
          if line:find("kyorux-oidc", 1, true) then
            seen = seen + 1
            assert.is_nil(line:find(t:sub(1, 40), 1, true), "token in log line: " .. line)
          end
        end
        f:close()
        assert.is_true(seen > 0)
      end)
    end)

    describe("JWKS cache", function()
      it("limits JWKS fetches for unknown kids", function()
        local before = provider.count("jwks")
        for i = 1, 20 do
          local t = tokens.sign(rsa, tokens.claims(ISS), { kid = "random-" .. i })
          assert.res_status(401, get("bearer.test", t))
        end
        -- at most one forced refresh per node and jwks_refresh_min_interval (30 s)
        assert.is_true(provider.count("jwks") - before <= 1)
      end)

      it("follows key rotation with one refresh", function()
        local t1 = tokens.sign(rsa, tokens.claims(ISS))
        assert.res_status(200, get("rotate.test", t1))

        provider.set({ jwks = tokens.jwks(rsa2) })
        ngx.sleep(1.1)  -- past jwks_refresh_min_interval
        local t2 = tokens.sign(rsa2, tokens.claims(ISS))
        assert.res_status(200, get("rotate.test", t2))
        -- remembered before the rotation (#206): its key is gone
        assert.res_status(401, get("rotate.test", t1))

        provider.set({ jwks = tokens.jwks(rsa, ec) })
      end)

      it("remembers a verified token only for its own configuration, never past exp (#206)", function()
        local t = tokens.sign(rsa, tokens.claims(ISS, { exp = ngx.time() + 2 }))
        assert.res_status(200, get("exp.test", t))
        assert.res_status(200, get("exp.test", t))
        assert.res_status(200, get("bearer.test", t))
        assert.res_status(401, get("aud-other.test", t))
        assert.res_status(401, get("typ.test", t))
        assert.res_status(403, get("scope.test", t))
        assert.res_status(403, get("scope.test", t))
        ngx.sleep(2.1)
        assert.res_status(401, get("exp.test", t))
      end)

      if strategy ~= "off" then
        it("never reuses a remembered token after the plugin configuration changes (#206)", function()
          -- one keep-alive connection: the same worker remembered the token
          local t = tokens.sign(rsa, tokens.claims(ISS))
          assert.res_status(200, get("cfg.test", t))
          assert.res_status(200, get("cfg.test", t))
          local admin = helpers.admin_client()
          local res = admin:patch("/plugins/" .. cfg_plugin.id, {
            headers = { ["Content-Type"] = "application/json" },
            body = { config = { token_types = { "at+jwt" } } },
          })
          assert.res_status(200, res)
          admin:close()
          helpers.wait_until(function()
            local r = get("cfg.test", t)
            r:read_body()
            return r.status == 401
          end, 10)
          for _ = 1, 5 do
            assert.res_status(401, get("cfg.test", t))
          end
        end)
      end

      it("keeps serving cached keys while the provider is down", function()
        local t = tokens.sign(rsa, tokens.claims(ISS))
        assert.res_status(200, get("bearer.test", t))
        provider.set({ down = 1 })
        finally(function() provider.set({ down = ngx.null }) end)
        assert.res_status(200, get("bearer.test", tokens.sign(rsa, tokens.claims(ISS))))
      end)
    end)

    describe("cognito preset (#214)", function()
      it("checks client_id against the audiences and maps cognito:groups", function()
        local t = tokens.sign(rsa, tokens.claims(ISS, { aud = false, client_id = "app-client",
                                                        ["cognito:groups"] = { "admins" } }))
        assert.equal("user-1", upstream_headers(get("cognito.test", t))["x-user"])
        -- acl allows admins only
        t = tokens.sign(rsa, tokens.claims(ISS, { aud = false, client_id = "app-client",
                                                  ["cognito:groups"] = { "users" } }))
        assert.res_status(403, get("cognito.test", t))
        t = tokens.sign(rsa, tokens.claims(ISS, { aud = false, client_id = "other-client",
                                                  ["cognito:groups"] = { "admins" } }))
        assert.res_status(401, get("cognito.test", t))
      end)

      it("honors explicit audience and group claims in the gateway configuration", function()
        local t = tokens.sign(rsa, tokens.claims(ISS, {
          client_id = "other-client", custom_groups = { "admins" },
        }))
        assert.res_status(200, get("cognito-override.test", t))
      end)
    end)

    describe("provider unavailable", function()
      it("returns 503 without an invalid_token error", function()
        local res = get("down.test", tokens.sign(rsa, tokens.claims("http://127.0.0.1:" .. CLOSED_PORT)))
        assert.res_status(503, res)
        assert.is_nil(res.headers["WWW-Authenticate"])
      end)

      it("does not fall back to the anonymous consumer during an outage", function()
        local res = get("anon-down.test", tokens.sign(rsa, tokens.claims("http://127.0.0.1:" .. CLOSED_PORT)))
        assert.res_status(503, res)
      end)

      it("revalidates a shared cached discovery document against each issuer", function()
        assert.res_status(200, get("bearer.test", tokens.sign(rsa, tokens.claims(ISS))))
        local res = get("issuer-slash.test", tokens.sign(rsa, tokens.claims(ISS .. "/")))
        assert.res_status(503, res)
      end)

      it("uses provider_unavailable_status", function()
        local res = get("down500.test", tokens.sign(rsa, tokens.claims("http://127.0.0.1:" .. CLOSED_PORT)))
        assert.res_status(500, res)
      end)
    end)

    describe("scopes (#105)", function()
      it("returns 403 insufficient_scope without the required scope", function()
        local res = get("scope.test", tokens.sign(rsa, tokens.claims(ISS, { scope = "orders:read" })))
        assert.res_status(403, res)
        assert.equal('Bearer realm="kyorux", error="insufficient_scope", scope="orders:write"',
                     res.headers["WWW-Authenticate"])
      end)

      it("accepts the required scope as a string or an array", function()
        assert.res_status(200, get("scope.test", tokens.sign(rsa, tokens.claims(ISS, { scope = "orders:write" }))))
        assert.res_status(200, get("scope.test", tokens.sign(rsa,
          tokens.claims(ISS, { scope = false, scp = { "orders:write" } }))))
      end)

      it("supports scopes_match = any", function()
        assert.res_status(200, get("scope-any.test", tokens.sign(rsa, tokens.claims(ISS, { scope = "orders:read" }))))
        assert.res_status(403, get("scope-any.test", tokens.sign(rsa, tokens.claims(ISS, { scope = "x" }))))
      end)
    end)

    describe("consumers", function()
      it("maps a claim to a consumer", function()
        local h = upstream_headers(get("consumer.test", tokens.sign(rsa, tokens.claims(ISS, { azp = "svc-a" }))))
        assert.equal("svc-a", h["x-consumer-username"])
        assert.equal(service_consumer.id, h["x-consumer-id"])
      end)

      it("rejects a token without a matching consumer", function()
        assert.res_status(401, get("consumer.test", tokens.sign(rsa, tokens.claims(ISS, { azp = "nobody" }))))
      end)

      it("continues without a consumer when consumer_required = false", function()
        local h = upstream_headers(get("consumer-optional.test",
                                       tokens.sign(rsa, tokens.claims(ISS, { azp = "nobody" }))))
        assert.is_nil(h["x-consumer-id"])
        assert.equal("user-1", h["x-credential-identifier"])
      end)

      it("looks up only the first claim present (#229)", function()
        local null = require("cjson").null
        -- absent or null: the next claim is tried
        local h = upstream_headers(get("consumer-first.test",
                                       tokens.sign(rsa, tokens.claims(ISS, { client_id = "svc-a" }))))
        assert.equal("svc-a", h["x-consumer-username"])
        h = upstream_headers(get("consumer-first.test",
                                 tokens.sign(rsa, tokens.claims(ISS, { azp = null, client_id = "svc-a" }))))
        assert.equal("svc-a", h["x-consumer-username"])
        -- present but empty, boolean or an object: no consumer, the next
        -- claim is not tried
        for _, azp in ipairs({ "", true, { "svc-a" }, { id = "svc-a" } }) do
          assert.res_status(401, get("consumer-first.test",
                                     tokens.sign(rsa, tokens.claims(ISS, { azp = azp, client_id = "svc-a" }))))
        end
      end)

      it("does not give the anonymous consumer groups an earlier plugin set (#229)", function()
        -- acl allows admins; pre-function set them without authenticating.
        -- The anonymous consumer has no ACL groups: acl answers 401 for a
        -- consumer without a credential (kong/plugins/acl/handler.lua)
        assert.res_status(401, get("acl-anon.test"))
        assert.res_status(401, get("acl-anon.test", "garbage"))
      end)

      it("uses the anonymous consumer when authentication fails", function()
        local h = upstream_headers(get("anonymous.test"))
        assert.equal("anonymous", h["x-consumer-username"])
        assert.equal("true", h["x-anonymous-consumer"])
        h = upstream_headers(get("anonymous.test", "garbage"))
        assert.equal("anonymous", h["x-consumer-username"])
      end)

      it("clears standard header aliases for mapped and anonymous consumers", function()
        local h = upstream_headers(get("consumer.test",
          tokens.sign(rsa, tokens.claims(ISS, { azp = "svc-a" })), standard_header_aliases()))
        assert_no_standard_aliases(h)
        assert.equal(service_consumer.id, h["x-consumer-id"])
        assert.equal("svc-a", h["x-consumer-username"])
        assert.equal("user-1", h["x-credential-identifier"])
        assert.equal(service_consumer.custom_id, h["x-consumer-custom-id"])
        assert.is_nil(h["x-anonymous-consumer"])
        assert.is_nil(h["x-consumer-groups"])
        assert.is_nil(h["x-authenticated-groups"])

        h = upstream_headers(get("anonymous.test", nil, standard_header_aliases()))
        assert_no_standard_aliases(h)
        assert.equal(anonymous.id, h["x-consumer-id"])
        assert.equal("anonymous", h["x-consumer-username"])
        assert.equal("true", h["x-anonymous-consumer"])
        assert.is_nil(h["x-consumer-custom-id"])
        assert.is_nil(h["x-credential-identifier"])
      end)

      it("removes identity headers when another plugin authenticated the request", function()
        local h = upstream_headers(get("or.test", nil, { apikey = "kong-key", ["X-User"] = "admin",
                                                         ["X-Consumer-Groups"] = "admins",
                                                         ["X-Authenticated-Groups"] = "admins" }))
        assert.equal("svc-a", h["x-consumer-username"])
        assert.is_nil(h["x-user"])
        -- key-auth sets no groups: the client's never reach the upstream
        assert.is_nil(h["x-consumer-groups"])
        assert.is_nil(h["x-authenticated-groups"])
        -- also on a preflight request key-auth authenticated
        local res = assert(proxy_client:send {
          method = "OPTIONS", path = "/anything",
          headers = { Host = "or-preflight.test", apikey = "kong-key",
                      ["X-Consumer-Groups"] = "admins", ["X-Authenticated-Groups"] = "admins" },
        })
        local body = cjson.decode(assert.res_status(200, res))
        assert.equal("svc-a", body.headers["x-consumer-username"])
        assert.is_nil(body.headers["x-consumer-groups"])
        assert.equal("staff", body.headers["x-authenticated-groups"])
      end)

      it("keeps the identity from an earlier plugin and clears its header aliases", function()
        local headers = standard_header_aliases()
        headers.apikey = "kong-key"
        headers["X_User"] = "client"
        local h = upstream_headers(get("or.test", nil, headers))
        assert_no_standard_aliases(h)
        assert.equal("svc-a", h["x-consumer-username"])
        assert.is_nil(h["x_user"])

        headers = standard_header_aliases()
        headers.Host = "or-preflight.test"
        headers.apikey = "kong-key"
        h = upstream_headers(assert(proxy_client:send {
          method = "OPTIONS", path = "/anything", headers = headers,
        }))
        assert_no_standard_aliases(h)
        assert.equal("svc-a", h["x-consumer-username"])
        assert.equal("staff", h["x-authenticated-groups"])
      end)

      it("feeds authenticated groups to the acl plugin", function()
        local h = upstream_headers(get("acl.test", tokens.sign(rsa, tokens.claims(ISS, { groups = { "admins" } })),
                                       { ["X-Authenticated-Groups"] = "evil", ["X-Consumer-Groups"] = "evil" }))
        -- what acl forwards, never what the client sent
        assert.matches("admins", h["x-authenticated-groups"], nil, true)
        assert.is_nil(h["x-consumer-groups"])
        assert.res_status(403, get("acl.test", tokens.sign(rsa, tokens.claims(ISS, { groups = { "users" } }))))
      end)

      it("never keeps groups another plugin set for an earlier credential", function()
        assert.res_status(403, get("acl-chain.test", tokens.sign(rsa, tokens.claims(ISS, { groups = false }))))
        assert.res_status(200, get("acl-chain.test",
                                   tokens.sign(rsa, tokens.claims(ISS, { groups = { "admins" } }))))
      end)
    end)

    describe("introspection", function()
      local function active(extra)
        local d = { active = true, iss = ISS, aud = "api", sub = "machine-1",
                    scope = "orders:read", exp = ngx.time() + 300 }
        for k, v in pairs(extra or {}) do d[k] = v end
        return cjson.encode(d)
      end

      it("accepts an active token and caches the answer", function()
        provider.set({ ["introspect:opaque-1"] = active() })
        local before = provider.count("introspect")
        local h = upstream_headers(get("intro.test", "opaque-1"))
        assert.equal("machine-1", h["x-credential-identifier"])
        assert.res_status(200, get("intro.test", "opaque-1"))
        assert.equal(1, provider.count("introspect") - before)
      end)

      it("shares one call between concurrent misses for a token", function()
        provider.set({ ["introspect:opaque-concurrent"] = active(), introspect_sleep = 0.3 })
        finally(function() provider.set({ introspect_sleep = ngx.null }) end)
        local before = provider.count("introspect")
        local threads, statuses = {}, {}
        for i = 1, 4 do
          threads[i] = ngx.thread.spawn(function()
            local c = helpers.proxy_client()
            local r = assert(c:send { method = "GET", path = "/request",
                                      headers = { Host = "intro.test", Authorization = "Bearer opaque-concurrent" } })
            r:read_body()
            statuses[i] = r.status
            c:close()
          end)
        end
        for i = 1, 4 do ngx.thread.wait(threads[i]) end
        for i = 1, 4 do assert.equal(200, statuses[i]) end
        assert.equal(1, provider.count("introspect") - before)
      end)

      it("rejects inactive tokens", function()
        local res = get("intro.test", "opaque-unknown")
        assert.res_status(401, res)
        assert.matches("invalid_token", res.headers["WWW-Authenticate"], nil, true)
      end)

      it("rejects active tokens for another audience or issuer", function()
        provider.set({ ["introspect:opaque-aud"] = active({ aud = "other" }),
                       ["introspect:opaque-iss"] = active({ iss = "https://evil.test" }) })
        assert.res_status(401, get("intro.test", "opaque-aud"))
        assert.res_status(401, get("intro.test", "opaque-iss"))
      end)

      it("rejects active tokens without an audience", function()
        local d = cjson.decode(active())
        d.aud = nil
        provider.set({ ["introspect:opaque-noaud"] = cjson.encode(d) })
        assert.res_status(401, get("intro-nocache.test", "opaque-noaud"))
      end)

      it("applies required_claims (exp by default)", function()
        local d = cjson.decode(active())
        d.exp = nil
        provider.set({ ["introspect:opaque-noexp"] = cjson.encode(d) })
        assert.res_status(401, get("intro-nocache.test", "opaque-noexp"))
      end)

      it("rejects a non-numeric exp", function()
        local d = cjson.decode(active())
        d.exp = "never"
        provider.set({ ["introspect:opaque-strexp"] = cjson.encode(d) })
        assert.res_status(401, get("intro-nocache.test", "opaque-strexp"))
      end)

      it("caches inactive answers even when the active cache is off", function()
        local before = provider.count("introspect")
        assert.res_status(401, get("intro-negonly.test", "opaque-neg-1"))
        assert.res_status(401, get("intro-negonly.test", "opaque-neg-1"))
        assert.equal(1, provider.count("introspect") - before)
      end)

      it("treats a non-boolean active as an invalid answer", function()
        provider.set({ ["introspect:opaque-str"] = '{"active":"true","aud":"api"}' })
        assert.res_status(503, get("intro-nocache.test", "opaque-str"))
      end)

      it("returns 503 when the endpoint fails", function()
        provider.set({ introspect_status = 500 })
        finally(function() provider.set({ introspect_status = ngx.null }) end)
        provider.set({ ["introspect:opaque-5"] = active() })
        assert.res_status(503, get("intro-nocache.test", "opaque-5"))
      end)

      it("validates JWT-shaped tokens locally when only bearer is enabled", function()
        assert.res_status(200, get("bearer.test", tokens.sign(rsa, tokens.claims(ISS))))
      end)
    end)
  end)
end


-- Kyorux (#225): a configuration stored without the schema's rules (as a
-- vault-referenced secret allowed before the fix) is refused at runtime.
-- Only with a database: DB-less refuses it when the configuration is loaded.
describe("Plugin: kyorux-oidc (access) stored configuration that breaks a rule [#postgres]", function()
  local proxy_client

  lazy_setup(function()
    local bp, db = helpers.get_db_utils("postgres", { "routes", "services", "plugins" }, { PLUGIN })
    local function add(host, conf)
      local route = bp.routes:insert { hosts = { host } }
      return bp.plugins:insert { name = PLUGIN, route = { id = route.id }, config = conf }
    end
    local bearer = add("no-audiences.test", { issuer = ISS, audiences = { "api" }, ssl_verify = false })
    local login = add("no-openid.test", {
      issuer = ISS, audiences = { "api" }, ssl_verify = false,
      auth_methods = { "session", "authorization_code" },
      client_id = "gw", client_secret = "gw-secret",
      session_secret = string.rep("s", 32),
      redirect_uri = "http://no-openid.test/cb",
    })
    -- what the bug let a save store: no audiences, scopes without openid
    assert(db.connector:query("UPDATE plugins SET config = jsonb_set(config, '{audiences}', 'null') WHERE id = '"
                              .. bearer.id .. "'"))
    assert(db.connector:query("UPDATE plugins SET config = jsonb_set(config, '{scopes}', '[\"profile\"]') WHERE id = '"
                              .. login.id .. "'"))
    assert(helpers.start_kong({
      database = "postgres",
      nginx_conf = "spec/fixtures/custom_nginx.template",
      plugins = "bundled",
    }))
  end)

  lazy_teardown(function()
    helpers.stop_kong()
  end)

  before_each(function()
    proxy_client = helpers.proxy_client()
  end)

  after_each(function()
    if proxy_client then
      proxy_client:close()
    end
  end)

  it("refuses every request, the callback included, and logs the rule", function()
    local res = proxy_client:get("/anything", { headers = { Host = "no-audiences.test",
                                                            Authorization = "Bearer x.y.z" } })
    assert.res_status(500, res)
    res = proxy_client:get("/anything", { headers = { Host = "no-openid.test" } })
    assert.res_status(500, res)
    res = proxy_client:get("/cb?code=c&state=s", { headers = { Host = "no-openid.test" } })
    assert.res_status(500, res)
    assert.logfile().has.line("the stored configuration breaks a rule", true, 5)
    assert.logfile().has.line("config.scopes must include 'openid'", true, 5)
  end)
end)
