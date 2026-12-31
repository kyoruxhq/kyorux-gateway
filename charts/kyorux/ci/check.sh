#!/usr/bin/env bash
set -euo pipefail

chart=charts/kyorux
rendered=$(mktemp -d)
trap 'rm -rf "$rendered"' EXIT
package_dir=${1:-$rendered}
# Use empty repository state so a missing vendored dependency fails the build.
export HELM_CONFIG_HOME="$rendered/config" HELM_CACHE_HOME="$rendered/cache" HELM_DATA_HOME="$rendered/data"
export HELM_REPOSITORY_CONFIG="$rendered/config/repositories.yaml" HELM_REPOSITORY_CACHE="$rendered/cache/repository"
helm dependency build --skip-refresh "$chart"

# Supply only Secret references to exercise the chart's authentication defaults.
gateway_token=(--set ingress.gateway.env.kyorux_admin_auth_token.valueFrom.secretKeyRef.name=kyorux-kic-token
  --set ingress.gateway.env.kyorux_admin_auth_token.valueFrom.secretKeyRef.key=token)
controller_token=(--set ingress.controller.ingressController.env.kong_admin_token.valueFrom.secretKeyRef.name=kyorux-kic-token
  --set ingress.controller.ingressController.env.kong_admin_token.valueFrom.secretKeyRef.key=token)
auth=("${gateway_token[@]}" "${controller_token[@]}")
insecure=(--set adminAuth.allowInsecure=true --set-string ingress.gateway.env.kyorux_admin_auth=off
  --set ingress.gateway.env.kyorux_admin_exposure=warn)

expect_render_failure() {
  local message=$1
  shift
  if helm template kyorux "$chart" "$@" > "$rendered/invalid.log" 2>&1; then
    echo "Expected rendering to fail: $message" >&2
    exit 1
  fi
  grep -Fq "$message" "$rendered/invalid.log"
}

expect_render_failure 'Admin API token Secret is required'
expect_render_failure 'ingress.controller.ingressController.env.kong_admin_token' "${gateway_token[@]}"
expect_render_failure 'Admin API token Secret is required' "${auth[@]}" \
  --set ingress.gateway.env.kyorux_admin_auth_token.valueFrom.secretKeyRef.key=""
expect_render_failure 'Admin API token Secret is required' "${auth[@]}" \
  --set ingress.controller.ingressController.env.kong_admin_token.valueFrom.secretKeyRef.optional=true
expect_render_failure 'Admin API requires kyorux_admin_auth=on' \
  --set-string ingress.gateway.env.kyorux_admin_auth=off --set ingress.gateway.env.kyorux_admin_exposure=warn
expect_render_failure 'Admin API requires kyorux_admin_auth=on' "${auth[@]}" \
  --set-string ingress.gateway.customEnv.KONG_KYORUX_ADMIN_AUTH=off

helm lint --strict "$chart" "${auth[@]}"
helm lint --strict "$chart" "${auth[@]}" -f "$chart/ci/kyui-values.yaml" --set kyui.postgresql.enabled=true
helm template kyorux "$chart" -n kyorux "${auth[@]}" > "$rendered/gateway.yaml"
helm template kyorux "$chart" -n kyorux "${insecure[@]}" > "$rendered/insecure.yaml"
grep -A1 'name: KONG_KYORUX_ADMIN_AUTH$' "$rendered/insecure.yaml" | grep -Fq 'value: "off"'
grep -A1 'name: KONG_KYORUX_ADMIN_EXPOSURE$' "$rendered/insecure.yaml" | grep -Fq 'value: "warn"'
grep -A1 'name: KONG_KYORUX_ADMIN_AUTH$' "$rendered/gateway.yaml" | grep -Fq 'value: "on"'
grep -A1 'name: KONG_KYORUX_ADMIN_EXPOSURE$' "$rendered/gateway.yaml" | grep -Fq 'value: "error"'
for var in KONG_KYORUX_ADMIN_AUTH_TOKEN CONTROLLER_KONG_ADMIN_TOKEN; do
  grep -A4 "name: $var$" "$rendered/gateway.yaml" | grep -Fq 'name: kyorux-kic-token'
  grep -A4 "name: $var$" "$rendered/gateway.yaml" | grep -Fq 'key: token'
