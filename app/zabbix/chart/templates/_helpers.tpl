{{- define "zabbix.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "zabbix.fullname" -}}
{{- if .Values.fullnameOverride }}
{{- .Values.fullnameOverride | trunc 41 | trimSuffix "-" }}
{{- else }}
{{- $name := default .Chart.Name .Values.nameOverride }}
{{- if contains $name .Release.Name }}
{{- .Release.Name | trunc 41 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name $name | trunc 41 | trimSuffix "-" }}
{{- end }}
{{- end }}
{{- end }}

{{/* Selector labels. Call with (dict "root" $ "component" "server"). */}}
{{- define "zabbix.selectorLabels" -}}
app.kubernetes.io/name: {{ include "zabbix.name" .root | quote }}
app.kubernetes.io/instance: {{ .root.Release.Name | quote }}
app.kubernetes.io/component: {{ .component | quote }}
{{- end }}

{{/* Labels. Call with (dict "root" $ "component" "server"); component may be empty. */}}
{{- define "zabbix.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .root.Chart.Name .root.Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" | quote }}
app.kubernetes.io/name: {{ include "zabbix.name" .root | quote }}
app.kubernetes.io/instance: {{ .root.Release.Name | quote }}
{{- with .component }}
app.kubernetes.io/component: {{ . | quote }}
{{- end }}
app.kubernetes.io/version: {{ .root.Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .root.Release.Service | quote }}
{{- end }}

{{/* Image reference. Call with (dict "root" $ "image" "server"). */}}
{{- define "zabbix.image" -}}
{{- $i := index .root.Values.image .image -}}
{{- $i.repository }}:{{ $i.tag }}{{ with $i.digest }}@{{ . }}{{ end }}
{{- end }}

{{- define "zabbix.kind" -}}
{{- $kind := .Values.workload.kind }}
{{- if not (has $kind (list "Deployment" "StatefulSet" "Singleton")) }}
{{- fail (printf "workload.kind must be Deployment, StatefulSet or Singleton, got %q" $kind) }}
{{- end }}
{{- $kind }}
{{- end }}

{{- define "zabbix.apiVersion" -}}
{{- if .Values.workload.apiVersion }}
{{- .Values.workload.apiVersion }}
{{- else if eq (include "zabbix.kind" .) "Singleton" }}
{{- "odickins.github.io/v1" }}
{{- else }}
{{- "apps/v1" }}
{{- end }}
{{- end }}

{{- define "zabbix.adminSecret" -}}
{{- default (printf "%s-admin" (include "zabbix.fullname" .)) .Values.admin.existingSecret }}
{{- end }}

{{- define "zabbix.postgresqlName" -}}
{{- printf "%s-postgresql" (include "zabbix.fullname" .) }}
{{- end }}

{{/* Secret the "db" init container reads the connection from. */}}
{{- define "zabbix.dbSecret" -}}
{{- if eq .Values.database.mode "bundled" }}
{{- default (include "zabbix.postgresqlName" .) .Values.database.bundled.existingSecret }}
{{- else }}
{{- default (printf "%s-db" (include "zabbix.fullname" .)) .Values.database.external.existingSecret }}
{{- end }}
{{- end }}

{{/* Fails on values that would render a broken release. Renders nothing. */}}
{{- define "zabbix.validate" -}}
{{- include "zabbix.checkSections" . }}
{{- $kind := include "zabbix.kind" . }}
{{- $db := .Values.database }}
{{- if not (has $db.mode (list "bundled" "external" "none")) }}{{ fail (printf "database.mode must be bundled, external or none, got %q" $db.mode) }}{{ end }}
{{- include "zabbix.validateMode" . }}
{{- if eq $db.mode "external" }}
{{- if and $db.external.existingSecret $db.external.uri }}{{ fail "database.external: set existingSecret or uri, not both" }}{{ end }}
{{- if not (or $db.external.existingSecret $db.external.uri) }}{{ fail "database.mode external needs database.external.existingSecret (e.g. a CloudNativePG <cluster>-app Secret) or database.external.uri" }}{{ end }}
{{- if and $db.external.uri (not (regexMatch "^postgres(ql)?://" $db.external.uri)) }}{{ fail "database.external.uri must start with postgresql:// or postgres://" }}{{ end }}
{{- if not (has $db.external.format (list "auto" "uri" "fields")) }}{{ fail (printf "database.external.format must be auto, uri or fields, got %q" $db.external.format) }}{{ end }}
{{- $modes := list "" "disable" "allow" "prefer" "require" "verify-ca" "verify-full" }}
{{- if not (has $db.external.tls.sslmode $modes) }}{{ fail (printf "database.external.tls.sslmode must be one of disable, allow, prefer, require, verify-ca, verify-full, got %q" $db.external.tls.sslmode) }}{{ end }}
{{- if and (has $db.external.tls.sslmode (list "verify-ca" "verify-full")) (not $db.external.tls.caSecret) }}{{ fail (printf "database.external.tls.sslmode %s needs database.external.tls.caSecret (the server's CA certificate)" $db.external.tls.sslmode) }}{{ end }}
{{- else if eq $db.mode "bundled" }}
{{- if not (regexMatch "^[a-z_][a-z0-9_]{0,62}$" $db.bundled.database) }}{{ fail "database.bundled.database must be a lowercase identifier (a-z, 0-9, _)" }}{{ end }}
{{- if not (regexMatch "^[a-z_][a-z0-9_]{0,62}$" $db.bundled.username) }}{{ fail "database.bundled.username must be a lowercase identifier (a-z, 0-9, _)" }}{{ end }}
{{- if eq $db.bundled.username "postgres" }}{{ fail "database.bundled.username must not be postgres (the bootstrap superuser; Zabbix gets its own role)" }}{{ end }}
{{- if has $db.bundled.database (list "postgres" "template0" "template1") }}{{ fail "database.bundled.database must not be postgres, template0 or template1" }}{{ end }}
{{- if and (eq $kind "StatefulSet") $db.bundled.persistence.existingClaim }}{{ fail "database.bundled.persistence.existingClaim is not supported with StatefulSet (it always creates claims)" }}{{ end }}
{{- if and (eq $kind "Singleton") (eq .Values.workload.pvcRetentionWhenDeleted "Delete") $db.bundled.persistence.existingClaim }}{{ fail "pvcRetentionWhenDeleted: Delete with an existingClaim would delete that claim with the Singleton" }}{{ end }}
{{- end }}
{{- if not (regexMatch "^[A-Za-z_][A-Za-z0-9_]{0,62}$" $db.schema) }}{{ fail "database.schema must be a plain identifier" }}{{ end }}
{{- if not (has .Values.workload.pvcRetentionWhenDeleted (list "Retain" "Delete")) }}{{ fail "workload.pvcRetentionWhenDeleted must be Retain or Delete" }}{{ end }}
{{- if not (regexMatch "^[0-9]{1,5}$" (toString .Values.dbInit.timeoutSeconds)) }}{{ fail "dbInit.timeoutSeconds must be a whole number of seconds" }}{{ end }}
{{- if lt (int .Values.web.replicas) 0 }}{{ fail "web.replicas must be 0 or more" }}{{ end }}
{{- if and .Values.ingress.enabled (not .Values.ingress.host) }}{{ fail "ingress.host is required" }}{{ end }}
{{- if and .Values.admin.setPassword (not .Values.admin.passwordKey) }}{{ fail "admin.passwordKey must not be empty" }}{{ end }}
{{- if hasKey .Values.snmptraps "port" }}{{ fail "snmptraps.port moved to snmptraps.service.port (the traps have their own Service now)" }}{{ end }}
{{- include "zabbix.validateKindSwitch" . }}
{{- if not .Values.agent.hostname }}{{ fail "agent.hostname must not be empty" }}{{ end }}
{{- include "zabbix.validateNodeAgent" . }}
{{- include "zabbix.validateProxy" . }}
{{- range $k := list "app.kubernetes.io/name" "app.kubernetes.io/instance" "app.kubernetes.io/component" }}
{{- if hasKey $.Values.podLabels $k }}{{ fail (printf "podLabels must not set %s (used by the selectors)" $k) }}{{ end }}
{{- end }}
{{- end }}

{{/* Node agents (nodeAgent): "true" when they send to a remote server (nodeAgent.serverActive),
     else empty. */}}
{{- define "zabbix.nodeAgent.remote" -}}
{{- include "zabbix.nodeAgent.checkShape" . }}
{{- if and .Values.nodeAgent.enabled .Values.nodeAgent.serverActive }}true{{ end }}
{{- end }}

{{/* Where the node agents send: "server" (this release's server), "proxy" (this release's
     proxy, remote mode: nodeAgent.serverActive empty and proxy.enabled) or "remote"
     (nodeAgent.serverActive). Empty with the node agents off. */}}
{{- define "zabbix.nodeAgent.target" -}}
{{- if .Values.nodeAgent.enabled }}
{{- if include "zabbix.nodeAgent.remote" . }}remote
{{- else if .Values.proxy.enabled }}proxy
{{- else }}server
{{- end }}
{{- end }}
{{- end }}

{{/* Where the setup Job works: "local" (the in-cluster frontend's API), "central" (the central
     server's API, nodeAgent.autoregistration.apiUrl, through the proxy's cluster) or empty (no
     Job: node agents off, nodeAgent.setup.enabled false, a remote serverActive, or the proxy
     without apiUrl). */}}
{{- define "zabbix.nodeAgent.setupMode" -}}
{{- include "zabbix.nodeAgent.checkShape" . }}
{{- if and .Values.nodeAgent.enabled .Values.nodeAgent.setup.enabled }}
{{- $target := include "zabbix.nodeAgent.target" . }}
{{- if eq $target "server" }}local
{{- else if and (eq $target "proxy") (include "zabbix.centralApiUrl" .) }}central
{{- end }}
{{- end }}
{{- end }}

{{/* "true" when the setup Job (and what it needs) is rendered: node agents on, with the
     in-cluster server (or the proxy and a central API URL), and nodeAgent.setup.enabled. */}}
{{- define "zabbix.nodeAgent.setup" -}}
{{- if include "zabbix.nodeAgent.setupMode" . }}true{{ end }}
{{- end }}

{{/* The central server's API URL (nodeAgent.autoregistration.apiUrl), or empty. */}}
{{- define "zabbix.centralApiUrl" -}}
{{- with .Values.nodeAgent.autoregistration }}{{ .apiUrl | default "" }}{{ end }}
{{- end }}

{{/* The host metadata the node agents send (and the action matches): with the proxy, or with
     the in-cluster server and clusterName set, "<hostMetadata> <clusterName>". */}}
{{- define "zabbix.nodeAgent.metadata" -}}
{{- $target := include "zabbix.nodeAgent.target" . }}
{{- if or (eq $target "proxy") (and (eq $target "server") .Values.clusterName) }}
{{- printf "%s %s" (toString .Values.nodeAgent.hostMetadata) (toString .Values.clusterName) }}
{{- else }}
{{- .Values.nodeAgent.hostMetadata }}
{{- end }}
{{- end }}

{{/* With the in-cluster server and clusterName set: a regular expression that matches exactly
     the metadata of this release's node agents, for the in-cluster action (condition "matches"
     instead of "contains"). The agents of remote clusters that register on this server send
     "<hostMetadata> <their clusterName>", which contains this release's metadata when one
     cluster name starts with the other (prod, prod-eu): "contains" would match them too, and
     they would get this action's group and templates as well as their own. Else empty. */}}
{{- define "zabbix.nodeAgent.metadataMatch" -}}
{{- if and (eq (include "zabbix.nodeAgent.target" .) "server") .Values.clusterName }}
{{- printf "^%s$" (include "zabbix.nodeAgent.metadata" . | regexQuoteMeta) }}
{{- end }}
{{- end }}

{{/* The central API's CA Secret (nodeAgent.autoregistration.caSecret.name), or empty: then curl
     verifies the API's certificate against the curl image's CA bundle. */}}
{{- define "zabbix.centralApiCaSecret" -}}
{{- with .Values.nodeAgent.autoregistration }}{{ with .caSecret }}{{ .name }}{{ end }}{{ end }}
{{- end }}

{{- define "zabbix.nodeAgent.pskSecret" -}}
{{- default (printf "%s-node-agent-psk" (include "zabbix.fullname" .)) .Values.nodeAgent.psk.existingSecret }}
{{- end }}

{{/* Data (base64) of the generated PSK Secret, as JSON: the stored values (lookup), else a new
     identity and key. Computed once and cached on the root context for the rest of the render,
     so the Secret and the DaemonSet's checksum/psk always agree: rendering it twice would draw
     two different keys, and the checksum would hash one that is never saved. Call with $. */}}
{{- define "zabbix.nodeAgent.pskData" -}}
{{- if not (hasKey $ "zabbixNodeAgentPskData") }}
{{- $existing := include "zabbix.lookup" (dict "root" $ "apiVersion" "v1" "kind" "Secret" "ns" .Release.Namespace "name" (include "zabbix.nodeAgent.pskSecret" .)) | fromJson }}
{{- $data := $existing.data | default dict }}
{{- /* hasKey: a stored value is kept as it is, never replaced on an upgrade. The key: 32 random
       bytes as 64 hex digits (Zabbix wants it in hex). */}}
{{- $_ := set $ "zabbixNodeAgentPskData" (dict
      "identity" (ternary (get $data "identity") (printf "%s-node-agent" (include "zabbix.fullname" .) | b64enc) (hasKey $data "identity"))
      "psk" (ternary (get $data "psk") (printf "%x" (randBytes 32 | b64dec) | b64enc) (hasKey $data "psk"))) }}
{{- end }}
{{- toJson (get $ "zabbixNodeAgentPskData") }}
{{- end }}

{{/* Checksum of the node agents' PSK (for their pod template), or empty when it can't be known:
     the generated Secret's data (zabbix.nodeAgent.pskData), or the existingSecret's as lookup
     finds it (nothing without cluster access, e.g. helm template). Call with $. */}}
{{- define "zabbix.nodeAgent.pskChecksum" -}}
{{- if .Values.nodeAgent.psk.existingSecret }}
{{- $s := include "zabbix.lookup" (dict "root" $ "apiVersion" "v1" "kind" "Secret" "ns" .Release.Namespace "name" .Values.nodeAgent.psk.existingSecret) | fromJson }}
{{- with $s.data }}
{{- dict "identity" (get . "identity" | default "") "psk" (get . "psk" | default "") | toJson | sha256sum }}
{{- end }}
{{- else }}
{{- include "zabbix.nodeAgent.pskData" . | sha256sum }}
{{- end }}
{{- end }}

{{/* Command (JSON list) that runs a shell command with ZBX_TLSPSKIDENTITY set from the PSK
     identity file, without trailing line breaks (as the setup Job reads it). Call with the
     command as the context; the container's args are passed on as "$@". */}}
{{- define "zabbix.nodeAgent.withIdentity" -}}
{{- list "/bin/sh" "-c" (printf "set -e; ZBX_TLSPSKIDENTITY=$(cat /run/secrets/zabbix-node-agent/identity); export ZBX_TLSPSKIDENTITY; %s" .) "zabbix-node-agent" | toJson }}
{{- end }}

{{/* The setup Job's API token Secret (nodeAgent.autoregistration.apiTokenSecret.name), or empty:
     then it signs in as Admin with the admin Secret. Fails on a value of the wrong shape (also
     called by zabbix.validateMode, so the check holds whichever Job uses the token). */}}
{{- define "zabbix.nodeAgent.apiTokenSecret" -}}
{{- with .Values.nodeAgent.autoregistration }}{{ with .apiTokenSecret }}
{{- if not (kindIs "map" .) }}{{ fail "nodeAgent.autoregistration.apiTokenSecret must be a map: { name: <Secret>, key: <key> }" }}{{ end }}
{{- if and .name (not .key) }}{{ fail "nodeAgent.autoregistration.apiTokenSecret.key must not be empty when name is set" }}{{ end }}
{{- .name }}
{{- end }}{{ end }}
{{- end }}

{{/* Where the node agents send their data (ZBX_SERVER_HOST of the agent image, its ServerActive). */}}
{{- define "zabbix.nodeAgent.serverActive" -}}
{{- if and (not .Values.nodeAgent.serverActive) .Values.proxy.enabled }}
{{- printf "%s.%s.svc:%v" (include "zabbix.proxyName" .) .Release.Namespace .Values.proxy.service.port }}
{{- else }}
{{- default (printf "%s-server.%s.svc:%v" (include "zabbix.fullname" .) .Release.Namespace .Values.server.service.port) .Values.nodeAgent.serverActive }}
{{- end }}
{{- end }}

{{/* Fails with a clear message when a nodeAgent section the templates read fields of is not a
     map (e.g. --set nodeAgent.setup=null), instead of a nil pointer error from wherever it is
     read first. Called by the node agent templates and helpers. Renders nothing. */}}
{{- define "zabbix.nodeAgent.checkShape" -}}
{{- include "zabbix.checkSections" . }}
{{- if .Values.nodeAgent.enabled }}
{{- range $k := list "psk" "setup" }}
{{- if not (kindIs "map" (get $.Values.nodeAgent $k)) }}
{{- fail (printf "nodeAgent.%s must be a map (see values.yaml), not null or a single value; to turn it off set nodeAgent.%s.enabled=false" $k $k) }}
{{- end }}
{{- end }}
{{- end }}
{{- end }}

{{/* Fails with a clear message when a top-level section the templates read fields of is not a
     map (e.g. --set proxy=null), instead of a nil pointer error from wherever it is read first.
     Called by zabbix.validate, zabbix.nodeAgent.checkShape and the templates that read these
     sections. Renders nothing. */}}
{{- define "zabbix.checkSections" -}}
{{- range $k := list "nodeAgent" "proxy" "kubernetesMonitoring" }}
{{- if not (kindIs "map" (get $.Values $k)) }}
{{- fail (printf "%s must be a map (see values.yaml), not null or a single value; to turn it off set %s.enabled=false" $k $k) }}
{{- end }}
{{- end }}
{{- include "zabbix.checkBools" . }}
{{- end }}

{{/* Every on/off value of the chart must be a real boolean: the templates test them with "if",
     and a string is true when it isn't empty, so "false" (--set-string, a quoted YAML value, a
     GitOps tool's string) would turn things on, e.g. RBAC or a PSK rotation. Called by
     zabbix.checkSections, so it runs before anything reads them. Renders nothing. */}}
{{- define "zabbix.checkBools" -}}
{{- range $path := list
      "server.enabled" "server.icmpPing" "server.enableGlobalScripts" "web.enabled" "agent.enabled"
      "admin.setPassword" "dbInit.enabled" "database.bundled.persistence.enabled"
      "javaGateway.enabled" "snmptraps.enabled" "ingress.enabled"
      "networkPolicy.enabled" "networkPolicy.allowDNS" "networkPolicy.serverAllowAllEgress"
      "proxy.enabled" "proxy.psk.enabled" "proxy.register.enabled" "proxy.register.takeOver"
      "proxy.persistence.enabled"
      "kubernetesMonitoring.enabled" "kubernetesMonitoring.nodeProxy"
      "nodeAgent.enabled" "nodeAgent.psk.enabled" "nodeAgent.setup.enabled" }}
{{- include "zabbix.checkBool" (dict "root" $ "path" $path) }}
{{- end }}
{{- /* Unset (null) means false for these, as before. */}}
{{- range $k := list "takeOverPsk" "rotatePsk" "allowInsecureHttp" }}
{{- include "zabbix.checkBool" (dict "root" $ "path" (printf "nodeAgent.autoregistration.%s" $k) "nilOk" true) }}
{{- end }}
{{- end }}

{{/* Fails with "<path> must be true or false, got <type> <value>" unless the value at the
     dotted path under .Values is a boolean (or, with "nilOk", unset). Skipped when a section on
     the way isn't a map: that section's own check says so. Call with
     (dict "root" $ "path" "proxy.psk.enabled" ["nilOk" true]). Renders nothing. */}}
{{- define "zabbix.checkBool" -}}
{{- $parts := splitList "." .path }}
{{- $v := .root.Values }}
{{- range $k := initial $parts }}
{{- if kindIs "map" $v }}{{ $v = get $v $k }}{{ end }}
{{- end }}
{{- if kindIs "map" $v }}
{{- $leaf := last $parts }}
{{- if not (hasKey $v $leaf) }}
{{- if not .nilOk }}{{ fail (printf "%s must be true or false, got null" .path) }}{{ end }}
{{- else }}
{{- $x := get $v $leaf }}
{{- if kindIs "invalid" $x }}
{{- if not .nilOk }}{{ fail (printf "%s must be true or false, got null" .path) }}{{ end }}
{{- else if not (kindIs "bool" $x) }}
{{- fail (printf "%s must be true or false, got %s %s" .path (kindOf $x) (toJson $x)) }}
{{- end }}
{{- end }}
{{- end }}
{{- end }}

{{/* Fails on nodeAgent values that would render a broken or ambiguous setup. Renders nothing. */}}
{{- define "zabbix.validateNodeAgent" -}}
{{- $na := .Values.nodeAgent }}
{{- if $na.enabled }}
{{- include "zabbix.nodeAgent.checkShape" . }}
{{- /* With hostPID the agent can read /proc/<pid>/environ and /proc/<pid>/root/... of every
       process with its own uid and gid: it must not share them with the chart's other pods. */}}
{{- $psc := $na.podSecurityContext | default dict }}
{{- if not (kindIs "map" $psc) }}{{ fail "nodeAgent.podSecurityContext must be a map" }}{{ end }}
{{- range $f := list "runAsUser" "runAsGroup" }}
{{- $id := get $psc $f }}
{{- if or (not (regexMatch "^[0-9]+$" (toString $id))) (eq (toString $id) "0") }}
{{- fail (printf "nodeAgent.podSecurityContext.%s must be set to a non-zero id of the node agents' own (got %q): with hostPID the agent can read the environment and files of every process running with its user and group, so they must not be the image's Zabbix user or any other workload's" $f (toString $id)) }}
{{- end }}
{{- range $other := list "podSecurityContext" "postgresqlPodSecurityContext" }}
{{- $o := get $.Values $other | default dict }}
{{- if and (hasKey $o $f) (eq (toString (get $o $f)) (toString $id)) }}
{{- fail (printf "nodeAgent.podSecurityContext.%s (%v) must differ from %s.%s: with hostPID the node agent could read the environment and files (e.g. passwords) of those pods' processes" $f $id $other $f) }}
{{- end }}
{{- end }}
{{- end }}
{{- /* securityContext is applied to every container, the node agent's too, and a container's
       runAsUser/runAsGroup win over the pod's: chart-wide ids would give the agent the other
       pods' user and group back. Refused rather than silently dropped for the agent. */}}
{{- $csc := .Values.securityContext | default dict }}
{{- range $f := list "runAsUser" "runAsGroup" }}
{{- if and (kindIs "map" $csc) (hasKey $csc $f) (not (kindIs "invalid" (get $csc $f))) }}
{{- fail (printf "securityContext.%s is applied to every container, the node agents' included, and would override nodeAgent.podSecurityContext.%s: with hostPID the agent could then read the environment and files of the other pods' processes. Remove it from securityContext and set the ids per pod instead (podSecurityContext, postgresqlPodSecurityContext, nodeAgent.podSecurityContext)" $f $f) }}
{{- end }}
{{- end }}
{{- if not (or (kindIs "slice" $na.denyKeys) (kindIs "invalid" $na.denyKeys)) }}{{ fail "nodeAgent.denyKeys must be a list of item key patterns ([] = none)" }}{{ end }}
{{- range $na.denyKeys }}{{ if not . }}{{ fail "nodeAgent.denyKeys must not contain empty patterns" }}{{ end }}{{ end }}
{{- if not (or (kindIs "slice" $na.extraEnv) (kindIs "invalid" $na.extraEnv)) }}{{ fail "nodeAgent.extraEnv must be a list of env vars ({ name: ..., value: ... })" }}{{ end }}
{{- range $na.extraEnv }}
{{- if and (kindIs "map" .) (regexMatch "^ZBX_DENYKEY(_[0-9]+)?$" (toString (get . "name"))) }}
{{- fail (printf "nodeAgent.extraEnv: %s is not allowed: put the item keys to refuse in nodeAgent.denyKeys (the chart numbers them ZBX_DENYKEY_0, _1, ... and the image wants them without gaps)" (get . "name")) }}
{{- end }}
{{- end }}
{{- if not $na.hostMetadata }}{{ fail "nodeAgent.hostMetadata must not be empty (the autoregistration action matches on it)" }}{{ end }}
{{- if not $na.hostGroup }}{{ fail "nodeAgent.hostGroup must not be empty" }}{{ end }}
{{- if not (kindIs "slice" $na.templates) }}{{ fail "nodeAgent.templates must be a list of template names" }}{{ end }}
{{- range $na.templates }}{{ if not . }}{{ fail "nodeAgent.templates must not contain empty names" }}{{ end }}{{ end }}
{{- if not (regexMatch "^[0-9]{1,5}$" (toString $na.setup.timeoutSeconds)) }}{{ fail "nodeAgent.setup.timeoutSeconds must be a whole number of seconds" }}{{ end }}
{{- /* Each attempt of the Job signs in once (Admin login): at most 4 attempts keep one run
       below Zabbix's 5 failed logins in a row, after which it blocks Admin's logins for
       login_block (30 s by default). The count carries over between runs until a login
       succeeds, so this limits one run only. */}}
{{- if not (regexMatch "^[0-3]$" (toString $na.setup.backoffLimit)) }}{{ fail (printf "nodeAgent.setup.backoffLimit must be a whole number from 0 to 3 (got %v): each retry of the setup Job signs in as Admin once, and after 5 failed logins in a row Zabbix blocks Admin's logins for a while (login_block, 30 seconds by default)" $na.setup.backoffLimit) }}{{ end }}
{{- if and $na.nodeCidrs (not (kindIs "slice" $na.nodeCidrs)) }}{{ fail "nodeAgent.nodeCidrs must be a list of CIDRs, e.g. [10.0.0.0/24]" }}{{ end }}
{{- range $na.nodeCidrs }}
{{- /* IPv4: octets 0-255, prefix 0-32. IPv6: hex groups and colons (a trailing dotted IPv4
       part allowed), prefix 0-128. */}}
{{- $octet := "(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])" }}
{{- $v4 := printf "^(%s\\.){3}%s/(3[0-2]|[12]?[0-9])$" $octet $octet }}
{{- $v6 := "^[0-9a-fA-F:.]*:[0-9a-fA-F:.]*/(12[0-8]|1[01][0-9]|[1-9]?[0-9])$" }}
{{- if not (and (kindIs "string" .) (or (regexMatch $v4 .) (regexMatch $v6 .))) }}
{{- fail (printf "nodeAgent.nodeCidrs: %q is not a CIDR (e.g. 10.0.0.0/24 or fd00::/64)" (toString .)) }}
{{- end }}
{{- end }}
{{- $target := include "zabbix.nodeAgent.target" . }}
{{- if eq $target "remote" }}
{{- if and $na.psk.enabled (not $na.psk.existingSecret) }}
{{- fail (printf "nodeAgent.serverActive (%s) sends the node agents to a remote Zabbix server: choose how they authenticate. Either nodeAgent.psk.enabled=true with nodeAgent.psk.existingSecret (a Secret with the keys identity and psk: the autoregistration PSK the remote server has; a generated key could never match it), or nodeAgent.psk.enabled=false (unencrypted)." $na.serverActive) }}
{{- end }}
{{- else }}
{{- if and (eq $target "proxy") $na.psk.enabled (not $na.psk.existingSecret) }}
{{- fail "nodeAgent with proxy.enabled: the node agents autoregister on the central Zabbix server through the proxy, which checks their PSK against the central server's autoregistration PSK (one global setting, shared by every cluster and agent registering there; a key generated per cluster would overwrite it or never match it). Choose how they authenticate: nodeAgent.psk.enabled=true with nodeAgent.psk.existingSecret (a Secret with the keys identity and psk: the central server's autoregistration PSK, the same Secret in every cluster), or nodeAgent.psk.enabled=false (unencrypted between the agents and the proxy). See the README, Remote cluster." }}
{{- end }}
{{- if and (eq $target "server") (not .Values.server.enabled) }}
{{- fail "nodeAgent needs somewhere to send to: with server.enabled=false set proxy.enabled (remote mode, the agents send to the proxy) or nodeAgent.serverActive (a remote Zabbix server)" }}
{{- end }}
{{- if and .Values.networkPolicy.enabled (not $na.nodeCidrs) }}
{{- fail "nodeAgent.nodeCidrs is required with networkPolicy.enabled: the node agents use the host network, so the trapper's NetworkPolicy must let in the nodes' addresses (e.g. --set nodeAgent.nodeCidrs={10.0.0.0/24}). See the README, Node agents." }}
{{- end }}
{{- if eq (include "zabbix.nodeAgent.setupMode" .) "local" }}
{{- if not .Values.web.enabled }}
{{- fail "nodeAgent.setup configures Zabbix through this release's web frontend (its API), which web.enabled=false leaves out: set nodeAgent.setup.enabled=false and configure Zabbix yourself (README, Node agents: remote server)" }}
{{- end }}
{{- if and (not (include "zabbix.nodeAgent.apiTokenSecret" .)) (not (or .Values.admin.setPassword .Values.admin.existingSecret)) }}
{{- fail "nodeAgent.setup needs credentials for the Zabbix API: set nodeAgent.autoregistration.apiTokenSecret (an API token of a Super admin, recommended), or let it sign in as Admin with the admin Secret (admin.setPassword or admin.existingSecret), or set nodeAgent.setup.enabled=false and configure Zabbix yourself" }}
{{- end }}
{{- end }}
{{- end }}
{{- end }}
{{- end }}

{{/* helm lookup for the cluster-state guards, as JSON (an empty map when the object is
     missing or there is no cluster, as with helm template). Call with
     (dict "root" $ "apiVersion" <a> "kind" <k> "ns" <namespace> "name" <name, "" = list>).
     The chart's tests have no cluster: they set the undocumented value
     zzTestOnlyLookups."<apiVersion>/<kind>/<namespace>/<name>" to stand in for the cluster's answer.
     Never set it in a real install: it hides the real objects from the guards. */}}
{{- define "zabbix.lookup" -}}
{{- $fake := .root.Values.zzTestOnlyLookups | default dict }}
{{- $key := printf "%s/%s/%s/%s" .apiVersion .kind .ns .name }}
{{- if hasKey $fake $key }}
{{- toJson (get $fake $key) }}
{{- else }}
{{- toJson (lookup .apiVersion .kind .ns .name) }}
{{- end }}
{{- end }}

{{/* Changing workload.kind between StatefulSet and Deployment/Singleton on an installed release
     with the bundled database would start PostgreSQL on a new, empty volume (the claim names
     differ: data-<pg>-0 vs <pg>-data), and Zabbix would create a new schema there. Refuse when
     the other kind's claim exists. Needs cluster access (helm lookup): renders without it
     (helm template, --dry-run=client) skip the check. */}}
{{- define "zabbix.validateKindSwitch" -}}
{{- include "zabbix.validateClaimHandover" . }}
{{- if and (eq .Values.database.mode "bundled") .Values.database.bundled.persistence.enabled (not .Values.database.bundled.persistence.existingClaim) }}
{{- $kind := include "zabbix.kind" . }}
{{- $pg := include "zabbix.postgresqlName" . }}
{{- if eq $kind "StatefulSet" }}
{{- $claim := printf "%s-data" $pg }}
{{- if (include "zabbix.lookup" (dict "root" $ "apiVersion" "v1" "kind" "PersistentVolumeClaim" "ns" .Release.Namespace "name" $claim) | fromJson) }}
{{- fail (printf "workload.kind is StatefulSet, but the PersistentVolumeClaim %s of a Deployment or Singleton install exists: the StatefulSet would start PostgreSQL on a new, empty volume. Keep the previous workload.kind, or move the data first (README, Changing workload.kind)." $claim) }}
{{- end }}
{{- else }}
{{- $claim := printf "data-%s-0" $pg }}
{{- if (include "zabbix.lookup" (dict "root" $ "apiVersion" "v1" "kind" "PersistentVolumeClaim" "ns" .Release.Namespace "name" $claim) | fromJson) }}
{{- fail (printf "workload.kind is %s, but the PersistentVolumeClaim %s of a StatefulSet install exists: the %s would start PostgreSQL on a new, empty volume. Keep workload.kind=StatefulSet, or set database.bundled.persistence.existingClaim=%s (README, Changing workload.kind)." $kind $claim $kind $claim) }}
{{- end }}
{{- end }}
{{- end }}
{{- end }}

{{/* Moving the bundled database to another workload kind with existingClaim: Helm creates the
     new workload before it deletes the old one, so two PostgreSQL servers could run on the same
     data at once (corruption). Refuse while
       - a workload of another kind with the database's name would run a pod (a StatefulSet or
         Deployment with replicas > 0, a Singleton that isn't suspended), or
       - any database pod of this release exists that the new workload doesn't own, also while
         it is terminating (deletions and scale-downs take a while; the operator and the
         ReplicaSet don't wait for that), or
       - the old StatefulSet would delete its claims with it, or the claim is owned by a
         Singleton (retainOnDelete: false), which Helm would delete with the kind change.
     Needs cluster access (helm lookup), like zabbix.validateKindSwitch. */}}
{{- define "zabbix.validateClaimHandover" -}}
{{- $p := .Values.database.bundled.persistence }}
{{- if and (eq .Values.database.mode "bundled") $p.enabled $p.existingClaim }}
{{- $kind := include "zabbix.kind" . }}
{{- $pg := include "zabbix.postgresqlName" . }}
{{- $srv := printf "%s-server" (include "zabbix.fullname" .) }}
{{- $ns := .Release.Namespace }}
{{- $sel := printf "app.kubernetes.io/instance=%s,app.kubernetes.io/component=postgresql" .Release.Name }}
{{- $wait := printf "kubectl -n %s wait --for=delete pod -l %s --timeout=10m" $ns $sel }}
{{- $then := printf "then wait until the pod is gone (%s) and upgrade again (README, Changing workload.kind)" $wait }}
{{- if ne $kind "StatefulSet" }}
{{- with (include "zabbix.lookup" (dict "root" $ "apiVersion" "apps/v1" "kind" "StatefulSet" "ns" $ns "name" $pg) | fromJson) }}
{{- if or (not (hasKey .spec "replicas")) (gt (int .spec.replicas) 0) }}
{{- fail (printf "database.bundled.persistence.existingClaim is set, but the StatefulSet %s still runs: two PostgreSQL servers would use the same data. Run: kubectl -n %s scale statefulset %s %s --replicas=0; %s." $pg $ns $pg $srv $then) }}
{{- end }}
{{- if eq (dig "persistentVolumeClaimRetentionPolicy" "whenDeleted" "Retain" .spec) "Delete" }}
{{- fail (printf "the StatefulSet %s deletes its claims when it is deleted (whenDeleted: Delete): upgrading would delete the data. Patch it first: kubectl -n %s patch statefulset %s --type merge -p '{\"spec\":{\"persistentVolumeClaimRetentionPolicy\":{\"whenDeleted\":\"Retain\"}}}'" $pg $ns $pg) }}
{{- end }}
{{- end }}
{{- end }}
{{- if ne $kind "Deployment" }}
{{- with (include "zabbix.lookup" (dict "root" $ "apiVersion" "apps/v1" "kind" "Deployment" "ns" $ns "name" $pg) | fromJson) }}
{{- if or (not (hasKey .spec "replicas")) (gt (int .spec.replicas) 0) }}
{{- fail (printf "database.bundled.persistence.existingClaim is set, but the Deployment %s still runs: two PostgreSQL servers would use the same data. Run: kubectl -n %s scale deployment %s %s --replicas=0; %s." $pg $ns $pg $srv $then) }}
{{- end }}
{{- end }}
{{- end }}
{{- if and (ne $kind "Singleton") ($.Capabilities.APIVersions.Has "odickins.github.io/v1/Singleton") }}
{{- with (include "zabbix.lookup" (dict "root" $ "apiVersion" "odickins.github.io/v1" "kind" "Singleton" "ns" $ns "name" $pg) | fromJson) }}
{{- if not (dig "spec" "suspend" false .) }}
{{- fail (printf "database.bundled.persistence.existingClaim is set, but the Singleton %s is not suspended: two PostgreSQL servers would use the same data. Run: kubectl -n %s patch singleton %s %s --type merge -p '{\"spec\":{\"suspend\":true}}'; %s." $pg $ns $pg $srv $then) }}
{{- end }}
{{- end }}
{{- end }}
{{- /* A Singleton deletes a claim with it when its storage entry has retainOnDelete: false
       (pvcRetentionWhenDeleted: Delete): the claim then has an owner reference to it, and
       Helm deletes the Singleton when the kind changes. */}}
{{- if ne $kind "Singleton" }}
{{- with (include "zabbix.lookup" (dict "root" $ "apiVersion" "v1" "kind" "PersistentVolumeClaim" "ns" $ns "name" $p.existingClaim) | fromJson) }}
{{- range (.metadata.ownerReferences | default list) }}
{{- if eq .kind "Singleton" }}
{{- fail (printf "the PersistentVolumeClaim %s is owned by the Singleton %s (workload.pvcRetentionWhenDeleted: Delete): upgrading deletes that Singleton, and Kubernetes would delete the claim, and the data, with it. First upgrade once more with the previous values (workload.kind=Singleton, no existingClaim) and workload.pvcRetentionWhenDeleted=Retain; the operator then removes the owner reference (this prints nothing once it has: kubectl -n %s get pvc %s -o jsonpath='{.metadata.ownerReferences}')." $p.existingClaim .name $ns $p.existingClaim) }}
{{- end }}
{{- end }}
{{- end }}
{{- end }}
{{- /* Pods of the new workload: Deployment pods belong to a ReplicaSet. */}}
{{- $owner := get (dict "Deployment" "ReplicaSet" "StatefulSet" "StatefulSet" "Singleton" "Singleton") $kind }}
{{- range (dig "items" list (include "zabbix.lookup" (dict "root" $ "apiVersion" "v1" "kind" "Pod" "ns" $ns "name" "") | fromJson)) }}
{{- $l := .metadata.labels | default dict }}
{{- if and (eq (get $l "app.kubernetes.io/instance") $.Release.Name) (eq (get $l "app.kubernetes.io/component") "postgresql") }}
{{- $kinds := list }}
{{- range (.metadata.ownerReferences | default list) }}{{ $kinds = append $kinds .kind }}{{ end }}
{{- if not (has $owner $kinds) }}
{{- fail (printf "database.bundled.persistence.existingClaim is set, but the database pod %s of the previous workload still exists%s: two PostgreSQL servers would use the same data. Stop the old database and server first; %s." .metadata.name (ternary " (terminating)" "" (hasKey .metadata "deletionTimestamp")) $then) }}
{{- end }}
{{- end }}
{{- end }}
{{- end }}
{{- end }}

{{/* PVC spec. Call with (dict "p" <persistence values>). */}}
{{- define "zabbix.pvcSpec" -}}
accessModes:
  {{- toYaml .p.accessModes | nindent 2 }}
{{- with .p.storageClassName }}
storageClassName: {{ . }}
{{- end }}
resources:
  requests:
    storage: {{ .p.size }}
{{- end }}

{{/* Common pod spec settings. Call with (dict "root" $ "securityContext" <map>). */}}
{{- define "zabbix.podCommon" -}}
{{- $root := .root -}}
serviceAccountName: {{ include "zabbix.fullname" $root }}
automountServiceAccountToken: false
enableServiceLinks: false
terminationGracePeriodSeconds: {{ $root.Values.terminationGracePeriodSeconds }}
{{- with .securityContext }}
securityContext:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- with $root.Values.imagePullSecrets }}
imagePullSecrets:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- with $root.Values.nodeSelector }}
nodeSelector:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- with $root.Values.tolerations }}
tolerations:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- with $root.Values.affinity }}
affinity:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- end }}

