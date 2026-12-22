-- Kyorux: exercise identity header cleanup without an external LDAP server.
local helpers = require "spec.helpers"
local cjson = require "cjson"

for _, strategy in helpers.each_strategy() do
  describe("LDAP identity headers [#" .. strategy .. "]", function()
    lazy_setup(function()
      local bp = helpers.get_db_utils(strategy, { "routes", "services", "plugins", "consumers" })
      local anonymous = assert(bp.consumers:insert { username = "guest" })
      local route = assert(bp.routes:insert { paths = { "/ldap" } })
      assert(bp.plugins:insert {
        name = "ldap-auth",
        route = { id = route.id },
        config = {
          ldap_host = "127.0.0.1",
          base_dn = "dc=example,dc=test",
          attribute = "cn",
          anonymous = anonymous.id,
        },
      })
      assert(helpers.start_kong {
        database = strategy,
        nginx_conf = "spec/fixtures/custom_nginx.template",
      })
    end)

    lazy_teardown(function()
      helpers.stop_kong()
    end)

    it("clears identity header aliases on anonymous requests", function()
      local client = helpers.proxy_client()
      local res = assert(client:get("/ldap/request", {
        headers = {
          ["X_Consumer-ID"] = "client-value",
          ["x-consumer_Username"] = "client-value",
          ["X_Consumer_Custom_ID"] = "client-value",
          ["X_Credential_Identifier"] = "client-value",
          ["X_Anonymous_Consumer"] = "client-value",
          ["X_Custom"] = "keep",
        },
      }))
      local headers = cjson.decode(assert.res_status(200, res)).headers
      client:close()
      assert.equal("guest", headers["x-consumer-username"])
      assert.equal("true", headers["x-anonymous-consumer"])
      assert.is_string(headers["x-consumer-id"])
      assert.is_nil(headers["x-credential-identifier"])
      for _, name in ipairs({ "x_consumer-id", "x-consumer_username", "x_consumer_custom_id",
                              "x_credential_identifier", "x_anonymous_consumer" }) do
        assert.is_nil(rawget(headers, name))
      end
      assert.equal("keep", headers.x_custom)
    end)
  end)
end
