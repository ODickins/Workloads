{{/*
raw.entries: the resources value as a list of {where, value}, where names the entry in error
messages. A map is read in key order; null entries (keys removed by a later values file) are
skipped. Returned as JSON (include returns a string).
*/}}
{{- define "raw.entries" -}}
{{- $out := list -}}
{{- $res := .Values.resources -}}
{{- if kindIs "map" $res -}}
{{- range $key := keys $res | sortAlpha -}}
{{- $v := index $res $key -}}
{{- if not (kindIs "invalid" $v) -}}
{{- $out = append $out (dict "where" (printf "resources.%s" $key) "value" $v) -}}
{{- end -}}
{{- end -}}
{{- else if kindIs "slice" $res -}}
{{- range $i, $v := $res -}}
{{- $out = append $out (dict "where" (printf "resources[%d]" $i) "value" $v) -}}
{{- end -}}
{{- else if not (kindIs "invalid" $res) -}}
{{- fail "resources must be a list or a map" -}}
{{- end -}}
{{- toJson $out -}}
{{- end -}}

{{/*
raw.object: checks one object (dict "where" .. "obj" .. "root" $) and prints it as a YAML
document with commonLabels and commonAnnotations added (the object's own values win).
*/}}
{{- define "raw.object" -}}
{{- $where := .where -}}
{{- $obj := deepCopy .obj -}}
{{- $root := .root -}}
{{- if not (and (kindIs "string" $obj.apiVersion) $obj.apiVersion) -}}
{{- fail (printf "%s: apiVersion must be a non-empty string" $where) -}}
{{- end -}}
{{- if not (and (kindIs "string" $obj.kind) $obj.kind) -}}
{{- fail (printf "%s: kind must be a non-empty string" $where) -}}
{{- end -}}
{{- if not (kindIs "map" $obj.metadata) -}}
{{- fail (printf "%s (%s): metadata must be a map" $where $obj.kind) -}}
{{- end -}}
{{- if not (and (kindIs "string" $obj.metadata.name) $obj.metadata.name) -}}
{{- fail (printf "%s (%s): metadata.name must be a non-empty string (quote names YAML reads as other types, such as no or 123; generateName is not supported, Helm cannot track it)" $where $obj.kind) -}}
{{- end -}}
{{- range $field, $common := dict "labels" $root.Values.commonLabels "annotations" $root.Values.commonAnnotations -}}
{{- if $common -}}
{{- $own := get $obj.metadata $field -}}
{{- if and $own (not (kindIs "map" $own)) -}}
{{- fail (printf "%s (%s %s): metadata.%s must be a map" $where $obj.kind $obj.metadata.name $field) -}}
{{- end -}}
{{- $_ := set $obj.metadata $field (merge (deepCopy ($own | default dict)) $common) -}}
{{- end -}}
{{- end }}
---
{{ toYaml $obj }}
{{- end -}}