done

# Previously configured named hashes and the required controller Secret remain supported.
helm template kyorux "$chart" "${controller_token[@]}" \
  --set ingress.gateway.env.kyorux_admin_auth_tokens=kic:rw:$(printf 'a%.0s' {1..64}) > "$rendered/named.yaml"
grep -Fq 'name: KONG_KYORUX_ADMIN_AUTH_TOKENS' "$rendered/named.yaml"

helm template kyorux "$chart" -n kyorux "${auth[@]}" --set adminNetworkPolicy.enabled=true \
  --show-only templates/admin-networkpolicy.yaml > "$rendered/policy.yaml"
grep -Fq 'kind: NetworkPolicy' "$rendered/policy.yaml"
grep -Fq 'app.kubernetes.io/name: gateway' "$rendered/policy.yaml"
grep -Fq 'app.kubernetes.io/name: controller' "$rendered/policy.yaml"
grep -Fq 'kubernetes.io/metadata.name: "kyorux"' "$rendered/policy.yaml"
# The unrestricted rule covers the proxy and status ports. Admin is in the
# controller-only rule, even if the gateway's TLS container port is customized.
for port in 8000 8443 8100; do
  sed -n '/ingress:/,/from:/p' "$rendered/policy.yaml" | grep -Fq "port: $port"
done
if sed -n '/ingress:/,/from:/p' "$rendered/policy.yaml" | grep -Fq 'port: 8444'; then
  echo "Admin port is unrestricted by the NetworkPolicy" >&2
  exit 1
fi
grep -Fq 'port: 8444' "$rendered/policy.yaml"
helm template kyorux "$chart" -n kyorux "${auth[@]}" --set adminNetworkPolicy.enabled=true \
  --set ingress.gateway.admin.tls.containerPort=9444 --set ingress.controller.nameOverride=custom-kic \
  -f "$chart/ci/kyui-values.yaml" --show-only templates/admin-networkpolicy.yaml > "$rendered/custom-policy.yaml"
grep -Fq 'port: 9444' "$rendered/custom-policy.yaml"
grep -Fq 'app.kubernetes.io/name: custom-kic' "$rendered/custom-policy.yaml"
grep -Fq 'app.kubernetes.io/name: kyui' "$rendered/custom-policy.yaml"

version=$(python3 kyorux/dev/release-version.py)
metadata=$(helm show chart "$chart")
app_version=$(sed -n 's/^appVersion: //p' <<< "$metadata" | tr -d '"')
chart_version=$(sed -n 's/^version: //p' <<< "$metadata" | tr -d '"')
if [[ "$chart_version" != "$version" || "$app_version" != "$version" ]]; then
  echo "Chart version and appVersion must match Kyorux $version" >&2
  exit 1
fi
grep -Fq "image: ghcr.io/kyoruxhq/kyorux-gateway:$app_version" "$rendered/gateway.yaml"
grep -Fq 'image: kong/kubernetes-ingress-controller:3.5' "$rendered/gateway.yaml"
if grep -Eq '^# Source: kyorux/templates/|kong-admin-http|gateway-manager' "$rendered/gateway.yaml"; then
  echo "Unexpected console, PostgreSQL, plaintext Admin API or manager resource" >&2
  exit 1
fi

grep -Eq 'path: /status$' "$rendered/gateway.yaml"
grep -Eq 'path: /status/ready$' "$rendered/gateway.yaml"
if grep -Fq 'KONG_KYORUX_READINESS_PG_TIMEOUT' "$rendered/gateway.yaml"; then
  echo "Default gateway unexpectedly sets a readiness deadline" >&2
  exit 1
fi

