# Admin API and deployment diagnostics

Identify the affected plane first. An Admin API authorization response belongs
to gateway management. A proxied request status belongs to an application
route, and a KyUI authorization denial belongs to the console.

| Evidence | Interpretation |
| --- | --- |
| Admin API 401 with authentication enabled | The gateway rejected the presented credentials. It deliberately groups missing and invalid tokens. |
| Admin API 403 on a write with a read-only token | The token can authenticate and its policy denies the operation. Keep the diagnostic token read-only. |
| Admin API mode does not accept entity writes | Confirm deployment mode. In DB-less deployments the declarative configuration is the source of truth for managed entities. |
| The diagnostic tool reports source_access_denied | Its configured Admin API source denied access. Extra evidence is needed to distinguish credential and permission problems. |

For a deployment incident, compare the intended revision, readiness and rollout
time before correlating traffic changes. In PostgreSQL mode seek an approved,
read-only connectivity or readiness signal from the operator. In DB-less mode
check the declarative config revision on each node. The pilot has no Kubernetes,
PostgreSQL or log-store connector. It cannot verify those sources without
operator-provided evidence.

Source contract in docs/specs/admin-api-auth.md.
