# Routes, plugins and upstreams

Use inspect_route with an exact route name or UUID. Confirm the attached service,
timeouts, plugin attachment inventory and target health.

- A route can lack an attached service. A plugin or other configured behavior
  can handle it. Check the relevant route configuration.
- A service without a matching configured upstream connects directly to its
  configured host. The tool has no managed target-health inventory for it.
- The plugin inventory shows global, route and service attachments. Effective
  execution can depend on request context, consumer and plugin precedence.
  Treat a truncated inventory as partial.
- Health is sampled from the gateway node that answered each page; behind a
  load balancer, pages can come from different nodes. Keep zero targets,
  health checks disabled, DNS errors and an unavailable health endpoint
  distinct. Compare nodes if the deployment has several replicas.

For a route match dispute, ask for a sanitized request method, route and host
label from the operator. Avoid collecting secrets, raw authorization headers
or full plugin configuration.

Source contracts in kong/api/routes/plugins.lua and kong/api/routes/upstreams.lua.
