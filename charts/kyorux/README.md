# Kyorux Helm chart

The chart installs Kyorux API Gateway and Kong Ingress Controller. It uses
Kong's ingress chart 0.24.0 and requires Kubernetes 1.27 or later. KyUI is
optional.

## Gateway only

From the repository root:

```sh
helm repo add kong https://charts.konghq.com
helm dependency build charts/kyorux
helm upgrade --install kyorux charts/kyorux -n kyorux --create-namespace
```

The gateway needs the image tag listed as `appVersion` in
[Chart.yaml](Chart.yaml). To use an available build before that release is
published, set `ingress.gateway.image.tag` to an accessible, pinned tag. For
private pulls, create a registry Secret and set
`ingress.gateway.image.pullSecrets` to a list of Secret names.

The proxy is the public entry point. The Admin API uses an internal, headless
TLS Service for Kong Ingress Controller. By default, clients with cluster
network access can call it. Enable Admin API authentication on shared clusters
and restrict network access to the clients that need it.

### Enable Admin API authentication

Create a dedicated read/write token named `kic` using
`kong kyorux admin-token --name kic --role rw`. Run the command in a private
terminal and store the token in the release namespace as Secret
`kyorux-kic-token`, key `token`. Copy [values-admin-auth.yaml](values-admin-auth.yaml)
outside the chart directory and replace the placeholder hash line with the
generated line. Pass the copy to the install with `-f`. Admin audit logs
go to stdout. The overlay also references the optional `kyorux-admin-token`
Secret, key `token`, for emergency access.

For a running release, first deploy the controller token with authentication
set to `"off"`. Once the controller has rolled out, apply the overlay with
authentication on. This gives the controller time to pick up the token before
the gateway requires it.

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
  after the controller's hash line, separated by a comma. The default
  gateway is DB-less and its configuration is managed through Kubernetes.
  KyUI can inspect it. Use a read/write token only for a writable gateway
  that KyUI should manage.
- `kyui-database` with key `url` containing the PostgreSQL DSN. Use a
  PostgreSQL 16+ database with a role that can run KyUI's migrations.

Use an accessible KyUI image tag. If the registry requires authentication,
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
  image:
    tag: "<accessible-kyui-tag>"
    pullSecrets: [registry]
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
  -f admin-auth-values.yaml -f console-values.yaml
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
helm repo add kong https://charts.konghq.com
helm dependency build charts/kyorux
helm upgrade kong charts/kyorux -n kong --reset-values -f migrated-values.yaml \
  --dry-run=server --hide-secret
helm upgrade kong charts/kyorux -n kong --reset-values -f migrated-values.yaml
```

Review the dry-run output privately. It can include configuration from
existing values. The upgrade keeps Kong's gateway and controller resource
names and selectors when you carry over the same naming values.

## Values

| Key | Default | Description |
| --- | --- | --- |
| `ingress.*` | Kong ingress 0.24.0 values | Pass Kong values here. For example, `ingress.gateway.proxy` and `ingress.controller.ingressController`. |
| `ingress.gateway.image.repository` | `ghcr.io/kyoruxhq/kyorux-gateway` | Gateway image. |
| `ingress.gateway.image.tag` | Chart `appVersion` | Gateway image tag. |
| `ingress.gateway.image.effectiveSemver` | `3.9.4` | Kong compatibility version for Kyorux tags. |
| `ingress.gateway.admin` | ClusterIP, TLS only, Ingress disabled | Internal Admin API Service and listeners. |
| `ingress.gateway.manager.enabled` | `false` | Enable Kong Manager. |
| `ingress.gateway.env.kyorux_admin_audit_log` | `/dev/stdout` | Admin audit log destination. |
| `kyui.enabled` | `false` | Deploy KyUI. |
| `kyui.image.repository` | `ghcr.io/kyoruxhq/kyui` | Console image. |
| `kyui.image.tag` | Empty | Required when KyUI is enabled. |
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
