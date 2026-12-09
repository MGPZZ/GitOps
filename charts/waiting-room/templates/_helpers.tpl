{{- define "waiting-room.redisEnv" -}}
- name: REDIS_HOST
  value: {{ .Values.valkey.host | quote }}
- name: REDIS_PORT
  value: {{ .Values.valkey.port | quote }}
- name: REDIS_TLS
  value: "true"
- name: REDIS_CLUSTER
  value: "true"
{{- end -}}

{{- define "waiting-room.upstreamEnv" -}}
- name: FRONTEND_NAMESPACE
  value: {{ .Values.frontendNamespace | quote }}
- name: FRONTEND_STABLE_SERVICE
  value: {{ .Values.frontendStableService | quote }}
- name: FRONTEND_CANARY_SERVICE
  value: {{ .Values.frontendCanaryService | quote }}
- name: FRONTEND_SERVICE_PORT
  value: {{ .Values.frontendServicePort | quote }}
- name: UPSTREAM_HTTP_ROUTE_NAME
  value: {{ .Values.upstreamHttpRouteName | quote }}
{{- end -}}