{{/* Pod metadata. Call with (dict "root" $ "component" "server"); optional "defaultContainer",
     "noScriptsChecksum" true, and "annotations" (more annotations, as YAML lines). */}}
{{- define "zabbix.podMetadata" -}}
{{- $root := .root -}}
labels:
  {{- include "zabbix.selectorLabels" . | nindent 2 }}
  {{- with $root.Values.podLabels }}
  {{- toYaml . | nindent 2 }}
  {{- end }}
{{- /* Built first: an empty "annotations:" would be null, which the Singleton CRD refuses
       under server-side apply. */}}
{{- $annotations := "" }}
{{- with .defaultContainer }}
{{- $annotations = printf "%s\nkubectl.kubernetes.io/default-container: %s" $annotations . }}
{{- end }}
{{- if not .noScriptsChecksum }}
{{- /* The scripts only: the ConfigMap's labels carry the chart version, which alone must not
       restart the pods. */}}
{{- $annotations = printf "%s\nchecksum/scripts: %s" $annotations ((include (print $root.Template.BasePath "/configmap.yaml") $root | fromYaml).data | toJson | sha256sum) }}
{{- end }}
{{- with .annotations }}
{{- $annotations = printf "%s\n%s" $annotations . }}
{{- end }}
{{- with $root.Values.podAnnotations }}
{{- $annotations = printf "%s\n%s" $annotations (toYaml .) }}
{{- end }}
{{- with trim $annotations }}
annotations:
  {{- . | nindent 2 }}
{{- end }}
{{- end }}

