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
{{- /* null (e.g. --reuse-values from a chart without the key) means off, like 0 */}}
{{- if not (kindIs "invalid" .Values.web.preStopSleepSeconds) }}
{{- $sleep := toString .Values.web.preStopSleepSeconds }}
{{- if not (regexMatch "^[0-9]+$" $sleep) }}{{ fail (printf "web.preStopSleepSeconds must be a whole number of seconds (0 = off), got %q" $sleep) }}{{ end }}
{{- if ge (int $sleep) (int .Values.terminationGracePeriodSeconds) }}{{ fail (printf "web.preStopSleepSeconds (%s) must be less than terminationGracePeriodSeconds (%v): the sleep counts towards it, and nginx and PHP-FPM need time to stop after it" $sleep .Values.terminationGracePeriodSeconds) }}{{ end }}
{{- end }}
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
{{- include "zabbix.validateTemplates" . }}
{{- include "zabbix.validateWeb" . }}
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
{{- /* Added after the first chart versions: unset means false, so values from before (helm
       upgrade --reuse-values) still render. */}}
{{- range $path := list "kubernetesMonitoring.templates.enabled" "templates.folder.enabled" "web.saml.enabled" }}
{{- include "zabbix.checkBool" (dict "root" $ "path" $path "nilOk" true) }}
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

{{/* The regex of one IPv4 octet, 0-255 without leading zeros. */}}
{{- define "zabbix.cidrOctet" -}}
(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])
{{- end }}

{{/* The network address of a CIDR, with the bits after the prefix cleared, as a CIDR: e.g.
     "172.20.20.140/29" gives "172.20.20.136/29" and "fd00::1/64" gives "fd00::/64" (IPv6
     compressed, lower case; an IPv4-mapped address, ::ffff:0:0/96, with its last 32 bits as a
     dotted IPv4 part: "::ffff:1.2.3.4/120" gives "::ffff:1.2.3.0/120"). Renders "" when the
     address can't be parsed. Call with the CIDR string. */}}
{{- define "zabbix.cidrNetwork" -}}
{{- $parts := splitList "/" (toString .) }}
{{- $addr := lower (first $parts) }}
{{- $octet := include "zabbix.cidrOctet" . }}
{{- $v4 := printf "^(%s\\.){3}%s$" $octet $octet }}
{{- if and (eq (len $parts) 2) (regexMatch "^[0-9]{1,3}$" (last $parts)) }}
{{- $p := atoi (last $parts) }}
{{- if and (regexMatch $v4 $addr) (le $p 32) }}
{{- /* IPv4: the address as one number (int64), less its remainder by 2^(32-prefix). */}}
{{- $n := 0 }}
{{- range splitList "." $addr }}{{ $n = add (mul $n 256) (atoi .) }}{{ end }}
{{- $blk := 1 }}
{{- range until (int (sub 32 $p)) }}{{ $blk = mul $blk 2 }}{{ end }}
{{- $n = sub $n (mod $n $blk) }}
{{- printf "%d.%d.%d.%d/%d" (div $n 16777216) (mod (div $n 65536) 256) (mod (div $n 256) 256) (mod $n 256) $p }}
{{- else if and (contains ":" $addr) (le $p 128) }}
{{- /* IPv6: eight 16-bit groups. */}}
{{- $ok := true }}
{{- if contains "." $addr }}
{{- /* A trailing dotted IPv4 part (::ffff:1.2.3.4) becomes the last two groups. */}}
{{- $tail := regexReplaceAll "^.*:" $addr "" }}
{{- if regexMatch $v4 $tail }}
{{- $o := splitList "." $tail }}
{{- $addr = printf "%s%x:%x" (trimSuffix $tail $addr) (add (mul (atoi (index $o 0)) 256) (atoi (index $o 1))) (add (mul (atoi (index $o 2)) 256) (atoi (index $o 3))) }}
{{- else }}
{{- $ok = false }}
{{- end }}
{{- end }}
{{- $groups := list }}
{{- $halves := splitList "::" $addr }}
{{- if eq (len $halves) 1 }}
{{- $groups = splitList ":" $addr }}
{{- else if eq (len $halves) 2 }}
{{- $l := list }}{{ if first $halves }}{{ $l = splitList ":" (first $halves) }}{{ end }}
{{- $r := list }}{{ if last $halves }}{{ $r = splitList ":" (last $halves) }}{{ end }}
{{- $missing := sub 8 (add (len $l) (len $r)) }}
{{- if lt $missing 1 }}{{ $ok = false }}{{ else }}
{{- $groups = $l }}
{{- range until (int $missing) }}{{ $groups = append $groups "0" }}{{ end }}
{{- $groups = concat $groups $r }}
{{- end }}
{{- else }}
{{- $ok = false }}
{{- end }}
{{- if ne (len $groups) 8 }}{{ $ok = false }}{{ end }}
{{- range $groups }}{{ if not (regexMatch "^[0-9a-f]{1,4}$" .) }}{{ $ok = false }}{{ end }}{{ end }}
{{- if $ok }}
{{- /* Groups wholly within the prefix stay, those wholly after it become 0, and the group
       the prefix ends in loses its remainder by 2^(bits of it after the prefix). */}}
{{- $net := list }}
{{- range $i, $g := $groups }}
{{- $v := int64 (printf "0x%s" $g) }}
{{- $lo := mul $i 16 }}
{{- if le (add $lo 16) $p }}
{{- $net = append $net $v }}
{{- else if ge $lo $p }}
{{- $net = append $net 0 }}
{{- else }}
{{- $blk := 1 }}
{{- range until (int (sub (add $lo 16) $p)) }}{{ $blk = mul $blk 2 }}{{ end }}
{{- $net = append $net (sub $v (mod $v $blk)) }}
{{- end }}
{{- end }}
{{- /* Compressed: the first longest run of two or more zero groups becomes "::". */}}
{{- $best := -1 }}{{ $bestLen := 0 }}{{ $cur := -1 }}{{ $curLen := 0 }}
{{- range $i, $v := $net }}
{{- if eq (int64 $v) 0 }}
{{- if lt $cur 0 }}{{ $cur = $i }}{{ $curLen = 0 }}{{ end }}
{{- $curLen = add $curLen 1 }}
{{- if gt $curLen $bestLen }}{{ $best = $cur }}{{ $bestLen = $curLen }}{{ end }}
{{- else }}
{{- $cur = -1 }}
{{- end }}
{{- end }}
{{- $hex := list }}
{{- range $net }}{{ $hex = append $hex (printf "%x" .) }}{{ end }}
{{- if and (eq $best 0) (eq $bestLen 5) (eq (int64 (index $net 5)) 65535) }}
{{- /* IPv4-mapped (groups 0-4 zero, group 5 ffff): the last two groups as dotted IPv4. */}}
{{- $g6 := int64 (index $net 6) }}{{ $g7 := int64 (index $net 7) }}
{{- printf "::ffff:%d.%d.%d.%d/%d" (div $g6 256) (mod $g6 256) (div $g7 256) (mod $g7 256) $p }}
{{- else if ge $bestLen 2 }}
{{- printf "%s::%s/%d" (join ":" (slice $hex 0 $best)) (join ":" (slice $hex (add $best $bestLen | int))) $p }}
{{- else }}
{{- printf "%s/%d" (join ":" $hex) $p }}
{{- end }}
{{- end }}
{{- end }}
{{- end }}
{{- end }}

