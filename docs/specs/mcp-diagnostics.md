# MCP diagnostics pilot

The pilot helps an operator inspect a single self-managed gateway from an MCP
client. Run the companion locally over stdio, on demand, with a gateway Admin
API origin configured by the operator and a dedicated read-only token. Keep it
outside the gateway process and its release artifacts during the pilot.

## First workflow

The `inspect_route` tool accepts one route name or UUID. It returns a bounded
view of the route, its attached service, relevant plugin attachments and the
target health reported by the node that answered each page (behind a load
balancer, pages can come from different nodes). The tool uses these Admin
API reads.

1. Read `/routes/{route}`, then read `/services/{service_id}` when the route
   has a service. Return IDs, names, protocols and service timeout values.
   Treat upstream hostnames and target addresses as infrastructure data and
   omit them from pilot responses.
2. Read route and service plugin collections and the global entries from the
   plugin inventory. Return plugin name, scope and enabled state. Label the
   result as configuration inventory. Runtime selection can also depend on
   request context, consumer and plugin precedence.
3. If the service host matches a configured upstream, read
   `/upstreams/{upstream}/health` and summarize target counts by health state
   with the observation time. A missing upstream means the service uses a
   direct host or that its upstream could not be resolved. Distinguish it
   from an upstream with zero targets and an unavailable health endpoint.

## Second workflow

Add `summarize_route_errors` after the route inspection works in database and
DB-less modes. Accept a route and a short time window. Use the existing
operator-configured metrics source to report request and 5xx counts, the 5xx
rate, observation window and sample coverage. Query response counters with
fixed templates and match the configured job and workspace plus the route
and service labels. Split the breakdown by HTTP status and response origin.
The `service` label means the request was proxied and the final response had
that status; a response-phase plugin can still have rewritten it. The
`kong` label means the gateway generated the response and can still reflect
an upstream failure such as a connection error or timeout. Return
`metrics_unavailable` when the source or route-level telemetry is missing.
Sparse series are partial observations. Zero errors requires observed traffic
and enough data for the requested window.

## Access and data handling

- Allow only the GET paths needed by the tools. Encode each validated path
  segment. Use one configured origin, verify TLS and reject redirects.
  Follow pagination using locally constructed paths and bounded offsets.
- Use a dedicated token with role `ro`. Load it from process secret
  configuration. Apply request deadlines, response size limits and a cap on
  pages per tool call. Indicate truncation in the result.
- Project results onto explicit field lists. Keep plugin configuration,
  credential values, headers, raw upstream response bodies and tokens out
  of both tool results and logs. Use stable error reasons and send
  operational diagnostics to stderr. Reserve stdout for MCP messages.
- Keep the service standalone. A gateway plugin that enforces policies for
  arbitrary MCP servers, remote MCP transport and any managed offering are
  separate scope decisions.

## Pilot acceptance

- Exercise tool discovery and invocation through a real MCP client against
  synthetic gateways in PostgreSQL and DB-less modes.
- Verify that missing routes, plugin pagination, direct service hosts,
  disabled health checks and unavailable metrics produce distinct results.
- Verify the outbound request inventory and demonstrate that a dedicated
  read-only token is rejected by a write endpoint on an isolated test
  gateway. Seed secret-shaped values in plugin configuration and check that
  results and logs omit them.
- Have operators try route inspection and 5xx triage with their normal
  incidents in mind. Record which questions they could answer and which
  required additional evidence.

## Platform knowledge and expansion

Keep diagnostic knowledge in versioned runbooks. Each guide identifies the
system and evidence that can support a conclusion. The companion exposes a
fixed catalog as MCP resources, with a read-only tool for clients that do
not display resources. Guidance is reference material and does not describe
the live state of an installation.

| Area | Current evidence | Next live evidence to validate |
| --- | --- | --- |
| Gateway routes, plugins and upstreams | Bounded Admin API reads | Request-level correlation and per-node health history |
| Traffic and errors | Route counts by response source from Prometheus | Coverage and history across approved deployments |
| Admin API and deployment | Admin API errors and operational guide | Rollout revision, readiness and sanitized gateway audit records |
| KyUI and identity | Access and session audit guide | A scoped read-only KyUI audit interface and provider-side correlation where available |
| Kubernetes and PostgreSQL | Deployment troubleshooting guide | Approved read-only readiness and revision evidence |

Add a connector for a bounded incident workflow at a time. Verify operator
scope, allowed fields and missing-data behavior before connecting a live
source. A connector never borrows gateway credentials to access another
system. Evaluation cases capture expected observations and unsupported
conclusions separately from network and protocol tests.