{{/* The "db" init container. Call with (dict "root" $ "migrate" bool "adminState" bool). */}}
{{- define "zabbix.dbInitContainer" -}}
{{- $root := .root -}}
{{- $db := $root.Values.database -}}
{{- $ext := $db.external -}}
- name: db
  image: {{ include "zabbix.image" (dict "root" $root "image" "postgresql") | quote }}
  imagePullPolicy: {{ $root.Values.image.pullPolicy }}
  {{- with $root.Values.securityContext }}
  securityContext:
    {{- toYaml . | nindent 4 }}
  {{- end }}
  command: ["/bin/sh", "/opt/zabbix-chart/zabbix-db.sh"]
  env:
    - name: ZDB_SOURCE_DIR
      value: /run/secrets/zabbix-db
    - name: ZDB_OUT
      value: /run/zabbix-db
    {{- if eq $db.mode "bundled" }}
    - name: ZDB_FORMAT
      value: fields
    - name: ZDB_HOST
      value: {{ include "zabbix.postgresqlName" $root | quote }}
    - name: ZDB_PORT
      value: "5432"
    - name: ZDB_NAME
      value: {{ $db.bundled.database | quote }}
    - name: ZDB_USER
      value: {{ $db.bundled.username | quote }}
    # In-cluster, behind a NetworkPolicy: the bundled server has no TLS.
    - name: ZDB_SSLMODE
      value: disable
    {{- else }}
    - name: ZDB_FORMAT
      value: {{ ternary "uri" $ext.format (not $ext.existingSecret) | quote }}
    - name: ZDB_URI_KEY
      value: {{ ternary "uri" $ext.uriKey (not $ext.existingSecret) | quote }}
    - name: ZDB_HOST
      value: {{ $ext.host | quote }}
    - name: ZDB_PORT
      value: {{ $ext.port | toString | quote }}
    - name: ZDB_NAME
      value: {{ $ext.database | quote }}
    - name: ZDB_USER
      value: {{ $ext.user | quote }}
    - name: ZDB_SSLMODE
      value: {{ $ext.tls.sslmode | quote }}
    {{- if $ext.tls.caSecret }}
    - name: ZDB_CA_FILE
      value: /run/secrets/zabbix-db-ca/ca.crt
    {{- end }}
    {{- if $ext.tls.clientCertSecret }}
    - name: ZDB_CERT_FILE
      value: /run/secrets/zabbix-db-client/tls.crt
    - name: ZDB_KEY_FILE
      value: /run/secrets/zabbix-db-client/tls.key
    {{- end }}
    {{- end }}
    - name: ZDB_SCHEMA
      value: {{ $db.schema | quote }}
    - name: ZDB_TIMEOUT
      value: {{ $root.Values.dbInit.timeoutSeconds | toString | quote }}
    - name: ZDB_CHECK
      value: {{ $root.Values.dbInit.enabled | toString | quote }}
    - name: ZDB_MIGRATE
      value: {{ .migrate | toString | quote }}
    - name: ZDB_ADMIN_STATE
      value: {{ .adminState | toString | quote }}
    - name: ZBX_TARGET_VERSION
      value: {{ $root.Chart.AppVersion | quote }}
    {{- with $root.Values.dbInit.extraEnv }}
    {{- toYaml . | nindent 4 }}
    {{- end }}
  {{- with $root.Values.dbInit.resources }}
  resources:
    {{- toYaml . | nindent 4 }}
  {{- end }}
  volumeMounts:
    - name: zabbix-db
      mountPath: /run/zabbix-db
    - name: db-source
      mountPath: /run/secrets/zabbix-db
      readOnly: true
    - name: scripts
      mountPath: /opt/zabbix-chart
      readOnly: true
    - name: tmp-db
      mountPath: /tmp
    {{- if and .migrate $root.Values.dbInit.hooksConfigMap }}
    - name: hooks
      mountPath: /opt/zabbix-hooks
      readOnly: true
    {{- end }}
    {{- with (include "zabbix.dbTlsMounts" $root | trim) }}{{ . | nindent 4 }}{{ end }}
{{- end }}

