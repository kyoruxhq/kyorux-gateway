-- Kyorux: Admin API authentication (#2), integration tests

local helpers    = require "spec.helpers"
local cjson      = require "cjson"
local pl_file    = require "pl.file"
local pl_path    = require "pl.path"
local admin_auth = require "kong.kyorux.admin_auth"


local ENV_TOKEN = "env-token-0123456789abcdefghijklmnopqrstuvwxyz"
local RW_TOKEN  = "rw-token-0123456789abcdefghijklmnopqrstuvwxyz"
local RO_TOKEN  = "ro-token-0123456789abcdefghijklmnopqrstuvwxyz"
-- Valid token sent only in the query string: nginx logs request URIs at
-- debug level, so this one is expected in error.log and excluded from that check.
local QUERY_TOKEN = "query-token-0123456789abcdefghijklmnopqrstuvwxyz"
local GUI_ORIGIN = "http://admin.kyorux.test:9100"
local DEBUG_TOKEN = "fixture-request-debug-token"


local function tokens_conf()
  return "deck-ci:rw:" .. admin_auth.sha256_hex(RW_TOKEN) .. "," ..
         "viewer:ro:" .. admin_auth.sha256_hex(RO_TOKEN) .. "," ..
         "query:rw:" .. admin_auth.sha256_hex(QUERY_TOKEN)
end


local function prefix_file(name)
  return pl_path.join(helpers.test_conf.prefix, name)
end


local function audit_lines()
  local content = pl_file.read(prefix_file("logs/admin_audit.log")) or ""
  local lines = {}
  for line in content:gmatch("[^\n]+") do
    lines[#lines + 1] = cjson.decode(line)
  end
  return lines
end


local function send(method, path, headers, body)
  local client = helpers.admin_client()
  local res = assert(client:send {
    method = method,
    path = path,
    headers = headers,
    body = body,
  })
  local status = res.status
  local res_body = res:read_body()
  local res_headers = res.headers
  client:close()
  return status, res_body, res_headers
end


for _, strategy in helpers.each_strategy() do

describe("Kyorux Admin API auth [#" .. strategy .. "]", function()

  describe("when on", function()
    lazy_setup(function()
      helpers.get_db_utils(strategy, { "services", "routes", "plugins",
                                       "consumers", "upstreams", "keyauth_credentials",
                                       "acme_storage", "sessions",
                                       "oauth2_credentials", "oauth2_tokens" },
                           { "kyorux-text-api" })

      assert(helpers.start_kong({
        database = strategy,
        plugins = "bundled,kyorux-text-api",
        kyorux_admin_auth = "on",
        kyorux_admin_auth_token = ENV_TOKEN,
        kyorux_admin_auth_tokens = tokens_conf(),
        admin_gui_listen = "127.0.0.1:9002",
        admin_gui_url = GUI_ORIGIN,
        request_debug = "off",
        request_debug_token = DEBUG_TOKEN,
        -- not "debug": test builds compile nginx --with-debug, which logs every
        -- request header at debug level (release builds do not)
        log_level = "info",
      }))
    end)

    lazy_teardown(function()
      helpers.stop_kong()
    end)

    it("rejects requests without a token, without saying why", function()
      local status, body, headers = send("GET", "/")
      assert.equal(401, status)
      assert.same({ message = "Unauthorized" }, cjson.decode(body))
      assert.equal('Bearer realm="kong-admin"', headers["WWW-Authenticate"])
    end)

    it("rejects an unknown token with the same response", function()
      local status, body = send("GET", "/", { ["Kong-Admin-Token"] = "nope-0123456789abcdefghijklmnopqrstuv" })
      assert.equal(401, status)
      assert.same({ message = "Unauthorized" }, cjson.decode(body))
    end)

    it("ignores tokens in the query string", function()
      local status = send("GET", "/?apikey=" .. QUERY_TOKEN .. "&kong-admin-token=" .. QUERY_TOKEN)
      assert.equal(401, status)
    end)

    it("rejects both headers at once", function()
      local status = send("GET", "/", { ["Kong-Admin-Token"] = RW_TOKEN,
                                        Authorization = "Bearer " .. RW_TOKEN })
      assert.equal(401, status)
    end)

    it("accepts the env token (plaintext from the environment) as rw", function()
      assert.equal(200, (send("GET", "/", { ["Kong-Admin-Token"] = ENV_TOKEN })))
      assert.equal(201, (send("POST", "/services",
        { ["Kong-Admin-Token"] = ENV_TOKEN, ["Content-Type"] = "application/json" },
        { name = "from-env", url = "http://example.test" })))
    end)

    it("accepts Authorization: Bearer", function()
      assert.equal(200, (send("GET", "/services", { Authorization = "Bearer " .. RW_TOKEN })))
    end)

    it("ro can read but not write", function()
      local h = { ["Kong-Admin-Token"] = RO_TOKEN, ["Content-Type"] = "application/json" }
      assert.equal(200, (send("GET", "/services", h)))
      assert.equal(200, (send("HEAD", "/services", h)))

      local status, body = send("POST", "/services", h, { name = "ro-write", url = "http://example.test" })
      assert.equal(403, status)
      assert.same({ message = "Forbidden" }, cjson.decode(body))
      assert.equal(403, (send("PATCH", "/services/from-env", h, { retries = 1 })))
      assert.equal(403, (send("DELETE", "/services/from-env", h)))
    end)

    it("rw can do everything", function()
      local h = { ["Kong-Admin-Token"] = RW_TOKEN, ["Content-Type"] = "application/json" }
      assert.equal(201, (send("POST", "/services", h, { name = "rw-svc", url = "http://example.test" })))
      assert.equal(200, (send("PATCH", "/services/rw-svc", h, { retries = 2 })))
      assert.equal(204, (send("DELETE", "/services/rw-svc", h)))
    end)

    describe("ro and secrets (#62)", function()
      local ssl_fixtures = require "spec.fixtures.ssl"
      local RW = { ["Kong-Admin-Token"] = RW_TOKEN, ["Content-Type"] = "application/json" }
      local RO = { ["Kong-Admin-Token"] = RO_TOKEN }
      local SECRETS = {
        key = "redact-key-0123456789abcdef",
        jwt = "redact-jwt-secret-0123456789",
        basic = "redact-basic-password-0123",
        hmac = "redact-hmac-secret-0123456",
        endpoint = "http://user:redact-endpoint-pass@logs.example.test/in",
        oauth2_secret = "redact-oauth2-client-secret-0123",
        oauth2_access = "redact-oauth2-access-token-0123",
        oauth2_refresh = "redact-oauth2-refresh-token-0123",
        provision = "redact-oauth2-provision-key-0123",
        log_header = "fixture-log-header",
        tracing_header = "fixture-tracing-header",
        transform_header = "fixture-transform-header",
        transform_value = "fixture-transform-value",
        redis_password = "fixture-redis-password",
        consul_token = "fixture-consul-token",
        vault_token = "fixture-vault-token",
        healthcheck_header = "fixture-healthcheck-header",
        lua_code = "fixture-lua-code-value",
        service_account = "fixture-service-account",
      }
      local ids = {}

      lazy_setup(function()
        local function create(path, body)
          local status, res = send("POST", path, RW, body)
          assert.equal(201, status, res)
          return cjson.decode(res)
        end
        create("/consumers", { username = "redact-user" })
        ids.key = create("/consumers/redact-user/key-auth", { key = SECRETS.key }).id
        ids.jwt = create("/consumers/redact-user/jwt", { key = "redact-iss", secret = SECRETS.jwt }).id
        ids.basic = create("/consumers/redact-user/basic-auth",
                           { username = "redact-basic", password = SECRETS.basic }).id
        ids.hmac = create("/consumers/redact-user/hmac-auth",
                          { username = "redact-hmac", secret = SECRETS.hmac }).id
        ids.cert = create("/certificates", { cert = ssl_fixtures.cert, key = ssl_fixtures.key }).id
        ids.plugin = create("/plugins", {
          name = "http-log",
          config = {
            http_endpoint = SECRETS.endpoint,
            headers = { ["x-test-log"] = SECRETS.log_header },
            custom_fields_by_lua = { fixture = "return '" .. SECRETS.lua_code .. "'" },
          },
        }).id
        ids.tracing = create("/plugins", {
          name = "opentelemetry",
          config = {
            traces_endpoint = "http://traces.example.test/v1/traces",
            headers = { ["x-test-tracing"] = SECRETS.tracing_header },
          },
        }).id
        ids.transform = create("/plugins", {
          name = "request-transformer",
          config = {
            add = { headers = { "x-test-add:" .. SECRETS.transform_header },
                    querystring = { "value:" .. SECRETS.transform_value },
                    body = { "value:" .. SECRETS.transform_value } },
            append = { headers = { "x-test-append:" .. SECRETS.transform_header },
                       querystring = { "value:" .. SECRETS.transform_value },
                       body = { "value:" .. SECRETS.transform_value } },
            replace = { headers = { "x-test-replace:" .. SECRETS.transform_header },
                        querystring = { "value:" .. SECRETS.transform_value },
                        body = { "value:" .. SECRETS.transform_value },
                        uri = "/" .. SECRETS.transform_value },
            rename = { headers = { "x-old-name:x-new-name" } },
            remove = { headers = { "x-test-remove" } },
          },
        }).id
        ids.response_transform = create("/plugins", {
          name = "response-transformer",
          config = { add = { headers = { "x-test:" .. SECRETS.transform_header },
                             json = { "value:" .. SECRETS.transform_value } } },
        }).id
        ids.rate_limiting = create("/plugins", {
          name = "rate-limiting",
          config = { minute = 10, policy = "redis", redis_host = "redis.test",
                     redis_password = SECRETS.redis_password },
        }).id
        ids.response_ratelimiting = create("/plugins", {
          name = "response-ratelimiting",
          config = { limits = { video = { minute = 10 } }, policy = "redis",
                     redis = { host = "redis.test", password = SECRETS.redis_password } },
        }).id
        ids.acme = create("/plugins", {
          name = "acme",
          config = {
            account_email = "admin@example.test", tos_accepted = true,
            storage = "shm",
            storage_config = {
              redis = { host = "redis.test", auth = SECRETS.redis_password },
              consul = { host = "consul.test", token = SECRETS.consul_token },
              vault = { host = "vault.test", token = SECRETS.vault_token },
            },
          },
        }).id
        ids.upstream = create("/upstreams", {
          name = "redact-upstream",
          healthchecks = { active = { headers = { Authorization = { SECRETS.healthcheck_header } } } },
        }).id
        ids.acme_storage = create("/acme_storage", {
          key = "fixture-account", value = "fixture-account-data",
        }).id
        ids.session = create("/sessions", {
          session_id = "fixture-session", data = "fixture-session-data", expires = ngx.time() + 3600,
        }).id
        for _, name in ipairs({ "pre-function", "post-function" }) do
          ids[name] = create("/plugins", {
            name = name,
            config = { access = { "return '" .. SECRETS.lua_code .. "'" },
                       log = { "return '" .. SECRETS.lua_code .. "'" } },
          }).id
        end
        ids.ai = create("/plugins", {
          name = "ai-proxy",
          config = {
            route_type = "llm/v1/chat",
            auth = {
              gcp_use_service_account = true,
              gcp_service_account_json = cjson.encode({ private_key = SECRETS.service_account }),
            },
            model = { name = "gemini-1.5-pro", provider = "gemini" },
          },
        }).id
        ids.cors = create("/plugins", {
          name = "cors",
          config = { headers = { "x-visible-header" } },
        }).id

        -- oauth2 (#106): application, token, and the plugin's provision_key
        local service = create("/services", { name = "redact-oauth2", url = "http://example.test" })
        ids.oauth2_plugin = create("/plugins", {
          name = "oauth2", service = { id = service.id },
          config = { enable_authorization_code = true, provision_key = SECRETS.provision },
        }).id
        ids.oauth2 = create("/consumers/redact-user/oauth2", {
          name = "redact-app", client_secret = SECRETS.oauth2_secret,
          redirect_uris = { "http://example.test/cb" },
        }).id
        ids.oauth2_token = create("/oauth2_tokens", {
          credential = { id = ids.oauth2 }, service = { id = service.id },
          access_token = SECRETS.oauth2_access, refresh_token = SECRETS.oauth2_refresh,
          expires_in = 3600,
        }).id
      end)

      local function get(path, headers)
        local status, body = send("GET", path, headers)
        assert.equal(200, status, body)
        return cjson.decode(body), body
      end

      local function no_secret_in(body)
        for name, secret in pairs(SECRETS) do
          assert.is_nil(body:find(secret, 1, true), name .. " leaked: " .. body)
        end
        assert.is_nil(body:find("PRIVATE KEY", 1, true), "private key leaked")
      end

      it("rw still reads every secret (decK dump)", function()
        assert.equal(SECRETS.key, get("/key-auths/" .. ids.key, RW).key)
        assert.equal(SECRETS.jwt, get("/jwts/" .. ids.jwt, RW).secret)
        assert.equal(SECRETS.hmac, get("/hmac-auths/" .. ids.hmac, RW).secret)
        assert.matches("PRIVATE KEY", get("/certificates/" .. ids.cert, RW).key, nil, true)
        assert.equal(SECRETS.endpoint, get("/plugins/" .. ids.plugin, RW).config.http_endpoint)
        assert.equal(SECRETS.oauth2_secret, get("/oauth2/" .. ids.oauth2, RW).client_secret)
        local token = get("/oauth2_tokens/" .. ids.oauth2_token, RW)
        assert.equal(SECRETS.oauth2_access, token.access_token)
        assert.equal(SECRETS.oauth2_refresh, token.refresh_token)
        assert.equal(SECRETS.provision, get("/plugins/" .. ids.oauth2_plugin, RW).config.provision_key)
      end)

      it("ro sees oauth2 secrets redacted (#106)", function()
        local app = get("/oauth2/" .. ids.oauth2, RO)
        assert.equal("<redacted>", app.client_secret)
        assert.equal("redact-app", app.name)

        local token = get("/oauth2_tokens/" .. ids.oauth2_token, RO)
        assert.equal("<redacted>", token.access_token)
        assert.equal("<redacted>", token.refresh_token)
        assert.equal(3600, token.expires_in)

        local plugin = get("/plugins/" .. ids.oauth2_plugin, RO)
        assert.equal("<redacted>", plugin.config.provision_key)
        assert.is_true(plugin.config.enable_authorization_code)
      end)

      it("ro never gets a non-JSON body from a third-party endpoint (#106)", function()
        local status, body, headers = send("GET", "/kyorux-text-api", RO)
        assert.equal(403, status)
        assert.matches("json", headers["Content-Type"], nil, true)
        assert.same({ message = "response withheld for a read-only token" }, cjson.decode(body))

        status, body = send("GET", "/kyorux-text-api", RW)
        assert.equal(200, status)
        assert.matches("text-endpoint-secret", body, nil, true)

        -- known plain-text route stays readable
        status, body = send("GET", "/metrics", RO)
        assert.equal(200, status, body)
        assert.matches("kong_", body, nil, true)
      end)

      it("ro sees credentials redacted, other fields intact", function()
        local key = get("/key-auths/" .. ids.key, RO)
        assert.equal("<redacted>", key.key)
        assert.equal(ids.key, key.id)

        local jwt = get("/jwts/" .. ids.jwt, RO)
        assert.equal("<redacted>", jwt.secret)
        assert.equal("HS256", jwt.algorithm)

        assert.equal("<redacted>", get("/basic-auths/" .. ids.basic, RO).password)
        assert.equal("redact-hmac", get("/hmac-auths/" .. ids.hmac, RO).username)
        assert.equal("<redacted>", get("/hmac-auths/" .. ids.hmac, RO).secret)

        local cert = get("/certificates/" .. ids.cert, RO)
        assert.equal("<redacted>", cert.key)
        assert.matches("BEGIN CERTIFICATE", cert.cert, nil, true)

        local plugin = get("/plugins/" .. ids.plugin, RO)
        assert.equal("<redacted>", plugin.config.http_endpoint)
        assert.equal("http-log", plugin.name)
      end)

      it("masks credential-bearing header values and service accounts for ro only", function()
        local function config(id, token)
          return get("/plugins/" .. id, token).config
        end

        assert.same({ ["x-test-log"] = "<redacted>" }, config(ids.plugin, RO).headers)
        assert.same({ ["x-test-tracing"] = "<redacted>" }, config(ids.tracing, RO).headers)
        assert.equal(SECRETS.log_header, config(ids.plugin, RW).headers["x-test-log"])
        assert.equal(SECRETS.tracing_header, config(ids.tracing, RW).headers["x-test-tracing"])

        local transformer = config(ids.transform, RO)
        local writable = config(ids.transform, RW)
        for _, operation in ipairs({ "add", "append", "replace" }) do
          local prefix = "x-test-" .. operation .. ":"
          assert.same({ prefix .. "<redacted>" }, transformer[operation].headers)
          assert.same({ prefix .. SECRETS.transform_header }, writable[operation].headers)
          for _, field in ipairs({ "querystring", "body" }) do
            assert.same({ "value:<redacted>" }, transformer[operation][field])
            assert.same({ "value:" .. SECRETS.transform_value }, writable[operation][field])
          end
        end
        assert.equal("<redacted>", transformer.replace.uri)
        assert.equal("/" .. SECRETS.transform_value, writable.replace.uri)
        assert.same({ "x-old-name:x-new-name" }, transformer.rename.headers)
        assert.same({ "x-test-remove" }, transformer.remove.headers)
        assert.same({ "x-visible-header" }, config(ids.cors, RO).headers)

        local ai = config(ids.ai, RO)
        assert.equal("<redacted>", ai.auth)
        assert.equal("gemini", ai.model.provider)
        local service_account = config(ids.ai, RW).auth.gcp_service_account_json
        assert.equal(SECRETS.service_account, cjson.decode(service_account).private_key)

        local response_transform = config(ids.response_transform, RO)
        assert.same({ "x-test:<redacted>" }, response_transform.add.headers)
        assert.same({ "value:<redacted>" }, response_transform.add.json)
        assert.same({ "value:" .. SECRETS.transform_value }, config(ids.response_transform, RW).add.json)
      end)

      it("masks Redis passwords under canonical and legacy names", function()
        for _, id in ipairs({ ids.rate_limiting, ids.response_ratelimiting }) do
          local path = "/plugins/" .. id
          local rw = get(path, RW).config
          assert.equal(SECRETS.redis_password, rw.redis.password)
          assert.equal(SECRETS.redis_password, rw.redis_password)
          local ro = get(path, RO).config
          assert.equal("<redacted>", ro.redis.password)
          assert.equal("<redacted>", ro.redis_password)
          assert.equal("redis.test", ro.redis.host)
          assert.equal("redis.test", ro.redis_host)
        end
      end)

      it("masks all ACME storage credentials", function()
        local path = "/plugins/" .. ids.acme
        local rw = get(path, RW).config.storage_config
        assert.equal(SECRETS.redis_password, rw.redis.password)
        assert.equal(SECRETS.redis_password, rw.redis.auth)
        assert.equal(SECRETS.consul_token, rw.consul.token)
        assert.equal(SECRETS.vault_token, rw.vault.token)

        local ro = get(path, RO).config.storage_config
        assert.equal("<redacted>", ro.redis.password)
        assert.equal("<redacted>", ro.redis.auth)
        assert.equal("<redacted>", ro.consul.token)
        assert.equal("<redacted>", ro.vault.token)
        assert.equal("consul.test", ro.consul.host)
        assert.equal("vault.test", ro.vault.host)
      end)

      it("masks active healthcheck header values", function()
        local path = "/upstreams/" .. ids.upstream
        local rw = get(path, RW).healthchecks.active
        assert.same({ Authorization = { SECRETS.healthcheck_header } }, rw.headers)
        local ro = get(path, RO).healthchecks.active
        assert.same({ Authorization = { "<redacted>" } }, ro.headers)
        assert.equal(rw.http_path, ro.http_path)
      end)

      it("masks configured Lua source", function()
        for _, name in ipairs({ "pre-function", "post-function" }) do
          local path = "/plugins/" .. ids[name]
          local rw = get(path, RW).config
          local ro = get(path, RO).config
          for _, phase in ipairs({ "access", "log" }) do
            assert.same({ "return '" .. SECRETS.lua_code .. "'" }, rw[phase])
            assert.same({ "<redacted>" }, ro[phase])
          end
          assert.same({}, ro.rewrite)
        end
        local path = "/plugins/" .. ids.plugin
        assert.equal("<redacted>", get(path, RO).config.custom_fields_by_lua)
        assert.equal("return '" .. SECRETS.lua_code .. "'", get(path, RW).config.custom_fields_by_lua.fixture)
      end)

      it("does not return the configured request debug token", function()
        for _, headers in ipairs({ RO, RW }) do
          local root, body = get("/", headers)
          assert.equal("******", root.configuration.request_debug_token)
          assert.not_matches(DEBUG_TOKEN, body, nil, true)
        end
      end)

      it("ro collections and nested endpoints never carry a secret", function()
        for _, path in ipairs({ "/key-auths", "/jwts", "/basic-auths", "/hmac-auths",
                                "/certificates", "/plugins", "/upstreams",
                                "/consumers/redact-user/key-auth",
                                "/consumers/redact-user/jwt",
                                "/oauth2", "/oauth2_tokens",
                                "/consumers/redact-user/oauth2" }) do
          local json, body = get(path, RO)
          assert.is_table(json.data)
          no_secret_in(body)
        end
      end)

      it("ro cannot read free-text routes", function()
        assert.equal(403, (send("GET", "/config", RO)))
      end)

      it("opaque cache and storage values require rw", function()
        assert.equal("fixture-account-data", get("/acme_storage/" .. ids.acme_storage, RW).value)
        assert.equal("fixture-session-data", get("/sessions/" .. ids.session, RW).data)
        for _, path in ipairs({ "/acme_storage", "/acme_storage/" .. ids.acme_storage,
                                "/sessions", "/sessions/" .. ids.session,
                                "/cache/fixture-cache-key" }) do
          assert.equal(403, (send("GET", path, RO)))
        end
        assert.equal(404, (send("GET", "/cache/fixture-cache-key", RW)))
      end)

      it("ro responses stay valid JSON with nulls and paging", function()
        local _, body = get("/key-auths/" .. ids.key, RO)
        assert.matches('"tags":null', body, nil, true)
        local json = get("/consumers/redact-user/key-auth?size=1", RO)
        assert.equal(1, #json.data)
      end)
    end)

    it("cannot be bypassed with method override headers or parameters", function()
      local h = { ["Kong-Admin-Token"] = RW_TOKEN, ["Content-Type"] = "application/json" }
      assert.equal(201, (send("POST", "/services", h, { name = "override", url = "http://example.test" })))
      local ro = { ["Kong-Admin-Token"] = RO_TOKEN, ["X-HTTP-Method-Override"] = "DELETE" }
      send("GET", "/services/override", ro)
      send("GET", "/services/override?_method=DELETE", { ["Kong-Admin-Token"] = RO_TOKEN })
      assert.equal(200, (send("GET", "/services/override", h)))
    end)

    it("protects plugin-provided endpoints", function()
      local h = { ["Kong-Admin-Token"] = RW_TOKEN, ["Content-Type"] = "application/json" }
      assert.equal(201, (send("POST", "/consumers", h, { username = "alice" })))
      assert.equal(401, (send("GET", "/consumers/alice/key-auth")))
      assert.equal(403, (send("POST", "/consumers/alice/key-auth",
        { ["Kong-Admin-Token"] = RO_TOKEN, ["Content-Type"] = "application/json" }, {})))
      assert.equal(201, (send("POST", "/consumers/alice/key-auth", h, {})))
    end)

    it("does not reflect arbitrary origins (CORS)", function()
      local _, _, headers = send("GET", "/", { ["Kong-Admin-Token"] = RW_TOKEN,
                                               Origin = "http://evil.test" })
      assert.is_nil(headers["Access-Control-Allow-Origin"])
      assert.is_nil(headers["Access-Control-Allow-Credentials"])
    end)

    it("allows the configured admin GUI origin, preflight included", function()
      local _, _, headers = send("GET", "/", { ["Kong-Admin-Token"] = RW_TOKEN, Origin = GUI_ORIGIN })
      assert.equal(GUI_ORIGIN, headers["Access-Control-Allow-Origin"])

      local status
      status, _, headers = send("OPTIONS", "/services", {
        Origin = GUI_ORIGIN,
        ["Access-Control-Request-Method"] = "POST",
        ["Access-Control-Request-Headers"] = "x-evil",
      })
      assert.equal(204, status)
      assert.equal(GUI_ORIGIN, headers["Access-Control-Allow-Origin"])
      assert.equal(admin_auth.CORS_ALLOW_HEADERS, headers["Access-Control-Allow-Headers"])

      -- preflight from another origin needs a token like any other request
      assert.equal(401, (send("OPTIONS", "/services", { Origin = "http://evil.test" })))

      -- OPTIONS without Access-Control-Request-Method is not a preflight
      assert.equal(401, (send("OPTIONS", "/services", { Origin = GUI_ORIGIN })))

      -- the GUI gets CORS headers on 401 too, so it can show the error
      status, _, headers = send("GET", "/services", { Origin = GUI_ORIGIN })
      assert.equal(401, status)
      assert.equal(GUI_ORIGIN, headers["Access-Control-Allow-Origin"])
    end)

    it("writes an audit line per write and per denied request, without secrets", function()
      local h = { ["Kong-Admin-Token"] = RW_TOKEN, ["Content-Type"] = "application/json" }
      assert.equal(201, (send("POST", "/services", h, { name = "audited", url = "http://example.test" })))
      assert.equal(401, (send("DELETE", "/services/audited")))
      assert.equal(200, (send("GET", "/services/audited", h)))   -- reads not audited by default

      local lines
      helpers.wait_until(function()
        lines = audit_lines()
        for _, l in ipairs(lines) do
          if l.status == 401 and l.method == "DELETE" then
            return true
          end
        end
      end, 10)

      local write, denied, read
      for _, l in ipairs(lines) do
        if l.method == "POST" and l.route == "/services" and l.status == 201 then write = l end
        if l.method == "DELETE" and l.status == 401 then denied = l end
        if l.method == "GET" and l.status == 200 and l.token == "deck-ci" then read = l end
      end

      assert.truthy(write)
      assert.equal("kyorux.admin_audit", write.event)
      assert.equal("deck-ci", write.token)
      assert.equal("rw", write.role)
      assert.truthy(write.ts and write.client_ip and write.request_id)

      assert.truthy(denied)
      assert.equal("-", denied.token)
      assert.equal("/services/:services", denied.route)

      assert.is_nil(read)

      local raw = pl_file.read(prefix_file("logs/admin_audit.log"))
      for _, secret in ipairs({ ENV_TOKEN, RW_TOKEN, RO_TOKEN, "example.test" }) do
        assert.not_matches(secret, raw, nil, true)
      end
    end)

    it("logs route patterns, not paths that can contain secrets", function()
      local h = { ["Kong-Admin-Token"] = RW_TOKEN, ["Content-Type"] = "application/json" }
      local secret_key = "secret-key-in-path-0123456789"
      assert.equal(201, (send("POST", "/consumers", h, { username = "bob" })))
      assert.equal(201, (send("POST", "/consumers/bob/key-auth", h, { key = secret_key })))
      assert.equal(401, (send("DELETE", "/key-auths/" .. secret_key)))
      assert.equal(204, (send("DELETE", "/key-auths/" .. secret_key, h)))

      helpers.wait_until(function()
        for _, l in ipairs(audit_lines()) do
          if l.method == "DELETE" and l.status == 204 and l.route:find("key-auths", 1, true) then
            return true
          end
        end
      end, 10)

      ngx.sleep(0.5) -- the denial warning is written from a timer
      local raw = pl_file.read(prefix_file("logs/admin_audit.log"))
      assert.not_matches(secret_key, raw, nil, true)
      local err_log = pl_file.read(prefix_file("logs/error.log"))
      assert.not_matches(secret_key, err_log, nil, true)
    end)

    it("never writes plaintext tokens to .kong_env or error.log", function()
      local env = pl_file.read(prefix_file(".kong_env"))
      assert.not_matches(ENV_TOKEN, env, nil, true)
      assert.matches("env:rw:" .. admin_auth.sha256_hex(ENV_TOKEN), env, nil, true)

      local err_log = pl_file.read(prefix_file("logs/error.log"))
      for _, secret in ipairs({ ENV_TOKEN, RW_TOKEN, RO_TOKEN }) do
        assert.not_matches(secret, err_log, nil, true)
      end
      assert.matches("[kyorux] Admin API authentication failed", err_log, nil, true)
    end)
  end)

  describe("when on, reads audited", function()
    lazy_setup(function()
      helpers.get_db_utils(strategy, { "services" })
      assert(helpers.start_kong({
        database = strategy,
        kyorux_admin_auth = "on",
        kyorux_admin_auth_tokens = tokens_conf(),
        kyorux_admin_audit_reads = "on",
      }))
    end)

    lazy_teardown(function()
      helpers.stop_kong()
    end)

    it("logs GET requests too", function()
      assert.equal(200, (send("GET", "/status", { ["Kong-Admin-Token"] = RO_TOKEN })))
      helpers.wait_until(function()
        for _, l in ipairs(audit_lines()) do
          if l.method == "GET" and l.route == "/status" and l.token == "viewer" then
            return true
          end
        end
      end, 10)
    end)
  end)

  describe("when off", function()
    lazy_setup(function()
      helpers.get_db_utils(strategy, { "services" })
      assert(helpers.start_kong({ database = strategy }))
    end)

    lazy_teardown(function()
      helpers.stop_kong()
    end)

    it("behaves like Kong 3.9.4 (no token needed, no audit log)", function()
      assert.equal(200, (send("GET", "/")))
      local _, _, headers = send("GET", "/", { Origin = "http://any.test" })
      assert.equal("http://any.test", headers["Access-Control-Allow-Origin"])
      assert.is_false(pl_path.exists(prefix_file("logs/admin_audit.log")))
    end)
  end)

  describe("startup validation", function()
    after_each(function()
      helpers.stop_kong()
    end)

    it("starts like Kong with an exposed Admin API without auth (default warn)", function()
      assert(helpers.start_kong({ database = strategy, admin_listen = "0.0.0.0:9001" }))
      assert.equal(200, (send("GET", "/")))
    end)

    it("refuses it with kyorux_admin_exposure = error", function()
      local ok, err = helpers.start_kong({ database = strategy, admin_listen = "0.0.0.0:9001",
                                           kyorux_admin_exposure = "error" })
      assert.falsy(ok)
      assert.matches("Admin API exposed on 0.0.0.0:9001 without authentication", err, nil, true)
    end)

    it("refuses an audit log on stdout with a daemonized nginx (it would be lost)", function()
      local ok, err = helpers.start_kong({ database = strategy, kyorux_admin_auth = "on",
                                           kyorux_admin_auth_tokens = tokens_conf(),
                                           kyorux_admin_audit_log = "/dev/stdout" })
      assert.falsy(ok)
      assert.matches("requires nginx_daemon = off", err, nil, true)
    end)

    it("accepts an audit log on stdout with nginx_daemon = off (prepare only)", function()
      -- `kong prepare` is what the container entrypoint runs before exec'ing nginx
      local ok, err = helpers.kong_exec("prepare -p " .. helpers.test_conf.prefix, {
        database = strategy, kyorux_admin_auth = "on", kyorux_admin_auth_tokens = tokens_conf(),
        kyorux_admin_audit_log = "/dev/stdout", nginx_daemon = "off",
      })
      assert.truthy(ok, err)
    end)

    it("refuses auth on without tokens", function()
      local ok, err = helpers.start_kong({ database = strategy, kyorux_admin_auth = "on" })
      assert.falsy(ok)
      assert.matches("no tokens are configured", err, nil, true)
    end)

    it("refuses a malformed token entry", function()
      local ok, err = helpers.start_kong({ database = strategy, kyorux_admin_auth = "on",
                                           kyorux_admin_auth_tokens = "kic:admin:abc" })
      assert.falsy(ok)
      assert.matches("invalid role 'admin'", err, nil, true)
    end)

    it("refuses a short env token", function()
      local ok, err = helpers.start_kong({ database = strategy, kyorux_admin_auth = "on",
                                           kyorux_admin_auth_token = "too-short" })
      assert.falsy(ok)
      assert.matches("at least 32 characters", err, nil, true)
      assert.not_matches("too-short", err, nil, true)
    end)
  end)
end)

end


describe("Kyorux Admin API auth [#off] DB-less /config", function()
  lazy_setup(function()
    assert(helpers.start_kong({
      database = "off",
      kyorux_admin_auth = "on",
      kyorux_admin_auth_tokens = tokens_conf(),
    }))
  end)

  lazy_teardown(function()
    helpers.stop_kong()
  end)

  it("protects POST /config", function()
    local cfg = { config = '_format_version: "3.0"\nservices: []\n' }
    local h = { ["Content-Type"] = "application/json" }
    assert.equal(401, (send("POST", "/config", h, cfg)))
    h["Kong-Admin-Token"] = RO_TOKEN
    assert.equal(403, (send("POST", "/config", h, cfg)))
    h["Kong-Admin-Token"] = RW_TOKEN
    assert.equal(201, (send("POST", "/config", h, cfg)))
  end)

  it("masks canonical and legacy credentials in declarative plugin reads", function()
    local secret = "fixture-dbless-redis-password"
    local cfg = { config = [[
_format_version: "3.0"
plugins:
  - name: rate-limiting
    config:
      minute: 10
      policy: redis
      redis:
        host: redis.test
        password: ]] .. secret .. "\n" }
    local rw = { ["Content-Type"] = "application/json", ["Kong-Admin-Token"] = RW_TOKEN }
    local ro = { ["Kong-Admin-Token"] = RO_TOKEN }
    assert.equal(201, (send("POST", "/config", rw, cfg)))

    local status, body = send("GET", "/plugins", rw)
    assert.equal(200, status, body)
    local config = cjson.decode(body).data[1].config
    assert.equal(secret, config.redis.password)
    assert.equal(secret, config.redis_password)

    status, body = send("GET", "/plugins", ro)
    assert.equal(200, status, body)
    config = cjson.decode(body).data[1].config
    assert.equal("<redacted>", config.redis.password)
    assert.equal("<redacted>", config.redis_password)
    assert.not_matches(secret, body, nil, true)
  end)
end)


describe("kong kyorux admin-token", function()
  it("prints a token and a matching config line", function()
    local ok, _, stdout = helpers.kong_exec("kyorux admin-token --name ci --role ro")
    assert.truthy(ok)
    local token = stdout:match("\n  ([%w_-]+)\n")
    assert.truthy(token)
    assert.equal(43, #token)
    assert.matches("ci:ro:" .. admin_auth.sha256_hex(token), stdout, nil, true)
  end)

  it("rejects an invalid role", function()
    local ok, stderr = helpers.kong_exec("kyorux admin-token --name ci --role admin")
    assert.falsy(ok)
    assert.matches("invalid role", stderr, nil, true)
  end)
end)
