-- Kyorux: TLS to PostgreSQL with SNI and client certificates (#69).
--
-- The bundled pgmoon (1.16.2) never sends TLS SNI (it calls
-- sslhandshake(false, nil, verify)), which breaks Kong behind SNI-routing
-- proxies and poolers (Kong/kong#14989), and never presents a client
-- certificate on nginx sockets, so pg_ssl_cert / pg_ssl_cert_key (documented
-- for Kong Enterprise) cannot work (Kong/kong#14956).
--
-- apply() wraps the handshake of a freshly created pgmoon connection, for
-- both socket types pgmoon uses:
--   nginx (request and timer phases, including `kong migrations`): set the
--     client certificate on the cosocket, then hand the SNI to sslhandshake;
--   luasocket (init and init_worker phases): same handshake
--     as pgmoon's, plus sni() before dohandshake(); the certificate and key
--     paths reach LuaSec through pgmoon's own options.

local ngx_ssl = require "ngx.ssl"
local pl_file = require "pl.file"


local type   = type
local pairs  = pairs
local find   = string.find
local match  = string.match


local _M = {}


-- SNI must be a host name, never an IP literal (RFC 6066 section 3)
function _M.sni_for(host)
  if type(host) ~= "string" or host == "" then
    return nil
  end
  if match(host, "^%d+%.%d+%.%d+%.%d+$") or find(host, ":", 1, true) then
    return nil
  end
  return host
end


--- Loads a PEM certificate chain and key for nginx sockets (once per
-- connector). Returns the parsed cdata objects, or nil and an error.
function _M.load_client_cert(cert_path, key_path)
  local cert_pem, err = pl_file.read(cert_path)
  if not cert_pem then
    return nil, nil, "cannot read PostgreSQL client certificate '" .. cert_path .. "': " .. tostring(err)
  end
  local key_pem
  key_pem, err = pl_file.read(key_path)
  if not key_pem then
    return nil, nil, "cannot read PostgreSQL client key '" .. key_path .. "': " .. tostring(err)
  end

  local cert
  cert, err = ngx_ssl.parse_pem_cert(cert_pem)
  if not cert then
    return nil, nil, "invalid PostgreSQL client certificate '" .. cert_path .. "': " .. tostring(err)
  end
  local key
  key, err = ngx_ssl.parse_pem_priv_key(key_pem)
  if not key then
    return nil, nil, "invalid PostgreSQL client key '" .. key_path .. "': " .. tostring(err)
  end
  return cert, key
end


local function wrap_nginx(sock, sni, cert, key)
  local handshake = sock.sslhandshake
  sock.sslhandshake = function(self, reused, server_name, verify, ...)
    if cert then
      local ok, err = self:setclientcert(cert, key)
      if not ok then
        return nil, "failed to set the PostgreSQL client certificate: " .. tostring(err)
      end
    end
    return handshake(self, reused, server_name or sni, verify, ...)
  end
end


-- pgmoon's LuaSocket sslhandshake (pgmoon/socket.lua) plus SNI
local function wrap_luasocket(proxy, sni)
  proxy.sslhandshake = function(self, opts)
    local ssl = require "ssl"
    local params = {
      mode = "client",
      protocol = "any",
      verify = "none",
      options = { "all", "no_sslv2", "no_sslv3", "no_tlsv1" },
    }
    for k, v in pairs(opts or {}) do
      params[k] = v
    end

    local sec_sock, err = ssl.wrap(self.sock, params)
    if not sec_sock then
      return false, err
    end
    if sni then
      sec_sock:sni(sni)
    end

    local ok
    ok, err = sec_sock:dohandshake()
    if not ok then
      return false, err
    end

    -- same bookkeeping as pgmoon: drop cached methods bound to the plain socket
    for k, v in pairs(self) do
      if k ~= "sock" and k ~= "sslhandshake" and type(v) == "function"
         and k ~= "send" and k ~= "settimeout" and k ~= "setkeepalive"
         and k ~= "getreusedtimes"
      then
        self[k] = nil
      end
    end
    self.sock = sec_sock
    return true
  end
end


--- Called right after pgmoon.new(config).
function _M.apply(connection, config)
  if not config.ssl or not connection or not connection.sock then
    return
  end

  local sni = _M.sni_for(config.host)
  if connection.sock_type == "nginx" then
    wrap_nginx(connection.sock, sni, config.kyorux_client_cert, config.kyorux_client_key)

  elseif connection.sock_type == "luasocket" then
    wrap_luasocket(connection.sock, sni)
  end
end


return _M