{{/* Fails unless .cidr is an IPv4 or IPv6 CIDR whose address has no bits set beyond the prefix
     (the API server refuses such an ipBlock.cidr at apply, which helm template doesn't catch);
     the message names the network address to use. Call with
     (dict "path" "nodeAgent.nodeCidrs" "cidr" .). Renders nothing. */}}
{{- define "zabbix.checkCidr" -}}
{{- /* IPv4: octets 0-255, prefix 0-32. IPv6: hex groups and colons (a trailing dotted IPv4
       part allowed), prefix 0-128. */}}
{{- $octet := include "zabbix.cidrOctet" . }}
{{- $v4 := printf "^(%s\\.){3}%s/(3[0-2]|[12]?[0-9])$" $octet $octet }}
{{- $v6 := "^[0-9a-fA-F:.]*:[0-9a-fA-F:.]*/(12[0-8]|1[01][0-9]|[1-9]?[0-9])$" }}
{{- if not (and (kindIs "string" .cidr) (or (regexMatch $v4 .cidr) (regexMatch $v6 .cidr))) }}
{{- fail (printf "%s: %q is not a CIDR (e.g. 10.0.0.0/24 or fd00::/64)" .path (toString .cidr)) }}
{{- end }}
{{- /* Compared with the address itself as a full-length prefix, so that a different but
       equal spelling (fd00:0::/64, FD00::/64) isn't taken for host bits: both sides are the
       helper's canonical form. */}}
{{- $addr := first (splitList "/" .cidr) }}
{{- $bits := ternary 128 32 (contains ":" $addr) }}
{{- $net := include "zabbix.cidrNetwork" .cidr }}
{{- if not $net }}
{{- /* IPv6-shaped but not an address (1::2::3, 12345::, nine groups, ...). */}}
{{- fail (printf "%s: %q is not a CIDR (e.g. 10.0.0.0/24 or fd00::/64)" .path .cidr) }}
{{- end }}
{{- $self := include "zabbix.cidrNetwork" (printf "%s/%d" $addr $bits) }}
{{- if ne (first (splitList "/" $net)) (first (splitList "/" $self)) }}
{{- fail (printf "%s: %q has bits set beyond the prefix; use %s (or one /%d per node)" .path .cidr $net $bits) }}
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
{{- include "zabbix.checkCidr" (dict "path" "nodeAgent.nodeCidrs" "cidr" .) }}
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
{{- /* macros and hideDiscoveredNodes (fails on what the Job can't set). */}}
{{- $_ := include "zabbix.proxy.registerMacros" $ }}
{{- end }}{{ end }}
{{- end }}
{{- /* hideDiscoveredNodes wherever it is set: an invalid value, or true where the chart doesn't
     manage the cluster's host (proxy.register off, full mode), fails instead of being ignored. */}}
{{- if and (kindIs "map" $p.register) (not (kindIs "invalid" $p.register.hideDiscoveredNodes)) }}
{{- $_ := include "zabbix.proxy.hideDiscoveredNodes" . }}
{{- end }}
{{- /* proxy.register.macros likewise: set (an entry that isn't null) where the register Job
     doesn't run fails instead of being ignored. */}}
{{- if and (kindIs "map" $p.register) (not (and $p.enabled $p.register.enabled)) }}
{{- $m := $p.register.macros }}
{{- $set := and (not (kindIs "invalid" $m)) (not (kindIs "map" $m)) }}
{{- if kindIs "map" $m }}{{ range $_, $v := $m }}{{ if not (kindIs "invalid" $v) }}{{ $set = true }}{{ end }}{{ end }}{{ end }}
{{- if $set }}{{ fail "proxy.register.macros is set, but only the register Job sets those macros, on the cluster's host k8s-<clusterName>, and it runs only with proxy.enabled and proxy.register.enabled (remote mode): turn those on, or remove proxy.register.macros. In full mode (or without proxy.register) the chart doesn't manage the cluster's host: set the macros on it yourself, with its other macros (README, Kubernetes monitoring: \"create the cluster's host\")" }}{{ end }}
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

{{/* proxy.register.hideDiscoveredNodes: "true" when the register Job sets
     {$KUBE.LLD.FILTER.NODE.NOT_MATCHES} = ".*" on the cluster's host, else empty. auto (or
     unset, e.g. --reuse-values from a chart without it) = on with node agents that send to this
     release's proxy. Needs proxy.register and kubernetesMonitoring (there is no cluster host
     without them): true without them fails. Other values fail. */}}
{{- define "zabbix.proxy.hideDiscoveredNodes" -}}
{{- $r := .Values.proxy.register }}
{{- $h := $r.hideDiscoveredNodes }}
{{- if kindIs "invalid" $h }}{{ $h = "auto" }}{{ end }}
{{- if not (or (kindIs "bool" $h) (and (kindIs "string" $h) (eq $h "auto"))) }}
{{- fail (printf "proxy.register.hideDiscoveredNodes must be auto, true or false (true and false as booleans, not strings), got %s %s" (kindOf $h) (toJson $h)) }}
{{- end }}
{{- $on := and .Values.proxy.enabled $r.enabled .Values.kubernetesMonitoring.enabled }}
{{- if kindIs "bool" $h }}
{{- if and $h (not $on) }}{{ fail "proxy.register.hideDiscoveredNodes is true, but the register Job only manages the cluster's host k8s-<clusterName> with proxy.enabled, proxy.register.enabled and kubernetesMonitoring.enabled (remote mode): turn those on, or set hideDiscoveredNodes to auto or false. In full mode (or without proxy.register) the chart doesn't manage the cluster's host: set {$KUBE.LLD.FILTER.NODE.NOT_MATCHES} = .* on it yourself (README, Kubernetes monitoring: \"With nodeAgent, every node appears twice\")" }}{{ end }}
{{- if $h }}true{{ end }}
{{- else if and $on (eq (include "zabbix.nodeAgent.target" .) "proxy") }}true
{{- end }}
{{- end }}

{{/* A valid user macro name as Zabbix compares names (CUserMacro's trimMacro, through
     CUserMacroParser): {$NAME}, or {$NAME:"context"} / {$NAME:regex:"..."} with the context
     unquoted (\" read as ") and the spaces after ":", "regex:" and the closing quote dropped.
     An unquoted context is taken as it is, up to "}" (its trailing spaces count). */}}
{{- define "zabbix.macroKey" -}}
{{- if contains ":" . }}
{{- $base := regexReplaceAll `^(\{\$[A-Z0-9_.]+):.*$` . "${1}" }}
{{- $ctx := regexReplaceAll `^ +` (regexReplaceAll `^\{\$[A-Z0-9_.]+:(.*)\}$` . "${1}") "" }}
{{- $re := "" }}
{{- if hasPrefix "regex:" $ctx }}{{ $re = "regex:" }}{{ $ctx = regexReplaceAll `^ +` (trimPrefix "regex:" $ctx) "" }}{{ end }}
{{- if hasPrefix "\"" $ctx }}{{ $ctx = regexReplaceAll `^"(.*)" *$` $ctx "${1}" | replace "\\\"" "\"" }}{{ end }}
{{- printf "%s:%s\"%s\"}" $base $re $ctx }}
{{- else }}{{ . }}{{ end }}
{{- end }}

