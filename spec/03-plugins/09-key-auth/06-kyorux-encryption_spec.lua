-- Kyorux: credential encryption at rest (#23), key-auth integration tests

local helpers = require "spec.helpers"
local cjson   = require "cjson"


local MASTER_KEY = ngx.encode_base64(string.rep("K", 32))
local DET_PATTERN   = "^%$kyorux%-det%$v1%$%x+%$"
local INDEX_PATTERN = "^%$kyorux%-bi%$v1%$%x+%$%x+$"


for _, strategy in helpers.each_strategy() do
for _, mode in ipairs({ "encrypt", "hash" }) do
for _, legacy_lookup in ipairs({ "on", "off" }) do

  describe("Plugin: key-auth (kyorux encryption, mode=" .. mode .. ", legacy_lookup="
           .. legacy_lookup .. ") [#" .. strategy .. "]", function()
    local admin_client, db

    lazy_setup(function()
      local bp
      bp, db = helpers.get_db_utils(strategy, {
        "routes",
        "services",
        "plugins",
        "consumers",
        "keyauth_credentials",
      })

      local consumer = bp.consumers:insert { username = "kyorux-enc-user" }
      local route = bp.routes:insert { hosts = { "kyorux-enc.test" } }
      bp.plugins:insert { name = "key-auth", route = { id = route.id } }

      -- credential created before encryption was enabled: stored in plaintext
      bp.keyauth_credentials:insert {
        key      = "legacy-plaintext-key",
        consumer = { id = consumer.id },
      }

      assert(helpers.start_kong({
        database   = strategy,
        nginx_conf = "spec/fixtures/custom_nginx.template",
        kyorux_credential_encryption = "on",
        kyorux_credential_encryption_key = MASTER_KEY,
        kyorux_credential_encryption_mode = mode,
        kyorux_credential_encryption_legacy_lookup = legacy_lookup,
      }))
    end)

    lazy_teardown(function()
      helpers.stop_kong()
    end)

    before_each(function()
      admin_client = helpers.admin_client()
    end)

    after_each(function()
      if admin_client then admin_client:close() end
    end)

    -- fresh connection per request and body always read, so responses can
    -- never be mixed up between requests on a kept-alive connection
    local function proxy_with(key)
      local client = helpers.proxy_client()
      local res = assert(client:send {
        method  = "GET",
        path    = "/status/200",
        headers = { ["Host"] = "kyorux-enc.test", ["apikey"] = key },
      })
      local body = res:read_body()
      client:close()
      return { status = res.status, body = body }
    end

    local function expect_status(expected, r)
      assert.equal(expected, r.status, "unexpected status, body: " .. tostring(r.body))
    end

    local function create(body)
      local res = assert(admin_client:send {
        method  = "POST",
        path    = "/consumers/kyorux-enc-user/key-auth",
        body    = body,
        headers = { ["Content-Type"] = "application/json" },
      })
      local raw = res:read_body()
      return res.status, raw and cjson.decode(raw)
    end

    -- raw column value, bypassing the DAO (and its on_read transformation)
    local function stored_key(id)
      local rows = assert(db.connector:query(
        "SELECT key FROM keyauth_credentials WHERE id = '" .. id .. "'"))
      return rows[1] and rows[1].key
    end

    local function wait_status(expected, key)
      helpers.wait_until(function()
        return proxy_with(key).status == expected
      end, 10)
    end

    it("never stores the key in plaintext", function()
      local status, body = create({ key = "client-chosen-key-1" })
      assert.equal(201, status)

      local raw = stored_key(body.id)
      assert.falsy(raw:find("client-chosen-key-1", 1, true))
      if mode == "encrypt" then
        assert.matches(DET_PATTERN, raw)
      else
        assert.matches(INDEX_PATTERN, raw)
      end
    end)

    it("Admin API returns " .. (mode == "encrypt" and "the original key" or "only the index"), function()
      local status, body = create({ key = "client-chosen-key-2" })
      assert.equal(201, status)
      if mode == "encrypt" then
        assert.equal("client-chosen-key-2", body.key)
      else
        assert.matches(INDEX_PATTERN, body.key)
      end
    end)

    it("authenticates with the original key", function()
      local status = create({ key = "client-chosen-key-3" })
      assert.equal(201, status)
      wait_status(200, "client-chosen-key-3")
    end)

    it("does not accept the stored value as an API key", function()
      local status, body = create({ key = "client-chosen-key-4" })
      assert.equal(201, status)
      wait_status(200, "client-chosen-key-4")

      -- someone holding the database value must not be able to use it
      expect_status(401, proxy_with(stored_key(body.id)))
    end)

    it("revoking a key removes access immediately (cache invalidation)", function()
      local status, body = create({ key = "client-chosen-key-5" })
      assert.equal(201, status)
      wait_status(200, "client-chosen-key-5")   -- now cached

      local res = assert(admin_client:send {
        method = "DELETE",
        path   = "/consumers/kyorux-enc-user/key-auth/" .. body.id,
      })
      assert.res_status(204, res)

      wait_status(401, "client-chosen-key-5")
    end)

    if mode == "encrypt" then
      it("auto-generates a usable key and shows it once created", function()
        local status, body = create({})
        assert.equal(201, status)
        assert.is_string(body.key)
        assert.not_matches(DET_PATTERN, body.key)
        wait_status(200, body.key)
      end)

    else
      it("requires the client to provide the key (no auto-generation)", function()
        local status, body = create({})
        assert.equal(400, status)
        assert.same("required field missing", body.fields.key)
      end)
    end

    it("cannot store a key in plaintext through PUT /.../key-auth/{key}", function()
      local res = assert(admin_client:send {
        method  = "PUT",
        path    = "/consumers/kyorux-enc-user/key-auth/plaintext-put-key",
        body    = {},
        headers = { ["Content-Type"] = "application/json" },
      })
      res:read_body()
      assert.not_equal(200, res.status)
      assert.not_equal(201, res.status)

      local rows = assert(db.connector:query(
        "SELECT id FROM keyauth_credentials WHERE key = 'plaintext-put-key'"))
      assert.equal(0, #rows)
      expect_status(401, proxy_with("plaintext-put-key"))
    end)

    it("rejects unknown keys", function()
      expect_status(401, proxy_with("does-not-exist"))
    end)

    if legacy_lookup == "on" then
      it("still accepts keys stored in plaintext before encryption (legacy lookup)", function()
        expect_status(200, proxy_with("legacy-plaintext-key"))
      end)

    else
      it("rejects keys stored in plaintext when legacy lookup is off", function()
        expect_status(401, proxy_with("legacy-plaintext-key"))
      end)
    end
  end)

end
end

  describe("kyorux encryption configuration [#" .. strategy .. "]", function()
    it("refuses to start with an invalid master key", function()
      local ok, err = helpers.start_kong({
        database   = strategy,
        kyorux_credential_encryption = "on",
        kyorux_credential_encryption_key = ngx.encode_base64("too-short"),
      })
      assert.falsy(ok)
      assert.matches("exactly 32 random bytes", err, nil, true)
      helpers.stop_kong()
    end)

    it("refuses an unknown mode", function()
      local ok, err = helpers.start_kong({
        database   = strategy,
        kyorux_credential_encryption = "on",
        kyorux_credential_encryption_key = MASTER_KEY,
        kyorux_credential_encryption_mode = "plaintext",
      })
      assert.falsy(ok)
      assert.matches("kyorux_credential_encryption_mode", err, nil, true)
      helpers.stop_kong()
    end)
  end)
end
