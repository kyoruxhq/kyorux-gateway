#!/usr/bin/env bash
set -euo pipefail

chart=charts/kyorux
rendered=$(mktemp -d)
trap 'rm -rf "$rendered"' EXIT
helm repo add kong https://charts.konghq.com
helm dependency build "$chart"

helm lint --strict "$chart"
helm lint --strict "$chart" -f "$chart/ci/kyui-values.yaml" --set kyui.postgresql.enabled=true
helm template kyorux "$chart" -n kyorux > "$rendered/gateway.yaml"

app_version=$(helm show chart "$chart" | sed -n 's/^appVersion: //p' | tr -d '"')
grep -Fq "image: ghcr.io/kyoruxhq/kyorux-gateway:$app_version" "$rendered/gateway.yaml"
if grep -Eq '^# Source: kyorux/templates/|kong-admin-http|gateway-manager' "$rendered/gateway.yaml"; then
  echo "Unexpected console, PostgreSQL, plaintext Admin API or manager resource" >&2
  exit 1
fi

helm template kyorux "$chart" -n kyorux -f "$chart/ci/kyui-values.yaml" > "$rendered/kyui-external.yaml"
grep -Fq 'KYUI_KYORUX_URL: "https://kyorux-gateway-admin.kyorux.svc:8444"' "$rendered/kyui-external.yaml"
grep -Fq 'path: /healthz' "$rendered/kyui-external.yaml"
if grep -Fq 'kyorux-kyui-postgresql' "$rendered/kyui-external.yaml"; then
  echo "The external database configuration unexpectedly deploys PostgreSQL" >&2
  exit 1
fi

helm template kyorux "$chart" -n kyorux -f "$chart/ci/kyui-values.yaml" \
  -f "$chart/values-admin-auth.yaml" --set kyui.postgresql.enabled=true > "$rendered/kyui-demo.yaml"
grep -Fq 'name: kyorux-kyui-postgresql' "$rendered/kyui-demo.yaml"
grep -Fq 'name: kyorux-kic-token' "$rendered/kyui-demo.yaml"

if helm template kyorux "$chart" --set kyui.enabled=true > "$rendered/invalid.log" 2>&1; then
  echo "KyUI accepted missing image and Secret settings" >&2
  exit 1
fi
grep -Fq '/kyui/database/existingSecret' "$rendered/invalid.log"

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
kong_chart="$chart/charts/ingress-0.24.0.tgz"
helm template kong "$kong_chart" -n kong -f "$rendered/old-values.yaml" > "$rendered/kong.yaml"
helm template kong "$chart" -n kong -f "$rendered/migrated-values.yaml" > "$rendered/upgrade.yaml"
# Each render generates a fresh webhook keypair. Compare resource configuration
# and keep generated TLS material out of CI output.
for release in kong upgrade; do
  sed -E -e 's|^# Source: kyorux/charts/|# Source: |' \
    -e 's/^( +)(tls\.crt|tls\.key|caBundle): .*/\1\2: REDACTED/' \
    "$rendered/$release.yaml" > "$rendered/$release-normalized.yaml"
done
diff -u "$rendered/kong-normalized.yaml" "$rendered/upgrade-normalized.yaml"
