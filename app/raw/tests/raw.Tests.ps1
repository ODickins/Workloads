#Requires -Version 7.2
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }
<#
.SYNOPSIS
    Rendering tests for the raw chart (Pester 5+).

.DESCRIPTION
    The chart has no software of its own, so the tests render it with helm and check the
    manifests: objects and template strings from .Values.resources (list and map forms),
    commonLabels / commonAnnotations, and the errors for entries that are not valid objects.
    Values files are written as JSON, which YAML reads as it is.

    Needs: helm, Pester 5+ (Install-Module Pester -MinimumVersion 5.5.0 -Scope CurrentUser).

.EXAMPLE
    Invoke-Pester ./app/raw/tests -Output Detailed
#>

BeforeAll {
    $script:Chart = (Resolve-Path "$PSScriptRoot/../chart").Path
    $script:Work  = Join-Path ([IO.Path]::GetTempPath()) ('rawt-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Path $Work | Out-Null

    # Renders the chart with the given values (hashtables, one values file each, in order) and
    # returns the exit code, the output and the documents (each without its "# Source" line).
    function Invoke-Render {
        param([object[]]$Values = @(), [string[]]$ExtraArgs = @(), [string]$Command = 'template')
        $files = for ($i = 0; $i -lt $Values.Count; $i++) {
            $path = Join-Path $Work "values-$([guid]::NewGuid().ToString('N')).json"
            $Values[$i] | ConvertTo-Json -Depth 30 | Set-Content -Path $path -Encoding utf8NoBOM
            '-f'; $path
        }
        $out = & helm $Command rel $Chart --namespace ns @files @ExtraArgs 2>&1 | Out-String
        $code = $LASTEXITCODE
        $docs = @($out -split '(?m)^---\s*$' |
            ForEach-Object { ($_ -replace '(?m)^# Source:.*$', '').Trim() } |
            Where-Object { $_ })
        [pscustomobject]@{ Code = $code; Out = $out; Docs = $docs }
    }

    # The rendered document for the object of the given kind and name.
    function Get-Doc($Render, [string]$Kind, [string]$Name) {
        ,@($Render.Docs | Where-Object { $_ -match "(?m)^kind: $Kind$" -and $_ -match "(?m)^  name: $Name$" })
    }

    function New-ConfigMap([string]$Name, [hashtable]$Metadata = @{}, [hashtable]$Data = @{ key = 'value' }) {
        $meta = @{ name = $Name } + $Metadata
        [ordered]@{ apiVersion = 'v1'; kind = 'ConfigMap'; metadata = $meta; data = $Data }
    }
}

AfterAll {
    if ($Work -and (Test-Path $Work)) { Remove-Item -Recurse -Force $Work }
}

Describe 'raw chart' {
    Context 'Chart' {
        It 'passes helm lint, also with resources' {
            & helm lint $Chart 2>&1 | Out-String | Should -Match '0 chart\(s\) failed'
            $LASTEXITCODE | Should -Be 0
            $path = Join-Path $Work 'lint.json'
            @{ resources = @(New-ConfigMap 'linted') } | ConvertTo-Json -Depth 10 | Set-Content $path
            & helm lint $Chart --strict -f $path 2>&1 | Out-Null
            $LASTEXITCODE | Should -Be 0
        }

        It 'renders nothing by default' {
            $r = Invoke-Render
            $r.Code | Should -Be 0
            $r.Docs.Count | Should -Be 0
        }

        It 'renders nothing for an empty list or map' {
            (Invoke-Render @(@{ resources = @() })).Docs.Count | Should -Be 0
            (Invoke-Render @(@{ resources = @{} })).Docs.Count | Should -Be 0
        }

        It 'counts the entries in NOTES' {
            $r = Invoke-Render @(@{ resources = @((New-ConfigMap 'a'), (New-ConfigMap 'b')) }) -Command 'install' -ExtraArgs '--dry-run=client'
            $r.Code | Should -Be 0
            $r.Out | Should -Match 'rel manages 2 resource entries'
            $r.Out | Should -Match 'helm get manifest rel -n ns'
        }
    }

    Context 'Objects' {
        It 'installs objects as written' {
            $deploy = [ordered]@{
                apiVersion = 'apps/v1'; kind = 'Deployment'
                metadata   = @{ name = 'web'; namespace = 'other' }
                spec       = @{ replicas = 2; template = @{ spec = @{ containers = @(@{ name = 'c'; image = 'nginx:1'; args = @('--port', '8080') }) } } }
            }
            $r = Invoke-Render @(@{ resources = @((New-ConfigMap 'settings' -Data @{ LOG = 'info'; multi = "a`nb`n" }), $deploy) })
            $r.Code | Should -Be 0
            $r.Docs.Count | Should -Be 2
            $cm = Get-Doc $r 'ConfigMap' 'settings'
            $cm.Count | Should -Be 1
            $cm[0] | Should -Match '(?m)^  LOG: info$'
            $cm[0] | Should -Match '(?m)^  multi: \|\n    a\n    b$'
            $cm[0] | Should -Not -Match 'namespace:'
            $cm[0] | Should -Not -Match 'labels:|annotations:'
            $d = Get-Doc $r 'Deployment' 'web'
            $d[0] | Should -Match '(?m)^  namespace: other$'
            $d[0] | Should -Match '(?m)^  replicas: 2$'
            $d[0] | Should -Match '(?m)^\s+- --port\n\s+- "8080"$'
        }

        It 'keeps large and fractional numbers exact' {
            $cm = New-ConfigMap 'nums'
            $cm.spec = @{ big = 12345678901; million = 1000000; half = 0.5 }
            $r = Invoke-Render @(@{ resources = @($cm) })
            $r.Code | Should -Be 0
            $r.Docs[0] | Should -Match '(?m)^  big: 12345678901$'
            $r.Docs[0] | Should -Match '(?m)^  million: 1000000$'
            $r.Docs[0] | Should -Match '(?m)^  half: 0.5$'
        }

        It 'reads a map in key order and drops entries set to null by a later values file' {
            $base = @{ resources = [ordered]@{ zeta = (New-ConfigMap 'z'); alpha = (New-ConfigMap 'a'); mid = (New-ConfigMap 'm') } }
            $r = Invoke-Render @($base)
            $r.Code | Should -Be 0
            ($r.Docs | ForEach-Object { if ($_ -match '(?m)^  name: (\w+)$') { $Matches[1] } }) -join ',' | Should -Be 'a,m,z'
            $r.Out | Should -Not -Match 'warning'

            $r = Invoke-Render @($base, @{ resources = @{ mid = $null; extra = (New-ConfigMap 'x') } })
            $r.Code | Should -Be 0
            ($r.Docs | ForEach-Object { if ($_ -match '(?m)^  name: (\w+)$') { $Matches[1] } }) -join ',' | Should -Be 'a,x,z'
        }

        It 'lets a later values file change one field of a map entry' {
            $r = Invoke-Render @(
                @{ resources = @{ settings = (New-ConfigMap 'settings' -Data @{ LOG = 'info'; KEEP = 'yes' }) } },
                @{ resources = @{ settings = @{ data = @{ LOG = 'debug' } } } })
            $r.Code | Should -Be 0
            $r.Docs[0] | Should -Match '(?m)^  LOG: debug$'
            $r.Docs[0] | Should -Match '(?m)^  KEEP: "yes"$'
        }

        It 'replaces a list from a later values file without a warning' {
            $r = Invoke-Render @(@{ resources = @(New-ConfigMap 'first') }, @{ resources = @(New-ConfigMap 'second') })
            $r.Code | Should -Be 0
            $r.Docs.Count | Should -Be 1
            (Get-Doc $r 'ConfigMap' 'second').Count | Should -Be 1
            $r.Out | Should -Not -Match 'warning'
        }
    }

    Context 'Template strings' {
        It 'renders Helm templating and keeps every document' {
            $tpl = @'
# leading comment
apiVersion: v1
kind: Secret
metadata:
  name: {{ .Release.Name }}-token
  namespace: {{ .Release.Namespace }}
stringData:
  token: {{ .Values.token | quote }}
---
# only a comment
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: {{ printf "%s-second" .Release.Name }}
data:
  x: "1"
'@
            $r = Invoke-Render @(@{ token = 'top secret'; resources = @($tpl) })
            $r.Code | Should -Be 0
            $r.Docs.Count | Should -Be 2
            $s = Get-Doc $r 'Secret' 'rel-token'
            $s.Count | Should -Be 1
            $s[0] | Should -Match '(?m)^  token: top secret$'
            $s[0] | Should -Match '(?m)^  namespace: ns$'
            (Get-Doc $r 'ConfigMap' 'rel-second').Count | Should -Be 1
        }

        It 'accepts a leading document separator and a separator with a comment' {
            $tpl = "---`napiVersion: v1`nkind: ConfigMap`nmetadata:`n  name: one`n--- # next`napiVersion: v1`nkind: ConfigMap`nmetadata:`n  name: two`n"
            $r = Invoke-Render @(@{ resources = @($tpl) })
            $r.Code | Should -Be 0
            $r.Docs.Count | Should -Be 2
        }

        It 'splits a string with Windows line endings into every document' {
            $tpl = "apiVersion: v1`r`nkind: ConfigMap`r`nmetadata:`r`n  name: crlf-a`r`n---`r`napiVersion: v1`r`nkind: ConfigMap`r`nmetadata:`r`n  name: crlf-b`r`n"
            $r = Invoke-Render @(@{ resources = @($tpl) })
            $r.Code | Should -Be 0
            $r.Docs.Count | Should -Be 2
            (Get-Doc $r 'ConfigMap' 'crlf-b').Count | Should -Be 1
        }

        It 'keeps a value that contains --- inside a block scalar line' {
            $tpl = "apiVersion: v1`nkind: ConfigMap`nmetadata:`n  name: dashes`ndata:`n  file: |`n    before`n    ---`n    after`n"
            $r = Invoke-Render @(@{ resources = @($tpl) })
            $r.Code | Should -Be 0
            $r.Docs.Count | Should -Be 1
            $r.Docs[0] | Should -Match 'before\n\s+---\n\s+after'
        }
    }

    Context 'Common labels and annotations' {
        It 'adds them to objects and template strings; an object''s own value wins' {
            $tpl = "apiVersion: v1`nkind: ConfigMap`nmetadata:`n  name: from-string`n"
            $r = Invoke-Render @(@{
                commonLabels      = @{ team = 'ops'; app = 'common' }
                commonAnnotations = @{ owner = 'platform' }
                resources         = @((New-ConfigMap 'own' -Metadata @{ labels = @{ app = 'mine' } }), $tpl)
            })
            $r.Code | Should -Be 0
            $own = (Get-Doc $r 'ConfigMap' 'own')[0]
            $own | Should -Match '(?m)^    app: mine$'
            $own | Should -Match '(?m)^    team: ops$'
            $own | Should -Match '(?m)^    owner: platform$'
            $str = (Get-Doc $r 'ConfigMap' 'from-string')[0]
            $str | Should -Match '(?m)^    app: common$'
            $str | Should -Match '(?m)^    owner: platform$'
        }

        It 'does not change the values for the next entry' {
            $r = Invoke-Render @(@{
                commonLabels = @{ team = 'ops' }
                resources    = @((New-ConfigMap 'one' -Metadata @{ labels = @{ only = 'one' } }), (New-ConfigMap 'two'))
            })
            $r.Code | Should -Be 0
            $two = Get-Doc $r 'ConfigMap' 'two'
            $two.Count | Should -Be 1
            $two[0] | Should -Not -Match 'only: one'
        }
    }

    Context 'Errors' {
        It 'rejects <Case>' -ForEach @(
            @{ Case = 'a missing apiVersion'; Entry = @{ kind = 'ConfigMap'; metadata = @{ name = 'x' } }; Message = 'resources\[0\]: apiVersion must be a non-empty string' }
            @{ Case = 'a missing kind'; Entry = @{ apiVersion = 'v1'; metadata = @{ name = 'x' } }; Message = 'resources\[0\]: kind must be a non-empty string' }
            @{ Case = 'missing metadata'; Entry = @{ apiVersion = 'v1'; kind = 'ConfigMap' }; Message = 'resources\[0\] \(ConfigMap\): metadata must be a map' }
            @{ Case = 'a missing name'; Entry = @{ apiVersion = 'v1'; kind = 'ConfigMap'; metadata = @{ generateName = 'x-' } }; Message = 'metadata.name must be a non-empty string' }
            @{ Case = 'a name that is not a string'; Entry = @{ apiVersion = 'v1'; kind = 'ConfigMap'; metadata = @{ name = $false } }; Message = 'metadata.name must be a non-empty string' }
            @{ Case = 'labels that are not a map'; Entry = @{ apiVersion = 'v1'; kind = 'ConfigMap'; metadata = @{ name = 'x'; labels = 'a=b' } }; Message = 'resources\[0\] \(ConfigMap x\): metadata.labels must be a map'; Common = $true }
            @{ Case = 'invalid YAML in a string'; Entry = "apiVersion: v1`nkind: [unclosed`n"; Message = 'resources\[0\]: not valid YAML' }
            @{ Case = 'a bad document in a string, by number'; Entry = "apiVersion: v1`nkind: ConfigMap`nmetadata:`n  name: ok`n---`nfoo: bar`n"; Message = 'resources\[0\] \(document 2\): apiVersion must be a non-empty string' }
        ) {
            $values = @{ resources = @($Entry) }
            if ($Common) { $values.commonLabels = @{ team = 'ops' } }
            $r = Invoke-Render @($values)
            $r.Code | Should -Not -Be 0
            $r.Out | Should -Match $Message
        }

        It 'names a map entry by its key' {
            $r = Invoke-Render @(@{ resources = @{ broken = @{ apiVersion = 'v1'; kind = 'ConfigMap' } } })
            $r.Code | Should -Not -Be 0
            $r.Out | Should -Match 'resources\.broken \(ConfigMap\): metadata must be a map'
        }

        It 'rejects entries that are neither objects nor strings, and resources that is neither a list nor a map (schema)' {
            (Invoke-Render @(@{ resources = @(42) })).Code | Should -Not -Be 0
            (Invoke-Render @(@{ resources = 'x' })).Code | Should -Not -Be 0
            (Invoke-Render @(@{ resources = @{ bad = 42 } })).Code | Should -Not -Be 0
        }

        It 'rejects the same in the template when the schema is skipped' {
            $skip = '--skip-schema-validation'
            $r = Invoke-Render @(@{ resources = @(42) }) -ExtraArgs $skip
            $r.Code | Should -Not -Be 0
            $r.Out | Should -Match 'resources\[0\] must be a Kubernetes object or a template string'
            $r = Invoke-Render @(@{ resources = @{ bad = 42 } }) -ExtraArgs $skip
            $r.Out | Should -Match 'resources\.bad must be a Kubernetes object or a template string'
            $r = Invoke-Render @(@{ resources = 'x' }) -ExtraArgs $skip
            $r.Code | Should -Not -Be 0
            $r.Out | Should -Match 'resources must be a list or a map'
        }

        It 'rejects content on a document separator line instead of dropping it' {
            $r = Invoke-Render @(@{ resources = @('--- {apiVersion: v1, kind: ConfigMap, metadata: {name: flow}}') })
            $r.Code | Should -Not -Be 0
            $r.Out | Should -Match 'resources\[0\]: put nothing but a comment after a --- document separator'
        }

        It 'rejects common labels that are not strings' {
            (Invoke-Render @(@{ commonLabels = @{ n = 1 } })).Code | Should -Not -Be 0
        }

        It 'lets a later values file drop a common label with null' {
            $r = Invoke-Render @(
                @{ commonLabels = @{ keep = 'k'; drop = 'd' }; resources = @(New-ConfigMap 'x') },
                @{ commonLabels = @{ drop = $null } })
            $r.Code | Should -Be 0
            $r.Docs[0] | Should -Match '(?m)^    keep: k$'
            $r.Docs[0] | Should -Not -Match 'drop'
        }
    }
}