{{/* The extra macros the register Job sets on the cluster's host, as a JSON list of
     {kind, name, value, secretName, key, description, hasDescription}: proxy.register.macros
     (kind text or secret, sorted by name), then {$KUBE.LLD.FILTER.NODE.NOT_MATCHES} = ".*"
     (kind default) with hideDiscoveredNodes, unless proxy.register.macros has it. Fails on
     values the Job can't set (names, types, the macros the Job owns). [] without proxy.register
     or kubernetesMonitoring. */}}
{{- define "zabbix.proxy.registerMacros" -}}
{{- $r := .Values.proxy.register }}
{{- $out := list }}
{{- if and .Values.proxy.enabled $r.enabled }}
{{- $m0 := $r.macros }}
{{- if kindIs "invalid" $m0 }}{{ $m0 = dict }}{{ end }}
{{- if not (kindIs "map" $m0) }}{{ fail (printf "proxy.register.macros must be a map of macro name -> value (see values.yaml), got %s" (kindOf $m0)) }}{{ end }}
{{- /* A null entry is no entry (so that a later -f or --set "...=null" can drop one). */}}
{{- $m := dict }}
{{- range $name, $v := $m0 }}{{ if not (kindIs "invalid" $v) }}{{ $_ := set $m $name $v }}{{ end }}{{ end }}
{{- if and $m (not .Values.kubernetesMonitoring.enabled) }}{{ fail "proxy.register.macros: the register Job sets them on the cluster's host k8s-<clusterName>, which it only manages with kubernetesMonitoring.enabled: turn it on, or remove proxy.register.macros" }}{{ end }}
{{- if gt (len $m) 30 }}{{ fail (printf "proxy.register.macros has %d macros: at most 30 (the Job's record of what it set is one macro value of at most 2048 characters)" (len $m)) }}{{ end }}
{{- $seen := dict }}
{{- range $name, $v := $m }}
{{- $what := printf "proxy.register.macros %q" $name }}
{{- /* Zabbix's rules (CUserMacroParser): the context (after "regex:" for a regular
     expression) is either quoted, "...", with \" for a quote inside and nothing but spaces after
     the closing quote, or unquoted: anything up to the first "}", not starting with a quote. Spaces
     before it (and before "regex:") don't count. An empty quoted context ({$X:""}) is accepted;
     an empty unquoted one ({$X:}), which Zabbix allows, is refused here. */}}
{{- $ctx := `("([^"\\]|\\+[^\\])*" *|[^ "}][^}]*)\}$` }}
{{- $badName := not (regexMatch (printf `^\{\$[A-Z0-9_.]+(: *%s|\}$)` $ctx) $name) }}
{{- if regexMatch `^\{\$[A-Z0-9_.]+: *regex:` $name }}{{ $badName = not (regexMatch (printf `^\{\$[A-Z0-9_.]+: *regex: *%s` $ctx) $name) }}{{ end }}
{{- if or $badName (regexMatch "[[:cntrl:]]" $name) (gt (len (splitList "" $name)) 255) }}
{{- fail (printf "%s is not a Zabbix user macro name: {$NAME} or {$NAME:\"context\"} (also {$NAME:context} and {$NAME:regex:\"...\"}; a quoted context with \\\" for a quote and nothing after its closing quote, an unquoted one not empty and without \"}\"), NAME of A-Z, 0-9, \"_\" and \".\", at most 255 characters, no control characters. Quote it in YAML (\"{$MY.MACRO}\": value)" $what) }}
{{- end }}
{{- /* The name as Zabbix compares macros (its trimMacro): {$X:a}, {$X: "a" } and {$X:"a"} are one
     macro, so two such entries would set the same one. */}}
{{- $key := include "zabbix.macroKey" $name }}
{{- with get $seen $key }}{{ fail (printf "%s and %q are the same macro to Zabbix (a context is the same quoted or not, and spaces after \":\", \"regex:\" and the closing quote don't count): keep one" $what .) }}{{ end }}
{{- $_ := set $seen $key $name }}
{{- /* (By $key: {$HTTP.TLS.VERIFY:Kubernetes Cluster} and {$HTTP.TLS.VERIFY: "Kubernetes Cluster" }
     too; {$HTTP.TLS.VERIFY:Kubernetes Cluster }, its unquoted trailing space counting, is
     another macro.) */}}
{{- if has $key (list "{$KUBE.API.URL}" "{$KUBE.API.TOKEN}" "{$HTTP.TLS.VERIFY:\"Kubernetes Cluster\"}") }}
{{- fail (printf "%s: the register Job sets {$KUBE.API.URL}, {$KUBE.API.TOKEN} and {$HTTP.TLS.VERIFY:\"Kubernetes Cluster\"} on the cluster's host itself (on every run), so proxy.register.macros can't set them. Remove it" $what) }}
{{- end }}
{{- if eq $key "{$K8S.REGISTER.MACROS}" }}
{{- fail (printf "%s: that is the register Job's record of the macros it set (README, Registering on the central server). Remove it" $what) }}
{{- end }}
{{- $e := dict "name" $name "kind" "text" "hasDescription" false "description" "" }}
{{- if kindIs "map" $v }}
{{- range $k, $_ := $v }}
{{- if not (has $k (list "value" "type" "description" "secretName" "key")) }}{{ fail (printf "%s: unknown key %q (value, type, description; secretName and key with type secret)" $what $k) }}{{ end }}
{{- end }}
{{- $type := $v.type | default "text" }}
{{- if not (has $type (list "text" "secret")) }}{{ fail (printf "%s: type must be text or secret, got %s" $what (toJson $type)) }}{{ end }}
{{- if hasKey $v "description" }}
{{- if not (kindIs "string" $v.description) }}{{ fail (printf "%s: description must be a string, got %s" $what (kindOf $v.description)) }}{{ end }}
{{- /* (Zabbix allows 65535; the Job gets every macro in one environment variable.) */}}
{{- $dchars := len (splitList "" $v.description) }}
{{- if gt $dchars 2048 }}{{ fail (printf "%s: the description is %d characters long: at most 2048 here" $what $dchars) }}{{ end }}
{{- $_ := set $e "description" $v.description }}{{ $_ := set $e "hasDescription" true }}
{{- end }}
{{- if eq $type "secret" }}
{{- if hasKey $v "value" }}{{ fail (printf "%s: type secret takes its value from a Secret (secretName and key), never inline: remove value" $what) }}{{ end }}
{{- $sn := $v.secretName | default "" | toString }}
{{- $sk := $v.key | default "" | toString }}
{{- if not (regexMatch "^[a-z0-9]([-a-z0-9.]{0,251}[a-z0-9])?$" $sn) }}{{ fail (printf "%s: type secret needs secretName, the name of a Secret in the release namespace (got %q)" $what $sn) }}{{ end }}
{{- if not (regexMatch "^[-._a-zA-Z0-9]{1,253}$" $sk) }}{{ fail (printf "%s: type secret needs key, the Secret's key that holds the value (got %q)" $what $sk) }}{{ end }}
{{- $_ := set $e "kind" "secret" }}{{ $_ := set $e "secretName" $sn }}{{ $_ := set $e "key" $sk }}
{{- else }}
{{- if or (hasKey $v "secretName") (hasKey $v "key") }}{{ fail (printf "%s: secretName and key are for type secret (set type: secret), not text" $what) }}{{ end }}
{{- if not (hasKey $v "value") }}{{ fail (printf "%s: type text needs a value" $what) }}{{ end }}
{{- $v = $v.value }}
{{- end }}
{{- end }}
{{- if eq $e.kind "text" }}
{{- if or (kindIs "float64" $v) (kindIs "int64" $v) (kindIs "int" $v) }}
{{- /* A values file gives every number as a float64 (--set: whole numbers as int64), so its
     spelling is lost: 1.10 reads 1.1, 1e21 and 12345678901234567890 can't be written back
     exactly. Only a whole number below 2^53 (exact in a float64) is taken, written as a plain
     integer (1.0, 1e3, -0, 0x1F and 0123 become 1, 1000, 0, 31 and 83: that can't be told apart
     here, the docs say to quote what must keep its spelling); a fraction or a bigger number is
     refused. */}}
{{- if kindIs "float64" $v }}
{{- if not (and (eq $v (floor $v)) (lt $v 9007199254740992.0) (gt $v -9007199254740992.0)) }}
{{- fail (printf "%s: quote the value (\"1.10\", not 1.10): YAML reads it as a number, and unquoted only whole numbers below 2^53 are taken, written as plain integers (1.0, 1e3, 0x1F and 0123 become 1, 1000, 31 and 83); a fraction or a bigger number is refused. Quote anything whose spelling matters" $what) }}
{{- end }}
{{- $v = int64 $v }}
{{- end }}
{{- $v = toString $v }}
{{- end }}
{{- if not (kindIs "string" $v) }}
{{- fail (printf "%s: the value must be a string (quote it: \"true\"), a number, or a map { value, type, description } (type secret: { type: secret, secretName, key }), got %s" $what (kindOf $v)) }}
{{- end }}
{{- $chars := len (splitList "" $v) }}
{{- if gt $chars 2048 }}{{ fail (printf "%s: the value is %d characters long: Zabbix allows at most 2048" $what $chars) }}{{ end }}
{{- $_ := set $e "value" $v }}
{{- end }}
{{- $out = append $out $e }}
{{- end }}
{{- if and (include "zabbix.proxy.hideDiscoveredNodes" .) (not (hasKey $m "{$KUBE.LLD.FILTER.NODE.NOT_MATCHES}")) }}
{{- $out = append $out (dict "kind" "default" "name" "{$KUBE.LLD.FILTER.NODE.NOT_MATCHES}" "value" ".*" "hasDescription" true
      "description" "Set by the zabbix Helm chart's proxy register Job (proxy.register.hideDiscoveredNodes): the node agents provide the nodes' hosts, so this template discovers no node hosts.") }}
{{- end }}
{{- end }}
{{- toJson $out }}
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

