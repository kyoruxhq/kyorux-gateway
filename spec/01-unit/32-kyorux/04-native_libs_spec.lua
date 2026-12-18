-- Kyorux: native libraries bundled with the gateway, checked against the
-- versions pinned in .requirements, and the behavior that plugins rely on.
-- Dependency bumps (libexpat, PCRE2) are otherwise only covered by the build.

local lxp = require "lxp"
local lom = require "lxp.lom"


local function pinned(name)
  local f = assert(io.open(".requirements"))
  local text = f:read("*a")
  f:close()
  return assert(text:match("\n" .. name .. "=([^%s#]+)"), name .. " not in .requirements")
end


local function utf16le(s)
  return (s:gsub(".", function(c) return c .. "\0" end))
end


describe("kyorux native libraries", function()
  describe("libexpat through luaexpat", function()
    it("is the version pinned in .requirements", function()
      assert.equal("expat_" .. pinned("LIBEXPAT"), lxp._EXPAT_VERSION)
    end)

    it("parses an STS response the way lua-resty-aws reads it", function()
      -- shape of AssumeRoleWithWebIdentity, as read by
      -- resty.aws.credentials.TokenFileWebIdentityCredentials
      local body = [[<?xml version="1.0" encoding="UTF-8"?>
<AssumeRoleWithWebIdentityResponse xmlns="https://sts.amazonaws.com/doc/2011-06-15/">
  <AssumeRoleWithWebIdentityResult>
    <Credentials>
      <AccessKeyId>AKIAEXAMPLE</AccessKeyId>
      <SecretAccessKey>secret/with+chars=</SecretAccessKey>
      <SessionToken>token&amp;more</SessionToken>
      <Expiration>2026-11-27T20:00:00Z</Expiration>
    </Credentials>
  </AssumeRoleWithWebIdentityResult>
</AssumeRoleWithWebIdentityResponse>]]
      local doc = assert(lom.parse(body))
      local creds = lom.find_elem(lom.find_elem(doc, "AssumeRoleWithWebIdentityResult"), "Credentials")
      assert.equal("AKIAEXAMPLE", lom.find_elem(creds, "AccessKeyId")[1])
      assert.equal("secret/with+chars=", lom.find_elem(creds, "SecretAccessKey")[1])
      assert.equal("token&more", lom.find_elem(creds, "SessionToken")[1])
      assert.equal("2026-11-27T20:00:00Z", lom.find_elem(creds, "Expiration")[1])
    end)

    it("rejects U+00AA in element names (not a name character, libexpat 2.11)", function()
      local doc, err = lom.parse("<a\194\170b/>")
      assert.is_nil(doc)
      assert.matches("not well-formed", err, 1, true)
    end)

    it("rejects an isolated UTF-16 high surrogate in character data", function()
      local body = "\255\254" .. utf16le("<a>x") .. "\0\216" .. utf16le("</a>")
      local doc, err = lom.parse(body)
      assert.is_nil(doc)
      assert.is_string(err)
    end)
  end)

  describe("PCRE2 through ngx.re", function()
    it("matches with JIT", function()
      local m = assert(ngx.re.match("/api/v2/users/42", [[^/api/v(\d+)/users/(\d+)$]], "jo"))
      assert.equal("2", m[1])
      assert.equal("42", m[2])
    end)

    it("matches a pattern with many capturing groups with JIT", function()
      local m = assert(ngx.re.match(string.rep("a", 60), string.rep("(a)", 60), "jo"))
      assert.equal(60, #m)
    end)
  end)
end)
