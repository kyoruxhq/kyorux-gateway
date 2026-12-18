# HTTP 5xx triage

Start with the exact gateway, route and UTC time window. Use inspect_route for
the current service, policy attachments and target health. Use
summarize_route_errors for the requested window. The two observations have
different timestamps and support different conclusions.

| Evidence | Interpretation |
| --- | --- |
| source=upstream | The request was proxied and the final response had that HTTP status. Usually the service returned it, but a response-phase plugin can rewrite the status, so check the service logs before blaming the service. |
| source=gateway | The gateway generated that HTTP status. A connection through the gateway can still fail because of DNS, TLS, a timeout or an unavailable upstream. |
| partial or metrics_unavailable | Report which evidence is missing. A missing series cannot support a zero-error claim. |
| Observed traffic and estimated_5xx=0 | No errors were observed for the matched series and time window. Reports for another route, job or workspace require their own evidence. |

A current unhealthy target can motivate an investigation but cannot establish
its health during an older incident. When comparing sources, line up deployment,
route, time window and available request IDs. The tool reports aggregates.
A single failed request requires a matching gateway request record and, where
available, upstream evidence.

Source contract in kong/plugins/prometheus/exporter.lua. The exporter uses a
response-source label and excludes responses it cannot associate with a route.
