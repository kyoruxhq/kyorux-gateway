# Kyorux MCP diagnostics pilot

This standalone stdio companion exposes three read-only MCP tools for a gateway
operated by the caller. See the [pilot spec](../../docs/specs/mcp-diagnostics.md)
for the scope and acceptance criteria.

| Tool | Output |
| --- | --- |
| `inspect_route` | Route and service identity, plugin attachment inventory, service timeouts, and current target health counts when an upstream is configured. |
| `summarize_route_errors` | Estimated request counts and 5xx errors by response source and status code for a window of up to 60 minutes. Defaults to five minutes. |
| `get_runbook` | Reviewed guidance on traffic, gateway routing and plugins, Admin API and deployments, or KyUI access and audit. Also available as MCP resources. |

A gateway response can originate from its own processing or reflect an upstream
connection failure or timeout. An upstream response means the request was proxied
and the final response had that status: usually the configured service returned
it, but a response-phase plugin can rewrite the status. The tool uses the
exporter response source label and leaves root cause unconfirmed. It reports
missing or sparse evidence and excludes requests for which the exporter did not
attribute a route. The exporter creates a series on its first increment, and
`increase()` has no zero baseline, so the first errors of a new series do not
count, and samples cannot tell such a series from an existing counter that
returns after a scrape gap. Counts therefore use `increase()` only. When a
series has no sample in the hour before the window, the result is `partial`
(`series_created_in_window`) and `new_series` gives, per code and source, the
series' last value as an upper bound (`at_most`) of the errors it may add.
A `partial` status always means the estimate excludes some series: those in
`new_series`, or series with insufficient samples. The 5xx ratio is withheld
and `estimated_5xx` is a lower bound (null when it is zero).

## Known limitations (pilot)

- **Coverage.** Two samples anywhere in the window count as coverage for the
  whole window. The result does not report the observed span, scrape gaps or
  replicas that were not scraped.
- **Labels.** Route and service labels come from the current Admin API. If the
  route was renamed or moved to another service during the window, its earlier
  series are not selected.
- **Health pages.** Behind a load-balanced Admin API origin, health pages can
  come from different nodes; each page carries its `node_id`, but the tool
  does not reject mixed pages yet.
- **Health failures.** A failure on `/upstreams/{name}` discards the whole
  inspection (a 404 there means `no_configured_upstream`). A failure on
  `/health` keeps it as `health_unavailable`, except 401 and 403, which abort it
  as `source_access_denied`. Targets without health fields are counted as
  `UNKNOWN`.

## Run from an MCP client

Run `npm ci --ignore-scripts` in this directory using Node.js 22 or later.
Configure the client to launch `node /absolute/path/to/server.mjs` and provide
the following environment variables through the client's secret or process
configuration.

| Variable | Use |
| --- | --- |
| `KYORUX_MCP_ADMIN_ORIGIN` | HTTPS origin for one gateway Admin API. Supply only scheme, host and port. |
| `KYORUX_MCP_ADMIN_TOKEN` | Dedicated Admin API token with role `ro`. |
| `KYORUX_MCP_PROMETHEUS_ORIGIN` | Optional HTTPS origin for the operator's Prometheus query API. Use a private endpoint accessible to the process. |
| `KYORUX_MCP_PROMETHEUS_JOB` | Exact scrape job label for the same gateway deployment. Required with Prometheus. |
| `KYORUX_MCP_PROMETHEUS_WORKSPACE` | Exact workspace label. Set an empty value only if the exporter uses an empty label. Required with Prometheus. |
| `KYORUX_MCP_ALLOW_HTTP` | Set to `1` only for loopback or an isolated test network. |

The metrics tool requires the default `kong_http_requests_total` counter and
`status_code_metrics` enabled on the gateway. Prometheus extrapolates counts
over the requested window. Counts may be fractional. The tool withholds the
5xx ratio when series have insufficient samples and reports missing metrics
separately from a window with observed traffic and zero errors.

The companion fetches the gateway data only through fixed GET paths and sends
the Admin API token only to the configured Admin API origin. Outputs go to the
MCP client and can be shared with its model. They include route and service
names, the names of attached plugins, timeout values, health counts and
traffic totals. Plugin configuration, credentials and raw upstream payloads
stay out of tool outputs. Use a trusted MCP client and limit the sources to
the gateway and metrics this operator is authorized to inspect.

The guides provide platform context. Live data access covers the gateway
Admin API and optional Prometheus. KyUI audit, identity providers,
Kubernetes, PostgreSQL and log-store evidence come from the operator during
this pilot.

Run `npm test` to exercise tools and resources over stdio with synthetic
servers, and `node promql/render.mjs > test.yml && promtool test rules
test.yml` to evaluate the PromQL against timestamped samples (CI runs both). Use the [diagnostic evaluation cases](evals/README.md) to assess the
answers of an assistant connected to this companion.
