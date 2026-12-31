# Kyorux Helm chart

The chart packages the existing Kubernetes deployment and an optional KyUI
console. Kong ingress 0.24.0 owns the gateway and controller resources. Its
values are passed through under `ingress`. An upgrade from that version keeps
the release name, namespace and gateway/controller resource names.

The gateway image uses the Kyorux release version and Kong compatibility
version 3.9.4. The Admin API uses an internal TLS service. Admin authentication
uses operator-provisioned client tokens. An example values overlay configures
a shared token Secret for the controller and gateway.

KyUI starts with an existing application Secret and a PostgreSQL DSN from an
existing database Secret. Its first connection defaults to the chart's Admin
API service. KyUI verifies TLS by default and can trust an operator-provided
CA. The demo database uses one PostgreSQL instance and ephemeral storage.
Kong Ingress Controller still owns the default DB-less gateway configuration.

## Standalone mode

Keep the same OCI package and default KIC upgrade path. With
`ingress.enabled=false`, Helm excludes the whole ingress dependency and
the parent chart owns a gateway Deployment and proxy Service. Reject KyUI
in this mode. The vendored dependency stays in the package. Helm skips its
CRDs and templates before installation.
Use a new release when moving between modes because selectors and
configuration ownership change.

Run as the image's non-root user. Keep TLS Admin access on loopback with
mandatory Secret-backed authentication, strict exposure checks and stdout
auditing. Expose status to kubelet only through a Pod port. Support optional
disruption budgets and CPU autoscaling.

DB-less Pods mount `kong.yml` from an existing ConfigMap or the inline
configuration. Inline changes trigger a rollout. Restart Pods after edits
to an external ConfigMap.
PostgreSQL uses an external database and a password Secret. Bound readiness
to 4000 ms inside a 5-second probe and use local PID liveness. Migration
Jobs are opt-in, one phase at a time. Bootstrap before a fresh install,
run up before an upgrade and request finish separately after draining
old nodes. Never give migration Pods the Admin token.

## Verification

Chart CI builds the locked dependency and checks renderings for a KIC
release, a release with KyUI, and an upgrade from Kong ingress. A local cluster
smoke test checks the proxy and KyUI with the demo database. OCI publication and
Artifact Hub registration are separate release steps.

Render both standalone variants offline with `--include-crds`.
Cluster checks must cover configuration reload by rollout, token rejection,
database outages and migration ordering.
