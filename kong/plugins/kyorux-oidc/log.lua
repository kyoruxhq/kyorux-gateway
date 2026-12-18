-- Kyorux: OpenID Connect plugin (#182), logging. Spec: docs/specs/kyorux-oidc.md §9.3
--
-- nginx appends the request line to every error.log entry written while a
-- request is served. On the callback that line carries the authorization code
-- and state, so callback requests set `deferred` and their lines are written
-- from a timer, which has no request. If no timer can be created the line is
-- dropped rather than written with the request line.
local ngx = ngx
local kong = kong
local select = select
local tostring = tostring
local concat = table.concat
local gsub = string.gsub


local _M = {}


local LEVELS = {
  err = ngx.ERR,
  warn = ngx.WARN,
  notice = ngx.NOTICE,
  info = ngx.INFO,
  debug = ngx.DEBUG,
}


local function write(premature, level, msg)
  if not premature then
    ngx.log(level, "[kyorux-oidc] ", msg)
  end
end


local function message(...)
  local parts = {}
  for i = 1, select("#", ...) do
    parts[i] = tostring((select(i, ...)))
  end
  -- values can come from the request or the provider: no control characters
  return (gsub(concat(parts), "%c", " "))
end


-- Marks the current request as one whose request line must not be logged.
function _M.defer()
  ngx.ctx.kyorux_oidc_deferred = true
end


local function log(name, ...)
  local msg = message(...)
  local ok, ctx = pcall(function() return ngx.ctx end)
  if ok and ctx and ctx.kyorux_oidc_deferred then
    ngx.timer.at(0, write, LEVELS[name], msg)
    return
  end
  kong.log[name]("kyorux-oidc: ", msg)
end


function _M.err(...) return log("err", ...) end
function _M.warn(...) return log("warn", ...) end
function _M.notice(...) return log("notice", ...) end
function _M.info(...) return log("info", ...) end
function _M.debug(...) return log("debug", ...) end


_M._message = message


return _M
