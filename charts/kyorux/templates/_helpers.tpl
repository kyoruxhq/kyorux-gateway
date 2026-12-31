{{- define "kyorux.kyui.name" -}}
{{- printf "%s-kyui" .Release.Name -}}
{{- end -}}

{{- define "kyorux.kyui.labels" -}}
app.kubernetes.io/name: kyui
app.kubernetes.io/instance: {{ .Release.Name | quote }}
{{- end -}}

{{- define "kyorux.kyui.adminURL" -}}
{{- with .Values.kyui.admin.url -}}
  {{- . -}}
{{- else -}}
  {{- with (dig "ingress" "Subcharts" "gateway" nil .Subcharts) -}}
    {{- if not (and .Values.admin.enabled .Values.admin.tls.enabled) -}}
      {{- fail "kyui.admin.url is required when the gateway Admin API TLS Service is disabled" -}}
    {{- end -}}
    {{- printf "https://%s-admin.%s.svc:%v" (include "kong.fullname" .) (include "kong.namespace" .) .Values.admin.tls.servicePort -}}
  {{- else -}}
    {{- fail "kyui.admin.url is required when the gateway is disabled" -}}
  {{- end -}}
{{- end -}}
{{- end -}}

{{- define "kyorux.gateway.labels" -}}
app.kubernetes.io/name: kyorux-gateway
app.kubernetes.io/instance: {{ .Release.Name | quote }}
{{- end -}}

{{- define "kyorux.gateway.pod" -}}
automountServiceAccountToken: false
{{- with .image.pullSecrets }}
imagePullSecrets:
  {{- range . }}
  - name: {{ . | quote }}
  {{- end }}
{{- end }}
{{- end -}}

{{- define "kyorux.gateway.container" -}}
{{- $gateway := .Values.standalone -}}
image: {{ printf "%s:%s" $gateway.image.repository (default .Chart.AppVersion $gateway.image.tag) | quote }}
resources: {{ toYaml $gateway.resources | nindent 2 }}
securityContext:
  runAsNonRoot: true
  runAsUser: 1000
  runAsGroup: 1000
  allowPrivilegeEscalation: false
  capabilities:
    drop: ["ALL"]
  seccompProfile:
    type: RuntimeDefault
{{- end -}}

{{- define "kyorux.gateway.postgresEnv" -}}
- name: KONG_DATABASE
  value: postgres
- name: KONG_PG_HOST
  value: {{ required "standalone.postgresql.host is required for PostgreSQL" .host | quote }}
- name: KONG_PG_PORT
  value: {{ .port | quote }}
- name: KONG_PG_DATABASE
  value: {{ .database | quote }}
- name: KONG_PG_USER
  value: {{ .user | quote }}
- name: KONG_PG_PASSWORD
  valueFrom:
    secretKeyRef:
      name: {{ .existingSecret | quote }}
      key: password
- name: KONG_PG_SSL
  value: {{ ternary "on" "off" .ssl | quote }}
- name: KONG_PG_SSL_VERIFY
  value: {{ ternary "on" "off" .ssl | quote }}
{{- end -}}
