-- Kyorux: kyorux-oidc schema (#182). Spec: docs/specs/kyorux-oidc.md §5
local validate_entity = require("spec.helpers").validate_plugin_config_schema
local schema = require "kong.plugins.kyorux-oidc.schema"
local presets = require "kong.plugins.kyorux-oidc.presets"


local function validate(config, extra_fields)
  return validate_entity(config, schema, extra_fields)
end


local function errmsg(err)
  return require("cjson").encode(err)
end


local BASE = {
  issuer = "https://idp.example.test/realms/a",
  audiences = { "api" },
}


local function with(extra)
  local c = {}
  for k, v in pairs(BASE) do c[k] = v end
  for k, v in pairs(extra or {}) do c[k] = v end
  return c
end


describe("Plugin: kyorux-oidc (schema)", function()
  it("accepts the minimal bearer configuration with secure defaults", function()
    local entity, err = validate(BASE)
    assert.is_nil(err)
    local c = entity.config
    assert.same({ "bearer" }, c.auth_methods)
    assert.is_true(c.ssl_verify)
    assert.is_true(c.hide_credentials)
    assert.is_true(c.pkce)
    assert.same({ "exp" }, c.required_claims)
    assert.same({ "RS256", "PS256", "ES256" }, c.allowed_algs)
    assert.equal(503, c.provider_unavailable_status)
    assert.equal("cookie", c.session_storage)
    assert.is_true(c.logout_path == nil or c.logout_path == ngx.null)
    assert.equal("generic", c.provider)
    assert.equal(60, c.jwt_cache_ttl)
    assert.equal(20, c.session_login_rate_limit)
  end)

  it("bounds jwt_cache_ttl, with 0 to disable the cache (#206)", function()
    assert.is_nil(select(2, validate(with({ jwt_cache_ttl = 0 }))))
    assert.is_nil(select(2, validate(with({ jwt_cache_ttl = 3600 }))))
    assert.truthy(select(2, validate(with({ jwt_cache_ttl = 3601 }))))
    assert.truthy(select(2, validate(with({ jwt_cache_ttl = -1 }))))
  end)

  it("validates the session login rate limit, including the opt-out", function()
    assert.is_nil(select(2, validate(with({ session_login_rate_limit = 0 }))))
    assert.truthy(select(2, validate(with({ session_login_rate_limit = -1 }))))
    assert.truthy(select(2, validate(with({ session_login_rate_limit = 1.5 }))))
  end)

  it("requires an issuer", function()
    local _, err = validate({ audiences = { "api" } })
    assert.truthy(err)
    assert.matches("required", errmsg(err))
  end)

  it("requires audiences for bearer and introspection", function()
    local _, err = validate({ issuer = BASE.issuer })
    assert.matches("audiences", errmsg(err))
    _, err = validate({ issuer = BASE.issuer, audiences = {} })
    assert.matches("audiences", errmsg(err))
  end)

  for _, alg in ipairs({ "HS256", "HS384", "HS512", "none" }) do
    it("rejects the " .. alg .. " algorithm", function()
      local _, err = validate(with({ allowed_algs = { alg } }))
      assert.truthy(err)
    end)
  end

  it("accepts every asymmetric algorithm", function()
    local _, err = validate(with({ allowed_algs = {
      "RS256", "RS384", "RS512", "PS256", "PS384", "PS512", "ES256", "ES384", "ES512", "EdDSA" } }))
    assert.is_nil(err)
  end)

  it("takes logout and revocation settings for providers that differ from the standard (#214)", function()
    local entity, err = validate(with({
      end_session_endpoint = "https://auth.example.test/logout",
      revocation_endpoint = "https://auth.example.test/oauth2/revoke",
      logout_redirect_param = "logout_uri",
      logout_client_id_param = "app_id",
      revoke_token_types = { "refresh_token" },
    }))
    assert.is_nil(err)
    assert.equal("logout_uri", entity.config.logout_redirect_param)
    assert.equal("app_id", entity.config.logout_client_id_param)
    -- unset: no schema default, so a preset or the generic default applies
    entity = assert(validate(BASE))
    assert.is_true(entity.config.logout_redirect_param == nil or entity.config.logout_redirect_param == ngx.null)
    assert.is_true(entity.config.revoke_token_types == nil or entity.config.revoke_token_types == ngx.null)

    assert.truthy(select(2, validate(with({ end_session_endpoint = "http://auth.example.test/logout" }))))
    assert.truthy(select(2, validate(with({ revocation_endpoint = "http://auth.example.test/revoke" }))))
    assert.truthy(select(2, validate(with({ logout_redirect_param = "a=b&c" }))))
    -- the redirect carries these too
    assert.truthy(select(2, validate(with({ logout_redirect_param = "client_id" }))))
    assert.truthy(select(2, validate(with({ logout_redirect_param = "id_token_hint" }))))
    assert.truthy(select(2, validate(with({ logout_client_id_param = "a=b&c" }))))
    assert.truthy(select(2, validate(with({ logout_client_id_param = "id_token_hint" }))))
    assert.truthy(select(2, validate(with({ logout_client_id_param = "post_logout_redirect_uri" }))))
    assert.truthy(select(2, validate(with({ provider = "cognito", logout_client_id_param = "logout_uri" }))))
    assert.truthy(select(2, validate(with({ revoke_token_types = { "id_token" } }))))
    assert.truthy(select(2, validate(with({ revoke_token_types = {} }))))
  end)

  describe("provider presets (#214)", function()
    local COGNITO_WEB = {
      provider = "cognito",
      issuer = "https://cognito-idp.eu-west-1.amazonaws.com/eu-west-1_abc",
      auth_methods = { "session", "authorization_code" },
      client_id = "app-client", client_secret = "s",
      redirect_uri = "https://app.example.test/callback",
      session_secret = string.rep("k", 32),
      logout_path = "/logout",
      post_logout_redirect_uri = "https://app.example.test/bye",
    }

    local function cognito_web(extra)
      local c = {}
      for k, v in pairs(COGNITO_WEB) do c[k] = v end
      for k, v in pairs(extra or {}) do c[k] = v end
      return c
    end

    it("rejects unknown presets", function()
      assert.truthy(select(2, validate(with({ provider = "unknown" }))))
    end)

    it("leaves the preset-controlled settings unset", function()
      local c = assert(validate(with({ provider = "cognito" }))).config
      for _, name in ipairs({
        "audience_claim", "groups_claim", "logout_redirect_param", "logout_client_id_param",
        "logout_id_token_hint", "revoke_token_types",
      }) do
        assert.is_true(c[name] == nil or c[name] == ngx.null, name)
      end
    end)

    for _, case in ipairs({
      { "generic",  "aud",       false,           "post_logout_redirect_uri", true,  true,  true },
      { "keycloak", "aud",       "groups",        "post_logout_redirect_uri", true,  true,  true },
      { "okta",     "aud",       "groups",        "post_logout_redirect_uri", true,  true,  true },
      { "auth0",    "aud",       false,           "post_logout_redirect_uri", true,  false, false },
      { "cognito",  "client_id", "cognito:groups", "logout_uri",               false, false, false },
      { "entra",    "aud",       "groups",        "post_logout_redirect_uri", true,  true,  false },
      { "google",   "aud",       false,           "post_logout_redirect_uri", true,  true,  false },
    }) do
      local name, audience, groups, redirect, hint, revoke_access, introspection = unpack(case)

      it("uses the defaults for " .. name, function()
        local entity, err = validate(with({ provider = name }))
        assert.is_nil(err)
        local c = entity.config
        assert.same({ "bearer" }, c.auth_methods)
        assert.is_false(c.revoke_tokens_on_logout)
        assert.equal(audience, presets.get(c, "audience_claim"))
        assert.equal(groups or nil, presets.get(c, "groups_claim"))
        assert.equal(redirect, presets.get(c, "logout_redirect_param"))
        assert.equal("client_id", presets.get(c, "logout_client_id_param"))
        assert.equal(hint, presets.get(c, "logout_id_token_hint"))
        assert.same(revoke_access and { "refresh_token", "access_token" } or { "refresh_token" },
                    presets.get(c, "revoke_token_types"))
      end)

      it("uses explicit settings with " .. name, function()
        local configured_audience = audience == "aud" and "custom_aud" or "aud"
        local entity, err = validate(with({
          provider = name,
          audience_claim = configured_audience,
          groups_claim = "custom_groups",
          logout_redirect_param = "return_to",
          logout_client_id_param = "app_id",
          logout_id_token_hint = not hint,
          revoke_token_types = { "access_token" },
        }))
        assert.is_nil(err)
        local c = entity.config
        assert.equal(configured_audience, presets.get(c, "audience_claim"))
        assert.equal("custom_groups", presets.get(c, "groups_claim"))
        assert.equal("return_to", presets.get(c, "logout_redirect_param"))
        assert.equal("app_id", presets.get(c, "logout_client_id_param"))
        assert.equal(not hint, presets.get(c, "logout_id_token_hint"))
        assert.same({ "access_token" }, presets.get(c, "revoke_token_types"))
      end)

      it((introspection and "allows" or "rejects") .. " introspection for " .. name, function()
        local _, err = validate(with({
          provider = name, auth_methods = { "bearer", "introspection" },
          client_id = "gw", client_secret = "s", introspection_endpoint = "https://idp.example.test/inspect",
        }))
        if introspection then
          assert.is_nil(err)
        else
          assert.matches("config.provider '" .. name .. "' does not support RFC 7662 introspection",
                         errmsg(err), nil, true)
        end
      end)
    end

    it("needs a sign-out URL for a cognito logout path", function()
      assert.is_nil(select(2, validate(cognito_web())))
      local _, err = validate(cognito_web({ post_logout_redirect_uri = ngx.null }))
      assert.matches("post_logout_redirect_uri", errmsg(err), nil, true)
      -- no logout path: nothing to send to /logout
      assert.is_nil(select(2, validate(cognito_web({ logout_path = ngx.null, post_logout_redirect_uri = ngx.null }))))
    end)
  end)

  it("requires https provider URLs", function()
    local _, err = validate(with({ issuer = "http://idp.example.test" }))
    assert.matches("https", errmsg(err))
    _, err = validate(with({ jwks_uri = "http://idp.example.test/jwks" }))
    assert.matches("https", errmsg(err))
  end)

  it("rejects user info in configured provider URLs", function()
    for _, field in ipairs({ "issuer", "discovery_url", "jwks_uri", "introspection_endpoint",
                             "end_session_endpoint", "revocation_endpoint" }) do
      local _, err = validate(with({ [field] = "https://user:pass@idp.test/endpoint" }))
      local message = errmsg(err)
      assert.matches("config." .. field .. " must not contain user info", message, nil, true)
      assert.not_matches("user:pass", message, nil, true)
    end
  end)

  it("allows @ in provider paths and queries", function()
    local _, err = validate(with({
      discovery_url = "https://idp.test?subject=operator@example.test",
      jwks_uri = "https://idp.test/jwks/@keyset",
    }))
    assert.is_nil(err)
  end)

  it("checks the host the HTTP client connects to (#222)", function()
    -- the authority ends at "?": the host is idp.test, not 127.0.0.1
    local _, err = validate(with({ jwks_uri = "http://idp.test?x=@127.0.0.1/jwks", ssl_verify = false }))
    assert.matches("config.jwks_uri must use https", errmsg(err), nil, true)
    _, err = validate(with({ jwks_uri = "https://idp.test?x=@evil.test", ssl_verify = false }))
    assert.is_nil(err)
    -- loopback, IPv6 literal and port still accepted
    _, err = validate(with({ issuer = "http://[::1]:9000", ssl_verify = false }))
    assert.is_nil(err)
    _, err = validate(with({ jwks_uri = "https://[2001:db8::1]:8443/jwks" }))
    assert.is_nil(err)
    _, err = validate(with({ jwks_uri = "https://IDP.Example.test./jwks" }))
    assert.is_nil(err)
    -- a trailing dot is a name sent to DNS, never loopback
    for _, dotted in ipairs({ "http://localhost.:9000", "http://127.0.0.1.:9000" }) do
      _, err = validate(with({ issuer = dotted, ssl_verify = false }))
      assert.matches("config.issuer must use https", errmsg(err), nil, true)
    end
    -- not a host the client can use
    for _, bad in ipairs({ "https://", "https:///jwks", "https://idp test/jwks", "https://idp.test:0/jwks",
                           "https://idp.test:99999/jwks", "https://idp.test:/jwks", "idp.test/jwks",
                           "https://[::1]/a]", "https://[::1]:8443?x=]" }) do
      _, err = validate(with({ jwks_uri = bad }))
      assert.truthy(err, bad)
    end
  end)

  it("rejects whitespace and control characters in provider URLs (#226)", function()
    for _, value in ipairs({ "https://idp.test/jwks x", "https://idp.test/jwks\r\nX-Evil: 1", "https://idp.test/\tjwks" }) do
      local _, err = validate(with({ jwks_uri = value }))
      assert.truthy(err, value)
    end
  end)

  it("rejects fragments in provider URLs (#222)", function()
    for _, value in ipairs({ "https://idp.test#@evil.test/", "https://idp.test/jwks#keys" }) do
      local _, err = validate(with({ jwks_uri = value }))
      assert.matches("config.jwks_uri must not contain a fragment", errmsg(err), nil, true)
    end
  end)

  it("accepts http on loopback only with ssl_verify off", function()
    local _, err = validate(with({ issuer = "http://127.0.0.1:9000", ssl_verify = false }))
    assert.is_nil(err)
    _, err = validate(with({ issuer = "http://localhost:9000", ssl_verify = false }))
    assert.is_nil(err)
    _, err = validate(with({ issuer = "http://127.0.0.1:9000" }))
    assert.truthy(err)
    _, err = validate(with({ issuer = "http://10.0.0.1:9000", ssl_verify = false }))
    assert.truthy(err)
  end)

  it("never treats a host name that starts with 127. as loopback", function()
    for _, host in ipairs({ "127.attacker.example", "127.0.0.1.attacker.example", "127.0.0.256", "0127.0.0.1" }) do
      local _, err = validate(with({ issuer = "http://" .. host .. ":9000", ssl_verify = false }))
      assert.truthy(err, host)
    end
  end)

  describe("upstream header destinations", function()
    it("keeps Authorization for forward_access_token only, and Cookie for the session", function()
      local _, err = validate(with({ forward_access_token = "Authorization" }))
      assert.is_nil(err)
      _, err = validate(with({ forward_id_token = "Authorization" }))
      assert.matches("forward_id_token", errmsg(err))
      _, err = validate(with({ upstream_headers = { { header = "authorization", claim = "sub" } } }))
      assert.matches("upstream_headers", errmsg(err))
      _, err = validate(with({ forward_access_token = "Cookie" }))
      assert.matches("forward_access_token", errmsg(err))
    end)

    it("never lets a destination replace the identity headers", function()
      for _, h in ipairs({ "X-Consumer-ID", "x-consumer-custom-id", "X-Consumer-Username",
                           "X-Credential-Identifier", "X-Anonymous-Consumer", "X-Consumer-Groups",
                           "X-Authenticated-Groups", "X_Consumer-ID", "x-Consumer_Custom_Id",
                           "X_Consumer_Username", "X-Credential_Identifier", "x_Anonymous-Consumer",
                           "X_Consumer_Groups", "x-Authenticated_Groups" }) do
        local _, err = validate(with({ upstream_headers = { { header = h, claim = "preferred_username" } } }))
        assert.matches("upstream_headers", errmsg(err), nil, true)
        _, err = validate(with({ forward_access_token = h }))
        assert.matches("forward_access_token", errmsg(err), nil, true)
        _, err = validate(with({ forward_id_token = h }))
        assert.matches("forward_id_token", errmsg(err), nil, true)
      end
      local _, err = validate(with({ upstream_headers = { { header = "X-Consumer", claim = "sub" } } }))
      assert.is_nil(err)
    end)

    it("never lets a destination be a header the proxy sets itself (#225)", function()
      for _, h in ipairs({ "X-Forwarded-Host", "x-forwarded-for", "X-Forwarded-Proto", "X-Forwarded-Port",
                           "X-Forwarded-Path", "X-Forwarded-Prefix", "X-Real-IP", "Via", "TE", "Upgrade",
                           "Connection", "X-Kong-Request-Id", "Host", "Proxy", "Proxy-Connection",
                           "Content-Length", "Transfer-Encoding", "Keep-Alive", "Expect",
                           "X_Forwarded-Host", "Content_Length" }) do
        local _, err = validate(with({ upstream_headers = { { header = h, claim = "sub" } } }))
        assert.matches("config.upstream_headers cannot be", errmsg(err), nil, true)
        _, err = validate(with({ forward_id_token = h }))
        assert.matches("config.forward_id_token cannot be", errmsg(err), nil, true)
      end
      -- other X-Forwarded-* names are not set by the proxy: accepted
      local _, err = validate(with({ upstream_headers = { { header = "X-Forwarded-Server", claim = "sub" } } }))
      assert.is_nil(err)
    end)

    it("rejects two destinations with the same header", function()
      local _, err = validate(with({ forward_access_token = "X-Token", forward_id_token = "x-token" }))
      assert.matches("already set", errmsg(err))
      _, err = validate(with({ upstream_headers = { { header = "X-User", claim = "sub" },
                                                   { header = "X-User", claim = "email" } } }))
      assert.matches("already set", errmsg(err))
      _, err = validate(with({ forward_access_token = "X-Token", forward_id_token = "x_ToKeN" }))
      assert.matches("already set", errmsg(err))
      _, err = validate(with({ forward_id_token = "X_ID-Token",
                               upstream_headers = { { header = "x-id_token", claim = "sub" } } }))
      assert.matches("already set", errmsg(err))
      _, err = validate(with({ upstream_headers = { { header = "X_User", claim = "sub" } } }))
      assert.is_nil(err)
    end)
  end)

  it("accepts only proxies the HTTP client can use, without user info or query", function()
    for _, field in ipairs({ "http_proxy", "https_proxy" }) do
      local _, err = validate(with({ [field] = "http://proxy.test:3128" }))
      assert.is_nil(err)
      for _, bad in ipairs({ "https://proxy.test:3129", "http://user:pw@proxy.test:3128",
                             "http://proxy.test:3128/?token=x", "http://proxy.test:3128?token=x",
                             "http://proxy.test:3128#x" }) do
        _, err = validate(with({ [field] = bad }))
        assert.matches(field, errmsg(err), nil, true)
      end
    end
  end)

  it("takes only callback and logout paths that read the same after nginx normalizes them", function()
    local function code(extra)
      local c = { auth_methods = { "session", "authorization_code" }, client_id = "web", client_secret = "s",
                  session_secret = string.rep("s", 32), redirect_uri = "https://app.test/callback" }
      for k, v in pairs(extra or {}) do c[k] = v end
      return with(c)
    end
    local _, err = validate(code())
    assert.is_nil(err)
    _, err = validate(code({ logout_path = "/logout" }))
    assert.is_nil(err)
    for _, path in ipairs({ "/call%62ack", "/callback;v=1", "/a//callback", "/a/./callback", "/a/../callback" }) do
      _, err = validate(code({ redirect_uri = "https://app.test" .. path }))
      assert.matches("redirect_uri", errmsg(err), nil, true)
    end
  end)

  it("requires client credentials for introspection", function()
    local _, err = validate(with({ auth_methods = { "introspection" } }))
    assert.matches("client_id", errmsg(err))
    _, err = validate(with({ auth_methods = { "introspection" }, client_id = "gw" }))
    assert.matches("client_secret", errmsg(err))
    _, err = validate(with({ auth_methods = { "introspection" }, client_id = "gw", client_secret = "s" }))
    assert.is_nil(err)
  end)

  it("requires pkce for public clients", function()
    local _, err = validate(with({ client_id = "spa", client_auth_method = "none", pkce = false }))
    assert.matches("pkce", errmsg(err))
  end)

  it("requires introspection for introspect_jwts", function()
    local _, err = validate(with({ introspect_jwts = true }))
    assert.matches("introspect_jwts", errmsg(err))
  end)

  describe("authorization_code", function()
    local LOGIN = {
      issuer = BASE.issuer,
      auth_methods = { "session", "authorization_code" },
      client_id = "web",
      client_secret = "secret",
      redirect_uri = "https://app.example.test/callback",
      session_secret = string.rep("s", 32),
    }

    local function login(extra)
      local c = {}
      for k, v in pairs(LOGIN) do c[k] = v end
      for k, v in pairs(extra or {}) do c[k] = v end
      return c
    end

    it("accepts a complete configuration without audiences", function()
      local _, err = validate(login())
      assert.is_nil(err)
    end)

    it("requires session", function()
      local _, err = validate(login({ auth_methods = { "authorization_code" } }))
      assert.matches("session", errmsg(err))
    end)

    it("requires redirect_uri as an absolute URL", function()
      local _, err = validate(login({ redirect_uri = ngx.null }))
      assert.matches("redirect_uri", errmsg(err))
      _, err = validate(login({ redirect_uri = "/callback" }))
      assert.matches("redirect_uri", errmsg(err))
      _, err = validate(login({ redirect_uri = "https://app.example.test" }))
      assert.matches("path", errmsg(err))
      _, err = validate(login({ redirect_uri = "https://app.example.test/" }))
      assert.matches("path", errmsg(err))
    end)

    it("requires a session secret of at least 32 bytes", function()
      local _, err = validate(login({ session_secret = ngx.null }))
      assert.matches("session_secret", errmsg(err))
      _, err = validate(login({ session_secret = "short" }))
      assert.matches("32 bytes", errmsg(err))
    end)

    it("verifies ID tokens with any allowed asymmetric algorithm", function()
      local _, err = validate(login({ allowed_algs = { "ES256", "PS256", "EdDSA" } }))
      assert.is_nil(err)
    end)

    it("applies every rule when a secret is a vault reference (#225)", function()
      local vault = "{vault://env/oidc-secret}"
      -- a complete configuration with both secrets in a vault is accepted
      local _, err = validate(login({ client_secret = vault, session_secret = vault }))
      assert.is_nil(err)
      -- and the rules still apply: plain http provider, public client without
      -- pkce, redirect_uri at the root, missing openid
      _, err = validate(login({ session_secret = vault, issuer = "http://idp.example.test" }))
      assert.matches("config.issuer must use https", errmsg(err), nil, true)
      _, err = validate(login({ client_secret = vault, client_auth_method = "none", pkce = false }))
      assert.matches("requires config.pkce", errmsg(err), nil, true)
      _, err = validate(login({ session_secret = vault, redirect_uri = "https://app.example.test/" }))
      assert.matches("must have a path other than", errmsg(err), nil, true)
      _, err = validate(login({ client_secret = vault, scopes = { "profile" } }))
      assert.matches("openid", errmsg(err), nil, true)
      -- bearer and introspection still need audiences
      _, err = validate(login({ client_secret = vault, auth_methods = { "bearer", "introspection" } }))
      assert.matches("config.audiences must list", errmsg(err), nil, true)
      -- the secret rules themselves still apply to literal values
      _, err = validate(login({ client_secret = vault, session_secret = "short" }))
      assert.matches("session_secret must be at least 32 bytes", errmsg(err), nil, true)
      _, err = validate(login({ session_secret = vault, client_secret = ngx.null }))
      assert.matches("client_secret is required", errmsg(err), nil, true)
    end)

    describe("at runtime (#225)", function()
      local handler = require "kong.plugins.kyorux-oidc.handler"

      -- the configuration as the plugin receives it: absent fields are nil
      local function runtime(config)
        local entity, err = validate(config)
        assert.is_nil(err)
        local c = {}
        for k, v in pairs(entity.config) do
          if v ~= ngx.null then
            c[k] = v
          end
        end
        return c
      end

      it("runs every configuration the schema accepts", function()
        local vault = "{vault://env/oidc-secret}"
        for _, config in ipairs({
          BASE,
          with({ auth_methods = { "bearer", "introspection" }, client_id = "gw", client_secret = "s" }),
          with({ upstream_headers = { { header = "X-User", claim = "preferred_username" } } }),
          login(),
          login({ client_secret = vault, session_secret = vault }),
          login({ client_auth_method = "none", client_secret = ngx.null }),
        }) do
          assert.is_nil(handler._config_error(runtime(config)), errmsg(config))
          -- with the nulls the schema keeps as well
          local entity = validate(config)
          assert.is_nil(handler._config_error(entity.config), errmsg(config))
        end
      end)

      it("never keeps a verdict on fallback secrets Kong resolves in place", function()
        -- a vault fallback that failed to resolve ("") and later did, and the
        -- other way round, on the same configuration object
        local c = runtime(login({ session_secret_fallbacks = { "{vault://env/old-secret}" } }))
        c.session_secret_fallbacks[1] = ""
        assert.is_nil(handler._config_error(c))
        c.session_secret_fallbacks[1] = string.rep("f", 32)
        assert.is_nil(handler._config_error(c))
        local d = runtime(login({ session_secret_fallbacks = { "{vault://env/old-secret}" } }))
        d.session_secret_fallbacks[1] = string.rep("f", 32)
        assert.is_nil(handler._config_error(d))
        d.session_secret_fallbacks[1] = ""
        assert.is_nil(handler._config_error(d))
      end)

      it("refuses a stored configuration that breaks a rule", function()
        -- stored while a vault reference turned the rules off
        local c = runtime(login({ client_secret = "{vault://env/oidc-secret}" }))
        c.scopes = { "profile" }
        assert.matches("openid", handler._config_error(c), nil, true)
        -- once per configuration object
        assert.matches("openid", handler._config_error(c), nil, true)

        c = runtime(login())
        c.redirect_uri = "https://app.example.test/"
        assert.matches("other than /", handler._config_error(c), nil, true)

        c = runtime(login())
        c.client_auth_method, c.pkce = "none", false
        assert.matches("pkce", handler._config_error(c), nil, true)

        c = runtime(BASE)
        c.upstream_headers = { { header = "X-Consumer-ID", claim = "sub" } }
        assert.truthy(handler._config_error(c))

        c = runtime(BASE)
        c.audiences = nil
        assert.matches("audiences", handler._config_error(c), nil, true)
      end)
    end)

    it("requires fallback secrets of at least 32 bytes, vault references aside", function()
      local _, err = validate(login({ session_secret_fallbacks = { "short" } }))
      assert.matches("session_secret_fallbacks", errmsg(err))
      _, err = validate(login({ session_secret_fallbacks = { string.rep("f", 32), "{vault://env/old-secret}" } }))
      assert.is_nil(err)
      -- Kong's own test for a reference: "{vault://" first, "}" last
      _, err = validate(login({ session_secret_fallbacks = { "{vault://}" } }))
      assert.is_nil(err)
      _, err = validate(login({ session_secret_fallbacks = { "{vault://x" } }))
      assert.matches("session_secret_fallbacks", errmsg(err))
    end)

    it("needs an HTTP protocol", function()
      local _, err = validate(login(), { protocols = { "grpc", "grpcs" } })
      assert.matches("protocol", errmsg(err))
      _, err = validate(login(), { protocols = { "https" } })
      assert.is_nil(err)
      -- the default protocols include http and https
      _, err = validate(login())
      assert.is_nil(err)
    end)

    it("requires the openid scope", function()
      local _, err = validate(login({ scopes = { "profile" } }))
      assert.matches("openid", errmsg(err))
    end)

    it("keeps the logout path apart from the callback", function()
      local _, err = validate(login({ logout_path = "/callback" }))
      assert.matches("logout_path", errmsg(err))
    end)

    -- Kyorux: #203
    it("takes only exact origins in logout_allowed_origins", function()
      for _, bad in ipairs({ "app.example.test", "https://app.example.test/", "https://App.example.test",
                             "https://app.example.test:443", "http://app.example.test:80", "null",
                             "ftp://app.example.test", "https://app.example.test:x",
                             "https://app.example.test:0", "https://app.example.test:65536",
                             "https://app.example.test:99999999999", "https://app.example.test:",
                             "https://app.example.test.", "https://[::1", "https://user@app.example.test",
                             "https://a.test, https://b.test" }) do
        local _, err = validate(login({ logout_allowed_origins = { bad } }))
        assert.truthy(err, bad)
      end
      local _, err = validate(login({ logout_allowed_origins = { "https://app.example.test",
                                                                "http://127.0.0.1:8080",
                                                                "https://[::1]:8443",
                                                                "https://app.example.test:65535" } }))
      assert.is_nil(err)
    end)

    it("requires a Redis host for redis storage", function()
      local _, err = validate(login({ session_storage = "redis" }))
      assert.matches("redis", errmsg(err))
      _, err = validate(login({ session_storage = "redis", redis = { host = "redis.test" } }))
      assert.is_nil(err)
    end)
  end)

  it("limits provider_unavailable_status to 5xx", function()
    local _, err = validate(with({ provider_unavailable_status = 401 }))
    assert.truthy(err)
    _, err = validate(with({ provider_unavailable_status = 500 }))
    assert.is_nil(err)
  end)
end)
