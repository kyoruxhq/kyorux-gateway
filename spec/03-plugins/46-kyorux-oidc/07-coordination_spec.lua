-- Kyorux: kyorux-oidc coordination state, bounded provider sockets, error
-- texts and the Redis session wrapper (#182). Spec: docs/specs/kyorux-oidc.md
-- §6.4, §6.5, §7
require "spec.helpers"
local state = require "kong.plugins.kyorux-oidc.state"
local bounded_socket = require "kong.plugins.kyorux-oidc.bounded_socket"
local provider = require "kong.plugins.kyorux-oidc.provider"
local session_redis = require "kong.plugins.kyorux-oidc.session_redis"


local function fill_dict(dict)
  local i = 0
  for _, size in ipairs({ 60000, 4000, 200, 1 }) do
    local value = string.rep("f", size)
    while dict:safe_set("fill|" .. i, value, 60) do
      i = i + 1
    end
  end
end


-- a socket that answers receiveany() with the given chunks, then "closed"
local function fake_socket(chunks)
  local s = { timeouts = {}, closed = false, kept = false }
  function s:receiveany(max)
    local c = table.remove(chunks, 1)
    if not c then
      return nil, "closed"
    end
    if #c > max then
      table.insert(chunks, 1, c:sub(max + 1))
      c = c:sub(1, max)
    end
    return c
  end
  function s:settimeout(t) self.timeouts[#self.timeouts + 1] = t end
  function s:close() self.closed = true return 1 end
  function s:setkeepalive() self.kept = true return 1 end
  function s:send(data) self.sent = data return #data end
  return s
end


describe("Plugin: kyorux-oidc (coordination)", function()
  before_each(function()
    ngx.shared[state.DICT]:flush_all()
  end)

  describe("state leases", function()
    it("never judges a successor's TTL as its own lease's (#228)", function()
      -- the lease expires and another worker takes it between the owner
      -- read and the TTL read: the TTL is the successor's
      local reads = 0
      ngx.shared.kyorux_oidc_fake = {
        get = function() reads = reads + 1; return reads == 1 and "me" or "next" end,
        ttl = function() return 30 end,
      }
      local ok, held = pcall(state.held, { key = "lock|k", owner = "me", dict = "kyorux_oidc_fake" })
      ngx.shared.kyorux_oidc_fake = nil
      assert.is_true(ok)
      assert.is_false(held)
    end)

    it("keeps refresh locks of cookie sessions apart from the logout records (#228)", function()
      local login = require "kong.plugins.kyorux-oidc.login"
      fill_dict(ngx.shared[state.DICT])
      finally(function() ngx.shared[state.DICT]:flush_all() end)
      local conf = { session_storage = "cookie" }
      local handle = assert(login._coord.lock(conf, "refresh-228", 0, 10))
      assert.equal(state.LOCKS, handle.dict)
      assert.is_true(state.held(handle))
      login._coord.unlock(conf, handle)
      assert.is_false(state.held(handle))
    end)

    it("have one owner at a time", function()
      local a = assert(state.lock("k", 0, 10))
      assert.is_true(state.held(a))
      local b, err = state.lock("k", 0.1, 10)
      assert.is_nil(b)
      assert.equal("timeout", err)
      state.unlock(a)
      assert.is_false(state.held(a))
      assert.truthy(state.lock("k", 0, 10))
    end)

    it("count as lost when less than the margin is left", function()
      local a = assert(state.lock("short", 0, state.MARGIN + 0.3))
      assert.is_true(state.held(a))
      ngx.sleep(0.4)
      -- still this owner's, but about to expire: nothing may be written under it
      assert.equal(a.owner, ngx.shared[state.DICT]:get(a.key))
      assert.is_false(state.held(a))
    end)

    it("are never released by an earlier owner", function()
      local a = assert(state.lock("taken", 0, 1.2))
      ngx.sleep(1.3)
      local b = assert(state.lock("taken", 0, 10))
      state.unlock(a)
      assert.is_true(state.held(b))
    end)

    it("give the calls under them a deadline before they expire", function()
      local a = assert(state.lock("d", 0, 10))
      assert.is_true(state.deadline(a) <= a.expires - state.MARGIN - 1)
    end)

    it("report a used key, and a full dictionary as an error", function()
      assert.is_true(state.write("add", "once", true, 10))
      assert.is_false(state.write("add", "once", true, 10))
      local ok, err = state.write("set", "big", string.rep("x", 3 * 1024 * 1024), 10)
      assert.is_nil(ok)
      assert.truthy(err)
    end)
  end)

  describe("bounded provider sockets", function()
    it("reads lines across reads, drops CR and serves exact sizes", function()
      local s = bounded_socket.wrap(fake_socket({ "HTTP/1.1 200 OK\r", "\nA: 1\r\nB", ": 2\r\n\r\nhello", "world" }),
                                    ngx.now() + 10, 1000, 1024)
      assert.equal("HTTP/1.1 200 OK", s:receive("*l"))
      assert.equal("A: 1", s:receive("*l"))
      assert.equal("B: 2", s:receive("*l"))
      assert.equal("", s:receive("*l"))
      assert.equal("hel", s:receive(3))
      assert.equal("loworld", s:receive(7))
      local data, err, partial = s:receive(1)
      assert.is_nil(data)
      assert.equal("closed", err)
      assert.equal("", partial)
    end)

    it("bounds sending by the deadline too (#226)", function()
      local sent = 0
      local inner = fake_socket({})
      inner.send = function(_, data) sent = sent + #data return #data end
      local s = bounded_socket.wrap(inner, ngx.now() - 1, 1000, 1024)
      local ok, err = s:send("GET / HTTP/1.1\r\n")
      assert.is_nil(ok)
      assert.equal("timeout", err)
      assert.equal(0, sent)
      s = bounded_socket.wrap(inner, ngx.now() + 10, 1000, 1024)
      assert.equal(16, s:send("GET / HTTP/1.1\r\n"))
    end)

    it("refuses an endless line and oversized headers", function()
      local s = bounded_socket.wrap(fake_socket({ string.rep("a", bounded_socket.MAX_LINE + 10) }),
                                    ngx.now() + 10, 1000, 1024 * 1024)
      local _, err = s:receive("*l")
      assert.equal("response line too long", err)

      local lines = {}
      for i = 1, 20 do lines[i] = "X-Pad: " .. string.rep("p", 4000) .. "\r\n" end
      s = bounded_socket.wrap(fake_socket({ table.concat(lines) }), ngx.now() + 10, 1000, 1024 * 1024)
      repeat
        local line
        line, err = s:receive("*l")
      until not line
      assert.equal("response headers too large", err)
    end)

    it("refuses an answer over the total size", function()
      local s = bounded_socket.wrap(fake_socket({ string.rep("a", 600), string.rep("b", 600) }),
                                    ngx.now() + 10, 1000, 1000)
      local _, err = s:receive(1200)
      assert.equal("response too large", err)
    end)

    it("gives every read only what is left of the deadline, and stops after it", function()
      local inner = fake_socket({ "a\n", "b\n" })
      local s = bounded_socket.wrap(inner, ngx.now() + 0.5, 5000, 1024)
      assert.equal("a", s:receive("*l"))
      assert.is_true(inner.timeouts[1] <= 500)
      ngx.sleep(0.6)
      local _, err = s:receive("*l")
      assert.equal("timeout", err)
    end)

    it("never returns a connection with unread bytes to the pool", function()
      local inner = fake_socket({ "a\nextra" })
      local s = bounded_socket.wrap(inner, nil, 1000, 1024)
      assert.equal("a", s:receive("*l"))
      s:setkeepalive(60000)
      assert.is_true(inner.closed)
      assert.is_false(inner.kept)
      -- other methods go to the real socket
      assert.equal(3, s:send("abc"))
    end)
  end)

  describe("provider errors", function()
    it("never carry text from the provider", function()
      local cases = {
        ["couldn't parse status code from response status line: HTTP/1.1 SECRET"] = "malformed response from the provider",
        ["failed to issue CONNECT to proxy: couldn't parse ... SECRET"] = "the proxy refused or broke the CONNECT request",
        ["bad uri: https://SECRET"] = "invalid endpoint URL",
        ["timeout"] = "timeout",
        ["connection refused"] = "connection refused",
      }
      for raw, safe in pairs(cases) do
        assert.equal(safe, provider._safe_error(raw))
      end
    end)
  end)

  describe("Redis session wrapper", function()
    local function wrapper(red)
      local w = session_redis.new({ host = "127.0.0.1", port = 6379 })
      w.redis_new = function() return red end
      return w
    end

    local function fake_redis(eval_result, eval_err)
      return {
        set_timeouts = function() end,
        connect = function() return 1 end,
        eval = function(self, script, n, key, ttl)
          self.evaluated = { key = key, ttl = ttl }
          return eval_result, eval_err
        end,
        set_keepalive = function() return 1 end,
        close = function(self) self.closed = true end,
      }
    end

    it("shortens the previous record in one script", function()
      local red = fake_redis(1)
      assert.is_true(wrapper(red):expire_old("session", "old", 30))
      assert.equal(30, red.evaluated.ttl)
    end)

    it("keeps a grant record alive while it is read, never past the login or a replaced one", function()
      local red = fake_redis("value")
      local w = session_redis.new({ host = "127.0.0.1", port = 6379, keep_alive = 3600 })
      w.redis_new = function() return red end
      red.eval = function(self, script, n, key, keep, threshold)
        self.evaluated = { script = script, key = key, keep = keep, threshold = threshold }
        return "value"
      end
      ngx.ctx.kyorux_oidc_login_deadline = ngx.time() + 100
      assert.equal("value", w:get("session", "key"))
      ngx.ctx.kyorux_oidc_login_deadline = nil
      -- what is left of the login, not the full keep-alive time
      assert.is_true(red.evaluated.keep <= 100)
      -- best effort, and only once less than half is left
      assert.matches('redis.pcall("expire"', red.evaluated.script, nil, true)
      assert.equal(math.ceil(red.evaluated.keep / 2), red.evaluated.threshold)
      -- without a login deadline: the keep-alive time
      assert.truthy(w:get("session", "key"))
      assert.equal(3600, red.evaluated.keep)
      -- a missing record, and an error
      red.eval = function() return ngx.null end
      assert.is_nil(w:get("session", "key"))
      red.eval = function() return nil, "timeout" end
      local data, err = w:get("session", "key")
      assert.is_nil(data)
      assert.equal("timeout", err)
      -- a new grant record starts with the keep-alive time at most
      local stored
      red.set = function(_, _, _, _, ttl) stored = ttl return "OK" end
      assert.truthy(w:set("session", "key", "value", 86400, ngx.time()))
      assert.equal(3600, stored)
    end)

    it("never stores a record past the login's deadline, counted at the write", function()
      local red = fake_redis()
      local stored
      red.set = function(_, _, _, _, ttl) stored = ttl return "OK" end
      local w = wrapper(red)
      ngx.ctx.kyorux_oidc_login_deadline = ngx.time() + 3
      -- a slow provider call: the deadline is closer at the write
      ngx.sleep(1.1)
      ngx.update_time()
      assert.truthy(w:set("session", "key", "value", 600, ngx.time()))
      assert.is_true(stored <= 2)
      -- #227: a login that has ended stores nothing
      ngx.ctx.kyorux_oidc_login_deadline = ngx.time() - 1
      stored = nil
      local ok, err = w:set("session", "key", "value", 600, ngx.time())
      assert.is_nil(ok)
      assert.equal("the login has ended", err)
      assert.is_nil(stored)
      ngx.ctx.kyorux_oidc_login_deadline = nil
      assert.truthy(w:set("session", "key", "value", 600, ngx.time()))
      assert.equal(600, stored)
    end)

    it("saves a record and retires the one it replaces in one script (#227)", function()
      local red = fake_redis("OK")
      red.eval = function(self, script, n, new_key, old_key, value, ttl, stale, kind)
        self.evaluated = { script = script, n = n, new_key = new_key, old_key = old_key,
                           ttl = ttl, stale = stale, kind = kind }
        return "OK"
      end
      local w = session_redis.new({ host = "127.0.0.1", port = 6379, keep_alive = 3600 })
      w.redis_new = function() return red end
      assert.is_true(w:set("session", "new", "value", 600, ngx.time(), "old", 30))
      assert.equal(2, red.evaluated.n)
      assert.matches("new$", red.evaluated.new_key)
      assert.matches("old$", red.evaluated.old_key)
      assert.equal(30, red.evaluated.stale)
      assert.equal("grant", red.evaluated.kind)
      -- the retirement comes before the save in the script
      assert.is_true(red.evaluated.script:find("retired", 1, true) < red.evaluated.script:find('"set", KEYS[1]', 1, true))
      -- a failed script is an error, never a half success
      red.eval = function() return nil, "OOM command not allowed" end
      local ok, err = w:set("session", "new", "value", 600, ngx.time(), "old", 30)
      assert.is_nil(ok)
      assert.matches("OOM", err)
    end)

    it("keeps a session record at least as long as the issuing route needs (#227)", function()
      local red = fake_redis()
      local stored
      red.set = function(_, _, _, _, ttl) stored = ttl return "OK" end
      local w = wrapper(red)
      -- a sibling route with a 1 hour rolling timeout saves the session of a
      -- login whose issuing route keeps it 16 hours
      ngx.ctx.kyorux_oidc_session_lifetime = 57600
      assert.truthy(w:set("session", "key", "value", 3600, ngx.time()))
      assert.equal(57600, stored)
      -- never past the login
      ngx.ctx.kyorux_oidc_login_deadline = ngx.time() + 7200
      assert.truthy(w:set("session", "key", "value", 3600, ngx.time()))
      assert.is_true(stored <= 7200)
      ngx.ctx.kyorux_oidc_session_lifetime = nil
      ngx.ctx.kyorux_oidc_login_deadline = nil
    end)

    it("reports a failed shortening instead of reporting success", function()
      local ok, err = wrapper(fake_redis(nil, "timeout")):expire_old("session", "old", 30)
      assert.is_nil(ok)
      assert.equal("timeout", err)
      ok, err = wrapper(fake_redis(false, "ERR unknown command")):expire_old("session", "old", 30)
      assert.is_nil(ok)
      assert.matches("ERR", err)
    end)
  end)

  describe("provider TLS diagnostics", function()
    local http = require "resty.http"
    local log = require "kong.plugins.kyorux-oidc.log"
    local conf = { ssl_verify = true, timeout = 1000 }
    local uri = "https://idp.test:8443/path@entry?query=marker"
    local dict = ngx.shared.kyorux_oidc
    local real_new, real_err = http.new, log.err
    local messages, connects

    before_each(function()
      dict:flush_all()
      dict:flush_expired()
      messages, connects = {}, 0
      log.err = function(...) messages[#messages + 1] = log._message(...) end
      http.new = function()
        return {
          parse_uri = http.parse_uri,
          set_timeout = function() end,
          set_timeouts = function() end,
          connect = function(self)
            connects = connects + 1
            return self.sock:sslhandshake()
          end,
          sock = { sslhandshake = function() return nil, "22: certificate chain too long" end },
        }
      end
    end)

    after_each(function()
      http.new, log.err = real_new, real_err
      dict:flush_all()
      dict:flush_expired()
    end)

    it("rejects a stored provider URL with user info before connecting", function()
      local status, err = provider.request(conf, "GET", "https://user:pass@idp.test:8443/path")
      assert.is_nil(status)
      assert.equal("provider URL must not contain user info", err)
      assert.equal(0, connects)
      assert.same({}, messages)
    end)

    it("checks a stored provider URL with the schema rules before connecting (#225)", function()
      -- plain http to a host that is not loopback, as a configuration whose
      -- schema check was skipped could hold
      local status, err = provider.request(conf, "GET", "http://idp.test/jwks")
      assert.is_nil(status)
      assert.matches("^provider URL must use https", err)
      status, err = provider.request(conf, "GET", "https://idp.test/jwks#keys")
      assert.is_nil(status)
      assert.equal("provider URL must not contain a fragment", err)
      assert.equal(0, connects)
    end)

    it("never sends a loopback target through a proxy (#225)", function()
      local seen = {}
      http.new = function()
        return {
          parse_uri = http.parse_uri,
          set_timeout = function() end,
          set_timeouts = function() end,
          connect = function(_, params)
            seen[#seen + 1] = params
            return nil, "connection refused"
          end,
        }
      end
      local proxied = { ssl_verify = false, timeout = 1000, http_proxy = "http://proxy.test:3128",
                        https_proxy = "http://proxy.test:3128", issuer = "http://localhost:8080/realms/a" }
      provider.request(proxied, "GET", "http://127.0.0.1:9000/jwks")
      provider.request(proxied, "GET", "http://[::1]:9000/jwks")
      provider.request(proxied, "GET", "https://[0:0:0:0:0:0:0:1]:9443/jwks")
      provider.request(proxied, "GET", "https://idp.test/jwks")
      -- a remote provider: a loopback URL (from its discovery document) goes
      -- through the proxy, as any other
      local remote = { ssl_verify = false, timeout = 1000, http_proxy = "http://proxy.test:3128",
                       https_proxy = "http://proxy.test:3128", issuer = "https://idp.test" }
      provider.request(remote, "GET", "http://127.0.0.1:8001/status")
      assert.equal(5, #seen)
      assert.is_nil(seen[1].proxy_opts)
      assert.is_nil(seen[2].proxy_opts)
      assert.is_nil(seen[3].proxy_opts)
      assert.equal("http://proxy.test:3128", seen[4].proxy_opts.https_proxy)
      assert.equal("http://proxy.test:3128", seen[5].proxy_opts.http_proxy)
    end)

    it("logs the host and port once across calls with the same TLS settings", function()
      for _ = 1, 2 do
        local status, err = provider.request(conf, "GET", uri)
        assert.is_nil(status)
        assert.is_true(provider.is_tls_failure(err))
      end
      assert.equal(2, connects)
      assert.equal(1, #messages)
      assert.matches("TLS handshake with provider idp.test:8443 failed", messages[1], nil, true)
      assert.not_matches("marker", messages[1], nil, true)
      assert.not_matches("path@entry", messages[1], nil, true)
    end)

    it("logs verification failures without evicting documents or leases when the cache is full", function()
      assert(dict:safe_set("discovery|cached", "snapshot", 60))
      assert(dict:safe_set("lock|doc|discovery|cached", "lease", 60))
      fill_dict(dict)
      local _, err = dict:safe_add("log:" .. string.rep("0", 64), true, 60)
      assert.equal("no memory", err)

      for _ = 1, 2 do
        local status, failure = provider.request(conf, "GET", uri)
        assert.is_nil(status)
        assert.is_true(provider.is_tls_failure(failure))
      end
      assert.equal(2, #messages)
      assert.matches("Check lua_ssl_verify_depth", messages[1], nil, true)
      assert.equal("snapshot", dict:get("discovery|cached"))
      assert.equal("lease", dict:get("lock|doc|discovery|cached"))
    end)
  end)

  describe("provider documents", function()
    local cjson = require "cjson"
    local real_request = provider._request
    local seq = 0

    local function conf_for(timeout)
      seq = seq + 1
      return {
        issuer = "https://idp.test",
        discovery_url = "https://idp.test/.well-known/openid-configuration?case=" .. seq .. "-" .. ngx.now(),
        ssl_verify = true,
        jwks_cache_ttl = 300,
        timeout = timeout or 5000,
      }
    end

    -- kind | TLS settings digest | URL, as provider.lua keys it
    local function snapshot_key(conf)
      return "discovery|" .. provider._tls_key(conf) .. "|" .. conf.discovery_url
    end

    local function fill_state()
      fill_dict(ngx.shared[state.DICT])
      assert.is_nil(state.lock("probe", 0, 10))
    end

    after_each(function()
      provider._request = real_request
      ngx.shared[state.DICT]:flush_all()
    end)

    it("rejects user info in all advertised provider endpoints", function()
      local conf = conf_for()
      for _, name in ipairs({ "jwks_uri", "introspection_endpoint", "token_endpoint",
                              "authorization_endpoint", "end_session_endpoint",
                              "revocation_endpoint", "userinfo_endpoint" }) do
        local doc, err = provider._validate_discovery(conf, {
          issuer = conf.issuer,
          [name] = "https://user:pass@idp.test/endpoint",
        })
        assert.is_nil(doc)
        assert.equal("discovery " .. name .. " must not contain user info", err)
      end
    end)

    for _, timeout in ipairs({ 1, 100, 333, 5000 }) do
      it("give a cold fetch time to run with a " .. timeout .. " ms timeout", function()
        local conf = conf_for(timeout)
        local budget
        provider._request = function(_, _, _, _, _, deadline)
          budget = deadline - ngx.now()
          return 200, cjson.encode({ issuer = conf.issuer }), {}
        end
        local doc, err = provider.discovery(conf)
        assert.is_nil(err)
        assert.equal(conf.issuer, doc.issuer)
        assert.is_true(budget >= 3 * timeout / 1000, tostring(budget))
      end)
    end

    it("publish nothing fetched without a lock", function()
      local real_lock = state.lock
      state.lock = function() return nil, "no memory" end
      local conf = conf_for()
      provider._request = function()
        return 200, cjson.encode({ issuer = conf.issuer, mine = true }), {}
      end
      local doc = assert(provider.discovery(conf))
      state.lock = real_lock
      assert.is_true(doc.mine)
      -- two writers without a lock could publish in either order
      assert.is_nil(ngx.shared.kyorux_oidc:get(snapshot_key(conf) .. "|gen"))
    end)

    it("publish nothing once their lease is lost, and never take one in the state dictionary", function()
      local conf = conf_for()
      local dict = ngx.shared.kyorux_oidc
      provider._request = function()
        -- the lease lives in the cache; something evicts it meanwhile
        assert.truthy(dict:get("lock|doc|" .. snapshot_key(conf)))
        assert.same({}, ngx.shared[state.DICT]:get_keys(0))
        dict:delete("lock|doc|" .. snapshot_key(conf))
        return 200, cjson.encode({ issuer = conf.issuer, mine = true }), {}
      end
      local doc = assert(provider.discovery(conf))
      assert.is_true(doc.mine)
      assert.is_nil(dict:get(snapshot_key(conf) .. "|gen"))
    end)

    it("keep the generation when a refresh stores the same document (#228)", function()
      local conf = conf_for()
      local uri = "https://idp.test/jwks?case=" .. ngx.now()
      local key = "jwks|" .. provider._tls_key(conf) .. "|" .. uri
      local body = cjson.encode({ keys = {} })
      provider._request = function() return 200, body, {} end
      local function validate(doc) return doc end
      local dict = ngx.shared.kyorux_oidc
      local a = assert(provider._cached_document(conf, "jwks", uri, validate, true, 1))
      dict:delete("force|" .. key)
      local b = assert(provider._cached_document(conf, "jwks", uri, validate, true, 1))
      -- a new write of the same document: the keys tied to it stay valid
      assert.not_equal(a.v, b.v)
      assert.equal(a.gen, b.gen)
      body = cjson.encode({ keys = { { kty = "RSA", kid = "new" } } })
      dict:delete("force|" .. key)
      local c = assert(provider._cached_document(conf, "jwks", uri, validate, true, 1))
      assert.not_equal(a.gen, c.gen)
    end)

    it("still take their lease and publish when the state dictionary is full", function()
      fill_state()
      local conf = conf_for()
      provider._request = function()
        return 200, cjson.encode({ issuer = conf.issuer }), {}
      end
      assert.truthy(provider.discovery(conf))
      assert.truthy(ngx.shared.kyorux_oidc:get(snapshot_key(conf) .. "|gen"))
    end)

    for _, locked in ipairs({ true, false }) do
      it("never replace a document published during the fetch (" .. (locked and "with" or "without")
         .. " the lock)", function()
        local real_lock = state.lock
        if not locked then
          state.lock = function() return nil, "no memory" end
        end
        finally(function() state.lock = real_lock end)
        local conf = conf_for()
        local dict = ngx.shared.kyorux_oidc
        provider._request = function()
          -- another writer publishes while this fetch runs
          dict:set(snapshot_key(conf), cjson.encode({ gen = "other", at = ngx.time(),
                                                      doc = { issuer = conf.issuer, other = true } }))
          dict:set(snapshot_key(conf) .. "|gen", "other")
          return 200, cjson.encode({ issuer = conf.issuer, mine = true }), {}
        end
        local doc = assert(provider.discovery(conf))
        -- this answer serves this request; the other one stays published
        assert.is_true(doc.mine)
        assert.equal("other", dict:get(snapshot_key(conf) .. "|gen"))
      end)
    end

    it("are logged without the query or user info of their URL", function()
      local log = require "kong.plugins.kyorux-oidc.log"
      local real_err = log.err
      local logged = {}
      log.err = function(...) logged[#logged + 1] = log._message(...) end
      local conf = conf_for()
      conf.discovery_url = "https://user:pw-MARKER@idp.test/conf?sig=MARKER-" .. ngx.now()
      provider._request = function() return nil, "connection refused" end
      local doc = provider.discovery(conf)
      log.err = real_err
      assert.is_nil(doc)
      assert.is_true(#logged > 0)
      for _, msg in ipairs(logged) do
        assert.not_matches("MARKER", msg, nil, true)
      end
      -- #226: no path either
      assert.equal("https://idp.test", provider._loggable_url("https://a:b@idp.test/conf?x=1#f"))
      assert.equal("https://idp.test:8443", provider._loggable_url("https://idp.test:8443/secret-path/jwks"))
    end)
  end)

  describe("provider bodies", function()
    local read = provider._read_capped

    local function res(headers, parts, has_body)
      local i = 0
      return {
        headers = headers,
        has_body = has_body ~= false,
        body_reader = function()
          i = i + 1
          local p = parts[i]
          if p == nil then return nil end
          return p[1], p[2]
        end,
      }
    end

    local function client(last_error)
      return { sock = { last_error = last_error or false } }
    end

    it("accept complete chunked, fixed-length and close-delimited bodies", function()
      assert.equal("abcd", read(res({ ["Transfer-Encoding"] = "chunked" }, { { "ab" }, { "cd" } }), nil, client()))
      assert.equal("abcd", read(res({ ["Content-Length"] = "4" }, { { "ab" }, { "cd" } }), nil, client()))
      assert.equal("abcd", read(res({}, { { "ab" }, { "cd", "closed" } }), nil, client()))
      assert.equal("", read(res({}, {}, false), nil, client()))
    end)

    it("refuse a framed body cut by the close", function()
      local _, err = read(res({ ["Transfer-Encoding"] = "chunked" }, { { "ab" }, { nil, "closed" } }), nil, client())
      assert.equal("truncated response", err)
      _, err = read(res({ ["Content-Length"] = "4" }, { { "ab" }, { nil, "closed" } }), nil, client())
      assert.equal("truncated response", err)
    end)

    it("refuse a fixed-length body shorter than declared", function()
      local _, err = read(res({ ["Content-Length"] = "4" }, { { "ab" } }), nil, client())
      assert.equal("truncated response", err)
    end)

    it("refuse a close-delimited body whose read failed without the close", function()
      -- lua-resty-http reports a timeout there as a plain end
      local _, err = read(res({}, { { "ab" } }), nil, client("timeout"))
      assert.equal("timeout", err)
      _, err = read(res({}, { { "ab" } }), nil, client())
      assert.equal("truncated response", err)
    end)
  end)

  describe("introspection", function()
    local cjson = require "cjson"
    local introspection = require "kong.plugins.kyorux-oidc.introspection"
    local real_request = provider._request
    local real_lock = state.lock

    local function conf_and_token()
      ngx.ctx.plugin_id = "p-introspection"
      return {
        issuer = "https://idp.test", introspection_endpoint = "https://idp.test/introspect",
        client_id = "gw", client_secret = "s", client_auth_method = "client_secret_basic",
        ssl_verify = true, timeout = 5000, leeway = 0, audiences = { "api" },
        introspection_cache_ttl = 60, introspection_negative_ttl = 60, required_claims = {},
      }, "opaque-" .. ngx.now() .. "-" .. math.random(1e9)
    end

    local function active()
      return 200, cjson.encode({ active = true, aud = "api", exp = ngx.time() + 300 }), {}
    end

    after_each(function()
      provider._request = real_request
      state.lock = real_lock
    end)

    it("forgets a cached answer when an uncached call finds the token inactive (#228)", function()
      local conf, token = conf_and_token()
      local key = introspection._cache_key(conf, token)
      local dict = ngx.shared.kyorux_oidc
      -- cached while the TTLs were higher, with 20 s left
      assert.truthy(dict:safe_set(key, cjson.encode({ at = ngx.time(),
        doc = { active = true, aud = "api", exp = ngx.time() + 300 } }), 20))
      conf.introspection_cache_ttl, conf.introspection_negative_ttl = 0, 0
      provider._request = function() return 200, cjson.encode({ active = false }), {} end
      assert.is_nil(introspection.introspect(conf, token))
      -- raising the TTLs back cannot serve the earlier active answer
      conf.introspection_cache_ttl, conf.introspection_negative_ttl = 60, 60
      provider._request = function() error("the provider is not asked again") end
      assert.is_nil(introspection.introspect(conf, token))
      assert.is_false(cjson.decode(dict:get(key)).doc.active)
      -- for the time the earlier answer had left, no longer
      local left = dict:ttl(key)
      assert.truthy(left > 15 and left <= 20, "ttl " .. tostring(left))
    end)

    it("stores nothing when an uncached call finds the token inactive and nothing was cached (#228)", function()
      local conf, token = conf_and_token()
      local key = introspection._cache_key(conf, token)
      conf.introspection_cache_ttl, conf.introspection_negative_ttl = 0, 0
      provider._request = function() return 200, cjson.encode({ active = false }), {} end
      assert.is_nil(introspection.introspect(conf, token))
      assert.is_nil(ngx.shared.kyorux_oidc:get(key))
    end)

    it("keeps a call that started before the forgetting from caching its older answer (#228)", function()
      local conf, token = conf_and_token()
      local key = introspection._cache_key(conf, token)
      local dict = ngx.shared.kyorux_oidc
      -- an earlier answer, past this configuration's TTL but still stored:
      -- the caching call reads it and asks the provider
      assert.truthy(dict:safe_set(key, cjson.encode({ at = ngx.time() - 120,
        doc = { active = true, aud = "api", exp = ngx.time() + 300 } }), 60))
      local uncached = { introspection_cache_ttl = 0, introspection_negative_ttl = 0 }
      for k, v in pairs(conf) do
        if uncached[k] == nil then
          uncached[k] = v
        end
      end
      -- a caching request finds only that stale entry and asks; while it
      -- waits, a route with both TTLs 0 is told the token is inactive
      provider._request = function()
        provider._request = function() return 200, cjson.encode({ active = false }), {} end
        assert.is_nil(introspection.introspect(uncached, token))
        return active()
      end
      assert.truthy(introspection.introspect(conf, token))
      -- the older active answer was not cached over the inactive verdict
      assert.is_false(cjson.decode(dict:get(key)).doc.active)
    end)

    it("never caches an answer over one stored while it was asked, and takes no state", function()
      local conf, token = conf_and_token()
      local key = introspection._cache_key(conf, token)
      local dict = ngx.shared.kyorux_oidc
      local state_keys
      provider._request = function()
        state_keys = #ngx.shared[state.DICT]:get_keys(0)
        -- a later call stored the revocation while this one waited
        dict:safe_set(key, cjson.encode({ at = ngx.time(), doc = { active = false } }), 60)
        return active()
      end
      assert.truthy(introspection.introspect(conf, token))
      assert.is_false(cjson.decode(dict:get(key)).doc.active)
      -- its lease is in the cache, not in the state dictionary
      assert.equal(0, state_keys)
    end)

    it("never serves a cached active answer once introspection_cache_ttl is 0", function()
      local conf, token = conf_and_token()
      local key = introspection._cache_key(conf, token)
      -- stored before the TTL was lowered, by a worker whose clock is ahead
      ngx.shared.kyorux_oidc:safe_set(key, cjson.encode({ at = ngx.time() + 1,
        doc = { active = true, aud = "api", exp = ngx.time() + 300 } }), 60)
      conf.introspection_cache_ttl = 0
      local calls = 0
      provider._request = function()
        calls = calls + 1
        return 200, cjson.encode({ active = false }), {}
      end
      local doc = introspection.introspect(conf, token)
      assert.is_nil(doc)
      assert.equal(1, calls)
    end)

    it("reads the cache again when the lease cannot be taken", function()
      local conf, token = conf_and_token()
      local key = introspection._cache_key(conf, token)
      local calls = 0
      state.lock = function()
        -- another worker stored its answer right before this lease failed
        ngx.shared.kyorux_oidc:safe_set(key, cjson.encode({ at = ngx.time(),
          doc = { active = true, aud = "api", exp = ngx.time() + 300 } }), 60)
        return nil, "no memory"
      end
      provider._request = function()
        calls = calls + 1
        return active()
      end
      assert.truthy(introspection.introspect(conf, token))
      assert.equal(0, calls)
    end)

    it("marks the call as one that may be sent twice (#213)", function()
      local conf, token = conf_and_token()
      local seen
      provider._request = function(_, method, _, _, _, _, opts)
        seen = { method = method, opts = opts }
        return active()
      end
      assert.truthy(introspection.introspect(conf, token))
      assert.equal("POST", seen.method)
      assert.is_true(seen.opts.idempotent)
    end)

    it("caches the answer of a call that holds its lease", function()
      local conf, token = conf_and_token()
      provider._request = active
      assert.truthy(introspection.introspect(conf, token))
      local raw = ngx.shared.kyorux_oidc:get(introspection._cache_key(conf, token))
      assert.is_true(cjson.decode(raw).doc.active)
    end)

    it("never caches the answer of a call that could not take its lease", function()
      local conf, token = conf_and_token()
      state.lock = function() return nil, "no memory" end
      provider._request = active
      -- the answer serves this request only: a later verdict may already
      -- have expired, so nothing would show it was overtaken
      assert.truthy(introspection.introspect(conf, token))
      assert.is_nil(ngx.shared.kyorux_oidc:get(introspection._cache_key(conf, token)))
    end)

    -- #204: concurrent requests for one token, with the provider answering
    -- after a short delay; returns the results, the provider calls, the most
    -- calls in flight at once and the leases taken
    local function concurrent(conf, token, n, answer)
      local calls, in_flight, peak, leases = 0, 0, 0, 0
      provider._request = function()
        calls = calls + 1
        in_flight = in_flight + 1
        peak = math.max(peak, in_flight)
        ngx.sleep(0.1)
        in_flight = in_flight - 1
        return answer()
      end
      state.lock = function(...)
        leases = leases + 1
        return real_lock(...)
      end
      local threads, results = {}, {}
      for i = 1, n do
        threads[i] = ngx.thread.spawn(function()
          return introspection.introspect(conf, token)
        end)
      end
      for i = 1, n do
        local _, doc, kind = ngx.thread.wait(threads[i])
        results[i] = { doc = doc, kind = kind }
      end
      return results, calls, peak, leases
    end

    local function inactive()
      return 200, cjson.encode({ active = false }), {}
    end

    it("never makes requests for an active token wait for one another with a cache TTL of 0", function()
      local conf, token = conf_and_token()
      conf.introspection_cache_ttl = 0
      conf.introspection_negative_ttl = 5
      local results, calls, peak, leases = concurrent(conf, token, 8, active)
      for i = 1, 8 do
        assert.is_true(results[i].doc.active)
      end
      -- every request asked the provider itself, all at the same time
      assert.equal(8, calls)
      assert.equal(8, peak)
      assert.equal(0, leases)
      assert.is_nil(ngx.shared.kyorux_oidc:get(introspection._cache_key(conf, token)))
    end)

    it("still caches inactive answers for the negative TTL with a cache TTL of 0", function()
      local conf, token = conf_and_token()
      conf.introspection_cache_ttl = 0
      conf.introspection_negative_ttl = 5
      -- concurrent first requests each ask (bounded fan-out), without a lease
      local results, calls, _, leases = concurrent(conf, token, 4, inactive)
      for i = 1, 4 do
        assert.is_nil(results[i].doc)
        assert.equal(provider.INVALID, results[i].kind)
      end
      assert.equal(4, calls)
      assert.equal(0, leases)
      local raw = ngx.shared.kyorux_oidc:get(introspection._cache_key(conf, token))
      assert.is_false(cjson.decode(raw).doc.active)
      -- later requests are answered from the cache
      results, calls = concurrent(conf, token, 4, active)
      for i = 1, 4 do
        assert.equal(provider.INVALID, results[i].kind)
      end
      assert.equal(0, calls)
    end)

    it("never replaces a stored verdict with a late answer with a cache TTL of 0", function()
      local conf, token = conf_and_token()
      conf.introspection_cache_ttl = 0
      conf.introspection_negative_ttl = 60
      local key = introspection._cache_key(conf, token)
      local dict = ngx.shared.kyorux_oidc
      local stored = cjson.encode({ at = ngx.time(), doc = { active = false, by = "later" } })
      for _, answer in ipairs({ active, inactive }) do
        dict:delete(key)
        provider._request = function()
          -- a later call stored the revocation while this one waited
          dict:safe_set(key, stored, 60)
          return answer()
        end
        introspection.introspect(conf, token)
        assert.equal(stored, dict:get(key))
      end
    end)

    it("asks the provider on every request without a lease or a cache when both TTLs are 0", function()
      local conf, token = conf_and_token()
      conf.introspection_cache_ttl = 0
      conf.introspection_negative_ttl = 0
      for _, answer in ipairs({ active, inactive }) do
        local _, calls, peak, leases = concurrent(conf, token, 4, answer)
        assert.equal(4, calls)
        assert.equal(4, peak)
        assert.equal(0, leases)
        assert.is_nil(ngx.shared.kyorux_oidc:get(introspection._cache_key(conf, token)))
      end
    end)

    it("shares one call under the lease when active answers are cached", function()
      local conf, token = conf_and_token()
      conf.introspection_negative_ttl = 0
      local results, calls, peak, leases = concurrent(conf, token, 4, active)
      for i = 1, 4 do
        assert.is_true(results[i].doc.active)
      end
      assert.equal(1, calls)
      assert.equal(1, peak)
      assert.equal(4, leases)
      local raw = ngx.shared.kyorux_oidc:get(introspection._cache_key(conf, token))
      assert.is_true(cjson.decode(raw).doc.active)
    end)
  end)

  describe("provider bodies through lua-resty-http", function()
    local http = require "resty.http"

    -- lua-resty-http's own response reader on a bounded socket over the
    -- given raw chunks (then the given error, "closed" by default)
    local function response(chunks, final_err)
      local raw = fake_socket(chunks)
      if final_err then
        local receiveany = raw.receiveany
        function raw:receiveany(max)
          local data, err = receiveany(self, max)
          if not data and err == "closed" then
            return nil, final_err
          end
          return data, err
        end
      end
      local client = http.new()
      client.sock = bounded_socket.wrap(raw, ngx.now() + 5, 1000, 1024 * 1024)
      local res, err = client:read_response({ method = "GET", headers = {} })
      return res, err, client
    end

    local function body(chunks, final_err)
      local res, err, client = response(chunks, final_err)
      if not res then
        return nil, err
      end
      return provider._read_capped(res, nil, client)
    end

    it("accept chunk extensions, and a body before its trailer fields", function()
      assert.equal("{}", body({ "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n",
                                "1;name=value\r\n{\r\n1 ; x\r\n}\r\n0;last\r\n\r\n" }))
      assert.equal("{}", body({ "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n",
                                "2\r\n{}\r\n0\r\nX-Checksum: 1\r\n\r\n" }))
    end)

    it("accept complete bodies of each framing", function()
      assert.equal("{}", body({ "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}" }))
      assert.equal("{}", body({ "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n",
                                "2\r\n{}\r\n0\r\n\r\n" }))
      assert.equal("{}", body({ "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n{", "}" }))
    end)

    it("refuse bodies cut by the close", function()
      local _, err = body({ "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\n{}" })
      assert.equal("truncated response", err)
      _, err = body({ "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n", "2\r\n{}\r\n" })
      assert.equal("truncated response", err)
    end)

    it("refuse a close-delimited body whose read timed out", function()
      local _, err = body({ "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n{}  " }, "timeout")
      assert.equal("timeout", err)
    end)
  end)

  -- Kyorux (#209): the bounded socket checks the chunked framing, so a
  -- connection can go back to the pool after a chunked answer
  describe("chunked framing", function()
    local http = require "resty.http"
    local HEAD = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n"

    -- reads a chunked answer whose body arrives in the given reads (then the
    -- given error, "closed" by default) through lua-resty-http and the
    -- bounded socket, then releases the connection as provider calls do.
    -- Returns body, err, the wrapper and the raw socket.
    local function chunked(parts, opts)
      opts = opts or {}
      local reads = { opts.head or HEAD }
      for _, p in ipairs(parts) do reads[#reads + 1] = p end
      local raw = fake_socket(reads)
      local receiveany = raw.receiveany
      function raw:receiveany(max)
        if opts.sleep_at and #reads == opts.sleep_at then
          ngx.sleep(opts.sleep)
        end
        local data, err = receiveany(self, max)
        if not data and err == "closed" and opts.final_err then
          return nil, opts.final_err
        end
        return data, err
      end
      local client = http.new()
      client.sock = bounded_socket.wrap(raw, ngx.now() + (opts.deadline or 5), 1000,
                                        opts.max_bytes or 1024 * 1024)
      local res, err = client:read_response({ method = "POST", headers = {} })
      local data
      if res then
        data, err = provider._read_capped(res, nil, client)
      end
      if data then
        provider._release(client, res)
      else
        client:close()
      end
      return data, err, client.sock, raw
    end

    local function pooled(data, err, sock, raw)
      assert.is_nil(err)
      assert.is_true(sock.complete)
      assert.equal("", sock.buf)
      assert.is_true(raw.kept)
      assert.is_false(raw.closed)
      return data
    end

    local function refused(expected, data, err, _, raw)
      assert.is_nil(data)
      assert.equal(expected, err)
      assert.is_false(raw.kept)
      assert.is_true(raw.closed)
    end

    it("accepts a multi-chunk body and pools the connection", function()
      assert.equal("abcde", pooled(chunked({ "3\r\nabc\r\n2\r\nde\r\n0\r\n\r\n" })))
    end)

    it("accepts chunk extensions, uppercase hex and leading zeros", function()
      assert.equal("abc", pooled(chunked({ "3;a=1\r\nabc\r\n0 ; b=\"x;y\"\r\n\r\n" })))
      assert.equal("0123456789", pooled(chunked({ "000A\r\n0123456789\r\n000\r\n\r\n" })))
      assert.equal(string.rep("x", 26), pooled(chunked({ "1a\r\n" .. string.rep("x", 26) .. "\r\n0\r\n\r\n" })))
    end)

    it("accepts a body split anywhere across reads", function()
      assert.equal("abcde", pooled(chunked({ "3", "\r", "\nab", "c\r", "\n2\r\nde", "\r", "\n0\r", "\n", "\r", "\n" })))
    end)

    it("reads and drops trailer fields", function()
      assert.equal("{}", pooled(chunked({ "2\r\n{}\r\n0\r\nX-Checksum: 1\r\n\r\n" })))
      assert.equal("{}", pooled(chunked({ "2\r\n{}\r\n0\r\nA: 1\r\nB-c:2\r\nD: x y\r\n\r\n" })))
      assert.equal("{}", pooled(chunked({ "2\r\n{}\r\n0\r\nX-Empty:\r\n\r\n" })))
      assert.equal("{}", pooled(chunked({ "2\r\n{}\r\n0\r\nX-A", ": 1\r", "\nX-B: 2\r\n", "\r\n" })))
    end)

    it("checks the CRLF only at the end of a chunk larger than one read", function()
      local big = string.rep("a", 70000)
      assert.equal(big, pooled(chunked({ string.format("%x\r\n", #big), big:sub(1, 30000),
                                         big:sub(30001), "\r\n0\r\n\r\n" })))
    end)

    it("refuses data longer or shorter than its size", function()
      refused("malformed chunked body", chunked({ "3\r\nabcd\r\n0\r\n\r\n" }))
      refused("malformed chunked body", chunked({ "3\r\nab\r\n0\r\n\r\n" }))
    end)

    it("refuses a missing or wrong CRLF", function()
      refused("malformed chunked body", chunked({ "3\r\nabc0\r\n\r\n" }))
      refused("malformed chunked body", chunked({ "3\r\nabc\n0\r\n\r\n" }))
      refused("malformed chunked body", chunked({ "3\nabc\r\n0\r\n\r\n" }))
      refused("malformed chunked body", chunked({ "3\r\nabc\r\n0\n\n" }))
      refused("malformed chunked body", chunked({ "3\r\nabc\r\n0\r\nX-A: 1\n\r\n" }))
    end)

    it("refuses a chunk-size line that is not hex", function()
      refused("malformed chunked body", chunked({ "zz\r\nabc\r\n0\r\n\r\n" }))
      refused("malformed chunked body", chunked({ "0x3\r\nabc\r\n0\r\n\r\n" }))
      refused("malformed chunked body", chunked({ "-3\r\nabc\r\n0\r\n\r\n" }))
      refused("malformed chunked body", chunked({ " 3\r\nabc\r\n0\r\n\r\n" }))
      refused("malformed chunked body", chunked({ "\r\nabc\r\n0\r\n\r\n" }))
    end)

    it("refuses a chunk larger than what is left of the size limit", function()
      refused("response too large", chunked({ "400\r\n" }, { max_bytes = 1000 }))
      refused("response too large", chunked({ "100000000\r\n" }))
      refused("response too large", chunked({ "FFFFFFFF\r\n" }))
    end)

    it("refuses garbage after the last chunk", function()
      refused("malformed chunked body", chunked({ "2\r\n{}\r\n0\r\nHTTP/1.1 200 OK\r\n\r\n" }))
      refused("malformed chunked body", chunked({ "2\r\n{}\r\n0\r\n: no name\r\n\r\n" }))
    end)

    it("bounds the trailer section", function()
      refused("response line too long",
              chunked({ "2\r\n{}\r\n0\r\nX-A: " .. string.rep("a", bounded_socket.MAX_LINE) .. "\r\n\r\n" }))
      local lines = {}
      for i = 1, 20 do lines[i] = "X-Pad-" .. i .. ": " .. string.rep("p", 4000) .. "\r\n" end
      refused("response trailers too large", chunked({ "2\r\n{}\r\n0\r\n" .. table.concat(lines) .. "\r\n" }))
    end)

    it("refuses a body cut by the close", function()
      refused("truncated response", chunked({ "5\r\nab" }))
      refused("truncated response", chunked({ "2\r\n{}" }))
      refused("truncated response", chunked({ "2\r\n{}\r\n0\r\nX-A: 1\r\n" }))
      refused("truncated response", chunked({ "2\r\n{}\r\n0\r\n" }))
    end)

    it("refuses a body whose read timed out", function()
      refused("timeout", chunked({ "5\r\nab" }, { final_err = "timeout" }))
      refused("timeout", chunked({ "2\r\n{}\r\n0\r\nX-A: 1\r\n" }, { final_err = "timeout" }))
      -- the call's deadline passes while the trailers arrive
      refused("timeout", chunked({ "2\r\n{}\r\n0\r\n", "X-A: 1\r\n", "\r\n" },
                                 { deadline = 0.2, sleep_at = 2, sleep = 0.3 }))
    end)

    it("counts chunk-size lines against the size limit, not the header budget (#213)", function()
      -- 300 KB in 30,000 chunks of 10 bytes: 60 KB of size lines alone
      local doc, parts = {}, {}
      for i = 1, 30000 do
        local piece = string.format("%010d", i)
        doc[i] = piece
        parts[i] = "a\r\n" .. piece .. "\r\n"
      end
      parts[#parts + 1] = "0\r\n\r\n"
      local data = pooled(chunked({ table.concat(parts) }, { max_bytes = 512 * 1024 + bounded_socket.MAX_LINES_TOTAL }))
      assert.equal(table.concat(doc), data)
    end)

    it("reads a chunked answer that also carries Content-Length as chunked, and closes it (#213)", function()
      local data, err, sock, raw = chunked({ "2\r\n{}\r\n0\r\n\r\n" },
        { head = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nContent-Length: 99\r\n\r\n" })
      assert.is_nil(err)
      assert.equal("{}", data)
      assert.is_true(sock.complete)
      assert.is_false(raw.kept)
      assert.is_true(raw.closed)
      -- a Content-Length above the size cap does not matter either
      data = chunked({ "2\r\n{}\r\n0\r\n\r\n" },
        { head = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nContent-Length: 99999999\r\n\r\n" })
      assert.equal("{}", data)
    end)

    it("closes a connection with bytes after the end", function()
      local data, err, sock, raw = chunked({ "2\r\n{}\r\n0\r\n\r\nHTTP/1.1 200 OK\r\n" })
      assert.equal("{}", data)
      assert.is_nil(err)
      assert.is_true(sock.complete)
      assert.is_false(raw.kept)
      assert.is_true(raw.closed)
    end)

    it("closes a connection the answer asks to close", function()
      local data, _, sock, raw = chunked({ "2\r\n{}\r\n0\r\n\r\n" },
        { head = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n" })
      assert.equal("{}", data)
      assert.is_true(sock.complete)
      assert.is_false(raw.kept)
      assert.is_true(raw.closed)
    end)

    it("leaves Content-Length answers as they were", function()
      local data, err, _, raw = chunked({ "{}" }, { head = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n" })
      assert.equal("{}", data)
      assert.is_nil(err)
      assert.is_true(raw.kept)
      -- a chunk-like line in a fixed-length body is data
      data = chunked({ "0\r\n\r\n" }, { head = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\n" })
      assert.equal("0\r\n\r\n", data)
    end)
  end)

  -- Kyorux (#209): a provider whose answers are followed by trailer fields or
  -- stray bytes on a kept-alive connection; the second call on that
  -- connection must get its own answer, or a new connection
  describe("provider connection reuse", function()
    local threads = require "llthreads2.ex"
    local PORT = 16209

    -- serves the given raw answers in order, one per request, on as many
    -- connections as the client opens (served as their requests arrive);
    -- returns, per request, the number of the connection it arrived on.
    -- "!close!<bytes>" sends <bytes> and closes the connection; "!sleep!<s>"
    -- waits <s> seconds, then closes it. With `reset_idle`, like a proxy that
    -- drops idle connections, a request on a connection that already served
    -- one is not answered: the connection is closed ("r<n>" in the result).
    local function raw_provider(answers, reset_idle)
      local thread = threads.new({
        function(port, answers, reset_idle)
          local socket = require "socket"
          local server = assert((socket.tcp4 or socket.tcp)())
          server:settimeout(10)
          assert(server:setoption("reuseaddr", true))
          assert(server:bind("127.0.0.1", port))
          assert(server:listen())
          local served, used, conns = {}, 0, 0
          local open, ids, count = {}, {}, {}
          local function drop(c)
            for k, o in ipairs(open) do
              if o == c then table.remove(open, k) break end
            end
            c:close()
          end
          while used < #answers do
            local watch = { server }
            for _, c in ipairs(open) do watch[#watch + 1] = c end
            local ready = socket.select(watch, nil, 10)
            if #ready == 0 then break end
            for _, r in ipairs(ready) do
              if r == server then
                local c = server:accept()
                if c then
                  conns = conns + 1
                  ids[c], count[c] = conns, 0
                  c:settimeout(5)
                  open[#open + 1] = c
                end
              elseif used < #answers then
                local line = r:receive("*l")
                if not line then
                  drop(r)
                else
                  local len = 0
                  repeat
                    local h = r:receive("*l")
                    local n = h and h:lower():match("^content%-length:%s*(%d+)")
                    if n then len = tonumber(n) end
                  until not h or h == ""
                  if len > 0 then r:receive(len) end
                  if reset_idle and count[r] > 0 then
                    served[#served + 1] = "r" .. ids[r]
                    drop(r)
                  else
                    count[r] = count[r] + 1
                    used = used + 1
                    served[#served + 1] = ids[r]
                    local a = answers[used]
                    if a:sub(1, 7) == "!sleep!" then
                      -- holds the request past the caller's deadline, then closes
                      socket.sleep(tonumber(a:sub(8)))
                      drop(r)
                    elseif a:sub(1, 7) == "!close!" then
                      -- sends what follows (maybe nothing), then closes: an
                      -- idle connection the provider dropped as it was reused
                      if #a > 7 then r:send(a:sub(8)) end
                      drop(r)
                    else
                      r:send(a)
                    end
                  end
                end
              end
            end
          end
          for _, c in ipairs(open) do c:close() end
          server:close()
          return table.concat(served, ",")
        end,
      }, PORT, answers, reset_idle or false)
      local thr = thread:start()
      -- wait until it listens
      for _ = 1, 100 do
        local sock = ngx.socket.tcp()
        sock:settimeout(50)
        if sock:connect("127.0.0.1", PORT) then
          sock:close()
          break
        end
        ngx.sleep(0.02)
      end
      return thr
    end

    local conf = { timeout = 2000, ssl_verify = false }
    local uri = "http://127.0.0.1:" .. PORT .. "/introspect"
    -- introspection: the calls that may take a pooled connection (#213)
    local INTROSPECTION = { idempotent = true }

    local function chunked(body, tail)
      return "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n"
             .. string.format("%x\r\n", #body) .. body .. "\r\n0\r\n" .. (tail or "\r\n")
    end

    local function two_calls(first, second)
      -- the probe connection of raw_provider is the first one
      local thr = raw_provider({ first, second })
      local s1, b1 = provider._request(conf, "POST", uri, "token=a", {}, nil, INTROSPECTION)
      local s2, b2 = provider._request(conf, "POST", uri, "token=b", {}, nil, INTROSPECTION)
      local _, conns = thr:join()
      return s1, b1, s2, b2, conns
    end

    it("reuses the connection after a complete chunked answer", function()
      local _, b1, _, b2, conns = two_calls(chunked('{"active":true}'), chunked('{"active":false}'))
      assert.equal('{"active":true}', b1)
      assert.equal('{"active":false}', b2)
      assert.equal("2,2", conns)
    end)

    it("reuses the connection after trailer fields", function()
      local _, b1, _, b2, conns = two_calls(chunked('{"active":true}', "X-A: 1\r\nX-B: 2\r\n\r\n"),
                                            chunked('{"active":false}'))
      assert.equal('{"active":true}', b1)
      assert.equal('{"active":false}', b2)
      assert.equal("2,2", conns)
    end)

    it("never hands stray bytes after the end to the next call", function()
      local stray = "HTTP/1.1 200 OK\r\nContent-Length: 15\r\n\r\n{\"active\":true}"
      local _, b1, _, b2, conns = two_calls(chunked('{"active":false}', "\r\n" .. stray),
                                            chunked('{"active":false}'))
      assert.equal('{"active":false}', b1)
      assert.equal('{"active":false}', b2)
      assert.equal("2,3", conns)
    end)

    it("closes after a malformed chunked answer and the next call succeeds", function()
      local bad = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\n{}\r\n0\r\n\r\n"
      local s1, b1, _, b2, conns = two_calls(bad, chunked('{"active":false}'))
      assert.is_nil(s1)
      assert.equal("malformed chunked body", b1)
      assert.equal('{"active":false}', b2)
      assert.equal("2,3", conns)
    end)

    it("keeps reusing connections after Content-Length answers", function()
      local cl = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}"
      local _, b1, _, b2, conns = two_calls(cl, cl)
      assert.equal("{}", b1)
      assert.equal("{}", b2)
      assert.equal("2,2", conns)
    end)

    -- Kyorux (#213): one retry on a new connection when a pooled one was
    -- closed as it was reused, only for calls that may be sent twice
    describe("on a stale pooled connection", function()
      local CL = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}"
      local CL2 = "HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\n[42]"

      -- two calls with the given method / options; returns both results and
      -- the connection of each request the provider saw
      local function calls(answers, method, opts, deadline2)
        local thr = raw_provider(answers)
        local s1, b1 = provider.request(conf, method, uri, method == "POST" and "token=a" or nil, {}, nil, opts)
        local s2, b2 = provider.request(conf, method, uri, method == "POST" and "token=b" or nil, {},
                                        deadline2 and ngx.now() + deadline2, opts)
        local _, conns = thr:join()
        return s1, b1, s2, b2, conns
      end

      it("retries a GET (discovery, JWKS) on a new connection", function()
        local s1, b1, s2, b2, conns = calls({ CL, "!close!", CL2 }, "GET")
        assert.equal(200, s1)
        assert.equal("{}", b1)
        assert.equal(200, s2)
        assert.equal("[42]", b2)
        assert.equal("2,2,3", conns)
      end)

      it("retries introspection on a new connection", function()
        local _, _, s2, b2, conns = calls({ CL, "!close!", CL2 }, "POST", { idempotent = true })
        assert.equal(200, s2)
        assert.equal("[42]", b2)
        assert.equal("2,2,3", conns)
      end)

      it("never retries a POST that may not be sent twice (code exchange, refresh, revocation)", function()
        -- such a call always gets a new connection; if that one fails, it fails
        local _, _, s2, b2, conns = calls({ CL, "!close!" }, "POST")
        assert.is_nil(s2)
        assert.equal("closed", b2)
        assert.equal("2,3", conns)
      end)

      it("never gives a POST that may not be sent twice a pooled connection", function()
        local thr = raw_provider({ CL, CL2, CL2, CL })
        local s1 = provider.request(conf, "GET", uri, nil, {})
        local s2, b2 = provider.request(conf, "POST", uri, "code=c", {})
        local s3, b3 = provider.request(conf, "POST", uri, "grant_type=refresh_token", {})
        local s4 = provider.request(conf, "GET", uri, nil, {})
        local _, conns = thr:join()
        assert.equal(200, s1)
        assert.equal(200, s2)
        assert.equal("[42]", b2)
        assert.equal(200, s3)
        assert.equal("[42]", b3)
        assert.equal(200, s4)
        -- the GETs share connection 2; each POST had a new one
        assert.equal("2,3,4,2", conns)
      end)

      it("logs in after an idle pause behind a proxy that drops idle connections", function()
        local thr = raw_provider({ CL, CL2 }, true)
        -- discovery pools a connection, which the proxy then drops when used
        local s1 = provider.request(conf, "GET", uri, nil, {})
        local s2, b2 = provider.request(conf, "POST", uri, "grant_type=authorization_code&code=c", {})
        local _, conns = thr:join()
        assert.equal(200, s1)
        assert.equal(200, s2)
        assert.equal("[42]", b2)
        assert.equal("2,3", conns)
      end)

      it("logs a notice when a retry on a new connection succeeds", function()
        local log = require "kong.plugins.kyorux-oidc.log"
        local real_notice = log.notice
        local notices = {}
        log.notice = function(...) notices[#notices + 1] = table.concat({ ... }) end
        finally(function() log.notice = real_notice end)
        local thr = raw_provider({ CL, CL2 }, true)
        provider.request(conf, "GET", uri, nil, {})
        local s2, b2 = provider.request(conf, "GET", uri, nil, {})
        local _, conns = thr:join()
        assert.equal(200, s2)
        assert.equal("[42]", b2)
        assert.equal("2,r2,3", conns)
        assert.equal(1, #notices)
        assert.equal("pooled connection to the provider was closed by the peer (closed); retried on a new connection",
                     notices[1])
      end)

      it("never retries after bytes of the answer arrived", function()
        local _, _, s2, b2, conns = calls({ CL, "!close!HTTP/1.1 200 OK\r\n" }, "GET")
        assert.is_nil(s2)
        assert.equal("closed", b2)
        assert.equal("2,2", conns)
      end)

      it("never retries past the call's deadline", function()
        local _, _, s2, b2, conns = calls({ CL, "!sleep!0.8" }, "GET", nil, 0.4)
        assert.is_nil(s2)
        assert.equal("timeout", b2)
        assert.equal("2,2", conns)
      end)

      it("never retries a call on a new connection", function()
        local thr = raw_provider({ "!close!" })
        local s1, b1 = provider.request(conf, "GET", uri, nil, {})
        local _, conns = thr:join()
        assert.is_nil(s1)
        assert.equal("closed", b1)
        assert.equal("2", conns)
      end)
    end)
  end)

  describe("provider answers hardening (#226)", function()
    local http = require "resty.http"
    local real_new = http.new
    local conf = { ssl_verify = true, timeout = 1000 }

    after_each(function()
      http.new = real_new
    end)

    it("never takes a 1xx answer as the answer, and closes its connection", function()
      local closed, kept = 0, 0
      http.new = function()
        return {
          parse_uri = http.parse_uri,
          set_timeouts = function() end,
          set_timeout = function() end,
          connect = function() return true end,
          sock = { getreusedtimes = function() return 0 end },
          request = function() return { status = 103, headers = {}, has_body = false } end,
          close = function() closed = closed + 1 return true end,
          set_keepalive = function() kept = kept + 1 return true end,
        }
      end
      local status, err = provider.request(conf, "GET", "https://idp.test/jwks")
      assert.is_nil(status)
      assert.equal("unexpected interim response from the provider", err)
      assert.equal(1, closed)
      assert.equal(0, kept)
    end)

    it("accepts a JWKS only with an array of keys", function()
      local decode = require("kong.tools.cjson").decode_with_array_mt
      assert.truthy(provider._validate_jwks(decode('{"keys":[]}')))
      assert.truthy(provider._validate_jwks(decode('{"keys":[{"kty":"RSA"},{"kty":"EC"}]}')))
      assert.is_nil(provider._validate_jwks(decode('{"keys":{}}')))
      assert.is_nil(provider._validate_jwks(decode('{"keys":{"a":{"kty":"RSA"}}}')))
      assert.is_nil(provider._validate_jwks(decode('{"keys":"x"}')))
    end)

    it("keeps the previous snapshot when a document cannot be stored", function()
      local dict = ngx.shared.kyorux_oidc
      dict:set("doc226", "previous", 60)
      dict:set("doc226|gen", "g0", 60)
      local entry, err = provider._set_entry(dict, "doc226", { n = math.huge }, ngx.time(), 60)
      assert.is_nil(entry)
      assert.matches("cannot store the document", err, nil, true)
      assert.equal("previous", dict:get("doc226"))
      assert.equal("g0", dict:get("doc226|gen"))
      dict:delete("doc226")
      dict:delete("doc226|gen")
    end)

    it("keys documents by an unambiguous encoding of the TLS and proxy settings", function()
      local a = provider._tls_key({ ssl_verify = true, http_proxy = "http://p.test/a|b", https_proxy = "http://q.test" })
      local b = provider._tls_key({ ssl_verify = true, http_proxy = "http://p.test/a", https_proxy = "b|http://q.test" })
      assert.not_equal(a, b)
      assert.not_equal(provider._tls_key({ ssl_verify = true }), provider._tls_key({ ssl_verify = false }))
      assert.equal(provider._tls_key({ ssl_verify = true }), provider._tls_key({ ssl_verify = true }))
    end)
  end)
end)
