-- Kyorux: kyorux-oidc browser login, refresh and logout against the mock
-- provider (#182). Spec: docs/specs/kyorux-oidc.md §6.3-§6.5, §7.3, §9
local helpers = require "spec.helpers"
local cjson = require "cjson"
local tokens = require "spec.fixtures.kyorux-oidc.tokens"
local mock_provider = require "spec.fixtures.kyorux-oidc.mock_provider"


local PLUGIN = "kyorux-oidc"
local MOCK_PORT = helpers.get_available_port()
local ISS = "http://127.0.0.1:" .. MOCK_PORT
local SECRET = string.rep("k", 32)


-- minimal cookie jar
local function store_cookies(jar, res)
  local set = res.headers["Set-Cookie"]
  if not set then return end
  if type(set) == "string" then set = { set } end
  for _, c in ipairs(set) do
    local name, value = c:match("^%s*([^=]+)=([^;]*)")
    if name then
      if value == "" or c:lower():find("expires=thu, 01 jan 1970", 1, true) then
        jar[name] = nil
      else
        jar[name] = value
      end
    end
  end
end

local function cookie_header(jar)
  local parts = {}
  for k, v in pairs(jar) do parts[#parts + 1] = k .. "=" .. v end
  table.sort(parts)
  return #parts > 0 and table.concat(parts, "; ") or nil
end

-- the session cookie (kyorux_oidc_<8 hex>; its tokens are in <cookie>_g)
-- and the pending-login cookie
local function session_cookie(jar)
  for k, v in pairs(jar) do
    if k:match("^kyorux_oidc_%x+$") then return v end
  end
end

local function login_cookie(jar)
  for k, v in pairs(jar) do
    if k:match("^kyorux_oidc_%x+_login$") then return v end
  end
end

local function copy(t)
  local c = {}
  for k, v in pairs(t) do c[k] = v end
  return c
end


for _, strategy in helpers.all_strategies() do
  describe("Plugin: kyorux-oidc (browser login, mock provider) [#" .. strategy .. "]", function()
    local provider, proxy_client, rsa, ec, anonymous
    local state_port = helpers.get_available_port()

    lazy_setup(function()
      rsa = tokens.key("RS256", "rsa-1")
      ec = tokens.key("ES256", "ec-1")
      provider = mock_provider.new(MOCK_PORT)
      provider.start()
      provider.set({ jwks = tokens.jwks(rsa, ec), refresh_token = "rt-1" })

      local bp = helpers.get_db_utils(strategy == "off" and "postgres" or strategy,
                                      { "routes", "services", "plugins", "consumers" }, { PLUGIN })
      anonymous = bp.consumers:insert { username = "anonymous" }

      local function web(host, extra)
        local c = {
          issuer = ISS,
          ssl_verify = false,
          auth_methods = { "session", "authorization_code" },
          client_id = "web",
          client_secret = "web-secret",
          redirect_uri = "http://" .. host .. "/callback",
          session_secret = SECRET,
          session_cookie_secure = false,
          -- The suite shares one mock user across unrelated login scenarios.
          session_login_rate_limit = 0,
          logout_path = "/anything/logout",
          post_logout_redirect_uri = "http://" .. host .. "/bye",
          allowed_algs = { "RS256", "ES256" },
          forward_access_token = "X-Access-Token",
          upstream_headers = { { header = "X-User", claim = "sub" } },
        }
        for k, v in pairs(extra or {}) do c[k] = v end
        return c
      end
      local function route_with(host, conf, paths)
        local route = bp.routes:insert { hosts = { host }, paths = paths, strip_path = false }
        bp.plugins:insert { name = PLUGIN, route = { id = route.id }, config = conf }
        return route
      end

      route_with("login.test", web("login.test"))
      route_with("limited.test", web("limited.test", { session_login_rate_limit = 2 }))
      route_with("forwarded-headers.test", web("forwarded-headers.test", {
        forward_id_token = "X-Id-Token",
      }))
      route_with("entra-refresh.test", web("entra-refresh.test", {
        provider = "entra",
        scopes = { "openid", "offline_access", "api://qa/kyorux.read" },
      }), { "/anything/app", "/callback" })
      route_with("entra-refresh.test", web("entra-refresh.test", {
        provider = "entra",
        scopes = { "openid", "api://sibling/other.read" },
      }), { "/anything/sibling" })
      -- a login started on an entra route and completed on a generic one
      route_with("entra-start.test", web("entra-start.test", {
        provider = "entra",
        scopes = { "openid", "offline_access", "api://qa/kyorux.read" },
      }), { "/anything/app" })
      route_with("entra-start.test", web("entra-start.test"), { "/callback" })
      route_with("mixed.test", web("mixed.test", {
        auth_methods = { "bearer", "session", "authorization_code" },
        audiences = { "api" },
      }))
      route_with("anon.test", web("anon.test", { anonymous = anonymous.id }))
      route_with("public.test", web("public.test", { client_id = "spa", client_secret = ngx.null,
                                                      client_auth_method = "none" }))
      route_with("revoke.test", web("revoke.test", { revoke_tokens_on_logout = true }))
      -- A provider that uses different logout parameters and only revokes refresh tokens.
      local cognito_discovery = ISS .. "/.well-known/openid-configuration?cognito=1"
      route_with("cognito-logout.test", web("cognito-logout.test", {
        discovery_url = cognito_discovery,
        end_session_endpoint = "https://auth.example.test/logout?source=oidc",
        revocation_endpoint = ISS .. "/revoke?cognito=1&configured=1",
        logout_redirect_param = "logout_uri",
        logout_client_id_param = "app_id",
        logout_id_token_hint = false,
        revoke_tokens_on_logout = true,
        revoke_token_types = { "refresh_token" },
      }))
      route_with("cognito-preset.test", web("cognito-preset.test", {
        provider = "cognito",
        discovery_url = cognito_discovery,
        revoke_tokens_on_logout = true,
      }))
      -- a discovery document without logout and revocation URLs
      route_with("cognito-bare.test", web("cognito-bare.test", {
        provider = "cognito",
        discovery_url = cognito_discovery .. "&bare=1",
        revoke_tokens_on_logout = true,
      }))
      -- and no /oauth2/authorize to derive the managed login domain from
      route_with("cognito-nologout.test", web("cognito-nologout.test", {
        provider = "cognito",
        discovery_url = cognito_discovery .. "&bare=1&plain_authorize=1",
      }))
      route_with("cognito-both.test", web("cognito-both.test", {
        discovery_url = cognito_discovery,
        revoke_tokens_on_logout = true,
      }))
      route_with("noforward.test", web("noforward.test", { forward_access_token = ngx.null }))
      -- one session shared by two routes on a host with different scopes
      route_with("scopes.test", web("scopes.test"), { "/anything/a", "/callback" })
      route_with("scopes.test", web("scopes.test", { scopes = { "openid", "orders:write" },
                                                     required_scopes = { "orders:write" } }), { "/anything/b" })
      -- the same, authorizing on the session's scopes without forwarding a token
      route_with("scopes.test", web("scopes.test", { scopes = { "openid", "orders:write" },
                                                     required_scopes = { "orders:write" },
                                                     forward_access_token = ngx.null }), { "/anything/c" })
      -- and a route of that session that never refreshes
      route_with("scopes.test", web("scopes.test", { scopes = { "openid", "orders:write" },
                                                     required_scopes = { "orders:write" },
                                                     forward_access_token = ngx.null,
                                                     refresh_tokens = false }), { "/anything/d" })
      -- its own discovery document (cache entry), which announces RFC 9207
      route_with("iss.test", web("iss.test", { discovery_url = ISS .. "/.well-known/openid-configuration?iss" }))
      -- two instances (clients) sharing the cookie name and secret on one host
      route_with("multi.test", web("multi.test"), { "/anything/a", "/callback", "/anything/logout" })
      route_with("multi.test", web("multi.test", {
        client_id = "spa", client_secret = ngx.null, client_auth_method = "none",
        redirect_uri = "http://multi.test/callback-b",
      }), { "/anything/b", "/callback-b" })
      -- #229: a logout route whose secret or Redis database differs from
      -- the routes that log in
      route_with("split.test", web("split.test"), { "/anything/app", "/callback" })
      route_with("split.test", web("split.test", { session_secret = string.rep("x", 32) }),
                 { "/anything/logout" })
      route_with("split-redis.test", web("split-redis.test", {
        session_storage = "redis",
        redis = { host = helpers.redis_host, port = helpers.redis_port },
      }), { "/anything/app", "/callback" })
      route_with("split-redis.test", web("split-redis.test", {
        session_storage = "redis",
        redis = { host = helpers.redis_host, port = helpers.redis_port, database = 1 },
      }), { "/anything/logout" })
      route_with("redis.test", web("redis.test", {
        session_storage = "redis",
        redis = { host = helpers.redis_host, port = helpers.redis_port },
      }))
      -- another origin allowed to post to the logout path
      route_with("allowed.test", web("allowed.test", { logout_allowed_origins = { "https://app.example.test" } }))
      -- the public host of a gateway behind a load balancer that terminates TLS
      route_with("app.example.test", web("app.example.test"))
      route_with("redis-short.test", web("redis-short.test", {
        session_storage = "redis", session_absolute_timeout = 60,
        redis = { host = helpers.redis_host, port = helpers.redis_port },
      }))
      -- a configuration warning on its first request (pkce off)
      route_with("nopkce.test", web("nopkce.test", { pkce = false }))
      -- one session shared by routes with different timeouts and refresh settings
      route_with("long.test", web("long.test", { session_absolute_timeout = 3600 }))
      route_with("short.test", web("short.test", { session_absolute_timeout = 60 }))
      route_with("norefresh.test", web("norefresh.test", { refresh_tokens = false, forward_access_token = ngx.null }))
      route_with("norefresh-fwd.test", web("norefresh-fwd.test", { refresh_tokens = false }))
      -- the shortest idle timeout: a touch after 30 s
      route_with("touch.test", web("touch.test", { session_idle_timeout = 60 }))
      -- shares login.test's session: same issuer, client and policy
      route_with("sibling.test", web("sibling.test", { forward_access_token = ngx.null }))
      route_with("unresolved.test", web("unresolved.test", {
        session_secret = "{vault://env/kyorux-oidc-spec-missing-secret}",
      }))

      assert(helpers.start_kong({
        database = strategy,
        nginx_conf = "spec/fixtures/custom_nginx.template",
        plugins = "bundled",
        declarative_config = strategy == "off" and helpers.make_yaml_file() or nil,
        nginx_worker_processes = 2,
        nginx_http_lua_shared_dict = "kyorux_oidc_state 2m",
        -- X-Forwarded-* from the spec client is trusted (logout origin check)
        trusted_ips = "0.0.0.0/0,::/0",
      }, nil, nil, { http_mock = { state = [[
        server {
          listen 127.0.0.1:]] .. state_port .. [[;
          location /fill {
            content_by_lua_block {
              local dict = ngx.shared.kyorux_oidc_state
              -- Match the slab used by logout records (72-byte key and boolean value).
              dict:flush_expired()
              local i = 0
              local ok, err
              repeat
                i = i + 1
                ok, err = dict:safe_set(string.format("fill|%067d", i), true, 60)
              until not ok
              ngx.print(err)
            }
          }
          location /clear {
            content_by_lua_block {
              local dict = ngx.shared.kyorux_oidc_state
              for _, key in ipairs(dict:get_keys(0)) do
                if key:sub(1, 5) == "fill|" then
                  dict:delete(key)
                end
              end
              ngx.say("ok")
            }
          }
        }
      ]] } }))
    end)

    lazy_teardown(function()
      helpers.stop_kong()
      provider.stop()
    end)

    before_each(function()
      proxy_client = helpers.proxy_client()
      provider.set({ token_status = ngx.null, refresh_status = ngx.null, token_sleep = ngx.null,
                     token_big = ngx.null, token_big_headers = ngx.null, iss_supported = ngx.null, down = ngx.null,
                     refresh_scope = ngx.null, refresh_token = "rt-1" })
    end)

    after_each(function()
      if proxy_client then proxy_client:close() end
    end)

    local function proxy(method, host, path, headers)
      headers = headers or {}
      headers.Host = host
      -- the spec client requires a body for POST
      return assert(proxy_client:send { method = method, path = path, headers = headers,
                                        body = method == "POST" and "" or nil })
    end

    local function id_token(nonce, extra, key)
      local now = ngx.time()
      local c = { iss = ISS, sub = "user-1", aud = "web", azp = "web", nonce = nonce,
                  iat = now, exp = now + 300 }
      for k, v in pairs(extra or {}) do
        if v == false then c[k] = nil else c[k] = v end
      end
      return tokens.sign(key or rsa, c)
    end

    -- Starts a login and returns the jar with the pending-login cookie and
    -- the authorization request's parameters.
    local function start(host, path, jar, authorization_path)
      jar = jar or {}
      local res = proxy("GET", host, path or "/anything/app?x=1", { Cookie = cookie_header(jar) })
      assert.res_status(302, res)
      store_cookies(jar, res)
      local location = res.headers["Location"]
      assert.matches("^" .. (ISS .. (authorization_path or "/authorize") .. "?"):gsub("%p", "%%%0"), location)
      local args = ngx.decode_args(location:match("%?(.*)$"))
      return jar, args
    end

    -- Completes a login. `response` overrides the token response fields.
    local function login(host, opts)
      opts = opts or {}
      local jar, args = start(host, opts.path, opts.jar, opts.authorization_path)
      local response = {
        access_token = opts.access_token or "at-1",
        token_type = "Bearer",
        expires_in = opts.expires_in or 300,
        refresh_token = "rt-1",
        id_token = id_token(args.nonce, opts.claims, opts.key),
        scope = "openid",
      }
      for k, v in pairs(opts.response or {}) do
        if v == false then response[k] = nil else response[k] = v end
      end
      provider.set({ challenge = args.code_challenge, token_response = cjson.encode(response) })
      local callback = (opts.callback or "/callback") .. "?code=code&state=" .. ngx.escape_uri(args.state)
      local res = proxy("GET", host, callback, { Cookie = cookie_header(jar), Authorization = opts.authorization })
      local pre_login = copy(jar)
      if opts.expect then
        assert.res_status(opts.expect, res)
        return jar, callback, pre_login
      end
      assert.res_status(302, res)
      assert.equal(opts.path or "/anything/app?x=1", res.headers["Location"])
      store_cookies(jar, res)
      return jar, callback, pre_login, response.id_token
    end

    local function refreshed(at)
      return cjson.encode({ access_token = at, token_type = "Bearer", expires_in = 300,
                            refresh_token = "rt-2" })
    end

    local function upstream(res)
      return cjson.decode(assert.res_status(200, res)).headers
    end

    describe("login", function()
      it("limits verified logins per subject without limiting other subjects", function()
        local claims = { sub = "limited-user" }
        login("limited.test", { claims = claims })
        login("limited.test", { claims = claims })
        login("limited.test", { claims = claims, expect = 429 })
        login("limited.test", { claims = { sub = "other-user" } })
      end)

      it("sends state, nonce and an S256 challenge, then creates the session", function()
        local _, args = start("login.test")
        assert.equal("code", args.response_type)
        assert.equal("web", args.client_id)
        assert.equal("S256", args.code_challenge_method)
        assert.equal(43, #args.state)  -- 32 random bytes
        assert.truthy(args.nonce)

        local jar = login("login.test")
        local h = upstream(proxy("GET", "login.test", "/anything/app", { Cookie = cookie_header(jar) }))
        assert.equal("user-1", h["x-user"])
        assert.equal("at-1", h["x-access-token"])
        assert.is_nil(h["cookie"])
      end)

      it("forwards only the session's tokens in configured headers", function()
        local jar, _, _, id = login("forwarded-headers.test")
        local h = upstream(proxy("GET", "forwarded-headers.test", "/anything/app", {
          Cookie = cookie_header(jar),
          ["X-Access-Token"] = "client",
          ["X_Access_Token"] = "client",
          ["x-Access_ToKeN"] = "client",
          ["X-Id-Token"] = "client",
          ["X_Id_Token"] = "client",
          ["x-Id_ToKeN"] = "client",
          ["X_User"] = "client",
        }))
        assert.equal("at-1", h["x-access-token"])
        assert.equal(id, h["x-id-token"])
        assert.equal("user-1", h["x-user"])
        assert.is_nil(h["x_access_token"])
        assert.is_nil(h["x-access_token"])
        assert.is_nil(h["x_id_token"])
        assert.is_nil(h["x-id_token"])
        assert.is_nil(h["x_user"])
      end)

      it("verifies ID tokens signed with any allowed algorithm (ES256)", function()
        local jar = login("login.test", { key = ec })
        assert.res_status(200, proxy("GET", "login.test", "/anything/app", { Cookie = cookie_header(jar) }))
      end)

      it("sends the client_id of a public client in the token request", function()
        login("public.test", { claims = { aud = "spa", azp = "spa" } })
        local body = ngx.decode_args(provider.last_token_body())
        assert.equal("spa", body.client_id)
        assert.is_nil(body.client_secret)
      end)

      it("accepts expires_in as a string", function()
        local jar = login("login.test", { response = { expires_in = "300" } })
        assert.res_status(200, proxy("GET", "login.test", "/anything/app", { Cookie = cookie_header(jar) }))
      end)

      it("returns to / after login when the original URL is overlong", function()
        local long = "/anything/" .. string.rep("a", 2000)
        local jar, args = start("login.test", long)
        -- the pending-login cookie stays small
        for _, v in pairs(jar) do assert.is_true(#v < 2000) end
        provider.set({ challenge = args.code_challenge, token_response = cjson.encode({
          access_token = "at-1", token_type = "Bearer", expires_in = 300, id_token = id_token(args.nonce) }) })
        local res = proxy("GET", "login.test", "/callback?code=code&state=" .. ngx.escape_uri(args.state),
                          { Cookie = cookie_header(jar) })
        assert.res_status(302, res)
        assert.equal("/", res.headers["Location"])
      end)

      it("lets logins started one after another in parallel tabs complete", function()
        local jar = {}
        local _, first = start("login.test", "/anything/one", jar)
        local _, second = start("login.test", "/anything/two", jar)
        for _, case in ipairs({ { first, "/anything/one" }, { second, "/anything/two" } }) do
          local args = case[1]
          provider.set({ challenge = args.code_challenge, token_response = cjson.encode({
            access_token = "at-1", token_type = "Bearer", expires_in = 300, id_token = id_token(args.nonce) }) })
          local res = proxy("GET", "login.test", "/callback?code=code&state=" .. ngx.escape_uri(args.state),
                            { Cookie = cookie_header(jar) })
          assert.res_status(302, res)
          assert.equal(case[2], res.headers["Location"])
          store_cookies(jar, res)
        end
      end)

      it("lets two instances' logins in parallel tabs complete", function()
        local jar = {}
        local _, a = start("multi.test", "/anything/a", jar)
        local _, b = start("multi.test", "/anything/b", jar)
        for _, case in ipairs({ { a, "/callback", "web", "/anything/a" }, { b, "/callback-b", "spa", "/anything/b" } }) do
          local args = case[1]
          provider.set({ challenge = args.code_challenge, token_response = cjson.encode({
            access_token = "at-1", token_type = "Bearer", expires_in = 300,
            id_token = id_token(args.nonce, { aud = case[3], azp = case[3] }) }) })
          local res = proxy("GET", "multi.test", case[2] .. "?code=code&state=" .. ngx.escape_uri(args.state),
                            { Cookie = cookie_header(jar) })
          assert.res_status(302, res)
          assert.equal(case[4], res.headers["Location"])
          store_cookies(jar, res)
        end
      end)

      it("starts a login only for navigations", function()
        assert.res_status(401, proxy("GET", "login.test", "/anything/app", { ["Sec-Fetch-Mode"] = "cors" }))
        assert.res_status(302, proxy("GET", "login.test", "/anything/app", { ["Sec-Fetch-Mode"] = "navigate" }))
      end)

      it("answers 401 instead of redirecting gRPC requests", function()
        local res = proxy("GET", "login.test", "/anything/app", { ["Content-Type"] = "application/grpc" })
        assert.res_status(401, res)
      end)

      it("refuses to work with a session secret that did not resolve", function()
        assert.res_status(500, proxy("GET", "unresolved.test", "/anything/app"))
      end)
    end)

    describe("callback", function()
      for name, case in pairs({
        ["a nonce mismatch"] = { claims = { nonce = "other" } },
        ["another audience"] = { claims = { aud = "other", azp = false } },
        ["several audiences without azp"] = { claims = { aud = { "web", "api" }, azp = false } },
        ["an expired ID token"] = { claims = { exp = ngx.time() - 600 } },
        ["a missing sub"] = { claims = { sub = false } },
        ["no ID token"] = { response = { id_token = false } },
        ["no access token"] = { response = { access_token = false } },
        ["an invalid scope type"] = { response = { scope = 5 } },
      }) do
        it("rejects a login with " .. name, function()
          local jar = login("login.test", { claims = case.claims, response = case.response, expect = 401 })
          -- no session was created: back to the provider
          assert.res_status(302, proxy("GET", "login.test", "/anything/app", { Cookie = cookie_header(jar) }))
        end)
      end

      it("rejects a replayed callback, also with a copy of the pre-login cookie", function()
        local _, callback, pre_login = login("login.test")
        local res = proxy("GET", "login.test", callback, { Cookie = cookie_header(pre_login) })
        assert.res_status(401, res)
        -- a replay never rewrites the pending logins of other tabs
        local set = res.headers["Set-Cookie"]
        if type(set) == "table" then set = table.concat(set, "\n") end
        assert.is_nil(set and set:find("_login=", 1, true))
      end)

      it("keeps code and state out of the configuration warnings on a cold worker", function()
        for _ = 1, 4 do  -- reach every worker's first request on this route
          assert.res_status(401, proxy("GET", "nopkce.test", "/callback?code=SECRETCODE12345&state=x"))
        end
        ngx.sleep(0.5)
        local f = assert(io.open(helpers.test_conf.prefix .. "/logs/error.log"))
        local seen = 0
        for line in f:lines() do
          if line:find("pkce is off", 1, true) then
            seen = seen + 1
            assert.is_nil(line:find("SECRETCODE12345", 1, true), line)
          end
        end
        f:close()
        assert.is_true(seen > 0)
      end)

      it("rejects a forged state, a provider error and repeated parameters", function()
        local jar, args = start("login.test")
        assert.res_status(401, proxy("GET", "login.test", "/callback?code=code&state=forged",
                                     { Cookie = cookie_header(jar) }))
        assert.res_status(400, proxy("GET", "login.test", "/callback?code=code&state=a&state=b",
                                     { Cookie = cookie_header(jar) }))
        assert.res_status(401, proxy("GET", "login.test", "/callback?error=access_denied&state="
                                     .. ngx.escape_uri(args.state), { Cookie = cookie_header(jar) }))
      end)

      it("checks the iss parameter (RFC 9207)", function()
        local jar, args = start("login.test")
        assert.res_status(401, proxy("GET", "login.test", "/callback?code=code&iss=https%3A%2F%2Fevil.test&state="
                                     .. ngx.escape_uri(args.state), { Cookie = cookie_header(jar) }))
        provider.set({ iss_supported = 1 })
        jar, args = start("iss.test")
        assert.res_status(401, proxy("GET", "iss.test", "/callback?code=code&state="
                                     .. ngx.escape_uri(args.state), { Cookie = cookie_header(jar) }))
      end)

      it("never reaches the upstream or the anonymous consumer", function()
        -- a failed callback on a route with anonymous
        local res = proxy("GET", "anon.test", "/callback?code=code&state=forged")
        assert.res_status(401, res)
        -- a valid bearer token on the callback path of a mixed route
        local t = tokens.sign(rsa, tokens.claims(ISS))
        local jar = login("mixed.test", { authorization = "Bearer " .. t })
        assert.truthy(session_cookie(jar))
      end)

      it("answers 503, not 401 or anonymous, when the token endpoint is down", function()
        provider.set({ token_status = 503 })
        login("anon.test", { expect = 503 })
      end)

      it("keeps the pending login when the callback's iss is another issuer's", function()
        local jar, args = start("login.test")
        local res = proxy("GET", "login.test", "/callback?code=code&iss=" .. ngx.escape_uri("https://other.test")
                                               .. "&state=" .. ngx.escape_uri(args.state),
                          { Cookie = cookie_header(jar) })
        assert.res_status(401, res)
        provider.set({ challenge = args.code_challenge, token_response = cjson.encode({
          access_token = "at-1", token_type = "Bearer", expires_in = 300, id_token = id_token(args.nonce) }) })
        assert.res_status(302, proxy("GET", "login.test", "/callback?code=code&state=" .. ngx.escape_uri(args.state),
                                     { Cookie = cookie_header(jar) }))
      end)

      it("records nothing for a callback that fails before the token request", function()
        local jar, args = start("login.test")
        local before = provider.count("token")
        for _, query in ipairs({ "error=access_denied&state=", "state=" }) do
          local res = proxy("GET", "login.test", "/callback?" .. query .. ngx.escape_uri(args.state),
                            { Cookie = cookie_header(jar) })
          assert.res_status(401, res)
          -- the pending-login cookie is left as it is
          assert.is_nil(res.headers["Set-Cookie"])
        end
        assert.equal(before, provider.count("token"))
        -- the state was not used up: the real answer still completes the login
        provider.set({ challenge = args.code_challenge, token_response = cjson.encode({
          access_token = "at-1", token_type = "Bearer", expires_in = 300, id_token = id_token(args.nonce) }) })
        assert.res_status(302, proxy("GET", "login.test", "/callback?code=code&state=" .. ngx.escape_uri(args.state),
                                     { Cookie = cookie_header(jar) }))
      end)

      it("answers 503 when the provider's response headers are over the cap", function()
        provider.set({ token_big_headers = true })
        login("login.test", { expect = 503 })
      end)

      it("never completes a pending login from a route without PKCE on one with it", function()
        local function pending(jar)
          for k, v in pairs(jar) do
            if k:match("_login$") then return k, v end
          end
        end
        local weak, args = start("nopkce.test")
        local _, value = pending(weak)
        local name = pending((start("login.test")))
        assert.truthy(value and name)
        provider.set({ challenge = ngx.null, token_response = cjson.encode({
          access_token = "at-1", token_type = "Bearer", expires_in = 300, id_token = id_token(args.nonce) }) })
        -- the pending login of the route without PKCE, under the strict route's cookie name
        local res = proxy("GET", "login.test", "/callback?code=code&state=" .. ngx.escape_uri(args.state),
                          { Cookie = name .. "=" .. value })
        assert.res_status(401, res)
      end)

      it("never buffers an oversized token response", function()
        provider.set({ token_big = 1 })
        login("login.test", { expect = 503 })
      end)

      it("keeps code and state out of the error log", function()
        local jar, args = start("login.test")
        provider.set({ token_status = 400 })
        local res = proxy("GET", "login.test", "/callback?code=secret-code-1234&state="
                          .. ngx.escape_uri(args.state), { Cookie = cookie_header(jar) })
        assert.res_status(401, res)
        ngx.sleep(0.5)
        local f = assert(io.open(helpers.test_conf.prefix .. "/logs/error.log"))
        local log = f:read("*a")
        f:close()
        for line in log:gmatch("[^\n]+") do
          if line:find("kyorux-oidc", 1, true) then
            assert.is_nil(line:find("secret-code-1234", 1, true), line)
            assert.is_nil(line:find(args.state, 1, true), line)
          end
        end
      end)
    end)

    describe("scopes", function()
      it("records the requested scopes when the provider omits scope", function()
        local jar = login("scopes.test", { path = "/anything/a", response = { scope = false } })
        assert.res_status(200, proxy("GET", "scopes.test", "/anything/a", { Cookie = cookie_header(jar) }))
        -- the session was granted openid only; /b requires orders:write
        assert.res_status(403, proxy("GET", "scopes.test", "/anything/b", { Cookie = cookie_header(jar) }))
      end)
    end)

    describe("refresh", function()
      it("refreshes an expired access token and writes the new cookie", function()
        local jar = login("login.test", { expires_in = 2 })
        provider.set({ refresh_response = refreshed("at-2") })
        ngx.sleep(2.1)
        local res = proxy("GET", "login.test", "/anything/app", { Cookie = cookie_header(jar) })
        assert.equal("at-2", upstream(res)["x-access-token"])
        assert.truthy(res.headers["Set-Cookie"])
      end)

      it("keeps the issuing Entra scopes across routes and token renewals", function()
        local host = "entra-refresh.test"
        local jar = login(host, { expires_in = 2 })
        provider.set({
          refresh_scope = "openid offline_access api://qa/kyorux.read",
          refresh_response = cjson.encode({ access_token = "entra-at-2", token_type = "Bearer", expires_in = 2 }),
        })
        ngx.sleep(2.1)
        local res = proxy("GET", host, "/anything/sibling", { Cookie = cookie_header(jar) })
        assert.equal("entra-at-2", upstream(res)["x-access-token"])
        store_cookies(jar, res)

        -- the provider rotates the refresh token
        provider.set({ refresh_response = cjson.encode({ access_token = "entra-at-3", token_type = "Bearer",
                                                        expires_in = 2, refresh_token = "rt-2" }) })
        ngx.sleep(2.1)
        res = proxy("GET", host, "/anything/app", { Cookie = cookie_header(jar) })
        assert.equal("entra-at-3", upstream(res)["x-access-token"])
        store_cookies(jar, res)

        -- the rotated grant still sends the issuing scopes, also from the sibling route
        provider.set({ refresh_token = "rt-2", refresh_response = refreshed("entra-at-4") })
        ngx.sleep(2.1)
        res = proxy("GET", host, "/anything/sibling", { Cookie = cookie_header(jar) })
        assert.equal("entra-at-4", upstream(res)["x-access-token"])
        assert.equal("openid offline_access api://qa/kyorux.read",
                     ngx.decode_args(provider.last_token_body()).scope)
      end)

      it("keeps the Entra scopes when the login completes on a route without the preset", function()
        local host = "entra-start.test"
        local jar = login(host, { expires_in = 2 })
        provider.set({
          refresh_scope = "openid offline_access api://qa/kyorux.read",
          refresh_response = refreshed("entra-start-2"),
        })
        ngx.sleep(2.1)
        local res = proxy("GET", host, "/anything/app", { Cookie = cookie_header(jar) })
        assert.equal("entra-start-2", upstream(res)["x-access-token"])
      end)

      it("sends no scope on refresh without the entra preset", function()
        local jar = login("login.test", { expires_in = 2 })
        provider.set({ refresh_response = refreshed("plain-2") })
        ngx.sleep(2.1)
        local res = proxy("GET", "login.test", "/anything/app", { Cookie = cookie_header(jar) })
        assert.equal("plain-2", upstream(res)["x-access-token"])
        assert.is_nil(ngx.decode_args(provider.last_token_body()).scope)
      end)

      -- A request whose refresh is held at the token endpoint (token_sleep)
      -- while the test logs out: returns the thread and its result once the
      -- provider has received the refresh.
      local function in_flight(host, cookie)
        local before = provider.count("token")
        local result = {}
        local thread = ngx.thread.spawn(function()
          local c = helpers.proxy_client()
          local r = assert(c:send { method = "GET", path = "/anything/app",
                                    headers = { Host = host, Cookie = cookie } })
          result.status = r.status
          result.body = r:read_body()
          c:close()
        end)
        helpers.wait_until(function() return provider.count("token") > before end, 5)
        return thread, result
      end

      it("ends a request whose refresh failed after a logout (#227)", function()
        local jar = login("noforward.test", { expires_in = 2 })
        ngx.sleep(2.1)
        provider.set({ refresh_status = 503, token_sleep = 2 })
        local cookie = cookie_header(jar)
        local thread, result = in_flight("noforward.test", cookie)
        assert.res_status(302, proxy("POST", "noforward.test", "/anything/logout", { Cookie = cookie }))
        assert.is_true(ngx.thread.wait(thread))
        -- not the earlier identity (200): the login was logged out meanwhile,
        -- so the navigation goes to the provider's login page
        assert.equal(302, result.status, result.body)
      end)

      it("revokes the tokens of a refresh that finds the login logged out (#227)", function()
        local jar = login("revoke.test", { expires_in = 2 })
        ngx.sleep(2.1)
        provider.set({ refresh_response = refreshed("at-late"), token_sleep = 2 })
        local counts = {}
        for _, t in ipairs({ "rt-1", "at-1", "rt-2", "at-late" }) do
          counts[t] = provider.count("revoked:" .. t)
        end
        local cookie = cookie_header(jar)
        local thread, result = in_flight("revoke.test", cookie)
        assert.res_status(302, proxy("POST", "revoke.test", "/anything/logout", { Cookie = cookie }))
        assert.is_true(ngx.thread.wait(thread))
        assert.equal(302, result.status, result.body)
        -- the logout revoked rt-1 and at-1; the refresh, rt-2 and at-late
        for _, t in ipairs({ "rt-1", "at-1", "rt-2", "at-late" }) do
          assert.equal(1, provider.count("revoked:" .. t) - counts[t], t)
        end
      end)

      it("refreshes once for concurrent requests; every response keeps the new tokens", function()
        local jar = login("login.test", { expires_in = 2 })
        provider.set({ refresh_response = refreshed("at-3"), token_sleep = 0.5 })
        ngx.sleep(2.1)
        local before = provider.count("token_refresh")
        local cookie = cookie_header(jar)
        local results, threads = {}, {}
        for i = 1, 4 do
          threads[i] = ngx.thread.spawn(function()
            local c = helpers.proxy_client()
            local r = assert(c:send { method = "GET", path = "/anything/app",
                                      headers = { Host = "login.test", Cookie = cookie } })
            results[i] = { status = r.status, body = r:read_body(), set_cookie = r.headers["Set-Cookie"] }
            c:close()
          end)
        end
        for i = 1, 4 do ngx.thread.wait(threads[i]) end
        for i = 1, 4 do
          assert.equal(200, results[i].status, results[i].body)
          assert.equal("at-3", cjson.decode(results[i].body).headers["x-access-token"])
          assert.truthy(results[i].set_cookie)
        end
        assert.equal(1, provider.count("token_refresh") - before)
        -- each answer carries the new tokens in its grant cookie: whichever
        -- reaches the browser last, it holds them
        for i = 1, 4 do
          local copy = {}
          for k, v in pairs(jar) do copy[k] = v end
          store_cookies(copy, { headers = { ["Set-Cookie"] = results[i].set_cookie } })
          local h = upstream(proxy("GET", "login.test", "/anything/app", { Cookie = cookie_header(copy) }))
          assert.equal("at-3", h["x-access-token"])
        end
        assert.equal(1, provider.count("token_refresh") - before)
      end)

      it("keeps the session when the provider throttles a refresh (429)", function()
        local jar = login("login.test", { expires_in = 2 })
        provider.set({ refresh_status = 429 })
        ngx.sleep(2.1)
        assert.res_status(503, proxy("GET", "login.test", "/anything/app", { Cookie = cookie_header(jar) }))
        -- not retried on every request: the failure is remembered for 5 s
        local before = provider.count("token_refresh")
        assert.res_status(503, proxy("GET", "login.test", "/anything/app", { Cookie = cookie_header(jar) }))
        assert.equal(0, provider.count("token_refresh") - before)
        provider.set({ refresh_status = ngx.null, refresh_response = refreshed("at-5") })
        ngx.sleep(5.1)
        assert.equal("at-5", upstream(proxy("GET", "login.test", "/anything/app",
                                            { Cookie = cookie_header(jar) }))["x-access-token"])
      end)

      it("refreshes again in the next cycle when the provider does not rotate refresh tokens", function()
        local jar = login("login.test", { expires_in = 2 })
        -- no refresh_token in the answer: the session keeps rt-1
        provider.set({ refresh_response = cjson.encode({ access_token = "at-c1", token_type = "Bearer",
                                                         expires_in = 2 }) })
        ngx.sleep(2.1)
        local res = proxy("GET", "login.test", "/anything/app", { Cookie = cookie_header(jar) })
        assert.equal("at-c1", upstream(res)["x-access-token"])
        store_cookies(jar, res)
        provider.set({ refresh_response = cjson.encode({ access_token = "at-c2", token_type = "Bearer",
                                                         expires_in = 300 }) })
        ngx.sleep(2.1)
        -- within the first refresh's 30 s marker: a new cycle still refreshes
        assert.equal("at-c2", upstream(proxy("GET", "login.test", "/anything/app",
                                             { Cookie = cookie_header(jar) }))["x-access-token"])
      end)

      it("calls a throttling provider once for concurrent requests", function()
        local jar = login("login.test", { expires_in = 2 })
        provider.set({ refresh_status = 429, token_sleep = 0.5 })
        ngx.sleep(2.1)
        local before = provider.count("token_refresh")
        local cookie = cookie_header(jar)
        local statuses, threads = {}, {}
        for i = 1, 4 do
          threads[i] = ngx.thread.spawn(function()
            local c = helpers.proxy_client()
            local r = assert(c:send { method = "GET", path = "/anything/app",
                                      headers = { Host = "login.test", Cookie = cookie } })
            r:read_body()
            statuses[i] = r.status
            c:close()
          end)
        end
        for i = 1, 4 do ngx.thread.wait(threads[i]) end
        assert.same({ 503, 503, 503, 503 }, statuses)
        assert.equal(1, provider.count("token_refresh") - before)
      end)

      it("never forwards an access token that is already expired", function()
        local jar = login("login.test", { expires_in = 2 })
        provider.set({ refresh_response = cjson.encode({ access_token = "at-dead", token_type = "Bearer",
                                                         expires_in = 0, refresh_token = "rt-2" }) })
        ngx.sleep(2.1)
        assert.res_status(503, proxy("GET", "login.test", "/anything/app", { Cookie = cookie_header(jar) }))
      end)

      it("rejects a refreshed ID token for another subject", function()
        local jar = login("login.test", { expires_in = 2 })
        provider.set({ refresh_response = cjson.encode({
          access_token = "at-6", token_type = "Bearer", expires_in = 300,
          id_token = id_token(nil, { sub = "someone-else" }) }) })
        ngx.sleep(2.1)
        local res = proxy("GET", "login.test", "/anything/app", { Cookie = cookie_header(jar) })
        assert.res_status(302, res)
        assert.matches("/authorize?", res.headers["Location"], nil, true)
      end)

      it("keeps the sessions of two instances sharing a cookie apart during refresh", function()
        local jar = login("multi.test", { path = "/anything/a", expires_in = 2 })
        login("multi.test", { path = "/anything/b", jar = jar, callback = "/callback-b", expires_in = 2,
                              claims = { aud = "spa", azp = "spa", sub = "user-2" } })
        provider.set({ refresh_response = refreshed("at-7"), token_sleep = 0.5 })
        ngx.sleep(2.1)
        local cookie = cookie_header(jar)
        local users, threads, set_cookies = {}, {}, {}
        for i, path in ipairs({ "/anything/a", "/anything/b", "/anything/a", "/anything/b" }) do
          threads[i] = ngx.thread.spawn(function()
            local c = helpers.proxy_client()
            local r = assert(c:send { method = "GET", path = path,
                                      headers = { Host = "multi.test", Cookie = cookie } })
            local body = r:read_body()
            users[i] = r.status == 200 and cjson.decode(body).headers["x-user"] or r.status
            set_cookies[i] = r.headers["Set-Cookie"]
            c:close()
          end)
        end
        for i = 1, 4 do ngx.thread.wait(threads[i]) end
        assert.same({ "user-1", "user-2", "user-1", "user-2" }, users)
        -- the browser keeps both refreshed sessions: no further refresh
        for i = 1, 4 do
          if set_cookies[i] then store_cookies(jar, { headers = { ["Set-Cookie"] = set_cookies[i] } }) end
        end
        local before = provider.count("token_refresh")
        assert.res_status(200, proxy("GET", "multi.test", "/anything/a", { Cookie = cookie_header(jar) }))
        assert.res_status(200, proxy("GET", "multi.test", "/anything/b", { Cookie = cookie_header(jar) }))
        assert.equal(0, provider.count("token_refresh") - before)
      end)

      it("ends the session when the provider rejects the refresh", function()
        local jar = login("login.test", { expires_in = 2 })
        provider.set({ refresh_status = 400 })
        ngx.sleep(2.1)
        local res = proxy("GET", "login.test", "/anything/app", { Cookie = cookie_header(jar) })
        assert.res_status(302, res)
        assert.matches("/authorize?", res.headers["Location"], nil, true)
      end)

      it("ends every copy of the login when the provider rejects the refresh", function()
        local jar = login("login.test", { expires_in = 2 })
        local copy = cookie_header(jar)
        -- a route sharing the session accepts the copy
        assert.equal("user-1", upstream(proxy("GET", "sibling.test", "/anything/app",
                                              { Cookie = copy }))["x-user"])
        provider.set({ refresh_status = 400 })
        ngx.sleep(2.1)
        assert.res_status(302, proxy("GET", "login.test", "/anything/app", { Cookie = copy }))
        local before = provider.count("token_refresh")
        local res = proxy("GET", "sibling.test", "/anything/app", { Cookie = copy })
        assert.res_status(302, res)
        assert.matches("/authorize?", res.headers["Location"], nil, true)
        -- refused by the logout record, without asking the provider again
        assert.equal(before, provider.count("token_refresh"))
      end)

      -- the token's own lifetime (12 s, refreshed 3 s early) must pass
      local slow_refresh = strategy == "off" and pending or it
      slow_refresh("forwards the access token until it expires on a route that never refreshes", function()
        local jar = login("norefresh-fwd.test", { expires_in = 12 })
        ngx.sleep(9.5)
        -- past the early refresh time, before the expiry: still forwarded
        local h = upstream(proxy("GET", "norefresh-fwd.test", "/anything/app", { Cookie = cookie_header(jar) }))
        assert.equal("at-1", h["x-access-token"])
        ngx.sleep(3)
        -- past the expiry: the session goes on without it
        h = upstream(proxy("GET", "norefresh-fwd.test", "/anything/app", { Cookie = cookie_header(jar) }))
        assert.is_nil(h["x-access-token"])
        assert.equal("user-1", h["x-user"])
      end)

      it("follows another route's refresh on a route that never refreshes", function()
        local jar = login("scopes.test", { path = "/anything/c", expires_in = 2,
                                           response = { scope = "openid orders:write" } })
        local first = cookie_header(jar)
        -- the route that never refreshes shares the session
        assert.res_status(200, proxy("GET", "scopes.test", "/anything/d", { Cookie = first }))
        provider.set({ refresh_response = cjson.encode({ access_token = "at-n1", token_type = "Bearer",
                                                         expires_in = 300, refresh_token = "rt-2",
                                                         scope = "openid" }) })
        ngx.sleep(2.1)
        local before = provider.count("token_refresh")
        -- the refreshing route narrows the grant
        local res = proxy("GET", "scopes.test", "/anything/c", { Cookie = first })
        assert.res_status(403, res)
        assert.equal(1, provider.count("token_refresh") - before)
        -- the older cookie on the route that never refreshes gets the same
        -- verdict, without another call to the provider
        assert.res_status(403, proxy("GET", "scopes.test", "/anything/d", { Cookie = first }))
        assert.equal(1, provider.count("token_refresh") - before)
      end)

      it("never authorizes with scopes a later refresh removed, also for an older cookie", function()
        local jar = login("scopes.test", { path = "/anything/c", expires_in = 2,
                                           response = { scope = "openid orders:write" } })
        local first = cookie_header(jar)
        assert.res_status(200, proxy("GET", "scopes.test", "/anything/c", { Cookie = first }))
        -- first refresh: the same grant, another short-lived token
        provider.set({ refresh_response = cjson.encode({ access_token = "at-s1", token_type = "Bearer",
                                                         expires_in = 2, refresh_token = "rt-2",
                                                         scope = "openid orders:write" }) })
        ngx.sleep(2.1)
        local res = proxy("GET", "scopes.test", "/anything/c", { Cookie = first })
        assert.res_status(200, res)
        store_cookies(jar, res)
        -- the second refresh narrows the grant
        provider.set({ refresh_token = "rt-2", refresh_response = cjson.encode({
          access_token = "at-s2", token_type = "Bearer", expires_in = 300, refresh_token = "rt-3",
          scope = "openid" }) })
        ngx.sleep(2.1)
        assert.res_status(403, proxy("GET", "scopes.test", "/anything/c", { Cookie = cookie_header(jar) }))
        -- the first cookie's refresh result is still shared, but was refreshed again since
        assert.res_status(403, proxy("GET", "scopes.test", "/anything/c", { Cookie = first }))
      end)

      -- the refresh results' 30 s (and, with Redis, the earlier grant record's) must pass
      local slow_late = strategy == "off" and pending or it

      slow_late("never gets older tokens back from a touch that reaches the browser late", function()
        local jar = login("touch.test", { expires_in = 45 })   -- refreshed after 35 s
        provider.set({ refresh_response = refreshed("at-13") })
        ngx.sleep(31)
        -- past the touch threshold, before the refresh time: this request
        -- touches the session
        local touch = proxy("GET", "touch.test", "/anything/app", { Cookie = cookie_header(jar) })
        assert.equal("at-1", upstream(touch)["x-access-token"])
        assert.truthy(touch.headers["Set-Cookie"])
        ngx.sleep(5)
        -- past the refresh time: another request refreshes
        local res = proxy("GET", "touch.test", "/anything/app", { Cookie = cookie_header(jar) })
        assert.equal("at-13", upstream(res)["x-access-token"])
        store_cookies(jar, res)
        -- the touch's answer reaches the browser last
        store_cookies(jar, touch)
        -- the provider rotates refresh tokens: rt-1 is no longer accepted
        provider.set({ refresh_token = "rt-2" })
        ngx.sleep(31)
        local count = provider.count("token_refresh")
        res = proxy("GET", "touch.test", "/anything/app", { Cookie = cookie_header(jar) })
        assert.equal("at-13", upstream(res)["x-access-token"])
        assert.equal(count, provider.count("token_refresh"))
      end)

      slow_late("extends the idle time also on a 503 answer during an outage", function()
        local jar = login("touch.test", { expires_in = 45 })   -- refreshed after 35 s
        provider.set({ refresh_status = 503 })
        ngx.sleep(36)
        -- past the touch threshold and the refresh time; the provider is down
        -- and the route forwards the access token: 503, and the session's
        -- idle time is extended all the same
        local res = proxy("GET", "touch.test", "/anything/app", { Cookie = cookie_header(jar) })
        assert.res_status(503, res)
        local touched
        local set = res.headers["Set-Cookie"]
        for _, c in ipairs(type(set) == "table" and set or { set }) do
          if c:match("^kyorux_oidc_%x+=") then touched = true end
        end
        assert.is_true(touched)
      end)

      slow_late("keeps the session when an older session cookie comes back after a refresh (Redis)", function()
        local jar = login("redis.test", { expires_in = 2 })
        local name
        for k in pairs(jar) do
          if k:match("^kyorux_oidc_%x+$") then name = k end
        end
        local before = jar[name]
        provider.set({ refresh_response = refreshed("at-11") })
        ngx.sleep(2.1)
        local res = proxy("GET", "redis.test", "/anything/app", { Cookie = cookie_header(jar) })
        assert.equal("at-11", upstream(res)["x-access-token"])
        store_cookies(jar, res)
        -- a touch keeps the session ID: its late answer gives this value back
        jar[name] = before
        provider.set({ refresh_token = "rt-2" })
        ngx.sleep(31)
        local count = provider.count("token_refresh")
        res = proxy("GET", "redis.test", "/anything/app", { Cookie = cookie_header(jar) })
        assert.equal("at-11", upstream(res)["x-access-token"])
        assert.equal(count, provider.count("token_refresh"))
      end)

      for _, host in ipairs({ "login.test", "redis.test" }) do
        slow_late("keeps the new tokens when the refreshing request's answer never arrives (" .. host .. ")", function()
          local jar = login(host, { expires_in = 2 })
          provider.set({ refresh_response = refreshed("at-12") })
          ngx.sleep(2.1)
          -- the request that refreshes: its answer is lost
          assert.equal("at-12", upstream(proxy("GET", host, "/anything/app",
                                               { Cookie = cookie_header(jar) }))["x-access-token"])
          -- another request with the older cookies finds the result, and keeps it
          local res = proxy("GET", host, "/anything/app", { Cookie = cookie_header(jar) })
          assert.equal("at-12", upstream(res)["x-access-token"])
          store_cookies(jar, res)
          provider.set({ refresh_token = "rt-2" })
          ngx.sleep(31)
          local count = provider.count("token_refresh")
          res = proxy("GET", host, "/anything/app", { Cookie = cookie_header(jar) })
          assert.equal("at-12", upstream(res)["x-access-token"])
          assert.equal(count, provider.count("token_refresh"))
        end)
      end

      it("keeps the login when a refresh answer is malformed", function()
        local jar = login("login.test", { expires_in = 2 })
        -- a 200 without an access token: a provider fault, not a rejection
        provider.set({ refresh_response = cjson.encode({ token_type = "Bearer", refresh_token = "rt-2" }) })
        ngx.sleep(2.1)
        assert.res_status(503, proxy("GET", "login.test", "/anything/app", { Cookie = cookie_header(jar) }))
        provider.set({ refresh_response = refreshed("at-5") })
        ngx.sleep(5.1)  -- past the failure backoff
        assert.equal("at-5", upstream(proxy("GET", "login.test", "/anything/app",
                                            { Cookie = cookie_header(jar) }))["x-access-token"])
      end)

      it("keeps the login when a refreshed ID token is not a usable token", function()
        local jar = login("login.test", { expires_in = 2 })
        provider.set({ refresh_response = cjson.encode({ access_token = "at-6", token_type = "Bearer",
                                                         expires_in = 300, refresh_token = "rt-2",
                                                         id_token = "not-a-jwt" }) })
        ngx.sleep(2.1)
        assert.res_status(503, proxy("GET", "login.test", "/anything/app", { Cookie = cookie_header(jar) }))
        provider.set({ refresh_response = refreshed("at-7") })
        ngx.sleep(5.1)  -- past the failure backoff
        assert.equal("at-7", upstream(proxy("GET", "login.test", "/anything/app",
                                            { Cookie = cookie_header(jar) }))["x-access-token"])
      end)

      it("answers 503 during an outage when the upstream needs the access token", function()
        local jar = login("login.test", { expires_in = 2 })
        provider.set({ refresh_status = 503 })
        ngx.sleep(2.1)
        assert.res_status(503, proxy("GET", "login.test", "/anything/app", { Cookie = cookie_header(jar) }))
        -- the session survives the outage
        provider.set({ refresh_status = ngx.null, refresh_response = refreshed("at-4") })
        ngx.sleep(5.1)  -- past the failure backoff
        assert.equal("at-4", upstream(proxy("GET", "login.test", "/anything/app",
                                            { Cookie = cookie_header(jar) }))["x-access-token"])
      end)

      it("keeps the session's identity during an outage when no access token is forwarded", function()
        local jar = login("noforward.test", { expires_in = 2 })
        provider.set({ refresh_status = 503 })
        ngx.sleep(2.1)
        assert.equal("user-1", upstream(proxy("GET", "noforward.test", "/anything/app",
                                              { Cookie = cookie_header(jar) }))["x-user"])
      end)
    end)

    describe("Redis storage", function()
      -- the test Redis, to look at the plugin's records: sessions are
      -- <cookie>:<key>, grants <cookie>_g:<key>, coordination kyorux_oidc:*
      local function redis_client()
        local red = require("resty.redis"):new()
        assert(red:connect(helpers.redis_host, helpers.redis_port))
        return red
      end
      local function keys(red, pattern)
        local found, cursor = {}, "0"
        repeat
          local res = assert(red:scan(cursor, "MATCH", pattern, "COUNT", 1000))
          cursor = res[1]
          for _, k in ipairs(res[2]) do found[#found + 1] = k end
        until cursor == "0"
        return found
      end
      local SESSIONS, GRANTS = "kyorux_oidc_????????:*", "kyorux_oidc_????????_g:*"

      it("logs in, refreshes once for concurrent requests, and deletes the session on logout", function()
        local red = redis_client()
        for _, k in ipairs(keys(red, GRANTS)) do red:del(k) end
        local jar = login("redis.test", { expires_in = 2 })
        provider.set({ refresh_response = refreshed("at-8"), token_sleep = 0.5 })
        ngx.sleep(2.1)
        local before = provider.count("token_refresh")
        local cookie = cookie_header(jar)
        local results, threads = {}, {}
        for i = 1, 4 do
          threads[i] = ngx.thread.spawn(function()
            local c = helpers.proxy_client()
            local r = assert(c:send { method = "GET", path = "/anything/app",
                                      headers = { Host = "redis.test", Cookie = cookie } })
            results[i] = { status = r.status, body = r:read_body(), set_cookie = r.headers["Set-Cookie"] }
            c:close()
          end)
        end
        for i = 1, 4 do ngx.thread.wait(threads[i]) end
        for i = 1, 4 do
          assert.equal(200, results[i].status, results[i].body)
          assert.equal("at-8", cjson.decode(results[i].body).headers["x-access-token"])
          -- each answer carries the new tokens in its grant cookie
          assert.truthy(results[i].set_cookie)
          store_cookies(jar, { headers = { ["Set-Cookie"] = results[i].set_cookie } })
        end
        assert.equal(1, provider.count("token_refresh") - before)
        -- all of them point at the one record the refresh wrote: the earlier
        -- grant (shortened to 30 s) and the new one, none per answer
        assert.equal(2, #keys(red, GRANTS))
        red:close()

        local current = cookie_header(jar)
        assert.res_status(302, proxy("POST", "redis.test", "/anything/logout", { Cookie = current }))
        -- the record is gone: the same cookie no longer opens a session
        local res = proxy("GET", "redis.test", "/anything/app", { Cookie = current })
        assert.res_status(302, res)
        assert.matches("/authorize?", res.headers["Location"], nil, true)
      end)

      it("ends every copy of the login's cookie on logout, also one from before a refresh", function()
        local jar = login("redis.test", { expires_in = 2 })
        local before_refresh = cookie_header(jar)
        provider.set({ refresh_response = refreshed("at-9") })
        ngx.sleep(2.1)
        local res = proxy("GET", "redis.test", "/anything/app", { Cookie = before_refresh })
        assert.equal("at-9", upstream(res)["x-access-token"])
        store_cookies(jar, res)
        assert.res_status(302, proxy("POST", "redis.test", "/anything/logout", { Cookie = cookie_header(jar) }))
        -- the record kept for requests with the old cookie no longer opens the login
        res = proxy("GET", "redis.test", "/anything/app", { Cookie = before_refresh })
        assert.res_status(302, res)
        assert.matches("/authorize?", res.headers["Location"], nil, true)
      end)

      it("redirects to provider logout and ends the session when Redis cannot record the logout", function()
        local jar = login("redis.test")
        local cookie = cookie_header(jar)
        local red = require("resty.redis"):new()
        assert(red:connect(helpers.redis_host, helpers.redis_port))
        local policy = red:config("get", "maxmemory-policy")[2]
        local maxmemory = red:config("get", "maxmemory")[2]
        -- Redis refuses every write (OOM), reads and deletes still work
        assert(red:config("set", "maxmemory-policy", "noeviction"))
        assert(red:config("set", "maxmemory", "1"))
        local ok, res = pcall(proxy, "POST", "redis.test", "/anything/logout", { Cookie = cookie })
        red:config("set", "maxmemory", maxmemory)
        red:config("set", "maxmemory-policy", policy)
        red:close()
        assert.is_true(ok, res)
        local body = cjson.decode(assert.res_status(302, res))
        assert.matches("^" .. (ISS .. "/logout?"):gsub("%p", "%%%0"), res.headers.Location)
        assert.equal("partial", res.headers["X-Kyorux-Logout-Status"])
        assert.matches("other copies of the session may remain valid", body.message, nil, true)
        store_cookies(jar, res)
        assert.is_nil(session_cookie(jar))
        assert.is_nil(cookie_header(jar))
        assert.res_status(302, proxy("GET", "redis.test", "/anything/app", { Cookie = cookie }))
      end)

      -- the previous record's 30 s must pass
      local slow_redis = strategy == "off" and pending or it
      slow_redis("ends the login everywhere on logout with a copy whose record is gone", function()
        local jar = login("redis.test", { expires_in = 2 })
        local old = cookie_header(jar)
        provider.set({ refresh_response = refreshed("at-10") })
        ngx.sleep(2.1)
        local res = proxy("GET", "redis.test", "/anything/app", { Cookie = old })
        assert.equal("at-10", upstream(res)["x-access-token"])
        store_cookies(jar, res)
        local current = cookie_header(jar)
        ngx.sleep(31)
        -- the old copy's grant record is gone (the session's is kept)
        assert.res_status(302, proxy("POST", "redis.test", "/anything/logout", { Cookie = old }))
        res = proxy("GET", "redis.test", "/anything/app", { Cookie = current })
        assert.res_status(302, res)
        assert.matches("/authorize?", res.headers["Location"], nil, true)
      end)

      it("ends the login on logout with a copy whose session record is gone", function()
        local jar = login("redis.test")
        local red = redis_client()
        -- the session records end before their cookies (the grants stay)
        for _, k in ipairs(keys(red, SESSIONS)) do red:del(k) end
        local revoked = #keys(red, "kyorux_oidc:revoked|*")
        local res = proxy("POST", "redis.test", "/anything/logout", { Cookie = cookie_header(jar) })
        assert.res_status(302, res)
        -- the login id cookie named the login, and its grant the ID token
        assert.matches("id_token_hint=", res.headers["Location"], nil, true)
        assert.equal(revoked + 1, #keys(red, "kyorux_oidc:revoked|*"))
        red:close()
      end)

      it("stores one logout record per login with a bounded lifetime", function()
        local red = redis_client()
        finally(function() red:close() end)
        local existing = {}
        for _, key in ipairs(keys(red, "kyorux_oidc:revoked|*")) do
          existing[key] = true
        end
        local jar = login("redis-short.test")
        local cookie = cookie_header(jar)
        assert.res_status(302, proxy("POST", "redis-short.test", "/anything/logout", { Cookie = cookie }))
        local recorded = keys(red, "kyorux_oidc:revoked|*")
        local record
        for _, key in ipairs(recorded) do
          if not existing[key] then
            assert.is_nil(record)
            record = key
          end
        end
        assert.truthy(record)
        local ttl = red:ttl(record)
        assert.is_true(ttl > 0 and ttl <= 65)
        assert.res_status(302, proxy("POST", "redis-short.test", "/anything/logout", { Cookie = cookie }))
        assert.equal(#recorded, #keys(red, "kyorux_oidc:revoked|*"))
        assert.is_true(red:ttl(record) <= ttl + 1)
      end)

      it("deletes the earlier grant on a new login, also when its session record is gone", function()
        local red = redis_client()
        for _, k in ipairs(keys(red, GRANTS)) do red:del(k) end
        local jar = login("redis.test")
        local first = keys(red, GRANTS)
        assert.equal(1, #first)
        for _, k in ipairs(keys(red, SESSIONS)) do red:del(k) end
        -- the same browser logs in again
        login("redis.test", { jar = jar })
        local now = keys(red, GRANTS)
        assert.equal(1, #now)
        assert.not_equal(first[1], now[1])
        red:close()
      end)

      it("keeps a grant record alive while it is used, never one a refresh replaced", function()
        local red = redis_client()
        for _, k in ipairs(keys(red, GRANTS)) do red:del(k) end
        local jar = login("redis.test")
        local grant = keys(red, GRANTS)[1]
        assert.truthy(grant)
        -- far from its end: a read leaves it alone (no write per request)
        local ttl = red:ttl(grant)
        assert.is_true(ttl > 1800)
        assert.res_status(200, proxy("GET", "redis.test", "/anything/app", { Cookie = cookie_header(jar) }))
        assert.is_true(red:ttl(grant) <= ttl)
        -- less than half its time left: a read brings it back
        assert(red:expire(grant, 100))
        assert.res_status(200, proxy("GET", "redis.test", "/anything/app", { Cookie = cookie_header(jar) }))
        assert.is_true(red:ttl(grant) > 1800)
        -- Even in its last 30 seconds an active grant is renewed.
        assert(red:expire(grant, 20))
        assert.res_status(200, proxy("GET", "redis.test", "/anything/app", { Cookie = cookie_header(jar) }))
        assert.is_true(red:ttl(grant) > 1800)
        -- The shortening script marks real predecessors separately.
        assert(red:set("kyorux_oidc:retired:" .. grant, "1", "EX", 31))
        assert(red:expire(grant, 20))
        assert.res_status(200, proxy("GET", "redis.test", "/anything/app", { Cookie = cookie_header(jar) }))
        assert.is_true(red:ttl(grant) <= 20)
        red:close()
      end)

      it("retains the issuing route's grant lifetime on a short-route refresh", function()
        local red = redis_client()
        for _, k in ipairs(keys(red, GRANTS)) do red:del(k) end
        local jar = login("redis.test", { expires_in = 2 })
        provider.set({ refresh_response = refreshed("at-shared") })
        ngx.sleep(2.1)
        local res = proxy("GET", "redis-short.test", "/anything/app", { Cookie = cookie_header(jar) })
        assert.equal("at-shared", upstream(res)["x-access-token"])
        store_cookies(jar, res)
        local current = false
        for _, k in ipairs(keys(red, GRANTS)) do
          if red:ttl(k) > 60 then current = true end
        end
        assert.is_true(current)
        red:close()
      end)

      it("still reads sessions when Redis refuses writes", function()
        local red = redis_client()
        for _, k in ipairs(keys(red, GRANTS)) do red:del(k) end
        local jar = login("redis.test")
        local grant = keys(red, GRANTS)[1]
        -- a read would extend this record
        assert(red:expire(grant, 100))
        -- every write command fails (NOREPLICAS: no replica to write to),
        -- like a replica or a failed snapshot would; reads still work
        assert(red:config("set", "min-replicas-to-write", "1"))
        local ok, res = pcall(proxy, "GET", "redis.test", "/anything/app", { Cookie = cookie_header(jar) })
        red:config("set", "min-replicas-to-write", "0")
        assert.is_true(ok, res)
        -- the read works; only the extension, a best-effort write, failed
        assert.equal("user-1", upstream(res)["x-user"])
        assert.is_true(red:ttl(grant) <= 100)
        red:close()
      end)

      it("starts a login without writing to Redis", function()
        local jar = start("redis.test")
        assert.truthy(login_cookie(jar))
        assert.is_nil(session_cookie(jar))
      end)
    end)

    describe("logout", function()
      it("completes a new login and clears browser cookies when logout records cannot be written", function()
        local jar = {}
        local _, first = start("login.test", "/anything/one", jar)
        local _, second = start("login.test", "/anything/two", jar)
        local client = helpers.http_client("127.0.0.1", state_port)
        finally(function()
          assert.res_status(200, client:get("/clear"))
          client:close()
        end)
        helpers.clean_logfile()
        assert.equal("no memory", assert.res_status(200, client:get("/fill")))
        for i, args in ipairs({ first, second }) do
          provider.set({ challenge = args.code_challenge, token_response = cjson.encode({
            access_token = "at-" .. i, token_type = "Bearer", expires_in = 300, id_token = id_token(args.nonce) }) })
          local res = proxy("GET", "login.test", "/callback?code=code&state=" .. ngx.escape_uri(args.state),
                            { Cookie = cookie_header(jar) })
          assert.res_status(302, res)
          store_cookies(jar, res)
        end
        assert.equal("at-2", upstream(proxy("GET", "login.test", "/anything/app",
                                            { Cookie = cookie_header(jar) }))["x-access-token"])
        assert.logfile().has.line("cannot record the end of the previous login: no memory", true)
        local res = proxy("POST", "login.test", "/anything/logout", { Cookie = cookie_header(jar) })
        local body = cjson.decode(assert.res_status(302, res))
        assert.matches("^" .. (ISS .. "/logout?"):gsub("%p", "%%%0"), res.headers.Location)
        assert.equal("partial", res.headers["X-Kyorux-Logout-Status"])
        assert.matches("other copies of the session may remain valid", body.message, nil, true)
        assert.logfile().has.line("cannot record the logout: no memory", true)
        store_cookies(jar, res)
        assert.is_nil(cookie_header(jar))
        assert.res_status(302, proxy("GET", "login.test", "/anything/app", { Cookie = cookie_header(jar) }))

        -- Rejected refreshes still clear the local session while the state store is full.
        jar = login("login.test", { expires_in = 2 })
        provider.set({ refresh_status = 400 })
        ngx.sleep(2.1)
        res = proxy("GET", "login.test", "/anything/app", { Cookie = cookie_header(jar) })
        assert.res_status(302, res)
        store_cookies(jar, res)
        assert.is_nil(session_cookie(jar))
        assert.logfile().has.line("cannot record the end of the rejected login: no memory", true)
      end)

      it("reports partial logout without a provider logout endpoint", function()
        local jar = login("cognito-nologout.test")
        local client = helpers.http_client("127.0.0.1", state_port)
        finally(function()
          assert.res_status(200, client:get("/clear"))
          client:close()
        end)
        assert.equal("no memory", assert.res_status(200, client:get("/fill")))
        local res = proxy("POST", "cognito-nologout.test", "/anything/logout", {
          Cookie = cookie_header(jar),
        })
        local body = cjson.decode(assert.res_status(503, res))
        assert.is_nil(res.headers.Location)
        assert.equal("partial", res.headers["X-Kyorux-Logout-Status"])
        assert.matches("other copies of the session may remain valid", body.message, nil, true)
        store_cookies(jar, res)
        assert.is_nil(cookie_header(jar))
      end)

      it("ends only this instance's session in a shared cookie", function()
        local jar = login("multi.test", { path = "/anything/a" })
        login("multi.test", { path = "/anything/b", jar = jar, callback = "/callback-b",
                              claims = { aud = "spa", azp = "spa", sub = "user-2" } })
        local res = proxy("POST", "multi.test", "/anything/logout", { Cookie = cookie_header(jar) })
        assert.res_status(302, res)
        store_cookies(jar, res)
        assert.equal("user-2", upstream(proxy("GET", "multi.test", "/anything/b",
                                              { Cookie = cookie_header(jar) }))["x-user"])
        assert.res_status(302, proxy("GET", "multi.test", "/anything/a", { Cookie = cookie_header(jar) }))
      end)

      it("is handled by the plugin even with a bearer token, and ends the session", function()
        local jar = login("mixed.test")
        local t = tokens.sign(rsa, tokens.claims(ISS))
        local res = proxy("POST", "mixed.test", "/anything/logout", { Cookie = cookie_header(jar),
                                                             Authorization = "Bearer " .. t })
        assert.res_status(302, res)
        assert.is_nil(res.headers["X-Kyorux-Logout-Status"])
        local location = res.headers["Location"]
        assert.matches("^" .. (ISS .. "/logout?"):gsub("%p", "%%%0"), location)
        assert.matches("id_token_hint=", location, nil, true)
        assert.matches("post_logout_redirect_uri=", location, nil, true)
        store_cookies(jar, res)
        assert.is_nil(session_cookie(jar))
      end)

      it("revokes the tokens when configured", function()
        local jar = login("revoke.test")
        local before = provider.count("revoke")
        assert.res_status(302, proxy("POST", "revoke.test", "/anything/logout", { Cookie = cookie_header(jar) }))
        assert.equal(2, provider.count("revoke") - before)
      end)

      local managed_login = { authorization_path = "/oauth2/authorize" }

      it("uses the configured logout URL and parameter names, and revokes the configured tokens (#214)",
         function()
        local jar = login("cognito-logout.test", managed_login)
        local refresh_before = provider.count("revoke:refresh_token")
        local configured_before = provider.count("revoke:configured")
        local before = provider.count("revoke")
        local res = proxy("POST", "cognito-logout.test", "/anything/logout", { Cookie = cookie_header(jar) })
        assert.res_status(302, res)
        local location = res.headers["Location"]
        assert.matches("^https://auth%.example%.test/logout%?", location)
        local args = ngx.decode_args(location:match("%?(.*)$"))
        assert.same({ app_id = "web", logout_uri = "http://cognito-logout.test/bye", source = "oidc" }, args)
        assert.equal(1, provider.count("revoke") - before)
        assert.equal(1, provider.count("revoke:refresh_token") - refresh_before)
        -- at the configured revocation URL, not discovery's
        assert.equal(1, provider.count("revoke:configured") - configured_before)
        store_cookies(jar, res)
        assert.is_nil(session_cookie(jar))
      end)

      it("uses the cognito preset for hosted logout and refresh-token revocation (#214)", function()
        local jar = login("cognito-preset.test", managed_login)
        local before = provider.count("revoke")
        local refresh_before = provider.count("revoke:refresh_token")
        local res = proxy("POST", "cognito-preset.test", "/anything/logout", { Cookie = cookie_header(jar) })
        assert.res_status(302, res)
        local location = res.headers["Location"]
        assert.matches("^" .. (ISS .. "/logout?"):gsub("%p", "%%%0"), location)
        local args = ngx.decode_args(location:match("%?(.*)$"))
        assert.equal("web", args.client_id)
        assert.equal("http://cognito-preset.test/bye", args.logout_uri)
        assert.is_nil(args.post_logout_redirect_uri)
        assert.is_nil(args.id_token_hint)
        assert.equal(1, provider.count("revoke") - before)
        assert.equal(1, provider.count("revoke:refresh_token") - refresh_before)
      end)

      it("uses the managed login domain when discovery omits the logout URL (#214)", function()
        local jar = login("cognito-bare.test", managed_login)
        local before = provider.count("revoke")
        local res = proxy("POST", "cognito-bare.test", "/anything/logout", { Cookie = cookie_header(jar) })
        assert.res_status(302, res)
        local endpoint, query = res.headers.Location:match("^(.-)%?(.*)$")
        assert.equal(ISS .. "/logout", endpoint)
        assert.same({ client_id = "web", logout_uri = "http://cognito-bare.test/bye" }, ngx.decode_args(query))
        assert.equal(0, provider.count("revoke") - before)
        assert.logfile().has.line("set config.revocation_endpoint", true)
      end)

      it("says what to set when the preset cannot find a logout URL (#214)", function()
        local jar = login("cognito-nologout.test")
        local res = proxy("POST", "cognito-nologout.test", "/anything/logout", { Cookie = cookie_header(jar) })
        assert.res_status(302, res)
        assert.equal("http://cognito-nologout.test/bye", res.headers["Location"])
        store_cookies(jar, res)
        assert.is_nil(session_cookie(jar))
        assert.logfile().has.line("set config.end_session_endpoint to https://<user pool domain>/logout", true)
      end)

      it("warns when the logout route cannot open the session (#229)", function()
        -- another session_secret: no login found, nothing recorded
        helpers.clean_logfile()
        local jar = login("split.test")
        local saved = copy(jar)
        local res = proxy("POST", "split.test", "/anything/logout", { Cookie = cookie_header(jar) })
        assert.res_status(302, res)
        assert.logfile().has.line("the session cookie did not open; if the routes", true)
        -- the copy still works where the login happened
        assert.res_status(200, proxy("GET", "split.test", "/anything/app", { Cookie = cookie_header(saved) }))

        -- another Redis database: the login id opens, the record lands there
        helpers.clean_logfile()
        jar = login("split-redis.test")
        saved = copy(jar)
        res = proxy("POST", "split-redis.test", "/anything/logout", { Cookie = cookie_header(jar) })
        assert.res_status(302, res)
        assert.logfile().has.line("the session cookie did not open (only its login id did)", true)
        assert.res_status(200, proxy("GET", "split-redis.test", "/anything/app", { Cookie = cookie_header(saved) }))
      end)

      it("logs out when the provider refuses to revoke access tokens (#214)", function()
        local jar = login("cognito-both.test", managed_login)
        local before = provider.count("revoke")
        local refresh_before = provider.count("revoke:refresh_token")
        local res = proxy("POST", "cognito-both.test", "/anything/logout", { Cookie = cookie_header(jar) })
        assert.res_status(302, res)
        -- no preset: the standard parameter, at the advertised logout URL
        local location = res.headers["Location"]
        assert.matches("^" .. (ISS .. "/logout?"):gsub("%p", "%%%0"), location)
        assert.matches("post_logout_redirect_uri=", location, nil, true)
        assert.equal(2, provider.count("revoke") - before)
        assert.equal(1, provider.count("revoke:refresh_token") - refresh_before)
        store_cookies(jar, res)
        assert.is_nil(session_cookie(jar))
        assert.logfile().has.line("the provider does not revoke access_tokens", true)
      end)

      it("ends the previous login everywhere when the browser logs in again", function()
        -- two tabs started a login; the second finishes after the first
        local jar = {}
        local _, first = start("login.test", "/anything/one", jar)
        local _, second = start("login.test", "/anything/two", jar)
        local previous
        for i, args in ipairs({ first, second }) do
          provider.set({ challenge = args.code_challenge, token_response = cjson.encode({
            access_token = "at-" .. i, token_type = "Bearer", expires_in = 300, id_token = id_token(args.nonce) }) })
          local res = proxy("GET", "login.test", "/callback?code=code&state=" .. ngx.escape_uri(args.state),
                            { Cookie = cookie_header(jar) })
          assert.res_status(302, res)
          store_cookies(jar, res)
          previous = previous or cookie_header(jar)
        end
        assert.equal("at-2", upstream(proxy("GET", "login.test", "/anything/app",
                                            { Cookie = cookie_header(jar) }))["x-access-token"])
        assert.res_status(302, proxy("GET", "login.test", "/anything/app", { Cookie = previous }))
      end)

      it("ends copies of a cookie-storage session on this node", function()
        local jar = login("login.test")
        local copy = cookie_header(jar)
        assert.res_status(302, proxy("POST", "login.test", "/anything/logout", { Cookie = copy }))
        assert.res_status(302, proxy("GET", "login.test", "/anything/app", { Cookie = copy }))
      end)

      -- the shorter route's absolute timeout (60 s, the minimum) must pass
      local slow = strategy == "off" and pending or it
      slow("ends a shared session from a route whose own timeout it has outlived", function()
        local jar = login("long.test")
        local cookie = cookie_header(jar)
        ngx.sleep(61)
        -- the shorter route no longer accepts the session, the longer one does
        assert.res_status(302, proxy("GET", "short.test", "/anything/app", { Cookie = cookie }))
        assert.res_status(200, proxy("GET", "long.test", "/anything/app", { Cookie = cookie }))
        -- a logout through the shorter route still ends it, everywhere
        local res = proxy("POST", "short.test", "/anything/logout", { Cookie = cookie })
        assert.res_status(302, res)
        store_cookies(jar, res)
        assert.is_nil(session_cookie(jar))
        assert.res_status(302, proxy("GET", "long.test", "/anything/app", { Cookie = cookie }))
      end)

      it("clears a session cookie that no longer opens", function()
        local name
        for k in pairs(login("login.test")) do
          if k:match("^kyorux_oidc_%x+$") then name = k end
        end
        local res = proxy("POST", "login.test", "/anything/logout",
                          { Cookie = name .. "=garbage; " .. name .. "2=chunk; other=1" })
        assert.res_status(302, res)
        local jar = { [name] = "garbage", [name .. "2"] = "chunk", other = "1" }
        store_cookies(jar, res)
        -- the cookie and its chunks
        assert.is_nil(jar[name])
        assert.is_nil(jar[name .. "2"])
        assert.equal("1", jar.other)
      end)

      -- Kyorux: cross-site logout protection (#203)
      describe("from another site", function()
        -- the spec client sends Host without a port
        local function origin(host)
          return "http://" .. host
        end

        for _, host in ipairs({ "login.test", "redis.test" }) do
          it("is accepted from the gateway's own origin (" .. host .. ")", function()
            local jar = login(host)
            local res = proxy("POST", host, "/anything/logout", { Cookie = cookie_header(jar),
                              Origin = origin(host), ["Sec-Fetch-Site"] = "same-origin" })
            assert.res_status(302, res)
            store_cookies(jar, res)
            assert.is_nil(session_cookie(jar))
          end)

          for _, case in ipairs({
            { "a foreign Origin", { Origin = "http://evil.example.test" } },
            { "Origin: null", { Origin = "null" } },
            { "Sec-Fetch-Site: cross-site", { ["Sec-Fetch-Site"] = "cross-site" } },
            { "Sec-Fetch-Site: same-site", { ["Sec-Fetch-Site"] = "same-site" } },
            { "the own Origin with Sec-Fetch-Site: same-site",
              { Origin = origin(host), ["Sec-Fetch-Site"] = "same-site" } },
          }) do
            it("is refused with " .. case[1] .. " and keeps the session (" .. host .. ")", function()
              local jar = login(host)
              local cookie = cookie_header(jar)
              local headers = { Cookie = cookie }
              for k, v in pairs(case[2]) do headers[k] = v end
              local res = proxy("POST", host, "/anything/logout", headers)
              local body = cjson.decode(assert.res_status(403, res))
              assert.equal("Forbidden", body.message)
              assert.is_nil(res.headers["Set-Cookie"])
              assert.res_status(200, proxy("GET", host, "/anything/app", { Cookie = cookie }))
              -- the session can still be ended from the gateway itself
              assert.res_status(302, proxy("POST", host, "/anything/logout", { Cookie = cookie }))
              assert.res_status(302, proxy("GET", host, "/anything/app", { Cookie = cookie }))
            end)
          end
        end

        it("is accepted from the forwarded origin behind a trusted proxy", function()
          local jar = login("login.test")
          local res = proxy("POST", "login.test", "/anything/logout", { Cookie = cookie_header(jar),
                            ["X-Forwarded-Proto"] = "https", ["X-Forwarded-Host"] = "portal.example.test",
                            ["X-Forwarded-Port"] = "443", Origin = "https://portal.example.test",
                            ["Sec-Fetch-Site"] = "same-origin" })
          assert.res_status(302, res)
          store_cookies(jar, res)
          assert.is_nil(session_cookie(jar))
        end)

        it("refuses another host behind a trusted proxy", function()
          local jar = login("login.test")
          local res = proxy("POST", "login.test", "/anything/logout", { Cookie = cookie_header(jar),
                            ["X-Forwarded-Proto"] = "https", ["X-Forwarded-Host"] = "portal.example.test",
                            ["X-Forwarded-Port"] = "443", Origin = "https://other.example.test" })
          assert.res_status(403, res)
        end)

        it("refuses an http Origin when a trusted proxy says the request was https", function()
          local jar = login("login.test")
          assert.res_status(403, proxy("POST", "login.test", "/anything/logout", { Cookie = cookie_header(jar),
                            ["X-Forwarded-Proto"] = "https", Origin = "http://login.test" }))
          assert.res_status(302, proxy("POST", "login.test", "/anything/logout", { Cookie = cookie_header(jar),
                            ["X-Forwarded-Proto"] = "https", Origin = "https://login.test" }))
        end)

        it("refuses lists or repeated X-Forwarded-* headers from a trusted proxy", function()
          local jar = login("login.test")
          local cookie = cookie_header(jar)
          for _, h in ipairs({
            { ["X-Forwarded-Host"] = "login.test, evil.example.test" },
            { ["X-Forwarded-Host"] = { "login.test", "evil.example.test" } },
            { ["X-Forwarded-Proto"] = "http, https" },
            { ["X-Forwarded-Port"] = { "80", "443" } },
          }) do
            local headers = { Cookie = cookie, Origin = "http://login.test" }
            for k, v in pairs(h) do headers[k] = v end
            assert.res_status(403, proxy("POST", "login.test", "/anything/logout", headers))
          end
          assert.res_status(200, proxy("GET", "login.test", "/anything/app", { Cookie = cookie }))
        end)

        -- plain http to the gateway, the browser on https: no X-Forwarded-*,
        -- the Host header alone (what an untrusted proxy is like)
        for _, o in ipairs({ "https://app.example.test", "https://app.example.test:443" }) do
          it("is accepted behind a proxy that terminates TLS, with Origin " .. o, function()
            local jar = login("app.example.test")
            local res = proxy("POST", "app.example.test", "/anything/logout", { Cookie = cookie_header(jar),
                              Origin = o, ["Sec-Fetch-Site"] = "same-origin" })
            assert.res_status(302, res)
            store_cookies(jar, res)
            assert.is_nil(session_cookie(jar))
          end)
        end

        it("refuses another host or port behind a proxy that terminates TLS", function()
          local jar = login("app.example.test")
          local cookie = cookie_header(jar)
          for _, o in ipairs({ "https://evil.example.test", "https://app.example.test:8443",
                               "https://app.example.test.evil.test", "null" }) do
            assert.res_status(403, proxy("POST", "app.example.test", "/anything/logout",
                                         { Cookie = cookie, Origin = o }))
          end
          assert.res_status(200, proxy("GET", "app.example.test", "/anything/app", { Cookie = cookie }))
          -- a warning with the headers and the compared host, never the cookie
          helpers.wait_until(function()
            local f = assert(io.open(helpers.test_conf.prefix .. "/logs/error.log"))
            local log = f:read("*a")
            f:close()
            local line = log:match("[^\n]*logout refused[^\n]*Origin=https://evil%.example%.test [^\n]*")
            if not line then return false end
            assert.matches("[warn]", line, nil, true)
            assert.matches("compared with=*://app.example.test", line, nil, true)
            assert.matches("configure trusted_ips or logout_allowed_origins", line, nil, true)
            assert.not_matches("kyorux_oidc_", line, nil, true)
            return true
          end, 5)
        end)

        it("is accepted from a client that sends neither header", function()
          local jar = login("login.test")
          local res = proxy("POST", "login.test", "/anything/logout", { Cookie = cookie_header(jar) })
          assert.res_status(302, res)
          store_cookies(jar, res)
          assert.is_nil(session_cookie(jar))
        end)

        it("is accepted from an origin in logout_allowed_origins, and only from it", function()
          local jar = login("allowed.test")
          local cookie = cookie_header(jar)
          assert.res_status(403, proxy("POST", "allowed.test", "/anything/logout", { Cookie = cookie,
                            Origin = "https://other.example.test", ["Sec-Fetch-Site"] = "same-site" }))
          assert.res_status(200, proxy("GET", "allowed.test", "/anything/app", { Cookie = cookie }))
          local res = proxy("POST", "allowed.test", "/anything/logout", { Cookie = cookie,
                            Origin = "https://app.example.test", ["Sec-Fetch-Site"] = "same-site" })
          assert.res_status(302, res)
          assert.res_status(302, proxy("GET", "allowed.test", "/anything/app", { Cookie = cookie }))
        end)
      end)

      it("treats GET on the logout path as an ordinary request", function()
        local jar = login("login.test")
        assert.res_status(200, proxy("GET", "login.test", "/anything/logout", { Cookie = cookie_header(jar) }))
      end)
    end)
  end)
end
