{{- define "seaweedfs.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "seaweedfs.fullname" -}}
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

{{- define "seaweedfs.selectorLabels" -}}
app.kubernetes.io/name: {{ include "seaweedfs.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{- define "seaweedfs.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{ include "seaweedfs.selectorLabels" . }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{- define "seaweedfs.kind" -}}
{{- $kind := .Values.workload.kind }}
{{- if not (has $kind (list "Deployment" "StatefulSet" "Singleton")) }}
{{- fail (printf "workload.kind must be Deployment, StatefulSet or Singleton, got %q" $kind) }}
{{- end }}
{{- $kind }}
{{- end }}

{{- define "seaweedfs.apiVersion" -}}
{{- if .Values.workload.apiVersion }}
{{- .Values.workload.apiVersion }}
{{- else if eq (include "seaweedfs.kind" .) "Singleton" }}
{{- "odickins.github.io/v1" }}
{{- else }}
{{- "apps/v1" }}
{{- end }}
{{- end }}

{{- define "seaweedfs.adminSecret" -}}
{{- default (printf "%s-admin" (include "seaweedfs.fullname" .)) .Values.admin.existingSecret }}
{{- end }}

{{- define "seaweedfs.tlsEnabled" -}}
{{- if or .Values.tls.s3 (and .Values.admin.enabled .Values.tls.admin) }}true{{ end }}
{{- end }}

{{- define "seaweedfs.tlsSecret" -}}
{{- default (printf "%s-tls" (include "seaweedfs.fullname" .)) .Values.tls.existingSecret }}
{{- end }}

{{/* Fails on values that would render a broken release. Renders nothing. */}}
{{- define "seaweedfs.validate" -}}
{{- $kind := include "seaweedfs.kind" . }}
{{- if lt (int .Values.s3.containerPort) 1024 }}{{ fail "s3.containerPort must be >= 1024 (container runs without root)" }}{{ end }}
{{- if .Values.admin.enabled }}
{{- if lt (int .Values.admin.containerPort) 1024 }}{{ fail "admin.containerPort must be >= 1024 (container runs without root)" }}{{ end }}
{{- if eq (int .Values.admin.port) (int .Values.s3.port) }}{{ fail "admin.port and s3.port must differ" }}{{ end }}
{{- if eq (int .Values.admin.containerPort) (int .Values.s3.containerPort) }}{{ fail "admin.containerPort and s3.containerPort must differ" }}{{ end }}
{{- end }}
{{- /* Every listener in the pod: the server's ports on loopback, and the S3 API and admin UI with
       their gRPC ports (port + 10000). All must differ. */}}
{{- $s3 := int .Values.s3.containerPort }}
{{- $s3Ports := list $s3 (int (add 10000 $s3)) }}
{{- range $p := $s3Ports }}
{{- if has $p (list 8080 8888 9333 18080 18888 19333) }}{{ fail (printf "s3.containerPort: port %d (S3 or its gRPC port, +10000) is used by the SeaweedFS server inside the pod" $p) }}{{ end }}
{{- end }}
{{- if gt (int (add 10000 $s3)) 65535 }}{{ fail "s3.containerPort must be <= 55535 (its gRPC port is port + 10000)" }}{{ end }}
{{- if .Values.admin.enabled }}
{{- $adm := int .Values.admin.containerPort }}
{{- if gt (int (add 10000 $adm)) 65535 }}{{ fail "admin.containerPort must be <= 55535 (its gRPC port is port + 10000)" }}{{ end }}
{{- range $p := list $adm (int (add 10000 $adm)) }}
{{- if has $p (list 8080 8888 9333 18080 18888 19333) }}{{ fail (printf "admin.containerPort: port %d (UI or its gRPC port, +10000) is used by the SeaweedFS server inside the pod" $p) }}{{ end }}
{{- if has $p $s3Ports }}{{ fail (printf "admin.containerPort and s3.containerPort clash on port %d (each also uses port + 10000)" $p) }}{{ end }}
{{- end }}
{{- end }}
{{- if not (regexMatch "^[0-9]{1,5}$" (toString .Values.server.volumeSizeLimitMB)) }}{{ fail "server.volumeSizeLimitMB must be a whole number of MiB (0 = auto)" }}{{ end }}
{{- if gt (int .Values.server.volumeSizeLimitMB) 30000 }}{{ fail "server.volumeSizeLimitMB: SeaweedFS allows at most 30000" }}{{ end }}
{{- if not (regexMatch "^[0-9]{1,3}$" (toString .Values.s3.preStopSeconds)) }}{{ fail "s3.preStopSeconds must be a whole number" }}{{ end }}
{{- if ge (int .Values.s3.preStopSeconds) (int .Values.terminationGracePeriodSeconds) }}{{ fail "s3.preStopSeconds must be less than terminationGracePeriodSeconds" }}{{ end }}
{{- range $k := list "app.kubernetes.io/name" "app.kubernetes.io/instance" }}
{{- if hasKey $.Values.podLabels $k }}{{ fail (printf "podLabels must not set %s (used by the selector)" $k) }}{{ end }}
{{- end }}
{{- if and (eq $kind "StatefulSet") .Values.persistence.data.existingClaim }}
{{- fail "persistence.data.existingClaim is not supported with StatefulSet (it always creates claims)" }}
{{- end }}
{{- if and (eq $kind "Singleton") (eq .Values.workload.pvcRetentionWhenDeleted "Delete") .Values.persistence.data.existingClaim }}
{{- fail "pvcRetentionWhenDeleted: Delete with an existingClaim would delete that claim with the Singleton" }}
{{- end }}
{{- include "seaweedfs.validateOwnedClaim" . }}
{{- if and .Values.admin.enabled (not .Values.admin.existingSecret) (not .Values.admin.username) }}{{ fail "admin.username must not be empty" }}{{ end }}
{{- if and .Values.ingress.s3.enabled (not .Values.ingress.s3.host) }}{{ fail "ingress.s3.host is required" }}{{ end }}
{{- if and .Values.ingress.admin.enabled (not .Values.admin.enabled) }}{{ fail "ingress.admin needs admin.enabled" }}{{ end }}
{{- if and .Values.ingress.admin.enabled (not .Values.ingress.admin.host) }}{{ fail "ingress.admin.host is required" }}{{ end }}
{{- end }}

{{/* helm lookup for the cluster-state guard (ownedClaimGuard), as JSON (an empty map when the object is
     missing or there is no cluster, as with helm template). Call with
     (dict "root" $ "apiVersion" <a> "kind" <k> "ns" <namespace> "name" <name, "" = list>).
     The chart's tests have no cluster: they set the undocumented value
     zzTestOnlyLookups."<apiVersion>/<kind>/<namespace>/<name>" to stand in for the cluster's answer.
     Never set it in a real install: it hides the real objects from the guards. */}}
{{- define "seaweedfs.lookup" -}}
{{- $fake := .root.Values.zzTestOnlyLookups | default dict }}
{{- $key := printf "%s/%s/%s/%s" .apiVersion .kind .ns .name }}
{{- if hasKey $fake $key }}
{{- toJson (get $fake $key) }}
{{- else }}
{{- toJson (lookup .apiVersion .kind .ns .name) }}
{{- end }}
{{- end }}

{{/* Switching from a Singleton to another kind with an existingClaim: a claim the Singleton owns
     (retainOnDelete: false, from pvcRetentionWhenDeleted: Delete) has an owner reference to it,
     and Helm deletes the Singleton with the kind change, so Kubernetes would delete the claim,
     and the data, with it. Refuse. Needs cluster access (helm lookup): renders without it
     (helm template, --dry-run=client) skip the check. */}}
{{- define "seaweedfs.validateOwnedClaim" -}}
{{- if and .Values.persistence.enabled (ne (include "seaweedfs.kind" .) "Singleton") }}
{{- range $name := list "data" }}
{{- $claim := get (get $.Values.persistence $name) "existingClaim" }}
{{- if $claim }}
{{- with (include "seaweedfs.lookup" (dict "root" $ "apiVersion" "v1" "kind" "PersistentVolumeClaim" "ns" $.Release.Namespace "name" $claim) | fromJson) }}
{{- range (dig "metadata" "ownerReferences" list .) }}
{{- if eq .kind "Singleton" }}
{{- fail (printf "the PersistentVolumeClaim %s is owned by the Singleton %s (workload.pvcRetentionWhenDeleted: Delete): upgrading deletes that Singleton, and Kubernetes would delete the claim, and the data, with it. First upgrade once more with the previous values (workload.kind=Singleton, no existingClaim) and workload.pvcRetentionWhenDeleted=Retain; the operator then removes the owner reference (this prints nothing once it has: kubectl -n %s get pvc %s -o jsonpath='{.metadata.ownerReferences}')." $claim .name $.Release.Namespace $claim) }}
{{- end }}
{{- end }}
{{- end }}
{{- end }}
{{- end }}
{{- end }}
{{- end }}

{{/* PVC spec. Call with (dict "root" $ "size" "10Gi"). */}}
{{- define "seaweedfs.pvcSpec" -}}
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
{{- define "seaweedfs.claims" -}}
{{- toYaml (dict "data" .Values.persistence.data) }}
{{- end }}

{{/* Where the containers mount each claim, as name -> path. */}}
{{- define "seaweedfs.mountPaths" -}}
{{- toYaml (dict "data" "/data") }}
{{- end }}

{{/* One Singleton spec.storage entry. The operator creates the claim <singleton>-<name> (or
     uses claimName), adds the pod volume <name> and mounts it at mountPath in every container
     and init container. It uses an existing claim only if that claim is labelled
     odickins.github.io/singleton=<singleton> (e.g. one left by a Deployment of the same name).
     accessModes is always set: an omitted one means ReadWriteOncePod to the operator, which
     claims made by an older operator (ReadWriteOnce) would then report as ClaimSpecDiffers.
     Call with (dict "root" $ "name" <name> "claim" <persistence.<name>> "mountPath" <path>). */}}
{{- define "seaweedfs.singletonStorage" -}}
{{- $p := .root.Values.persistence -}}
- name: {{ .name }}
  size: {{ toString .claim.size | quote }}
  mountPath: {{ .mountPath }}
  retainOnDelete: {{ ne .root.Values.workload.pvcRetentionWhenDeleted "Delete" }}
  accessModes:
    {{- toYaml $p.accessModes | nindent 4 }}
  {{- with $p.storageClassName }}
  storageClassName: {{ . }}
  {{- end }}
  {{- with .claim.existingClaim }}
  claimName: {{ . }}
  {{- end }}
  {{- with $p.annotations }}
  annotations:
    {{- toYaml . | nindent 4 }}
  {{- end }}
{{- end }}

{{/* Settings shared by every container. Call with (dict "root" $ "resources" <map>). */}}
{{- define "seaweedfs.containerCommon" -}}
{{- $root := .root -}}
image: "{{ $root.Values.image.repository }}:{{ $root.Values.image.tag | default $root.Chart.AppVersion }}"
imagePullPolicy: {{ $root.Values.image.pullPolicy }}
{{- with $root.Values.securityContext }}
securityContext:
  {{- toYaml . | nindent 2 }}
{{- end }}
envFrom:
  - configMapRef:
      name: {{ include "seaweedfs.fullname" $root }}
{{- with $root.Values.extraEnv }}
env:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- with .resources }}
resources:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- end }}

