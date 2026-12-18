-- Kyorux: exercise PostgreSQL TLS through real nginx and LuaSocket connections.
local DB = require "kong.db"
local helpers = require "spec.helpers"
local cjson = require "cjson"
local file = require "pl.file"
local path = require "pl.path"


local CERTS = "/pg-tls/"
local HOST = "kyorux-pg-tls"
local WRONG_HOST = "kyorux-pg-tls-wrong"
local PREFIX = "servroot_pg_tls"
local SESSION = [[
  SELECT ssl, client_dn, current_user AS role,
         current_setting('transaction_read_only') AS read_only
    FROM pg_stat_ssl
   WHERE pid = pg_backend_pid()
]]
local INIT_CONFIG = [=[
daemon off;
master_process off;
error_log stderr;
events {}
http {
    lua_package_path "%s";
    lua_package_cpath "%s";
    init_by_lua_block {
        assert(ngx.get_phase() == "init")
        local config = require("cjson").decode(%q)
        local kong_global = require("kong.global")
        _G.kong = kong_global.new()
        kong_global.init_pdk(_G.kong, config)

        local db = assert(require("kong.db").new(config))
        local connection = assert(db.connector:connect())
        assert(connection.sock_type == "luasocket", connection.sock_type)
        local rows = assert(db.connector:query(%q))
        assert(db:close())
        io.stdout:write(require("cjson").encode(rows[1]), "\n")
        os.exit(0)
    }
}
]=]


local function settings(host, identity)
  return {
    database = "postgres",
    pg_host = host,
    pg_port = 5432,
    pg_database = "kong_tls",
    pg_user = "kong_tls",
    pg_timeout = 5000,
    pg_ssl = true,
    pg_ssl_cert = identity and CERTS .. identity .. ".crt",
    pg_ssl_cert_key = identity and CERTS .. identity .. ".key",
  }
end


local function migrations(command, host, identity)
  local conf = settings(host, identity)
  conf.pg_schema = "kong_pg_tls_migrations"
  conf.plugins = "off"
  conf.lua_ssl_trusted_certificate = CERTS .. "ca.crt"
  local args = "migrations " .. command .. " -c " .. helpers.test_conf_path
               .. " -p " .. PREFIX
  return helpers.kong_exec(args, conf, true)
end


describe("Kyorux PostgreSQL TLS #postgres", function()
  lazy_setup(function()
    assert(path.isfile(CERTS .. "ca.crt"),
           "start the PostgreSQL TLS fixture and mount its certificates at "
           .. CERTS .. " (see kyorux/dev/README.md)")
  end)

  describe("nginx cosocket", function()
    local old_is_cli
    local connector

    before_each(function()
      old_is_cli = ngx.IS_CLI
      ngx.IS_CLI = false
    end)

    after_each(function()
      ngx.IS_CLI = old_is_cli
      if connector then
        assert(connector:close())
        connector = nil
      end
    end)

    local function connect(conf, operation)
      local db = assert(DB.new(conf))
      connector = db.connector
      return connector:connect(operation)
    end

    it("authenticates a trusted certificate after SNI routing", function()
      local connection = assert(connect(settings(HOST, "client")))
      assert.equal("nginx", connection.sock_type)
      local rows = assert(connector:query(SESSION))
      assert.same({
        ssl = true, client_dn = "/CN=kong_tls", role = "kong_tls",
        read_only = "off",
      }, rows[1])
    end)

    it("rejects an unknown SNI with a trusted client certificate", function()
      local connection, err = connect(settings(WRONG_HOST, "client"))
      assert.is_nil(connection)
      assert.matches("handshake failed", err, 1, true)
    end)

    it("rejects a missing client certificate on a valid SNI route", function()
      local connection, err = connect(settings(HOST))
      assert.is_nil(connection)
      assert.matches("valid client certificate", err, 1, true)
    end)

    it("rejects a client certificate from an untrusted CA", function()
      local connection, err = connect(settings(HOST, "untrusted-client"))
      assert.is_nil(connection)
      -- The TLS 1.3 alert arrives when pgmoon reads the startup response.
      assert.matches("receive_message: failed to get type: error", err, 1, true)
    end)

    it("uses the read-only hostname, role and client certificate", function()
      -- The read must succeed even though the primary has no SNI route.
      local conf = settings(WRONG_HOST, "client")
      conf.pg_ro_host = "kyorux-pg-tls-ro"
      conf.pg_ro_user = "kong_tls_reader"
      conf.pg_ro_ssl = true
      conf.pg_ro_ssl_cert = CERTS .. "reader.crt"
      conf.pg_ro_ssl_cert_key = CERTS .. "reader.key"
      local connection = assert(connect(conf, "read"))
      assert.equal("nginx", connection.sock_type)
      local rows = assert(connector:query(SESSION, "read"))
      assert.same({
        ssl = true, client_dn = "/CN=kong_tls_reader", role = "kong_tls_reader",
        read_only = "on",
      }, rows[1])
    end)
  end)

  describe("LuaSocket (nginx init phase)", function()
    local function init_connect(host, identity)
      assert(helpers.prepare_prefix(PREFIX))
      finally(function()
        helpers.clean_prefix(PREFIX)
      end)
      local config = path.abspath(path.join(PREFIX, "nginx.conf"))
      assert(file.write(config, INIT_CONFIG:format(package.path, package.cpath,
                        cjson.encode(settings(host, identity)), SESSION)))
      return helpers.execute(("nginx -e stderr -p %q -c %q")
                             :format(path.abspath(PREFIX), config), true)
    end

    it("authenticates a trusted certificate after SNI routing", function()
      local ok, code, stdout, stderr = init_connect(HOST, "client")
      assert.is_true(ok, stderr)
      assert.equal(0, code, stderr)
      assert.same({
        ssl = true, client_dn = "/CN=kong_tls", role = "kong_tls",
        read_only = "off",
      }, cjson.decode(stdout))
    end)

    it("rejects an unknown SNI with a trusted client certificate", function()
      local ok, code, _, stderr = init_connect(WRONG_HOST, "client")
      assert.is_falsy(ok)
      assert.equal(1, code, stderr)
      assert.matches("unrecognized name", stderr, 1, true)
    end)

    it("rejects a missing client certificate on a valid SNI route", function()
      local ok, code, _, stderr = init_connect(HOST)
      assert.is_falsy(ok)
      assert.equal(1, code, stderr)
      assert.matches("valid client certificate", stderr, 1, true)
    end)

    it("rejects a client certificate from an untrusted CA", function()
      local ok, code, _, stderr = init_connect(HOST, "untrusted-client")
      assert.is_falsy(ok)
      assert.equal(1, code, stderr)
      assert.matches("unknown ca", stderr, 1, true)
    end)
  end)

  describe("kong migrations", function()
    lazy_teardown(function()
      helpers.clean_prefix(PREFIX)
    end)

    it("bootstraps through an SNI route with a trusted certificate", function()
      local ok, code, stdout, stderr = migrations("bootstrap", HOST, "client")
      assert.is_true(ok, stderr)
      assert.equal(0, code, stderr)
      assert.matches("Database is up-to-date", stdout, 1, true)
    end)

    it("rejects a missing client certificate on a valid SNI route", function()
      local ok, code, _, stderr = migrations("bootstrap", HOST)
      assert.is_falsy(ok)
      assert.equal(1, code, stderr)
      assert.matches("valid client certificate", stderr, 1, true)
    end)
  end)
end)
