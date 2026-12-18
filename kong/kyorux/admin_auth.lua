-- Kyorux: Admin API authentication (#2).
--
-- Spec: docs/specs/admin-api-auth.md
--
-- Tokens are configured as `<name>:<role>:<sha256-hex>` (only the hash is ever
-- configured or stored). The optional plaintext `kyorux_admin_auth_token` is
-- turned into such an entry by `prepare_conf` before the configuration is
-- written to the prefix (`.kong_env`) or printed.

local cjson    = require "cjson.safe"
local sha256   = require "kong.tools.sha256"
local pl_file  = require "pl.file"
local pl_path  = require "pl.path"


local ngx       = ngx
local kong      = kong
local type      = type
local ipairs    = ipairs
local pairs     = pairs
local rawget    = rawget
local tostring  = tostring
local fmt       = string.format
local sub       = string.sub
local lower     = string.lower
local match     = string.match
local io_open   = io.open
local os_date   = os.date
local floor     = math.floor


local _M = {}


local ENV_TOKEN_NAME  = "env"
local MIN_ENV_TOKEN_LEN = 32
local ROLES = { ro = true, rw = true }
local READ_METHODS = { GET = true, HEAD = true }

local UNAUTHORIZED = { message = "Unauthorized" }
local FORBIDDEN    = { message = "Forbidden" }
local WWW_AUTHENTICATE = 'Bearer realm="kong-admin"'

_M.CORS_ALLOW_HEADERS = "Kong-Admin-Token, Authorization, Content-Type"


-- per-worker state, built by init()
local state = {
  enabled = false,
  by_hash = nil,        -- sha256-hex -> { name = , role = }
  audit_path = nil,
  audit_reads = false,
  audit_fd = nil,
  gui_origins = nil,    -- set of allowed admin_gui_origin values
}


local function sha256_hex(s)
  return sha256.sha256_hex(s)
end
_M.sha256_hex = sha256_hex


local function trim(s)
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end


--- Parse one `<name>:<role>:<sha256-hex>` entry.
-- @return entry table, or nil and an error message (never contains the hash)
function _M.parse_token_line(line)
  if type(line) ~= "string" then
    return nil, "invalid token entry"
  end

  line = trim(line)
  local name, role, hash = match(line, "^([^:]*):([^:]*):([^:]*)$")
  if not name then
    return nil, "invalid token entry (expected <name>:<role>:<sha256-hex>)"
  end

  if not match(name, "^[a-z0-9][a-z0-9._-]*$") or #name > 63 then
    return nil, fmt("invalid token name '%s' (allowed: [a-z0-9][a-z0-9._-]{0,62})", name)
  end

  if not ROLES[role] then
    return nil, fmt("invalid role '%s' for token '%s' (expected 'ro' or 'rw')", role, name)
  end

  hash = lower(hash)
  if not match(hash, "^%x+$") or #hash ~= 64 then
    return nil, fmt("invalid hash for token '%s' (expected 64 hex characters, the SHA-256 of the token)", name)
  end

  return { name = name, role = role, hash = hash }
end


local function read_tokens_file(path)
  local content, err = pl_file.read(path)
  if not content then
    return nil, fmt("cannot read kyorux_admin_auth_tokens_file '%s': %s", path, tostring(err))
  end

  local lines = {}
  for line in (content .. "\n"):gmatch("([^\n]*)\n") do
    line = trim(line)
    if line ~= "" and sub(line, 1, 1) ~= "#" then
      lines[#lines + 1] = line
    end
  end

  return lines
end


--- Collect and validate every configured token.
-- @return map sha256-hex -> entry, or nil and a list of errors
function _M.load_tokens(conf)
  local errors = {}
  local by_hash, by_name = {}, {}

  local function add(line, source)
    local entry, err = _M.parse_token_line(line)
    if not entry then
      errors[#errors + 1] = source .. ": " .. err
      return
    end

    if by_name[entry.name] then
      errors[#errors + 1] = fmt("%s: duplicate token name '%s'", source, entry.name)
      return
    end

    if by_hash[entry.hash] then
      errors[#errors + 1] = fmt("%s: token '%s' has the same hash as token '%s'",
                                source, entry.name, by_hash[entry.hash].name)
      return
    end

    by_name[entry.name] = true
    by_hash[entry.hash] = { name = entry.name, role = entry.role }
  end

  for _, line in ipairs(conf.kyorux_admin_auth_tokens or {}) do
    add(line, "kyorux_admin_auth_tokens")
  end

  if conf.kyorux_admin_auth_tokens_file then
    local lines, err = read_tokens_file(conf.kyorux_admin_auth_tokens_file)
    if not lines then
      errors[#errors + 1] = err

    else
      for _, line in ipairs(lines) do
        add(line, "kyorux_admin_auth_tokens_file")
      end
    end
  end

  -- plaintext token not yet converted by prepare_conf (validation path).
  -- The current environment value always wins over an `env` entry left in
  -- .kong_env by a previous start (token rotation).
  local plain = conf.kyorux_admin_auth_token
  if plain then
    for h, e in pairs(by_hash) do
      if e.name == ENV_TOKEN_NAME then
        by_hash[h] = nil
        by_name[ENV_TOKEN_NAME] = nil
      end
    end
    add(ENV_TOKEN_NAME .. ":rw:" .. sha256_hex(plain), "kyorux_admin_auth_token")
  end

  if #errors > 0 then
    return nil, errors
  end

  return by_hash
end


--- Validation used by the configuration parser.
-- @return list of error strings (empty when valid)
function _M.validate(conf)
  local errors = {}

  local plain = conf.kyorux_admin_auth_token
  if plain and #plain < MIN_ENV_TOKEN_LEN then
    errors[#errors + 1] = fmt("kyorux_admin_auth_token must be at least %d characters long",
                              MIN_ENV_TOKEN_LEN)
    return errors
  end

  local by_hash, errs = _M.load_tokens(conf)
  if not by_hash then
    for _, e in ipairs(errs) do
      errors[#errors + 1] = e
    end
    return errors
  end

  if conf.kyorux_admin_auth and next(by_hash) == nil then
    errors[#errors + 1] = "kyorux_admin_auth is on but no tokens are configured " ..
                          "(set kyorux_admin_auth_token, kyorux_admin_auth_tokens " ..
                          "or kyorux_admin_auth_tokens_file; generate one with " ..
                          "'kong kyorux admin-token')"
  end

  return errors
end


--- Replace the plaintext token with its hashed entry, so it never reaches
-- `.kong_env`, `kong config` output or logs. Idempotent.
function _M.prepare_conf(conf)
  local plain = conf.kyorux_admin_auth_token
  if not plain then
    return
  end

  -- replace any `env` entry (from .kong_env of a previous start)
  local copy = {}
  for _, l in ipairs(conf.kyorux_admin_auth_tokens or {}) do
    if not match(trim(l), "^" .. ENV_TOKEN_NAME .. ":") then
      copy[#copy + 1] = l
    end
  end
  copy[#copy + 1] = ENV_TOKEN_NAME .. ":rw:" .. sha256_hex(plain)
  conf.kyorux_admin_auth_tokens = copy

  conf.kyorux_admin_auth_token = nil
end


local function is_loopback(ip)
  if not ip then
    return false
  end

  ip = lower(ip):gsub("^%[", ""):gsub("%]$", "")
  return ip == "localhost"
      or ip == "::1"
      or ip == "0000:0000:0000:0000:0000:0000:0000:0001"  -- as normalized by Kong
      or match(ip, "^127%.%d+%.%d+%.%d+$") ~= nil
end
_M.is_loopback = is_loopback


--- Exposure rules of spec §7, evaluated once listeners are parsed.
-- @return ok, or nil and an error; plus a list of warnings/notices
function _M.check_exposure(conf)
  local messages = {}

  -- the audit destination must outlive the starting CLI
  local audit = conf.kyorux_admin_auth and conf.kyorux_admin_audit_log
  -- nginx_daemon is an ngx_boolean ("on"/"off" string), aliased to nginx_main_daemon
  local daemon = conf.nginx_main_daemon
  if daemon == nil then
    daemon = conf.nginx_daemon
  end
  daemon = daemon == true or daemon == "on"
  if (audit == "/dev/stdout" or audit == "/dev/stderr") and daemon then
    return nil, "kyorux_admin_audit_log = " .. audit .. " requires nginx_daemon = off " ..
                "(with a daemonized nginx the audit log would be lost)", messages
  end

  -- data planes render no Admin API server
  if conf.role == "data_plane" then
    return true, nil, messages
  end

  for _, l in ipairs(conf.admin_listeners or {}) do
    if not is_loopback(l.ip) then
      local addr = l.ip .. ":" .. tostring(l.port)

      if not conf.kyorux_admin_auth then
        if conf.kyorux_admin_exposure == "error" then
          return nil, fmt("Admin API exposed on %s without authentication; " ..
                          "enable kyorux_admin_auth, listen on 127.0.0.1, or set " ..
                          "kyorux_admin_exposure = warn", addr), messages
        end

        -- default (warn): start like Kong does, so migrations are transparent
        messages[#messages + 1] = {
          level = "warn",
          msg = fmt("Admin API exposed on %s without authentication; anyone who " ..
                    "can reach it controls the gateway. Enable kyorux_admin_auth " ..
                    "(see docs/specs/admin-api-auth.md)", addr),
        }

      elseif not l.ssl then
        messages[#messages + 1] = {
          level = "info",
          msg = fmt("Admin API on %s has no TLS; tokens travel in clear unless " ..
                    "a load balancer in front terminates TLS on a private network", addr),
        }
      end
    end
  end

  return true, nil, messages
end


local function resolve_audit_path(conf)
  local p = conf.kyorux_admin_audit_log
  if not p or p == "off" then
    return nil
  end

  if sub(p, 1, 1) ~= "/" then
    p = pl_path.join(conf.prefix, p)
  end

  return p
end


--- Per-worker initialization (called from Kong.init).
function _M.init(conf)
  state.enabled = conf.kyorux_admin_auth == true
  state.by_hash = nil
  state.audit_fd = nil
  state.audit_path = nil
  state.audit_reads = conf.kyorux_admin_audit_reads == true
  state.gui_origins = nil

  if not state.enabled then
    return true
  end

  local by_hash, errs = _M.load_tokens(conf)
  if not by_hash then
    return nil, "invalid Admin API tokens: " .. table.concat(errs, "; ")
  end

  if next(by_hash) == nil then
    return nil, "kyorux_admin_auth is on but no tokens are configured"
  end

  state.by_hash = by_hash
  state.audit_path = resolve_audit_path(conf)

  -- Opened here, in the master process during init, so the workers (which
  -- run as an unprivileged user) inherit the descriptor, like nginx does with
  -- its own logs. O_APPEND keeps concurrent worker writes from interleaving.
  if state.audit_path and ngx.get_phase() == "init"
     and ngx.config.subsystem == "http"
  then
    local fd, err = io_open(state.audit_path, "a")
    if not fd then
      return nil, "cannot open kyorux_admin_audit_log '" .. state.audit_path .. "': " .. tostring(err)
    end
    fd:setvbuf("line")
    state.audit_fd = fd
  end

  local origins = conf.admin_gui_origin
  if origins and #origins > 0 then
    state.gui_origins = {}
    for _, o in ipairs(origins) do
      state.gui_origins[o] = true
    end
  end

  return true
end


function _M.enabled()
  return state.enabled
end


--- Read the token from the request headers (spec §5.1).
-- @return token, or nil and a reason ("missing" | "ambiguous")
function _M.extract_token(headers)
  local admin = headers["kong-admin-token"]
  local authz = headers["authorization"]

  if type(admin) == "table" or type(authz) == "table"
     -- `Kong_Admin_Token` (underscores_in_headers is on). rawget: the headers
     -- table's __index maps "_" to "-" and would find Kong-Admin-Token itself
     or rawget(headers, "kong_admin_token") ~= nil
  then
    return nil, "ambiguous"
  end

  -- an Authorization header that is not a bearer token is ignored
  local bearer = authz and lower(sub(authz, 1, 7)) == "bearer "
                 and match(sub(authz, 8), "^%s*(%S+)%s*$") or nil

  if admin and bearer then
    return nil, "ambiguous"
  end

  local token = admin or bearer
  if not token or token == "" then
    return nil, "missing"
  end

  return token
end


--- Role check (spec §5.2). Pure function.
function _M.allowed(role, method)
  if role == "rw" then
    return true
  end

  if role == "ro" then
    return READ_METHODS[method] == true
  end

  return false
end


local function origin_allowed(origin)
  return origin and state.gui_origins and state.gui_origins[origin] == true
end
_M.origin_allowed = origin_allowed


local function warn_outside_request(...)
  -- nginx appends the request line (which may hold a secret in the path,
  -- e.g. /oauth2_tokens/<token>) to every log written in request context;
  -- a timer has no request, so only this message is written.
  local msg = table.concat({ ... })
  local ok = ngx.timer.at(0, function()
    ngx.log(ngx.WARN, msg)
  end)
  if not ok then
    ngx.log(ngx.WARN, "[kyorux] Admin API request denied")
  end
end


local function cors_headers(origin, preflight)
  if not origin_allowed(origin) then
    return nil
  end

  local h = {
    ["Access-Control-Allow-Origin"] = origin,
    ["Access-Control-Allow-Credentials"] = "true",
    ["Vary"] = "Origin",
  }
  if preflight then
    h["Access-Control-Allow-Headers"] = _M.CORS_ALLOW_HEADERS
    h["Access-Control-Allow-Methods"] = "GET, HEAD, POST, PUT, PATCH, DELETE, OPTIONS"
  end
  return h
end


local function deny(status, reason, origin)
  local ctx = ngx.ctx

  warn_outside_request("[kyorux] Admin API ",
                       status == 401 and "authentication" or "authorization",
                       " failed (", reason, ") from ", ngx.var.remote_addr, ": ",
                       ngx.req.get_method(), " ", ctx.kyorux_admin_route or "(unmatched route)")

  local headers = cors_headers(origin) or {}
  if status == 401 then
    headers["WWW-Authenticate"] = WWW_AUTHENTICATE
    return kong.response.exit(401, UNAUTHORIZED, headers)
  end

  return kong.response.exit(403, FORBIDDEN, headers)
end


--- Lapis before_filter: must run before any other Admin API filter.
function _M.before_filter(self)
  -- route pattern (e.g. /oauth2_tokens/:oauth2_tokens), never the raw path:
  -- some endpoints are addressed by secrets. Also used by the admin access
  -- log format (#61), with or without authentication.
  ngx.ctx.kyorux_admin_route = self.route_name
  if self.route_name then
    ngx.var.kyorux_admin_route = self.route_name
  end

  if not state.enabled then
    return
  end

  local method = ngx.req.get_method()
  local headers = ngx.req.get_headers(0)
  local origin = headers["origin"]
  if type(origin) == "table" then
    origin = nil
  end

  if method == "OPTIONS" and not headers["kong-admin-token"]
     and not headers["authorization"]
     and headers["access-control-request-method"]
     and origin_allowed(origin)
  then
    -- CORS preflight from the configured admin GUI origin: carries no
    -- credentials, answered here without reaching any route handler
    ngx.ctx.kyorux_admin_preflight = true
    return kong.response.exit(204, nil, cors_headers(origin, true))
  end

  local token, reason = _M.extract_token(headers)
  if not token then
    return deny(401, reason, origin)
  end

  local entry = state.by_hash[sha256_hex(token)]
  if not entry then
    return deny(401, "unknown token", origin)
  end

  ngx.ctx.kyorux_admin = entry

  if not _M.allowed(entry.role, method) then
    return deny(403, "role " .. entry.role, origin)
  end

  -- read-only tokens never see secrets (#62)
  if entry.role == "ro" then
    local redact = require "kong.kyorux.redact"
    if redact.DENIED_ROUTES[self.route_name] then
      return deny(403, "role ro on " .. self.route_name, origin)
    end
    ngx.ctx.kyorux_redact = true
    ngx.ctx.kyorux_redact_route = self.route_name
  end
end


local function iso_now()
  local now = ngx.now()
  local sec = floor(now)
  return os_date("!%Y-%m-%dT%H:%M:%S", sec) .. fmt(".%03dZ", floor((now - sec) * 1000))
end


local function audit_write(line)
  if not state.audit_fd then
    local fd, err = io_open(state.audit_path, "a")
    if not fd then
      ngx.log(ngx.ERR, "[kyorux] cannot open Admin API audit log '", state.audit_path, "': ", err)
      return
    end
    fd:setvbuf("line")
    state.audit_fd = fd
  end

  local ok, err = state.audit_fd:write(line, "\n")
  if not ok then
    ngx.log(ngx.ERR, "[kyorux] cannot write Admin API audit log: ", err)
    state.audit_fd:close()
    state.audit_fd = nil
  end
end


--- Log phase of the Admin API server (spec §6).
function _M.audit()
  if not state.enabled or not state.audit_path then
    return
  end

  local method = ngx.req.get_method()
  local status = ngx.status
  local denied = status == 401 or status == 403

  if READ_METHODS[method] and not denied and not state.audit_reads then
    return
  end

  if ngx.ctx.kyorux_admin_preflight then
    return
  end

  local entry = ngx.ctx.kyorux_admin
  local node = kong and kong.node and kong.node.get_hostname and kong.node.get_hostname() or nil

  local line = cjson.encode({
    event = "kyorux.admin_audit", -- fixed tag to filter it in shared streams (stdout)
    ts = iso_now(),
    token = entry and entry.name or "-",
    role = entry and entry.role or "-",
    method = method,
    route = ngx.ctx.kyorux_admin_route or "(unmatched route)",
    status = status,
    client_ip = ngx.var.remote_addr,
    request_id = ngx.var.request_id,
    node = node,
  })

  if line then
    audit_write(line)
  end
end


-- test helper
function _M._reset()
  if state.audit_fd then
    state.audit_fd:close()
  end
  state.enabled = false
  state.by_hash = nil
  state.audit_fd = nil
  state.audit_path = nil
  state.audit_reads = false
  state.gui_origins = nil
end


return _M
