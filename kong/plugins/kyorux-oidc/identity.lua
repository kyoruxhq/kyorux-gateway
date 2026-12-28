-- Kyorux: OpenID Connect plugin (#182), consumer mapping and upstream headers.
-- Spec: docs/specs/kyorux-oidc.md §8, §9.2
local cjson = require "cjson.safe"
local constants = require "kong.constants"
local identity_headers = require "kong.tools.identity_headers"
local uuid = require "kong.tools.uuid"
local log = require "kong.plugins.kyorux-oidc.log"
local presets = require "kong.plugins.kyorux-oidc.presets"


local ngx = ngx
local kong = kong
local type = type
local ipairs = ipairs
local tostring = tostring
local concat = table.concat


local HEADERS = constants.HEADERS


local _M = {}


-- Consumer lookups are cached for a short time: a deleted consumer or a
-- changed username must stop matching quickly, and these keys are not the
-- ones the gateway's entity invalidation evicts.
local CONSUMER_TTL = 60
local CONSUMER_NEG_TTL = 10


local function load_by(field, value)
  if field == "id" then
    if not uuid.is_valid_uuid(value) then
      return nil
    end
    return kong.db.consumers:select({ id = value })
  elseif field == "username" then
    return kong.db.consumers:select_by_username(value)
  elseif field == "custom_id" then
    return kong.db.consumers:select_by_custom_id(value)
  end
end


-- Kyorux (#229): the first claim present (not absent and not null) is the
-- only one looked up. A present claim that is empty, a boolean, an array or
-- an object matches no consumer; it never falls through to the next claim.
local function find_consumer(conf, claims)
  for _, claim in ipairs(conf.consumer_claim) do
    local value = claims[claim]
    if value ~= nil and value ~= cjson.null then
      if type(value) == "number" then
        value = tostring(value)
      end
      if type(value) ~= "string" or value == "" then
        return nil
      end
      for _, field in ipairs(conf.consumer_by) do
        local cache_key = "kyorux-oidc:consumer:" .. field .. ":" .. value
        local consumer, err = kong.cache:get(cache_key,
                                             { ttl = CONSUMER_TTL, neg_ttl = CONSUMER_NEG_TTL },
                                             load_by, field, value)
        if err then
          return nil, err
        end
        if consumer then
          return consumer
        end
      end
      return nil
    end
  end
  return nil
end


function _M.load_anonymous(anonymous)
  local consumer_cache_key = kong.db.consumers:cache_key(anonymous)
  return kong.cache:get(consumer_cache_key, nil, kong.client.load_consumer, anonymous, true)
end


-- Sets the authenticated consumer, credential and the standard consumer headers.
function _M.set_consumer(consumer, credential)
  kong.client.authenticate(consumer, credential)

  _M.clear_consumer_headers()
  local set_header = kong.service.request.set_header

  if consumer and consumer.id then
    set_header(HEADERS.CONSUMER_ID, consumer.id)
  end
  if consumer and consumer.custom_id then
    set_header(HEADERS.CONSUMER_CUSTOM_ID, consumer.custom_id)
  end
  if consumer and consumer.username then
    set_header(HEADERS.CONSUMER_USERNAME, consumer.username)
  end
  if credential and credential.subject then
    set_header(HEADERS.CREDENTIAL_IDENTIFIER, credential.subject)
  end
  if not credential then
    set_header(HEADERS.ANONYMOUS, true)
  end
end


-- Subject used for the credential: `sub`, or the client for machine tokens
-- issued without one.
local function subject(claims)
  for _, name in ipairs({ "sub", "client_id", "azp" }) do
    if type(claims[name]) == "string" and claims[name] ~= "" then
      return claims[name], name
    end
  end
  return nil
end


-- Returns true, or nil, kind, err with kind "no_consumer" or "error".
function _M.apply(conf, claims, scopes, method)
  local consumer
  if conf.consumer_claim and #conf.consumer_claim > 0 then
    local err
    consumer, err = find_consumer(conf, claims)
    if err then
      return nil, "error", err
    end
    if not consumer and conf.consumer_required then
      return nil, "no_consumer", "no consumer matches the token"
    end
  end

  local sub, subject_kind = subject(claims)
  local credential = {
    id = conf.issuer .. "|" .. (sub or ""),
    subject = sub,
    -- Kyorux: expose the components of the identity to downstream plugins.
    issuer = conf.issuer,
    subject_kind = subject_kind,
    consumer_id = consumer and consumer.id or nil,
  }
  _M.set_consumer(consumer, credential)

  -- The groups always belong to this credential: groups set by a plugin
  -- that ran earlier on the same request never carry over.
  local list = {}
  local groups_claim = presets.get(conf, "groups_claim")
  if groups_claim then
    local groups = claims[groups_claim]
    if type(groups) == "string" then
      groups = { groups }
    end
    if type(groups) == "table" then
      for _, g in ipairs(groups) do
        if type(g) == "string" then
          list[#list + 1] = g
        end
      end
    end
  end
  kong.ctx.shared.authenticated_groups = list
  ngx.ctx.authenticated_groups = nil

  kong.ctx.shared.kyorux_oidc = {
    claims = claims,
    scopes = scopes,
    method = method,
    -- lets other plugins check that the claims and groups belong to the
    -- credential of the request, which a later plugin can replace
    credential = credential,
  }

  return true
end


local function header_value(v)
  local t = type(v)
  if t == "string" then
    return v
  elseif t == "number" or t == "boolean" then
    return tostring(v)
  elseif t == "table" then
    local strings = true
    for _, e in ipairs(v) do
      if type(e) ~= "string" then
        strings = false
        break
      end
    end
    if strings and #v > 0 then
      return concat(v, ", ")
    end
    return cjson.encode(v)
  end
  return nil
end


-- Remove every header the plugin may set, so a client can never inject
-- them. This includes `forward_access_token` when it is Authorization: the
-- handler reads the client's Authorization header before calling this.
function _M.clear_upstream_headers(conf)
  local names = {}
  for _, h in ipairs(conf.upstream_headers or {}) do
    names[#names + 1] = h.header
  end
  if conf.forward_access_token then
    names[#names + 1] = conf.forward_access_token
  end
  if conf.forward_id_token then
    names[#names + 1] = conf.forward_id_token
  end
  identity_headers.clear(identity_headers.names(names))
end


-- The standard identity headers, for requests the plugin lets through
-- without authenticating them (skipped preflight) when no other plugin
-- authenticated them either.
function _M.clear_consumer_headers()
  identity_headers.clear(identity_headers.consumer_and_groups)
end


-- When another plugin authenticated the request (logical OR, or a skipped
-- preflight): the identity headers are that plugin's, but group headers a
-- client sent never reach the upstream. No bundled authentication plugin
-- sets X-Consumer-Groups before this one (acl, which runs after it, does),
-- so it goes. Rebuild X-Authenticated-Groups from the trusted context.
function _M.clear_client_group_headers()
  -- Keep the standard spelling written by the earlier authentication plugin.
  identity_headers.clear(identity_headers.consumer_and_groups, true)
  identity_headers.clear(identity_headers.groups)
  local groups = kong.ctx.shared.authenticated_groups
  if groups == nil then
    groups = ngx.ctx.authenticated_groups
  end
  if type(groups) == "table" and #groups > 0 then
    for _, group in ipairs(groups) do
      if type(group) ~= "string" or group:find("%c") then
        return
      end
    end
    kong.service.request.set_header(HEADERS.AUTHENTICATED_GROUPS, concat(groups, ", "))
  end
end


function _M.set_upstream_headers(conf, claims)
  for _, h in ipairs(conf.upstream_headers or {}) do
    local v = header_value(claims[h.claim])
    -- control characters (CR, LF, ...) can never reach a header
    if v and v:find("%c") then
      log.info("claim ", h.claim, " has control characters, header not set")
      v = nil
    end
    if v then
      kong.service.request.set_header(h.header, v)
    end
  end
end


_M._header_value = header_value
_M._subject = subject


return _M
