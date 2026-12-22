-- Kyorux: read-only Admin API response redaction.
require "spec.helpers"

local constants = require "kong.constants"
local redact = require "kong.kyorux.redact"


-- These fields contain identifiers, names, flags, limits or protocol options.
-- Use plugin-qualified paths so unrelated fields with the same name are checked.
local NON_SECRET_FIELDS = {
  ["acl.config.always_use_authenticated_groups"] = true,
  ["acme.config.account_key"] = true, -- record of key references
  ["acme.config.account_key.key_id"] = true,
  ["acme.config.account_key.key_set"] = true,
  ["acme.config.rsa_key_size"] = true,
  ["acme.config.storage_config.vault.auth_method"] = true,
  ["acme.config.storage_config.vault.auth_path"] = true,
  ["acme.config.storage_config.vault.auth_role"] = true,
  -- Authentication records contain individually marked credential fields.
  ["ai-proxy.config.auth"] = true,
  ["ai-request-transformer.config.llm.auth"] = true,
  ["ai-response-transformer.config.llm.auth"] = true,
  ["ai-proxy.config.model.options.max_tokens"] = true,
  ["ai-request-transformer.config.llm.model.options.max_tokens"] = true,
  ["ai-response-transformer.config.llm.model.options.max_tokens"] = true,
  ["basic-auth.config.hide_credentials"] = true,
  ["cors.config.credentials"] = true,
  ["cors.config.private_network"] = true,
  ["hmac-auth.config.hide_credentials"] = true,
  ["jwt.config.key_claim_name"] = true,
  ["jwt.config.secret_is_base64"] = true,
  ["key-auth.config.hide_credentials"] = true,
  ["key-auth.config.key_names"] = true,
  ["key-auth.config.key_in_header"] = true,
  ["key-auth.config.key_in_query"] = true,
  ["key-auth.config.key_in_body"] = true,
  ["kyorux-oidc.config.client_auth_method"] = true,
  ["kyorux-oidc.config.auth_methods"] = true,
  ["kyorux-oidc.config.token_types"] = true,
  ["kyorux-oidc.config.max_token_size"] = true,
  ["kyorux-oidc.config.forward_access_token"] = true, -- header name
  ["kyorux-oidc.config.forward_id_token"] = true, -- header name
  ["kyorux-oidc.config.hide_credentials"] = true,
  ["kyorux-oidc.config.refresh_tokens"] = true,
  ["kyorux-oidc.config.revoke_tokens_on_logout"] = true,
  ["kyorux-oidc.config.revoke_token_types"] = true,
  ["kyorux-oidc.config.logout_id_token_hint"] = true,
  ["kyorux-oidc.config.unauth_redirect_methods"] = true,
  ["ldap-auth.config.hide_credentials"] = true,
  ["oauth2.config.token_expiration"] = true,
  ["oauth2.config.enable_authorization_code"] = true,
  ["oauth2.config.enable_client_credentials"] = true,
  ["oauth2.config.enable_password_grant"] = true,
  ["oauth2.config.hide_credentials"] = true,
  ["oauth2.config.global_credentials"] = true,
  ["oauth2.config.auth_header_name"] = true,
  ["oauth2.config.refresh_token_ttl"] = true,
  ["oauth2.config.reuse_refresh_token"] = true,
  ["proxy-cache.config.respect_authorization"] = true, -- boolean caching policy
  ["proxy-cache.config.response_headers.X-Cache-Key"] = true, -- boolean header toggle
  ["zipkin.config.include_credential"] = true,
}


local SECRET_NAME_PARTS = { "password", "secret", "token", "auth", "key", "credential", "private" }


local function looks_secret(name)
  for _, part in ipairs(SECRET_NAME_PARTS) do
    if name:lower():find(part, 1, true) then
      return true
    end
  end
  return false
end


local function check_schema(schema, path, seen, failures)
  for _, fields in ipairs({ schema.fields or {}, schema.shorthand_fields or {} }) do
    for _, field in ipairs(fields) do
      local name, definition = next(field)
      local field_path = path .. "." .. name
      if definition.encrypted or looks_secret(name) then
        if NON_SECRET_FIELDS[field_path] then
          seen[field_path] = true
        else
          local value = redact.redact_value({ [name] = "fixture-value" })
          if value[name] ~= redact.REDACTED then
            failures[#failures + 1] = field_path
          end
        end
      end
      check_schema(definition, field_path, seen, failures)
    end
  end
  if schema.elements then
    check_schema(schema.elements, path .. "[]", seen, failures)
  end
  if schema.values then
    check_schema(schema.values, path .. "{}", seen, failures)
  end
end


describe("Kyorux Admin API redaction", function()
  local original_db

  before_each(function()
    original_db = kong.db
    kong.db = { daos = {} }
    redact._reset()
  end)

  after_each(function()
    kong.db = original_db
    redact._reset()
  end)

  it("redacts credential-like fields in every bundled plugin schema", function()
    local seen, failures = {}, {}
    for name in pairs(constants.BUNDLED_PLUGINS) do
      -- Check each plugin on its own so another schema cannot supply its markers.
      local schema = require("kong.plugins." .. name .. ".schema")
      kong.db.daos.plugins = { schema = { subschemas = { [name] = schema } } }
      redact._reset()
      check_schema(schema, name, seen, failures)
    end
    table.sort(failures)
    assert.same({}, failures, "unredacted fields: " .. table.concat(failures, ", "))
    assert.same(NON_SECRET_FIELDS, seen)
  end)

  it("follows replacement paths in nested records and preserves ordinary shorthands", function()
    kong.db.daos.fixture = { schema = {
      fields = {
        { nested = { type = "record", fields = {
          { credential = { type = "string", encrypted = true } },
          { hostname = { type = "string" } },
        }, shorthand_fields = {
          { old_value = { deprecation = { replaced_with = { { path = { "credential" } } } } } },
          { old_host = { deprecation = { replaced_with = { { path = { "hostname" } } } } } },
        } } },
      },
      shorthand_fields = {
        { previous_value = { deprecation = { replaced_with = { { path = { "nested", "credential" } } } } } },
      },
    } }

    assert.same({
      nested = { credential = "<redacted>", hostname = "fixture.test",
                 old_value = "<redacted>", old_host = "fixture.test" },
      previous_value = "<redacted>",
    }, redact.redact_value({
      nested = { credential = "fixture-value", hostname = "fixture.test",
                 old_value = "fixture-value", old_host = "fixture.test" },
      previous_value = "fixture-value",
    }))
  end)

  it("redacts marked fields and shorthands within array and map records", function()
    local record = {
      type = "record",
      fields = { { sensitive = { type = "string", encrypted = true } } },
      shorthand_fields = {
        { legacy = { deprecation = { replaced_with = { { path = { "sensitive" } } } } } },
      },
    }
    kong.db.daos.fixture = { schema = { fields = {
      { array = { type = "array", elements = record } },
      { map = { type = "map", values = record } },
      { nested_values = { type = "map", values = { type = "array",
          elements = { type = "string", encrypted = true } } } },
    } } }

    local value = { array = { { sensitive = "fixture-value", legacy = ngx.null } },
                    map = { entry = { sensitive = ngx.null, legacy = "fixture-value" } },
                    nested_values = { entry = { "fixture-value" } } }
    assert.same({ array = { { sensitive = "<redacted>", legacy = ngx.null } },
                  map = { entry = { sensitive = ngx.null, legacy = "<redacted>" } },
                  nested_values = "<redacted>" },
                redact.redact_value(value))
  end)
end)
