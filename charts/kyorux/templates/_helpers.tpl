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
