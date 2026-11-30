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
{{- else -}}
{{- $s3 := .Values.storage.s3 -}}
s3:
  bucket: {{ $s3.bucket | quote }}
  forcepathstyle: {{ $s3.forcePathStyle }}
  region: {{ $s3.region | quote }}
  {{- with $s3.regionEndpoint }}
  regionendpoint: {{ . | quote }}
  {{- end }}
  rootdirectory: {{ include "nebari-oci-mirror.rootDirectory" . | quote }}
{{- end -}}
{{- end -}}

{{/* Prefix inside the bucket. Each release defaults to its own, so releases sharing a bucket never share a storage location. */}}
{{- define "nebari-oci-mirror.rootDirectory" -}}
{{- default (printf "/%s/%s" .Release.Namespace .Release.Name) .Values.storage.s3.rootDirectory -}}
{{- end -}}

{{/* Value rules a bare helm lint must tolerate. They are checked here, not in values.schema.json, so lint passes with no values while an install without them fails. Included at the top of deployment.yaml. */}}
{{- define "nebari-oci-mirror.validate" -}}
{{- if eq .Values.storage.type "s3" -}}
{{- $_ := required "storage.s3.bucket is required when storage.type is s3" .Values.storage.s3.bucket -}}
{{- /* Always required: without an endpoint Distribution checks it is a known AWS region (s3-aws/s3.go:218-224); with one, aws-sdk-go v1 signs with it and fails every request with MissingRegion when it is empty (aws/session/session.go:906-911, aws/corehandlers/handlers.go:224-226). S3-compatible stores accept any value, such as us-east-1. */ -}}
{{- $_ := required "storage.s3.region is required (S3-compatible stores accept any value, such as us-east-1)" .Values.storage.s3.region -}}
{{- if eq .Values.storage.s3.auth "staticKeys" -}}
{{- $_ := required "storage.s3.existingSecret is required when storage.s3.auth is staticKeys" .Values.storage.s3.existingSecret -}}
{{- end -}}
{{- end -}}
{{- if and .Values.networkPolicy.enabled (not .Values.callers) -}}
{{- fail "callers is required while networkPolicy.enabled is true: list at least one namespace allowed to reach the mirror" -}}
{{- end -}}
{{- end -}}

{{/* The cleanup sidecar's loop: delete blob data older than maxAgeMinutes, every intervalMinutes. It runs as PID 1, which gets no default signal handling, so it traps TERM and sleeps in the background to exit promptly on shutdown (Recreate waits for it). Errors are left visible in the logs; the blobs directory only exists after the first fetch. */}}
{{- define "nebari-oci-mirror.cleanupCommand" -}}
{{- $c := .Values.cache.cleanup -}}
{{- $dir := "/var/lib/registry/docker/registry/v2/blobs" -}}
{{- printf "trap 'exit 0' TERM; while true; do if [ -d %s ]; then find %s -type f -name data -mmin +%d -delete; fi; sleep %d & wait $!; done" $dir $dir (int $c.maxAgeMinutes) (mul (int $c.intervalMinutes) 60) -}}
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
  # TTL expiry only removes link files, never the data, so it cannot bound
  # storage; age-based cleanup does that instead. "0" also means no scheduler
  # state file in storage.
  ttl: "0"
# No storage.cache section: without a blob descriptor cache every lookup reads
# storage, so data removed by age is a miss and is re-fetched from upstream.
# No storage.delete: in proxy mode only TTL expiry deletes, and the TTL is off.
storage:
  redirect:
    disable: true
{{ include "nebari-oci-mirror.storageDriver" . | indent 2 }}
{{- end -}}
