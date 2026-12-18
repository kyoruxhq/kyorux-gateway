-- Kyorux: mock OpenID provider for the kyorux-oidc specs (#182).
--
-- Serves discovery, JWKS, introspection, the token endpoint and revocation
-- from a shared dictionary the test controls through POST /_ctl (JSON
-- object: key -> value, null deletes), and counts calls
-- (GET /_count?name=jwks). Setting "down" makes every endpoint answer 503.
--
-- Token endpoint: an authorization_code grant needs code == "code" and,
-- when "challenge" is set, a code_verifier whose S256 hash matches it; it
-- answers "token_response". A refresh_token grant needs refresh_token ==
-- "refresh_token" and answers "refresh_response". If set, "refresh_scope"
-- must match the request scope. "token_status" and
-- "refresh_status" override the status, "token_sleep" delays the answer,
-- "token_big" answers a body over the plugin's size cap, "token_big_headers"
-- answers response headers over the plugin's header cap. Client
-- authentication: Basic web:web-secret, or client_id = "spa" in the body
-- with no secret. The last request body is kept as "last_token_body".
--
-- Discovery with ?cognito=1 omits introspection and publishes
-- /oauth2/authorize (/authorize with &plain_authorize=1). With &bare=1 it
-- omits both logout and revocation.
-- /revoke?cognito=1 returns 400 unsupported_token_type for any token
-- outside the refresh-token fixture format (rt-...). Revocations are counted
-- per kind ("revoke:refresh_token"), and as "revoke:configured" when the URL
-- has &configured=1.
local http_mock = require "spec.helpers.http_mock"
local http = require "resty.http"
local cjson = require "cjson"


local _M = {}


local PRELUDE = [[
  local d = ngx.shared.oidc_mock
  local cjson = require "cjson"
  local base = "http://127.0.0.1:" .. ngx.var.server_port
  local function count(name) d:incr("count:" .. name, 1, 0) end
  if d:get("down") then
    return ngx.exit(503)
  end
]]


local ROUTES = {
  ["= /.well-known/openid-configuration"] = { access = PRELUDE .. [[
    count("discovery")
    ngx.header["Content-Type"] = "application/json"
    local cognito = ngx.var.arg_cognito ~= nil
    local bare = ngx.var.arg_bare ~= nil
    ngx.say(cjson.encode({
      issuer = d:get("issuer") or base,
      jwks_uri = base .. "/jwks",
      introspection_endpoint = not cognito and base .. "/introspect" or nil,
      token_endpoint = base .. "/token",
      authorization_endpoint = base .. ((cognito and not ngx.var.arg_plain_authorize) and "/oauth2/authorize"
                                         or "/authorize"),
      end_session_endpoint = not bare and base .. "/logout" or nil,
      revocation_endpoint = not bare and base .. "/revoke" .. (cognito and "?cognito=1" or "") or nil,
      authorization_response_iss_parameter_supported = d:get("iss_supported") and true or nil,
    }))
  ]] },

  ["= /jwks"] = { access = PRELUDE .. [[
    count("jwks")
    ngx.header["Content-Type"] = "application/json"
    ngx.say(d:get("jwks") or '{"keys":[]}')
  ]] },

  ["= /introspect"] = { access = PRELUDE .. [[
    count("introspect")
    local sleep = d:get("introspect_sleep")
    if sleep then ngx.sleep(sleep) end
    local status = d:get("introspect_status")
    if status then return ngx.exit(status) end
    local expected = "Basic " .. ngx.encode_base64("gw:secret")
    if ngx.req.get_headers()["authorization"] ~= expected then
      return ngx.exit(401)
    end
    ngx.req.read_body()
    local args = ngx.req.get_post_args()
    ngx.header["Content-Type"] = "application/json"
    ngx.say(d:get("introspect:" .. tostring(args.token)) or '{"active":false}')
  ]] },

  ["= /token"] = { access = PRELUDE .. [[
    count("token")
    ngx.req.read_body()
    local body = ngx.req.get_body_data() or ""
    d:set("last_token_body", body)
    local args = ngx.decode_args(body)
    local sleep = d:get("token_sleep")
    if sleep then ngx.sleep(sleep) end
    if d:get("token_big_headers") then
      for i = 1, 20 do
        ngx.header["X-Pad-" .. i] = string.rep("p", 4000)
      end
      ngx.header["Content-Type"] = "application/json"
      ngx.print('{}')
      return
    end
    if d:get("token_big") then
      ngx.header["Content-Type"] = "application/json"
      ngx.print('{"pad":"' .. string.rep("x", 600 * 1024) .. '"}')
      return
    end
    local basic = "Basic " .. ngx.encode_base64("web:web-secret")
    local authorized = ngx.req.get_headers()["authorization"] == basic
                       or (args.client_id == "spa" and args.client_secret == nil)
    if not authorized then
      ngx.status = 401
      ngx.say('{"error":"invalid_client"}')
      return
    end
    local function deny(status)
      ngx.status = status
      ngx.header["Content-Type"] = "application/json"
      ngx.say('{"error":"invalid_grant"}')
    end
    ngx.header["Content-Type"] = "application/json"
    if args.grant_type == "authorization_code" then
      count("token_code")
      local status = d:get("token_status")
      if status then return deny(status) end
      if args.code ~= "code" then return deny(400) end
      local challenge = d:get("challenge")
      if challenge then
        local digest = require "resty.openssl.digest"
        local b64 = require "ngx.base64"
        local got = args.code_verifier and b64.encode_base64url(digest.new("sha256"):final(args.code_verifier))
        if got ~= challenge then return deny(400) end
      end
      ngx.say(d:get("token_response") or "{}")
    elseif args.grant_type == "refresh_token" then
      count("token_refresh")
      local status = d:get("refresh_status")
      if status then return deny(status) end
      if args.refresh_token ~= d:get("refresh_token") then return deny(400) end
      local scope = d:get("refresh_scope")
      if scope and args.scope ~= scope then return deny(400) end
      ngx.say(d:get("refresh_response") or "{}")
    else
      deny(400)
    end
  ]] },

  ["= /revoke"] = { access = PRELUDE .. [[
    count("revoke")
    ngx.req.read_body()
    local args = ngx.req.get_post_args()
    if ngx.var.arg_configured then
      count("revoke:configured")
    end
    if ngx.var.arg_cognito and not tostring(args.token):find("^rt%-") then
      ngx.status = 400
      ngx.header["Content-Type"] = "application/json"
      return ngx.say('{"error":"unsupported_token_type"}')
    end
    count("revoke:" .. tostring(args.token_type_hint))
    count("revoked:" .. tostring(args.token))
    ngx.say("")
  ]] },

  ["= /_last_token_body"] = { access = [[
    ngx.say(ngx.shared.oidc_mock:get("last_token_body") or "")
  ]] },

  ["= /_ctl"] = { access = [[
    local d = ngx.shared.oidc_mock
    local cjson = require "cjson"
    ngx.req.read_body()
    for k, v in pairs(cjson.decode(ngx.req.get_body_data())) do
      if v == cjson.null then d:delete(k) else d:set(k, v) end
    end
    ngx.say("ok")
  ]] },

  ["= /_count"] = { access = [[
    ngx.say(ngx.shared.oidc_mock:get("count:" .. ngx.var.arg_name) or 0)
  ]] },
}


function _M.new(port)
  local mock = http_mock.new(port, ROUTES, {
    prefix = "servroot_oidc_mock",
    dicts = { oidc_mock = "1m" },
    log_opts = { req = false, err = true },
  })
  local self = { mock = mock, port = port, base = "http://127.0.0.1:" .. port }

  function self.start()
    assert(mock:start())
  end

  function self.stop()
    mock:stop(true)
  end

  function self.set(values)
    local res = assert(http.new():request_uri(self.base .. "/_ctl", {
      method = "POST",
      body = cjson.encode(values),
    }))
    assert(res.status == 200, "mock control failed: " .. res.status)
  end

  function self.last_token_body()
    local res = assert(http.new():request_uri(self.base .. "/_last_token_body"))
    return (res.body:gsub("\n$", ""))
  end

  function self.count(name)
    local res = assert(http.new():request_uri(self.base .. "/_count?name=" .. name))
    return tonumber(res.body)
  end

  return self
end


return _M
