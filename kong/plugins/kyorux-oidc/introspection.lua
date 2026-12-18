-- Kyorux: OpenID Connect plugin (#182), RFC 7662 token introspection.
-- Spec: docs/specs/kyorux-oidc.md §6.2
local cjson = require "cjson.safe"
local digest = require "resty.openssl.digest"
local provider = require "kong.plugins.kyorux-oidc.provider"
local token = require "kong.plugins.kyorux-oidc.token"
local presets = require "kong.plugins.kyorux-oidc.presets"
local log = require "kong.plugins.kyorux-oidc.log"
local state = require "kong.plugins.kyorux-oidc.state"


local ngx = ngx
local kong = kong
local type = type
local tostring = tostring
local min = math.min
local floor = math.floor
local to_hex = require("resty.string").to_hex
local encode_args = ngx.encode_args


local SHM = "kyorux_oidc"


local _M = {}


local function token_hash(access_token)
  local d = digest.new("sha256")
  return to_hex(d:final(access_token))
end
_M.token_hash = token_hash


-- Everything that decides who answers and how it is asked. A configuration
-- change (another endpoint, client or TLS setting) starts a new namespace,
-- so answers given to the old configuration are never reused.
local function authority(conf)
  return token_hash(cjson.encode({
    conf.issuer, conf.discovery_url or "", conf.introspection_endpoint or "",
    conf.client_id or "", conf.client_secret or "", conf.client_auth_method,
    conf.ssl_verify, conf.http_proxy or "", conf.https_proxy or "",
  }))
end


local function cache_key(conf, access_token)
  return "introspection|" .. (kong.plugin.get_id() or "") .. "|" .. authority(conf)
         .. "|" .. token_hash(access_token)
end


_M._cache_key = cache_key


local function call(conf, access_token, deadline)
  local endpoint, err = provider.endpoint(conf, "introspection_endpoint")
  if not endpoint then
    return nil, provider.UNAVAILABLE, err
  end

  local body = { token = access_token, token_type_hint = "access_token" }
  local headers = {
    ["Content-Type"] = "application/x-www-form-urlencoded",
    Accept = "application/json",
  }
  provider.client_auth(conf, body, headers)

  local status, res = provider.request(conf, "POST", endpoint, encode_args(body), headers, deadline,
                                           -- read-only: may be sent again on a new
                                           -- connection when a pooled one was closed (#213)
                                           { idempotent = true })
  if not status then
    return nil, provider.UNAVAILABLE, "introspection request failed: " .. tostring(res)
  end
  if status ~= 200 then
    return nil, provider.UNAVAILABLE, "introspection endpoint returned " .. status
  end

  local doc = cjson.decode(res)
  if type(doc) ~= "table" or type(doc.active) ~= "boolean" then
    -- a missing or non-boolean `active` is an invalid answer, never "active"
    return nil, provider.UNAVAILABLE, "invalid introspection response"
  end
  return doc
end


local function validate(conf, doc)
  if doc.active ~= true then
    return nil, "token inactive"
  end
  local now = ngx.time()
  if doc.exp ~= nil and type(doc.exp) ~= "number" then
    return nil, "invalid exp"
  end
  if doc.nbf ~= nil and type(doc.nbf) ~= "number" then
    return nil, "invalid nbf"
  end
  if doc.exp and now >= doc.exp + conf.leeway then
    return nil, "token expired"
  end
  if doc.nbf and now + conf.leeway < doc.nbf then
    return nil, "token not valid yet"
  end
  if doc.iss ~= nil and doc.iss ~= conf.issuer then
    return nil, "issuer mismatch"
  end
  -- the audience is required, as for JWTs: without it a token issued for
  -- another API of the same provider would pass (spec §6.2)
  if not token.audience_ok(doc[presets.get(conf, "audience_claim")], conf.audiences) then
    return nil, "audience missing or mismatch"
  end
  if not token.required_claims_ok(doc, conf.required_claims) then
    return nil, "missing claim"
  end
  return true
end


-- Cached answer, if still within the TTL that applies to it now (a lower
-- TTL configured after it was stored applies too).
local function cached(conf, dict, key)
  local raw = dict and dict:get(key)
  local entry = raw and cjson.decode(raw)
  if type(entry) ~= "table" or type(entry.doc) ~= "table" or type(entry.at) ~= "number" then
    return nil
  end
  local ttl = entry.doc.active == true and conf.introspection_cache_ttl or conf.introspection_negative_ttl
  -- a TTL of 0 means never served, also an entry stored by a worker whose
  -- cached clock is ahead (at > now) before the TTL was lowered
  if ttl <= 0 or ngx.time() - entry.at >= ttl then
    return nil
  end
  return entry.doc
end


local function store(conf, dict, key, doc)
  local ttl
  if doc.active == true then
    ttl = conf.introspection_cache_ttl
    if type(doc.exp) == "number" then
      ttl = min(ttl, floor(doc.exp - ngx.time()))
    end
  else
    ttl = conf.introspection_negative_ttl
  end
  if ttl and ttl > 0 then
    -- safe_set: when the dictionary is full, skip caching instead of
    -- evicting the JWKS, discovery documents or refresh limiters
    local ok, serr = dict:safe_set(key, cjson.encode({ at = ngx.time(), doc = doc }), ttl)
    if not ok and serr ~= "no memory" then
      log.warn("cannot cache introspection result: ", serr)
    end
  end
end


-- Returns claims, or nil, kind, err.
function _M.introspect(conf, access_token)
  local dict = ngx.shared[SHM]
  -- active and inactive answers have separate TTLs; either may be 0
  local cache_active = conf.introspection_cache_ttl > 0
  if not cache_active and conf.introspection_negative_ttl <= 0 then
    dict = nil
  end
  local key = cache_key(conf, access_token)

  local doc = cached(conf, dict, key)
  if not doc then
    -- Concurrent misses for one token share one call (per node), under an
    -- owner-checked lease kept in this cache (anyone can send a token, so
    -- these leases never take room from logout records), written with
    -- safe_add. The call ends before the lease does. Its answer is cached
    -- only while the lease is still its own, and only if nothing was stored
    -- for the token since the call started: a late answer never replaces a
    -- later call's under the lease (a revocation seen in between stays
    -- seen). Writers without a lease (inactive answers with
    -- introspection_cache_ttl 0, and the replacement below with both TTLs
    -- 0) check and write in separate calls; only while workers run
    -- different TTLs can an older active answer be cached over them (§6.2). A call that
    -- could not take the lease (a full cache) serves only its own request:
    -- a later verdict may already have expired from the cache, so nothing
    -- would show it was overtaken. Waiters wait as long as the call itself
    -- can take; past that, the provider is treated as unavailable instead
    -- of being called again.
    --
    -- With introspection_cache_ttl 0 (#204) an active answer is never
    -- cached, so a lease would only make the requests for a hot token wait
    -- for one another: each request asks the provider itself, as when both
    -- TTLs are 0. Only inactive answers are cached then, for
    -- introspection_negative_ttl, and only if nothing was stored for the
    -- token since the call started (a stored verdict is never replaced or
    -- extended). Caching an inactive answer can only reject more, never
    -- admit a revoked token, so it needs no lease: a late one can at most
    -- keep rejecting, for the negative TTL, a token that a later call found
    -- active, as any cached inactive answer may. Without a lease, the
    -- requests for an inactive token that miss the cache (the first ones,
    -- and again each time the cached answer expires) each ask the
    -- provider: those that reach this node during one provider call.
    local wait = 3 * conf.timeout / 1000 + 1
    local handle, lerr, deadline
    if dict and cache_active then
      handle, lerr = state.lock(key, wait, wait + state.LEASE_EXTRA, SHM)
      if not handle and lerr == "timeout" then
        return nil, provider.UNAVAILABLE, "introspection call in progress did not finish"
      end
      if handle then
        deadline = state.deadline(handle)
      else
        log.debug("introspection without a lock: ", lerr)
      end
      -- the call that held the lease before may have cached its answer
      doc = cached(conf, dict, key)
    end
    if not doc then
      local before = dict and dict:get(key)
      local kind, err
      doc, kind, err = call(conf, access_token, deadline)
      if not doc then
        state.unlock(handle)
        return nil, kind, err
      end
      -- the checks and the write do not yield (state.lua)
      local may_store
      if cache_active then
        may_store = handle and state.held(handle)
      else
        may_store = doc.active ~= true
      end
      if dict and may_store and dict:get(key) == before then
        store(conf, dict, key, doc)
      elseif not dict and doc.active ~= true then
        -- Kyorux (#228): both TTLs 0, nothing is cached; an answer cached
        -- before the TTLs were lowered must not be served again if they are
        -- raised back. The inactive verdict replaces it, for the time it had
        -- left (no new entry: these routes use no cache room), rather than
        -- deleting it, so a caching call of the earlier configuration that
        -- read it before asking finds the slot changed and publishes
        -- nothing. One that found the slot empty can still cache its answer
        -- while workers switch configurations: within the window that
        -- configuration's TTL already allowed, and never served by this one.
        local shm = ngx.shared[SHM]
        local left = shm and shm:ttl(key)
        if left and left > 0 then
          local ok = shm:safe_set(key, cjson.encode({ at = ngx.time(), doc = { active = false } }),
                                  left)
          if not ok then
            shm:delete(key)
          end
        end
      end
    end
    state.unlock(handle)
  end

  local ok, verr = validate(conf, doc)
  if not ok then
    return nil, provider.INVALID, verr
  end
  return doc
end


return _M
