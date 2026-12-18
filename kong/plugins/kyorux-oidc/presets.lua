-- Kyorux: OpenID Connect plugin, provider presets (#214).
-- Spec: docs/specs/kyorux-oidc.md §5.1
--
-- Leave preset-controlled fields unset in the stored config so explicit
-- settings, including a false flag or the generic default, take precedence.
local null = ngx.null


local _M = {
  NAMES = { "generic", "keycloak", "okta", "auth0", "cognito", "entra", "google" },
}


-- the behavior without a preset (OpenID Connect and OAuth 2.0 standards)
local GENERIC = {
  audience_claim = "aud",
  logout_redirect_param = "post_logout_redirect_uri",
  logout_client_id_param = "client_id",
  revoke_token_types = { "refresh_token", "access_token" },
  logout_id_token_hint = true,
}

local PRESETS = {
  generic = {},
  keycloak = { groups_claim = "groups" },
  okta = { groups_claim = "groups" },
  auth0 = { introspection = false, revoke_token_types = { "refresh_token" } },
  cognito = {
    introspection = false,
    audience_claim = "client_id",
    groups_claim = "cognito:groups",
    logout_redirect_param = "logout_uri",
    revoke_token_types = { "refresh_token" },
    logout_id_token_hint = false,
  },
  entra = { introspection = false, groups_claim = "groups" },
  google = { introspection = false },
}


function _M.supports_introspection(name)
  local preset = PRESETS[name]
  return not preset or preset.introspection ~= false
end


function _M.get(conf, name)
  local v = conf[name]
  if v ~= nil and v ~= null then
    return v
  end
  local preset = PRESETS[conf.provider]
  if preset and preset[name] ~= nil then
    return preset[name]
  end
  return GENERIC[name]
end


return _M
