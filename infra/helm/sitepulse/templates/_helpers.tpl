{{/*
Common labels for every resource.
*/}}
{{- define "sitepulse.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
app.kubernetes.io/name: {{ .Chart.Name }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: sitepulse
{{- end }}

{{/*
Selector labels for one component. Usage: include "sitepulse.selectorLabels" (dict "root" . "component" "server")
*/}}
{{- define "sitepulse.selectorLabels" -}}
app.kubernetes.io/name: {{ .root.Chart.Name }}
app.kubernetes.io/instance: {{ .root.Release.Name }}
app.kubernetes.io/component: {{ .component }}
{{- end }}

{{/*
Full labels for one component (common labels plus the component).
*/}}
{{- define "sitepulse.componentLabels" -}}
{{ include "sitepulse.labels" .root }}
app.kubernetes.io/component: {{ .component }}
{{- end }}

{{/*
Image reference. Usage: include "sitepulse.image" .Values.server.image
*/}}
{{- define "sitepulse.image" -}}
{{- printf "%s:%s" .repository (toString .tag) -}}
{{- end }}

{{/*
Name of the existing database Secret. Fails the render if it is not set.
*/}}
{{- define "sitepulse.databaseSecret" -}}
{{- required "database.existingSecret is required: create the Secret first (see README.md)" .Values.database.existingSecret -}}
{{- end }}

{{/*
Volume that exposes only the database URL key of the Secret as a read-only file.
*/}}
{{- define "sitepulse.databaseUrlVolume" -}}
- name: database-url
  secret:
    secretName: {{ include "sitepulse.databaseSecret" . }}
    items:
      - key: {{ .Values.database.urlKey }}
        path: {{ .Values.databaseUrlFile.fileName }}
    defaultMode: 0440
{{- end }}

{{- define "sitepulse.databaseUrlMount" -}}
- name: database-url
  mountPath: {{ .Values.databaseUrlFile.mountPath }}
  readOnly: true
{{- end }}

{{/*
Init container for the server and worker: wait until the migrations bundled in the given image
are applied. Usage: include "sitepulse.waitForMigrations" (dict "root" . "image" .Values.server.image)
*/}}
{{- define "sitepulse.waitForMigrations" -}}
- name: wait-for-migrations
  image: {{ include "sitepulse.image" .image }}
  imagePullPolicy: {{ .image.pullPolicy }}
  command: ["node", "/scripts/wait-for-migrations.cjs"]
  env:
    - name: DATABASE_URL_FILE
      valueFrom:
        configMapKeyRef:
          name: sitepulse-config
          key: DATABASE_URL_FILE
    - name: MIGRATIONS_PATH
      value: {{ .root.Values.waitForMigrations.migrationsPath | quote }}
    - name: POLL_INTERVAL_SECONDS
      value: {{ .root.Values.waitForMigrations.pollIntervalSeconds | quote }}
  volumeMounts:
    {{- include "sitepulse.databaseUrlMount" .root | nindent 4 }}
    - name: scripts
      mountPath: /scripts
      readOnly: true
  securityContext:
    {{- toYaml .root.Values.nodeSecurityContext.container | nindent 4 }}
  resources:
    {{- toYaml .root.Values.waitForMigrations.resources | nindent 4 }}
{{- end }}

{{/*
Volume with the wait-for-migrations script.
*/}}
{{- define "sitepulse.scriptsVolume" -}}
- name: scripts
  configMap:
    name: sitepulse-scripts
    defaultMode: 0444
{{- end }}
