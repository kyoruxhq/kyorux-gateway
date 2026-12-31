# Kyorux on Kubernetes (Helm + Kong Ingress Controller)

Kyorux provides its own Helm chart with optional KyUI. You can also run
Kyorux with Kong's official Helm chart (`kong/ingress`, which deploys Kong
Ingress Controller and the gateway) by swapping the gateway image. Validated
with chart 0.24.0, KIC 3.5 and Kubernetes 1.37 in kind: image swap,
KIC with its own token, emergency token, audit log on stdout.

You can [install KyUI with Kyorux or connect it to an existing gateway](kyui-kubernetes.md).

## Coming from Kong: swap the image

If you run Kong with its official chart (`kong/ingress`), change the image and
keep everything else. You do not need a token or a new release.

```bash
helm upgrade kong kong/ingress -n kong --reuse-values \
  --set gateway.image.repository=ghcr.io/kyoruxhq/kyorux-gateway \
  --set gateway.image.tag=1.0.5 \
  --set gateway.image.effectiveSemver=3.9.4
```

Use your own release name and namespace. To go back to Kong:

```bash
helm rollback kong -n kong
```

We tested both commands once, with two gateway replicas and constant light
traffic, from Kong 3.9.5 to Kyorux 1.0.4 and back. None of the 740 requests
failed. Rehearse it in staging first.

Before you start:

