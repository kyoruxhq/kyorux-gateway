-- Kyorux: kyorux-oidc against a real Keycloak (#182, #105).
-- Spec: docs/specs/kyorux-oidc.md §14.3
--
-- Needs Keycloak from `kyorux/dev/services.sh up --with-oidc`; run-specs.sh
-- then sets KYORUX_TEST_KEYCLOAK_URL. Without it the suite is skipped (PR
-- runs); release tags start Keycloak.
local helpers = require "spec.helpers"
local cjson = require "cjson"
local http = require "resty.http"


local KC = os.getenv("KYORUX_TEST_KEYCLOAK_URL")
local PLUGIN = "kyorux-oidc"


if not KC then
  describe("Plugin: kyorux-oidc (Keycloak)", function()
    pending("KYORUX_TEST_KEYCLOAK_URL is not set (start Keycloak with services.sh up --with-oidc)")
  end)
  return
end


local ISS = KC .. "/realms/kyorux"
local SESSION_SECRET = "0123456789abcdef0123456789abcdef"


-- minimal cookie jar
local function jar()
  return {}
end

local function store_cookies(j, res)
  local set = res.headers["Set-Cookie"] or res.headers["set-cookie"]
  if not set then return end
  if type(set) == "string" then set = { set } end
  for _, c in ipairs(set) do
    local name, value = c:match("^%s*([^=]+)=([^;]*)")
    if name then
      if value == "" or c:lower():find("max%-age=0") or c:lower():find("expires=thu, 01 jan 1970") then
        j[name] = nil
      else
        j[name] = value
      end
    end
  end
end

local function cookie_header(j)
  local parts = {}
  for k, v in pairs(j) do parts[#parts + 1] = k .. "=" .. v end
  table.sort(parts)
  return #parts > 0 and table.concat(parts, "; ") or nil
end


local function kc_request(method, url, opts)
  opts = opts or {}
  local res = assert(http.new():request_uri(url, {
    method = method,
    body = opts.body,
    headers = opts.headers or {},
  }))
  return res
end


-- kyorux-oidc lines of the test gateway's error.log, for failure messages
local function plugin_log()
  local f = io.open(helpers.test_conf.prefix .. "/logs/error.log")
  if not f then return "" end
  local out = {}
  for line in f:lines() do
    if line:find("kyorux-oidc", 1, true) and not line:find("[debug]", 1, true) then
      out[#out + 1] = line:sub(1, 300)
    end
  end
  f:close()
  return table.concat(out, "\n", math.max(1, #out - 15))
end


local function form(t)
  return ngx.encode_args(t)
end


local function admin_token()
  local res = kc_request("POST", KC .. "/realms/master/protocol/openid-connect/token", {
    body = form({ grant_type = "password", client_id = "admin-cli", username = "admin", password = "admin" }),
    headers = { ["Content-Type"] = "application/x-www-form-urlencoded" },
  })
  assert.equal(200, res.status, res.body)
  return cjson.decode(res.body).access_token
end


-- Creates the orders:read and orders:write client scopes and offers them to
-- the svc-orders client (idempotent).
local function setup_scopes()
  local token = admin_token()
  local auth = { Authorization = "Bearer " .. token, ["Content-Type"] = "application/json" }
  local base = KC .. "/admin/realms/kyorux"
  for _, name in ipairs({ "orders:read", "orders:write" }) do
    local res = kc_request("POST", base .. "/client-scopes", {
      headers = auth,
      body = cjson.encode({ name = name, protocol = "openid-connect",
                            attributes = { ["include.in.token.scope"] = "true" } }),
    })
    assert(res.status == 201 or res.status == 409, res.body)
  end
  local scopes = cjson.decode(kc_request("GET", base .. "/client-scopes", { headers = auth }).body)
  local client = cjson.decode(kc_request("GET", base .. "/clients?clientId=svc-orders", { headers = auth }).body)[1]
  for _, s in ipairs(scopes) do
    if s.name == "orders:read" or s.name == "orders:write" then
      local res = kc_request("PUT", base .. "/clients/" .. client.id .. "/optional-client-scopes/" .. s.id,
                             { headers = auth, body = "" })
      assert(res.status == 204, res.body)
    end
  end
end


local function client_token(scope)
  local res = kc_request("POST", ISS .. "/protocol/openid-connect/token", {
    body = form({ grant_type = "client_credentials", client_id = "svc-orders",
                  client_secret = "svc-secret", scope = scope }),
    headers = { ["Content-Type"] = "application/x-www-form-urlencoded" },
  })
  assert.equal(200, res.status, res.body)
  return cjson.decode(res.body).access_token
end


for _, strategy in helpers.all_strategies() do
  describe("Plugin: kyorux-oidc (Keycloak) [#" .. strategy .. "]", function()
    local proxy_client

    lazy_setup(function()
      setup_scopes()

      local bp = helpers.get_db_utils(strategy == "off" and "postgres" or strategy,
                                      { "routes", "services", "plugins" }, { PLUGIN })

      local function route_with(host, conf)
        local route = bp.routes:insert { hosts = { host } }
        conf.issuer = ISS
        conf.provider = "keycloak"
        conf.ssl_verify = false
        bp.plugins:insert { name = PLUGIN, route = { id = route.id }, config = conf }
      end

      route_with("kc-read.test", { audiences = { "api" }, required_scopes = { "orders:read" },
                                   upstream_headers = { { header = "X-Client", claim = "azp" } } })
      route_with("kc-write.test", { audiences = { "api" }, required_scopes = { "orders:write" } })
      route_with("kc-intro.test", { audiences = { "api" }, auth_methods = { "introspection" },
                                    client_id = "gw", client_secret = "secret",
                                    introspection_cache_ttl = 0 })

      local web = {
        auth_methods = { "session", "authorization_code" },
        client_id = "web",
        client_secret = "web-secret",
        session_secret = SESSION_SECRET,
        session_cookie_secure = false,
        -- The provider suite reuses the same test account.
        session_login_rate_limit = 0,
        logout_path = "/anything/logout",
        forward_access_token = "X-Access-Token",
        upstream_headers = {
          { header = "X-User", claim = "preferred_username" },
          { header = "X-Groups", claim = "groups" },
        },
      }
      local function web_conf(host, extra)
        local c = {}
        for k, v in pairs(web) do c[k] = v end
        c.redirect_uri = "http://" .. host .. "/callback"
        c.post_logout_redirect_uri = "http://" .. host .. "/bye"
        for k, v in pairs(extra or {}) do c[k] = v end
        return c
      end
      route_with("kc-web.test", web_conf("kc-web.test"))
      -- client whose ID tokens Keycloak signs with HS256 (client secret)
      route_with("kc-web-hs.test", web_conf("kc-web-hs.test", {
        client_id = "web-hs", client_secret = "web-hs-secret",
      }))
      route_with("kc-web-redis.test", web_conf("kc-web-redis.test", {
        session_storage = "redis",
        redis = { host = helpers.redis_host, port = helpers.redis_port },
      }))

      assert(helpers.start_kong({
        database = strategy,
        nginx_conf = "spec/fixtures/custom_nginx.template",
        plugins = "bundled",
        declarative_config = strategy == "off" and helpers.make_yaml_file() or nil,
        nginx_worker_processes = 2,
      }))
    end)

    lazy_teardown(function()
      helpers.stop_kong()
    end)

    before_each(function()
      proxy_client = helpers.proxy_client()
    end)

    after_each(function()
      if proxy_client then proxy_client:close() end
    end)

    local function proxy(method, host, path, headers, body)
      headers = headers or {}
      headers.Host = host
      -- the spec client requires a body for POST
      if body == nil and method == "POST" then body = "" end
      return assert(proxy_client:send { method = method, path = path, headers = headers, body = body })
    end

    describe("client credentials (#105)", function()
      it("reaches the route its scope allows and gets 403 on the other", function()
        local t = client_token("orders:read")
        local res = proxy("GET", "kc-read.test", "/request", { Authorization = "Bearer " .. t })
        local body = cjson.decode(assert.res_status(200, res))
        assert.equal("svc-orders", body.headers["x-client"])
        res = proxy("GET", "kc-write.test", "/request", { Authorization = "Bearer " .. t })
        assert.res_status(403, res)
        assert.matches("insufficient_scope", res.headers["WWW-Authenticate"], nil, true)
      end)

      it("rejects missing and invalid tokens with 401", function()
        assert.res_status(401, proxy("GET", "kc-read.test", "/request"))
        assert.res_status(401, proxy("GET", "kc-read.test", "/request", { Authorization = "Bearer x.y.z" }))
      end)

      it("introspects tokens and sees revocation", function()
        local t = client_token("orders:read")
        local first = proxy("GET", "kc-intro.test", "/request", { Authorization = "Bearer " .. t })
        local first_body = first:read_body()
        assert(first.status == 200, "status " .. first.status .. ": " .. first_body .. "\n" .. plugin_log())
        local res = kc_request("POST", ISS .. "/protocol/openid-connect/revoke", {
          body = form({ token = t, client_id = "svc-orders", client_secret = "svc-secret" }),
          headers = { ["Content-Type"] = "application/x-www-form-urlencoded" },
        })
        assert.equal(200, res.status)
        assert.res_status(401, proxy("GET", "kc-intro.test", "/request", { Authorization = "Bearer " .. t }))
      end)
    end)

    describe("browser login", function()
      -- Runs the authorization code flow as a browser would. Returns the
      -- gateway cookie jar and the callback path used.
      local function login(host, expect_callback)
        local kong_jar = jar()
        local res = proxy("GET", host, "/anything/app?x=1")
        assert.res_status(302, res)
        store_cookies(kong_jar, res)
        local authorize = res.headers["Location"]
        assert.matches("^" .. ISS:gsub("%p", "%%%0") .. "/protocol/openid%-connect/auth", authorize)
        assert.matches("code_challenge_method=S256", authorize, nil, true)
        assert.matches("nonce=", authorize, nil, true)
        assert.matches("state=", authorize, nil, true)

        local kc_jar = jar()
        res = kc_request("GET", authorize)
        assert.equal(200, res.status)
        store_cookies(kc_jar, res)
        local action = assert(res.body:match('id="kc%-form%-login"[^>]-action="([^"]+)"')
                              or res.body:match('action="([^"]+)"[^>]-id="kc%-form%-login"'))
        action = action:gsub("&amp;", "&")

        res = kc_request("POST", action, {
          body = form({ username = "alice", password = "alice-pass", credentialId = "" }),
          headers = { ["Content-Type"] = "application/x-www-form-urlencoded", Cookie = cookie_header(kc_jar) },
        })
        assert.equal(302, res.status, res.body)
        local callback = res.headers["Location"]
        local path = assert(callback:match("^http://" .. host:gsub("%p", "%%%0") .. "(/callback%?.+)$"))

        res = proxy("GET", host, path, { Cookie = cookie_header(kong_jar) })
        if expect_callback and expect_callback ~= 302 then
          assert.res_status(expect_callback, res)
          return kong_jar, path
        end
        assert.res_status(302, res)
        assert.equal("/anything/app?x=1", res.headers["Location"])
        store_cookies(kong_jar, res)
        return kong_jar, path
      end

      it("logs in and forwards identity, groups and the access token", function()
        local j = login("kc-web.test")
        local res = proxy("GET", "kc-web.test", "/anything/app?x=1", { Cookie = cookie_header(j) })
        local body = cjson.decode(assert.res_status(200, res))
        assert.equal("alice", body.headers["x-user"])
        assert.equal("admins", body.headers["x-groups"])
        assert.truthy(body.headers["x-access-token"])
        -- the session cookie never reaches the upstream
        assert.is_nil(body.headers["cookie"])
      end)

      it("rejects ID tokens signed with HMAC (never in allowed_algs)", function()
        -- Keycloak signs this client's ID tokens with HS256 and advertises it
        local j = login("kc-web-hs.test", 401)
        local res = proxy("GET", "kc-web-hs.test", "/anything/app", { Cookie = cookie_header(j) })
        assert.res_status(302, res)  -- no session: back to the provider
      end)

      it("never redirects outside the site through a crafted callback URL", function()
        -- nginx normalizes this path to /callback; the browser keeps //evil.test
        local res = proxy("GET", "kc-web.test", "//evil.test/%2E%2E%2Fcallback")
        local body = res:read_body()
        assert.is_true(res.status == 401 or res.status == 400, "status " .. res.status .. " " .. body)
        local location = res.headers["Location"] or ""
        assert.not_matches("evil", location, nil, true)
      end)

      it("refreshes once for concurrent requests (refresh token rotation with reuse detection)", function()
        local j = login("kc-web.test")
        ngx.sleep(12)  -- access tokens of the web client live 10 s
        local cookie = cookie_header(j)
        local results = {}
        local threads = {}
        for i = 1, 4 do
          threads[i] = ngx.thread.spawn(function()
            local c = helpers.proxy_client()
            local r = assert(c:send { method = "GET", path = "/request",
                                      headers = { Host = "kc-web.test", Cookie = cookie } })
            local b = r:read_body()
            c:close()
            results[i] = { status = r.status, body = b, set_cookie = r.headers["Set-Cookie"] }
          end)
        end
        for i = 1, 4 do ngx.thread.wait(threads[i]) end
        local access_token
        for i = 1, 4 do
          assert.equal(200, results[i].status, results[i].body)
          -- every request forwards the refreshed access token, and keeps it
          -- in its grant cookie
          local at = cjson.decode(results[i].body).headers["x-access-token"]
          assert.truthy(at)
          access_token = access_token or at
          assert.equal(access_token, at)
          assert.truthy(results[i].set_cookie)
        end
        -- the provider did not revoke the session (one refresh, reuse
        -- detection not triggered): a later refresh still works with the
        -- cookies of whichever answer the browser kept
        store_cookies(j, { headers = { ["Set-Cookie"] = results[4].set_cookie } })
        ngx.sleep(12)
        local res = proxy("GET", "kc-web.test", "/request", { Cookie = cookie_header(j) })
        local body = cjson.decode(assert.res_status(200, res))
        assert.truthy(body.headers["x-access-token"])
      end)

      it("rejects a replayed callback", function()
        local j, path = login("kc-web.test")
        local res = proxy("GET", "kc-web.test", path, { Cookie = cookie_header(j) })
        assert.res_status(401, res)
      end)

      it("rejects a callback with a forged state", function()
        local j = jar()
        local res = proxy("GET", "kc-web.test", "/anything/app")
        assert.res_status(302, res)
        store_cookies(j, res)
        res = proxy("GET", "kc-web.test", "/callback?state=forged&code=abc&iss=" .. ngx.escape_uri(ISS),
                    { Cookie = cookie_header(j) })
        assert.res_status(401, res)
      end)

      it("answers 401 instead of redirecting non-GET requests", function()
        assert.res_status(401, proxy("POST", "kc-web.test", "/anything/app", {}, "x"))
      end)

      it("refreshes the access token after it expires", function()
        local j = login("kc-web.test")
        local first = cjson.decode(assert.res_status(200,
          proxy("GET", "kc-web.test", "/request", { Cookie = cookie_header(j) }))).headers["x-access-token"]
        ngx.sleep(12)  -- access tokens of the web client live 10 s
        local res = proxy("GET", "kc-web.test", "/request", { Cookie = cookie_header(j) })
        local body = cjson.decode(assert.res_status(200, res))
        assert.not_equal(first, body.headers["x-access-token"])
        -- the refreshed tokens reach the browser in a new session cookie, even
        -- though the response comes from the upstream
        assert.truthy(res.headers["Set-Cookie"])
        store_cookies(j, res)
        local again = proxy("GET", "kc-web.test", "/request", { Cookie = cookie_header(j) })
        local body2 = cjson.decode(assert.res_status(200, again))
        assert.equal(body.headers["x-access-token"], body2.headers["x-access-token"])
      end)

      it("logs out with POST only, through the provider", function()
        local j = login("kc-web.test")
        -- GET /logout is an ordinary request
        assert.res_status(200, proxy("GET", "kc-web.test", "/anything/logout", { Cookie = cookie_header(j) }))
        local res = proxy("POST", "kc-web.test", "/anything/logout", { Cookie = cookie_header(j) })
        assert.res_status(302, res)
        local location = res.headers["Location"]
        assert.matches(ISS:gsub("%p", "%%%0") .. "/protocol/openid%-connect/logout", location)
        assert.matches("id_token_hint=", location, nil, true)
        assert.matches("post_logout_redirect_uri=", location, nil, true)
      end)

      it("revokes server-side sessions on logout with Redis storage", function()
        local j = login("kc-web-redis.test")
        local old = cookie_header(j)
        assert.res_status(200, proxy("GET", "kc-web-redis.test", "/anything/app", { Cookie = old }))
        assert.res_status(302, proxy("POST", "kc-web-redis.test", "/anything/logout", { Cookie = old }))
        -- the old cookie no longer opens a session: back to the provider
        local res = proxy("GET", "kc-web-redis.test", "/anything/app", { Cookie = old })
        assert.res_status(302, res)
        assert.matches("/protocol/openid%-connect/auth", res.headers["Location"])
      end)
    end)
  end)
end
