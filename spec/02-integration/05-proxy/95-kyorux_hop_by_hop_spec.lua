-- Kyorux: headers listed in Connection are removed before plugins run, so
-- headers that the gateway or a plugin sets for the upstream are kept; framing
-- headers are left to nginx.

local helpers = require "spec.helpers"
local cjson = require "cjson"


local KEY = "kyorux-hop-by-hop-key"


for _, strategy in helpers.each_strategy() do

describe("Kyorux hop-by-hop request headers [#" .. strategy .. "]", function()

  local client

  lazy_setup(function()
    -- dbless: the blueprint collects the entities and start_kong writes them
    -- to a declarative file
    local bp = helpers.get_db_utils(strategy, {
      "routes", "services", "consumers", "plugins", "keyauth_credentials",
      "acls",
    })

    local service = assert(bp.services:insert {
      url = helpers.mock_upstream_url,
    })

    local anonymous = assert(bp.consumers:insert { username = "anonymous" })
    local alice = assert(bp.consumers:insert { username = "alice" })
    assert(bp.keyauth_credentials:insert {
      key = KEY,
      consumer = { id = alice.id },
    })

    local route = assert(bp.routes:insert {
      paths = { "/hbh" },
      service = { id = service.id },
    })
    assert(bp.plugins:insert {
      name = "key-auth",
      route = { id = route.id },
      config = { anonymous = anonymous.id },
    })
    -- a plugin that rewrites the request body: the gateway sends a new body
    -- and must frame it, whatever the client lists in Connection
    local body_route = assert(bp.routes:insert {
      paths = { "/hbh-body" },
      service = { id = service.id },
    })
    assert(bp.plugins:insert {
      name = "request-transformer",
      route = { id = body_route.id },
      config = { add = { body = { "added:1" } } },
    })

    -- groups an authenticated consumer belongs to (X-Consumer-Groups)
    assert(bp.acls:insert { consumer = { id = alice.id }, group = "admins" })
    local acl_route = assert(bp.routes:insert {
      paths = { "/hbh-acl" },
      service = { id = service.id },
    })
    assert(bp.plugins:insert {
      name = "key-auth",
      route = { id = acl_route.id },
    })
    assert(bp.plugins:insert {
      name = "acl",
      route = { id = acl_route.id },
      config = { allow = { "admins" } },
    })

    assert(bp.routes:insert {
      hosts = { "hbh-host.test" },
      paths = { "/by-host" },
      service = { id = service.id },
    })
    -- a global plugin that sets a header in the rewrite phase, before the
    -- access phase of the route plugins
    assert(bp.plugins:insert {
      name = "pre-function",
      config = {
        rewrite = { "kong.service.request.set_header('X-Set-In-Rewrite', 'rewrite-value')" },
      },
    })
    assert(bp.plugins:insert {
      name = "request-transformer",
      route = { id = route.id },
      config = { add = { headers = { "X-Added-By-Plugin:plugin-value" } } },
    })

    assert(helpers.start_kong({
      database = strategy,
      -- the fixtures template adds the mock upstream used above
      nginx_conf = "spec/fixtures/custom_nginx.template",
    }))
  end)

  lazy_teardown(function()
    helpers.stop_kong()
  end)

  before_each(function()
    client = helpers.proxy_client()
  end)

  after_each(function()
    if client then
      client:close()
    end
  end)


  local function upstream_headers(headers, path)
    local res = assert(client:send {
      method = "GET",
      path = path or "/hbh/request",
      headers = headers,
    })
    local body = assert.res_status(200, res)
    return cjson.decode(body).headers
  end


  it("keeps the headers set for an anonymous consumer", function()
    local headers = upstream_headers {
      ["Connection"] = "X-Anonymous-Consumer, X-Consumer-Username",
      ["X-Anonymous-Consumer"] = "true",
    }

    assert.equal("true", headers["x-anonymous-consumer"])
    assert.equal("anonymous", headers["x-consumer-username"])
  end)

  it("keeps the identity headers of an authenticated consumer", function()
    local headers = upstream_headers {
      ["Connection"] = "X-Consumer-ID, X-Consumer-Username, X-Credential-Identifier",
      ["apikey"] = KEY,
    }

    assert.equal("alice", headers["x-consumer-username"])
    assert.is_string(headers["x-consumer-id"])
    assert.is_string(headers["x-credential-identifier"])
    assert.is_nil(headers["x-anonymous-consumer"])
  end)

  it("keeps a header another plugin adds", function()
    local headers = upstream_headers {
      ["Connection"] = "X-Added-By-Plugin",
      ["X-Added-By-Plugin"] = "client-value",
    }

    -- the client value is hop-by-hop and removed before the plugins run, so
    -- request-transformer `add` sets its own value
    assert.equal("plugin-value", headers["x-added-by-plugin"])
  end)

  it("keeps a header a global plugin sets in the rewrite phase", function()
    local headers = upstream_headers {
      ["Connection"] = "X-Set-In-Rewrite",
    }

    assert.equal("rewrite-value", headers["x-set-in-rewrite"])
  end)

  it("keeps trailers negotiation when the client lists TE", function()
    local headers = upstream_headers {
      ["Connection"] = "TE",
      ["TE"] = "trailers",
    }

    assert.equal("trailers", headers["te"])
  end)

  it("routes by Host when the client lists Host", function()
    local headers = upstream_headers({
      ["Connection"] = "Host",
      ["Host"] = "hbh-host.test",
    }, "/by-host/request")

    assert.is_table(headers)
  end)

  it("removes a listed header past the request header limit", function()
    local request = {
      ["Connection"] = "X-Foo",
      ["X-Foo"] = "remove-me",
    }
    for i = 1, 120 do
      request["X-Pad-" .. i] = "pad"
    end

    local headers = upstream_headers(request)

    assert.is_nil(headers["x-foo"])
  end)

  it("still removes the headers the client lists in Connection", function()
    local headers = upstream_headers {
      ["Connection"] = "X-Foo, X-Bar",
      ["X-Foo"] = "remove-me",
      ["X-Bar"] = "remove-me",
      ["X-Baz"] = "keep-me",
    }

    assert.is_nil(headers["x-foo"])
    assert.is_nil(headers["x-bar"])
    assert.equal("keep-me", headers["x-baz"])
  end)

  it("removes the headers listed in every Connection header", function()
    local headers = upstream_headers {
      ["Connection"] = { "X-Foo", "X-Bar" },
      ["X-Foo"] = "remove-me",
      ["X-Bar"] = "remove-me",
    }

    assert.is_nil(headers["x-foo"])
    assert.is_nil(headers["x-bar"])
  end)

  it("removes a listed header before the authentication plugin runs", function()
    -- the plugin does not see a header listed in Connection, so the request
    -- uses the anonymous consumer
    local headers = upstream_headers {
      ["Connection"] = "apikey",
      ["apikey"] = KEY,
    }

    assert.equal("true", headers["x-anonymous-consumer"])
    assert.equal("anonymous", headers["x-consumer-username"])
  end)

  it("keeps the anonymous consumer header with mixed case, spaces and other tokens", function()
    for _, connection in ipairs {
      "keep-alive,  x-ANONYMOUS-consumer ",
      "Upgrade, X-Anonymous-Consumer",
      -- last: the gateway closes the client connection after this one
      "close, X-Anonymous-Consumer",
    } do
      local headers = upstream_headers {
        ["Connection"] = connection,
      }

      assert.equal("true", headers["x-anonymous-consumer"], connection)
    end
  end)

  it("keeps the groups of an authenticated consumer", function()
    local headers = upstream_headers({
      ["Connection"] = "X-Consumer-Groups, X-Consumer-ID",
      ["apikey"] = KEY,
    }, "/hbh-acl/request")

    assert.equal("admins", headers["x-consumer-groups"])
    assert.is_string(headers["x-consumer-id"])
  end)

  it("leaves the framing headers of a rewritten body to nginx", function()
    for _, connection in ipairs {
      "Content-Length",
      "Transfer-Encoding, Content-Length",
    } do
      local res = assert(client:send {
        method = "POST",
        path = "/hbh-body/request",
        headers = {
          ["Connection"] = connection,
          ["Content-Type"] = "application/x-www-form-urlencoded",
        },
        body = "client=1",
      })
      local json = cjson.decode(assert.res_status(200, res))

      assert.equal("1", json.post_data.params.client, connection)
      assert.equal("1", json.post_data.params.added, connection)
      assert.equal(tostring(#json.post_data.text), json.headers["content-length"], connection)
    end
  end)

end)

end