- **Plugin defaults.** Some are stricter than in Kong. For example, `key-auth`
  ignores keys in the URL. To keep Kong's defaults, add
  `--set gateway.env.kyorux_plugin_defaults=kong`. See
  [hardening changes](migrate-from-kong.md#6-hardening-changes-in-plugin-defaults).
- **`effectiveSemver`.** Keep `3.9.4` for every Kyorux tag. The chart needs the
  Kong compatibility version. See the
  [version matrix](../compatibility.md#release-version-matrix).
- **Admin API.** It stays as you had it. You can
  [protect it with tokens](#protect-the-admin-api-with-kongs-chart-optional)
  later.

If you prefer a file, [`values-dropin.yaml`](../../kyorux/k8s/values-dropin.yaml)
has the same image settings.

## New installation: the Kyorux chart

This chart installs Kyorux and Kong Ingress Controller, with the Admin API
protected by a token from the start.

You need `kubectl`, Helm 3.19 or later and Docker.

1. Create the token that Kong Ingress Controller uses for the Admin API. The
   command prints it once.

   ```bash
   docker run --rm --entrypoint kong ghcr.io/kyoruxhq/kyorux-gateway:1.0.5 \
     kyorux admin-token --name kic --role rw
   ```

2. Store the token in the cluster. This chart does not need the
   `kic:rw:...` line.

   ```bash
   kubectl create namespace kyorux
   kubectl -n kyorux create secret generic kyorux-kic-token \
     --from-literal=token='<token>'
   ```

3. Download the values file of the release and install.

   ```bash
   curl -fsSLO https://raw.githubusercontent.com/kyoruxhq/kyorux-gateway/v1.0.5/charts/kyorux/values-admin-auth.yaml
   helm upgrade --install kyorux oci://ghcr.io/kyoruxhq/charts/kyorux \
     --version 1.0.5 -n kyorux -f values-admin-auth.yaml
   kubectl -n kyorux rollout status deploy/kyorux-gateway
   ```

4. Try it with the [example workload](#example-workload).

   ```bash
   kubectl apply -f https://raw.githubusercontent.com/kyoruxhq/kyorux-gateway/v1.0.5/kyorux/k8s/demo.yaml
   kubectl -n kyorux port-forward svc/kyorux-gateway-proxy 18080:80
   ```

   In another terminal:

   ```bash
   curl -i -H 'apikey: alice-secret-key' localhost:18080/echo   # 200
   curl -i localhost:18080/echo                                 # 401
   ```

The chart includes its pinned Helm dependencies. To install from a source
checkout, run from the repository root:

```bash
helm dependency build --skip-refresh charts/kyorux
helm upgrade --install kyorux charts/kyorux -n kyorux \
  -f charts/kyorux/values-admin-auth.yaml
```

The chart installs Kyorux and Kong Ingress Controller. The Admin API stays
inside the cluster and requires token authentication by default. See the [chart guide](https://github.com/kyoruxhq/kyorux-gateway/tree/main/charts/kyorux)
for image access, Admin API authentication, KyUI and migration from Kong's
ingress chart.

## Without cluster-admin permissions

You can run the gateway alone with an account that only has permissions in its
namespace. The configuration comes from a ConfigMap instead of Ingress
resources.

Kong Ingress Controller needs CRDs and a ClusterRole, also when it watches a
single namespace. A cluster admin has to install it.

1. Create a token. The gateway does not start with a token shorter than 32
   characters, so use the one that this command prints.

   ```bash
   docker run --rm --entrypoint kong ghcr.io/kyoruxhq/kyorux-gateway:1.0.5 \
     kyorux admin-token --name admin --role rw
   kubectl -n my-namespace create secret generic kyorux-admin-token \
     --from-literal=token='<token>'
   ```

2. Save your configuration as `kong.yml` and create the ConfigMap.

   ```bash
   kubectl -n my-namespace create configmap kyorux-config --from-file=kong.yml
   ```

3. Install the gateway alone.

   ```bash
   helm upgrade --install kyorux oci://ghcr.io/kyoruxhq/charts/kyorux \
     --version 1.0.5 -n my-namespace \
     --set ingress.enabled=false --set standalone.configMap=kyorux-config
   ```

The chart can also run this mode with PostgreSQL. See
[Standalone gateway](https://github.com/kyoruxhq/kyorux-gateway/tree/main/charts/kyorux#standalone-gateway).

If an admin already installed Kong with its chart, permission to edit the
Deployment is enough to try the image:

```bash
kubectl -n kong set image deploy/kong-gateway '*=ghcr.io/kyoruxhq/kyorux-gateway:1.0.5'
```

`helm upgrade` needs more permissions, because the chart reads the CRDs. The
next `helm upgrade` by the admin restores the image in the chart values, so
change it there too if you keep Kyorux.

## Protect the Admin API with Kong's chart (optional)

These steps use files from this repository. Clone it and run the commands
from its root.

### 1. Give KIC its own token first (no downtime)

Use **one token per client** (KIC, CI, people): the audit log then says who
made each change, and each token can be rotated or revoked alone.

Generate KIC's token with the Kyorux image. It prints the token once and the
hashed line for the gateway:

```bash
docker run --rm --entrypoint kong ghcr.io/kyoruxhq/kyorux-gateway:1.0.5 \
  kyorux admin-token --name kic --role rw

kubectl -n kong create secret generic kyorux-kic-token --from-literal=token=<token>
```

Put the hashed line (`kic:rw:<sha256>`) in
[`values-auth.yaml`](../../kyorux/k8s/values-auth.yaml) under
`kyorux_admin_auth_tokens`. It is a hash, not a secret: it can live in your
values or a ConfigMap. Then roll it out with authentication still **off**:

```bash
helm upgrade kong kong/ingress -n kong -f kyorux/k8s/values-auth.yaml \
  --set gateway.env.kyorux_admin_auth=off
```

KIC now sends `Kong-Admin-Token` on every call; the gateway ignores it while
authentication is off. Wait until both deployments have rolled out.

#### Emergency token (optional)

`values-auth.yaml` also reads an optional Secret `kyorux-admin-token` as the
environment token (`kyorux_admin_auth_token`, audited as `env`). Keep it in your
secrets manager for emergencies only: never give it to KIC or CI, and alert
when `"token":"env"` appears in the audit log.

### 2. Turn authentication on

```bash
helm upgrade kong kong/ingress -n kong -f kyorux/k8s/values-auth.yaml
```

Doing steps 1 and 2 in a single upgrade also works, but during the rollout the
old KIC pod (without the token) gets 401 from the new gateway pods, and the new
gateway pods only become ready once the new KIC pushes their configuration.

#### Checks

```bash
# KIC syncs with the token
kubectl -n kong logs deploy/kong-controller | grep "Successfully synced"

# writes by KIC are audited under its own name
kubectl -n kong logs deploy/kong-gateway -c proxy | grep kyorux.admin_audit | grep '"token":"kic"'

# the Admin API rejects requests without the token
kubectl -n kong port-forward deploy/kong-gateway 8444:8444 &
curl -sk -o /dev/null -w '%{http_code}\n' https://localhost:8444/services                 # 401
curl -sk -o /dev/null -w '%{http_code}\n' -H "Kong-Admin-Token: $TOKEN" https://localhost:8444/services  # 200
```

The audit lines go to the pod logs, so the cluster's log agent ships them; see
[shipping the audit log](admin-audit-log.md).

### 3. Optional: strict mode

Once every client sends the token, set `gateway.env.kyorux_admin_exposure: error`
so a gateway with authentication accidentally turned off refuses to start
instead of only logging a warning.

## Rotating KIC's token (no downtime)

1. Generate a new token named `kic-2` and add its line next to `kic` in
   `kyorux_admin_auth_tokens`; upgrade the gateway.
2. Update the `kyorux-kic-token` Secret with the new token and restart KIC
   (`kubectl -n kong rollout restart deploy/kong-controller`).
3. Check the audit log shows `kic-2`, then remove the `kic` line and upgrade.

If a token leaks, remove its line and upgrade: only that client is affected.
See [Admin API authentication](https://kyorux.com/docs/security/admin-api-auth/)
for token setup and client headers.

## Example workload

[`kyorux/k8s/demo.yaml`](../../kyorux/k8s/demo.yaml): an nginx backend, an
Ingress with `key-auth` and a consumer. With the proxy port-forwarded:

```bash
curl -i -H 'apikey: alice-secret-key' localhost:18080/echo   # 200
curl -i localhost:18080/echo                                 # 401
```
