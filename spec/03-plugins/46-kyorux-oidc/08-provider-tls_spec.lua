-- Kyorux: verify a real provider TLS chain with two intermediates (#217).
local helpers = require "spec.helpers"
local http_mock = require "spec.helpers.http_mock"
local tokens = require "spec.fixtures.kyorux-oidc.tokens"
local cjson = require "cjson"
local dir = require "pl.dir"
local path = require "pl.path"
local file = require "pl.file"


describe("Plugin: kyorux-oidc (provider TLS) [#off]", function()
  local provider, client, issuer, key
  local cert_dir = "servroot_oidc_tls_certs"
  local certs = path.abspath(cert_dir)
  local errlog = helpers.test_conf.prefix .. "/logs/error.log"

  lazy_setup(function()
    assert(dir.makepath(certs))
    assert(helpers.execute("sh spec/fixtures/kyorux-oidc/tls-chain.sh " .. cert_dir))

    local port = helpers.get_available_port()
    issuer = "https://127.0.0.1:" .. port
    key = tokens.key("RS256", "tls-key")
    local metadata = cjson.encode({ issuer = issuer, jwks_uri = issuer .. "/jwks" })
    provider = http_mock.new("127.0.0.1:" .. port .. " ssl", {
      ["= /.well-known/openid-configuration"] = {
        access = string.format("ngx.say(%q)", metadata),
      },
      ["= /jwks"] = { access = string.format("ngx.say(%q)", tokens.jwks(key)) },
    }, {
      prefix = "servroot_oidc_tls_provider",
      directives = {
        'ssl_certificate "' .. certs .. '/provider-chain.crt";',
        'ssl_certificate_key "' .. certs .. '/provider.key";',
      },
    })
    assert(provider:start())
  end)

  lazy_teardown(function()
    if provider then
      provider:stop()
    end
    assert(dir.rmtree(certs))
  end)

  after_each(function()
    if client then
      client:close()
      client = nil
    end
    helpers.stop_kong()
  end)

  local function request(depth, trusted, iss)
    iss = iss or issuer
    local config = {
      _format_version = "3.0",
      services = { {
        name = "echo",
        url = helpers.mock_upstream_url,
        routes = { { paths = { "/request" }, strip_path = false } },
        plugins = { { name = "kyorux-oidc", config = { issuer = iss, audiences = { "api" } } } },
      } },
    }
    assert(helpers.start_kong({
      database = "off",
      nginx_conf = "spec/fixtures/custom_nginx.template",
      declarative_config_string = cjson.encode(config),
      lua_ssl_trusted_certificate = trusted and certs .. "/root.crt" or "system",
      lua_ssl_verify_depth = depth,
    }))
    client = helpers.proxy_client()
    return assert(client:send {
      method = "GET",
      path = "/request",
      headers = { Authorization = "Bearer " .. tokens.sign(key, tokens.claims(iss)) },
    })
  end

  it("verifies the provider chain at the default depth", function()
    assert.res_status(200, request(nil, true))
  end)

  it("verifies the provider chain at depth 2", function()
    assert.res_status(200, request(2, true))
  end)

  it("returns 503 and logs one actionable error at depth 1", function()
    local res = request(1, true)
    -- Kyorux: the gateway can add a request ID to the standard error body.
    local body = cjson.decode(assert.res_status(503, res))
    assert.equal("Service Unavailable", body.message)
    assert.is_nil(res.headers["WWW-Authenticate"])

    local logs = assert(file.read(errlog))
    local diagnostic = "%[error%][^\n]*TLS handshake with provider 127%.0%.0%.1:%d+ failed: ([^\n]+)%. " ..
                       "Check lua_ssl_verify_depth and lua_ssl_trusted_certificate%."
    local _, diagnostics = logs:gsub(diagnostic, "")
    assert.equal(1, diagnostics, logs)
    -- Kyorux: a depth-limited lookup can report a missing issuer in the cosocket.
    local reason = logs:match(diagnostic)
    assert.is_true(reason == "22: certificate chain too long"
                   or reason == "20: unable to get local issuer certificate", reason)
    assert.not_matches("cannot fetch discovery", logs, nil, true)
    assert.not_matches("provider unavailable (bearer)", logs, nil, true)
  end)

  it("rejects the chain when its root is absent from the trusted store", function()
    assert.res_status(503, request(nil, false))
    local logs = assert(file.read(errlog))
    local diagnostic = "%[error%][^\n]*TLS handshake with provider 127%.0%.0%.1:%d+ failed: %d+: [^\n]+%. " ..
                       "Check lua_ssl_verify_depth and lua_ssl_trusted_certificate%."
    local _, diagnostics = logs:gsub(diagnostic, "")
    assert.equal(1, diagnostics, logs)
  end)

  it("reports a handshake failure that is not a verification error as a provider error", function()
    -- a provider that answers plain HTTP on its https port
    local port = helpers.get_available_port()
    local plain = http_mock.new("127.0.0.1:" .. port, {
      ["= /.well-known/openid-configuration"] = { access = "ngx.say('{}')" },
    }, { prefix = "servroot_oidc_tls_plain" })
    assert(plain:start())
    finally(function() plain:stop() end)
    local plain_issuer = "https://127.0.0.1:" .. port
    local res = request(nil, true, plain_issuer)
    local body = cjson.decode(assert.res_status(503, res))
    assert.equal("Service Unavailable", body.message)
    local logs = assert(file.read(errlog))
    assert.matches("TLS handshake failed: ", logs, nil, true)
    assert.not_matches("Check lua_ssl_verify_depth", logs, nil, true)
  end)
end)
