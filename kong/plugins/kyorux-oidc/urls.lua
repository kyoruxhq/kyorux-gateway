-- Kyorux: OpenID Connect plugin (#182), the https rule for provider URLs,
-- shared by the schema (configured URLs) and discovery (advertised ones).


local type = type
local ipairs = ipairs
local tonumber = tonumber
local lower = string.lower
local match = string.match
local sub = string.sub
local find = string.find


local _M = {}


-- localhost, ::1 (in any spelling: [::1], [0:0:0:0:0:0:0:1], ...) or an
-- IPv4 literal in 127.0.0.0/8. Host names are never resolved here, so a name
-- that merely starts with "127." is not loopback.
local function is_loopback(host)
  if host == "localhost" then
    return true
  end
  local v6 = match(host, "^%[(.*)%]$") or host
  if find(v6, ":", 1, true) then
    -- every group zero but the last, which is 1
    return match(v6, "^[0:]*:0*1$") ~= nil
  end
  local a, b, c, d = match(host, "^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
  if not a then
    return false
  end
  for _, octet in ipairs({ a, b, c, d }) do
    if #octet > 3 or tonumber(octet) > 255 then
      return false
    end
  end
  return tonumber(a) == 127
end
_M.is_loopback = is_loopback


-- Kyorux (#217): only an @ in the authority delimits user info. LuaSocket
-- can include a query in its authority when there is no slash after the host.
function _M.has_userinfo(value)
  local authority = match(value, "^[^:]+://([^/?#]*)")
  return authority ~= nil and find(authority, "@", 1, true) ~= nil
end


-- https always; http only for loopback hosts with TLS verification off
-- (local development and tests). Returns true, or nil and the reason.
--
-- Kyorux (#222): the host is read the way the HTTP client (lua-resty-http)
-- reads it, the authority ending at the first "/", "?" or "#", so the
-- loopback rule is checked on the host that is actually connected to.
-- LuaSocket's url.parse ends the authority at "/" only: for
-- "http://idp.test?x=@127.0.0.1" it reports host 127.0.0.1 while the client
-- connects to idp.test. Fragments have no meaning in a provider URL and are
-- refused, so nothing after "#" can be read as part of the host either.
-- The loopback rule looks at the host exactly as written (lowercased): a
-- trailing dot ("localhost.", "127.0.0.1.") makes it a name the resolver
-- sends to DNS, so it is not loopback. For an IPv6 literal the client keeps
-- everything up to the last "]" of the URL as the host, so a "]" after a
-- bracketed host is refused: the host string the client uses (also the one
-- it hands to a proxy) is then exactly the checked one.
function _M.check_provider_url(value, ssl_verify)
  if type(value) ~= "string" then
    return nil, "must be an absolute URL"
  end
  if find(value, "#", 1, true) then
    return nil, "must not contain a fragment"
  end
  -- Kyorux (#226): the client writes the path into the request line as is
  if find(value, "[%c%s]") then
    return nil, "must not contain whitespace or control characters"
  end
  if _M.has_userinfo(value) then
    return nil, "must not contain user info"
  end
  local scheme, authority = match(value, "^(%a[%w+.-]*)://([^/?#]*)")
  if not authority or not _M.parse_authority(authority) then
    return nil, "must be an absolute URL"
  end
  if sub(authority, 1, 1) == "[" and find(value, "]", #scheme + 3 + #authority + 1, true) then
    return nil, "must be an absolute URL"
  end
  scheme = lower(scheme)
  if scheme == "https" then
    return true
  end
  local host = lower(match(authority, "^%[[^%]]*%]") or match(authority, "^[^:]*"))
  if scheme == "http" and ssl_verify == false and is_loopback(host) then
    return true
  end
  return nil, "must use https (http is only accepted for loopback hosts with ssl_verify = false)"
end


-- The host of an absolute URL as the HTTP client reads it (lowercased, IPv6
-- literals kept in brackets), or nil.
function _M.url_host(value)
  local authority = type(value) == "string" and match(value, "^%a[%w+.-]*://([^/?#]*)")
  if not authority or _M.has_userinfo(value) then
    return nil
  end
  return lower(match(authority, "^%[[^%]]*%]") or match(authority, "^[^:]*"))
end


-- Kyorux: origins and authorities for the logout origin check (#203).
local DEFAULT_PORT = { http = 80, https = 443 }
_M.DEFAULT_PORT = DEFAULT_PORT


-- "host[:port]" -> host (lowercased, one trailing dot removed, IPv6
-- literals kept in brackets), port (number, or nil when absent). nil for
-- anything else: userinfo, paths, lists, a non-numeric or out-of-range port.
function _M.parse_authority(value)
  if type(value) ~= "string" or value == "" or #value > 300 then
    return nil
  end
  value = lower(value)
  local host, rest
  if sub(value, 1, 1) == "[" then
    host, rest = match(value, "^(%[[%x:.]+%])(.*)$")
  else
    host, rest = match(value, "^([%w._-]+)(.*)$")
    if host and sub(host, -1) == "." then
      host = sub(host, 1, -2)
    end
  end
  if not host or host == "" or host == "." then
    return nil
  end
  local port
  if rest ~= "" then
    local digits = match(rest, "^:(%d+)$")
    port = digits and #digits <= 5 and tonumber(digits)
    if not port or port < 1 or port > 65535 then
      return nil
    end
  end
  return host, port
end


-- "scheme://host[:port]" (http or https) -> scheme, host, port, with the
-- scheme's default port as nil. nil for anything else, "null" included.
function _M.parse_origin(value)
  if type(value) ~= "string" then
    return nil
  end
  local scheme, authority = match(lower(value), "^(https?)://(.+)$")
  if not scheme or find(authority, "/", 1, true) then
    return nil
  end
  local host, port = _M.parse_authority(authority)
  if not host then
    return nil
  end
  if port == DEFAULT_PORT[scheme] then
    port = nil
  end
  return scheme, host, port
end


-- The canonical form browsers send: lowercase, no default port, no
-- trailing dot.
function _M.serialize_origin(scheme, host, port)
  return scheme .. "://" .. host .. (port and ":" .. port or "")
end


return _M
