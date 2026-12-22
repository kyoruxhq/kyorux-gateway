-- Kyorux: secure plugin defaults and the Kong compatibility switch
-- (#15 jwt exp, #16 credentials in the query string, #17 hide_credentials,
--  #18 hmac-auth, #19 body size)

local helpers     = require "spec.helpers"
local cjson       = require "cjson"
local pl_file     = require "pl.file"
local pl_path     = require "pl.path"
local openssl_mac = require "resty.openssl.mac"
local jwt_encoder = require "kong.plugins.jwt.jwt_parser"


local JWT_SECRET  = "kyorux-jwt-secret-0123456789abcdef"
local JWT_ISS     = "kyorux-defaults-iss"
local API_KEY     = "kyorux-defaults-key-0123456789"
local HMAC_USER   = "kyorux-hmac-user"
local HMAC_SECRET = "kyorux-hmac-secret-0123456789"


local function admin(method, path, body)
  local client = helpers.admin_client()
  local res = assert(client:send {
    method = method,
    path = path,
    headers = { ["Content-Type"] = "application/json" },
    body = body,
  })
  local res_body = res:read_body()
  client:close()
  return res.status, res_body
end


--- GET through the proxy; returns the status and, for the mock upstream's
-- /request echo, the headers the upstream received.
local function get(path, headers)
  local client = helpers.proxy_client()
  local res = assert(client:send { method = "GET", path = path, headers = headers })
  local body = res:read_body()
  client:close()
  local upstream_headers
  if res.status == 200 then
    local ok, json = pcall(cjson.decode, body)
    upstream_headers = ok and type(json) == "table" and json.headers or nil
  end
  return res.status, upstream_headers
end


local function jwt_token(exp_offset)
  local payload = { iss = JWT_ISS }
  if exp_offset then
    payload.exp = ngx.time() + exp_offset
  end
  return jwt_encoder.encode(payload, JWT_SECRET)
end


-- Signed hmac-auth request headers. `signed` lists the headers in the
-- signature, in order (as hmac-auth builds the signing string). `dates`
-- optionally sets different `date` / `x-date` values (default: now).
local function hmac_headers(algorithm, signed, path, dates)
  local date = ngx.http_time(ngx.time())
  dates = dates or {}
  local values = { date = dates.date or date, ["x-date"] = dates["x-date"] or date }
  local lines = {}
  for _, h in ipairs(signed) do
    if h == "@request-target" then
      lines[#lines + 1] = "@request-target: get " .. path
    elseif h == "request-line" then
      lines[#lines + 1] = "GET " .. path .. " HTTP/1.1"
    else
      lines[#lines + 1] = h .. ": " .. values[h]
    end
  end
  local digest = ({ ["hmac-sha1"] = "sha1", ["hmac-sha256"] = "sha256" })[algorithm]
  local mac = assert(openssl_mac.new(HMAC_SECRET, "HMAC", nil, digest))
  local signature = ngx.encode_base64(assert(mac:final(table.concat(lines, "\n"))))
  return {
    ["Date"] = values.date,
    ["X-Date"] = values["x-date"],
    Authorization = string.format('hmac username="%s", algorithm="%s", headers="%s", signature="%s"',
                                  HMAC_USER, algorithm, table.concat(signed, " "), signature),
  }
end


for _, strategy in helpers.each_strategy() do
  if strategy ~= "off" then

describe("Kyorux plugin defaults [#" .. strategy .. "]", function()

  -- Plugins are created through the Admin API, so their defaults come from
  -- the Kong process under test (the spec process runs in Kong mode, see
  -- spec/kong_tests.conf).
  local function setup(mode)
    helpers.get_db_utils(strategy, { "routes", "services", "plugins", "consumers",
                                     "jwt_secrets", "keyauth_credentials",
                                     "hmacauth_credentials" })
    assert(helpers.start_kong({
      database = strategy,
      nginx_conf = "spec/fixtures/custom_nginx.template",
      kyorux_plugin_defaults = mode,
    }))

    local plugins = {}
    local function route_with(name, plugin, config)
      assert.equal(201, (admin("POST", "/services",
        { name = name, url = helpers.mock_upstream_url })))
      assert.equal(201, (admin("POST", "/services/" .. name .. "/routes",
        { name = name, paths = { "/" .. name } })))
      local status, body = admin("POST", "/routes/" .. name .. "/plugins",
                                 { name = plugin, config = config })
      assert.equal(201, status, body)
      plugins[plugin] = cjson.decode(body)
    end
    route_with("jwt-defaults", "jwt")
    route_with("key-defaults", "key-auth")
    route_with("hmac-defaults", "hmac-auth")
    route_with("cache-defaults", "proxy-cache", { strategy = "memory" })

    assert.equal(201, (admin("POST", "/consumers", { username = "defaults" })))
    assert.equal(201, (admin("POST", "/consumers/defaults/jwt", { key = JWT_ISS, secret = JWT_SECRET })))
    assert.equal(201, (admin("POST", "/consumers/defaults/key-auth", { key = API_KEY })))
    assert.equal(201, (admin("POST", "/consumers/defaults/hmac-auth",
      { username = HMAC_USER, secret = HMAC_SECRET })))

    -- router rebuild is asynchronous
    helpers.wait_until(function()
      return get("/key-defaults/request", { apikey = API_KEY }) == 200
    end, 10)

    return plugins
  end


  describe("kyorux (default)", function()
    local plugins

    lazy_setup(function() plugins = setup("kyorux") end)
    lazy_teardown(function() helpers.stop_kong() end)

    it("stores the secure defaults", function()
      assert.same({ "exp" }, plugins["jwt"].config.claims_to_verify)
      assert.same({}, plugins["jwt"].config.uri_param_names)
      assert.is_false(plugins["key-auth"].config.key_in_query)
      assert.is_true(plugins["key-auth"].config.hide_credentials)
      assert.is_true(plugins["hmac-auth"].config.hide_credentials)
      assert.same({ "hmac-sha256", "hmac-sha384", "hmac-sha512" }, plugins["hmac-auth"].config.algorithms)
      assert.is_true(plugins["hmac-auth"].config.require_signed_date)
      assert.is_true(plugins["hmac-auth"].config.require_signed_target)
      assert.is_true(plugins["proxy-cache"].config.respect_authorization)
      assert.is_false(plugins["proxy-cache"].config.cache_set_cookie)
    end)

    it("#15 jwt rejects expired tokens and tokens without exp", function()
      local path = "/jwt-defaults/request"
      assert.equal(200, (get(path, { Authorization = "Bearer " .. jwt_token(3600) })))
      assert.equal(401, (get(path, { Authorization = "Bearer " .. jwt_token(-3600) })))
      assert.equal(401, (get(path, { Authorization = "Bearer " .. jwt_token(nil) })))
    end)

    it("#16 credentials in the query string are ignored", function()
      assert.equal(200, (get("/key-defaults/request", { apikey = API_KEY })))
      assert.equal(401, (get("/key-defaults/request?apikey=" .. API_KEY)))
      assert.equal(401, (get("/jwt-defaults/request?jwt=" .. jwt_token(3600))))
    end)

    it("#17 the upstream gets the consumer, not the credential", function()
      local status, upstream = get("/key-defaults/request", { apikey = API_KEY })
      assert.equal(200, status)
      assert.is_nil(upstream["apikey"])
      assert.equal("defaults", upstream["x-consumer-username"])
    end)

    it("#18 hmac-auth accepts a SHA-256 signature over date and target", function()
      local p = "/hmac-defaults/request"
      assert.equal(200, (get(p, hmac_headers("hmac-sha256", { "date", "@request-target" }, p))))
      assert.equal(200, (get(p, hmac_headers("hmac-sha256", { "x-date", "request-line" }, p))))
    end)

    it("#18 hmac-auth rejects SHA-1 and signatures without date or target", function()
      local p = "/hmac-defaults/request"
      assert.equal(401, (get(p, hmac_headers("hmac-sha1", { "date", "@request-target" }, p))))
      assert.equal(401, (get(p, hmac_headers("hmac-sha256", { "date" }, p))))
      assert.equal(401, (get(p, hmac_headers("hmac-sha256", { "@request-target" }, p))))
    end)

    it("#106 hmac-auth checks the age of the signed date, not of the other header", function()
      local p = "/hmac-defaults/request"
      local now = ngx.http_time(ngx.time())
      local old = ngx.http_time(ngx.time() - 3600)
      -- a captured request (old signed date) replayed with a fresh, unsigned date
      assert.equal(401, (get(p, hmac_headers("hmac-sha256", { "date", "@request-target" }, p,
                                             { date = old, ["x-date"] = now }))))
      assert.equal(401, (get(p, hmac_headers("hmac-sha256", { "x-date", "@request-target" }, p,
                                             { ["x-date"] = old, date = now }))))
      -- both signed: both must be recent
      assert.equal(401, (get(p, hmac_headers("hmac-sha256", { "date", "x-date", "@request-target" }, p,
                                             { date = now, ["x-date"] = old }))))
      -- a fresh signed date is enough; the unsigned header does not matter
      assert.equal(200, (get(p, hmac_headers("hmac-sha256", { "date", "@request-target" }, p,
                                             { date = now, ["x-date"] = old }))))
      assert.equal(200, (get(p, hmac_headers("hmac-sha256", { "x-date", "request-line" }, p,
                                             { ["x-date"] = now, date = old }))))
    end)

    it("#19 limits request bodies to 100m", function()
      local conf = pl_file.read(pl_path.join(helpers.test_conf.prefix, "nginx-kong.conf"))
      assert.matches("client_max_body_size 100m;", conf, nil, true)
    end)
  end)


  describe("kong (compatibility)", function()
    local plugins

    lazy_setup(function() plugins = setup("kong") end)
    lazy_teardown(function() helpers.stop_kong() end)

    it("stores Kong's defaults", function()
      assert.equal(cjson.null, plugins["jwt"].config.claims_to_verify)
      assert.same({ "jwt" }, plugins["jwt"].config.uri_param_names)
      assert.is_true(plugins["key-auth"].config.key_in_query)
      assert.is_false(plugins["key-auth"].config.hide_credentials)
      assert.is_false(plugins["hmac-auth"].config.require_signed_date)
      assert.is_false(plugins["hmac-auth"].config.require_signed_target)
      assert.is_false(plugins["proxy-cache"].config.respect_authorization)
      assert.is_true(plugins["proxy-cache"].config.cache_set_cookie)
    end)

    it("behaves like Kong 3.9.4", function()
      assert.equal(200, (get("/jwt-defaults/request", { Authorization = "Bearer " .. jwt_token(-3600) })))
      assert.equal(200, (get("/key-defaults/request?apikey=" .. API_KEY)))
      assert.equal(200, (get("/jwt-defaults/request?jwt=" .. jwt_token(3600))))
      local _, upstream = get("/key-defaults/request", { apikey = API_KEY })
      assert.equal(API_KEY, upstream["apikey"])
      local p = "/hmac-defaults/request"
      assert.equal(200, (get(p, hmac_headers("hmac-sha1", { "date" }, p))))
    end)
  end)
end)

  end
end
