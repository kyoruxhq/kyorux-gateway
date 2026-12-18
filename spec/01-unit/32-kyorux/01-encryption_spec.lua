-- Kyorux: credential encryption at rest (#23), unit tests

local encryption = require "kong.kyorux.encryption"


-- 32 fixed bytes, base64 (test only)
local KEY_A = ngx.encode_base64(string.rep("A", 32))
local KEY_B = ngx.encode_base64(string.rep("B", 32))


local function init(key, extra)
  encryption._reset()
  local conf = { kyorux_credential_encryption = true, kyorux_credential_encryption_key = key }
  for k, v in pairs(extra or {}) do conf[k] = v end
  return encryption.init(conf)
end


describe("kyorux encryption", function()
  after_each(function()
    encryption._reset()
  end)

  describe("init", function()
    it("is disabled by default", function()
      encryption._reset()
      assert.truthy(encryption.init({}))
      assert.is_false(encryption.enabled())
      assert.equal("abc", encryption.lookup_value("abc"))
    end)

    it("requires a key when enabled", function()
      local ok, err = init(nil)
      assert.is_nil(ok)
      assert.matches("kyorux_credential_encryption_key is required", err, nil, true)
    end)

    it("rejects keys that are not 32 bytes", function()
      local ok, err = init(ngx.encode_base64("short"))
      assert.is_nil(ok)
      assert.matches("exactly 32 random bytes", err, nil, true)

      ok, err = init("not base64 !!!")
      assert.is_nil(ok)
      assert.matches("exactly 32 random bytes", err, nil, true)
    end)

    it("computes a stable key id", function()
      assert.truthy(init(KEY_A))
      local kid = encryption.kid()
      assert.equal(8, #kid)
      assert.truthy(init(KEY_A))
      assert.equal(kid, encryption.kid())
      assert.truthy(init(KEY_B))
      assert.not_equal(kid, encryption.kid())
    end)

    it("key id is not a plain hash of the master key", function()
      assert.truthy(init(KEY_A))
      local digest = require "resty.openssl.digest"
      local to_hex = require("resty.string").to_hex
      local d = assert(digest.new("sha256"))
      local sha_prefix = to_hex(assert(d:final(ngx.decode_base64(KEY_A)))):sub(1, 8)
      assert.not_equal(sha_prefix, encryption.kid())
    end)

    it("lazy init waits for the configuration instead of staying disabled", function()
      encryption._reset()
      local saved = _G.kong
      _G.kong = nil
      assert.is_false(encryption.enabled())          -- no configuration yet
      _G.kong = { configuration = {
        kyorux_credential_encryption = true,
        kyorux_credential_encryption_key = KEY_A,
      } }
      local ok, enabled = pcall(encryption.enabled)
      _G.kong = saved
      assert.is_true(ok)
      assert.is_true(enabled)                         -- picked up later
    end)

    it("legacy lookup is on by default and can be disabled", function()
      assert.truthy(init(KEY_A))
      assert.is_true(encryption.legacy_lookup())
      assert.truthy(init(KEY_A, { kyorux_credential_encryption_legacy_lookup = false }))
      assert.is_false(encryption.legacy_lookup())
    end)
  end)

  describe("blind_index", function()
    it("is deterministic and prefixed", function()
      assert.truthy(init(KEY_A))
      local a = assert(encryption.blind_index("my-secret-key"))
      local b = assert(encryption.blind_index("my-secret-key"))
      assert.equal(a, b)
      assert.truthy(encryption.is_index(a))
      assert.matches("^%$kyorux%-bi%$v1%$" .. encryption.kid() .. "%$%x+$", a)
      assert.falsy(a:find("my-secret-key", 1, true))
    end)

    it("differs between values and between keys", function()
      assert.truthy(init(KEY_A))
      local a1 = encryption.blind_index("one")
      local a2 = encryption.blind_index("two")
      assert.not_equal(a1, a2)

      assert.truthy(init(KEY_B))
      assert.not_equal(a1, encryption.blind_index("one"))
    end)

    it("never passes an existing index through (an index is not a valid key)", function()
      assert.truthy(init(KEY_A, { kyorux_credential_encryption_mode = "hash" }))
      local idx = encryption.blind_index("my-secret-key")
      -- presenting the stored index as the key must NOT match it
      assert.not_equal(idx, encryption.blind_index(idx))
      assert.not_equal(idx, encryption.lookup_value(idx))
    end)

    it("errors when disabled", function()
      encryption._reset()
      assert.truthy(encryption.init({}))
      local idx, err = encryption.blind_index("x")
      assert.is_nil(idx)
      assert.matches("disabled", err)
    end)
  end)

  describe("modes", function()
    it("defaults to encrypt", function()
      assert.truthy(init(KEY_A))
      assert.equal("encrypt", encryption.mode())
    end)

    it("accepts hash and rejects unknown modes", function()
      assert.truthy(init(KEY_A, { kyorux_credential_encryption_mode = "hash" }))
      assert.equal("hash", encryption.mode())
      local ok, err = init(KEY_A, { kyorux_credential_encryption_mode = "plaintext" })
      assert.is_nil(ok)
      assert.matches("mode", err)
    end)

    it("lookup_value is deterministic in both modes and never a passthrough", function()
      for _, mode in ipairs({ "encrypt", "hash" }) do
        assert.truthy(init(KEY_A, { kyorux_credential_encryption_mode = mode }))
        local v = encryption.lookup_value("k1", "aad")
        assert.equal(v, encryption.lookup_value("k1", "aad"))
        assert.truthy(encryption.is_protected(v))
        assert.not_equal(v, encryption.lookup_value(v, "aad"))
      end
    end)

    it("cache_value matches what the DAO returns on read", function()
      assert.truthy(init(KEY_A, { kyorux_credential_encryption_mode = "encrypt" }))
      assert.equal("k1", encryption.cache_value("k1"))          -- plaintext after on_read
      assert.truthy(init(KEY_A, { kyorux_credential_encryption_mode = "hash" }))
      assert.equal(encryption.blind_index("k1"), encryption.cache_value("k1"))
    end)
  end)

  describe("deterministic encryption (AES-256-SIV)", function()
    it("is deterministic, prefixed and hides the value", function()
      assert.truthy(init(KEY_A))
      local a = assert(encryption.det_encrypt("my-api-key", "keyauth"))
      assert.equal(a, encryption.det_encrypt("my-api-key", "keyauth"))
      assert.not_equal(a, encryption.det_encrypt("other-key", "keyauth"))
      assert.truthy(encryption.is_det(a))
      assert.equal("$kyorux-det$v1$", a:sub(1, 15))
      assert.falsy(a:find("my-api-key", 1, true))
    end)

    it("round-trips", function()
      assert.truthy(init(KEY_A))
      local a = assert(encryption.det_encrypt("my-api-key", "keyauth"))
      assert.equal("my-api-key", assert(encryption.det_decrypt(a, "keyauth")))
    end)

    it("is bound to its context (AAD)", function()
      assert.truthy(init(KEY_A))
      local a = assert(encryption.det_encrypt("my-api-key", "keyauth"))
      assert.not_equal(a, encryption.det_encrypt("my-api-key", "other"))
      local pt, err = encryption.det_decrypt(a, "other")
      assert.is_nil(pt)
      assert.matches("decryption failed", err)
    end)

    it("detects tampering and wrong keys", function()
      assert.truthy(init(KEY_A))
      local a = assert(encryption.det_encrypt("my-api-key", "keyauth"))
      local last = a:sub(-2, -2)
      local tampered = a:sub(1, -3) .. (last == "A" and "B" or "A") .. a:sub(-1)
      assert.is_nil((encryption.det_decrypt(tampered, "keyauth")))

      assert.truthy(init(KEY_B))
      local pt, err = encryption.det_decrypt(a, "keyauth")
      assert.is_nil(pt)
      assert.matches("different key", err)
    end)

    it("never passes existing ciphertext through", function()
      assert.truthy(init(KEY_A))
      local a = assert(encryption.det_encrypt("my-api-key", "keyauth"))
      assert.not_equal(a, encryption.det_encrypt(a, "keyauth"))
    end)

    it("returns non-deterministic values unchanged on decrypt", function()
      assert.truthy(init(KEY_A))
      assert.equal("legacy-plain", encryption.det_decrypt("legacy-plain", "keyauth"))
    end)
  end)

  describe("encrypt / decrypt", function()
    it("round-trips and uses a random IV", function()
      assert.truthy(init(KEY_A))
      local c1 = assert(encryption.encrypt("s3cr3t", "jwt_secrets:1"))
      local c2 = assert(encryption.encrypt("s3cr3t", "jwt_secrets:1"))
      assert.truthy(encryption.is_encrypted(c1))
      assert.equal("$kyorux-enc$v1$", c1:sub(1, 15))
      assert.not_equal(c1, c2)
      assert.falsy(c1:find("s3cr3t", 1, true))
      assert.equal("s3cr3t", assert(encryption.decrypt(c1, "jwt_secrets:1")))
      assert.equal("s3cr3t", assert(encryption.decrypt(c2, "jwt_secrets:1")))
    end)

    it("fails with a different AAD", function()
      assert.truthy(init(KEY_A))
      local c = assert(encryption.encrypt("s3cr3t", "jwt_secrets:1"))
      local pt, err = encryption.decrypt(c, "jwt_secrets:2")
      assert.is_nil(pt)
      assert.matches("decryption failed", err)
    end)

    it("detects tampering", function()
      assert.truthy(init(KEY_A))
      local c = assert(encryption.encrypt("s3cr3t"))
      local last = c:sub(-2, -2)
      local tampered = c:sub(1, -3) .. (last == "A" and "B" or "A") .. c:sub(-1)
      local pt, err = encryption.decrypt(tampered)
      assert.is_nil(pt)
      assert.truthy(err)
    end)

    it("refuses values encrypted with another key", function()
      assert.truthy(init(KEY_A))
      local c = assert(encryption.encrypt("s3cr3t"))
      assert.truthy(init(KEY_B))
      local pt, err = encryption.decrypt(c)
      assert.is_nil(pt)
      assert.matches("different key", err)
    end)

    it("returns plaintext values unchanged (compatibility)", function()
      assert.truthy(init(KEY_A))
      assert.equal("legacy-plain", encryption.decrypt("legacy-plain"))
    end)

    it("does not decrypt when disabled", function()
      assert.truthy(init(KEY_A))
      local c = assert(encryption.encrypt("s3cr3t"))
      encryption._reset()
      assert.truthy(encryption.init({}))
      local pt, err = encryption.decrypt(c)
      assert.is_nil(pt)
      assert.matches("disabled", err)
    end)
  end)
end)
