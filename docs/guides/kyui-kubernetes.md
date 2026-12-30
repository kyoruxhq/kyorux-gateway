# Install Kyorux and KyUI on Kubernetes

KyUI is the admin console for Kyorux. In this install, Kong Ingress
Controller (KIC) manages a DB-less gateway. KyUI can only inspect it.
Make changes through Kubernetes. To edit from KyUI,
you need a gateway backed by PostgreSQL and a connection with write access.
The PostgreSQL instance below stores only KyUI data.

Already run Kyorux? [Install KyUI alone](#install-kyui-alone).

## Install the gateway and console

Use a clean Kubernetes 1.27+ cluster with permission to install CRDs and
cluster roles. You need Bash, OpenSSL 3, kubectl and Helm 3.19. Run the
blocks in order in one private shell. Chart 1.0.4 includes Kyorux 1.0.4
and defaults to `ghcr.io/kyoruxhq/kyorux-ui:1.0.2` when you enable KyUI.

Keep the release name and namespace below. The database URL and the
Admin API certificate depend on them.

```bash
ns=kyorux
console_token=$(openssl rand -hex 32)
```

### Prepare KyUI

The chart can run PostgreSQL 16 for a trial. Replacing the database Pod
loses all console data. Use a persistent PostgreSQL server in production.

```bash
work=$(mktemp -d)
kubectl create namespace "$ns"
admin_password=$(openssl rand -hex 18)
kubectl -n "$ns" create secret generic kyui-settings --from-env-file=/dev/stdin <<EOF
KYUI_MASTER_KEY=$(openssl rand -base64 32)
KYUI_BOOTSTRAP_ADMIN_PASSWORD=$admin_password
${console_token:+KYUI_KYORUX_TOKEN=$console_token}
EOF

db_password=$(openssl rand -hex 24)
kubectl -n "$ns" create secret generic kyui-database --from-env-file=/dev/stdin <<EOF
password=$db_password
url=postgresql://kyui:$db_password@kyorux-kyui-postgresql:5432/kyui
EOF
unset db_password

cat > "$work/values.yaml" <<'YAML'
kyui:
  enabled: true
  existingSecret: kyui-settings
  bootstrapAdminEmail: admin@example.test
  cookieSecure: false
  database:
    existingSecret: kyui-database
  postgresql:
    enabled: true
  admin:
    caSecret: gateway-ca
YAML
```

### Secure the Admin API

Give KIC its own read/write token. Register only the SHA-256 hash of
KyUI's read-only token with the gateway. Keep both tokens out of Helm.

For this trial, KyUI and KIC trust a self-signed certificate for the
Admin Service. It expires in seven days. Only the gateway gets the key.
KIC connects to each gateway Pod under the `pod.` name, so the certificate
needs both names.

```bash
console_hash=$(printf %s "$console_token" | openssl dgst -sha256 -r | cut -d ' ' -f1)
kubectl -n "$ns" create secret generic gateway-auth --from-env-file=/dev/stdin <<EOF
kic=$(openssl rand -hex 32)
console=console:ro:$console_hash
EOF
unset console_token console_hash

host=kyorux-gateway-admin.kyorux.svc
openssl req -x509 -newkey rsa:2048 -nodes -days 7 -subj "/CN=$host" \
  -addext "subjectAltName=DNS:$host,DNS:pod.$host" -addext "basicConstraints=critical,CA:FALSE" \
  -keyout "$work/tls.key" -out "$work/tls.crt"
kubectl -n "$ns" create secret tls gateway-admin-tls \
  --cert="$work/tls.crt" --key="$work/tls.key"
kubectl -n "$ns" create secret generic gateway-ca --from-file=ca.crt="$work/tls.crt"
```

Once the TLS Secret exists, discard the local copy of `$work/tls.key`.

### Install the chart

Append the gateway settings and install. The proxy stays internal so
the install also works on kind without a load balancer.

```bash
cat >> "$work/values.yaml" <<'YAML'
ingress:
  gateway:
    proxy:
      type: ClusterIP
    secretVolumes: [gateway-admin-tls]
    env:
      admin_ssl_cert: /etc/secrets/gateway-admin-tls/tls.crt
      admin_ssl_cert_key: /etc/secrets/gateway-admin-tls/tls.key
      kyorux_admin_auth_token:
        valueFrom:
          secretKeyRef: {name: gateway-auth, key: kic}
      kyorux_admin_auth_tokens:
        valueFrom:
          secretKeyRef: {name: gateway-auth, key: console}
  controller:
    ingressController:
      env:
        kong_admin_token:
          valueFrom:
            secretKeyRef: {name: gateway-auth, key: kic}
        kong_admin_ca_cert:
          valueFrom:
            secretKeyRef: {name: gateway-ca, key: ca.crt}
        kong_admin_tls_skip_verify: "false"
YAML

helm install kyorux oci://ghcr.io/kyoruxhq/charts/kyorux \
  --version 1.0.4 -n "$ns" -f "$work/values.yaml" --wait --timeout 10m
```

KyUI can restart a few times until the gateway is ready.

### Sign in

Show the generated password in your private terminal. Leave the
port-forward running. Use HTTP and `cookieSecure: false` only on loopback.

```bash
printf '%s\n' "$admin_password"
unset admin_password
kubectl -n "$ns" port-forward --address 127.0.0.1 svc/kyorux-kyui 8080:8080
```

Open `http://127.0.0.1:8080` and sign in as `admin@example.test`
with that password. On **Dashboard**, the **default** connection should
show **Read-only** and **Gateway version** `3.9.4`. This is the Kong version
reported by the Admin API. Press Ctrl-C to stop forwarding.

## Install KyUI alone

Use a separate namespace for the console. Find the internal HTTPS Admin API
URL of your Kyorux gateway. Its certificate must cover the Service
hostname. Save its issuing CA as `ca.crt`. Allow KyUI to reach that Service.

Start here in a fresh Bash shell. Replace the example URL. At the prompt,
paste an existing read-only Admin API token. Press Enter only if your
gateway does not use a token. KyUI sends it as `Kong-Admin-Token`.

```bash
ns=kyui
admin_url=https://kyorux-gateway-admin.kyorux.svc:8444
read -rsp 'Admin API token: ' console_token
printf '\n'
```

Run only [Prepare KyUI](#prepare-kyui) above. Then disable both the gateway
and controller for this release.

```bash
unset console_token
kubectl -n "$ns" create secret generic gateway-ca --from-file=ca.crt
helm install kyorux oci://ghcr.io/kyoruxhq/charts/kyorux \
  --version 1.0.4 -n "$ns" -f "$work/values.yaml" --wait --timeout 10m \
  --set ingress.gateway.enabled=false,ingress.controller.enabled=false \
  --set-string kyui.admin.url="$admin_url"
```

Use the [password and port-forward commands](#sign-in) above.
Expect your gateway's version. KyUI creates the first connection only when
there are no saved connections. Change its URL or token under **Connections**.

## Production

- Set `kyui.postgresql.enabled: false`. Put a persistent PostgreSQL 16+
  connection URL in `kyui-database` under `url`. Allow schema migrations.
  Back up the database and keep a separate secure backup of `KYUI_MASTER_KEY`.
  KyUI needs that key to decrypt saved tokens.
- Use a renewable Admin API certificate. Restart KyUI when its CA changes.
- Enable `kyui.ingress.enabled` and set `kyui.ingress.host` and
  `kyui.ingress.tlsSecret`. Serve only HTTPS. Set `kyui.cookieSecure: true`
  for `KYUI_COOKIE_SECURE=true`.
- Set [`KYUI_TRUST_PROXY`](https://github.com/kyoruxhq/kyorux-ui/tree/v1.0.2#reverse-proxies-and-sign-in-limits)
  to the trusted proxy IPs or CIDRs for sign-in limits and audit logs.
  Chart 1.0.4 needs a Helm post-renderer or a Deployment patch to add
  this variable to the KyUI container.
- Assign `viewer`, `editor` or `admin` by need. Enable MFA and store recovery
  codes securely.
