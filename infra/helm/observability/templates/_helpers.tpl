{{/*
Common labels for every resource.
*/}}
{{- define "observability.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: sitepulse-observability
{{- end }}

{{/*
Selector labels for one component. Usage: include "observability.selectorLabels" (dict "root" . "name" "prometheus")
*/}}
{{- define "observability.selectorLabels" -}}
app.kubernetes.io/name: {{ .name }}
app.kubernetes.io/instance: {{ .root.Release.Name }}
{{- end }}

{{/*
Full labels for one component, including the version it runs.
Usage: include "observability.componentLabels" (dict "root" . "name" "prometheus" "version" "v3.13.7")
*/}}
{{- define "observability.componentLabels" -}}
{{ include "observability.labels" .root }}
{{ include "observability.selectorLabels" . }}
app.kubernetes.io/version: {{ .version | quote }}
{{- end }}

{{/*
Image reference. Refuses floating tags: every image must be pinned to a release.
Usage: include "observability.image" .Values.prometheus.image
*/}}
{{- define "observability.image" -}}
{{- $tag := toString .tag -}}
{{- if or (eq $tag "") (eq $tag "latest") (eq $tag "main") (eq $tag "master") -}}
{{- fail (printf "image %s must be pinned to a release tag, not %q" .repository $tag) -}}
{{- end -}}
{{- printf "%s:%s" .repository $tag -}}
{{- end }}

{{/*
API group of each kube-state-metrics collector. Only these collectors can be enabled, so the
ClusterRole can never grow by accident. Secrets and ConfigMaps are deliberately absent.
*/}}
{{- define "observability.ksmCollectorGroups" -}}
deployments: apps
replicasets: apps
jobs: batch
namespaces: core
nodes: core
persistentvolumeclaims: core
pods: core
services: core
{{- end }}
