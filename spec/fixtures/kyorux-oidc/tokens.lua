-- Kyorux: test keys and tokens for the kyorux-oidc specs (#182).
local cjson = require "cjson"
local pkey = require "resty.openssl.pkey"
local base64 = require "ngx.base64"


local enc = base64.encode_base64url


local _M = {}


local PSS = pkey.PADDINGS.RSA_PKCS1_PSS_PADDING
local SIGN = {
  RS256 = { "sha256" }, RS384 = { "sha384" }, RS512 = { "sha512" },
  -- RFC 7518 §3.5: salt length = digest length
  PS256 = { "sha256", PSS, { pss_saltlen = 32 } },
  PS384 = { "sha384", PSS, { pss_saltlen = 48 } },
  PS512 = { "sha512", PSS, { pss_saltlen = 64 } },
  ES256 = { "sha256", nil, { ecdsa_use_raw = true } },
  ES384 = { "sha384", nil, { ecdsa_use_raw = true } },
  EdDSA = {},
}


-- A key pair with its public JWK.
function _M.key(alg, kid)
  local k
  if alg:sub(1, 2) == "RS" or alg:sub(1, 2) == "PS" then
    k = assert(pkey.new({ type = "RSA", bits = 2048 }))
  elseif alg == "ES256" then
    k = assert(pkey.new({ type = "EC", curve = "prime256v1" }))
  elseif alg == "ES384" then
    k = assert(pkey.new({ type = "EC", curve = "secp384r1" }))
  elseif alg == "EdDSA" then
    k = assert(pkey.new({ type = "Ed25519" }))
  else
    error("unsupported alg " .. alg)
  end
  local jwk = cjson.decode(assert(k:tostring("public", "JWK")))
  jwk.kid = kid
  jwk.use = "sig"
  return { alg = alg, kid = kid, pkey = k, jwk = jwk }
end


function _M.jwks(...)
  local keys = {}
  for _, k in ipairs({ ... }) do
    keys[#keys + 1] = k.jwk
  end
  return cjson.encode({ keys = keys })
end


-- Signed compact JWS. `header` overrides header fields (set a field to
-- false to remove it).
function _M.sign(key, claims, header)
  local h = { alg = key.alg, typ = "JWT", kid = key.kid }
  for k, v in pairs(header or {}) do
    if v == false then
      h[k] = nil
    else
      h[k] = v
    end
  end
  local input = enc(cjson.encode(h)) .. "." .. enc(cjson.encode(claims))
  local args = SIGN[h.alg] or SIGN[key.alg]
  local sig = assert(key.pkey:sign(input, args[1], args[2], args[3]))
  return input .. "." .. enc(sig)
end


-- Signs header and claims given as raw JSON text. `sign_args` overrides
-- the signing arguments (digest, padding, options).
function _M.sign_raw(key, header_json, claims_json, sign_args)
  local input = enc(header_json) .. "." .. enc(claims_json)
  local args = sign_args or SIGN[key.alg]
  local sig = assert(key.pkey:sign(input, args[1], args[2], args[3]))
  return input .. "." .. enc(sig)
end


-- Unsigned or HMAC tokens for negative cases.
function _M.unsigned(claims, header)
  local h = header or { alg = "none", typ = "JWT" }
  return enc(cjson.encode(h)) .. "." .. enc(cjson.encode(claims)) .. "."
end


function _M.hmac(secret, claims, alg, kid)
  local hmac = require "resty.openssl.hmac"
  local h = { alg = alg or "HS256", typ = "JWT", kid = kid }
  local input = enc(cjson.encode(h)) .. "." .. enc(cjson.encode(claims))
  local mac = assert(hmac.new(secret, "sha256")):final(input)
  return input .. "." .. enc(mac)
end


function _M.claims(issuer, extra)
  local now = ngx.time()
  local c = {
    iss = issuer,
    sub = "user-1",
    aud = "api",
    iat = now,
    exp = now + 300,
    scope = "orders:read profile",
  }
  for k, v in pairs(extra or {}) do
    if v == false then
      c[k] = nil
    else
      c[k] = v
    end
  end
  return c
end


return _M
