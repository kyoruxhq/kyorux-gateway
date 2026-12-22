local key_utils = require "kong.plugins.proxy-cache.cache_key"
local random_string = require("kong.tools.rand").random_string
local uuid = require("kong.tools.uuid").uuid
local sha256_hex = require("kong.tools.sha256").sha256_hex


describe("prefix_uuid", function()
  local consumer1_uuid = uuid()
  local consumer2_uuid = uuid()
  local route1_uuid = uuid()
  local route2_uuid = uuid()

  it("returns distinct prefixes for a consumer on different routes", function()
    local prefix1 = assert(key_utils.prefix_uuid(consumer1_uuid, route1_uuid))
    local prefix2 = assert(key_utils.prefix_uuid(consumer1_uuid, route2_uuid))

    assert.not_equal(prefix1, prefix2)
    assert.not_equal("default", prefix1)
    assert.not_equal("default", prefix2)
  end)

  it("returns distinct prefixes for different consumers on a route", function()
    local prefix1 = assert(key_utils.prefix_uuid(consumer1_uuid, route1_uuid))
    local prefix2 = assert(key_utils.prefix_uuid(consumer2_uuid, route1_uuid))

    assert.not_equal(prefix1, prefix2)
    assert.not_equal("default", prefix1)
    assert.not_equal("default", prefix2)
  end)

  it("returns the same prefix for a route with no consumer", function()
    local prefix1 = assert(key_utils.prefix_uuid(nil, route1_uuid))
    local prefix2 = assert(key_utils.prefix_uuid(nil, route1_uuid))

    assert.equal(prefix1, prefix2)
    assert.not_equal("default", prefix1)
  end)

  it("returns a consumer-specific prefix for routes", function()
    local prefix1 = assert(key_utils.prefix_uuid(nil, route1_uuid))
    local prefix2 = assert(key_utils.prefix_uuid(consumer1_uuid, route1_uuid))

    assert.not_equal(prefix1, prefix2)
  end)

  describe("returns 'default' if", function()
    it("no consumer_id, api_id, or route_id was given", function()
      assert.equal("default", key_utils.prefix_uuid())
    end)
    it("only consumer_id was given", function()
      assert.equal("default", key_utils.prefix_uuid(consumer1_uuid))
    end)
  end)

  describe("does not return 'default' if", function()
    it("route_id is non-nil", function()
      assert.not_equal("default", key_utils.prefix_uuid(nil, route1_uuid))
    end)
  end)
end)

describe("Kyorux identity cache keys", function()
  local route = uuid()
  local consumer = { id = uuid() }

  local function key(identity, conf, authorization)
    return assert(key_utils.build_cache_key(nil, route, "GET", "/me", {}, {},
                                           conf or {}, identity, authorization))
  end

  it("uses unambiguous credential and consumer components", function()
    local first = assert(key_utils.identity_key({ id = "a:b" }, { id = "c" }, nil, {}))
    local second = assert(key_utils.identity_key({ id = "a" }, { id = "b:c" }, nil, {}))
    assert.not_equal(key(first), key(second))
    assert.not_equal(key(first), key(assert(key_utils.identity_key(nil, { id = "c" }, nil, {}))))
  end)

  it("requires a stable credential identifier even with a consumer", function()
    assert.is_nil(key_utils.identity_key(consumer, {}, nil, {}))
    assert.is_nil(key_utils.identity_key(nil, { id = "" }, nil, {}))
    assert.is_nil(key_utils.identity_key(nil, { id = "issuer|", issuer = "issuer" }, nil, {}))
    assert.is_nil(key_utils.identity_key(nil, nil, { "staff" }, {}))
  end)

  it("includes the authenticated end user and scopes", function()
    local credential = { id = uuid() }
    local first = assert(key_utils.identity_key(consumer, credential, nil,
      { oauth2_userid = "alice", oauth2_scope = "read" }))
    local second = assert(key_utils.identity_key(consumer, credential, nil,
      { oauth2_userid = "bob", oauth2_scope = "read" }))
    local third = assert(key_utils.identity_key(consumer, credential, nil,
      { oauth2_userid = "alice", oauth2_scope = "write" }))
    assert.not_equal(key(first), key(second))
    assert.not_equal(key(first), key(third))
  end)

  it("uses a separate key when cache policy changes", function()
    local identity = assert(key_utils.identity_key(nil, { id = "credential" }, nil, {}))
    assert.not_equal(key(identity, {}, true), key(identity, {}, false))
    assert.not_equal(key(identity), key(identity, { respect_authorization = false }))
    assert.not_equal(key(identity), key(identity, { cache_set_cookie = true }))
    assert.not_equal(key(identity), key(identity, { cache_control = true }))
  end)

  it("uses stable anonymous keys in a new namespace", function()
    local anonymous = assert(key_utils.identity_key(nil, nil, nil, {}))
    local current = key(anonymous)
    assert.equal(current, key(assert(key_utils.identity_key(nil, nil, nil, {}))))
    assert.not_equal(current, assert(sha256_hex(route .. "|GET|/me||")))
    assert.not_equal(current, key(assert(key_utils.identity_key(consumer, nil, nil, {}))))
  end)
end)

