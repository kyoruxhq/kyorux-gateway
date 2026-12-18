-- Kyorux: kyorux-oidc login helpers (#182). Spec: docs/specs/kyorux-oidc.md §6.3-§6.5, §9
require "spec.helpers"
local login = require "kong.plugins.kyorux-oidc.login"
local urls = require "kong.plugins.kyorux-oidc.urls"
local log = require "kong.plugins.kyorux-oidc.log"


describe("Plugin: kyorux-oidc (login helpers)", function()
  describe("sanitize_target()", function()
    it("keeps relative paths with queries", function()
      assert.equal("/", login.sanitize_target("/"))
      assert.equal("/app?x=1", login.sanitize_target("/app?x=1"))
      assert.equal("/a/b", login.sanitize_target("/a/b"))
    end)

    it("returns overlong targets to /", function()
      assert.equal("/", login.sanitize_target("/" .. string.rep("a", 512)))
      local ok = "/" .. string.rep("a", 511)
      assert.equal(ok, login.sanitize_target(ok))
    end)

    for _, evil in ipairs({
      "//evil.test", "/\\evil.test", "https://evil.test", "evil.test",
      "/%2F%2Fevil.test", "%2F%2Fevil.test", "/%5Cevil.test", "/%252F%252Fevil.test",
      "/a%0d%0aSet-Cookie:x=1", "", "/%09/evil.test",
      "//evil.test/%2E%2E%2Fcallback", "/a/../b", "/a/./b", "/a/..", "/x%2Fy", "/x%2fy",
      "/%2e%2e/evil", "/x%5Cy", "/a\\b",
    }) do
      it("rewrites " .. evil .. " to /", function()
        assert.equal("/", login.sanitize_target(evil))
      end)
    end
  end)

  -- Kyorux: #203
  describe("logout origin check", function()
    local check = login._check_logout_origin
    local conf = { logout_allowed_origins = { "https://spa.example.test", "https://[::1]:8443" } }
    local function req(t)
      t.host = t.host or "app.example.test"
      return t
    end
    local function ok(t) assert.is_true((check(conf, req(t)))) end
    local function refused(t)
      local passed, reason, warning = check(conf, req(t))
      assert.is_false(passed)
      assert.is_string(reason)
      return warning
    end

    it("accepts clients that send neither header", function()
      ok({})
      ok({ trusted = true, xf_host = "a, b" })
    end)

    it("compares only host and port when the scheme is not known", function()
      ok({ origin = "https://app.example.test", site = "same-origin" })
      ok({ origin = "http://app.example.test" })
      ok({ origin = "https://app.example.test:443" })
      ok({ origin = "https://app.example.test", host = "app.example.test:443" })
      ok({ origin = "https://APP.example.test", host = "App.Example.Test" })
      refused({ origin = "https://other.example.test" })
      refused({ origin = "https://app.example.test:8443" })
      refused({ origin = "https://app.example.test", host = "app.example.test:8443" })
      refused({ origin = "null" })
      refused({ origin = "https://app.example.test", site = "same-site" })
      refused({ site = "cross-site" })
      refused({ origin = "https://app.example.test", host = "" })
      refused({ origin = "https://app.example.test", host = "app.example.test:99999" })
    end)

    it("requires the scheme when the connection or a trusted proxy tells it", function()
      ok({ origin = "https://app.example.test", https = true })
      refused({ origin = "http://app.example.test", https = true })
      ok({ origin = "https://app.example.test", trusted = true, xf_proto = "https" })
      refused({ origin = "http://app.example.test", trusted = true, xf_proto = "https" })
      refused({ origin = "https://app.example.test", trusted = true, xf_proto = "gopher" })
    end)

    it("ignores X-Forwarded-* from a client outside trusted_ips", function()
      ok({ origin = "https://app.example.test", xf_host = "evil.example.test", xf_proto = "http",
           xf_port = "81" })
      refused({ origin = "https://evil.example.test", xf_host = "evil.example.test" })
      ok({ origin = "https://app.example.test", xf_host = "a, b" })
    end)

    it("compares only the forwarded authority from a trusted proxy", function()
      local t = { trusted = true, xf_host = "public.example.test", xf_proto = "https" }
      t.origin = "https://public.example.test"
      ok(t)
      t.origin = "https://app.example.test"
      refused(t)
      ok({ origin = "https://public.example.test:8443", trusted = true, xf_host = "public.example.test",
           xf_proto = "https", xf_port = "8443" })
      ok({ origin = "https://app.example.test:8443", trusted = true, xf_proto = "https", xf_port = "8443" })
      refused({ origin = "https://public.example.test", trusted = true, xf_host = "public.example.test",
                xf_proto = "https", xf_port = "8443" })
      refused({ origin = "https://public.example.test", trusted = true, xf_host = "public.example.test",
                xf_port = "x" })
    end)

    it("refuses lists in trusted X-Forwarded-* headers", function()
      for _, h in ipairs({ "xf_host", "xf_proto", "xf_port" }) do
        local t = { origin = "https://app.example.test", trusted = true }
        t[h] = h == "xf_host" and "app.example.test, evil.example.test"
               or h == "xf_proto" and "https, http" or "443, 80"
        refused(t)
      end
    end)

    it("matches IPv6 literals and ignores one trailing dot", function()
      ok({ origin = "http://[::1]:8000", host = "[::1]:8000" })
      ok({ origin = "http://[2001:db8::1]", host = "[2001:DB8::1]" })
      refused({ origin = "http://[::1]:8000", host = "[::2]:8000" })
      ok({ origin = "https://[2001:db8::1]:8443", trusted = true, xf_host = "[2001:db8::1]:8443",
           xf_proto = "https" })
      ok({ origin = "https://app.example.test", host = "app.example.test." })
      ok({ origin = "https://app.example.test.", host = "app.example.test" })
      refused({ origin = "https://app.example.test..", host = "app.example.test" })
    end)

    it("accepts logout_allowed_origins in any equivalent form", function()
      ok({ origin = "https://spa.example.test", site = "same-site" })
      ok({ origin = "https://SPA.example.test:443", site = "cross-site" })
      ok({ origin = "https://[::1]:8443", site = "cross-site" })
      refused({ origin = "https://spa.example.test:8443", site = "same-site" })
    end)

    it("escapes control characters and cuts long values in the warning", function()
      local w = refused({ origin = "https://evil.test\1\127\27[31m", site = "cross-site\n",
                          host = string.rep("h", 500) })
      assert.not_matches("[%c\127]", w)
      assert.matches("\\x01\\x7f\\x1b", w, nil, true)
      assert.matches("cross-site\\x0a", w, nil, true)
      assert.not_matches(string.rep("h", 201), w, nil, true)
      assert.matches("configure trusted_ips or logout_allowed_origins", w, nil, true)
    end)
  end)

  describe("log lines", function()
    it("never carry control characters", function()
      assert.equal("a b c", log._message("a\nb", "\r", "c"))
    end)
  end)

  describe("loopback hosts", function()
    it("accepts only localhost, ::1 and 127.0.0.0/8 literals", function()
      for _, h in ipairs({ "localhost", "::1", "[::1]", "127.0.0.1", "127.255.0.9",
                           "[0:0:0:0:0:0:0:1]", "[::0:1]" }) do
        assert.is_true(urls.is_loopback(h), h)
      end
      for _, h in ipairs({ "127.evil.test", "127.0.0.1.evil.test", "127.0.0.256", "1270.0.0.1",
                           "10.0.0.1", "localhost.evil.test", "[::]", "[::2]", "[1::1]", "localhost.",
                           "127.0.0.1." }) do
        assert.is_false(urls.is_loopback(h), h)
      end
    end)
  end)

  describe("logout whose session cookie does not open (#229)", function()
    local log = require "kong.plugins.kyorux-oidc.log"
    local real_var, real_warn = ngx.var, log.warn
    local warned

    local function new_conf()
      return { issuer = "https://idp.example.test", client_id = "web", session_cookie_name = "kyorux",
               ssl_verify = true, allowed_algs = { "RS256" }, leeway = 0, pkce = true }
    end

    before_each(function()
      warned = {}
      log.warn = function(...) warned[#warned + 1] = log._message(...) end
    end)

    after_each(function()
      ngx.var, log.warn = real_var, real_warn
    end)

    it("warns when the browser sent the session cookie", function()
      local conf = new_conf()
      ngx.var = {}
      login._warn_unopened_logout(conf, nil)
      assert.equal(0, #warned)
      ngx.var = { ["cookie_" .. login._cookie_name(conf)] = "x" }
      login._warn_unopened_logout(conf, nil)
      assert.equal(1, #warned)
      assert.matches("the session cookie did not open", warned[1], nil, true)
      assert.matches("session_storage", warned[1], nil, true)
      -- once a minute per configuration
      login._warn_unopened_logout(conf, nil)
      assert.equal(1, #warned)
    end)

    it("stays quiet when the login id names a login that already ended", function()
      local conf = new_conf()
      ngx.var = { ["cookie_" .. login._cookie_name(conf)] = "x" }
      login._warn_unopened_logout(conf, { lid = "l", dl = ngx.now() - 1 })
      assert.equal(0, #warned)
      login._warn_unopened_logout(conf, { lid = "l", dl = ngx.now() + 60 })
      assert.equal(1, #warned)
      assert.matches("only its login id did", warned[1], nil, true)
    end)
  end)

  describe("ID token key lookup (#227)", function()
    local tokens = require "spec.fixtures.kyorux-oidc.tokens"
    local provider = require "kong.plugins.kyorux-oidc.provider"
    local real_signing_key = provider.signing_key

    after_each(function()
      provider.signing_key = real_signing_key
    end)

    it("keeps the login when a refreshed ID token's key is not known yet", function()
      local key = tokens.key("RS256", "rotated")
      local conf = { issuer = "https://idp.example.test", client_id = "web", allowed_algs = { "RS256" }, leeway = 0 }
      local raw = tokens.sign(key, { iss = conf.issuer, sub = "user-1", aud = "web", iat = ngx.time(),
                                     exp = ngx.time() + 60 })
      provider.signing_key = function()
        return nil, provider.INVALID, "no usable key for the token's alg and kid"
      end
      -- refresh (the subject is expected): a provider-side condition
      local claims, kind = login._verify_id_token(conf, raw, { sub = "user-1" })
      assert.is_nil(claims)
      assert.equal("invalid", kind)
      -- callback: still a token that does not fit
      claims, kind = login._verify_id_token(conf, raw, { nonce = "n" })
      assert.is_nil(claims)
      assert.equal("unauthorized", kind)
    end)
  end)

  describe("provider logout URL (#225)", function()
    it("checks a configured end_session_endpoint before sending the browser there", function()
      local conf = { ssl_verify = true, end_session_endpoint = "https://idp.example.test/logout" }
      assert.equal("https://idp.example.test/logout", login._end_session_endpoint(conf, nil))
      -- a stored configuration that predates the schema rule
      conf.end_session_endpoint = "http://idp.example.test/logout"
      assert.is_nil(login._end_session_endpoint(conf, nil))
      conf.end_session_endpoint = "https://idp.example.test/logout#x"
      assert.is_nil(login._end_session_endpoint(conf, nil))
    end)
  end)

  describe("ID token audience", function()
    local conf = { client_id = "web", audiences = { "api" } }

    it("accepts the client alone, or with trusted audiences and azp", function()
      assert.is_true(login._id_token_audience_ok(conf, { aud = "web" }))
      assert.is_true(login._id_token_audience_ok(conf, { aud = { "web" } }))
      assert.is_true(login._id_token_audience_ok(conf, { aud = "web", azp = "web" }))
      assert.is_true(login._id_token_audience_ok(conf, { aud = { "web", "api" }, azp = "web" }))
    end)

    it("rejects other audiences, other types, a foreign or missing azp and untrusted audiences", function()
      assert.is_false(login._id_token_audience_ok(conf, { aud = "other" }))
      assert.is_false(login._id_token_audience_ok(conf, { aud = 1 }))
      assert.is_false(login._id_token_audience_ok(conf, { aud = { web = true } }))
      assert.is_false(login._id_token_audience_ok(conf, {}))
      assert.is_false(login._id_token_audience_ok(conf, { aud = { "web", "api" }, azp = "api" }))
      -- several audiences need azp (OIDC Core §3.1.3.7)
      assert.is_false(login._id_token_audience_ok(conf, { aud = { "web", "api" } }))
      -- an audience the instance does not trust
      assert.is_false(login._id_token_audience_ok(conf, { aud = { "web", "other" }, azp = "web" }))
      assert.is_false(login._id_token_audience_ok(conf, { aud = "web", azp = "other" }))
      assert.is_false(login._id_token_audience_ok(conf, { aud = { "web", 1 }, azp = "web" }))
    end)
  end)

  describe("filter_session_cookies()", function()
    it("removes every session and pending-login cookie, with chunks 2 to 9, keeps the rest", function()
      assert.equal("a=1; kyorux_oidc_login=keep; kyorux_oidc_123=keep; kyorux=keep; kyorux_oidc_0a1b2c3d10=keep",
        login.filter_session_cookies(
          "kyorux_oidc_0a1b2c3d=x; kyorux_oidc_0a1b2c3d3=x; kyorux_oidc_0a1b2c3d9=x; Kyorux_Oidc_0A1B2C3D_Login=y; "
          .. "kyorux_oidc_ffffffff_login2=y; a=1; kyorux_oidc_login=keep; kyorux_oidc_123=keep; kyorux=keep; "
          .. "kyorux_oidc_0a1b2c3d10=keep"))
    end)

    it("removes the login id cookie of Redis sessions and the grant cookie, with chunks", function()
      assert.equal("b=2", login.filter_session_cookies(
        "kyorux_oidc_0a1b2c3d_lid=x; kyorux_oidc_0a1b2c3d_g=y; kyorux_oidc_0a1b2c3d_g2=z; b=2"))
    end)

    it("sets Secure on its own cookies whenever SameSite is None, as lua-resty-session does", function()
      assert.is_true(login._cookie_secure({ session_cookie_secure = false, session_cookie_samesite = "None" }))
      assert.is_true(login._cookie_secure({ session_cookie_secure = true, session_cookie_samesite = "Lax" }))
      assert.is_false(login._cookie_secure({ session_cookie_secure = false, session_cookie_samesite = "Lax" }))
    end)

    it("follows shared refresh results, and knows when an unreadable one means superseded", function()
      local conf = { issuer = "https://a.test", client_id = "web" }
      local secret = string.rep("s", 32)
      local coord = login._coord
      local real_get = coord.get
      local store = {}
      coord.get = function(_, key)
        local v = store[key]
        if v == "ERROR" then return nil, "timeout" end
        return v
      end
      finally(function() coord.get = real_get end)
      local function put(user, value)
        local key = "refreshed|" .. login._refresh_key(conf, user)
        store[key] = value or login._seal(secret, user, key)
        return key
      end
      local g0 = { lid = "l", rt = "rt-0", ae = 1 }
      local g1 = { lid = "l", rt = "rt-1", ae = 2, sc = "openid admin" }
      local g2 = { lid = "l", rt = "rt-2", ae = 3, sc = "openid" }
      local first = put(g0, nil)
      store[first] = login._seal(secret, g1, first)
      put(g1, login._seal(secret, g2, "refreshed|" .. login._refresh_key(conf, g1)))
      -- the latest result
      assert.equal("openid", login._shared_refresh(conf, first, { secret }).sc)
      -- a later step that cannot be read: superseded
      store["refreshed|" .. login._refresh_key(conf, g1)] = "ERROR"
      local data, err, superseded = login._shared_refresh(conf, first, { secret })
      assert.is_nil(data)
      assert.truthy(err)
      assert.is_true(superseded)
      -- a result no accepted secret opens: superseded
      data, err, superseded = login._shared_refresh(conf, first, { string.rep("x", 32) })
      assert.is_nil(data)
      assert.truthy(err)
      assert.is_true(superseded)
      -- nothing shared
      assert.is_nil(login._shared_refresh(conf, "refreshed|none", { secret }))
    end)

    it("waits for Redis to publish the cookie for the shared rotation", function()
      local conf = { issuer = "https://example.test", client_id = "web", session_storage = "redis", timeout = 500 }
      local secret = string.rep("s", 32)
      local marker = "refreshed|previous"
      local next_grant = { lid = "id", rt = "rotated", ae = 30 }
      local pending = login._seal(secret, next_grant, marker)
      next_grant.gc = "grant-cookie"
      local ready = login._seal(secret, next_grant, marker)
      local reads = 0
      local get = login._coord.get
      finally(function() login._coord.get = get end)
      login._coord.get = function(_, key)
        if key == marker then
          reads = reads + 1
          return reads == 1 and pending or ready
        end
      end
      assert.equal("grant-cookie", login._shared_refresh(conf, marker, { secret }, true).gc)
      assert.equal(2, reads)
      login._coord.get = function() return pending end
      conf.timeout = 1
      local result, err, final = login._shared_refresh(conf, marker, { secret }, true)
      assert.is_nil(result)
      assert.truthy(err)
      assert.is_true(final)
    end)

    it("rejects a shared result when logout was recorded or cannot be checked", function()
      local conf = { issuer = "https://example.test", client_id = "web", session_storage = "redis",
                     auth_methods = { "session" } }
      local get = login._coord.get
      finally(function() login._coord.get = get end)
      login._coord.get = function() return "1" end
      local kept, kind = login._keep_shared(conf, nil, { lid = "id" })
      assert.is_nil(kept)
      assert.equal("unauthorized", kind)
      login._coord.get = function() return nil, "timeout" end
      kept, kind = login._keep_shared(conf, nil, { lid = "id" })
      assert.is_nil(kept)
      assert.equal("unavailable", kind)
    end)

    it("keeps the tokens in a grant of the same login, apart from the session", function()
      local identity = { lid = "l1", n = "n", t = 1, dl = 2 }
      local user = login._merged(identity, { lid = "l1", at = "at", rt = "rt", ae = 3, idr = "i", sc = "s" })
      assert.same({ lid = "l1", n = "n", t = 1, dl = 2, at = "at", rt = "rt", ae = 3, idr = "i", sc = "s" }, user)
      -- a grant of another login, or none, is no login
      assert.is_nil(login._merged(identity, { lid = "l2", at = "at" }))
      assert.is_nil(login._merged(identity, nil))
      assert.is_nil(login._merged(nil, { lid = "l1" }))
    end)

    it("removes the cookies of instances with any other prefix", function()
      -- a bearer-only route with the default prefix next to a web route
      -- with its own: hide_credentials removes both
      assert.equal("b=2", login.filter_session_cookies(
        "app_oidc_0a1b2c3d=x; app_oidc_0a1b2c3d_login=y; __Host-shop_oidc_deadbeef2=z; b=2"))
    end)

    it("returns nil when only session cookies were sent", function()
      assert.is_nil(login.filter_session_cookies("kyorux_oidc_0a1b2c3d=x; kyorux_oidc_0a1b2c3d2=y"))
    end)

    it("names each session's cookie after its issuer and client", function()
      local a = login._cookie_name({ session_cookie_name = "kyorux", issuer = "https://a.test", client_id = "web" })
      local b = login._cookie_name({ session_cookie_name = "kyorux", issuer = "https://a.test", client_id = "spa" })
      assert.matches("^kyorux_oidc_%x%x%x%x%x%x%x%x$", a)
      assert.not_equal(a, b)
      assert.equal(a, login._cookie_name({ session_cookie_name = "kyorux", issuer = "https://a.test",
                                          client_id = "web" }))
      assert.matches("^app_oidc_%x%x%x%x%x%x%x%x$",
                     login._cookie_name({ session_cookie_name = "app", issuer = "https://a.test", client_id = "web" }))
    end)

    it("never shares a session between different verification policies", function()
      local base = { session_cookie_name = "kyorux", issuer = "https://a.test", client_id = "web",
                     ssl_verify = true, allowed_algs = { "RS256", "ES256" } }
      local a = login._cookie_name(base)
      for k, v in pairs({ ssl_verify = false, jwks_uri = "https://keys.test/jwks",
                          discovery_url = "https://a.test/other", https_proxy = "http://proxy.test",
                          allowed_algs = { "RS256" }, leeway = 300, pkce = false }) do
        local c = setmetatable({ [k] = v }, { __index = base })
        assert.not_equal(a, login._cookie_name(c), k)
      end
      -- the order of allowed_algs does not matter
      assert.equal(a, login._cookie_name(setmetatable({ allowed_algs = { "ES256", "RS256" } }, { __index = base })))
    end)

    it("keeps names that only look similar", function()
      assert.equal("a_oidc_0a1b2c3=keep; a_oidc_0a1b2c3g=keep; a_oidc_0a1b2c3d_logout=keep",
        login.filter_session_cookies("a_oidc_0a1b2c3=keep; a_oidc_0a1b2c3g=keep; a_oidc_0a1b2c3d_logout=keep"))
    end)
  end)

  describe("session secrets", function()
    local long = string.rep("s", 32)

    it("refuses a missing, unresolved or short primary secret", function()
      for _, v in ipairs({ "", "short", ngx.null, false }) do
        assert.is_nil(login._secrets({ session_secret = v }))
      end
      assert.equal(long, login._secrets({ session_secret = long }))
    end)

    it("leaves out fallbacks that are short or did not resolve", function()
      local secret, fallbacks = login._secrets({
        session_secret = long,
        session_secret_fallbacks = { "", string.rep("f", 32), "short" },
      })
      assert.equal(long, secret)
      assert.same({ string.rep("f", 32) }, fallbacks)
    end)
  end)

  describe("session options", function()
    local conf = {
      issuer = "https://idp.test", client_id = "web",
      session_secret = string.rep("s", 32), session_cookie_name = "kyorux_oidc",
      session_cookie_secure = true, session_cookie_samesite = "Lax",
      session_idle_timeout = 900, session_absolute_timeout = 1800,
      session_storage = "cookie",
    }

    it("never touches the grant, and binds it to the session's policy", function()
      local o = login._session_config(conf, conf.session_secret)
      local g = login._grant_config(conf, conf.session_secret)
      assert.equal(o.cookie_name .. "_g", g.cookie_name)
      assert.equal("kyorux-oidc-grant|" .. o.audience, g.audience)
      assert.equal(0, g.idling_timeout)
      assert.equal(0, g.rolling_timeout)
      assert.equal(conf.session_absolute_timeout, g.absolute_timeout)
      assert.equal(o.cookie_secure, g.cookie_secure)
      assert.equal(o.cookie_same_site, g.cookie_same_site)
      -- the session itself holds no tokens: a rolling save keeps its
      -- predecessor for the idle timeout
      assert.equal(conf.session_idle_timeout, o.stale_ttl)
      assert.equal(30, g.stale_ttl)
    end)

    it("preserves the stale-record grace for logins from the earlier Redis layout", function()
      local c = setmetatable({ session_storage = "redis", redis = {} }, { __index = conf })
      local store = "kong.plugins.kyorux-oidc.session_redis"
      ngx.ctx.kyorux_oidc_legacy_login = true
      finally(function() ngx.ctx.kyorux_oidc_legacy_login = nil end)
      assert.equal(30, login._grant_config(c, c.session_secret)[store].legacy_floor)
      ngx.ctx.kyorux_oidc_legacy_login = nil
      assert.is_nil(login._grant_config(c, c.session_secret)[store].legacy_floor)
    end)

    it("scopes sessions to the provider and client, HttpOnly", function()
      local o = login._session_config(conf, conf.session_secret)
      -- issuer, client and a hash of the verification policy
      assert.matches("^kyorux%-oidc|https://idp%.test|web|%x+$", o.audience)
      assert.is_true(o.cookie_http_only)
      assert.is_true(o.cookie_secure)
      assert.equal(1800, o.rolling_timeout)
      assert.is_nil(o.storage)
    end)

    it("keeps the rolling timeout well above the idle timeout", function()
      -- the library saves (resetting the rolling offset) after 3/4 of it
      for _, idle in ipairs({ 900, 1800, 28800 }) do
        local o = login._session_config(setmetatable({ session_idle_timeout = idle,
                                                       session_absolute_timeout = 31536000 },
                                                     { __index = conf }), conf.session_secret)
        assert.is_true(o.rolling_timeout >= 4 * idle, "idle " .. idle)
      end
    end)

    it("treats an empty Redis user or password as none", function()
      local c = setmetatable({ session_storage = "redis",
                               redis = { host = "r.test", port = 6379, username = "", password = "" } },
                             { __index = conf })
      local o = login._session_config(c, conf.session_secret)
      local S = "kong.plugins.kyorux-oidc.session_redis"
      assert.is_nil(o[S].username)
      assert.is_nil(o[S].password)
    end)

    it("touches sessions before the shortest idle timeout expires", function()
      for _, idle in ipairs({ 60, 61, 119, 900 }) do
        local o = login._session_config(setmetatable({ session_idle_timeout = idle }, { __index = conf }),
                                        conf.session_secret)
        assert.is_true(o.touch_threshold < idle, "idle " .. idle)
        assert.equal(0, o.touch_threshold)
      end
    end)

    it("maps the Redis settings with a pool per endpoint, user and password", function()
      local function redis(extra)
        local r = { host = "r.test", port = 6380, database = 2, timeout = 1000, ssl = true, ssl_verify = true }
        for k, v in pairs(extra or {}) do r[k] = v end
        return setmetatable({ session_storage = "redis", redis = r }, { __index = conf })
      end
      local S = "kong.plugins.kyorux-oidc.session_redis"
      local o = login._session_config(redis(), conf.session_secret)
      -- the plugin's wrapper around lua-resty-session's Redis storage
      assert.equal(S, o.storage)
      -- a verified certificate is checked against the host name when no
      -- server_name is set (nginx checks no name otherwise)
      assert.equal("r.test", o[S].server_name)
      assert.equal("redis.internal", login._session_config(redis({ server_name = "redis.internal" }),
                                                           conf.session_secret)[S].server_name)
      assert.is_nil(login._session_config(redis({ ssl_verify = false }), conf.session_secret)[S].server_name)
      -- an address is checked against the certificate's IP addresses
      assert.equal("10.0.0.5", login._session_config(redis({ host = "10.0.0.5" }), conf.session_secret)[S].server_name)
      assert.equal("[fd00::5]", login._session_config(redis({ host = "fd00::5" }), conf.session_secret)[S].server_name)
      assert.equal("r.test", o[S].host)
      assert.equal(6380, o[S].port)
      assert.equal(1000, o[S].read_timeout)

      local a = login._session_config(redis({ username = "alice", password = "p1" }), conf.session_secret)
      local b = login._session_config(redis({ username = "bob", password = "p1" }), conf.session_secret)
      local c = login._session_config(redis({ username = "alice", password = "p2" }), conf.session_secret)
      assert.not_equal(a[S].pool, b[S].pool)
      assert.not_equal(a[S].pool, c[S].pool)
      assert.not_matches("p1", a[S].pool, nil, true)
    end)
  end)

  describe("refresh timing", function()
    it("refreshes a quarter of the lifetime before expiry, at most 10 s", function()
      assert.equal(1000 + 3600 - 10, login._refresh_after({ expires_in = 3600 }, 1000))
      assert.equal(1000 + 8 - 2, login._refresh_after({ expires_in = 8 }, 1000))
      assert.equal(1000 + 2, login._refresh_after({ expires_in = 2 }, 1000))
      assert.equal(1000, login._refresh_after({ expires_in = 0 }, 1000))
      -- unknown expiry: a short default, never "forever"
      assert.equal(1000 + 300 - 10, login._refresh_after({ access_token = "opaque" }, 1000))
    end)
  end)

  describe("refreshed-session markers", function()
    local secret = string.rep("m", 32)

    it("round-trip and fail closed when tampered with, read with another secret or under another key", function()
      local sealed = assert(login._seal(secret, { at = "token", sc = "openid" }, "refreshed|a"))
      assert.not_matches("token", sealed, nil, true)
      assert.same({ at = "token", sc = "openid" }, login._unseal(secret, sealed, "refreshed|a"))
      assert.is_nil(login._unseal(string.rep("x", 32), sealed, "refreshed|a"))
      -- bound to its marker key (another instance's session)
      assert.is_nil(login._unseal(secret, sealed, "refreshed|b"))
      local tampered = sealed:sub(1, -3) .. (sealed:sub(-2, -2) == "A" and "B" or "A") .. sealed:sub(-1)
      assert.is_nil(login._unseal(secret, tampered, "refreshed|a"))
      assert.is_nil(login._unseal(secret, "short", "refreshed|a"))
    end)
  end)

  describe("login deadline", function()
    it("is fixed at login and the same for every route", function()
      local short = { session_absolute_timeout = 60 }
      local long = { session_absolute_timeout = 86400 }
      local user = { t = 1000, dl = 1060 }
      assert.equal(1060, login._login_deadline(short, user))
      assert.equal(1060, login._login_deadline(long, user))
      -- a session without one falls back to its login time
      assert.equal(1060, login._login_deadline(short, { t = 1000 }))
    end)
  end)

  describe("refresh coordination", function()
    it("follows the login and its refresh cycle, not the cookie bytes", function()
      local conf = { issuer = "https://a.test", client_id = "web" }
      local u = { lid = "l1", rt = "rt-1", ae = 100 }
      local k = login._refresh_key(conf, u)
      assert.equal(k, login._refresh_key(conf, { lid = "l1", rt = "rt-1", ae = 100, at = "x" }))
      assert.not_equal(k, login._refresh_key(conf, { lid = "l1", rt = "rt-2", ae = 100 }))
      -- next cycle with a refresh token that was not rotated
      assert.not_equal(k, login._refresh_key(conf, { lid = "l1", rt = "rt-1", ae = 400 }))
      -- another login with the same refresh token
      assert.not_equal(k, login._refresh_key(conf, { lid = "l2", rt = "rt-1", ae = 100 }))
    end)

    it("reads markers sealed with any accepted secret, and reports unreadable ones", function()
      local old, new = string.rep("o", 32), string.rep("n", 32)
      local sealed = login._seal(old, { at = "x" }, "refreshed|k")
      assert.same({ at = "x" }, login._unseal({ new, old }, sealed, "refreshed|k"))
      local data, err = login._unseal({ new }, sealed, "refreshed|k")
      assert.is_nil(data)
      assert.truthy(err)
      assert.is_nil(select(2, login._unseal({ new }, nil, "refreshed|k")))
    end)
  end)

  describe("Redis session storage", function()
    it("reports a command Redis rejected inside a pipeline", function()
      local checked = require("kong.plugins.kyorux-oidc.session_redis")._checked
      local ok, err = checked({ { false, "OOM command not allowed" }, 1 })
      assert.is_nil(ok)
      assert.matches("OOM", err)
      assert.same({ "OK", 1 }, checked({ "OK", 1 }))
      assert.equal("OK", checked("OK"))
    end)
  end)

  describe("refreshed scopes", function()
    it("never widen the session's grant", function()
      assert.equal("openid", login._narrowed_scope("openid admin", "openid profile"))
      assert.equal("openid profile", login._narrowed_scope(nil, "openid profile"))
      assert.equal("", login._narrowed_scope("admin", "openid"))
    end)
  end)
end)
