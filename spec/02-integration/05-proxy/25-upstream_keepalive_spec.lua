local helpers = require "spec.helpers"
local ssl_fixtures = require "spec.fixtures.ssl"


local fixtures = {
  http_mock = {
    upstream_mtls = [[
      server {
          listen 16798 ssl;

          ssl_certificate        ../spec/fixtures/mtls_certs/example.com.crt;
          ssl_certificate_key    ../spec/fixtures/mtls_certs/example.com.key;
          ssl_client_certificate ../spec/fixtures/mtls_certs/ca.crt;
          ssl_verify_client      on;
          ssl_session_tickets    off;
          ssl_session_cache      off;
          keepalive_requests     10;

          location = / {
              echo '$ssl_client_fingerprint';
          }

          # Kyorux: connection serial number as seen by the upstream
          location = /conn {
              echo '$connection';
          }
      }
  ]],
    -- Kyorux (#141 review): a custom template's proxy location without
    -- proxy_ssl_name; the keepalive pool name must not become the TLS name
    custom_proxy = [[
      server {
          listen 16799;
          rewrite_by_lua_block { Kong.rewrite() }
          access_by_lua_block { Kong.access() }
          header_filter_by_lua_block { Kong.header_filter() }
          body_filter_by_lua_block { Kong.body_filter() }
          log_by_lua_block { Kong.log() }

          location / {
              default_type '';
              set $ctx_ref                     '';
              set $upstream_te                 '';
              set $upstream_via                '';
              set $upstream_host               '';
              set $upstream_upgrade            '';
              set $upstream_connection         '';
              set $upstream_scheme             '';
              set $upstream_uri                '';
              set $upstream_x_forwarded_for    '';
              set $upstream_x_forwarded_proto  '';
              set $upstream_x_forwarded_host   '';
              set $upstream_x_forwarded_port   '';
              set $upstream_x_forwarded_path   '';
              set $upstream_x_forwarded_prefix '';
              set $kong_proxy_mode             'http';
              proxy_http_version    1.1;
              proxy_set_header      Host       $upstream_host;
              proxy_set_header      Connection $upstream_connection;
              proxy_ssl_server_name on;
              proxy_pass            $upstream_scheme://kong_upstream$upstream_uri;
          }
      }
  ]]
  },
}


describe("#postgres upstream keepalive", function()
  local proxy_client
  local ca_certificate, client_cert1, client_cert2

  local function start_kong(opts)
    local kopts = {
      log_level  = "debug",
      database   = "postgres",
      nginx_conf = "spec/fixtures/custom_nginx.template",
    }

    for k, v in pairs(opts or {}) do
      kopts[k] = v
    end

    helpers.clean_logfile()

    assert(helpers.start_kong(kopts, nil, nil, fixtures))

    proxy_client = helpers.proxy_client()
  end

  lazy_setup(function()
    local bp = helpers.get_db_utils("postgres", {
      "routes",
      "services",
      "certificates",
      "ca_certificates",
    })

    ca_certificate = assert(bp.ca_certificates:insert({
      cert = ssl_fixtures.cert_ca,
    }))

    client_cert1 = bp.certificates:insert {
      cert = ssl_fixtures.cert_client,
      key = ssl_fixtures.key_client,
    }

    client_cert2 = bp.certificates:insert {
      cert = ssl_fixtures.cert_client2,
      key = ssl_fixtures.key_client2,
    }

    -- upstream TLS
    bp.routes:insert {
      hosts = { "one.test" },
      preserve_host = true,
      service = bp.services:insert {
        protocol = helpers.mock_upstream_ssl_protocol,
        host = helpers.mock_upstream_hostname,
        port = helpers.mock_upstream_ssl_port,
        tls_verify = false,
        tls_verify_depth = 3,
        ca_certificates = { ca_certificate.id },
      },
    }

    bp.routes:insert {
      hosts = { "two.test" },
      preserve_host = true,
      service = bp.services:insert {
        protocol = helpers.mock_upstream_ssl_protocol,
        host = helpers.mock_upstream_hostname,
        port = helpers.mock_upstream_ssl_port,
        tls_verify = false,
        tls_verify_depth = 3,
        ca_certificates = { ca_certificate.id },
      },
    }

    -- crc32 collision upstream TLS
    bp.routes:insert {
      hosts = { "plumless.xxx" },
      preserve_host = true,
      service = bp.services:insert {
        protocol = helpers.mock_upstream_ssl_protocol,
        host = helpers.mock_upstream_hostname,
        port = helpers.mock_upstream_ssl_port,
      },
    }

    bp.routes:insert {
      hosts = { "buckeroo.xxx" },
      preserve_host = true,
      service = bp.services:insert {
        protocol = helpers.mock_upstream_ssl_protocol,
        host = helpers.mock_upstream_hostname,
        port = helpers.mock_upstream_ssl_port,
      },
    }

    -- upstream mTLS
    bp.routes:insert {
      hosts = { "example.test", },
      service = bp.services:insert {
        url = "https://127.0.0.1:16798/",
        client_certificate = client_cert1,
        tls_verify = false,
        tls_verify_depth = 3,
        ca_certificates = { ca_certificate.id },
      },
    }

    bp.routes:insert {
      hosts = { "example2.test", },
      service = bp.services:insert {
        url = "https://127.0.0.1:16798/",
        client_certificate = client_cert2,
        tls_verify = false,
        tls_verify_depth = 3,
        ca_certificates = { ca_certificate.id },
      },
    }
  end)


  after_each(function()
    if proxy_client then
      proxy_client:close()
    end

    helpers.stop_kong()
  end)


  it("pools by host|port|sni when upstream is https", function()
    start_kong()

    local res = assert(proxy_client:send {
      method = "GET",
      path = "/echo_sni",
      headers = {
        Host = "one.test",
      }
    })
    local body = assert.res_status(200, res)
    assert.equal("SNI=one.test", body)
    assert.errlog()
          .has
          .line([[enabled connection keepalive \(pool=[A-F0-9.:]+\|\d+\|one.test\|false\|3\|]] ..
                ca_certificate.id .. [[\|]])

    assert.errlog()
          .has.line([[lua balancer: keepalive no free connection, host: 127\.0\.0\.1:\d+, name: [A-F0-9.:]+\|\d+\|one.test\|false\|3\|]] ..
                    ca_certificate.id .. [[\|]])
    assert.errlog()
          .has.line([[lua balancer: keepalive saving connection [A-F0-9]+, host: 127\.0\.0\.1:\d+, name: [A-F0-9.:]+\|\d+\|one.test\|false\|3\|]] ..
                    ca_certificate.id .. [[\|]])
    assert.errlog()
          .not_has.line([[keepalive: free connection pool]], true)

    local res = assert(proxy_client:send {
      method = "GET",
      path = "/echo_sni",
      headers = {
        Host = "two.test",
      }
    })
    local body = assert.res_status(200, res)
    assert.equal("SNI=two.test", body)
    assert.errlog()
          .has
          .line([[enabled connection keepalive \(pool=[A-F0-9.:]+\|\d+\|two.test\|false\|3\|]] ..
                ca_certificate.id .. [[\|]])

    assert.errlog()
          .has.line([[lua balancer: keepalive no free connection, host: 127\.0\.0\.1:\d+, name: [A-F0-9.:]+\|\d+\|two.test\|false\|3\|]] ..
                    ca_certificate.id .. [[\|]])
    assert.errlog()
          .has.line([[lua balancer: keepalive saving connection [A-F0-9]+, host: 127\.0\.0\.1:\d+, name: [A-F0-9.:]+\|\d+\|two.test\|false\|3\|]] ..
                    ca_certificate.id .. [[\|]])
    assert.errlog()
          .not_has.line([[keepalive: free connection pool]], true)

    local handle, result

    handle = io.popen([[grep 'lua balancer: keepalive no free connection' servroot/logs/error.log|wc -l]])
    result = handle:read("*l")
    handle:close()
    assert(tonumber(result) == 2)

    handle = io.popen([[grep 'lua balancer: keepalive saving connection' servroot/logs/error.log|wc -l]])
    result = handle:read("*l")
    handle:close()
    assert(tonumber(result) == 2)
  end)


  it("pools by host|port|sni|client_cert_id when upstream requires mTLS", function()
    start_kong()

    local res = assert(proxy_client:send {
      method = "GET",
      path = "/",
      headers = {
        Host = "example.test",
      }
    })
    local fingerprint_1 = assert.res_status(200, res)
    assert.not_equal("", fingerprint_1)

    local res = assert(proxy_client:send {
      method = "GET",
      path = "/",
      headers = {
        Host = "example2.test",
      }
    })
    local fingerprint_2 = assert.res_status(200, res)
    assert.not_equal("", fingerprint_2)

    assert.not_equal(fingerprint_1, fingerprint_2)

    assert.errlog()
          .has.line([[enabled connection keepalive \(pool=[0-9.]+\|\d+\|[0-9.]+:\d+\|false\|3\|]] ..
                    ca_certificate.id .. [[\|]] .. client_cert1.id)
    assert.errlog()
          .has.line([[lua balancer: keepalive no free connection, host: 127\.0\.0\.1:\d+, name: [0-9.]+\|\d+\|[0-9.]+:\d+\|false\|3\|]] ..
                    ca_certificate.id .. [[\|]].. client_cert1.id)
    assert.errlog()
          .has.line([[lua balancer: keepalive saving connection [A-F0-9]+, host: 127\.0\.0\.1:\d+, name: [0-9.]+\|\d+\|[0-9.]+:\d+\|false\|3\|]] ..
                    ca_certificate.id .. [[\|]] .. client_cert1.id)

    assert.errlog()
          .not_has.line([[keepalive: free connection pool]], true)
  end)


  it("upstream_keepalive_pool_size = 0 disables connection pooling", function()
    start_kong({
      upstream_keepalive_pool_size = 0,
    })

    local res = assert(proxy_client:send {
      method = "GET",
      path = "/echo_sni",
      headers = {
        Host = "one.test",
      }
    })
    local body = assert.res_status(200, res)
    assert.equal("SNI=one.test", body)
    assert.errlog()
          .not_has
          .line("enabled connection keepalive", true)

    local res = assert(proxy_client:send {
      method = "GET",
      path = "/echo_sni",
      headers = {
        Host = "two.test",
      }
    })
    local body = assert.res_status(200, res)
    assert.equal("SNI=two.test", body)
    assert.errlog()
          .not_has
          .line("enabled connection keepalive", true)

    assert.errlog()
          .not_has.line([[keepalive: free connection pool]], true)
  end)


  -- Kyorux: nginx >= 1.29.7 enables the upstream "keepalive" cache by default
  -- (matched by address only). Kyorux patches it back to off, so connection
  -- reuse depends only on upstream_keepalive_pool_size. Checked on the
  -- upstream side: the log lines above cannot see nginx's own cache.
  local function upstream_connections(n)
    local ids = {}
    for i = 1, n do
      local res = assert(proxy_client:send {
        method = "GET",
        path = "/conn",
        headers = {
          Host = "example.test",
        }
      })
      ids[i] = assert.res_status(200, res)
    end
    return ids
  end

  it("upstream_keepalive_pool_size = 0 opens a new upstream connection per request", function()
    start_kong({
      upstream_keepalive_pool_size = 0,
    })

    local ids = upstream_connections(3)
    assert.not_equal(ids[1], ids[2])
    assert.not_equal(ids[2], ids[3])
  end)

  it("default pool size reuses the upstream connection", function()
    start_kong()

    local ids = upstream_connections(3)
    assert.equal(ids[1], ids[2])
    assert.equal(ids[2], ids[3])
  end)


  it("zero idle timeout keeps the mTLS connection reusable across idle periods", function()
    start_kong({ upstream_keepalive_idle_timeout = 0 })

    local first = upstream_connections(1)[1]
    ngx.sleep(0.2)
    assert.equal(first, upstream_connections(1)[1])
    ngx.sleep(0.2)
    assert.equal(first, upstream_connections(1)[1])
  end)


  -- Kyorux (#141 review): ngx_lua copies set_current_peer's third argument
  -- (Kong's pool key) to the upstream TLS name; Kyorux patches it out, so a
  -- custom location without proxy_ssl_name sends nginx's default name, as Kong
  -- 3.9 does, never "ip|port|sni|tls_verify|...".
  it("custom location without proxy_ssl_name never sends the pool key as SNI", function()
    start_kong()

    local client = helpers.http_client("127.0.0.1", 16799)
    local res = assert(client:send {
      method = "GET",
      path = "/echo_sni",
      headers = {
        Host = "one.test",
      }
    })
    local body = assert.res_status(200, res)
    client:close()
    assert.not_matches("|", body, nil, true)
    assert.equal("SNI=kong_upstream", body)
  end)


  it("reuse upstream keepalive pool", function()
    start_kong()

    -- Kyorux (#141 review): every "|" of the pool name is escaped (an unescaped
    -- one splits the pattern into alternatives that match anything), and the
    -- second request must reuse the exact connection saved after the first.
    local pool = [[[0-9.]+\|\d+\|one\.test\|false\|3\|]] .. ca_certificate.id .. [[\|]]

    local res = assert(proxy_client:send {
      method = "GET",
      path = "/echo_sni",
      headers = {
        Host = "one.test",
      }
    })
    local body = assert.res_status(200, res)
    assert.equal("SNI=one.test", body)
    assert.errlog()
          .has.line([[enabled connection keepalive \(pool=]] .. pool)
    assert.errlog()
          .has.line([[lua balancer: keepalive no free connection, host: 127\.0\.0\.1:\d+, name: ]] .. pool)

    local handle = io.popen([[grep -Eo 'lua balancer: keepalive saving connection [0-9A-Fa-f]+' servroot/logs/error.log]] ..
                            [[ | head -1 | awk '{print $NF}']])
    local saved = handle:read("*l")
    handle:close()
    assert.is_truthy(saved and #saved > 0, "no connection saved to the keepalive pool")

    res = assert(proxy_client:send {
      method = "GET",
      path = "/echo_sni",
      headers = {
        Host = "one.test",
      }
    })
    body = assert.res_status(200, res)
    assert.equal("SNI=one.test", body)
    assert.errlog()
          .has.line([[lua balancer: keepalive reusing connection ]] .. saved ..
                    [[, host: 127\.0\.0\.1:\d+, name: ]] .. pool)
    assert.errlog()
          .not_has.line([[keepalive: free connection pool]], true)
  end)


  it("free upstream keepalive pool", function()
    start_kong({ upstream_keepalive_max_requests = 1, })

    local res = assert(proxy_client:send {
      method = "GET",
      path = "/echo_sni",
      headers = {
        Host = "one.test",
      }
    })
    local body = assert.res_status(200, res)
    assert.equal("SNI=one.test", body)
    assert.errlog()
          .has
          .line([[enabled connection keepalive \(pool=[A-F0-9.:]+\|\d+\|one.test\|false\|3\|]] ..
                ca_certificate.id .. [[\|]])

    assert.errlog()
          .has.line([[lua balancer: keepalive no free connection, host: 127\.0\.0\.1:\d+, name: 127\.0\.0\.1\|\d+\|one.test\|false\|3\|]] ..
                    ca_certificate.id .. [[\|]])
    assert.errlog()
          .has.line([[lua balancer: keepalive not saving connection [A-F0-9]+]])
    -- Kyorux (#141 review): the old "keepalive: free connection pool" line came
    -- from Kong's dynamic keepalive patch (gone with the native cache); its
    -- unescaped "|" made it match any line with a digit. "not saving
    -- connection" above is what max_requests = 1 must produce.

    assert.errlog()
          .not_has.line([[keepalive saving connection]], true)
  end)


  -- ensure same crc32 names don't hit same keepalive pool
  it("pools with crc32 collision", function()
    start_kong()

    local res = assert(proxy_client:send {
      method = "GET",
      path = "/echo_sni",
      headers = {
        Host = "plumless.xxx",
      }
    })
    local body = assert.res_status(200, res)
    assert.equal("SNI=plumless.xxx", body)
    assert.errlog()
          .has
          .line([[enabled connection keepalive \(pool=[A-F0-9.:]+\|\d+\|plumless.xxx]])

    local res = assert(proxy_client:send {
      method = "GET",
      path = "/echo_sni",
      headers = {
        Host = "buckeroo.xxx",
      }
    })
    local body = assert.res_status(200, res)
    assert.equal("SNI=buckeroo.xxx", body)
    assert.errlog()
          .has
          .line([[enabled connection keepalive \(pool=[A-F0-9.:]+\|\d+\|buckeroo.xxx]])

    local handle

    handle = io.popen([[grep 'enabled connection keepalive' servroot/logs/error.log]] .. "|" ..
                      [[grep -Eo 'pool=[A-F0-9.:]+\|\d+\|plumless.xxx']])
    local name1 = handle:read("*l")
    handle:close()

    handle = io.popen([[grep 'enabled connection keepalive' servroot/logs/error.log]] .. "|" ..
                      [[grep -Eo 'pool=[A-F0-9.:]+\|\d+\|buckeroo.xxx']])
    local name2 = handle:read("*l")
    handle:close()

    local crc1 = ngx.crc32_long(name1)
    local crc2 = ngx.crc32_long(name2)
    assert.equal(crc1, crc2)

    handle = io.popen([[grep 'lua balancer: keepalive saving connection' servroot/logs/error.log]] .. "|" ..
                      [[grep -Eo 'name: .*']])
    local upool_ptr1 = handle:read("*l")
    local upool_ptr2 = handle:read("*l")
    handle:close()

    assert.not_equal(upool_ptr1, upool_ptr2)
  end)


end)


-- Kyorux (#141 review): connections to the same backend address and SNI are
-- pooled separately per TLS verification policy. A connection opened (and
-- verified, or not verified) for one service must never serve a service whose
-- CA or tls_verify differs: that request has to make its own handshake.
describe("#postgres upstream keepalive TLS isolation", function()
  local proxy_client
  local hosts_file = "spec/fixtures/mtls_certs/hosts"
  local tls_fixtures = {
    http_mock = {
      upstream_tls = [[
        server {
            server_name example.com;
            listen 16797 ssl;

            ssl_certificate     ../spec/fixtures/mtls_certs/example.com.crt;
            ssl_certificate_key ../spec/fixtures/mtls_certs/example.com.key;
            ssl_session_tickets off;
            ssl_session_cache   off;

            location = /conn {
                echo '$connection';
            }
        }
    ]]
    },
  }

  lazy_setup(function()
    local bp = helpers.get_db_utils("postgres", {
      "routes",
      "services",
      "ca_certificates",
    })

    local right_ca = assert(bp.ca_certificates:insert({ cert = ssl_fixtures.cert_ca }))
    local wrong_ca = assert(bp.ca_certificates:insert({
      cert = assert(helpers.file.read("spec/fixtures/kong_clustering_ca.crt")),
    }))

    local function service(path, tls_verify, ca)
      bp.routes:insert {
        paths = { path },
        service = bp.services:insert {
          url = "https://example.com:16797/conn", -- domain name needed for hostname check
          tls_verify = tls_verify,
          tls_verify_depth = 3,
          ca_certificates = ca and { ca.id } or nil,
        },
      }
    end

    service("/verified", true, right_ca)
    service("/wrong-ca", true, wrong_ca)
    service("/unverified", false, nil)

    assert(helpers.start_kong({
      database   = "postgres",
      nginx_conf = "spec/fixtures/custom_nginx.template",
      -- Resolve the certificate hostname locally while retaining DNS for PostgreSQL.
      dns_hostsfile = hosts_file,
      resolver_hosts_file = hosts_file,
    }, nil, nil, tls_fixtures))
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

  local function get(path)
    return assert(proxy_client:send { method = "GET", path = path })
  end

  it("a verified idle connection never serves a service with another CA", function()
    local first = assert.res_status(200, get("/verified"))
    assert.res_status(502, get("/wrong-ca"))
    -- the verified pool still holds its own connection
    assert.equal(first, assert.res_status(200, get("/verified")))
  end)

  it("an unverified idle connection never serves a service that verifies", function()
    local first = assert.res_status(200, get("/unverified"))
    assert.res_status(502, get("/wrong-ca"))
    assert.equal(first, assert.res_status(200, get("/unverified")))
  end)

  it("services with different policies keep different upstream connections", function()
    local verified = assert.res_status(200, get("/verified"))
    local unverified = assert.res_status(200, get("/unverified"))
    assert.not_equal(verified, unverified)
  end)
end)