describe("params_key", function()
  it("defaults to all", function()
    assert.equal("a=1:b=2", key_utils.params_key({a = 1, b = 2},{}))
  end)

  it("empty query_string returns empty", function()
    assert.equal("", key_utils.params_key({},{}))
  end)

  it("empty query_string returns empty with vary query_params", function()
    assert.equal("", key_utils.params_key({},{"a"}))
  end)

  it("sorts the arguments", function()
    for i = 1, 100 do
      local s1 = "a" .. random_string()
      local s2 = "b" .. random_string()
      assert.equal(s1.."=1:".. s2 .. "=2", key_utils.params_key({[s2] = 2, [s1] = 1},{}))
    end
  end)

  it("uses only params specified in vary", function()
    assert.equal("a=1", key_utils.params_key({a = 1, b = 2},
                   {vary_query_params = {"a"}}))
  end)

  it("deals with multiple params with same name", function()
    assert.equal("a=1,2", key_utils.params_key({a = {1, 2}},
                   {vary_query_params = {"a"}}))
    end)

  it("deals with multiple params with same name and sorts", function()
    assert.equal("a=1,2", key_utils.params_key({a = {2, 1}},
                   {vary_query_params = {"a"}}))
    end)

  it("discards params in config that are not in the request", function()
    assert.equal("a=1,2:b=2", key_utils.params_key({a = {1, 2}, b = 2},
                   {vary_query_params = {"a", "b", "c"}}))
    end)
end)

describe("headers_key", function()
  it("defaults to none", function()
    assert.equal("", key_utils.headers_key({a = 1, b = 2},{}))
  end)

  it("sorts the arguments", function()
    for i = 1, 100 do
      local s1 = "a" .. random_string()
      local s2 = "b" .. random_string()
      assert.equal(s1.."=1:".. s2 .. "=2", key_utils.params_key({[s2] = 2, [s1] = 1},
                     {vary_headers = {"a", "b"}}))
    end
  end)

  it("uses only params specified in vary", function()
    assert.equal("a=1", key_utils.headers_key({a = 1, b = 2},
                   {vary_headers = {"a"}}))
  end)

  it("deals with multiple params with same name", function()
    assert.equal("a=1,2", key_utils.headers_key({a = {1, 2}},
                   {vary_headers = {"a"}}))
    end)

  it("deals with multiple params with same name and sorts", function()
    assert.equal("a=1,2", key_utils.headers_key({a = {2, 1}},
                   {vary_headers = {"a"}}))
    end)

  it("discards params in config that are not in the request", function()
    assert.equal("a=1,2:b=2", key_utils.headers_key({a = {1, 2}, b = 2},
                   {vary_headers = {"a", "b", "c"}}))
  end)
end)
