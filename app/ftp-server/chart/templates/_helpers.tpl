{{- define "ftp-server.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "ftp-server.fullname" -}}
{{- if .Values.fullnameOverride }}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- $name := default .Chart.Name .Values.nameOverride }}
{{- if contains $name .Release.Name }}
{{- .Release.Name | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}
{{- end }}

{{- define "ftp-server.selectorLabels" -}}
app.kubernetes.io/name: {{ include "ftp-server.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{- define "ftp-server.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{ include "ftp-server.selectorLabels" . }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{- define "ftp-server.kind" -}}
{{- $kind := .Values.workload.kind }}
{{- if not (has $kind (list "Deployment" "StatefulSet" "Singleton")) }}
{{- fail (printf "workload.kind must be Deployment, StatefulSet or Singleton, got %q" $kind) }}
{{- end }}
{{- $kind }}
{{- end }}

{{- define "ftp-server.apiVersion" -}}
{{- if .Values.workload.apiVersion }}
{{- .Values.workload.apiVersion }}
{{- else if eq (include "ftp-server.kind" .) "Singleton" }}
{{- "odickins.github.io/v1" }}
{{- else }}
{{- "apps/v1" }}
{{- end }}
{{- end }}

{{- define "ftp-server.adminSecret" -}}
{{- default (printf "%s-admin" (include "ftp-server.fullname" .)) .Values.admin.existingSecret }}
{{- end }}

{{- define "ftp-server.tlsSecret" -}}
{{- default (printf "%s-tls" (include "ftp-server.fullname" .)) .Values.tls.existingSecret }}
{{- end }}

{{/* Passive port numbers, min..max inclusive, space separated. Empty when FTPS is off. */}}
{{- define "ftp-server.passivePorts" -}}
{{- if .Values.ftps.enabled }}
{{- $min := int .Values.passive.min }}
{{- $max := int .Values.passive.max }}
{{- range $p := untilStep $min (int (add $max 1)) 1 }}{{ $p }} {{ end }}
{{- end }}
{{- end }}

{{/* Fails on values that would render a broken release. Renders nothing. */}}
{{- define "ftp-server.validate" -}}
{{- $kind := include "ftp-server.kind" . }}
{{- if not (or .Values.ftps.enabled .Values.sftp.enabled) }}{{ fail "enable ftps and/or sftp" }}{{ end }}
{{- $svc := list }}
{{- $ctr := list }}
{{- if .Values.ftps.enabled }}
{{- if lt (int .Values.ftps.containerPort) 1024 }}{{ fail "ftps.containerPort must be >= 1024 (container runs without root)" }}{{ end }}
{{- $min := int .Values.passive.min }}
{{- $max := int .Values.passive.max }}
{{- if lt $min 1024 }}{{ fail "passive.min must be >= 1024 (container runs without root)" }}{{ end }}
{{- if lt $max $min }}{{ fail "passive.max must be >= passive.min" }}{{ end }}
{{- if gt (sub $max $min) 99 }}{{ fail "passive: at most 100 ports (each is a Service port)" }}{{ end }}
{{- $svc = append $svc (int .Values.ftps.port) }}
{{- $ctr = append $ctr (int .Values.ftps.containerPort) }}
{{- range $p := untilStep $min (int (add $max 1)) 1 }}
{{- $svc = append $svc $p }}
{{- $ctr = append $ctr $p }}
{{- end }}
{{- end }}
{{- if .Values.sftp.enabled }}
{{- if lt (int .Values.sftp.containerPort) 1024 }}{{ fail "sftp.containerPort must be >= 1024 (container runs without root)" }}{{ end }}
{{- $svc = append $svc (int .Values.sftp.port) }}
{{- $ctr = append $ctr (int .Values.sftp.containerPort) }}
{{- end }}
{{- if and .Values.service.nodePortEqualsPort (ne .Values.service.type "ClusterIP") }}
{{- range $p := $svc }}
{{- if or (lt $p 30000) (gt $p 32767) }}{{ fail (printf "service.nodePortEqualsPort: port %d is outside the NodePort range 30000-32767" $p) }}{{ end }}
{{- end }}
{{- end }}
{{- if not (regexMatch "^[0-9]{1,3}$" (toString .Values.passwordMinEntropy)) }}{{ fail "passwordMinEntropy must be a whole number" }}{{ end }}
{{- if ne (len $svc) (len (uniq $svc)) }}{{ fail "service ports overlap: ftps.port, sftp.port and the passive range must all differ" }}{{ end }}
{{- if ne (len $ctr) (len (uniq $ctr)) }}{{ fail "container ports overlap: ftps.containerPort, sftp.containerPort and the passive range must all differ" }}{{ end }}
{{- range $k := list "app.kubernetes.io/name" "app.kubernetes.io/instance" }}
{{- if hasKey $.Values.podLabels $k }}{{ fail (printf "podLabels must not set %s (used by the selector)" $k) }}{{ end }}
{{- end }}
{{- if and (eq $kind "StatefulSet") (or .Values.persistence.state.existingClaim .Values.persistence.data.existingClaim) }}
{{- fail "persistence.*.existingClaim is not supported with StatefulSet (it always creates claims)" }}
{{- end }}
{{- if and (eq $kind "Singleton") (eq .Values.workload.pvcRetentionWhenDeleted "Delete") (or .Values.persistence.state.existingClaim .Values.persistence.data.existingClaim) }}
{{- fail "pvcRetentionWhenDeleted: Delete with an existingClaim would delete that claim with the Singleton" }}
{{- end }}
{{- end }}

{{/* PVC spec. Call with (dict "root" $ "size" "10Gi"). */}}
{{- define "ftp-server.pvcSpec" -}}
accessModes:
  {{- toYaml .root.Values.persistence.accessModes | nindent 2 }}
{{- with .root.Values.persistence.storageClassName }}
storageClassName: {{ . }}
{{- end }}
resources:
  requests:
    storage: {{ .size }}
{{- end }}

{{/* Claims as name -> values, for the loops in workload.yaml and pvc.yaml. */}}
{{- define "ftp-server.claims" -}}
{{- toYaml (dict "state" .Values.persistence.state "data" .Values.persistence.data) }}
{{- end }}

{{/* Pod template (metadata + spec). PVC volumes are added here only for Deployment or when persistence is off. */}}
{{- define "ftp-server.podTemplate" -}}
{{- $kind := include "ftp-server.kind" . -}}
{{- include "ftp-server.validate" . -}}
{{- $fullname := include "ftp-server.fullname" . -}}
{{- $probe := list "wget" "-q" "-O" "/dev/null" "http://127.0.0.1:10000/healthz" -}}
metadata:
  labels:
    {{- include "ftp-server.selectorLabels" . | nindent 4 }}
    {{- with .Values.podLabels }}
    {{- toYaml . | nindent 4 }}
    {{- end }}
  annotations:
    checksum/config: {{ include (print $.Template.BasePath "/configmap.yaml") . | sha256sum }}
    {{- if not .Values.admin.existingSecret }}
    checksum/admin: {{ include (print $.Template.BasePath "/secret-admin.yaml") . | sha256sum }}
    {{- end }}
    {{- with .Values.podAnnotations }}
    {{- toYaml . | nindent 4 }}
    {{- end }}
spec:
  serviceAccountName: {{ $fullname }}
  automountServiceAccountToken: false
  enableServiceLinks: false
  terminationGracePeriodSeconds: {{ .Values.terminationGracePeriodSeconds }}
  {{- with .Values.podSecurityContext }}
  securityContext:
    {{- toYaml . | nindent 4 }}
  {{- end }}
  {{- with .Values.imagePullSecrets }}
  imagePullSecrets:
    {{- toYaml . | nindent 4 }}
  {{- end }}
  containers:
    - name: sftpgo
      image: "{{ .Values.image.repository }}:{{ .Values.image.tag | default .Chart.AppVersion }}"
      imagePullPolicy: {{ .Values.image.pullPolicy }}
      {{- with .Values.securityContext }}
      securityContext:
        {{- toYaml . | nindent 8 }}
      {{- end }}
      envFrom:
        - configMapRef:
            name: {{ $fullname }}
      env:
        - name: SFTPGO_DEFAULT_ADMIN_USERNAME
          valueFrom:
            secretKeyRef:
              name: {{ include "ftp-server.adminSecret" . }}
              key: username
        - name: SFTPGO_DEFAULT_ADMIN_PASSWORD
          valueFrom:
            secretKeyRef:
              name: {{ include "ftp-server.adminSecret" . }}
              key: password
        {{- with .Values.extraEnv }}
        {{- toYaml . | nindent 8 }}
        {{- end }}
      ports:
        {{- if .Values.ftps.enabled }}
        - name: ftps
          containerPort: {{ .Values.ftps.containerPort }}
          protocol: TCP
        {{- range $p := splitList " " (trim (include "ftp-server.passivePorts" .)) }}
        - name: pasv-{{ $p }}
          containerPort: {{ $p }}
          protocol: TCP
        {{- end }}
        {{- end }}
        {{- if .Values.sftp.enabled }}
        - name: sftp
          containerPort: {{ .Values.sftp.containerPort }}
          protocol: TCP
        {{- end }}
      # Telemetry listens on 127.0.0.1 only, so probes run inside the container.
      startupProbe:
        exec:
          command: {{ toJson $probe }}
        periodSeconds: 2
        failureThreshold: 30
      readinessProbe:
        exec:
          command: {{ toJson $probe }}
        periodSeconds: 10
      livenessProbe:
        exec:
          command: {{ toJson $probe }}
        periodSeconds: 20
        failureThreshold: 3
      {{- with .Values.resources }}
      resources:
        {{- toYaml . | nindent 8 }}
      {{- end }}
      volumeMounts:
        - name: state
          mountPath: /var/lib/sftpgo
        - name: data
          mountPath: /srv/sftpgo
        - name: tmp
          mountPath: /tmp
        {{- if .Values.ftps.enabled }}
        - name: tls
          mountPath: /etc/sftpgo/tls
          readOnly: true
        {{- end }}
  {{- with .Values.nodeSelector }}
  nodeSelector:
    {{- toYaml . | nindent 4 }}
  {{- end }}
  {{- with .Values.tolerations }}
  tolerations:
    {{- toYaml . | nindent 4 }}
  {{- end }}
  {{- with .Values.affinity }}
  affinity:
    {{- toYaml . | nindent 4 }}
  {{- end }}
  volumes:
    # In memory: the admin password passes through here briefly at start.
    - name: tmp
      emptyDir:
        medium: Memory
        sizeLimit: 64Mi
    {{- if .Values.ftps.enabled }}
    - name: tls
      secret:
        secretName: {{ include "ftp-server.tlsSecret" . }}
        defaultMode: 0440
    {{- end }}
    {{- range $name, $c := include "ftp-server.claims" . | fromYaml }}
    {{- if not $.Values.persistence.enabled }}
    - name: {{ $name }}
      emptyDir: {}
    {{- else if eq $kind "Deployment" }}
    - name: {{ $name }}
      persistentVolumeClaim:
        claimName: {{ default (printf "%s-%s" $fullname $name) $c.existingClaim }}
    {{- end }}
    {{- end }}
{{- end }}
