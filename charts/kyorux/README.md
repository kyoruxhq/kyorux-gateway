# Kyorux Helm chart

By default, the chart installs Kyorux API Gateway and Kong Ingress Controller (KIC). It uses
a [vendored copy](charts/ingress/NOTICE.md) of Kong's ingress chart 0.24.0,
including its nested dependencies, and requires Kubernetes 1.27 or later.
KyUI is optional.

## Standalone gateway

Available from chart 1.0.5. For the first steps, see
[Without cluster-admin permissions](../../docs/guides/kubernetes.md#without-cluster-admin-permissions).

Set `ingress.enabled=false` to install only namespaced resources. Helm skips
the entire ingress dependency, including CRDs and cluster lookups. You do
not need `--skip-crds`, a controller or its values file. KyUI requires KIC.
Use a separate release when changing modes. The Deployment selectors differ.

### DB-less

Use an existing namespace. Store a random Admin API token of at least 32
characters in a file without a trailing newline. Helm cannot check the
contents of a Secret. A shorter token prevents the gateway from starting.

```sh
kubectl -n my-namespace create secret generic kyorux-admin-token --from-file=token=/path/to/token
```

With the `kyorux-config` ConfigMap from the guide, install with two settings.
The ConfigMap must contain the key `kong.yml`.

```sh
helm install kyorux oci://ghcr.io/kyoruxhq/charts/kyorux -n my-namespace \
  --version 1.0.5 --set ingress.enabled=false --set standalone.configMap=kyorux-config
```

Restart the Deployment after editing the external ConfigMap or Secret.
To supply inline configuration instead, replace the ConfigMap setting with
`--set-file standalone.declarativeConfig=kong.yml`. Helm stores the contents
in the release and a ConfigMap. Keep secrets out of the file. Changes roll
the Pods on upgrade. Omit both settings for a sample `/hello` route.

The `kyorux-proxy` Service exposes ports 80 and 443. The Admin API listens
on TLS loopback only. Use `kubectl -n my-namespace port-forward deploy/kyorux-gateway 8444:8444`
and send the token in `Kong-Admin-Token`. Audit logs go to stdout. Restrict
access to the status listener on Pod port 8100 to probe traffic.

### PostgreSQL

Use the same Admin Secret. Provide an external database and a Secret with
its password. The default database and user are both `kong`. TLS and
certificate verification are on by default.

```sh
kubectl -n my-namespace create secret generic kyorux-postgres --from-file=password=/path/to/password
helm install kyorux oci://ghcr.io/kyoruxhq/charts/kyorux -n my-namespace \
  --version 1.0.5 --set ingress.enabled=false --set standalone.database=postgres \
  --set standalone.postgresql.host=db.example.com --set standalone.postgresql.migrations=bootstrap
```

Use `bootstrap` only for an empty database. Omit it for an initialized
schema. Before an upgrade, back up the database. Request `up` before the
rollout. Once all old nodes have stopped, request `finish` in a separate
`helm upgrade --wait` with the same image and database settings. Migration
Jobs receive only database credentials. Standalone uses the [PostgreSQL
probes](#postgresql-gateway-probes) automatically.

Both modes use the chart's `appVersion` for the image tag. Use
`standalone.image.tag` for a different build and `standalone.image.pullSecrets`
for private pulls.

## Gateway and ingress controller

Create the release namespace and token Secret as described under
[Admin API authentication](#admin-api-authentication). Use the supplied
`values-admin-auth.yaml` from the matching release or your own values with the
appropriate Secret references.

Install a published release from the GitHub Container Registry (replace the
version with the release you want):

```sh
helm upgrade --install kyorux oci://ghcr.io/kyoruxhq/charts/kyorux \
  --version 1.0.5 -n kyorux -f values-admin-auth.yaml
```

All Helm dependencies are included. For a private chart package, log in to
`ghcr.io` with `helm registry login` using credentials with package read access.
The cluster still needs access to the configured container images.

For a source checkout, run from the repository root:

```sh
helm dependency build --skip-refresh charts/kyorux
helm upgrade --install kyorux charts/kyorux -n kyorux \
  -f charts/kyorux/values-admin-auth.yaml
```

The dependency build uses the local pinned chart. `--skip-refresh` also
prevents Helm from refreshing any unrelated chart repositories you have added.

### Verify the release signature

Use the OCI manifest digest reported by the release workflow and the matching
Git tag. For example, for release `v1.0.2`, set `digest` to the published
`sha256:...` value and run:

```sh
cosign verify "ghcr.io/kyoruxhq/charts/kyorux@$digest" \
  --certificate-identity https://github.com/kyoruxhq/kyorux-gateway/.github/workflows/publish-chart.yml@refs/tags/v1.0.2 \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com
```

Install the verified digest with Helm 3.19:

```sh
helm upgrade --install kyorux "oci://ghcr.io/kyoruxhq/charts/kyorux@$digest" \
  -n kyorux -f values-admin-auth.yaml
```

The gateway needs the image tag listed as `appVersion` in
[Chart.yaml](Chart.yaml). To use an available build before that release is
published, set `ingress.gateway.image.tag` to an accessible, pinned tag. For
private pulls, create a registry Secret and set
`ingress.gateway.image.pullSecrets` to a list of Secret names.

The proxy is the public entry point. The Admin API uses an internal, headless
TLS Service for Kong Ingress Controller. The chart requires Admin API token
authentication by default, with `kyorux_admin_exposure=error`. The gateway
refuses to start with authentication disabled on a non-loopback Admin listener
when that setting is `error`. Configure the token before rendering the chart.

### Optional controller image mirror

The default KIC image is `kong/kubernetes-ingress-controller:3.5`. If you
have a mirror of that image, use the existing upstream image override to pin
it by digest. For example, after mirroring the image to GHCR:

```yaml
ingress:
  controller:
    ingressController:
      image:
        unifiedRepoTag: "ghcr.io/kyoruxhq/kubernetes-ingress-controller@sha256:<digest>"
        effectiveSemver: "3.5.0"
```

Replace `<digest>` with the mirror's actual manifest digest and set
`effectiveSemver` to the semantic version of the mirrored KIC image.
Configure pull secrets if the mirror requires authentication.

### PostgreSQL gateway probes

The default gateway is DB-less. The chart keeps Kong's HTTP probes at
`/status` and `/status/ready`. On a PostgreSQL gateway, both can wait for
the database.

To keep a database outage from triggering liveness restarts, use a Kyorux
image that supports `kyorux_readiness_pg_timeout` (introduced after 1.0.1).
Pass [values-postgres-probes.yaml](values-postgres-probes.yaml) after your
gateway values. The overlay leaves the database mode and credentials alone.

```sh
helm upgrade --install kyorux charts/kyorux -n kyorux \
  -f charts/kyorux/values-admin-auth.yaml -f gateway-values.yaml \
  -f charts/kyorux/values-postgres-probes.yaml
```

- Liveness runs `kong-health` to check the local nginx PID. It cannot
  detect a stalled worker while the master process is alive.
- Readiness still calls `/status/ready`. A failed PostgreSQL check or an
  expired budget returns HTTP 503. Kubernetes can remove the Pod from
  service even when cached routes still work. Readiness can recover on
  the next successful check. The database result is shared for one second
  across workers. Healthy PostgreSQL connections return to the pool; a probe
  that cannot acquire the configured query semaphore returns 503.
  Concurrent probes wait for the in-flight check's result within their
  PostgreSQL budget and return 503 if that budget expires.

The overlay sets `ingress.gateway.env.kyorux_readiness_pg_timeout` to
4000 ms and `ingress.gateway.readinessProbe.timeoutSeconds` to 5. When
overriding them, keep the budget positive and strictly below the probe
timeout. Leave room for the HTTP response. Other database operations
and `/status` keep their usual timeouts.

Helm 3.19 can warn about overwriting `livenessProbe.httpGet` when the
overlay clears it. The rendered liveness probe should contain only the
`exec` handler.

### Admin API authentication

Create a dedicated read/write token using
`kong kyorux admin-token --name kic --role rw`. Run the command in a private terminal. Create the release namespace
and store the token (at least 32 characters, no trailing newline) in Secret
`kyorux-kic-token`, key `token`. For example, with the token in a private file:

```sh
kubectl create namespace kyorux
kubectl -n kyorux create secret generic kyorux-kic-token --from-file=token=/path/to/token
```

Pass [values-admin-auth.yaml](values-admin-auth.yaml) to Helm. It references
that Secret from the gateway and the controller. The gateway hashes the
Secret-backed token and identifies it as `env` in the audit log. Admin audit
logs go to stdout. To use different Secret names or keys, set the
`valueFrom.secretKeyRef` values under `ingress.gateway.env.kyorux_admin_auth_token`
and `ingress.controller.ingressController.env.kong_admin_token` to reference
Secrets containing the same token. If gateway and controller use different
namespaces, provision the token in both namespaces. Helm validates the references during rendering, and Kubernetes requires
the referenced Secret and key when starting the containers. An existing
configuration using named hashes (`kyorux_admin_auth_tokens` or
`kyorux_admin_auth_tokens_file`) can still supply the controller token through
its Secret reference. In that case the existing named token identity is kept.
If switching an existing named KIC token to the Secret-backed `env` token,
remove the previous hash entry for that token from the gateway's values, since
each token must have a unique hash.

For an existing unauthenticated release, first deploy the controller token
with the following explicit temporary opt-out values, then wait for the
controller rollout. Apply the authenticated values and remove the opt-out
when the controller has picked up the token.

```yaml
# insecure-admin-values.yaml
adminAuth:
  allowInsecure: true
ingress:
  gateway:
    env:
      kyorux_admin_auth: "off"
      kyorux_admin_exposure: warn
```

The same values restore the earlier unauthenticated behavior for installations
that explicitly need it. Keep the Admin API confined to its intended clients.

### Admin API NetworkPolicy

Set `adminNetworkPolicy.enabled=true` on clusters with a NetworkPolicy-capable
CNI. The policy selects the gateway Pods and allows Admin listener ports from
the release's ingress controller Pods and, when enabled, its KyUI Pods. Proxy,
status and other chart-managed listeners retain their normal network access.
Egress is unaffected. Other Admin API clients need an additional ingress policy
allowing their Pods. Kubernetes policies are additive, so review any existing
policies selecting the gateway Pods. For custom `admin_listen` settings, use a
policy matching your own listener ports. Authentication remains required by default.

## Gateway with KyUI

Create the release namespace and provision the following Secrets in it.
Use the same names in your values:

- `kyui-settings` with `KYUI_MASTER_KEY` (32 random bytes, base64 encoded).
  Keep this key stable so KyUI can decrypt stored Admin API tokens. Include
  `KYUI_BOOTSTRAP_ADMIN_PASSWORD` (at least 12 characters) when setting a
  first admin email.
- When Admin API authentication is on, add `KYUI_KYORUX_TOKEN` to
  `kyui-settings`. Create a separate `console` token with
  `kong kyorux admin-token --name console --role ro` and add its hash line
  to `ingress.gateway.env.kyorux_admin_auth_tokens` (comma-separated for
  multiple named tokens). The default
  gateway is DB-less and its configuration is managed through Kubernetes.
  KyUI can inspect it. Use a read/write token only for a writable gateway
  that KyUI should manage.
- `kyui-database` with key `url` containing the PostgreSQL DSN. Use a
  PostgreSQL 16+ database with a role that can run KyUI's migrations.

The chart defaults to the published KyUI image
`ghcr.io/kyoruxhq/kyorux-ui:1.0.2`. Override the image repository or tag
if needed. If the registry requires authentication,
configure `kyui.image.pullSecrets` with the name of a registry Secret. Give the
gateway a TLS certificate whose SAN includes the Admin Service hostname.
For the example release, that is `kyorux-gateway-admin.kyorux.svc`. The
example mounts a gateway TLS Secret containing `tls.crt` and `tls.key`.
Provide its issuing CA to KyUI in a Secret containing `ca.crt`.

```yaml
# console-values.yaml
ingress:
  gateway:
    secretVolumes: [gateway-admin-tls]
    env:
      admin_ssl_cert: /etc/secrets/gateway-admin-tls/tls.crt
      admin_ssl_cert_key: /etc/secrets/gateway-admin-tls/tls.key
kyui:
  enabled: true
  existingSecret: kyui-settings
  bootstrapAdminEmail: admin@example.test
  database:
    existingSecret: kyui-database
  admin:
    caSecret: gateway-ca
  ingress:
    enabled: true
    host: console.example.test
    tlsSecret: console-tls
```

Point the console hostname at the proxy and supply a TLS Secret
`console-tls` for that hostname. You can omit the KyUI Ingress to keep the
console internal. Its Service listens on port 8080.

```sh
helm upgrade --install kyorux charts/kyorux -n kyorux \
  -f charts/kyorux/values-admin-auth.yaml -f console-values.yaml
```

KyUI seeds the gateway connection only when the console database has no
connections. To change a stored URL or rotate its token later, edit the
connection in KyUI. Restart KyUI when changing its Secret-backed environment
settings or the mounted CA that KyUI loads at process startup.

### Demo PostgreSQL

For disposable demos, set `kyui.postgresql.enabled=true`. The bundled server
initializes a `kyui` database owned by the `kyui` user, and KyUI runs its
own schema migrations. Data is lost when the database Pod is replaced.
Keep production data in an external database.

Create the following database Secret for the release `kyorux` in namespace
`kyorux`, in place of the external DSN Secret:

```sh
db_password=$(openssl rand -hex 24)
printf 'password=%s\nurl=postgresql://kyui:%s@kyorux-kyui-postgresql:5432/kyui\n' \
  "$db_password" "$db_password" |
  kubectl -n kyorux create secret generic kyui-database --from-env-file=/dev/stdin
unset db_password
```

Then add `--set kyui.postgresql.enabled=true` to the KyUI install. For a
local HTTP port-forward only, set `kyui.cookieSecure=false` and leave the
KyUI Ingress disabled. For a disposable demo using the gateway's default
self-signed certificate, omit the gateway certificate settings and
`kyui.admin.caSecret`, and set `kyui.admin.tlsInsecure=true`.

## Migrate from Kong ingress 0.24.0

Keep the existing release name and namespace. If you run another version of
Kong's ingress chart, review the Kong upgrade steps for 0.24.0 first. Back up
the release values, then move your previous `gateway` and `controller`
sections and any other Kong ingress settings under `ingress`. For example:

```yaml
ingress:
  gateway:
    proxy:
      type: ClusterIP
  controller:
    ingressController:
      ingressClass: kong
```

Remove any old gateway image override to use the Kyorux release image. If
you still use Kong Manager, set `ingress.gateway.manager.enabled: true`
and review its Service settings before upgrading. The Kyorux chart disables
it by default.

```sh
helm dependency build --skip-refresh charts/kyorux
helm upgrade kong charts/kyorux -n kong --reset-values -f migrated-values.yaml \
  -f charts/kyorux/values-admin-auth.yaml --dry-run=server --hide-secret
helm upgrade kong charts/kyorux -n kong --reset-values -f migrated-values.yaml \
  -f charts/kyorux/values-admin-auth.yaml
```

Provision the token Secret in the `kong` namespace and follow the staged rollout
above for a previously unauthenticated release. Review the dry-run output privately. It can include configuration from
existing values. The upgrade keeps Kong's gateway and controller resource
names and selectors when you carry over the same naming values.

## Values

| Key | Default | Description |
| --- | --- | --- |
| `ingress.enabled` | `true` | Set to `false` for standalone. All other `ingress.*` settings apply only to KIC mode. |
| `standalone.image.repository` | `ghcr.io/kyoruxhq/kyorux-gateway` | Gateway and migration image. |
| `standalone.image.tag`, `standalone.image.pullSecrets` | Chart `appVersion`, `[]` | Tag override and registry Secret names. |
| `standalone.replicas` | `1` | Fixed replica count when HPA is disabled. |
| `standalone.proxy.type` | `ClusterIP` | Also accepts `NodePort` or `LoadBalancer`. |
| `standalone.admin.existingSecret` | `kyorux-admin-token` | Required Secret with key `token`. |
| `standalone.admin.tokens` | Empty | Comma-separated `name:role:sha256` lines for named clients. |
| `standalone.database` | `"off"` | Set to `postgres` for an external database. |
| `standalone.configMap` | Empty | Existing ConfigMap with key `kong.yml`. Takes precedence over inline config. |
| `standalone.declarativeConfig` | Local `/hello` route | DB-less `kong.yml` file contents. |
| `standalone.postgresql.host`, `.port` | Empty, `5432` | Host required in PostgreSQL mode. |
| `standalone.postgresql.database`, `.user` | `kong`, `kong` | Database name and role. |
| `standalone.postgresql.existingSecret` | `kyorux-postgres` | Required PostgreSQL Secret with key `password`. |
| `standalone.postgresql.ssl` | `true` | Enable PostgreSQL TLS and certificate verification with system trust. |
| `standalone.postgresql.migrations` | Empty | Optional Job phase, one of `bootstrap`, `up`, `finish`. |
| `standalone.resources` | Requests 250m CPU and 256Mi, limit 1Gi memory | Resources per container. |
| `standalone.pdb.enabled`, `.maxUnavailable` | `false`, `1` | Voluntary disruption budget. Use multiple replicas for availability. |
| `standalone.hpa.enabled`, `.minReplicas`, `.maxReplicas` | `false`, `2`, `5` | CPU autoscaling requires resource metrics and a CPU request. |
| `standalone.hpa.targetCPUUtilizationPercentage` | `80` | Target percentage of requested CPU. |
| `ingress.*` | Kong ingress 0.24.0 values | Pass Kong values here. For example, `ingress.gateway.proxy` and `ingress.controller.ingressController`. |
| `ingress.gateway.image.repository` | `ghcr.io/kyoruxhq/kyorux-gateway` | Gateway image. |
| `ingress.gateway.image.tag` | Chart `appVersion` | Gateway image tag. |
| `ingress.gateway.image.effectiveSemver` | `3.9.4` | Kong compatibility version for Kyorux tags. |
| `ingress.controller.ingressController.image.unifiedRepoTag` | Unset | Override the KIC image with an exact repository and digest. |
| `ingress.gateway.admin` | ClusterIP, TLS only, Ingress disabled | Internal Admin API Service and listeners. |
| `ingress.gateway.manager.enabled` | `false` | Enable Kong Manager. |
| `ingress.gateway.env.kyorux_admin_auth` | `"on"` | Require an Admin API token. |
| `ingress.gateway.env.kyorux_admin_exposure` | `error` | Refuse an unauthenticated non-loopback Admin listener. |
| `adminAuth.allowInsecure` | `false` | Acknowledge the explicit `off` / `warn` configuration. |
| `adminNetworkPolicy.enabled` | `false` | Restrict Admin API ingress to the controller and bundled KyUI Pods. |
| `ingress.gateway.env.kyorux_admin_audit_log` | `/dev/stdout` | Admin audit log destination. |
| `kyui.enabled` | `false` | Deploy KyUI. |
| `kyui.image.repository` | `ghcr.io/kyoruxhq/kyorux-ui` | Console image. Override it to use a private mirror or another repository. |
| `kyui.image.tag` | `1.0.2` | Console image version. |
| `kyui.image.pullSecrets` | `[]` | Registry Secret names for KyUI. |
| `kyui.existingSecret` | Empty | Required application Secret with the master key and any bootstrap credentials. |
| `kyui.bootstrapAdminEmail` | Empty | First admin email for a new console database. |
| `kyui.cookieSecure` | `true` | Require HTTPS for browser session cookies. |
| `kyui.admin.url` | Gateway Admin Service TLS URL | Override the bootstrap connection URL. |
| `kyui.admin.tlsInsecure` | `false` | Skip Admin API TLS verification for disposable demos. |
| `kyui.admin.caSecret` | Empty | Optional Secret containing the Admin API CA in `ca.crt`. |
| `kyui.database.existingSecret` | Empty | Required database Secret. The demo also reads the `password` key. |
| `kyui.database.key` | `url` | Database Secret key containing the DSN. |
| `kyui.postgresql.enabled` | `false` | Deploy demo PostgreSQL with ephemeral storage. |
| `kyui.ingress.enabled` | `false` | Create an Ingress for the console. |
| `kyui.ingress.className` | `kong` | Ingress controller class. |
| `kyui.ingress.host`, `kyui.ingress.tlsSecret` | Empty | Required hostname and TLS Secret for the optional console Ingress. |
| `kyui.ingress.annotations` | `{}` | Additional console Ingress annotations. |
| `kyui.resources` | Requests 100m CPU and 128Mi, limit 512Mi memory | KyUI container resources. |
