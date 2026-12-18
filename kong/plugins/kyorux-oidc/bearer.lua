-- Kyorux: OpenID Connect plugin (#182), local JWT bearer verification with a
-- per-worker cache of verified tokens (#206).
-- Spec: docs/specs/kyorux-oidc.md §6.1
--
-- A client sends the same access token for its whole lifetime, so parsing,
-- the key lookup and the signature check are done once per token: a token
-- that passed them and the claim checks is remembered in this worker until
-- min(now + jwt_cache_ttl, exp). A hit still runs the claim checks; scopes,
-- consumer mapping and headers run per request as before.
--
-- What a hit skips depends only on the token text, the plugin configuration
-- and the provider's key set:
-- - the token: the key is a SHA-256 digest of the whole token, so a hit is
--   the same header, claims and signature, and the bearer credential itself
--   is never kept in worker memory;
-- - the configuration (allowed_algs, token_types, issuer, JWKS location):
--   entries are scoped to the configuration table, which is replaced when
--   the plugin's configuration changes;
-- - the key set: an entry records the JWKS generation it was verified with
--   and is used only while that generation is current (read through the
--   same path as a miss). A stored JWKS fetch whose body differs from the
--   stored one (SHA-256) creates a new generation (#228), so a removed key
--   stops being trusted with the first refresh that stores the new key set,
--   on every worker; a byte-identical body keeps the generation. A JWKS that can no longer be used
--   fails as it would on a miss.
-- Only successful verifications are cached: random tokens cannot fill the
-- cache, and failures behave as before.
local lrucache = require "resty.lrucache"
local digest = require "resty.openssl.digest"
local cjson = require "cjson.safe"
local provider = require "kong.plugins.kyorux-oidc.provider"
local token = require "kong.plugins.kyorux-oidc.token"


local ngx = ngx
local type = type
local tostring = tostring
local setmetatable = setmetatable
local min = math.min


local _M = {}


-- All configurations share this worker's entry and payload bounds.
local CACHE_SIZE = 10000
local CACHE_CLAIMS_BYTES = 4096  -- decoded claims JSON kept per entry
local cache

-- configuration table -> its scope prefix; weak keys, so a replaced
-- configuration and its prefix go away together (its entries age out)
local scopes = setmetatable({}, { __mode = "k" })
local scope_seq = 0

-- nil when the digest cannot be computed: the token is then not cached
local function cache_key(conf, access_token)
  local d = digest.new("sha256")
  local raw = d and d:final(access_token)
  if not raw then
    return nil
  end
  local s = scopes[conf]
  if not s then
    scope_seq = scope_seq + 1
    s = tostring(scope_seq) .. "|"
    scopes[conf] = s
  end
  return s .. raw
end


local function verify_uncached(conf, access_token)
  local jwt, err = token.parse(access_token)
  if not jwt then
    return nil, provider.INVALID, err
  end
  local ok, herr = token.check_header(jwt, conf)
  if not ok then
    return nil, provider.INVALID, herr
  end

  local key, kind, kerr, gen = provider.signing_key(conf, jwt.header.alg, jwt.header.kid)
  if not key then
    return nil, kind, kerr
  end
  if not token.verify_signature(jwt, key) then
    return nil, provider.INVALID, "invalid signature"
  end
  return jwt, gen
end


-- Returns the token's claims, or nil, kind, err (kind is provider.INVALID or
-- provider.UNAVAILABLE).
function _M.verify(conf, access_token)
  local ttl = conf.jwt_cache_ttl or 0
  local key = ttl > 0 and cache_key(conf, access_token)

  local hit = key and cache and cache:get(key)
  if hit then
    local gen, kind, gerr = provider.jwks_gen(conf)
    if not gen then
      return nil, kind, gerr
    end
    -- Resolving JWKS can yield. Check the original deadline again in case
    -- the entry expired while the worker was waiting on the provider.
    if gen == hit.gen and ngx.now() < hit.deadline then
      -- a fresh table each time, as a parse gives: the claims are handed to
      -- other plugins (kong.ctx.shared), which must not change the cache
      local claims = cjson.decode(hit.claims)
      if type(claims) == "table" then
        local cok, cerr = token.verify_claims(claims, conf)
        if not cok then
          return nil, provider.INVALID, cerr
        end
        return claims
      end
    end
    if cache:get(key) == hit then
      cache:delete(key)
    end
  end

  local jwt, gen_or_kind, err = verify_uncached(conf, access_token)
  if not jwt then
    return nil, gen_or_kind, err
  end
  local claims = jwt.claims
  local cok, cerr = token.verify_claims(claims, conf)
  if not cok then
    return nil, provider.INVALID, cerr
  end

  local gen = gen_or_kind
  -- a generation that is not in the shared cache ("uncached|...", when it
  -- could not be stored) never matches a hit: not worth an entry
  if key and type(gen) == "string" and gen:sub(1, 9) ~= "uncached|"
     and type(claims.exp) == "number"
     and #jwt.claims_json <= CACHE_CLAIMS_BYTES
  then
    local now = ngx.now()
    local deadline = min(now + ttl, claims.exp)
    if deadline > now then
      cache = cache or assert(lrucache.new(CACHE_SIZE))
      cache:set(key, {
        gen = gen,
        claims = jwt.claims_json,
        deadline = deadline,
      }, deadline - now)
    end
  end
  return claims
end


return _M
