-- Kyorux: kyorux-oidc JWT parsing and validation (#182). Spec: §6.1, §9.5
require "spec.helpers"
local token = require "kong.plugins.kyorux-oidc.token"
local provider = require "kong.plugins.kyorux-oidc.provider"
local bearer = require "kong.plugins.kyorux-oidc.bearer"
local tokens = require "spec.fixtures.kyorux-oidc.tokens"
local base64 = require "ngx.base64"


local ISS = "https://idp.example.test"


local CONF = {
  issuer = ISS,
  audiences = { "api" },
  allowed_algs = { "RS256", "PS256", "ES256", "EdDSA" },
  required_claims = { "exp" },
  leeway = 30,
}


describe("Plugin: kyorux-oidc (token)", function()
  local rsa, ec, ed

  lazy_setup(function()
    rsa = tokens.key("RS256", "rsa-1")
    ec = tokens.key("ES256", "ec-1")
    ed = tokens.key("EdDSA", "ed-1")
  end)

  describe("parse()", function()
    it("parses a signed token", function()
      local jwt = assert(token.parse(tokens.sign(rsa, tokens.claims(ISS))))
      assert.equal("RS256", jwt.header.alg)
      assert.equal("rsa-1", jwt.header.kid)
      assert.equal(ISS, jwt.claims.iss)
    end)

    it("rejects tokens with extra segments", function()
      local t = tokens.sign(rsa, tokens.claims(ISS))
      assert.is_nil(token.parse(t .. ".x"))
      assert.is_nil(token.parse(t .. "."))
    end)

    it("rejects padding and the standard base64 alphabet", function()
      local t = tokens.sign(rsa, tokens.claims(ISS))
      local h, c, s = t:match("^([^.]+)%.([^.]+)%.([^.]+)$")
      assert.is_nil(token.parse(h .. "=." .. c .. "." .. s))
      assert.is_nil(token.parse(h .. "." .. c .. "." .. s:gsub("_", "/"):gsub("%-", "+")))
    end)

    it("rejects non-canonical trailing bits", function()
      -- "eyJ" -> '{"' ; flip the last character of the claims to a variant
      -- that decodes to the same bytes with non-zero trailing bits
      local claims = base64.encode_base64url('{"a":1}')
      local last = claims:sub(-1)
      local alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
      local idx = alphabet:find(last, 1, true)
      local variant = claims:sub(1, -2) .. alphabet:sub(idx + 1, idx + 1)
      local header = base64.encode_base64url('{"alg":"RS256"}')
      if base64.decode_base64url(variant) == '{"a":1}' then
        assert.is_nil(token.parse(header .. "." .. variant .. ".AAAA"))
      end
    end)

    it("rejects non-object headers and claims", function()
      local enc = base64.encode_base64url
      assert.is_nil(token.parse(enc("[1]") .. "." .. enc("{}") .. ".AAAA"))
      assert.is_nil(token.parse(enc('{"alg":"RS256"}') .. "." .. enc("123") .. ".AAAA"))
      assert.is_nil(token.parse(enc('{"alg":"RS256"}') .. "." .. enc('"x"') .. ".AAAA"))
    end)

    it("accepts JSON whitespace before the objects", function()
      local t = tokens.sign_raw(rsa, ' \n{"alg":"RS256","kid":"rsa-1"}', '\t{"iss":"' .. ISS .. '"}')
      local jwt = assert(token.parse(t))
      assert.equal(ISS, jwt.claims.iss)
    end)

    it("rejects critical header extensions", function()
      local t = tokens.sign(rsa, tokens.claims(ISS), { crit = { "exp" } })
      assert.is_nil(token.parse(t))
    end)
  end)

  describe("check_header()", function()
    it("rejects alg none and HMAC", function()
      local jwt = assert(token.parse(tokens.unsigned(tokens.claims(ISS)) .. "AAAA"))
      assert.is_nil(token.check_header(jwt, CONF))
      jwt = assert(token.parse(tokens.hmac("secret", tokens.claims(ISS))))
      assert.is_nil(token.check_header(jwt, CONF))
    end)

    it("rejects algorithms outside allowed_algs", function()
      local rs384 = tokens.key("RS384", "rsa-384")
      local jwt = assert(token.parse(tokens.sign(rs384, tokens.claims(ISS))))
      assert.is_nil(token.check_header(jwt, CONF))
    end)

    it("checks typ when token_types is set", function()
      local conf = setmetatable({ token_types = { "at+jwt" } }, { __index = CONF })
      local jwt = assert(token.parse(tokens.sign(rsa, tokens.claims(ISS), { typ = "at+jwt" })))
      assert.truthy(token.check_header(jwt, conf))
      jwt = assert(token.parse(tokens.sign(rsa, tokens.claims(ISS), { typ = "application/at+jwt" })))
      assert.truthy(token.check_header(jwt, conf))
      jwt = assert(token.parse(tokens.sign(rsa, tokens.claims(ISS))))
      assert.is_nil(token.check_header(jwt, conf))
    end)
  end)

  describe("verify_signature()", function()
    local pkey = require "resty.openssl.pkey"
    local cjson = require "cjson"

    local function public(key)
      return assert(pkey.new(cjson.encode(key.jwk), { format = "JWK" }))
    end

    for _, case in ipairs({ { "RS256" }, { "ES256" }, { "EdDSA" } }) do
      it("verifies " .. case[1], function()
        local key = ({ RS256 = rsa, ES256 = ec, EdDSA = ed })[case[1]]
        local jwt = assert(token.parse(tokens.sign(key, tokens.claims(ISS))))
        assert.is_true(token.verify_signature(jwt, public(key)))
      end)
    end

    for _, case in ipairs({ { "PS256", "sha256" }, { "PS384", "sha384" }, { "PS512", "sha512" } }) do
      it("verifies " .. case[1] .. " only with the digest-length salt (RFC 7518 §3.5)", function()
        local ps = tokens.key(case[1], "ps-1")
        local jwt = assert(token.parse(tokens.sign(ps, tokens.claims(ISS))))
        assert.is_true(token.verify_signature(jwt, public(ps)))

        local h = require("cjson").encode({ alg = case[1], kid = "ps-1" })
        local c = require("cjson").encode(tokens.claims(ISS))
        for _, salt in ipairs({ 0, 20 }) do
          local bad = tokens.sign_raw(ps, h, c, { case[2], pkey.PADDINGS.RSA_PKCS1_PSS_PADDING, { pss_saltlen = salt } })
          assert.is_false(token.verify_signature(assert(token.parse(bad)), public(ps)), "salt " .. salt)
        end
      end)
    end

    it("rejects a signature from another key", function()
      local other = tokens.key("RS256", "rsa-2")
      local jwt = assert(token.parse(tokens.sign(other, tokens.claims(ISS), { kid = "rsa-1" })))
      assert.is_false(token.verify_signature(jwt, public(rsa)))
    end)

    it("rejects tampered claims", function()
      local t = tokens.sign(rsa, tokens.claims(ISS))
      local h, _, s = t:match("^([^.]+)%.([^.]+)%.([^.]+)$")
      local forged = base64.encode_base64url(require("cjson").encode(tokens.claims(ISS, { sub = "admin" })))
      local jwt = assert(token.parse(h .. "." .. forged .. "." .. s))
      assert.is_false(token.verify_signature(jwt, public(rsa)))
    end)
  end)

  describe("JWK selection", function()
    it("matches kty, crv, use and alg", function()
      assert.is_true(provider._jwk_usable(rsa.jwk, "RS256"))
      assert.is_true(provider._jwk_usable(rsa.jwk, "PS256"))
      assert.is_false(provider._jwk_usable(rsa.jwk, "ES256"))
      assert.is_true(provider._jwk_usable(ec.jwk, "ES256"))
      assert.is_false(provider._jwk_usable(ec.jwk, "ES384"))
      assert.is_true(provider._jwk_usable(ed.jwk, "EdDSA"))
      assert.is_false(provider._jwk_usable({ kty = "RSA", use = "enc", n = "x", e = "AQAB" }, "RS256"))
      assert.is_false(provider._jwk_usable({ kty = "RSA", alg = "RS512", n = "x", e = "AQAB" }, "RS256"))
    end)

    it("honours key_ops: a key listed for other operations is never a verification key", function()
      local enc = { kty = "RSA", key_ops = { "encrypt" }, n = "x", e = "AQAB" }
      assert.is_false(provider._jwk_usable(enc, "RS256"))
      assert.is_false(provider._jwk_usable({ kty = "RSA", key_ops = "verify", n = "x", e = "AQAB" }, "RS256"))
      assert.is_true(provider._jwk_usable({ kty = "RSA", key_ops = { "verify" }, n = "x", e = "AQAB" }, "RS256"))
      -- an encryption-only key next to the signing key: a token without kid still has one candidate
      local signing = {}
      for k, v in pairs(rsa.jwk) do signing[k] = v end
      signing.kid = nil
      assert.equal(signing, provider._find_key({ keys = { enc, signing } }, "RS256", nil))
    end)

    it("ignores JWKs with private key material", function()
      local priv = { kty = "RSA", n = "x", e = "AQAB", d = "secret" }
      assert.is_false(provider._jwk_usable(priv, "RS256"))
      assert.is_false(provider._jwk_usable({ kty = "oct", k = "c2VjcmV0" }, "RS256"))
    end)

    it("accepts a token without kid only with exactly one fitting key", function()
      assert.truthy(provider._find_key({ keys = { rsa.jwk, ec.jwk } }, "RS256", nil))
      local rsa2 = tokens.key("RS256", "rsa-2")
      assert.is_nil(provider._find_key({ keys = { rsa.jwk, rsa2.jwk } }, "RS256", nil))
      assert.equal("rsa-2", provider._find_key({ keys = { rsa.jwk, rsa2.jwk } }, "RS256", "rsa-2").kid)
    end)
  end)

  describe("capped response reads", function()
    local function response(chunks, headers)
      local i = 0
      return { headers = headers or {}, body_reader = function()
        i = i + 1
        local c = chunks[i]
        if c == nil then return nil end
        return c[1], c[2]
      end }
    end

    it("accepts a body that ends with the connection close", function()
      assert.equal("abcdef", provider._read_capped(response({ { "abc" }, { "def", "closed" } })))
      assert.equal("abc", provider._read_capped(response({ { "abc" }, { "", "closed" } })))
    end)

    it("rejects bodies over the cap, declared or streamed", function()
      assert.is_nil(provider._read_capped(response({}, { ["Content-Length"] = tostring(600 * 1024) })))
      local big = string.rep("x", 65536)
      local chunks = {}
      for i = 1, 9 do chunks[i] = { big } end
      assert.is_nil(provider._read_capped(response(chunks)))
    end)

    it("accepts only one decimal Content-Length (#226)", function()
      assert.equal("abc", provider._read_capped(response({ { "abc" } }, { ["Content-Length"] = "3" })))
      -- spaces or tabs around the digits are legal, and kept by the client
      assert.equal("abc", provider._read_capped(response({ { "abc" } }, { ["Content-Length"] = " 3\t" })))
      assert.equal("abc", provider._read_capped(response({ { "abc" } }, { ["Content-Length"] = "003" })))
      for _, bad in ipairs({ "-1", "-0", "0x10", "3.0", "1e2", "", "3 3" }) do
        local body, err = provider._read_capped(response({ { "abc" } }, { ["Content-Length"] = bad }))
        assert.is_nil(body, bad)
        assert.equal("invalid Content-Length", err)
      end
      local _, err = provider._read_capped(response({ { "abc" } }, { ["Content-Length"] = { "3", "3" } }))
      assert.equal("invalid Content-Length", err)
      -- also next to chunked: an HTTP/1.0 answer is framed by its length
      _, err = provider._read_capped(response({ { "abc" } }, { ["Transfer-Encoding"] = "chunked",
                                                              ["Content-Length"] = "-1" }))
      assert.equal("invalid Content-Length", err)
      -- an answer without a body (HEAD, 204, 304) reads nothing, whatever length it announces
      local r = response({ { "abc" } }, { ["Content-Length"] = "512000000" })
      r.has_body = false
      assert.equal("", provider._read_capped(r))
    end)

    it("propagates other read errors", function()
      assert.is_nil(provider._read_capped(response({ { "abc" }, { nil, "timeout" } })))
    end)

    it("stops at the caller's deadline, however small the chunks", function()
      local _, err = provider._read_capped(response({ { "a" }, { "b" }, { "c", "closed" } }), ngx.now() - 1)
      assert.equal("response took too long", err)
      assert.equal("abc", provider._read_capped(response({ { "a" }, { "b" }, { "c", "closed" } }), ngx.now() + 60))
    end)
  end)

  describe("discovery validation", function()
    local conf = { issuer = ISS, ssl_verify = true }

    it("accepts https endpoints", function()
      assert.truthy(provider._validate_discovery(conf, { issuer = ISS, jwks_uri = ISS .. "/jwks",
                                                        token_endpoint = ISS .. "/token" }))
    end)

    it("rejects an issuer mismatch and advertised http endpoints", function()
      assert.is_nil(provider._validate_discovery(conf, { issuer = "https://other.test" }))
      assert.is_nil(provider._validate_discovery(conf, { issuer = ISS, jwks_uri = "http://idp.example.test/jwks" }))
      assert.is_nil(provider._validate_discovery(conf, { issuer = ISS, token_endpoint = "http://idp.example.test/t" }))
      -- #226: the client writes the path into the request line as is
      local ok, err = provider._validate_discovery(conf, { issuer = ISS, token_endpoint = ISS .. "/t\r\nX-Evil: 1" })
      assert.is_nil(ok)
      assert.equal("discovery token_endpoint must not contain whitespace or control characters", err)
      -- #222: the host the HTTP client connects to, and no fragments
      local plain = setmetatable({ ssl_verify = false }, { __index = conf })
      local ok, err = provider._validate_discovery(plain, { issuer = ISS,
                                                            jwks_uri = "http://idp.example.test?x=@127.0.0.1/jwks" })
      assert.is_nil(ok)
      assert.equal("discovery jwks_uri must use https", err:match("^discovery jwks_uri must use https"))
      ok, err = provider._validate_discovery(conf, { issuer = ISS, authorization_endpoint = ISS .. "/authorize#@evil.test" })
      assert.is_nil(ok)
      assert.equal("discovery authorization_endpoint must not contain a fragment", err)
      assert.truthy(provider._validate_discovery(conf, { issuer = ISS, jwks_uri = "https://idp.example.test?x=@evil.test" }))
      assert.truthy(provider._validate_discovery(plain, { issuer = ISS, jwks_uri = "http://[::1]/jwks" }))
    end)

    it("accepts http on loopback only with ssl_verify off", function()
      local d = { issuer = ISS, jwks_uri = "http://127.0.0.1:9000/jwks" }
      assert.is_nil(provider._validate_discovery(conf, d))
      assert.truthy(provider._validate_discovery({ issuer = ISS, ssl_verify = false }, d))
    end)
  end)

  describe("verify_claims()", function()
    local NOW = 1800000000

    local function claims(extra)
      local c = { iss = ISS, sub = "u", aud = "api", iat = NOW, exp = NOW + 60 }
      for k, v in pairs(extra or {}) do
        if v == false then c[k] = nil else c[k] = v end
      end
      return c
    end

    it("accepts valid claims", function()
      assert.truthy(token.verify_claims(claims(), CONF, NOW))
    end)

    it("checks the issuer exactly", function()
      assert.is_nil(token.verify_claims(claims({ iss = ISS .. "/" }), CONF, NOW))
      assert.is_nil(token.verify_claims(claims({ iss = false }), CONF, NOW))
    end)

    it("checks audience as string or array", function()
      assert.truthy(token.verify_claims(claims({ aud = { "other", "api" } }), CONF, NOW))
      assert.is_nil(token.verify_claims(claims({ aud = "other" }), CONF, NOW))
      assert.is_nil(token.verify_claims(claims({ aud = { "other" } }), CONF, NOW))
      assert.is_nil(token.verify_claims(claims({ aud = false }), CONF, NOW))
      -- #225: no configured audiences accepts no token
      local none = setmetatable({ audiences = ngx.null }, { __index = CONF })
      local ok, err = token.verify_claims(claims(), setmetatable({ audiences = {} }, { __index = CONF }), NOW)
      assert.is_nil(ok)
      assert.equal("no audiences configured", err)
      assert.is_nil(token.verify_claims(claims(), none, NOW))
      assert.is_false(token.audience_ok("api", nil))
    end)

    it("takes the audience claim from the provider preset unless set (#214)", function()
      local claims = { iss = ISS, client_id = "app-1", exp = ngx.time() + 60 }
      local cognito = setmetatable({ provider = "cognito", audiences = { "app-1" } }, { __index = CONF })
      assert.is_true(token.verify_claims(claims, cognito))
      local explicit = setmetatable({ provider = "cognito", audience_claim = "aud", audiences = { "app-1" } },
                                    { __index = CONF })
      assert.is_nil(token.verify_claims(claims, explicit))
      local generic = setmetatable({ provider = "generic", audiences = { "app-1" } }, { __index = CONF })
      assert.is_nil(token.verify_claims(claims, generic))
    end)

    it("reads the audience from audience_claim", function()
      local conf = setmetatable({ audience_claim = "client_id", audiences = { "app-1" } }, { __index = CONF })
      assert.truthy(token.verify_claims(claims({ aud = false, client_id = "app-1" }), conf, NOW))
      assert.is_nil(token.verify_claims(claims({ aud = false, client_id = "app-2" }), conf, NOW))
      assert.is_nil(token.verify_claims(claims({ aud = "app-1" }), conf, NOW))
    end)

    it("rejects unsupported audience types", function()
      assert.is_nil(token.verify_claims(claims({ aud = 1 }), CONF, NOW))
      assert.is_nil(token.verify_claims(claims({ aud = { api = true } }), CONF, NOW))
    end)

    it("applies the leeway to exp, nbf and iat", function()
      assert.truthy(token.verify_claims(claims({ exp = NOW - 10 }), CONF, NOW))
      assert.is_nil(token.verify_claims(claims({ exp = NOW - 30 }), CONF, NOW))
      assert.truthy(token.verify_claims(claims({ nbf = NOW + 10 }), CONF, NOW))
      assert.is_nil(token.verify_claims(claims({ nbf = NOW + 31 }), CONF, NOW))
      assert.is_nil(token.verify_claims(claims({ iat = NOW + 31 }), CONF, NOW))
    end)

    it("requires exp by default", function()
      assert.is_nil(token.verify_claims(claims({ exp = false }), CONF, NOW))
    end)

    it("treats a JSON null as a missing claim", function()
      local conf = setmetatable({ required_claims = { "exp", "tenant" } }, { __index = CONF })
      assert.truthy(token.verify_claims(claims({ tenant = "t1" }), conf, NOW))
      assert.is_nil(token.verify_claims(claims({ tenant = require("cjson").null }), conf, NOW))
      assert.is_nil(token.verify_claims(claims({ exp = require("cjson").null }), CONF, NOW))
    end)

    it("rejects non-numeric time claims", function()
      assert.is_nil(token.verify_claims(claims({ exp = tostring(NOW + 60) }), CONF, NOW))
      assert.is_nil(token.verify_claims(claims({ nbf = "0" }), CONF, NOW))
    end)
  end)

  describe("scopes", function()
    it("reads space-separated strings and arrays", function()
      assert.same({ "a", "b" }, token.scopes({ scope = "a  b" }, { "scope", "scp" }))
      assert.same({ "a", "b" }, token.scopes({ scp = { "a", "b" } }, { "scope", "scp" }))
      assert.same({}, token.scopes({}, { "scope" }))
    end)

    it("splits strings on spaces only (#229)", function()
      assert.same({ "a\tb", "c" }, token.scopes({ scope = "a\tb c" }, { "scope" }))
      assert.same({ "a\nb" }, token.scopes({ scope = "a\nb" }, { "scope" }))
      assert.same({ "a", "b" }, token.split_scopes(" a  b "))
    end)

    it("never falls through to the next claim when the first one is malformed", function()
      assert.same({}, token.scopes({ scope = 5, scp = { "admin" } }, { "scope", "scp" }))
      assert.same({}, token.scopes({ scope = { "a", 1 } }, { "scope" }))
      assert.same({ "admin" }, token.scopes({ scp = { "admin" } }, { "scope", "scp" }))
      -- a JSON null is a missing claim
      assert.same({ "admin" }, token.scopes({ scope = require("cjson").null, scp = { "admin" } }, { "scope", "scp" }))
    end)

    it("matches all or any", function()
      assert.is_true(token.scopes_ok({ "a", "b" }, { "a", "b" }, "all"))
      assert.is_false(token.scopes_ok({ "a" }, { "a", "b" }, "all"))
      assert.is_true(token.scopes_ok({ "a" }, { "a", "b" }, "any"))
      assert.is_false(token.scopes_ok({ "c" }, { "a", "b" }, "any"))
      assert.is_true(token.scopes_ok({}, nil, "all"))
    end)
  end)

  describe("bearer cache (#206)", function()
    local real_signing_key = provider.signing_key
    local real_jwks_gen = provider.jwks_gen
    local real_verify_signature = token.verify_signature
    local real_time = ngx.time
    local real_now = ngx.now
    local gen, lookups, signatures

    local function conf(extra)
      local c = { issuer = ISS, audiences = { "api" }, allowed_algs = { "RS256", "ES256" },
                  required_claims = {}, leeway = 0, jwt_cache_ttl = 60 }
      for k, v in pairs(extra or {}) do c[k] = v end
      return c
    end

    local function fresh_token(extra)
      return tokens.sign(rsa, tokens.claims(ISS, extra or { jti = tostring(math.random(1e9)) }))
    end

    before_each(function()
      gen, lookups, signatures = "g1", 0, 0
      provider.signing_key = function(_, _, kid)
        lookups = lookups + 1
        if kid ~= "rsa-1" then
          return nil, provider.INVALID, "no usable key"
        end
        return rsa.pkey, nil, nil, gen
      end
      provider.jwks_gen = function() return gen end
      token.verify_signature = function(jwt, key)
        signatures = signatures + 1
        return real_verify_signature(jwt, key)
      end
    end)

    after_each(function()
      provider.signing_key = real_signing_key
      provider.jwks_gen = real_jwks_gen
      token.verify_signature = real_verify_signature
      ngx.time = real_time  -- luacheck: ignore
      ngx.now = real_now  -- luacheck: ignore
    end)

    it("checks the signature once per token, and hands out a copy of the claims", function()
      local c, t = conf(), fresh_token()
      local first = assert(bearer.verify(c, t))
      first.sub = "changed by another plugin"
      local second = assert(bearer.verify(c, t))
      assert.equal(1, lookups)
      assert.equal(1, signatures)
      assert.equal("user-1", second.sub)
      assert.not_equal(first, second)
    end)

    it("checks every signature with jwt_cache_ttl 0", function()
      local c, t = conf({ jwt_cache_ttl = 0 }), fresh_token()
      assert.truthy(bearer.verify(c, t))
      assert.truthy(bearer.verify(c, t))
      assert.equal(2, lookups)
      assert.equal(2, signatures)
    end)

    it("checks the claims again on a hit", function()
      local now = real_time()
      local c, t = conf(), fresh_token({ iat = now })
      assert.truthy(bearer.verify(c, t))
      ngx.time = function() return now - 1 end  -- luacheck: ignore
      local claims, kind, err = bearer.verify(c, t)
      assert.is_nil(claims)
      assert.equal(provider.INVALID, kind)
      assert.equal("token issued in the future", err)
      assert.equal(1, lookups)

      -- and the expiry, with the current time
      local exp_token = fresh_token({ exp = now + 30 })
      ngx.time = real_time  -- luacheck: ignore
      assert.truthy(bearer.verify(c, exp_token))
      ngx.time = function() return now + 31 end  -- luacheck: ignore
      claims, kind, err = bearer.verify(c, exp_token)
      assert.is_nil(claims)
      assert.equal(provider.INVALID, kind)
      assert.equal("token expired", err)
      assert.equal(2, lookups)
    end)

    it("never keeps a token past its exp", function()
      local exp = real_time() + 30
      local c = conf({ leeway = 10 })
      local t = fresh_token({ exp = exp })
      assert.truthy(bearer.verify(c, t))
      assert.truthy(bearer.verify(c, t))
      assert.equal(1, lookups)

      -- A request can reach exp while resolving a cached token's JWKS.
      provider.jwks_gen = function()
        ngx.now = function() return exp end  -- luacheck: ignore
        ngx.time = ngx.now  -- luacheck: ignore
        return gen
      end
      assert.truthy(bearer.verify(c, t)) -- still valid with leeway, uncached
      assert.equal(2, lookups)
      assert.truthy(bearer.verify(c, t))
      assert.equal(3, lookups)

      ngx.time = function() return exp + 10 end  -- luacheck: ignore
      local claims, kind, err = bearer.verify(c, t)
      assert.is_nil(claims)
      assert.equal(provider.INVALID, kind)
      assert.equal("token expired", err)
      assert.equal(4, lookups)
    end)

    it("reverifies a token after the configured TTL elapses", function()
      local c, t = conf({ jwt_cache_ttl = 5 }), fresh_token()
      local now = real_now()
      ngx.now = function() return now end  -- luacheck: ignore
      assert.truthy(bearer.verify(c, t))
      now = now + 4
      assert.truthy(bearer.verify(c, t))
      assert.equal(1, lookups)
      now = now + 1
      assert.truthy(bearer.verify(c, t))
      assert.equal(2, lookups)
    end)

    it("reverifies tokens without exp when the configuration allows them", function()
      local c = conf()
      local claims = tokens.claims(ISS)
      claims.exp = nil
      local t = tokens.sign(rsa, claims)
      assert.truthy(bearer.verify(c, t))
      assert.truthy(bearer.verify(c, t))
      assert.equal(2, lookups)
    end)

    it("verifies again after a JWKS refresh, and rejects a token whose key is gone", function()
      local c, t = conf(), fresh_token()
      assert.truthy(bearer.verify(c, t))
      gen = "g2"
      assert.truthy(bearer.verify(c, t))
      assert.equal(2, lookups)
      assert.truthy(bearer.verify(c, t))
      assert.equal(2, lookups)

      -- the key was removed: the next refresh gives a new generation
      gen = "g3"
      provider.signing_key = function()
        lookups = lookups + 1
        return nil, provider.INVALID, "no usable key for the token's alg and kid"
      end
      local claims, kind = bearer.verify(c, t)
      assert.is_nil(claims)
      assert.equal(provider.INVALID, kind)
      assert.equal(3, lookups)
    end)

    it("fails a hit as a miss would when the JWKS cannot be used", function()
      local c, t = conf(), fresh_token()
      assert.truthy(bearer.verify(c, t))
      provider.jwks_gen = function() return nil, provider.UNAVAILABLE, "no cached jwks" end
      local claims, kind = bearer.verify(c, t)
      assert.is_nil(claims)
      assert.equal(provider.UNAVAILABLE, kind)
    end)

    it("never reuses a token accepted under another configuration", function()
      local t = fresh_token()
      assert.truthy(bearer.verify(conf(), t))
      -- same issuer and audience, but only at+jwt tokens: the header is checked
      local claims, kind, err = bearer.verify(conf({ token_types = { "at+jwt" } }), t)
      assert.is_nil(claims)
      assert.equal(provider.INVALID, kind)
      assert.equal("typ not allowed", err)
      claims, kind, err = bearer.verify(conf({ allowed_algs = { "ES256" } }), t)
      assert.is_nil(claims)
      assert.equal(provider.INVALID, kind)
      assert.equal("algorithm not allowed", err)
    end)

    it("never caches large claims or an unstored key set", function()
      local c = conf()
      -- a token over 4 KiB is cached while its claims fit: the cache keeps a
      -- digest of the token, not the token
      local long = fresh_token({ jti = string.rep("x", 3200) })
      assert.is_true(#long > 4096)
      assert.truthy(bearer.verify(c, long))
      assert.truthy(bearer.verify(c, long))
      assert.equal(1, lookups)
      local big = fresh_token({ jti = string.rep("x", 4096) })
      assert.truthy(bearer.verify(c, big))
      assert.truthy(bearer.verify(c, big))
      assert.equal(3, lookups)

      local t = fresh_token()
      gen = "uncached|1"
      assert.truthy(bearer.verify(c, t))
      assert.truthy(bearer.verify(c, t))
      assert.equal(5, lookups)
    end)

    it("never caches a failure", function()
      local c = conf()
      local t = fresh_token()
      local bad = t:sub(1, -6) .. (t:sub(-5, -5) == "A" and "B" or "A") .. t:sub(-4)
      assert.is_nil(bearer.verify(c, bad))
      assert.is_nil(bearer.verify(c, bad))
      assert.equal(2, lookups)
      local other = tokens.sign(rsa, tokens.claims(ISS), { kid = "unknown" })
      assert.is_nil(bearer.verify(c, other))
      assert.is_nil(bearer.verify(c, other))
      assert.equal(4, lookups)
    end)
  end)
end)