standalone=(--set ingress.enabled=false)
postgres=("${standalone[@]}" --set standalone.database=postgres,standalone.postgresql.host=db.internal)
helm lint --strict "$chart" "${standalone[@]}"
helm lint --strict "$chart" "${postgres[@]}" --set standalone.postgresql.migrations=bootstrap
helm template kyorux "$chart" --include-crds "${standalone[@]}" > "$rendered/dbless.yaml"
helm template kyorux "$chart" --include-crds "${postgres[@]}" > "$rendered/postgres.yaml"

for manifest in "$rendered/dbless.yaml" "$rendered/postgres.yaml"; do
  if grep -q '^# Source: kyorux/charts/' "$manifest" ||
     grep '^kind:' "$manifest" | grep -Ev '^kind: (Deployment|Service|ConfigMap)$'; then
    echo "Unexpected dependency or optional resource in $manifest" >&2
    exit 1
  fi
  test "$(grep -c '^kind: Deployment$' "$manifest")" = 1
  test "$(grep -c '^kind: Service$' "$manifest")" = 1
  grep -Fq 'name: kyorux-proxy' "$manifest"
  grep -Fq "image: \"ghcr.io/kyoruxhq/kyorux-gateway:$app_version\"" "$manifest"
  grep -Fq 'runAsNonRoot: true' "$manifest"
  grep -Fq 'value: "127.0.0.1:8444 ssl"' "$manifest"
  grep -Fq 'key: token' "$manifest"
  grep -A1 'name: KONG_KYORUX_ADMIN_AUTH$' "$manifest" | grep -F 'value: "on"' >/dev/null
  grep -A1 'name: KONG_KYORUX_ADMIN_EXPOSURE$' "$manifest" | grep -F 'value: "error"' >/dev/null
  grep -A4 'name: KONG_KYORUX_ADMIN_AUTH_TOKEN$' "$manifest" | grep -F 'name: "kyorux-admin-token"' >/dev/null
  grep -A2 'livenessProbe:' "$manifest" | grep -F 'command: [kong-health]' >/dev/null
  grep -A4 'readinessProbe:' "$manifest" | grep -F 'path: /status/ready' >/dev/null
  grep -A4 'readinessProbe:' "$manifest" | grep -F 'timeoutSeconds: 5' >/dev/null
done

grep -Fq 'kind: ConfigMap' "$rendered/dbless.yaml"
grep -Fq 'kong.yml: |-' "$rendered/dbless.yaml"
grep -Fq 'mountPath: /etc/kyorux' "$rendered/dbless.yaml"
grep -Fq 'value: /etc/kyorux/kong.yml' "$rendered/dbless.yaml"
grep -A1 'name: KONG_DATABASE' "$rendered/dbless.yaml" | grep -F 'value: "off"' >/dev/null
grep -A1 'name: KONG_DATABASE' "$rendered/postgres.yaml" | grep -F 'value: postgres' >/dev/null
grep -A4 'name: KONG_PG_PASSWORD' "$rendered/postgres.yaml" | grep -F 'name: "kyorux-postgres"' >/dev/null
grep -A1 'name: KONG_KYORUX_READINESS_PG_TIMEOUT' "$rendered/postgres.yaml" | grep -F 'value: "4000"' >/dev/null
if grep -Eq 'KONG_PG_|KONG_KYORUX_READINESS_PG_TIMEOUT' "$rendered/dbless.yaml" ||
   grep -Eq 'kind: ConfigMap|KONG_DECLARATIVE_CONFIG' "$rendered/postgres.yaml"; then
  echo "Standalone database modes leaked into each other" >&2
  exit 1
fi

helm template kyorux "$chart" --include-crds "${standalone[@]}" \
  --set standalone.hpa.enabled=true,standalone.hpa.minReplicas=3,standalone.pdb.enabled=true > "$rendered/scaled.yaml"
