-- Kyorux: OpenID Connect plugin (#182), JWT parsing and validation.
-- Spec: docs/specs/kyorux-oidc.md §6.1, §9.5
--
-- Signatures are verified with lua-resty-openssl, the same calls the bundled
-- `jwt` plugin's parser makes, but on cached key objects and without its
-- asserts.
local cjson = require "cjson.safe"
local pkey = require "resty.openssl.pkey"
local presets = require "kong.plugins.kyorux-oidc.presets"


local ngx = ngx
local type = type
local ipairs = ipairs
local find = string.find
local gmatch = string.gmatch
local null = cjson.null
local base64 = require "ngx.base64"
local decode_base64url = base64.decode_base64url
local encode_base64url = base64.encode_base64url


local _M = {}


local PSS = pkey.PADDINGS.RSA_PKCS1_PSS_PADDING
-- PS*: the salt length is the digest length (RFC 7518 §3.5); OpenSSL would
-- otherwise accept any salt length when verifying
local VERIFY = {
  RS256 = { "sha256" }, RS384 = { "sha384" }, RS512 = { "sha512" },
  PS256 = { "sha256", PSS, { pss_saltlen = 32 } },
  PS384 = { "sha384", PSS, { pss_saltlen = 48 } },
  PS512 = { "sha512", PSS, { pss_saltlen = 64 } },
  ES256 = { "sha256", nil, { ecdsa_use_raw = true } },
  ES384 = { "sha384", nil, { ecdsa_use_raw = true } },
  ES512 = { "sha512", nil, { ecdsa_use_raw = true } },
  EdDSA = {},
}


-- Strict base64url (RFC 7515 §2): no padding, URL alphabet only, and the
-- canonical encoding (re-encoding gives back the same text), so a token has
-- exactly one valid spelling.
local function b64url_decode(s)
  if s == "" or find(s, "[^%w%-_]") then
    return nil
  end
  local out = decode_base64url(s)
  if not out or encode_base64url(out) ~= s then
    return nil
  end
  return out
end


-- Looks like a compact JWS: three base64url segments.
function _M.is_jwt(token)
  return find(token, "^[%w%-_]+%.[%w%-_]+%.[%w%-_]+$") ~= nil
end


-- Returns { header, claims, claims_json, signing_input, signature } or nil, err.
function _M.parse(token)
  if not _M.is_jwt(token) then
    return nil, "not a compact JWS"
  end
  local p1 = find(token, ".", 1, true)
  local p2 = find(token, ".", p1 + 1, true)
  local h64, c64, s64 = token:sub(1, p1 - 1), token:sub(p1 + 1, p2 - 1), token:sub(p2 + 1)

  local hraw, craw, sig = b64url_decode(h64), b64url_decode(c64), b64url_decode(s64)
  if not hraw or not craw or not sig then
    return nil, "non-canonical encoding"
  end

  local header, claims = cjson.decode(hraw), cjson.decode(craw)
  if type(header) ~= "table" or type(claims) ~= "table" then
    return nil, "invalid JSON"
  end
  -- JSON arrays decode to tables too: a header or claims set must be an
  -- object (JSON allows whitespace before it)
  if not find(hraw, "^%s*{") or not find(craw, "^%s*{") then
    return nil, "invalid JSON"
  end
  if type(header.alg) ~= "string" then
    return nil, "missing alg"
  end
  if header.crit ~= nil then
    -- no extension is understood, so a critical one must be rejected (RFC 7515 §4.1.11)
    return nil, "unsupported crit header"
  end

  return {
    header = header,
    claims = claims,
    claims_json = craw,
    signing_input = h64 .. "." .. c64,
    signature = sig,
  }
end


function _M.verify_signature(jwt, key)
  local args = VERIFY[jwt.header.alg]
  if not args then
    return false
  end
  local ok = key:verify(jwt.signature, jwt.signing_input, args[1], args[2], args[3])
  return ok == true
end


local function has(list, value)
  for _, v in ipairs(list) do
    if v == value then
      return true
    end
  end
  return false
end


function _M.audience_ok(aud, audiences)
  if type(audiences) ~= "table" then
    return false
  end
  if type(aud) == "string" then
    return has(audiences, aud)
  end
  if type(aud) == "table" then
    for _, a in ipairs(aud) do
      if type(a) == "string" and has(audiences, a) then
        return true
      end
    end
  end
  -- any other type is rejected (never "no audience to compare")
  return false
end


-- Time and registered claims. `now` is injectable for tests.
function _M.verify_claims(claims, conf, now)
  now = now or ngx.time()
  local leeway = conf.leeway or 0

  if claims.iss ~= conf.issuer then
    return nil, "issuer mismatch"
  end

  -- Kyorux (#225): always checked; a configuration without audiences (one
  -- stored before the schema could enforce it) accepts no token
  if type(conf.audiences) ~= "table" or #conf.audiences == 0 then
    return nil, "no audiences configured"
  end
  if not _M.audience_ok(claims[presets.get(conf, "audience_claim")], conf.audiences) then
    return nil, "audience mismatch"
  end

  if not _M.required_claims_ok(claims, conf.required_claims) then
    return nil, "missing claim"
  end

  if claims.exp ~= nil then
    if type(claims.exp) ~= "number" then
      return nil, "invalid exp"
    end
    if now >= claims.exp + leeway then
      return nil, "token expired"
    end
  end

  if claims.nbf ~= nil then
    if type(claims.nbf) ~= "number" then
      return nil, "invalid nbf"
    end
    if now + leeway < claims.nbf then
      return nil, "token not valid yet"
    end
  end

  if claims.iat ~= nil then
    if type(claims.iat) ~= "number" then
      return nil, "invalid iat"
    end
    if now + leeway < claims.iat then
      return nil, "token issued in the future"
    end
  end

  return true
end


-- A claim set to JSON null counts as missing.
function _M.present(v)
  return v ~= nil and v ~= null
end


function _M.required_claims_ok(claims, required)
  for _, name in ipairs(required or {}) do
    if not _M.present(claims[name]) then
      return false
    end
  end
  return true
end


-- Kyorux (#229): split on spaces only, as RFC 6749 §3.3 delimits scopes; a
-- tab or newline stays part of a scope, which then matches nothing.
function _M.split_scopes(v)
  local out = {}
  for s in gmatch(v, "[^ ]+") do
    out[#out + 1] = s
  end
  return out
end


-- Scopes from the first configured claim present: a space-separated string
-- or an array of strings. A first claim of any other shape gives no scopes
-- (it never falls through to the next claim).
function _M.scopes(claims, scope_claims)
  for _, name in ipairs(scope_claims) do
    local v = claims[name]
    if _M.present(v) then
      if type(v) == "string" then
        return _M.split_scopes(v)
      end
      if type(v) ~= "table" then
        return {}
      end
      local out = {}
      for i, s in ipairs(v) do
        if type(s) ~= "string" then
          return {}
        end
        out[i] = s
      end
      return out
    end
  end
  return {}
end


function _M.scopes_ok(have, required, match)
  if not required or #required == 0 then
    return true
  end
  local set = {}
  for _, s in ipairs(have) do
    set[s] = true
  end
  if match == "any" then
    for _, s in ipairs(required) do
      if set[s] then
        return true
      end
    end
    return false
  end
  for _, s in ipairs(required) do
    if not set[s] then
      return false
    end
  end
  return true
end


-- Header checks before any key is touched.
function _M.check_header(jwt, conf)
  local alg = jwt.header.alg
  if not has(conf.allowed_algs, alg) or not VERIFY[alg] then
    return nil, "algorithm not allowed"
  end
  if jwt.header.kid ~= nil and type(jwt.header.kid) ~= "string" then
    return nil, "invalid kid"
  end
  if conf.token_types and #conf.token_types > 0 then
    local typ = jwt.header.typ
    if type(typ) ~= "string" then
      return nil, "missing typ"
    end
    local ok = false
    for _, t in ipairs(conf.token_types) do
      if t:lower() == typ:lower() or ("application/" .. t):lower() == typ:lower() then
        ok = true
        break
      end
    end
    if not ok then
      -- the value is not logged: it comes from an unverified header
      return nil, "typ not allowed"
    end
  end
  return true
end


return _M
