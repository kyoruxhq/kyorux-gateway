-- Kyorux: Admin API authentication (#2), unit tests

local admin_auth = require "kong.kyorux.admin_auth"
local pl_file    = require "pl.file"


local TOKEN = "tok-0123456789abcdefghijklmnopqrstuvwxyz"
local HASH  = admin_auth.sha256_hex(TOKEN)
local OTHER_HASH = admin_auth.sha256_hex("other-0123456789abcdefghijklmnopqrstuvwxyz")


describe("kyorux admin_auth", function()

  describe("parse_token_line()", function()
    it("accepts a valid entry", function()
      local e = assert(admin_auth.parse_token_line("deck-ci:rw:" .. HASH))
      assert.same({ name = "deck-ci", role = "rw", hash = HASH }, e)
    end)

    it("trims spaces and lowercases the hash", function()
      local e = assert(admin_auth.parse_token_line("  kic:ro:" .. HASH:upper() .. "  "))
      assert.equal("kic", e.name)
      assert.equal("ro", e.role)
      assert.equal(HASH, e.hash)
    end)

    it("rejects malformed entries", function()
      for _, line in ipairs({
        "", "kic", "kic:rw", "kic:rw:" .. HASH .. ":extra",
      }) do
        local e, err = admin_auth.parse_token_line(line)
        assert.is_nil(e)
        assert.matches("invalid token entry", err, nil, true)
      end
    end)

    it("rejects bad names", function()
      for _, name in ipairs({ "UPPER", "-dash", "has space", string.rep("a", 64) }) do
        local e, err = admin_auth.parse_token_line(name .. ":rw:" .. HASH)
        assert.is_nil(e)
        assert.matches("invalid token name", err, nil, true)
      end
    end)

    it("rejects unknown roles", function()
      local e, err = admin_auth.parse_token_line("kic:admin:" .. HASH)
      assert.is_nil(e)
      assert.matches("invalid role 'admin'", err, nil, true)
    end)

    it("rejects hashes that are not 64 hex characters, without echoing them", function()
      for _, h in ipairs({ "abc", HASH .. "0", string.rep("z", 64) }) do
        local e, err = admin_auth.parse_token_line("kic:rw:" .. h)
        assert.is_nil(e)
        assert.matches("invalid hash for token 'kic'", err, nil, true)
        assert.not_matches(h, err, nil, true)
      end
    end)
  end)

  describe("load_tokens()", function()
    local tmp

    before_each(function()
      tmp = os.tmpname()
    end)

    after_each(function()
      os.remove(tmp)
    end)

    it("merges the list, the file and the plaintext token", function()
      pl_file.write(tmp, "# comment\n\nfile-tok:ro:" .. OTHER_HASH .. "\n")
      local by_hash = assert(admin_auth.load_tokens({
        kyorux_admin_auth_tokens = { "list-tok:rw:" .. string.rep("a", 64) },
        kyorux_admin_auth_tokens_file = tmp,
        kyorux_admin_auth_token = TOKEN,
      }))
      assert.same({ name = "list-tok", role = "rw" }, by_hash[string.rep("a", 64)])
      assert.same({ name = "file-tok", role = "ro" }, by_hash[OTHER_HASH])
      assert.same({ name = "env", role = "rw" }, by_hash[HASH])
    end)

    it("lets the current env token win over a stale env entry (CLI after rotation)", function()
      local by_hash = assert(admin_auth.load_tokens({
        kyorux_admin_auth_tokens = { "env:rw:" .. OTHER_HASH },
        kyorux_admin_auth_token = TOKEN,
      }))
      assert.is_nil(by_hash[OTHER_HASH])
      assert.same({ name = "env", role = "rw" }, by_hash[HASH])
    end)

    it("rejects duplicate names and duplicate hashes", function()
      local _, errs = admin_auth.load_tokens({
        kyorux_admin_auth_tokens = {
          "a:rw:" .. HASH, "a:ro:" .. OTHER_HASH, "b:ro:" .. HASH,
        },
      })
      assert.equal(2, #errs)
      assert.matches("duplicate token name 'a'", errs[1], nil, true)
      assert.matches("token 'b' has the same hash as token 'a'", errs[2], nil, true)
    end)

    it("reports an unreadable file", function()
      local _, errs = admin_auth.load_tokens({
        kyorux_admin_auth_tokens_file = "/nonexistent/kyorux-tokens",
      })
      assert.matches("cannot read kyorux_admin_auth_tokens_file", errs[1], nil, true)
    end)
  end)

  describe("validate()", function()
    it("requires at least one token when enabled", function()
      local errs = admin_auth.validate({ kyorux_admin_auth = true })
      assert.equal(1, #errs)
      assert.matches("no tokens are configured", errs[1], nil, true)
    end)

    it("accepts no tokens when disabled", function()
      assert.same({}, admin_auth.validate({ kyorux_admin_auth = false }))
    end)

    it("rejects a short plaintext token without echoing it", function()
      local errs = admin_auth.validate({ kyorux_admin_auth = true,
                                         kyorux_admin_auth_token = "short-secret" })
      assert.matches("at least 32 characters", errs[1], nil, true)
      assert.not_matches("short-secret", errs[1], nil, true)
    end)
  end)

  describe("prepare_conf()", function()
    it("replaces the plaintext token with its hashed entry", function()
      local conf = { kyorux_admin_auth_token = TOKEN, kyorux_admin_auth_tokens = { "x:ro:" .. OTHER_HASH } }
      admin_auth.prepare_conf(conf)
      assert.is_nil(conf.kyorux_admin_auth_token)
      assert.same({ "x:ro:" .. OTHER_HASH, "env:rw:" .. HASH }, conf.kyorux_admin_auth_tokens)
    end)

    it("is idempotent (CLI writes .kong_env, nginx reads it with the env var again)", function()
      local conf = { kyorux_admin_auth_token = TOKEN }
      admin_auth.prepare_conf(conf)
      conf.kyorux_admin_auth_token = TOKEN
      admin_auth.prepare_conf(conf)
      assert.same({ "env:rw:" .. HASH }, conf.kyorux_admin_auth_tokens)
      assert.truthy(admin_auth.load_tokens(conf))
    end)

    it("replaces an env entry left by a previous start (token rotation)", function()
      local conf = { kyorux_admin_auth_token = TOKEN,
                     kyorux_admin_auth_tokens = { "env:rw:" .. OTHER_HASH, "x:ro:" .. string.rep("b", 64) } }
      admin_auth.prepare_conf(conf)
      assert.same({ "x:ro:" .. string.rep("b", 64), "env:rw:" .. HASH }, conf.kyorux_admin_auth_tokens)
    end)

    it("does nothing without a plaintext token", function()
      local conf = { kyorux_admin_auth_tokens = { "x:ro:" .. OTHER_HASH } }
      admin_auth.prepare_conf(conf)
      assert.same({ "x:ro:" .. OTHER_HASH }, conf.kyorux_admin_auth_tokens)
    end)
  end)

  describe("extract_token()", function()
    it("reads Kong-Admin-Token", function()
      assert.equal(TOKEN, admin_auth.extract_token({ ["kong-admin-token"] = TOKEN }))
    end)

    it("reads Authorization: Bearer", function()
      assert.equal(TOKEN, admin_auth.extract_token({ authorization = "Bearer " .. TOKEN }))
      assert.equal(TOKEN, admin_auth.extract_token({ authorization = "bearer " .. TOKEN }))
      assert.equal(TOKEN, admin_auth.extract_token({ authorization = "BEARER " .. TOKEN }))
    end)

    it("ignores non-bearer Authorization", function()
      local t, reason = admin_auth.extract_token({ authorization = "Basic Zm9vOmJhcg==" })
      assert.is_nil(t)
      assert.equal("missing", reason)
    end)

    it("rejects both headers at once", function()
      local t, reason = admin_auth.extract_token({ ["kong-admin-token"] = TOKEN,
                                                   authorization = "Bearer " .. TOKEN })
      assert.is_nil(t)
      assert.equal("ambiguous", reason)
    end)

    it("rejects repeated headers", function()
      local t, reason = admin_auth.extract_token({ ["kong-admin-token"] = { TOKEN, TOKEN } })
      assert.is_nil(t)
      assert.equal("ambiguous", reason)
    end)

    it("treats the underscore variant as a repeated header", function()
      local t, reason = admin_auth.extract_token({ ["kong-admin-token"] = TOKEN,
                                                   ["kong_admin_token"] = "x" })
      assert.is_nil(t)
      assert.equal("ambiguous", reason)
    end)

    it("treats empty and absent tokens as missing", function()
      assert.equal("missing", select(2, admin_auth.extract_token({})))
      assert.equal("missing", select(2, admin_auth.extract_token({ ["kong-admin-token"] = "" })))
    end)
  end)

  describe("allowed()", function()
    it("follows the role table", function()
      for _, m in ipairs({ "GET", "HEAD" }) do
        assert.is_true(admin_auth.allowed("ro", m))
        assert.is_true(admin_auth.allowed("rw", m))
      end
      for _, m in ipairs({ "POST", "PUT", "PATCH", "DELETE", "OPTIONS" }) do
        assert.is_false(admin_auth.allowed("ro", m))
        assert.is_true(admin_auth.allowed("rw", m))
      end
      assert.is_false(admin_auth.allowed(nil, "GET"))
    end)
  end)

  describe("check_exposure()", function()
    local function conf(ip, ssl, auth, exposure)
      return {
        admin_listeners = { { ip = ip, port = 8001, ssl = ssl } },
        kyorux_admin_auth = auth,
        kyorux_admin_exposure = exposure or "warn",
      }
    end

    it("accepts loopback without auth", function()
      for _, ip in ipairs({ "127.0.0.1", "127.1.2.3", "[::1]", "localhost",
                            "[0000:0000:0000:0000:0000:0000:0000:0001]" }) do
        local ok, _, msgs = admin_auth.check_exposure(conf(ip, false, false, "error"))
        assert.is_true(ok)
        assert.same({}, msgs)
      end
    end)

    it("by default (warn) starts like Kong, with a warning", function()
      for _, ssl in ipairs({ false, true }) do
        local ok, _, msgs = admin_auth.check_exposure(conf("0.0.0.0", ssl, false))
        assert.is_true(ok)
        assert.equal("warn", msgs[1].level)
        assert.matches("Admin API exposed on 0.0.0.0:8001 without authentication", msgs[1].msg, nil, true)
      end
    end)

    it("in error mode refuses a non-loopback listener without auth, even with TLS", function()
      for _, ssl in ipairs({ false, true }) do
        local ok, err = admin_auth.check_exposure(conf("0.0.0.0", ssl, false, "error"))
        assert.is_nil(ok)
        assert.matches("Admin API exposed on 0.0.0.0:8001 without authentication", err, nil, true)
      end
    end)

    it("does not require TLS when auth is on (load balancer may terminate it)", function()
      local ok, _, msgs = admin_auth.check_exposure(conf("0.0.0.0", false, true, "error"))
      assert.is_true(ok)
      assert.equal("info", msgs[1].level)

      ok, _, msgs = admin_auth.check_exposure(conf("0.0.0.0", true, true, "error"))
      assert.is_true(ok)
      assert.same({}, msgs)
    end)
  end)

  describe("check_exposure() special cases", function()
    it("skips data planes (no Admin API server is rendered)", function()
      local ok, _, msgs = admin_auth.check_exposure({
        role = "data_plane", kyorux_admin_exposure = "error",
        admin_listeners = { { ip = "0.0.0.0", port = 8001 } },
      })
      assert.is_true(ok)
      assert.same({}, msgs)
    end)

    it("refuses an audit log on stdout with a daemonized nginx", function()
      -- nginx_daemon is an ngx_boolean: Kong's parsed conf holds "on"/"off"
      -- strings, under nginx_main_daemon (alias) and nginx_daemon
      for _, dest in ipairs({ "/dev/stdout", "/dev/stderr" }) do
        for _, key in ipairs({ "nginx_main_daemon", "nginx_daemon" }) do
          local ok, err = admin_auth.check_exposure({
            kyorux_admin_auth = true, kyorux_admin_audit_log = dest, [key] = "on",
          })
          assert.is_nil(ok)
          assert.matches("requires nginx_daemon = off", err, nil, true)
        end
      end
      for _, key in ipairs({ "nginx_main_daemon", "nginx_daemon" }) do
        assert.is_true((admin_auth.check_exposure({
          kyorux_admin_auth = true, kyorux_admin_audit_log = "/dev/stdout", [key] = "off",
        })))
      end
    end)
  end)

  describe("is_loopback()", function()
    it("does not treat lookalikes as loopback", function()
      for _, ip in ipairs({ "0.0.0.0", "10.0.0.1", "128.0.0.1", "127.example.com", nil }) do
        assert.is_false(admin_auth.is_loopback(ip))
      end
    end)
  end)
end)