grep -Fq 'minReplicas: 3' "$rendered/scaled.yaml"
grep -Fq 'kind: HorizontalPodAutoscaler' "$rendered/scaled.yaml"
grep -Fq 'kind: PodDisruptionBudget' "$rendered/scaled.yaml"
if grep -q '^  replicas:' "$rendered/scaled.yaml"; then
  echo "Deployment overrides the autoscaler" >&2
  exit 1
fi

for migration in bootstrap:pre-install up:pre-upgrade finish:post-upgrade; do
  phase=${migration%:*}
  helm template kyorux "$chart" "${postgres[@]}" --set standalone.postgresql.migrations="$phase" \
    --show-only templates/migrations.yaml > "$rendered/job.yaml"
  grep -Fq 'kind: Job' "$rendered/job.yaml"
  grep -Fq "helm.sh/hook: \"${migration#*:}\"" "$rendered/job.yaml"
  grep -Fq "args: [\"kong\", \"migrations\", \"$phase\"]" "$rendered/job.yaml"
  grep -Fq 'name: "kyorux-postgres"' "$rendered/job.yaml"
  if grep -Fq 'KYORUX_ADMIN' "$rendered/job.yaml"; then
    echo "Migration Job received Admin API settings" >&2
    exit 1
  fi
done

expect_render_failure 'requires standalone.database=postgres' "${standalone[@]}" --set standalone.postgresql.migrations=bootstrap
expect_render_failure 'standalone.postgresql.host is required' "${standalone[@]}" --set standalone.database=postgres
expect_render_failure 'standalone.admin.tokens requires' "${standalone[@]}" --set standalone.admin.tokens=alice:rw:short
expect_render_failure '/kyui/enabled' "${standalone[@]}" -f "$chart/ci/kyui-values.yaml"
expect_render_failure 'at least 32 characters' "${controller_token[@]}" \
  --set-string ingress.gateway.env.kyorux_admin_auth_token=1234567890123456789012345678901

printf '_format_version: "3.0"\nroutes: [{name: test, paths: [/test]}]\n' > "$rendered/kong.yml"
helm template kyorux "$chart" "${standalone[@]}" --set-file standalone.declarativeConfig="$rendered/kong.yml" \
  --set standalone.admin.tokens=alice:ro:$(printf 'a%.0s' {1..64}) > "$rendered/inline.yaml"
grep -Fq 'paths: [/test]' "$rendered/inline.yaml"
grep -Fq 'checksum/config:' "$rendered/inline.yaml"
grep -Fq 'name: KONG_KYORUX_ADMIN_AUTH_TOKENS' "$rendered/inline.yaml"

helm template kyorux "$chart" "${standalone[@]}" --set standalone.configMap=kyorux-config \
  --include-crds > "$rendered/external.yaml"
grep -Fq 'name: "kyorux-config"' "$rendered/external.yaml"
if grep -Eq '^kind: ConfigMap|checksum/config|/hello' "$rendered/external.yaml"; then
  echo "External configuration also rendered the inline config" >&2
  exit 1
fi

probes=("${auth[@]}" -f "$chart/values-postgres-probes.yaml" --set ingress.gateway.env.database=postgres)
helm lint --strict "$chart" "${probes[@]}"
helm template kyorux "$chart" "${probes[@]}" \
  --show-only charts/ingress/charts/gateway/templates/deployment.yaml > "$rendered/probes.yaml"
sed -n '/readinessProbe:/,/livenessProbe:/p' "$rendered/probes.yaml" > "$rendered/ready"
sed -n '/livenessProbe:/,/resources:/p' "$rendered/probes.yaml" > "$rendered/live"
grep -Fq 'exec:' "$rendered/live"
grep -Fq -- '- kong-health' "$rendered/live"
if grep -Fq 'httpGet:' "$rendered/live"; then
  echo "Gateway liveness retained the inherited HTTP handler" >&2
  exit 1
