{{- define "nebari-oci-mirror.name" -}}
{{- .Chart.Name | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "nebari-oci-mirror.fullname" -}}
{{- if contains .Chart.Name .Release.Name -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-%s" .Release.Name .Chart.Name | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}

{{- define "nebari-oci-mirror.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "nebari-oci-mirror.selectorLabels" -}}
app.kubernetes.io/name: {{ include "nebari-oci-mirror.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{- define "nebari-oci-mirror.labels" -}}
helm.sh/chart: {{ include "nebari-oci-mirror.chart" . }}
{{ include "nebari-oci-mirror.selectorLabels" . }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end -}}

{{- define "nebari-oci-mirror.serviceAccountName" -}}
{{- include "nebari-oci-mirror.fullname" . -}}
{{- end -}}

{{/* Image reference: repository[:tag]@digest when a digest is set, else repository:tag. */}}
{{- define "nebari-oci-mirror.image" -}}
{{- $i := .Values.image -}}
{{- if and $i.digest $i.tag -}}
{{- printf "%s:%s@%s" $i.repository $i.tag $i.digest -}}
{{- else if $i.digest -}}
{{- printf "%s@%s" $i.repository $i.digest -}}
{{- else -}}
{{- printf "%s:%s" $i.repository (required "image.tag or image.digest is required" $i.tag) -}}
{{- end -}}
{{- end -}}

{{/* In-cluster host clients use. The NIC root CA only signs names under svc and svc.cluster.local. */}}
{{- define "nebari-oci-mirror.serviceHost" -}}
{{- printf "%s.%s.svc" (include "nebari-oci-mirror.fullname" .) .Release.Namespace -}}
{{- end -}}

{{/* Restricted Pod Security container context. Argument: the UID (int). */}}
{{- define "nebari-oci-mirror.containerSecurityContext" -}}
runAsNonRoot: true
runAsUser: {{ . }}
runAsGroup: {{ . }}
readOnlyRootFilesystem: true
allowPrivilegeEscalation: false
capabilities:
  drop: [ALL]
seccompProfile:
  type: RuntimeDefault
{{- end -}}

{{/* Storage driver section of the Distribution config. */}}
{{- define "nebari-oci-mirror.storageDriver" -}}
{{- if eq .Values.storage.type "filesystem" -}}
filesystem:
  rootdirectory: /var/lib/registry
{{- end -}}
{{- end -}}

{{/* Value rules a bare helm lint must tolerate. They are checked here, not in values.schema.json, so lint passes with no values while an install without them fails. Included at the top of deployment.yaml. */}}
{{- define "nebari-oci-mirror.validate" -}}
{{- if eq .Values.storage.type "s3" -}}
{{- fail "S3 storage is not implemented yet; set storage.type: filesystem" -}}
{{- end -}}
{{- end -}}

{{/* The Distribution config (config.yml). Proxy mode sets no http.secret: it is only used for uploads, which a pull-through cache refuses. */}}
{{- define "nebari-oci-mirror.config" -}}
version: 0.1
log:
  level: info
  formatter: json
http:
  addr: :5000
  tls:
    certificate: /etc/distribution/tls/tls.crt
    key: /etc/distribution/tls/tls.key
  headers:
    X-Content-Type-Options: [nosniff]
proxy:
  remoteurl: {{ .Values.upstream.url | quote }}
  ttl: {{ .Values.cache.ttl | quote }}
storage:
  delete:
    enabled: true
  redirect:
    disable: true
  cache:
    blobdescriptor: inmemory
{{ include "nebari-oci-mirror.storageDriver" . | indent 2 }}
{{- end -}}