{{/* --- Zabbix templates (kubernetesMonitoring.templates, templates) --- */}}

{{/* The templates values as JSON, with what an older values file (helm upgrade --reuse-values)
     lacks filled in: {"builtin": bool, "import": map, "link": map, "job": map, "folder": map}.
     Call with $. */}}
{{- define "zabbix.templates.values" -}}
{{- $t := .Values.templates | default dict }}
{{- if not (kindIs "map" $t) }}{{ fail "templates must be a map (see values.yaml): import, link, job, folder" }}{{ end }}
{{- $km := .Values.kubernetesMonitoring | default dict }}
{{- $kt := get $km "templates" | default dict }}
{{- if not (kindIs "map" $kt) }}{{ fail "kubernetesMonitoring.templates must be a map (see values.yaml): { enabled: true }" }}{{ end }}
{{- $folder := get $t "folder" | default dict }}
{{- if not (kindIs "map" $folder) }}{{ fail "templates.folder must be a map (see values.yaml), not null or a single value; to turn it off set templates.folder.enabled=false" }}{{ end }}
{{- $job := get $t "job" | default dict }}
{{- if not (kindIs "map" $job) }}{{ fail "templates.job must be a map (see values.yaml)" }}{{ end }}
{{- /* values.yaml's defaults, for the keys the values lack: a release from an earlier chart
       version upgraded with --reuse-values has no templates section at all. Per key, only when
       it is missing (or null): a value given is kept as it is, 0, false and {} included (merge
       would take those for empty and put the default back, e.g. backoffLimit 0 or resources
       without limits). */}}
{{- $jobDefaults := dict "timeoutSeconds" 600 "backoffLimit" 2 "resources" (dict "requests" (dict "cpu" "10m" "memory" "32Mi") "limits" (dict "cpu" "500m" "memory" "128Mi")) }}
{{- $folderDefaults := dict "enabled" false "volume" dict "subPath" "" "rescanInterval" 0 "resources" (dict "requests" (dict "cpu" "5m" "memory" "16Mi") "limits" (dict "cpu" "200m" "memory" "128Mi")) }}
{{- $job = deepCopy $job }}
{{- range $k, $v := $jobDefaults }}{{ if or (not (hasKey $job $k)) (kindIs "invalid" (get $job $k)) }}{{ $_ := set $job $k $v }}{{ end }}{{ end }}
{{- $folder = deepCopy $folder }}
{{- range $k, $v := $folderDefaults }}{{ if or (not (hasKey $folder $k)) (kindIs "invalid" (get $folder $k)) }}{{ $_ := set $folder $k $v }}{{ end }}{{ end }}
{{- $import := get $t "import" | default dict }}
{{- if not (kindIs "map" $import) }}{{ fail "templates.import must be a map of file name -> template file content (e.g. { my_app.yaml: <content> })" }}{{ end }}
{{- $link := get $t "link" | default dict }}
{{- if not (kindIs "map" $link) }}{{ fail "templates.link must be a map of host name -> list of template names (e.g. { k8s-prod: [\"Kubernetes Cluster by HTTP (extended)\"] })" }}{{ end }}
{{- /* A volume source set to null in a later values file (to switch sources) is left out. */}}
{{- if kindIs "map" (get $folder "volume") }}
{{- $vol := dict }}
{{- range $k, $v := $folder.volume }}{{ if not (kindIs "invalid" $v) }}{{ $_ := set $vol $k $v }}{{ end }}{{ end }}
{{- $folder = merge (dict "volume" $vol) (omit $folder "volume") }}
{{- end }}
{{- dict "builtin" (eq (toString (get $kt "enabled")) "true") "import" $import "link" $link "job" $job "folder" $folder | toJson }}
{{- end }}

{{/* Where the template import Job and the template-sync container reach the Zabbix API: "local"
     (this release's frontend: server and web on), "central" (remote mode with
     nodeAgent.autoregistration.apiUrl) or empty (no API). */}}
{{- define "zabbix.templates.apiMode" -}}
{{- if and .Values.server.enabled .Values.web.enabled }}local
{{- else if and .Values.proxy.enabled (include "zabbix.centralApiUrl" .) }}central
{{- end }}
{{- end }}

{{/* The API URL for the template import Job and the template-sync container. */}}
{{- define "zabbix.templates.apiUrl" -}}
{{- if eq (include "zabbix.templates.apiMode" .) "central" }}
{{- include "zabbix.centralApiUrl" . }}
{{- else }}
{{- printf "http://%s-web.%s.svc:%v/api_jsonrpc.php" (include "zabbix.fullname" .) .Release.Namespace .Values.web.service.port }}
{{- end }}
{{- end }}

{{/* The cluster's host (k8s-<clusterName>) when the proxy register Job creates it (remote mode:
     proxy.register with kubernetesMonitoring), else empty. The register Job runs after the
     template import Job, so on a first install the host doesn't exist yet when the import Job
     runs: the register Job links this host's templates.link entries, after it has created (or
     updated) the host; the import Job only checks that those templates exist. */}}
{{- define "zabbix.templates.registerHost" -}}
{{- if and .Values.proxy.enabled .Values.proxy.register.enabled .Values.kubernetesMonitoring.enabled (eq (include "zabbix.templates.apiMode" .) "central") }}
{{- printf "k8s-%s" (toString .Values.clusterName) }}
{{- end }}
{{- end }}

{{/* The template names that templates.link gives for that host, as JSON ([] when none). */}}
{{- define "zabbix.templates.registerLinks" -}}
{{- $h := include "zabbix.templates.registerHost" . }}
{{- $t := include "zabbix.templates.values" . | fromJson }}
{{- if and $h (hasKey $t.link $h) }}{{ get $t.link $h | toJson }}{{ else }}[]{{ end }}
{{- end }}

{{/* "true" when something asks the template import Job for work (built-ins, import or link),
     whether or not there is an API for it. */}}
{{- define "zabbix.templates.wanted" -}}
{{- $t := include "zabbix.templates.values" . | fromJson }}
{{- if or $t.builtin (gt (len $t.import) 0) (gt (len $t.link) 0) }}true{{ end }}
{{- end }}

{{/* "true" when the template import Job is rendered: work for it, and an API. */}}
{{- define "zabbix.templates.job" -}}
{{- if and (include "zabbix.templates.wanted" .) (include "zabbix.templates.apiMode" .) }}true{{ end }}
{{- end }}

{{/* The pod the template-sync container runs in (templates.folder.enabled): "server" (full
     mode) or "proxy" (remote mode with the central API); empty when off. */}}
{{- define "zabbix.templates.sync" -}}
{{- $t := include "zabbix.templates.values" . | fromJson }}
{{- if eq (toString $t.folder.enabled) "true" }}
{{- $mode := include "zabbix.templates.apiMode" . }}
{{- if eq $mode "local" }}server
{{- else if eq $mode "central" }}proxy
{{- end }}
{{- end }}
{{- end }}

