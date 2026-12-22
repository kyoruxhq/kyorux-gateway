require "kong.observability.otlp.proto"
local helpers = require "spec.helpers"
local pb = require "pb"


for _, strategy in helpers.each_strategy() do
  describe("opentelemetry server span status #" .. strategy, function()
    local mock_traces

    lazy_setup(function()
      pb.option("enum_as_value")
      pb.option("no_default_values")

      local bp = assert(helpers.get_db_utils(strategy, {
        "services",
        "routes",
        "plugins",
      }, { "opentelemetry", "post-function" }))

      local port = helpers.get_available_port()
      local service = assert(bp.services:insert {
        host = helpers.mock_upstream_host,
        port = helpers.mock_upstream_port,
      })

      for _, path in ipairs({ "/enabled", "/default" }) do
        local route = assert(bp.routes:insert {
          service = service,
          paths = { path },
          strip_path = true,
        })

        assert(bp.plugins:insert {
          name = "opentelemetry",
          route = route,
          config = {
            traces_endpoint = "http://127.0.0.1:" .. port,
            set_server_span_status_on_5xx = path == "/enabled" or nil,
            queue = { max_batch_size = 10, max_coalescing_delay = 0.1 },
          },
        })
      end

      assert(bp.plugins:insert {
        name = "post-function",
        config = {
          access = { [[
            local path = kong.request.get_path()
            if path == "/enabled/exception" then
              local span = kong.tracing.get_root_span()
              span:record_error("test exception")
              span:set_status(2)
              return kong.response.exit(404, "not found")
            end
            if path == "/enabled/handled-error" then
              kong.tracing.get_root_span():set_status(1)
              return kong.response.exit(503, "unavailable")
            end
          ]] },
        },
      })

      assert(helpers.start_kong({
        database = strategy,
        nginx_conf = "spec/fixtures/custom_nginx.template",
        plugins = "opentelemetry,post-function",
        tracing_instrumentations = "router",
        tracing_sampling_rate = 1,
      }))
      mock_traces = helpers.http_mock(port, { timeout = 5 })
    end)

    lazy_teardown(function()
      if mock_traces then
        mock_traces("close", true)
      end
      helpers.stop_kong()
      pb.option("enum_as_name")
    end)

    local cases = {
      { "leaves status unset for 2xx", "/enabled/status/200", 200 },
      { "leaves status unset for 4xx", "/enabled/status/404", 404 },
      { "sets ERROR for 5xx", "/enabled/status/503", 503, 2 },
      { "leaves status unset for 5xx by default", "/default/status/503", 503 },
      { "preserves the status recorded for an exception", "/enabled/exception", 404, 2 },
      { "preserves an explicit OK status for 5xx", "/enabled/handled-error", 503, 1 },
    }

    for _, case in ipairs(cases) do
      it(case[1], function()
        local client = assert(helpers.proxy_client())
        local res = assert(client:get(case[2]))
        assert.res_status(case[3], res)
        client:close()

        local lines, body = mock_traces()
        assert(lines, body)
        local decoded = assert(pb.decode("opentelemetry.proto.collector.trace.v1.ExportTraceServiceRequest", body))
        local spans = decoded.resource_spans[1].scope_spans[1].spans
        local span = spans[1]
        assert.equal("kong", span.name)
        assert.equal(2, span.kind) -- SERVER
        assert.equal(case[4], span.status and span.status.code)

        local attributes = {}
        for _, attr in ipairs(span.attributes) do
          attributes[attr.key] = attr.value.int_value
        end
        assert.equal(case[3], attributes["http.status_code"])
        assert.equal("kong.router", spans[2].name)
        assert.is_nil(spans[2].status)
      end)
    end
  end)
end
