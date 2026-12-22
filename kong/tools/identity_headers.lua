-- Kyorux: shared cleanup for gateway-managed identity headers.
local HEADERS = require("kong.constants").HEADERS

local _M = {}

function _M.names(names)
  local protected = {}
  for _, name in ipairs(names) do
    protected[name:lower():gsub("_", "-")] = true
  end
  return protected
end

-- Use raw names and read past the default request header limit. The PDK's
-- header lookup treats underscores and hyphens as equivalent.
function _M.clear(protected, aliases_only)
  if not next(protected) then
    return
  end

  local clear_header = kong.service.request.clear_header
  for name in pairs(ngx.req.get_headers(0, true)) do
    if not aliases_only or name:find("_", 1, true) then
      local normalized = name:lower():gsub("_", "-")
      if protected[normalized] then
        clear_header(name)
      end
    end
  end
end

local consumer_headers = {
  HEADERS.CONSUMER_ID,
  HEADERS.CONSUMER_CUSTOM_ID,
  HEADERS.CONSUMER_USERNAME,
  HEADERS.CREDENTIAL_IDENTIFIER,
  HEADERS.ANONYMOUS,
}

_M.consumer = _M.names(consumer_headers)
_M.groups = _M.names({ HEADERS.CONSUMER_GROUPS, HEADERS.AUTHENTICATED_GROUPS })
_M.oauth2 = _M.names({ "X-Authenticated-Scope", "X-Authenticated-UserId" })

consumer_headers[#consumer_headers + 1] = HEADERS.AUTHENTICATED_GROUPS
_M.session = _M.names(consumer_headers)
consumer_headers[#consumer_headers + 1] = HEADERS.CONSUMER_GROUPS
_M.consumer_and_groups = _M.names(consumer_headers)

_M.oauth2_consumer = _M.names({
  HEADERS.CONSUMER_ID,
  HEADERS.CONSUMER_CUSTOM_ID,
  HEADERS.CONSUMER_USERNAME,
  HEADERS.CREDENTIAL_IDENTIFIER,
  HEADERS.ANONYMOUS,
  "X-Authenticated-Scope",
  "X-Authenticated-UserId",
})

return _M