{{/* The file names of the user's templates (templates.import keys), sorted, as JSON. */}}
{{- define "zabbix.templates.userFiles" -}}
{{- $t := include "zabbix.templates.values" . | fromJson }}
{{- keys $t.import | sortAlpha | toJson }}
{{- end }}

{{/* The built-in template files, in import order (the PVC template before the wrapper that
     links it), as JSON; [] when kubernetesMonitoring.templates is off. */}}
{{- define "zabbix.templates.builtinFiles" -}}
{{- $t := include "zabbix.templates.values" . | fromJson }}
{{- if $t.builtin }}{{ list "kubernetes_pvc_usage.yaml" "kubernetes_cluster_extended.yaml" | toJson }}{{ else }}[]{{ end }}
{{- end }}

{{/* The template-sync container's scripts (its own ConfigMap: the server pod's checksum/scripts
     must not change for it). */}}
{{- define "zabbix.templates.syncConfigMapData" -}}
template-sync.sh: |
  {{- .Files.Get "files/template-sync.sh" | nindent 2 }}
zabbix-api.sh: |
  {{- .Files.Get "files/zabbix-api.sh" | nindent 2 }}
{{- end }}

{{/* The folder the template-sync container reads: the volume's mount plus templates.folder.subPath. */}}
{{- define "zabbix.templates.syncDir" -}}
{{- $t := include "zabbix.templates.values" . | fromJson }}
{{- $sub := trimSuffix "/" (toString ($t.folder.subPath | default "")) }}
{{- if $sub }}{{ printf "/var/lib/zabbix-templates/%s" $sub }}{{ else }}/var/lib/zabbix-templates{{ end }}
{{- end }}

{{/* Pod annotation for the pod with the template-sync container (empty without it): the sync
     script is read at start, so a change restarts the pod. Call with $. */}}
{{- define "zabbix.templates.syncAnnotation" -}}
{{- if include "zabbix.templates.sync" . }}
{{- printf "checksum/template-sync: %s" (include "zabbix.templates.syncConfigMapData" . | sha256sum) }}
{{- end }}
{{- end }}

{{/* The template-sync container (templates.folder). Call with (dict "root" $ "claims" <map
     claim name -> mount path>): with a Singleton, the operator mounts the pod's claims into
     every container, so this one gets a read-only mount of each at the same path. */}}
{{- define "zabbix.templates.syncContainer" -}}
{{- $claims := .claims | default dict }}
{{- with .root }}
{{- $t := include "zabbix.templates.values" . | fromJson }}
{{- $central := eq (include "zabbix.templates.apiMode" .) "central" }}
{{- $token := include "zabbix.nodeAgent.apiTokenSecret" . }}
{{- $ca := and $central (include "zabbix.centralApiCaSecret" .) }}
# Imports the templates of templates.folder over the Zabbix API at start (and with
# rescanInterval when they change); it never fails the pod (files/template-sync.sh).
- name: template-sync
  image: {{ include "zabbix.image" (dict "root" . "image" "curl") | quote }}
  imagePullPolicy: {{ .Values.image.pullPolicy }}
  {{- with .Values.securityContext }}
  securityContext:
    {{- toYaml . | nindent 4 }}
  {{- end }}
  command: ["/bin/sh", "/opt/zabbix-template-sync/template-sync.sh"]
  env:
    - name: ZBX_API_URL
      value: {{ include "zabbix.templates.apiUrl" . | quote }}
    - name: ZBX_TEMPLATE_DIR
      value: {{ include "zabbix.templates.syncDir" . | quote }}
    - name: ZBX_RESCAN_INTERVAL
      value: {{ toString ($t.folder.rescanInterval | default 0) | quote }}
    {{- if $token }}
    - name: ZBX_API_TOKEN_FILE
      value: /run/secrets/zabbix-template-sync/token
    {{- else }}
    - name: ZBX_ADMIN_PASSWORD_FILE
      value: /run/secrets/zabbix-template-sync/password
    {{- end }}
    {{- if $ca }}
    - name: ZBX_API_CA_FILE
      value: /run/secrets/zabbix-template-sync-ca/ca.crt
    {{- end }}
  {{- with $t.folder.resources }}
  resources:
    {{- toYaml . | nindent 4 }}
  {{- end }}
  volumeMounts:
    - name: template-sync-scripts
      mountPath: /opt/zabbix-template-sync
      readOnly: true
    - name: template-folder
      mountPath: /var/lib/zabbix-templates
      readOnly: true
    - name: template-sync-credentials
      mountPath: /run/secrets/zabbix-template-sync
      readOnly: true
    {{- if $ca }}
    - name: template-sync-ca
      mountPath: /run/secrets/zabbix-template-sync-ca
      readOnly: true
    {{- end }}
    - name: tmp-template-sync
      mountPath: /tmp
    {{- if eq (include "zabbix.kind" .) "Singleton" }}
    {{- range $name, $path := $claims }}
    # The operator mounts this claim into every container: read-only here.
    - name: {{ $name }}
      mountPath: {{ $path }}
      readOnly: true
    {{- end }}
    {{- end }}
{{- end }}
{{- end }}

{{/* The template-sync container's volumes. Call with $. */}}
{{- define "zabbix.templates.syncVolumes" -}}
{{- $t := include "zabbix.templates.values" . | fromJson }}
{{- $central := eq (include "zabbix.templates.apiMode" .) "central" }}
{{- $token := include "zabbix.nodeAgent.apiTokenSecret" . }}
{{- $ca := and $central (include "zabbix.centralApiCaSecret" .) }}
- name: template-sync-scripts
  configMap:
    name: {{ include "zabbix.fullname" . }}-template-sync
    defaultMode: 0555
# templates.folder.volume, as given.
- name: template-folder
  {{- toYaml $t.folder.volume | nindent 2 }}
- name: template-sync-credentials
  secret:
    {{- if $token }}
    secretName: {{ $token }}
    defaultMode: 0440
    items:
      - key: {{ .Values.nodeAgent.autoregistration.apiTokenSecret.key }}
        path: token
    {{- else }}
    secretName: {{ include "zabbix.adminSecret" . }}
    defaultMode: 0440
    items:
      - key: {{ .Values.admin.passwordKey }}
        path: password
    {{- end }}
{{- if $ca }}
- name: template-sync-ca
  secret:
    secretName: {{ $ca }}
    defaultMode: 0444
    items:
      - key: {{ .Values.nodeAgent.autoregistration.caSecret.key }}
        path: ca.crt
{{- end }}
# In memory: requests with the password or token, and the template files' requests.
- name: tmp-template-sync
  emptyDir:
    medium: Memory
    sizeLimit: 16Mi
{{- end }}