{{/* Mounts for the database TLS files (same paths in every container). */}}
{{- define "zabbix.dbTlsMounts" -}}
{{- if eq .Values.database.mode "external" }}
{{- if .Values.database.external.tls.caSecret }}
- name: db-ca
  mountPath: /run/secrets/zabbix-db-ca
  readOnly: true
{{- end }}
{{- if .Values.database.external.tls.clientCertSecret }}
- name: db-client
  mountPath: /run/secrets/zabbix-db-client
  readOnly: true
{{- end }}
{{- end }}
{{- end }}

{{/* Volumes for the "db" init container and the containers that use its output. */}}
{{- define "zabbix.dbVolumes" -}}
{{- $root := .root -}}
# Connection settings and credentials written by the "db" init container.
- name: zabbix-db
  emptyDir:
    medium: Memory
    sizeLimit: 1Mi
- name: tmp-db
  emptyDir:
    medium: Memory
    sizeLimit: 16Mi
- name: db-source
  secret:
    secretName: {{ include "zabbix.dbSecret" $root }}
    defaultMode: 0440
- name: scripts
  configMap:
    name: {{ include "zabbix.fullname" $root }}-scripts
    defaultMode: 0555
{{- if and .migrate $root.Values.dbInit.hooksConfigMap }}
- name: hooks
  configMap:
    name: {{ $root.Values.dbInit.hooksConfigMap }}
    defaultMode: 0555
{{- end }}
{{- if eq $root.Values.database.mode "external" }}
{{- with $root.Values.database.external.tls }}
{{- if .caSecret }}
- name: db-ca
  secret:
    secretName: {{ .caSecret }}
    defaultMode: 0444
    items:
      - key: {{ .caKey }}
        path: ca.crt
{{- end }}
{{- if .clientCertSecret }}
# libpq accepts a key owned by root with mode up to 0640.
- name: db-client
  secret:
    secretName: {{ .clientCertSecret }}
    defaultMode: 0440
    items:
      - key: tls.crt
        path: tls.crt
      - key: tls.key
        path: tls.key
{{- end }}
{{- end }}
{{- end }}
{{- end }}