fi
grep -Eq 'path: /status/ready$' "$rendered/ready"
grep -Eq 'timeoutSeconds: 5$' "$rendered/ready"
grep -A1 'name: KONG_KYORUX_READINESS_PG_TIMEOUT' "$rendered/probes.yaml" | grep -F 'value: "4000"' >/dev/null
if helm template kyorux "$chart" "${probes[@]}" --set ingress.gateway.readinessProbe.timeoutSeconds=4 \
  > "$rendered/invalid.log" 2>&1; then
  echo "Gateway accepted a database budget equal to the probe timeout" >&2
  exit 1
fi
grep -Fq 'kyorux_readiness_pg_timeout must be' "$rendered/invalid.log"

helm template kyorux "$chart" -n kyorux "${auth[@]}" -f "$chart/ci/kyui-values.yaml" > "$rendered/kyui-external.yaml"
grep -Fq 'image: "ghcr.io/kyoruxhq/kyorux-ui:1.0.2"' "$rendered/kyui-external.yaml"
grep -Fq 'KYUI_KYORUX_URL: "https://kyorux-gateway-admin.kyorux.svc:8444"' "$rendered/kyui-external.yaml"
grep -Fq 'path: /healthz' "$rendered/kyui-external.yaml"
if grep -Fq 'kyorux-kyui-postgresql' "$rendered/kyui-external.yaml"; then
  echo "The external database configuration unexpectedly deploys PostgreSQL" >&2
  exit 1
fi

helm template kyorux "$chart" -n kyorux "${auth[@]}" -f "$chart/ci/kyui-values.yaml" \
  --set kyui.image.repository=registry.example.test/console --set-string kyui.image.tag=custom \
  --set 'kyui.image.pullSecrets[0]=registry' > "$rendered/kyui-custom-image.yaml"
grep -Fq 'image: "registry.example.test/console:custom"' "$rendered/kyui-custom-image.yaml"
grep -Fq 'name: "registry"' "$rendered/kyui-custom-image.yaml"

helm template kyorux "$chart" -n kyorux -f "$chart/ci/kyui-values.yaml" \
  -f "$chart/values-admin-auth.yaml" --set kyui.postgresql.enabled=true > "$rendered/kyui-demo.yaml"
grep -Fq 'name: kyorux-kyui-postgresql' "$rendered/kyui-demo.yaml"
grep -Fq 'name: kyorux-kic-token' "$rendered/kyui-demo.yaml"

if helm template kyorux "$chart" "${auth[@]}" --set kyui.enabled=true > "$rendered/invalid.log" 2>&1; then
  echo "KyUI accepted missing Secret settings" >&2
  exit 1
fi
grep -Fq '/kyui/database/existingSecret' "$rendered/invalid.log"

# Exercise the parent templates without the optional ingress chart context.
without_ingress="$rendered/without-ingress"
mkdir -p "$without_ingress"
sed '/^dependencies:/,$d' "$chart/Chart.yaml" > "$without_ingress/Chart.yaml"
cp -r "$chart/templates" "$chart/values.yaml" "$chart/values.schema.json" "$without_ingress/"
helm template kyorux "$without_ingress" --set adminNetworkPolicy.enabled=true > "$rendered/no-ingress.yaml"
if grep -q '^kind:' "$rendered/no-ingress.yaml"; then
  echo "Unexpected resources without ingress or KyUI" >&2
  exit 1
fi
if helm template kyorux "$without_ingress" -f "$chart/ci/kyui-values.yaml" > "$rendered/invalid.log" 2>&1; then
  echo "KyUI accepted a missing gateway URL without ingress" >&2
  exit 1
fi
grep -Fq 'kyui.admin.url is required when the gateway is disabled' "$rendered/invalid.log"
helm template kyorux "$without_ingress" -f "$chart/ci/kyui-values.yaml" \
  --set kyui.admin.url=https://gateway.example.test \
  --set kyui.image.repository=registry.example.test/console --set-string kyui.image.tag=custom > "$rendered/kyui-no-ingress.yaml"
