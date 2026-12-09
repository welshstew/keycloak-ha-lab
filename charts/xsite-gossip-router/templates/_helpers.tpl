{{- define "gr.name" -}}{{ .Release.Name }}{{- end -}}
{{- define "gr.labels" -}}
app.kubernetes.io/name: xsite-gossip-router
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version }}
{{- end -}}
{{- define "gr.selector" -}}
app.kubernetes.io/name: xsite-gossip-router
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}