{{/* Fails on templates values that would render a broken import. Renders nothing. */}}
{{- define "zabbix.validateTemplates" -}}
{{- $t := include "zabbix.templates.values" . | fromJson }}
{{- $mode := include "zabbix.templates.apiMode" . }}
{{- if and $t.builtin (not .Values.kubernetesMonitoring.nodeProxy) }}
{{- fail "kubernetesMonitoring.templates.enabled imports \"Kubernetes PVC usage by HTTP\", which reads each kubelet's /stats/summary through the API server: it needs kubernetesMonitoring.nodeProxy=true (get nodes/proxy). Turn nodeProxy on, or the built-in templates off" }}
{{- end }}
{{- if and $t.builtin .Values.proxy.enabled .Values.proxy.register.enabled (ne (toString .Values.proxy.register.template) "Kubernetes Cluster by HTTP") }}
{{- fail (printf "proxy.register.template is %q, but with kubernetesMonitoring.templates.enabled the register Job links \"Kubernetes Cluster by HTTP (extended)\" to the cluster's host (it links \"Kubernetes Cluster by HTTP\" and the PVC usage template). Remove proxy.register.template and link other templates to the host with templates.link (templates.link.k8s-%s: the register Job links them once it has created the host), or turn kubernetesMonitoring.templates off" (toString .Values.proxy.register.template) (toString .Values.clusterName)) }}
{{- end }}
{{- /* The wrapper in templates.link of the cluster's host, linked by the register Job, with the
       built-ins off: that Job links "Kubernetes Cluster by HTTP" to the host itself (or moves
       the host back to it from the wrapper), and Zabbix then refuses the wrapper, which links
       it, on every run ("would be linked twice"). */}}
{{- $regLinks := include "zabbix.templates.registerLinks" . | fromJsonArray }}
{{- if and (not $t.builtin) (or (has "Kubernetes Cluster by HTTP (extended)" $regLinks) (has "Kubernetes Cluster by HTTP extended" $regLinks)) }}
{{- fail (printf "templates.link.%s links the chart's \"Kubernetes Cluster by HTTP (extended)\" to the cluster's host, but kubernetesMonitoring.templates.enabled is false: the proxy register Job then links \"Kubernetes Cluster by HTTP\" (which the wrapper links) to the host itself, and Zabbix refuses the wrapper next to it (\"would be linked twice\") on every run. Set kubernetesMonitoring.templates.enabled: true instead (it imports the wrapper and links it in place of \"Kubernetes Cluster by HTTP\"), and remove the wrapper from templates.link.%s" (include "zabbix.templates.registerHost" .) (include "zabbix.templates.registerHost" .)) }}
{{- end }}
{{- range $name, $content := $t.import }}
{{- if not (regexMatch "^[A-Za-z0-9][A-Za-z0-9._-]{0,199}$" $name) }}{{ fail (printf "templates.import: %q is not a usable file name: letters, digits, \".\", \"_\" and \"-\" (e.g. my_app.yaml; .xml or .json for those formats)" $name) }}{{ end }}
{{- if not (kindIs "string" $content) }}{{ fail (printf "templates.import.%s must be the template file's content as a string (e.g. helmfile readFile, or helm --set-file)" $name) }}{{ end }}
{{- if not (trim $content) }}{{ fail (printf "templates.import.%s is empty" $name) }}{{ end }}
{{- end }}
{{- range $host, $list := $t.link }}
{{- if not (kindIs "slice" $list) }}{{ fail (printf "templates.link.%s must be a list of template names" $host) }}{{ end }}
{{- if not $list }}{{ fail (printf "templates.link.%s is empty: give it the template names to link, or remove it" $host) }}{{ end }}
{{- range $list }}{{ if or (not (kindIs "string" .)) (not .) }}{{ fail (printf "templates.link.%s must contain template names (non-empty strings)" $host) }}{{ end }}{{ end }}
{{- end }}
{{- $job := $t.job }}
{{- if not (regexMatch "^[0-9]{1,5}$" (toString (get $job "timeoutSeconds"))) }}{{ fail "templates.job.timeoutSeconds must be a whole number of seconds" }}{{ end }}
{{- if not (regexMatch "^[0-3]$" (toString (get $job "backoffLimit"))) }}{{ fail (printf "templates.job.backoffLimit must be a whole number from 0 to 3 (got %v): each retry of the Job signs in as Admin once (without an API token), and after 5 failed logins in a row Zabbix blocks Admin's logins for a while" (get $job "backoffLimit")) }}{{ end }}
{{- $tokenSecret := include "zabbix.nodeAgent.apiTokenSecret" . }}
{{- $adminOk := or $tokenSecret .Values.admin.setPassword .Values.admin.existingSecret }}
{{- if include "zabbix.templates.wanted" . }}
{{- if and (eq $mode "local") (not $adminOk) }}
{{- fail "the template import Job (kubernetesMonitoring.templates, templates.import, templates.link) needs credentials for the Zabbix API: set nodeAgent.autoregistration.apiTokenSecret (an API token of a Super admin, recommended), or let it sign in as Admin with the admin Secret (admin.setPassword or admin.existingSecret)" }}
{{- end }}
{{- end }}
{{- $f := $t.folder }}
{{- if eq (toString $f.enabled) "true" }}
{{- $v := $f.volume }}
{{- if not (and (kindIs "map" $v) $v) }}{{ fail "templates.folder.enabled needs templates.folder.volume: the folder's volume source, e.g. { configMap: { name: zabbix-templates } } or { persistentVolumeClaim: { claimName: zabbix-templates, readOnly: true } }" }}{{ end }}
{{- if hasKey $v "name" }}{{ fail "templates.folder.volume is the volume source only (e.g. { configMap: { name: x } }), without a name: the chart names the volume" }}{{ end }}
{{- if ne (len $v) 1 }}{{ fail (printf "templates.folder.volume must have exactly one volume source (configMap, persistentVolumeClaim, projected, ...), got %s" (keys $v | sortAlpha | join ", ")) }}{{ end }}
{{- $allowed := include "zabbix.restrictedVolumeTypes" . | fromJsonArray }}
{{- range $k, $_ := $v }}{{ if not (has $k $allowed) }}{{ fail (printf "templates.folder.volume: %s is not allowed: the pod runs under the \"restricted\" Pod Security Standard, which allows only %s volumes. Put the templates in a ConfigMap, or on a claim (persistentVolumeClaim; e.g. a local or hostPath PersistentVolume made by an administrator)" $k (join ", " $allowed)) }}{{ end }}{{ end }}
{{- $sub := toString ($f.subPath | default "") }}
{{- if and $sub (or (hasPrefix "/" $sub) (regexMatch "(^|/)\\.\\.(/|$)" $sub) (not (regexMatch "^[A-Za-z0-9._/-]+$" $sub))) }}{{ fail (printf "templates.folder.subPath must be a relative path inside the volume (letters, digits, \".\", \"_\", \"-\", \"/\"; no \"..\"), got %q" $sub) }}{{ end }}
{{- if not (regexMatch "^[0-9]{1,6}$" (toString ($f.rescanInterval | default 0))) }}{{ fail (printf "templates.folder.rescanInterval must be a whole number of seconds (0 = only when the pod starts), got %v" $f.rescanInterval) }}{{ end }}
{{- if not $mode }}
{{- if .Values.server.enabled }}
{{- fail "templates.folder.enabled imports through this release's web frontend (its API), which web.enabled=false leaves out: turn templates.folder off and import the templates elsewhere" }}
{{- else }}
{{- fail "templates.folder.enabled needs a Zabbix API: in remote mode the central server's, nodeAgent.autoregistration.apiUrl and apiTokenSecret (with proxy.enabled; the template-sync container runs in the proxy pod). Without them, import the templates on the central server yourself" }}
{{- end }}
{{- end }}
{{- /* In the proxy pod, the container needs an egress rule to the central API: without
       apiEgress that is the API's port to any address, which would undo the peers that keep the
       {$KUBE.API.TOKEN} token from reaching anything else. */}}
{{- $km := .Values.kubernetesMonitoring }}
{{- $peers := and (eq $mode "central") .Values.networkPolicy.enabled $km.enabled (or $km.apiServerPeers $km.stateMetricsPeers $km.nodeExporterPeers) }}
{{- /* A rule of apiEgress without "to" allows its ports to any address too. */}}
{{- if and $peers .Values.nodeAgent.autoregistration.apiEgress }}
{{- range $i, $r := .Values.nodeAgent.autoregistration.apiEgress }}
{{- if not (and (kindIs "map" $r) (get $r "to")) }}
{{- fail (printf "nodeAgent.autoregistration.apiEgress[%d] has no \"to\": with templates.folder.enabled it is the template-sync container's rule in the proxy pod, and a rule without \"to\" allows its ports to any address, which undoes kubernetesMonitoring.apiServerPeers, stateMetricsPeers and nodeExporterPeers (they keep the {$KUBE.API.TOKEN} token from reaching anything else). Give every rule the central API's address, e.g. {to: [{ipBlock: {cidr: 192.0.2.10/32}}], ports: [{port: %s, protocol: TCP}]}" $i (include "zabbix.centralApiPort" $)) }}
{{- end }}
{{- end }}
{{- end }}
{{- if and $peers (not .Values.nodeAgent.autoregistration.apiEgress) }}
{{- fail (printf "templates.folder.enabled runs the template-sync container in the proxy pod, whose NetworkPolicy must then let it reach the central server's API: without nodeAgent.autoregistration.apiEgress that rule allows port %s to any address, which undoes kubernetesMonitoring.apiServerPeers, stateMetricsPeers and nodeExporterPeers (they keep the {$KUBE.API.TOKEN} token from reaching anything else). Set nodeAgent.autoregistration.apiEgress to the central API's address, e.g. [{to: [{ipBlock: {cidr: 192.0.2.10/32}}], ports: [{port: %s, protocol: TCP}]}]" (include "zabbix.centralApiPort" .) (include "zabbix.centralApiPort" .)) }}
{{- end }}
{{- if and (eq $mode "local") (not $adminOk) }}
{{- fail "templates.folder.enabled needs credentials for the Zabbix API: set nodeAgent.autoregistration.apiTokenSecret (an API token of a Super admin, recommended), or let it sign in as Admin with the admin Secret (admin.setPassword or admin.existingSecret)" }}
{{- end }}
{{- end }}
{{- end }}

