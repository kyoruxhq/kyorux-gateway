-- Kyorux: credential encryption at rest.
--
-- Phase 1 (#23): local key provider. The master key never touches the
-- database: it comes from `kyorux_credential_encryption_key` (base64, 32
-- bytes). Independent sub-keys are derived from it with HKDF-SHA256.
--
-- Modes for secrets that are looked up by value (e.g. key-auth keys),
-- `kyorux_credential_encryption_mode`:
--   encrypt (default): deterministic AES-256-SIV. Same value -> same
--     ciphertext, so lookups stay O(1); reversible with the master key, so the
--     Admin API can return the original value (decK compatible).
--   hash: HMAC-SHA256 blind index. Not reversible even with the master key
--     (maximum protection), but values can never be shown again and tools
--     that diff by value (decK) see every credential as changed.
--
-- Stored formats (versioned, self-describing):
--   deterministic : $kyorux-det$v1$<kid>$<b64 tag||ciphertext>
--   blind index   : $kyorux-bi$v1$<kid>$<hex hmac>
--   ciphertext    : $kyorux-enc$v1$<kid>$<b64 iv>$<b64 tag>$<b64 ciphertext>
--                   (randomized AES-256-GCM, for secrets never looked up)
--
-- <kid> identifies the master key (8 hex chars derived with HKDF), to
-- support rotation in a later phase.

local kdf     = require "resty.openssl.kdf"
local hmac    = require "resty.openssl.hmac"
local cipher  = require "resty.openssl.cipher"
local rand    = require "resty.openssl.rand"
local to_hex  = require("resty.string").to_hex


local type          = type
local fmt           = string.format
local sub           = string.sub
local find          = string.find
local encode_base64 = ngx.encode_base64
local decode_base64 = ngx.decode_base64


local DET_PREFIX     = "$kyorux-det$v1$"
local INDEX_PREFIX   = "$kyorux-bi$v1$"
local ENC_PREFIX     = "$kyorux-enc$v1$"
local HKDF_SALT      = "kyorux-credential-encryption"
local INFO_ENC       = "kyorux-credential-enc-v1"
local INFO_MAC       = "kyorux-credential-mac-v1"
local INFO_KID       = "kyorux-credential-kid-v1"
local INFO_DET       = "kyorux-credential-det-v1"
local CIPHER         = "aes-256-gcm"
local DET_CIPHER     = "aes-256-siv"
local DET_KEY_LEN    = 64  -- AES-256-SIV uses two 256-bit keys
local IV_LEN         = 12
local TAG_LEN        = 16
local KEY_LEN        = 32


local _M = {
  DET_PREFIX   = DET_PREFIX,
  INDEX_PREFIX = INDEX_PREFIX,
  ENC_PREFIX   = ENC_PREFIX,
}


-- module state
local state = {
  initialized   = false,
  enabled       = false,
  legacy_lookup = true,
  mode          = "encrypt",
  kid           = nil,
  enc_key       = nil,
  mac_key       = nil,
  det_key       = nil,
}


local function derive(master, info, len)
  return kdf.derive({
    type      = kdf.HKDF,
    md        = "sha256",
    outlen    = len or KEY_LEN,
    salt      = HKDF_SALT,
    hkdf_key  = master,
    hkdf_info = info,
  })
end


--- Validates the configured master key.
-- @return raw 32-byte key, or nil and an error
function _M.decode_master_key(value)
  if type(value) ~= "string" or value == "" then
    return nil, "kyorux_credential_encryption_key is required when " ..
                "kyorux_credential_encryption is on"
  end

  local raw = decode_base64(value)
  if not raw or #raw ~= KEY_LEN then
    return nil, "kyorux_credential_encryption_key must be the base64 encoding " ..
                "of exactly 32 random bytes (e.g. `openssl rand -base64 32`)"
  end

  return raw
end


--- Initializes the module from Kong's configuration.
-- Safe to call several times; the last call wins.
-- @return true, or nil and an error
function _M.init(conf)
  state.initialized   = true
  state.enabled       = false
  state.kid, state.enc_key, state.mac_key, state.det_key = nil, nil, nil, nil

  if not conf or not conf.kyorux_credential_encryption then
    return true
  end

  local master, err = _M.decode_master_key(conf.kyorux_credential_encryption_key)
  if not master then
    return nil, err
  end

  local enc_key, mac_key
  enc_key, err = derive(master, INFO_ENC)
  if not enc_key then
    return nil, "failed to derive encryption key: " .. tostring(err)
  end

  mac_key, err = derive(master, INFO_MAC)
  if not mac_key then
    return nil, "failed to derive index key: " .. tostring(err)
  end

  -- key id derived with HKDF (not a plain hash of the master key, which
  -- would give an offline oracle to confirm guesses of a weak master key)
  local kid_raw
  kid_raw, err = derive(master, INFO_KID)
  if not kid_raw then
    return nil, "failed to derive key id: " .. tostring(err)
  end
  local kid = sub(to_hex(kid_raw), 1, 8)

  local det_key
  det_key, err = derive(master, INFO_DET, DET_KEY_LEN)
  if not det_key then
    return nil, "failed to derive deterministic key: " .. tostring(err)
  end

  local mode = conf.kyorux_credential_encryption_mode or "encrypt"
  if mode ~= "encrypt" and mode ~= "hash" then
    return nil, "kyorux_credential_encryption_mode must be 'encrypt' or 'hash'"
  end

  state.enabled       = true
  state.mode          = mode
  state.det_key       = det_key
  state.legacy_lookup = conf.kyorux_credential_encryption_legacy_lookup ~= false
  state.kid           = kid
  state.enc_key       = enc_key
  state.mac_key       = mac_key

  return true
end


-- Lazily initialize from the running Kong configuration (CLI, workers).
local function ensure()
  if not state.initialized then
    local conf = kong and kong.configuration
    if not conf then
      -- configuration not available yet (early module load): stay
      -- uninitialized (disabled) and retry on the next call
      return
    end
    local ok, err = _M.init(conf)
    if not ok then
      -- never fall back to plaintext silently
      error("kyorux credential encryption: " .. err, 2)
    end
  end
end


function _M.enabled()
  ensure()
  return state.enabled
end


function _M.legacy_lookup()
  ensure()
  return state.enabled and state.legacy_lookup
end


function _M.mode()
  ensure()
  return state.enabled and state.mode or nil
end


function _M.kid()
  ensure()
  return state.kid
end


function _M.is_index(value)
  return type(value) == "string" and find(value, INDEX_PREFIX, 1, true) == 1
end


function _M.is_encrypted(value)
  return type(value) == "string" and find(value, ENC_PREFIX, 1, true) == 1
end


function _M.is_det(value)
  return type(value) == "string" and find(value, DET_PREFIX, 1, true) == 1
end


--- True for any value written by this module (deterministic ciphertext or
-- blind index): such a value must never be accepted as a secret itself.
function _M.is_protected(value)
  return _M.is_det(value) or _M.is_index(value)
end


--- Deterministic encryption (AES-256-SIV, RFC 5297).
-- Always computed, even for values that look encrypted (same reason as
-- blind_index: a stored ciphertext must not be usable as the secret).
-- @param aad context binding, e.g. "keyauth_credentials.key"
function _M.det_encrypt(value, aad)
  ensure()
  if not state.enabled then
    return nil, "credential encryption is disabled"
  end
  if type(value) ~= "string" then
    return nil, "value must be a string"
  end

  local c, err = cipher.new(DET_CIPHER)
  if not c then
    return nil, err
  end
  local ct
  ct, err = c:encrypt(state.det_key, "", value, false, aad)
  if not ct then
    return nil, err
  end
  local tag
  tag, err = c:get_aead_tag(TAG_LEN)
  if not tag then
    return nil, err
  end

  return DET_PREFIX .. state.kid .. "$" .. encode_base64(tag .. ct)
end


--- Reverses det_encrypt(). Values that are not deterministic ciphertext are
-- returned unchanged (plaintext legacy values, blind indexes).
function _M.det_decrypt(value, aad)
  if not _M.is_det(value) then
    return value
  end
  ensure()
  if not state.enabled then
    return nil, "encrypted value found but credential encryption is disabled"
  end

  local kid, b64 = sub(value, #DET_PREFIX + 1):match("^([^$]+)%$([^$]+)$")
  if not kid then
    return nil, "malformed encrypted value"
  end
  if kid ~= state.kid then
    return nil, "encrypted with a different key (kid " .. kid .. ")"
  end
  local raw = decode_base64(b64)
  if not raw or #raw <= TAG_LEN then
    return nil, "malformed encrypted value"
  end

  local c, err = cipher.new(DET_CIPHER)
  if not c then
    return nil, err
  end
  local pt = c:decrypt(state.det_key, "", sub(raw, TAG_LEN + 1), false, aad, sub(raw, 1, TAG_LEN))
  if not pt then
    return nil, "decryption failed (tampered value or wrong key)"
  end
  return pt
end


--- Deterministic, non-reversible index of a secret (HMAC-SHA256).
-- Used to look credentials up by value without storing the value.
-- @return index string, or nil and an error
function _M.blind_index(value)
  ensure()
  if not state.enabled then
    return nil, "credential encryption is disabled"
  end
  if type(value) ~= "string" then
    return nil, "value must be a string"
  end
  -- NOTE: always compute the HMAC, even if `value` already looks like an
  -- index. Passing indexes through here would let anyone holding a stored
  -- index (e.g. from a database leak) authenticate with it. Callers that
  -- store values must skip already-indexed input themselves (see is_index).

  local h, err = hmac.new(state.mac_key, "sha256")
  if not h then
    return nil, err
  end

  local mac
  mac, err = h:final(value)
  if not mac then
    return nil, err
  end

  return INDEX_PREFIX .. state.kid .. "$" .. to_hex(mac)
end


--- Value stored in (and looked up from) the database for a secret that is
-- looked up by value. Deterministic in both modes, never a passthrough.
function _M.lookup_value(value, aad)
  if not _M.enabled() then
    return value
  end
  if state.mode == "hash" then
    return assert(_M.blind_index(value))
  end
  return assert(_M.det_encrypt(value, aad))
end


--- What the entity field looks like once read back through the DAO (after
-- on_read), i.e. what Kong's cache invalidation will use as cache key:
-- the plaintext in "encrypt" mode, the blind index in "hash" mode.
function _M.cache_value(value)
  if _M.enabled() and state.mode == "hash" then
    return assert(_M.blind_index(value))
  end
  return value
end


--- Encrypts a secret with AES-256-GCM.
-- @param plaintext string
-- @param aad optional additional authenticated data (e.g. "<entity>:<id>")
-- @return ciphertext string, or nil and an error
function _M.encrypt(plaintext, aad)
  ensure()
  if not state.enabled then
    return nil, "credential encryption is disabled"
  end
  if type(plaintext) ~= "string" then
    return nil, "plaintext must be a string"
  end
  if _M.is_encrypted(plaintext) then
    return plaintext
  end

  local iv = rand.bytes(IV_LEN)
  local c, err = cipher.new(CIPHER)
  if not c then
    return nil, err
  end

  local ct
  ct, err = c:encrypt(state.enc_key, iv, plaintext, false, aad)
  if not ct then
    return nil, err
  end

  local tag
  tag, err = c:get_aead_tag(TAG_LEN)
  if not tag then
    return nil, err
  end

  return fmt("%s%s$%s$%s$%s", ENC_PREFIX, state.kid,
             encode_base64(iv), encode_base64(tag), encode_base64(ct))
end


--- Decrypts a value produced by encrypt(). Plaintext values (not starting
-- with the ciphertext prefix) are returned unchanged for compatibility.
-- @return plaintext, or nil and an error (wrong key, tampering, bad format)
function _M.decrypt(value, aad)
  if not _M.is_encrypted(value) then
    return value
  end

  ensure()
  if not state.enabled then
    return nil, "encrypted value found but credential encryption is disabled"
  end

  local rest = sub(value, #ENC_PREFIX + 1)
  local kid, iv_b64, tag_b64, ct_b64 = rest:match("^([^$]+)%$([^$]+)%$([^$]+)%$([^$]*)$")
  if not kid then
    return nil, "malformed encrypted value"
  end
  if kid ~= state.kid then
    return nil, "encrypted with a different key (kid " .. kid .. ")"
  end

  local iv, tag, ct = decode_base64(iv_b64), decode_base64(tag_b64), decode_base64(ct_b64)
  if not iv or not tag or not ct or #iv ~= IV_LEN or #tag ~= TAG_LEN then
    return nil, "malformed encrypted value"
  end

  local c, err = cipher.new(CIPHER)
  if not c then
    return nil, err
  end

  -- the underlying error is deliberately not returned: it adds nothing for
  -- the caller and could help distinguish failure causes
  local pt = c:decrypt(state.enc_key, iv, ct, false, aad, tag)
  if not pt then
    return nil, "decryption failed (tampered value or wrong key)"
  end

  return pt
end


-- for tests
function _M._reset()
  state.initialized = false
  state.enabled = false
  state.mode = "encrypt"
  state.kid, state.enc_key, state.mac_key, state.det_key = nil, nil, nil, nil
end


return _M
