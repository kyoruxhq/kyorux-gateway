# Kyorux Helm chart

The chart packages the existing Kubernetes deployment and an optional KyUI
console. Kong ingress 0.24.0 owns the gateway and controller resources. Its
values are passed through under `ingress`. An upgrade from that version keeps
the release name, namespace and gateway/controller resource names.

The gateway image uses the Kyorux release version and Kong compatibility
version 3.9.4. The Admin API uses an internal TLS service. Admin authentication
uses operator-provisioned client tokens. An example values overlay configures
the controller token Secret and gateway token hashes.

KyUI starts with an existing application Secret and a PostgreSQL DSN from an
existing database Secret. Its first connection defaults to the chart's Admin
API service. KyUI verifies TLS by default and can trust an operator-provided
CA. The demo database uses one PostgreSQL instance and ephemeral storage.
Kong Ingress Controller still owns the default DB-less gateway configuration.

Chart CI builds the locked dependency and checks renderings for a gateway-only
release, a release with KyUI, and an upgrade from Kong ingress. A local cluster
smoke test checks the proxy and KyUI with the demo database. OCI publication and
Artifact Hub registration are separate release steps.