grep -Fq 'KYUI_KYORUX_URL: "https://gateway.example.test"' "$rendered/kyui-no-ingress.yaml"
grep -Fq 'image: "registry.example.test/console:custom"' "$rendered/kyui-no-ingress.yaml"

# Keep a proxy override in the old values to guard the values pass-through.
cat kyorux/k8s/values-dropin.yaml > "$rendered/old-values.yaml"
cat >> "$rendered/old-values.yaml" <<'YAML'
  proxy:
    type: ClusterIP
  manager:
    enabled: false
  env:
    kyorux_admin_audit_log: /dev/stdout
YAML
{ printf 'ingress:\n'; sed 's/^/  /' "$rendered/old-values.yaml"; } > "$rendered/migrated-values.yaml"
kong_chart="$chart/charts/ingress"
helm template kong "$kong_chart" -n kong -f "$rendered/old-values.yaml" > "$rendered/kong.yaml"
helm template kong "$chart" -n kong "${insecure[@]}" -f "$rendered/migrated-values.yaml" > "$rendered/upgrade.yaml"
# Each render generates a fresh webhook keypair. Compare resource configuration
# and keep generated TLS material out of CI output.
for release in kong upgrade; do
  sed -E -e 's|^# Source: kyorux/charts/|# Source: |' \
    -e 's/^( +)(tls\.crt|tls\.key|caBundle): .*/\1\2: REDACTED/' \
    "$rendered/$release.yaml" > "$rendered/$release-normalized.yaml"
done
# The explicit opt-out adds two environment variables with the original
# runtime defaults. Compare every other part of the migrated resources.
sed -i -e '/name: KONG_KYORUX_ADMIN_AUTH$/,+1d' \
  -e '/name: KONG_KYORUX_ADMIN_EXPOSURE$/,+1d' "$rendered/upgrade-normalized.yaml"
diff -u "$rendered/kong-normalized.yaml" "$rendered/upgrade-normalized.yaml"

# Test the existing upstream image override for a digest-pinned KIC mirror.
mirror=ghcr.io/kyoruxhq/kubernetes-ingress-controller@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
helm template kyorux "$chart" -n kyorux "${auth[@]}" \
  --set-string ingress.controller.ingressController.image.unifiedRepoTag="$mirror" \
  --set-string ingress.controller.ingressController.image.effectiveSemver=3.5.0 > "$rendered/mirror.yaml"
grep -Fq "image: $mirror" "$rendered/mirror.yaml"

# The generated dependency archive must not duplicate the unpacked subchart
# in the distributed package. Check that the package renders by itself.
helm package "$chart" --destination "$package_dir"
package="$package_dir/kyorux-$version.tgz"
tar -tzf "$package" > "$rendered/package-files"
sort "$rendered/package-files" | uniq -d > "$rendered/duplicates"
if [[ -s "$rendered/duplicates" ]]; then
  echo "Duplicate files in the packaged chart" >&2
  exit 1
fi
# Even disabled dependencies and their licenses must be present in the archive.
for dependency in ingress ingress/charts/kong ingress/charts/kong/charts/postgresql ingress/charts/kong/charts/postgresql/charts/common; do
  grep -Fxq "kyorux/charts/$dependency/Chart.yaml" "$rendered/package-files"
  grep -Fxq "kyorux/charts/$dependency/LICENSE" "$rendered/package-files"
done
helm lint --strict "$package" "${auth[@]}"
helm template kyorux "$package" --include-crds "${standalone[@]}" > "$rendered/standalone-package.yaml"
diff -u "$rendered/dbless.yaml" "$rendered/standalone-package.yaml"
helm template kyorux "$package" -n kyorux "${auth[@]}" > "$rendered/package.yaml"
for source in gateway package; do
  sed -E 's/^( +)(tls\.crt|tls\.key|caBundle): .*/\1\2: REDACTED/' \
    "$rendered/$source.yaml" > "$rendered/$source-normalized.yaml"
done
diff -u "$rendered/gateway-normalized.yaml" "$rendered/package-normalized.yaml"
