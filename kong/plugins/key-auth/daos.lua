local typedefs = require "kong.db.schema.typedefs"
local encryption = require "kong.kyorux.encryption"


-- Kyorux (#23): credential encryption at rest. See kong/kyorux/encryption.lua.
local ENCRYPTION_ON = encryption.enabled()
local HASH_MODE = ENCRYPTION_ON and encryption.mode() == "hash"
local AAD = "keyauth_credentials.key"


return {
  {
    ttl = true,
    primary_key = { "id" },
    name = "keyauth_credentials",
    -- Kyorux (#23): with encryption on, credentials are not addressed by key in
    -- the Admin API: upsert_by_key writes the URL value as-is, bypassing the
    -- transformation below (it would store the key in plaintext).
    endpoint_key = (not ENCRYPTION_ON) and "key" or nil,
    cache_key = { "key" },
    workspaceable = true,
    admin_api_name = "key-auths",
    admin_api_nested_name = "key-auth",
    fields = {
      { id = typedefs.uuid },
      { created_at = typedefs.auto_timestamp_s },
      { consumer = { type = "foreign", reference = "consumers", required = true, on_delete = "cascade", }, },
      -- Kyorux (#23): in "hash" mode keys are not auto-generated (only their
      -- index is stored, so a generated key could never be shown).
      { key = { type = "string", required = HASH_MODE, unique = true, auto = not HASH_MODE }, },
      { tags = typedefs.tags },
    },
    transformations = {
      {
        -- whole-entity transformation (no `input`) so it also runs for
        -- auto-generated keys, which are not part of the original input
        on_write = function(entity)
          local key = entity.key
          if type(key) ~= "string" or not encryption.enabled()
             or encryption.is_protected(key)
          then
            return {}
          end
          return { key = encryption.lookup_value(key, AAD) }
        end,
        -- "encrypt" mode: return the original key (Admin API, decK, exports)
        on_read = function(entity)
          local key = entity.key
          if not encryption.is_det(key) then
            return {}
          end
          local plaintext, err = encryption.det_decrypt(key, AAD)
          if not plaintext then
            return nil, "failed to decrypt key: " .. tostring(err)
          end
          return { key = plaintext }
        end,
      },
    },
  },
}