{{/* Start command for the server and web containers: load the settings the "db" init container
     wrote, then run the image's entrypoint. Call with (dict "pre" "<extra shell>"). */}}
{{- define "zabbix.wrappedCommand" -}}
["/bin/sh", "-c", {{ printf "set -e; . /run/zabbix-db/env; %sexec /usr/bin/docker-entrypoint \"$@\"" (default "" .pre) | quote }}, "docker-entrypoint"]
{{- end }}

{{/* Workload (Deployment | StatefulSet | Singleton) around a pod template. Call with
     (dict "root" $ "name" <name> "component" <c> "template" <yaml> "claims" <map name->persistence>
      "mountPaths" <map name->path>). mountPaths (where the pod mounts each claim) is used for
     a Singleton's spec.storage. */}}
{{- define "zabbix.workload" -}}
{{- $root := .root -}}
{{- $kind := include "zabbix.kind" $root -}}
apiVersion: {{ include "zabbix.apiVersion" $root }}
kind: {{ $kind }}
metadata:
  name: {{ .name }}
  labels:
    {{- include "zabbix.labels" (dict "root" $root "component" .component) | nindent 4 }}
spec:
{{- if eq $kind "Deployment" }}
  replicas: 1
  # One pod at a time: {{ .why }}
  strategy:
    type: Recreate
  selector:
    matchLabels:
      {{- include "zabbix.selectorLabels" (dict "root" $root "component" .component) | nindent 6 }}
  template:
    {{- .template | trim | nindent 4 }}
{{- else if eq $kind "StatefulSet" }}
  replicas: 1
  # Headless Service for the pod's DNS identity (the regular Service has a cluster IP).
  serviceName: {{ .name }}-headless
  selector:
    matchLabels:
      {{- include "zabbix.selectorLabels" (dict "root" $root "component" .component) | nindent 6 }}
  persistentVolumeClaimRetentionPolicy:
    whenDeleted: {{ $root.Values.workload.pvcRetentionWhenDeleted }}
    whenScaled: Retain
  template:
    {{- .template | trim | nindent 4 }}
  {{- with .claims }}
  volumeClaimTemplates:
    {{- range $name, $p := . }}
    - metadata:
        name: {{ $name }}
        {{- with $p.annotations }}
        annotations:
          {{- toYaml . | nindent 10 }}
        {{- end }}
      spec:
        {{- include "zabbix.pvcSpec" (dict "p" $p) | nindent 8 }}
    {{- end }}
  {{- end }}
{{- else if eq $kind "Singleton" }}
  {{- with $root.Values.workload.singleton.nodeLossRecovery }}
  nodeLossRecovery:
    {{- toYaml . | nindent 4 }}
  {{- end }}
  {{- with .claims }}
  {{- $paths := $.mountPaths }}
  # The operator creates each claim {{ $.name }}-<name> (or uses claimName, or a claim
  # of that name labelled for this Singleton), adds the pod volume <name> and mounts it at mountPath in every container and
  # init container, so the template has no volume for it. accessModes is always set: an
  # omitted one means ReadWriteOncePod, which claims made by an older operator
  # (ReadWriteOnce) would report as ClaimSpecDiffers.
  storage:
    {{- range $name, $p := . }}
    - name: {{ $name }}
      size: {{ toString $p.size | quote }}
      mountPath: {{ required (printf "zabbix.workload: no mount path for claim %s" $name) (get $paths $name) }}
      retainOnDelete: {{ ne $root.Values.workload.pvcRetentionWhenDeleted "Delete" }}
      accessModes:
        {{- toYaml $p.accessModes | nindent 8 }}
      {{- with $p.storageClassName }}
      storageClassName: {{ . }}
      {{- end }}
      {{- with $p.existingClaim }}
      claimName: {{ . }}
      {{- end }}
      {{- with $p.annotations }}
      annotations:
        {{- toYaml . | nindent 8 }}
      {{- end }}
    {{- end }}
  {{- end }}
  template:
    {{- .template | trim | nindent 4 }}
{{- end }}
{{- end }}