{{/* The volume types the "restricted" Pod Security Standard allows, as a JSON list: the pods must
     stay within it (templates.folder.volume, web.extraVolumes). */}}
{{- define "zabbix.restrictedVolumeTypes" -}}
{{- list "configMap" "secret" "persistentVolumeClaim" "projected" "emptyDir" "downwardAPI" "csi" "ephemeral" | toJson }}
{{- end }}

{{/* "true" when lookup can see the release's namespace in the cluster, else empty (helm
     template, --dry-run=client, a GitOps tool that renders without cluster access, or a
     namespace that helm install --create-namespace has yet to create). Looks for the
     kube-root-ca.crt ConfigMap, which Kubernetes puts in every namespace, so it needs no more
     access than the chart's own objects. Call with $. */}}
{{- define "zabbix.clusterVisible" -}}
{{- if (include "zabbix.lookup" (dict "root" $ "apiVersion" "v1" "kind" "ConfigMap" "ns" .Release.Namespace "name" "kube-root-ca.crt") | fromJson) }}true{{ end }}
{{- end }}

{{/* "true" when the web frontend takes its SAML certificates from Secrets (web.saml.enabled),
     else empty. web.saml may be missing (values of an earlier chart version, --reuse-values).
     Call with $. */}}
{{- define "zabbix.web.samlOn" -}}
{{- $saml := .Values.web.saml }}
{{- if and .Values.web.enabled (kindIs "map" $saml) (eq (toString (get $saml "enabled")) "true") }}true{{ end }}
{{- end }}

{{/* The keys web.saml reads from its Secrets, as JSON {idp, spKey, spCert}: idpCertSecret.key,
     spSecret.keyKey and spSecret.certKey, each with values.yaml's default (idp.crt, sp.key,
     sp.crt) when it is missing, null or empty (values of an earlier chart version,
     --reuse-values). Call with $. */}}
{{- define "zabbix.web.samlKeys" -}}
{{- $saml := .Values.web.saml | default dict }}
{{- $keys := dict }}
{{- range $f := list (list "idp" "idpCertSecret" "key" "idp.crt") (list "spKey" "spSecret" "keyKey" "sp.key") (list "spCert" "spSecret" "certKey" "sp.crt") }}
{{- $m := get $saml (index $f 1) }}
{{- $v := "" }}
{{- if kindIs "map" $m }}{{ $v = get $m (index $f 2) }}{{ end }}
{{- if or (kindIs "invalid" $v) (eq (toString $v) "") }}{{ $v = index $f 3 }}{{ end }}
{{- $_ := set $keys (index $f 0) (toString $v) }}
{{- end }}
{{- toJson $keys }}
{{- end }}

{{/* The files of web.saml's certificate volume, as a JSON list of {secret, key, path}: idp.crt,
     and sp.key and sp.crt with web.saml.spSecret. Call with $. */}}
{{- define "zabbix.web.samlFiles" -}}
{{- $saml := .Values.web.saml }}
{{- $keys := include "zabbix.web.samlKeys" . | fromJson }}
{{- $files := list (dict "secret" (toString $saml.idpCertSecret.name) "key" $keys.idp "path" "idp.crt") }}
{{- $sp := $saml.spSecret | default dict }}
{{- if $sp.name }}
{{- $files = append $files (dict "secret" (toString $sp.name) "key" $keys.spKey "path" "sp.key") }}
{{- $files = append $files (dict "secret" (toString $sp.name) "key" $keys.spCert "path" "sp.crt") }}
{{- end }}
{{- toJson $files }}
{{- end }}

{{/* Checksum of the files web.saml mounts (for the web pod template: the frontend reads them
     at each login, but a new pod makes the change certain and visible), from the Secrets as
     lookup finds them: only the hash, never the data. Empty when lookup can't see the cluster
     (zabbix.clusterVisible). Fails when it can and a Secret or key is missing, as the pod
     would not start. Call with $. */}}
{{- define "zabbix.web.samlChecksum" -}}
{{- $visible := include "zabbix.clusterVisible" . }}
{{- $data := dict }}
{{- $complete := true }}
{{- range $f := include "zabbix.web.samlFiles" . | fromJsonArray }}
{{- $s := include "zabbix.lookup" (dict "root" $ "apiVersion" "v1" "kind" "Secret" "ns" $.Release.Namespace "name" $f.secret) | fromJson }}
{{- if not $s }}
{{- if $visible }}{{ fail (printf "web.saml: the Secret %q (for %s) is not in the namespace %q: create it first (README: SAML)" $f.secret $f.path $.Release.Namespace) }}{{ end }}
{{- $complete = false }}
{{- else if not (hasKey ($s.data | default dict) $f.key) }}
{{- fail (printf "web.saml: the Secret %q has no key %q (for %s); its keys: %s" $f.secret $f.key $f.path (keys ($s.data | default dict) | sortAlpha | join ", " | default "none")) }}
{{- else }}
{{- $_ := set $data $f.path (get $s.data $f.key) }}
{{- end }}
{{- end }}
{{- if $complete }}{{ toJson $data | sha256sum }}{{ end }}
{{- end }}

