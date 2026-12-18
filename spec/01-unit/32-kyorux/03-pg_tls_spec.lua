-- Kyorux: TLS to PostgreSQL with SNI and client certificates (#69), unit tests

local pg_tls = require "kong.kyorux.pg_tls"
local conf_loader = require "kong.conf_loader"


local CERT = "spec/fixtures/kong_clustering_client.crt"
local KEY  = "spec/fixtures/kong_clustering_client.key"


-- a fake nginx cosocket recording what the handshake receives
local function fake_nginx_sock()
  local sock = { calls = {} }
  function sock:setclientcert(cert, key)
    self.calls[#self.calls + 1] = "setclientcert"
    self.cert, self.key = cert, key
    return true
  end
  function sock:sslhandshake(reused, server_name, verify)
    self.calls[#self.calls + 1] = "sslhandshake"
    self.server_name, self.verify = server_name, verify
    return true
  end
  return sock
end


describe("kyorux pg_tls", function()
  describe("sni_for()", function()
    it("returns host names", function()
      assert.equal("db.example.com", pg_tls.sni_for("db.example.com"))
      assert.equal("localhost", pg_tls.sni_for("localhost"))
    end)

    it("never returns IP literals or empty values", function()
      assert.is_nil(pg_tls.sni_for("10.0.0.1"))
      assert.is_nil(pg_tls.sni_for("::1"))
      assert.is_nil(pg_tls.sni_for("[2001:db8::1]"))
      assert.is_nil(pg_tls.sni_for(""))
      assert.is_nil(pg_tls.sni_for(nil))
    end)
  end)

  describe("load_client_cert()", function()
    it("parses a PEM certificate and key", function()
      local cert, key, err = pg_tls.load_client_cert(CERT, KEY)
      assert.is_nil(err)
      assert.equal("cdata", type(cert))
      assert.equal("cdata", type(key))
    end)

    it("fails on missing files", function()
      local cert, key, err = pg_tls.load_client_cert("/nonexistent.crt", KEY)
      assert.is_nil(cert)
      assert.is_nil(key)
      assert.matches("cannot read PostgreSQL client certificate", err, nil, true)

      cert, key, err = pg_tls.load_client_cert(CERT, "/nonexistent.key")
      assert.is_nil(cert)
      assert.is_nil(key)
      assert.matches("cannot read PostgreSQL client key", err, nil, true)
    end)

    it("fails on files that are not PEM", function()
      local cert, _, err = pg_tls.load_client_cert("kong.conf.default", KEY)
      assert.is_nil(cert)
      assert.matches("invalid PostgreSQL client certificate", err, nil, true)

      local _
      cert, _, err = pg_tls.load_client_cert(CERT, CERT)
      assert.is_nil(cert)
      assert.matches("invalid PostgreSQL client key", err, nil, true)
    end)
  end)

  describe("apply() on nginx sockets", function()
    it("sends the host as SNI and keeps verify", function()
      local sock = fake_nginx_sock()
      pg_tls.apply({ sock = sock, sock_type = "nginx" },
                   { ssl = true, host = "db.example.com" })
      assert(sock:sslhandshake(false, nil, true))
      assert.equal("db.example.com", sock.server_name)
      assert.is_true(sock.verify)
      assert.same({ "sslhandshake" }, sock.calls)
    end)

    it("sends no SNI for an IP address", function()
      local sock = fake_nginx_sock()
      pg_tls.apply({ sock = sock, sock_type = "nginx" },
                   { ssl = true, host = "127.0.0.1" })
      assert(sock:sslhandshake(false, nil, false))
      assert.is_nil(sock.server_name)
    end)

    it("sets the client certificate before the handshake", function()
      local cert, key = pg_tls.load_client_cert(CERT, KEY)
      local sock = fake_nginx_sock()
      pg_tls.apply({ sock = sock, sock_type = "nginx" },
                   { ssl = true, host = "db.example.com",
                     kyorux_client_cert = cert, kyorux_client_key = key })
      assert(sock:sslhandshake(false, nil, false))
      assert.same({ "setclientcert", "sslhandshake" }, sock.calls)
      assert.equal(cert, sock.cert)
      assert.equal(key, sock.key)
    end)

    it("does nothing without ssl", function()
      local sock = fake_nginx_sock()
      local handshake = sock.sslhandshake
      pg_tls.apply({ sock = sock, sock_type = "nginx" },
                   { ssl = false, host = "db.example.com" })
      assert.equal(handshake, sock.sslhandshake)
    end)
  end)

  describe("configuration", function()
    it("accepts a certificate and key", function()
      local conf, err = conf_loader(nil, { pg_ssl_cert = CERT, pg_ssl_cert_key = KEY })
      assert.is_nil(err)
      assert.equal(CERT, conf.pg_ssl_cert)
      assert.equal(KEY, conf.pg_ssl_cert_key)
      assert.is_nil(conf.pg_ro_ssl_cert)
    end)

    it("requires the certificate and key together", function()
      local conf, err = conf_loader(nil, { pg_ssl_cert = CERT })
      assert.is_nil(conf)
      assert.matches("pg_ssl_cert and pg_ssl_cert_key must be set together", err, nil, true)

      conf, err = conf_loader(nil, { pg_ro_ssl_cert_key = KEY })
      assert.is_nil(conf)
      assert.matches("pg_ro_ssl_cert and pg_ro_ssl_cert_key must be set together", err, nil, true)
    end)

    it("rejects missing files", function()
      local conf, err = conf_loader(nil, { pg_ssl_cert = "/nonexistent.crt", pg_ssl_cert_key = KEY })
      assert.is_nil(conf)
      assert.matches("pg_ssl_cert: no such file at /nonexistent.crt", err, nil, true)
    end)
  end)
end)