{{/* Full vs remote mode: fails on combinations of server.enabled, web.enabled, database.mode,
     the proxy and the ingress that make no sense. Renders nothing. */}}
{{- define "zabbix.validateMode" -}}
{{- $db := .Values.database.mode }}
{{- if .Values.server.enabled }}
{{- if eq $db "none" }}{{ fail "database.mode none is for remote mode (server.enabled=false): the Zabbix server needs a database (bundled or external)" }}{{ end }}
{{- if .Values.proxy.enabled }}{{ fail "proxy.enabled is remote mode: set server.enabled=false, web.enabled=false and database.mode=none (a proxy next to this release's own server isn't needed: the server monitors its own cluster directly)" }}{{ end }}
{{- else }}
{{- if .Values.web.enabled }}{{ fail "web.enabled needs server.enabled: the frontend shows a server's data. For remote mode set web.enabled=false too" }}{{ end }}
{{- if ne $db "none" }}{{ fail (printf "server.enabled=false (remote mode) runs no database: set database.mode=none (got %q)" $db) }}{{ end }}
{{- if not (or .Values.proxy.enabled .Values.nodeAgent.enabled .Values.kubernetesMonitoring.enabled) }}{{ fail "server.enabled=false leaves nothing to install: enable proxy.enabled (remote mode), nodeAgent.enabled (with nodeAgent.serverActive) or kubernetesMonitoring.enabled" }}{{ end }}
{{- end }}
{{- if and .Values.ingress.enabled (not .Values.web.enabled) }}{{ fail "ingress.enabled needs web.enabled (the Ingress points at the web frontend)" }}{{ end }}
{{- $ar := .Values.nodeAgent.autoregistration | default dict }}
{{- if not (kindIs "map" $ar) }}{{ fail "nodeAgent.autoregistration must be a map (see values.yaml)" }}{{ end }}
{{- $_ := include "zabbix.nodeAgent.apiTokenSecret" . }}
{{- /* takeOverPsk, rotatePsk, allowInsecureHttp: booleans (zabbix.checkBools). */}}
{{- if not (or (kindIs "slice" $ar.apiEgress) (kindIs "invalid" $ar.apiEgress)) }}{{ fail "nodeAgent.autoregistration.apiEgress must be a list of NetworkPolicy egress rules ([] = the API URL's port, any address)" }}{{ end }}
{{- with (include "zabbix.centralApiUrl" .) }}
{{- if not $.Values.proxy.enabled }}{{ fail "nodeAgent.autoregistration.apiUrl is the central server's API in remote mode: it needs proxy.enabled (with the in-cluster server the setup Job uses this release's frontend)" }}{{ end }}
{{- if not (regexMatch "^https?://[^/\\s]+" .) }}{{ fail (printf "nodeAgent.autoregistration.apiUrl must be an http:// or https:// URL, e.g. https://zabbix.example.com/api_jsonrpc.php, got %q" .) }}{{ end }}
{{- /* The Jobs would log the URL (and curl send it): no user name or password in it. */}}
{{- if regexMatch "^[A-Za-z]+://[^/?#]*@" . }}{{ fail "nodeAgent.autoregistration.apiUrl must not contain a user name or password (user:password@host): the Jobs log the URL. They authenticate with the API token (nodeAgent.autoregistration.apiTokenSecret)" }}{{ end }}
{{- $_ := include "zabbix.centralApiPort" $ }}
{{- if and (hasPrefix "http://" .) (not $ar.allowInsecureHttp) }}{{ fail (printf "nodeAgent.autoregistration.apiUrl is http:// (%s): the central server's API token, and with proxy.register and kubernetesMonitoring this cluster's ServiceAccount token, would cross the network unencrypted. Use https:// (nodeAgent.autoregistration.caSecret for your own CA), or set nodeAgent.autoregistration.allowInsecureHttp=true if the path is trusted (e.g. a test setup)" .) }}{{ end }}
{{- if not (include "zabbix.nodeAgent.apiTokenSecret" $) }}{{ fail "nodeAgent.autoregistration.apiUrl needs nodeAgent.autoregistration.apiTokenSecret: an API token of a Super admin of the central server (the Jobs never sign in there with a password)" }}{{ end }}
{{- end }}
{{- with .Values.nodeAgent.autoregistration }}{{ with .caSecret }}
{{- if not (kindIs "map" .) }}{{ fail "nodeAgent.autoregistration.caSecret must be a map: { name: <Secret>, key: <key> }" }}{{ end }}
{{- if .name }}
{{- if not .key }}{{ fail "nodeAgent.autoregistration.caSecret.key must not be empty when name is set" }}{{ end }}
{{- if not (hasPrefix "https://" (include "zabbix.centralApiUrl" $)) }}{{ fail "nodeAgent.autoregistration.caSecret verifies the central server's API certificate: it needs an https:// nodeAgent.autoregistration.apiUrl" }}{{ end }}
{{- end }}
{{- end }}{{ end }}
{{- with .Values.clusterName }}
{{- if not (regexMatch "^[0-9A-Za-z_.-]{1,60}$" (toString .)) }}{{ fail (printf "clusterName must be 1 to 60 letters, digits, \".\", \"_\" or \"-\" (got %q)" (toString .)) }}{{ end }}
{{- end }}
{{- end }}