{{/* Fails on web.saml, web.extraVolumes and web.extraVolumeMounts values that would render a
     broken web pod or one outside the "restricted" Pod Security Standard. Renders nothing. */}}
{{- define "zabbix.validateWeb" -}}
{{- $w := .Values.web }}
{{- $saml := $w.saml }}
{{- if not (or (kindIs "invalid" $saml) (kindIs "map" $saml)) }}{{ fail "web.saml must be a map (see values.yaml), not a single value; to turn it off set web.saml.enabled=false" }}{{ end }}
{{- $samlOn := and (kindIs "map" $saml) (eq (toString (get $saml "enabled")) "true") }}
{{- if $samlOn }}
{{- if not $w.enabled }}{{ fail "web.saml.enabled configures the web frontend, which web.enabled=false leaves out: turn web.saml off" }}{{ end }}
{{- $nameRe := "^[a-z0-9]([-a-z0-9.]{0,251}[a-z0-9])?$" }}
{{- $keyRe := "^[-._a-zA-Z0-9]{1,253}$" }}
{{- $idp := index $saml "idpCertSecret" }}
{{- if not (kindIs "map" $idp) }}{{ fail "web.saml.idpCertSecret must be a map: { name: <Secret>, key: idp.crt }" }}{{ end }}
{{- $name := toString (get $idp "name" | default "") }}
{{- if not $name }}{{ fail "web.saml.enabled needs web.saml.idpCertSecret.name: the Secret with the IdP's certificate (PEM), e.g. kubectl create secret generic zabbix-saml --from-file=idp.crt=idp.pem" }}{{ end }}
{{- if not (regexMatch $nameRe $name) }}{{ fail (printf "web.saml.idpCertSecret.name must be a Secret name (lowercase letters, digits, \"-\", \".\"), got %q" $name) }}{{ end }}
{{- $keys := include "zabbix.web.samlKeys" . | fromJson }}
{{- $key := $keys.idp }}
{{- if not (regexMatch $keyRe $key) }}{{ fail (printf "web.saml.idpCertSecret.key must be a key of the Secret (letters, digits, \"-\", \"_\", \".\"), got %q" $key) }}{{ end }}
{{- $sp := index $saml "spSecret" }}
{{- if not (or (kindIs "invalid" $sp) (kindIs "map" $sp)) }}{{ fail "web.saml.spSecret must be a map: { name: <Secret>, keyKey: sp.key, certKey: sp.crt } (name \"\" = none)" }}{{ end }}
{{- $spName := toString (get ($sp | default dict) "name" | default "") }}
{{- if $spName }}
{{- if not (regexMatch $nameRe $spName) }}{{ fail (printf "web.saml.spSecret.name must be a Secret name (lowercase letters, digits, \"-\", \".\"), got %q" $spName) }}{{ end }}
{{- range $k, $v := dict "keyKey" $keys.spKey "certKey" $keys.spCert }}
{{- if not (regexMatch $keyRe $v) }}{{ fail (printf "web.saml.spSecret.%s must be a key of the Secret (letters, digits, \"-\", \"_\", \".\"), got %q" $k $v) }}{{ end }}
{{- end }}
{{- if eq $keys.spKey $keys.spCert }}{{ fail "web.saml.spSecret.keyKey and certKey must be different keys: the SP's private key and its certificate" }}{{ end }}
{{- end }}
{{- $settings := index $saml "settings" }}
{{- if not (or (kindIs "invalid" $settings) (kindIs "map" $settings)) }}{{ fail (printf "web.saml.settings must be a map of the SAML library's settings (see values.yaml), e.g. { baseurl: \"https://zabbix.example.com\" }, got %s" (kindOf $settings)) }}{{ end }}
{{- $samlEnv := list "ZBX_CERT_STORAGE" "ZBX_SSO_SETTINGS" "ZBX_SSO_IDP_CERT" "ZBX_SSO_IDP_CERTFILE" "ZBX_SSO_SP_KEY" "ZBX_SSO_SP_KEYFILE" "ZBX_SSO_SP_CERT" "ZBX_SSO_SP_CERTFILE" }}
{{- range $e := $w.extraEnv | default list }}
{{- if and (kindIs "map" $e) (has (toString $e.name) $samlEnv) }}{{ fail (printf "web.extraEnv must not set %s with web.saml.enabled: the chart sets %s from web.saml" $e.name (join ", " $samlEnv)) }}{{ end }}
{{- end }}
{{- end }}
{{- /* The web pod's own volumes and the web container's own mounts (whether rendered or not). */}}
{{- $ownVolumes := list "zabbix-db" "tmp-db" "db-source" "scripts" "hooks" "db-ca" "db-client" "etc-nginx" "etc-php" "etc-zabbix" "tmp-web" "php-session" "ssl-ca-internal" "tmp-admin-password" "admin" "saml-certs" }}
{{- $ownPaths := list "/run/zabbix-db" "/run/secrets/zabbix-db-ca" "/run/secrets/zabbix-db-client" "/etc/nginx" "/etc/php85" "/etc/zabbix" "/tmp" "/var/lib/php/session" "/var/lib/zabbix/ssl/ssl_ca_internal" "/etc/zabbix/web/certs" }}
{{- $allowed := include "zabbix.restrictedVolumeTypes" . | fromJsonArray }}
{{- $vols := $w.extraVolumes }}
{{- if not (or (kindIs "invalid" $vols) (kindIs "slice" $vols)) }}{{ fail "web.extraVolumes must be a list of volumes, e.g. [{ name: branding, configMap: { name: zabbix-branding } }]" }}{{ end }}
{{- $names := list }}
{{- range $i, $v := $vols | default list }}
{{- if not (kindIs "map" $v) }}{{ fail (printf "web.extraVolumes[%d] must be a volume: a name and one volume source, e.g. { name: branding, configMap: { name: zabbix-branding } }" $i) }}{{ end }}
{{- $n := toString (get $v "name" | default "") }}
{{- if not (regexMatch "^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$" $n) }}{{ fail (printf "web.extraVolumes[%d].name must be a volume name (lowercase letters, digits, \"-\"; at most 63), got %q" $i $n) }}{{ end }}
{{- if has $n $ownVolumes }}{{ fail (printf "web.extraVolumes[%d].name %q is taken: the web pod's own volumes are %s" $i $n (join ", " $ownVolumes)) }}{{ end }}
{{- if has $n $names }}{{ fail (printf "web.extraVolumes: the name %q is used twice" $n) }}{{ end }}
{{- $names = append $names $n }}
{{- $src := omit $v "name" }}
{{- if ne (len $src) 1 }}{{ fail (printf "web.extraVolumes[%d] (%s) must have exactly one volume source (configMap, secret, persistentVolumeClaim, ...), got %s" $i $n (keys $src | sortAlpha | join ", " | default "none")) }}{{ end }}
{{- range $k, $_ := $src }}{{ if not (has $k $allowed) }}{{ fail (printf "web.extraVolumes[%d] (%s): %s is not allowed: the web pod runs under the \"restricted\" Pod Security Standard, which allows only %s volumes" $i $n $k (join ", " $allowed)) }}{{ end }}{{ end }}
{{- end }}
{{- $mounts := $w.extraVolumeMounts }}
{{- if not (or (kindIs "invalid" $mounts) (kindIs "slice" $mounts)) }}{{ fail "web.extraVolumeMounts must be a list of volume mounts, e.g. [{ name: branding, mountPath: /usr/share/zabbix/local/conf, readOnly: true }]" }}{{ end }}
{{- $mountPaths := list }}
{{- range $i, $m := $mounts | default list }}
{{- if not (kindIs "map" $m) }}{{ fail (printf "web.extraVolumeMounts[%d] must be a volume mount, e.g. { name: branding, mountPath: /usr/share/zabbix/local/conf, readOnly: true }" $i) }}{{ end }}
{{- $n := toString (get $m "name" | default "") }}
{{- if not (has $n $names) }}{{ fail (printf "web.extraVolumeMounts[%d]: there is no volume %q in web.extraVolumes (it mounts only those)" $i $n) }}{{ end }}
{{- $p := toString (get $m "mountPath" | default "") }}
{{- if not (hasPrefix "/" $p) }}{{ fail (printf "web.extraVolumeMounts[%d].mountPath must be an absolute path, got %q" $i $p) }}{{ end }}
{{- $p = clean $p }}
{{- /* Not one of the chart's own mount paths, nor a directory above one (/, /etc, /etc/zabbix/web,
       ...): mounted there, the volume would hide what the chart's mount provides (e.g.
       /etc/zabbix/web hides zabbix.conf.php in etc-zabbix). Below one is fine (a nested mount),
       except inside web.saml's read-only volume. */}}
{{- range $o := $ownPaths }}
{{- if or (eq $p "/") (eq $p $o) (hasPrefix (printf "%s/" $p) $o) }}{{ fail (printf "web.extraVolumeMounts[%d].mountPath %s is taken: it is or contains %s; the web container's own mounts are %s" $i $p $o (join ", " $ownPaths)) }}{{ end }}
{{- end }}
{{- if has $p $mountPaths }}{{ fail (printf "web.extraVolumeMounts: the mountPath %s is used twice" $p) }}{{ end }}
{{- $mountPaths = append $mountPaths $p }}
{{- if and $samlOn (hasPrefix "/etc/zabbix/web/certs/" $p) }}{{ fail (printf "web.extraVolumeMounts[%d].mountPath %s is inside web.saml's read-only certificate volume (/etc/zabbix/web/certs)" $i $p) }}{{ end }}
{{- end }}
{{- end }}