{{/* Pod template (metadata + spec). PVC volumes are added here only for Deployment or when persistence is off
     (StatefulSet and Singleton add their own, named like the claims). */}}
{{- define "seaweedfs.podTemplate" -}}
{{- $kind := include "seaweedfs.kind" . -}}
{{- include "seaweedfs.validate" . -}}
{{- $fullname := include "seaweedfs.fullname" . -}}
{{- $tls := include "seaweedfs.tlsEnabled" . -}}
metadata:
  labels:
    {{- include "seaweedfs.selectorLabels" . | nindent 4 }}
    {{- with .Values.podLabels }}
    {{- toYaml . | nindent 4 }}
    {{- end }}
  annotations:
    # `kubectl exec <pod> -- s3-user ...` runs in the server container.
    kubectl.kubernetes.io/default-container: server
    checksum/config: {{ include (print $.Template.BasePath "/configmap.yaml") . | sha256sum }}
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
    # Master + volume + filer, on 127.0.0.1 only. Also where s3-user runs.
    - name: server
      {{- include "seaweedfs.containerCommon" (dict "root" . "resources" .Values.resources.server) | nindent 6 }}
      args: {{ toJson (concat (list "seaweedfs-start" "server") .Values.server.extraArgs) }}
      {{- if gt (int .Values.s3.preStopSeconds) 0 }}
      # Keep the filer and volume server up while the S3 API drains (all containers get SIGTERM at once).
      lifecycle:
        preStop:
          exec:
            command: ["sleep", {{ .Values.s3.preStopSeconds | toString | quote }}]
      {{- end }}
      startupProbe:
        exec:
          command: ["wget", "-q", "-O", "/dev/null", "http://127.0.0.1:8888/healthz"]
        periodSeconds: 2
        failureThreshold: 60
      readinessProbe:
        exec:
          command: ["wget", "-q", "-O", "/dev/null", "http://127.0.0.1:8888/healthz"]
        periodSeconds: 10
      livenessProbe:
        exec:
          command: ["wget", "-q", "-O", "/dev/null", "http://127.0.0.1:9333/cluster/healthz"]
        periodSeconds: 20
        failureThreshold: 3
      volumeMounts:
        {{- /* /data: keep in step with seaweedfs.mountPaths (the Singleton's storage entry). */}}
        - name: data
          mountPath: /data
        - name: tmp-server
          mountPath: /tmp
    - name: s3
      {{- include "seaweedfs.containerCommon" (dict "root" . "resources" .Values.resources.s3) | nindent 6 }}
      args: {{ toJson (concat (list "seaweedfs-start" "s3") .Values.s3.extraArgs) }}
      ports:
        - name: s3
          containerPort: {{ .Values.s3.containerPort }}
          protocol: TCP
      {{- $scheme := ternary "HTTPS" "HTTP" (and .Values.tls.s3 true) }}
      startupProbe:
        httpGet:
          path: /healthz
          port: s3
          scheme: {{ $scheme }}
        periodSeconds: 2
        failureThreshold: 90
      readinessProbe:
        httpGet:
          path: /healthz
          port: s3
          scheme: {{ $scheme }}
        periodSeconds: 10
      livenessProbe:
        httpGet:
          path: /healthz
          port: s3
          scheme: {{ $scheme }}
        periodSeconds: 20
        failureThreshold: 3
      volumeMounts:
        {{- if and (eq $kind "Singleton") .Values.persistence.enabled }}
        {{- /* A Singleton mounts its storage into every container, this one included, though
               the S3 gateway only talks to the filer over loopback and never needs the data.
               Read-only here, so the internet-facing container can't change the data even if
               it is compromised (the operator keeps this mount as written). */}}
        - name: data
          mountPath: /data
          readOnly: true
        {{- end }}
        - name: tmp-s3
          mountPath: /tmp
        {{- if .Values.tls.s3 }}
        - name: tls
          mountPath: /etc/seaweedfs/tls
          readOnly: true
        {{- end }}
    {{- if .Values.admin.enabled }}
    # Web UI. No readiness probe: the pod (and so S3) stays ready while the UI restarts.
    - name: admin
      {{- include "seaweedfs.containerCommon" (dict "root" . "resources" .Values.resources.admin) | nindent 6 }}
      args: {{ toJson (concat (list "seaweedfs-start" "admin") .Values.admin.extraArgs) }}
      ports:
        - name: admin
          containerPort: {{ .Values.admin.containerPort }}
          protocol: TCP
      {{- $scheme := ternary "HTTPS" "HTTP" (and .Values.tls.admin true) }}
      startupProbe:
        httpGet:
          path: /health
          port: admin
          scheme: {{ $scheme }}
        periodSeconds: 2
        failureThreshold: 90
      livenessProbe:
        httpGet:
          path: /health
          port: admin
          scheme: {{ $scheme }}
        periodSeconds: 20
        failureThreshold: 3
      volumeMounts:
        # Admin UI settings live in /data/admin.
        - name: data
          mountPath: /data
        - name: tmp-admin
          mountPath: /tmp
        - name: admin-credentials
          mountPath: /run/secrets/admin
          readOnly: true
        {{- if .Values.tls.admin }}
        - name: tls
          mountPath: /etc/seaweedfs/tls
          readOnly: true
        {{- end }}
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
    # In memory, one per container: the admin credentials pass through tmp-admin at start.
    {{- range $c := list "server" "s3" "admin" }}
    {{- if or (ne $c "admin") $.Values.admin.enabled }}
    - name: tmp-{{ $c }}
      emptyDir:
        medium: Memory
        sizeLimit: 64Mi
    {{- end }}
    {{- end }}
    {{- if .Values.admin.enabled }}
    - name: admin-credentials
      secret:
        secretName: {{ include "seaweedfs.adminSecret" . }}
        defaultMode: 0440
        items:
          - key: username
            path: username
          - key: password
            path: password
    {{- end }}
    {{- if $tls }}
    - name: tls
      secret:
        secretName: {{ include "seaweedfs.tlsSecret" . }}
        defaultMode: 0440
    {{- end }}
    {{- range $name, $c := include "seaweedfs.claims" . | fromYaml }}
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