{{/* Fails on proxy and kubernetesMonitoring values that would render a broken proxy. Renders
     nothing. */}}
{{- define "zabbix.validateProxy" -}}
{{- $p := .Values.proxy }}
{{- if $p.enabled }}
{{- range $k := list "psk" "register" "persistence" "service" }}
{{- if not (kindIs "map" (get $p $k)) }}{{ fail (printf "proxy.%s must be a map (see values.yaml), not null or a single value" $k) }}{{ end }}
{{- end }}
{{- if not $p.serverAddress }}{{ fail "proxy.serverAddress is required with proxy.enabled: the central Zabbix server's trapper address (DNS name or IP; its port is proxy.serverPort, 10051)" }}{{ end }}
{{- if not (regexMatch "^[^\\s,;\\[\\]/]+$" (toString $p.serverAddress)) }}{{ fail (printf "proxy.serverAddress must be one DNS name or IP address without a port (that's proxy.serverPort), got %q" (toString $p.serverAddress)) }}{{ end }}
{{- if regexMatch "^[^:]+:[0-9]+$" (toString $p.serverAddress) }}{{ fail (printf "proxy.serverAddress must not include the port (set proxy.serverPort), got %q" (toString $p.serverAddress)) }}{{ end }}
{{- if not $p.hostname }}{{ fail "proxy.hostname is required with proxy.enabled: the proxy's name, which must match the proxy's name in the central Zabbix (Administration > Proxies)" }}{{ end }}
{{- if not (regexMatch "^[0-9A-Za-z_.-]([0-9A-Za-z_. -]{0,126}[0-9A-Za-z_.-])?$" (toString $p.hostname)) }}{{ fail (printf "proxy.hostname must be a Zabbix proxy name: letters, digits, spaces, \".\", \"_\" and \"-\", at most 128 characters, no space at the ends (got %q)" (toString $p.hostname)) }}{{ end }}
{{- if not .Values.clusterName }}{{ fail "clusterName is required with proxy.enabled: this cluster's name in the central Zabbix (host k8s-<clusterName>, node agents' host metadata, action names), unique per central server" }}{{ end }}
{{- range $k := list "serverPort" "configFrequency" "dataSenderFrequency" "startPollers" "startHTTPPollers" "startHTTPAgentPollers" }}
{{- if not (regexMatch "^[0-9]{1,6}$" (toString (get $p $k))) }}{{ fail (printf "proxy.%s must be a whole number, got %v" $k (get $p $k)) }}{{ end }}
{{- end }}
{{- if or (lt (int $p.serverPort) 1) (gt (int $p.serverPort) 65535) }}{{ fail (printf "proxy.serverPort must be 1 to 65535, got %v" $p.serverPort) }}{{ end }}
{{- if or (not (regexMatch "^[0-9]{1,5}$" (toString $p.service.port))) (lt (int $p.service.port) 1) (gt (int $p.service.port) 65535) }}{{ fail (printf "proxy.service.port must be 1 to 65535, got %v" $p.service.port) }}{{ end }}
{{- /* The claim's size, or the emptyDir's sizeLimit: an empty one would render sizeLimit: null. */}}
{{- if not (regexMatch "^[0-9]+(\\.[0-9]+)?([KMGTPE]i|[kMGTPE])?$" (toString $p.persistence.size)) }}{{ fail (printf "proxy.persistence.size must be a size such as 2Gi (the claim's size, or the emptyDir's sizeLimit), got %q" (toString $p.persistence.size)) }}{{ end }}
{{- if not (regexMatch "^[0-9]+[KMG]?$" (toString $p.cacheSize)) }}{{ fail (printf "proxy.cacheSize must be a size such as 32M, got %v" $p.cacheSize) }}{{ end }}
{{- range $k := list "trapperFrom" "serverEgress" "egress" "extraEnv" }}
{{- if not (or (kindIs "slice" (get $p $k)) (kindIs "invalid" (get $p $k))) }}{{ fail (printf "proxy.%s must be a list" $k) }}{{ end }}
{{- end }}
{{- if and (eq (include "zabbix.kind" .) "StatefulSet") $p.persistence.enabled $p.persistence.existingClaim }}{{ fail "proxy.persistence.existingClaim is not supported with StatefulSet (it always creates claims)" }}{{ end }}
{{- if and (eq (include "zabbix.kind" .) "Singleton") (eq .Values.workload.pvcRetentionWhenDeleted "Delete") $p.persistence.enabled $p.persistence.existingClaim }}{{ fail "pvcRetentionWhenDeleted: Delete with proxy.persistence.existingClaim would delete that claim with the Singleton" }}{{ end }}
{{- with $p.register }}{{ if .enabled }}
{{- if not (include "zabbix.centralApiUrl" $) }}{{ fail "proxy.register needs the central server's API: set nodeAgent.autoregistration.apiUrl and nodeAgent.autoregistration.apiTokenSecret (an API token of a Super admin of the central server)" }}{{ end }}
{{- if not .template }}{{ fail "proxy.register.template must not be empty" }}{{ end }}
{{- if not .hostGroup }}{{ fail "proxy.register.hostGroup must not be empty" }}{{ end }}
{{- if not (regexMatch "^[0-9]{1,5}$" (toString .timeoutSeconds)) }}{{ fail "proxy.register.timeoutSeconds must be a whole number of seconds" }}{{ end }}
{{- if not (regexMatch "^[0-3]$" (toString .backoffLimit)) }}{{ fail (printf "proxy.register.backoffLimit must be a whole number from 0 to 3 (got %v)" .backoffLimit) }}{{ end }}
{{- end }}{{ end }}
{{- end }}
{{- $km := .Values.kubernetesMonitoring }}
{{- if $km.enabled }}
{{- range $k := list "apiServerPeers" "stateMetricsPeers" "nodeExporterPeers" }}
{{- if not (or (kindIs "slice" (get $km $k)) (kindIs "invalid" (get $km $k))) }}{{ fail (printf "kubernetesMonitoring.%s must be a list of NetworkPolicy peers ([] = any address)" $k) }}{{ end }}
{{- end }}
{{- if and $p.enabled $p.egress (or $km.apiServerPeers $km.stateMetricsPeers $km.nodeExporterPeers) }}
{{- fail "kubernetesMonitoring.apiServerPeers, stateMetricsPeers and nodeExporterPeers narrow the proxy's default egress rules, which proxy.egress replaces: with proxy.egress set, put those peers into your proxy.egress rules instead" }}
{{- end }}
{{- end }}
{{- end }}

{{- define "zabbix.proxyName" -}}
{{- printf "%s-proxy" (include "zabbix.fullname" .) }}
{{- end }}

{{/* The global macro on the central server that records which cluster registered the proxy
     (value: clusterName), as a JSON string for the Jobs: {$K8S.PROXY.CLUSTER:"<proxy.hostname>"}.
     The context is quoted; proxy.hostname has no quotes or backslashes (validated). */}}
{{- define "zabbix.proxy.recordMacro" -}}
{{- printf "{$K8S.PROXY.CLUSTER:\"%s\"}" (toString .Values.proxy.hostname) | toJson }}
{{- end }}

{{- define "zabbix.proxy.pskSecret" -}}
{{- default (printf "%s-psk" (include "zabbix.proxyName" .)) .Values.proxy.psk.existingSecret }}
{{- end }}

{{/* The central server's trapper for the proxy's Server setting: address:port (an IPv6
     address in brackets). */}}
{{- define "zabbix.proxy.serverHost" -}}
{{- $a := toString .Values.proxy.serverAddress }}
{{- if contains ":" $a }}{{ printf "[%s]:%v" $a .Values.proxy.serverPort }}{{ else }}{{ printf "%s:%v" $a .Values.proxy.serverPort }}{{ end }}
{{- end }}

{{/* Data (base64) of the proxy's generated PSK Secret, as JSON: the stored values (lookup), else
     identity = proxy.hostname and a new 32-byte key. Computed once and cached on the root
     context (like zabbix.nodeAgent.pskData), so the Secret and the proxy pod's checksum/psk
     always agree. Call with $. */}}
{{- define "zabbix.proxy.pskData" -}}
{{- if not (hasKey $ "zabbixProxyPskData") }}
{{- $existing := include "zabbix.lookup" (dict "root" $ "apiVersion" "v1" "kind" "Secret" "ns" .Release.Namespace "name" (include "zabbix.proxy.pskSecret" .)) | fromJson }}
{{- $data := $existing.data | default dict }}
{{- $_ := set $ "zabbixProxyPskData" (dict
      "identity" (ternary (get $data "identity") (toString .Values.proxy.hostname | trunc 128 | b64enc) (hasKey $data "identity"))
      "psk" (ternary (get $data "psk") (printf "%x" (randBytes 32 | b64dec) | b64enc) (hasKey $data "psk"))) }}
{{- end }}
{{- toJson (get $ "zabbixProxyPskData") }}
{{- end }}

{{/* Checksum of the proxy's PSK (for its pod template), or empty when it can't be known (an
     existingSecret without cluster access). Call with $. */}}
{{- define "zabbix.proxy.pskChecksum" -}}
{{- if .Values.proxy.psk.existingSecret }}
{{- $s := include "zabbix.lookup" (dict "root" $ "apiVersion" "v1" "kind" "Secret" "ns" .Release.Namespace "name" .Values.proxy.psk.existingSecret) | fromJson }}
{{- with $s.data }}
{{- dict "identity" (get . "identity" | default "") "psk" (get . "psk" | default "") | toJson | sha256sum }}
{{- end }}
{{- else }}
{{- include "zabbix.proxy.pskData" . | sha256sum }}
{{- end }}
{{- end }}

{{/* Command (JSON list) that runs the proxy image's entrypoint with ZBX_TLSPSKIDENTITY set from
     the PSK identity file, without trailing line breaks (as the register Job reads it). The
     container's args are passed on as "$@". */}}
{{- define "zabbix.proxy.withIdentity" -}}
{{- list "/bin/sh" "-c" "set -e; ZBX_TLSPSKIDENTITY=$(cat /run/secrets/zabbix-proxy/identity); export ZBX_TLSPSKIDENTITY; exec /usr/bin/docker-entrypoint \"$@\"" "zabbix-proxy" | toJson }}
{{- end }}

{{/* kubernetesMonitoring: the ServiceAccount (and its token Secret) and the cluster-wide RBAC
     names (with the namespace: cluster-scoped names are shared by every release). */}}
{{- define "zabbix.kubernetesName" -}}
{{- printf "%s-kubernetes" (include "zabbix.fullname" .) }}
{{- end }}

{{- define "zabbix.kubernetesTokenSecret" -}}
{{- printf "%s-kubernetes-token" (include "zabbix.fullname" .) }}
{{- end }}

{{- define "zabbix.kubernetesRbacName" -}}
{{- printf "%s-%s-kubernetes" .Release.Namespace (include "zabbix.fullname" .) | trunc 253 }}
{{- end }}

{{/* Egress rule (YAML list) to the central server's API (nodeAgent.autoregistration.apiUrl): its
     port (from the URL, else 443/80), any address; or nodeAgent.autoregistration.apiEgress, which
     replaces it (e.g. an in-cluster Service whose targetPort differs from its port: the policy
     sees the pod's port after DNAT). */}}
{{- define "zabbix.np.centralApi" -}}
{{- with .Values.nodeAgent.autoregistration.apiEgress -}}
# The central server's API: nodeAgent.autoregistration.apiEgress
{{- toYaml . | nindent 0 }}
{{- else }}
{{- $port := include "zabbix.centralApiPort" . }}
{{- $u := urlParse (include "zabbix.centralApiUrl" .) -}}
# The central server's API ({{ $u.scheme }}://{{ $u.host }})
- ports:
    - port: {{ $port }}
      protocol: TCP
{{- end }}
{{- end }}

{{/* The port of the central server's API (nodeAgent.autoregistration.apiUrl): the URL's, else
     443 for https:// and 80 for http://. Fails unless the URL's host part is a DNS name, an IPv4
     address or an IPv6 address in brackets, with an optional port 1 to 65535 (it becomes the
     NetworkPolicy's egress port). Call with $. */}}
{{- define "zabbix.centralApiPort" -}}
{{- $url := include "zabbix.centralApiUrl" . }}
{{- $m := regexFind "^[A-Za-z]+://[^/?#]*" $url }}
{{- $hostPort := regexReplaceAll "^[A-Za-z]+://" $m "" }}
{{- if not (regexMatch "^([0-9A-Za-z_]([0-9A-Za-z_-]*[0-9A-Za-z_])?(\\.[0-9A-Za-z_]([0-9A-Za-z_-]*[0-9A-Za-z_])?)*\\.?|\\[[0-9A-Fa-f:.]+\\])(:[0-9]+)?$" $hostPort) }}
{{- fail (printf "nodeAgent.autoregistration.apiUrl must have a host name or IP address with an optional port (host or host:port, an IPv6 address in brackets), got %q in %q" $hostPort $url) }}
{{- end }}
{{- $port := regexFind ":[0-9]+$" $hostPort | trimPrefix ":" }}
{{- if $port }}
{{- if or (gt (len $port) 5) (lt (atoi $port) 1) (gt (atoi $port) 65535) }}
{{- fail (printf "nodeAgent.autoregistration.apiUrl's port must be 1 to 65535, got %s in %q" $port $url) }}
{{- end }}
{{- atoi $port }}
{{- else }}
{{- ternary "443" "80" (hasPrefix "https://" $url) }}
{{- end }}
{{- end }}
