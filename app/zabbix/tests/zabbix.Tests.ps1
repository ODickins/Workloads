#Requires -Version 7.2
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }
<#
.SYNOPSIS
    End-to-end tests for the zabbix chart, run in local Docker (Pester 5+).

.DESCRIPTION
    The chart deploys the upstream Zabbix images unmodified, so there is no image to build.
    The tests render the chart (helm template), read the manifests with a small YAML reader, and
    run each pod the way its manifest describes it:
      - a pod is a Docker network namespace: a sleeping holder container, reachable under the
        pod's Service name (network alias), with the pod's sysctls (or the Kubernetes default
        net.ipv4.ping_group_range "1 0" when the pod sets none); its containers join it with
        --network container:<holder>;
      - init containers run to completion, in order, before the containers start;
      - each container gets the rendered image, command, args and env, the uid/gid from the
        security contexts plus fsGroup as a supplementary group, a read-only root filesystem,
        dropped capabilities and no-new-privileges as its securityContext says;
      - volumes as rendered: an emptyDir used by one container is a tmpfs of its sizeLimit, one
        shared by several containers a Docker volume owned by root:fsGroup (setgid, like the
        kubelet makes it); /dev/shm becomes --shm-size; Secret and ConfigMap volumes are filled
        from the rendered Secrets and ConfigMaps (or test data for ones the chart doesn't
        create), with their items, owner root:fsGroup and file modes; claims are Docker volumes;
      - the rendered probes are executed (exec in the container, httpGet and tcpSocket from a
        client container to the pod).

    Stacks:
      bundled   chart-managed PostgreSQL; server pod with agent 2, Java gateway, SNMP traps and
                an upgrade hook; web pod with the admin-password container.
      external  a separate PostgreSQL that only accepts TLS, reached through a connection URI
                (verify-full with a CA), with a password that needs percent-encoding.
      cert      the same server with sslmode=require and a client certificate (cert auth), no
                CA: checks that the frontend uses TLS and the certificate too.
      cnpg      the same database through a CloudNativePG-style Secret (separate keys).
    Plus: database check failures (credentials, URIs, TLS, hooks), and chart rendering checks.
    The chart's cluster guards (workload.kind switches, claim handover) are tested without a
    cluster: their helm lookups are fed fake objects through the chart's test-only value
    zzTestOnlyLookups.

    Needs: Docker, helm, Pester 5+ (Install-Module Pester -MinimumVersion 5.5.0 -Scope CurrentUser).

.EXAMPLE
    Invoke-Pester ./app/zabbix/tests -Output Detailed

.NOTES
    $env:ZABBIX_TEST_KEEP = '1' keeps the containers, network and volumes for debugging.

    $env:ZABBIX_BASE_REF = '<git ref>' turns on the check that the full-mode renders (defaults,
    and a few full-mode variants) are unchanged since that commit, apart from the chart version
    label, generated values and the node agents' setup script (e.g. the commit a feature branch
    started from, while it isn't merged: $env:ZABBIX_BASE_REF = 'main'). Without it that test is
    skipped: no commit is right for every checkout (after a squash merge the old base is gone).
#>

BeforeAll {
    $script:Root  = (Resolve-Path "$PSScriptRoot/..").Path
    $script:Chart = "$Root/chart"
    $script:Id    = 'zbxt-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
    $script:Work  = Join-Path ([IO.Path]::GetTempPath()) $Id
    $script:Containers = [System.Collections.Generic.List[string]]::new()
    $script:Volumes    = [System.Collections.Generic.List[string]]::new()
    New-Item -ItemType Directory -Path $Work | Out-Null

    # Helper images (not part of the chart), pinned like the chart's.
    $script:AlpineImage  = 'docker.io/library/alpine:3.24@sha256:f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf'
    $script:OpensslImage = 'docker.io/alpine/openssl@sha256:b5d60ce9b9a318fa4efda9b0cd2111fa1e536342072885e8e2ce37c40f653ed9'   # OpenSSL 3.5
    $script:CurlImage    = 'docker.io/curlimages/curl:8.23.0@sha256:3fb7e13e5d179a845c97d78204f3f1064d1907037f26a3ebf91710571151fd93'

    function Assert-Native([string]$What) {
        if ($LASTEXITCODE -ne 0) { throw "$What failed (exit $LASTEXITCODE)" }
    }

    function Join-Output($Out) { (@($Out) | ForEach-Object { "$_" }) -join "`n" }

    # --- A small YAML reader for helm's output (block maps and sequences, plain and quoted
    #     scalars, flow sequences, block scalars). Maps are ordered dictionaries, sequences lists,
    #     scalars strings. ---

    $script:YamlKey = '^(?<k>"(?:[^"\\]|\\.)*"|''[^'']*''|[^\s"''#\[\]{},][^:]*?)\s*:(?:\s+(?<v>.*))?$'

    function ConvertFrom-YamlScalar([string]$v) {
        $v = $v.Trim()
        if ($v.StartsWith('"')) { return ($v | ConvertFrom-Json) }
        if ($v.StartsWith("'")) { return $v.Substring(1, $v.Length - 2).Replace("''", "'") }
        if ($v -eq '{}') { return [ordered]@{} }
        if ($v.StartsWith('[')) {
            $l = [System.Collections.Generic.List[object]]::new()
            if ($v -ne '[]') {
                try { foreach ($x in ($v | ConvertFrom-Json -NoEnumerate)) { $l.Add($x) } }
                catch { foreach ($x in $v.Trim('[', ']').Split(',')) { $l.Add((ConvertFrom-YamlScalar $x)) } }
            }
            return , $l
        }
        $v = $v -replace '\s+#.*$', ''
        if ($v -in 'null', '~') { return $null }
        $v
    }

    function Skip-YamlBlank($p) {
        while ($p.I -lt $p.L.Count -and ($p.L[$p.I].Text -eq '' -or $p.L[$p.I].Text.StartsWith('#'))) { $p.I++ }
    }

    function Test-YamlItem($l) { $l.Text -eq '-' -or $l.Text.StartsWith('- ') }

    function Read-YamlNode($p, [int]$Ind) {
        $r = if (Test-YamlItem $p.L[$p.I]) { Read-YamlSeq $p $Ind } else { Read-YamlMap $p $Ind }
        , $r
    }

    function Read-YamlBlock($p, [int]$Ind, [string]$Style) {
        $buf = [System.Collections.Generic.List[string]]::new(); $bi = -1
        while ($p.I -lt $p.L.Count) {
            $l = $p.L[$p.I]
            if ($l.Text -eq '') { $buf.Add(''); $p.I++; continue }
            if ($l.Ind -le $Ind) { break }
            if ($bi -lt 0) { $bi = $l.Ind }
            $buf.Add($l.Raw.Substring([Math]::Min($bi, $l.Ind)))
            $p.I++
        }
        while ($buf.Count -and $buf[$buf.Count - 1] -eq '') { $buf.RemoveAt($buf.Count - 1) }
        $text = $buf -join "`n"
        if ($Style -notmatch '-') { $text += "`n" }
        $text
    }

    function Read-YamlValue($p, [int]$Ind, $v) {
        if ([string]::IsNullOrEmpty($v) -or $v.StartsWith('#')) {
            Skip-YamlBlank $p
            if ($p.I -lt $p.L.Count) {
                $n = $p.L[$p.I]
                if ($n.Ind -gt $Ind) { $r = Read-YamlNode $p $n.Ind; return , $r }
                if ($n.Ind -eq $Ind -and (Test-YamlItem $n)) { $r = Read-YamlSeq $p $Ind; return , $r }
            }
            return $null
        }
        # (An explicit indentation, "|2", as the chart writes template files: it is the block's
        # indentation relative to the key's, which Read-YamlBlock takes from the first line.)
        if ($v -match '^[|>][+-]?[1-9]?[+-]?$') { return (Read-YamlBlock $p $Ind $v) }
        $r = ConvertFrom-YamlScalar $v
        , $r
    }

    function Read-YamlMap($p, [int]$Ind) {
        $m = [ordered]@{}
        while ($true) {
            Skip-YamlBlank $p
            if ($p.I -ge $p.L.Count) { break }
            $l = $p.L[$p.I]
            if ($l.Ind -lt $Ind -or ($l.Ind -eq $Ind -and (Test-YamlItem $l))) { break }
            if ($l.Ind -gt $Ind -or $l.Text -notmatch $YamlKey) { throw "YAML: unexpected line '$($l.Raw)'" }
            $k = ConvertFrom-YamlScalar $Matches.k
            $v = $Matches.v
            $p.I++
            $m[$k] = Read-YamlValue $p $Ind $v
        }
        $m
    }

    function Read-YamlSeq($p, [int]$Ind) {
        $list = [System.Collections.Generic.List[object]]::new()
        while ($true) {
            Skip-YamlBlank $p
            if ($p.I -ge $p.L.Count) { break }
            $l = $p.L[$p.I]
            if ($l.Ind -ne $Ind -or -not (Test-YamlItem $l)) { break }
            $rest = if ($l.Text -eq '-') { '' } else { $l.Text.Substring(2).TrimStart() }
            $col = $Ind + $l.Text.Length - $rest.Length
            if ($rest -eq '') {
                $p.I++; Skip-YamlBlank $p
                $item = if ($p.I -lt $p.L.Count -and $p.L[$p.I].Ind -gt $Ind) { Read-YamlNode $p $p.L[$p.I].Ind } else { $null }
            } elseif ($rest -match $YamlKey -or $rest.StartsWith('- ')) {
                # A map (or sequence) that starts on the dash line: read that line again at its column.
                $p.L[$p.I] = [pscustomobject]@{ Ind = $col; Text = $rest; Raw = (' ' * $col) + $rest }
                $item = Read-YamlNode $p $col
            } else {
                $p.I++
                $item = if ($rest -match '^[|>][+-]?$') { Read-YamlBlock $p $Ind $rest } else { ConvertFrom-YamlScalar $rest }
            }
            $list.Add($item)
        }
        , $list
    }

    function ConvertFrom-HelmYaml([string]$Text) {
        $docs = [System.Collections.Generic.List[object]]::new()
        foreach ($chunk in ($Text -split '(?m)^---\s*$')) {
            $lines = [System.Collections.Generic.List[object]]::new()
            foreach ($raw in ($chunk -split "`r?`n")) {
                $t = $raw.TrimStart()
                $lines.Add([pscustomobject]@{ Ind = $raw.Length - $t.Length; Text = $t.TrimEnd(); Raw = $raw })
            }
            $p = [pscustomobject]@{ L = $lines; I = 0 }
            Skip-YamlBlank $p
            if ($p.I -lt $lines.Count) { $docs.Add((Read-YamlNode $p $lines[$p.I].Ind)) }
        }
        , $docs
    }

    # --- Chart rendering ---

    function Invoke-Helm([string[]]$Set = @(), [string]$Release = 't', [string[]]$Extra = @()) {
        $a = @('template', $Release, $Chart) + $Extra
        foreach ($s in $Set) { $a += @('--set', $s) }
        $out = helm @a 2>&1
        $text = Join-Output $out
        $docs = if ($LASTEXITCODE -eq 0) { ConvertFrom-HelmYaml $text } else { $null }
        [pscustomobject]@{ ExitCode = $LASTEXITCODE; Text = $text; Docs = $docs }
    }

    function Get-Manifest($Docs, [string]$Kind, [string]$Name) {
        foreach ($d in $Docs) {
            if ($d -is [System.Collections.IDictionary] -and $d.kind -eq $Kind -and $d.metadata.name -eq $Name) { return $d }
        }
        throw "no $Kind $Name in the rendered chart"
    }

    # Raw text of one rendered document (for checks on the YAML itself).
    function Get-Doc([string]$Text, [string]$Kind, [string]$Name) {
        foreach ($d in ($Text -split '(?m)^---\s*$')) {
            if ($d -match "(?m)^kind: $Kind\s*$" -and $d -match "(?m)^  name: $([regex]::Escape($Name))\s*$") { return $d }
        }
        throw "no $Kind $Name in the rendered chart"
    }

    function Get-PodContainers($Workload) {
        $s = $Workload.spec.template.spec
        @($s.initContainers) + @($s.containers) | Where-Object { $_ }
    }

    # Image and env of one container (or init container) of a rendered workload.
    function Get-ContainerSpec($Workload, [string]$Name) {
        $c = Get-PodContainers $Workload | Where-Object { $_.name -eq $Name } | Select-Object -First 1
        if (-not $c) { throw "no container $Name" }
        $envs = [ordered]@{}
        foreach ($e in $c.env) { $envs[$e.name] = "$($e.value)" }
        [pscustomobject]@{ Image = $c.image; Env = $envs; Container = $c }
    }

    function Get-SecretData($Docs, [string]$Name) {
        $s = Get-Manifest $Docs 'Secret' $Name
        $d = [ordered]@{}
        foreach ($k in $s.data.Keys) { $d[$k] = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($s.data[$k])) }
        foreach ($k in $s.stringData.Keys) { $d[$k] = $s.stringData[$k] }
        $d
    }

    # --- Docker plumbing ---

    function ConvertTo-Mode($m) {
        $s = "$m"
        if ($s -match '^0[0-7]{3,4}$') { return $s }
        if ($s -match '^\d+$') { return '0' + [Convert]::ToString([int]$s, 8) }
        throw "unexpected file mode '$s'"
    }

    function ConvertTo-TmpfsSize($q) {
        if (-not $q) { return '64m' }
        if ("$q" -match '^(\d+)(Ki|Mi|Gi)$') { return $Matches[1] + @{ Ki = 'k'; Mi = 'm'; Gi = 'g' }[$Matches[2]] }
        throw "unexpected size '$q'"
    }

    function New-DockerVolume([string]$Name) {
        $vol = "$Id-$Name"
        docker volume create $vol | Out-Null
        Assert-Native "volume $vol"
        $Volumes.Add($vol)
        $vol
    }

    # An empty volume (emptyDir shared by several containers, or a claim): root:<gid> with the
    # setgid bit, like the kubelet leaves it with fsGroup.
    function New-EmptyVolume([string]$Name, [string]$Gid = '0', [string]$Mode = '2777') {
        $vol = New-DockerVolume $Name
        docker run --rm -v "${vol}:/v" $AlpineImage sh -c "chown 0:$Gid /v && chmod $Mode /v" | Out-Null
        Assert-Native "prepare volume $vol"
        $vol
    }

    # A Secret or ConfigMap volume: the source's keys (or its items) as files, root:<gid>, with
    # the volume's file modes.
    function Get-SourceFiles([string]$Name, $Files, $Source, [string]$DefaultMode) {
        $default = ConvertTo-Mode ($Source.defaultMode ?? $DefaultMode ?? '0644')
        $out = [ordered]@{}
        if ($Source.items) {
            foreach ($it in $Source.items) {
                if (-not $Files.Contains($it.key)) { throw "volume ${Name}: the source has no key '$($it.key)'" }
                $out[$it.path] = @($Files[$it.key], (ConvertTo-Mode ($it.mode ?? $default)))
            }
        } else {
            foreach ($k in $Files.Keys) { $out[$k] = @($Files[$k], $default) }
        }
        $out
    }
    function New-SourceVolume([string]$Name, $Files, $Source, [string]$Gid) {
        New-FilesVolume $Name (Get-SourceFiles $Name $Files $Source) $Gid
    }
    # A volume with these files (path -> @(content, mode); paths may have folders).
    function New-FilesVolume([string]$Name, $Out, [string]$Gid) {
        $out = $Out
        $dir = Join-Path $Work "src-$Name"
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        $chmod = foreach ($f in $out.Keys) {
            $path = Join-Path $dir $f
            New-Item -ItemType Directory -Path (Split-Path $path) -Force | Out-Null
            [IO.File]::WriteAllText($path, $out[$f][0])
            "chmod $($out[$f][1]) '/v/$f'"
        }
        $vol = New-DockerVolume $Name
        docker run --rm -v "${dir}:/src:ro" -v "${vol}:/v" $AlpineImage sh -c `
            "cp -a /src/. /v/ && chown -R 0:$Gid /v && find /v -type d -exec chmod 0755 {} + && $($chmod -join ' && ')" | Out-Null
        Assert-Native "fill volume $vol"
        $vol
    }

    # The docker run arguments for one container of a pod, from its manifest.
    function Get-RunArgs($Pod, $C) {
        $podSc = $Pod.Spec.securityContext
        $sc = $C.securityContext
        $uid = $sc.runAsUser ?? $podSc.runAsUser
        $gid = $sc.runAsGroup ?? $podSc.runAsGroup ?? '0'
        if (-not $uid -or $uid -eq '0') { throw "$($C.name): no non-root runAsUser" }
        $a = @('--network', "container:$($Pod.Holder)", '--user', "${uid}:$gid")
        $fsGroup = $podSc.fsGroup ?? '0'
        if ($podSc.fsGroup) { $a += @('--group-add', $podSc.fsGroup) }
        foreach ($g in $podSc.supplementalGroups) { $a += @('--group-add', $g) }
        if ($sc.privileged -eq 'true') { throw "$($C.name) is privileged" }
        if ($sc.readOnlyRootFilesystem -eq 'true') { $a += '--read-only' }
        if ($sc.allowPrivilegeEscalation -eq 'false') { $a += @('--security-opt', 'no-new-privileges') }
        foreach ($cap in $sc.capabilities.drop) { $a += @('--cap-drop', $cap) }
        # (Index, not .add: on a dictionary without that key, .add is its Add method.)
        if ($sc.capabilities -and $sc.capabilities.Contains('add')) { foreach ($cap in $sc.capabilities['add']) { $a += @('--cap-add', $cap) } }

        foreach ($vm in $C.volumeMounts) {
            if ($vm.subPath) { throw "$($C.name): subPath is not emulated" }
            $vol = $Pod.Spec.volumes | Where-Object { $_.name -eq $vm.name } | Select-Object -First 1
            if (-not $vol) { throw "$($C.name): no volume $($vm.name)" }
            $ro = if ($vm.readOnly -eq 'true') { ':ro' } else { '' }
            $key = $vm.name
            if ($vol.Contains('emptyDir')) {
                $size = ConvertTo-TmpfsSize $vol.emptyDir.sizeLimit
                if ($vm.mountPath -eq '/dev/shm') { $a += @('--shm-size', $size); continue }
                $users = @(Get-PodContainers $Pod.Workload | Where-Object { $_.volumeMounts.name -contains $vm.name }).Count
                if ($users -gt 1) {
                    if (-not $Pod.Vols.Contains($key)) { $Pod.Vols[$key] = New-EmptyVolume "$($Pod.Name)-$key" $fsGroup }
                    $a += @('-v', "$($Pod.Vols[$key]):$($vm.mountPath)$ro")
                } else {
                    $opt = "$($vm.mountPath):rw,exec,size=$size,uid=0,gid=$fsGroup,mode=2777"
                    if ($ro) { $opt = $opt -replace ':rw,', ':ro,' }
                    $a += @('--tmpfs', $opt)
                }
            } elseif ($vol.Contains('secret') -or $vol.Contains('configMap')) {
                if (-not $Pod.Vols.Contains($key)) {
                    $src = $vol.secret ?? $vol.configMap
                    $srcName = $src.secretName ?? $src.name
                    $files = if ($Pod.Sources.Contains($srcName)) { $Pod.Sources[$srcName] }
                             elseif ($vol.Contains('secret')) { Get-SecretData $Pod.Docs $srcName }
                             else { (Get-Manifest $Pod.Docs 'ConfigMap' $srcName).data }
                    $Pod.Vols[$key] = New-SourceVolume "$($Pod.Name)-$key" $files $src $fsGroup
                }
                $a += @('-v', "$($Pod.Vols[$key]):$($vm.mountPath):ro")
            } elseif ($vol.Contains('projected')) {
                # Its sources' files in one volume (configMap and secret sources).
                if (-not $Pod.Vols.Contains($key)) {
                    $out = [ordered]@{}
                    foreach ($ps in $vol.projected.sources) {
                        $src = $ps.configMap ?? $ps.secret
                        if (-not $src) { throw "$($C.name): projected source of $($vm.name) is not emulated" }
                        $srcName = $src.name
                        $files = if ($Pod.Sources.Contains($srcName)) { $Pod.Sources[$srcName] }
                                 elseif ($ps.Contains('secret')) { Get-SecretData $Pod.Docs $srcName }
                                 else { (Get-Manifest $Pod.Docs 'ConfigMap' $srcName).data }
                        $f = Get-SourceFiles "$($Pod.Name)-$key" $files $src $vol.projected.defaultMode
                        foreach ($k in $f.Keys) { $out[$k] = $f[$k] }
                    }
                    $Pod.Vols[$key] = New-FilesVolume "$($Pod.Name)-$key" $out $fsGroup
                }
                $a += @('-v', "$($Pod.Vols[$key]):$($vm.mountPath):ro")
            } elseif ($vol.Contains('persistentVolumeClaim')) {
                $claim = $vol.persistentVolumeClaim.claimName
                if (-not $Pod.Claims.Contains($claim)) { $Pod.Claims[$claim] = New-EmptyVolume "$($Pod.Name)-$claim" $fsGroup '2775' }
                $a += @('-v', "$($Pod.Claims[$claim]):$($vm.mountPath)$ro")
            } else {
                throw "$($C.name): volume type of $($vm.name) is not emulated"
            }
        }

        $envs = [ordered]@{}
        foreach ($e in $C.env) {
            if ($e.Contains('valueFrom')) { throw "$($C.name): env valueFrom is not emulated" }
            $envs[$e.name] = "$($e.value)"
        }
        $set = $Pod.SetEnv[$C.name]
        if ($set) { foreach ($k in $set.Keys) { $envs[$k] = $set[$k] } }
        foreach ($k in $envs.Keys) { $a += @('-e', "$k=$($envs[$k])") }
        $a += @($Pod.Extra[$C.name] | Where-Object { $_ })

        $cmd = @($C.command | Where-Object { $null -ne $_ })
        if ($cmd.Count) { $a += @('--entrypoint', $cmd[0]) }
        $a += $C.image
        if ($cmd.Count -gt 1) { $a += @($cmd | Select-Object -Skip 1) }
        $a += @($C.args | Where-Object { $null -ne $_ })
        , $a
    }

    # Runs a rendered pod: holder (network namespace, sysctls), init containers in order, then
    # the containers. -Only limits it to the named containers. Returns the pod; .Init has the
    # init containers' exit codes and output, .Names the Docker names of the containers.
    function Start-RenderedPod {
        param(
            [Parameter(Mandatory)]$Rendered,
            [Parameter(Mandatory)][string]$Workload,
            [Parameter(Mandatory)][string]$Name,
            [string]$Alias,
            [hashtable]$Sources = @{},
            [hashtable]$Claims = @{},
            [hashtable]$SetEnv = @{},
            [hashtable]$Extra = @{},
            [string[]]$Only
        )
        $w = $null
        foreach ($k in 'Deployment', 'StatefulSet', 'Singleton', 'Job') {
            $w = $Rendered.Docs | Where-Object { $_ -is [System.Collections.IDictionary] -and $_.kind -eq $k -and $_.metadata.name -eq $Workload } | Select-Object -First 1
            if ($w) { break }
        }
        if (-not $w) { throw "no workload $Workload" }
        $spec = $w.spec.template.spec
        $holder = "$Id-$Name-pod"
        $sysctls = @($spec.securityContext.sysctls | Where-Object { $_ } | ForEach-Object { '--sysctl', "$($_.name)=$($_.value)" })
        if (-not $sysctls) { $sysctls = @('--sysctl', 'net.ipv4.ping_group_range=1 0') }   # Kubernetes' default
        docker run -d --name $holder --network $Id --network-alias ($Alias ? $Alias : $Name) @sysctls `
            --read-only --cap-drop ALL --security-opt no-new-privileges --user 65534:65534 `
            --entrypoint sleep $AlpineImage infinity | Out-Null
        Assert-Native "pod $Name"
        $Containers.Add($holder)
        $pod = [pscustomobject]@{
            Name = $Name; Holder = $holder; Alias = ($Alias ? $Alias : $Name); Workload = $w; Spec = $spec; Docs = $Rendered.Docs
            Sources = $Sources; Claims = $Claims; SetEnv = $SetEnv; Extra = $Extra
            Vols = [ordered]@{}; Args = @{}; Init = [ordered]@{}; Names = [ordered]@{}; InitFailed = $false
        }
        foreach ($c in $spec.initContainers) {
            if ($Only -and $c.name -notin $Only) { continue }
            $a = Get-RunArgs $pod $c
            $pod.Args[$c.name] = $a
            $out = docker run --rm @a 2>&1
            $pod.Init[$c.name] = [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = (Join-Output $out) }
            if ($LASTEXITCODE -ne 0) { $pod.InitFailed = $true; return $pod }
        }
        foreach ($c in $spec.containers) {
            if ($Only -and $c.name -notin $Only) { continue }
            $a = Get-RunArgs $pod $c
            $pod.Args[$c.name] = $a
            $n = "$Id-$Name-$($c.name)"
            $Containers.Add($n)
            $out = docker run -d --name $n @a 2>&1
            if ($LASTEXITCODE -ne 0) { throw "docker run $n failed: $(Join-Output $out)" }
            $pod.Names[$c.name] = $n
        }
        $pod
    }

    function Assert-PodStarted($Pod) {
        foreach ($k in $Pod.Init.Keys) {
            if ($Pod.Init[$k].ExitCode -ne 0) { throw "$($Pod.Name): init container $k failed:`n$($Pod.Init[$k].Output)" }
        }
    }

    # Runs an init container of a started pod again (same mounts and settings).
    function Invoke-InitAgain($Pod, [string]$Container) {
        $out = docker run --rm @($Pod.Args[$Container]) 2>&1
        [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = (Join-Output $out) }
    }

    # Runs a rendered probe once, like the kubelet: exec in the container, httpGet and tcpSocket
    # against the pod's address (here from the client container). Returns $true if it passes.
    function Invoke-Probe($Pod, [string]$Container, [string]$Kind) {
        $c = $Pod.Spec.containers | Where-Object { $_.name -eq $Container }
        $p = $c[$Kind]
        if (-not $p) { throw "$Container has no $Kind" }
        $port = { param($x) if ("$x" -match '^\d+$') { "$x" } else { ($c.ports | Where-Object { $_.name -eq $x }).containerPort } }
        $timeout = $p.timeoutSeconds ?? '1'
        if ($p.exec) {
            docker exec $Pod.Names[$Container] @($p.exec.command) 2>&1 | Out-Null
            return $LASTEXITCODE -eq 0
        }
        if ($p.httpGet) {
            $url = "http://$($Pod.Alias):$(& $port $p.httpGet.port)$($p.httpGet.path)"
            $code = docker exec $Client curl -s -o /dev/null -m ([int]$timeout + 2) -w '%{http_code}' $url 2>$null
            return ([int]$code -ge 200 -and [int]$code -lt 400)
        }
        if ($p.tcpSocket) {
            docker exec $Client nc -z -w ([int]$timeout + 2) $Pod.Alias (& $port $p.tcpSocket.port) 2>&1 | Out-Null
            return $LASTEXITCODE -eq 0
        }
        throw "$Container ${Kind}: unknown probe type"
    }

    # Every probe of every container of the pods; returns the failures.
    function Test-AllProbes($Pods) {
        $failed = [System.Collections.Generic.List[string]]::new(); $n = 0
        foreach ($pod in $Pods) {
            foreach ($c in $pod.Spec.containers) {
                foreach ($k in 'startupProbe', 'readinessProbe', 'livenessProbe') {
                    if (-not $c[$k]) { continue }
                    $n++
                    if (-not (Invoke-Probe $pod $c.name $k)) { $failed.Add("$($pod.Name)/$($c.name) $k") }
                }
            }
        }
        [pscustomobject]@{ Count = $n; Failed = $failed }
    }

    function Wait-Until([scriptblock]$Condition, [int]$Seconds, [string]$What, [string]$Logs) {
        $deadline = (Get-Date).AddSeconds($Seconds)
        do {
            if (& $Condition) { return }
            Start-Sleep -Seconds 2
        } while ((Get-Date) -lt $deadline)
        $tail = if ($Logs) { "`n" + (Join-Output (docker logs --tail 40 $Logs 2>&1)) } else { '' }
        throw "timed out after ${Seconds}s waiting for $What$tail"
    }

    function Test-Running([string]$Container) {
        (docker inspect -f '{{.State.Running}}' $Container 2>$null) -eq 'true'
    }

    function Wait-Ready($Pod, [string]$Container, [int]$Seconds) {
        Wait-Until { Invoke-Probe $Pod $Container 'readinessProbe' } $Seconds "$($Pod.Name)/$Container to be ready" $Pod.Names[$Container]
    }

    # --- Clients ---

    # Zabbix API call from the client container. Returns the parsed reply.
    function Invoke-ZabbixApi {
        param([string]$Base, [string]$Method, $Params = @{}, [string]$Token)
        $body = @{ jsonrpc = '2.0'; method = $Method; params = $Params; id = 1 } | ConvertTo-Json -Depth 10 -Compress
        $auth = if ($Token) { "Authorization: Bearer $Token" } else { 'X-No-Auth: 1' }
        $out = docker exec -e "BODY=$body" -e "AUTH=$auth" $Client sh -c `
            'printf %s "$BODY" | curl -sS -m 30 -H "Content-Type: application/json-rpc" -H "$AUTH" --data-binary @- "$0/api_jsonrpc.php"' $Base 2>&1
        $text = Join-Output $out
        try { $text | ConvertFrom-Json } catch { [pscustomobject]@{ error = @{ data = $text } } }
    }

    function Get-ApiToken([string]$Base, [string]$User, [string]$Password) {
        $r = Invoke-ZabbixApi -Base $Base -Method 'user.login' -Params @{ username = $User; password = $Password }
        $r.result
    }

    # Signs in through the web form. Returns "<http status> <redirect url>".
    function Invoke-WebLogin([string]$Base, [string]$User, [string]$Password) {
        $out = docker exec -e "U=$User" -e "P=$Password" $Client sh -c `
            'curl -sS -m 30 -o /dev/null -w "%{http_code} %{redirect_url}" --data-urlencode "name=$U" --data-urlencode "password=$P" --data-urlencode "enter=Sign in" "$0/index.php"' $Base 2>&1
        Join-Output $out
    }

    # psql in the bundled database container (local socket, trust).
    function Invoke-BundledSql([string]$Sql) {
        $out = docker exec $BPg psql -X -q -A -t -U zabbix -d zabbix -c $Sql 2>&1
        (Join-Output $out).Trim()
    }

    # The global macro in which the node agents' setup Job records the autoregistration PSK it
    # set (bundled stack): the identity as its value, "sha256:<hash of the key>" in its
    # description. Remove-ArMarker deletes it, as an administrator would to let another PSK take
    # over.
    $script:ArMarker = '{$K8S.NODE.AUTOREG.PSK.IDENTITY}'
    function Get-ArMarker { Invoke-BundledSql "SELECT value FROM globalmacro WHERE macro = '$ArMarker'" }
    function Get-ArMarkerHash { Invoke-BundledSql "SELECT substring(description from 'sha256:([0-9a-f]{64})') FROM globalmacro WHERE macro = '$ArMarker'" }
    function Remove-ArMarker { Invoke-BundledSql "DELETE FROM globalmacro WHERE macro = '$ArMarker'" | Out-Null }
    # The SHA-256 the Job records for a key: of its hex digits in lowercase.
    function Get-KeyHash([string]$Key) {
        [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::ASCII.GetBytes($Key.Trim().ToLowerInvariant()))).ToLowerInvariant()
    }
    # The autoregistration settings as on a new server: no PSK (only "No encryption" accepted)
    # and no record of one. Every Describe that runs the setup Job starts and ends with this, so
    # none depends on what another left behind.
    function Reset-ArPsk {
        Remove-ArMarker
        Invoke-BundledSql "UPDATE settings SET value_int = 1 WHERE name = 'autoreg_tls_accept'; UPDATE config_autoreg_tls SET tls_psk_identity = '', tls_psk = ''" | Out-Null
    }
    # The autoregistration PSK as the server has it: "<tls_accept> <identity> <key>".
    function Get-ArPsk { Invoke-BundledSql "SELECT s.value_int || ' ' || t.tls_psk_identity || ' ' || t.tls_psk FROM settings s, config_autoreg_tls t WHERE s.name = 'autoreg_tls_accept'" }

    function Invoke-ExtSql([string]$Sql, [string]$Db = 'zbx_ext_db') {
        $out = docker exec $ExtPg psql -X -q -A -t -U zbx_ext -d $Db -c $Sql 2>&1
        (Join-Output $out).Trim()
    }

    # Environment of a container's processes (all of them), one VAR=value per line.
    function Get-ProcessEnv([string]$Container) {
        Join-Output (docker exec $Container sh -c "for p in /proc/[0-9]*; do tr '\0' '\n' < `$p/environ 2>/dev/null; done")
    }

    # --- Images and helpers ---
    $script:Bundled = Invoke-Helm @('javaGateway.enabled=true', 'snmptraps.enabled=true', 'dbInit.hooksConfigMap=t-hooks')
    if ($Bundled.ExitCode -ne 0) { throw "helm template failed: $($Bundled.Text)" }
    $script:PgImage = (Get-ContainerSpec (Get-Manifest $Bundled.Docs 'Deployment' 't-zabbix-postgresql') 'postgresql').Image
    $images = @($Bundled.Docs | Where-Object { $_.kind -eq 'Deployment' } | ForEach-Object { Get-PodContainers $_ } | ForEach-Object { $_.image } | Sort-Object -Unique)
    foreach ($img in $images + @($AlpineImage, $OpensslImage, $CurlImage)) {
        docker image inspect $img 2>$null | Out-Null
        if ($LASTEXITCODE -ne 0) { docker pull -q $img | Out-Null; Assert-Native "docker pull $img" }
    }
    $script:Scripts = (Get-Manifest $Bundled.Docs 'ConfigMap' 't-zabbix-scripts').data

    docker network create $Id | Out-Null
    Assert-Native 'docker network create'
    $script:Client = "$Id-client"
    docker run -d --name $Client --network $Id --entrypoint sleep $CurlImage infinity | Out-Null
    Assert-Native 'client'
    $Containers.Add($Client)

    # ======================= Bundled stack =======================
    # Passwords as the chart generated them (helm template renders the Secrets).
    $script:BDbPassword    = (Get-SecretData $Bundled.Docs 't-zabbix-postgresql')['password']
    $script:BAdminPassword = (Get-SecretData $Bundled.Docs 't-zabbix-admin')['password']
    $hooks = @{ 't-hooks' = @{
            '10-report.sh' = "#!/bin/sh`nset -e`necho `"hook-report: schema=`$ZBX_DB_SCHEMA_EXISTS target=`$ZBX_TARGET_VERSION mandatory=`$ZBX_DB_MANDATORY`"`npsql -X -tAc `"SELECT 'hook-psql: ' || current_user`"`n"
        } }
    $script:BPgPod = Start-RenderedPod -Rendered $Bundled -Workload 't-zabbix-postgresql' -Name b-pg -Alias 't-zabbix-postgresql'
    $script:BPg = $BPgPod.Names['postgresql']
    $script:BSrvPod = Start-RenderedPod -Rendered $Bundled -Workload 't-zabbix-server' -Name b-srv -Alias 't-zabbix-server' -Sources $hooks
    Assert-PodStarted $BSrvPod
    $script:BSrvInit = $BSrvPod.Init['db']
    $script:BServer = $BSrvPod.Names['server']
    $script:BWebPod = Start-RenderedPod -Rendered $Bundled -Workload 't-zabbix-web' -Name b-web -Alias 't-zabbix-web'
    Assert-PodStarted $BWebPod
    $script:BWebInit = $BWebPod.Init['db']
    $script:BWeb = $BWebPod.Names['web']
    $script:BAdmin = $BWebPod.Names['admin-password']
    $script:BBase = 'http://t-zabbix-web:8080'
    Wait-Ready $BWebPod 'admin-password' 300

    # ======================= External PostgreSQL with TLS =======================
    # Not part of the chart: a PostgreSQL that only accepts TLS (password, or a client
    # certificate for the role zbx_cert).
    $script:ExtHost = "extdb-$Id"
    $script:ExtPassword = 'Ext-P@ss:w0rd/' + [guid]::NewGuid().ToString('N').Substring(0, 8)
    $extPwEncoded = [uri]::EscapeDataString($ExtPassword)
    $certs = New-EmptyVolume ext-certs 70 '0755'
    docker run --rm -v "${certs}:/c" -e "H=$ExtHost" --entrypoint sh $OpensslImage -c @'
set -e
cd /c
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=zbx-test-ca -keyout ca.key -out ca.crt 2>/dev/null
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=zbx-other-ca -keyout other-ca.key -out other-ca.crt 2>/dev/null
openssl req -newkey rsa:2048 -nodes -subj "/CN=$H" -keyout server.key -out server.csr 2>/dev/null
printf 'subjectAltName=DNS:%s\n' "$H" > ext.cnf
openssl x509 -req -in server.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 2 -extfile ext.cnf -out server.crt 2>/dev/null
openssl req -newkey rsa:2048 -nodes -subj /CN=zbx_cert -keyout client.key -out client.csr 2>/dev/null
openssl x509 -req -in client.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 2 -out client.crt 2>/dev/null
printf 'local all all trust\nhostssl all zbx_cert all cert\nhostssl all all all scram-sha-256\nhostnossl all all all reject\n' > pg_hba.conf
chown 70:70 /c/*; chmod 0600 server.key
'@ | Out-Null
    Assert-Native 'certificates'
    $readCert = { param($f) (Join-Output (docker run --rm -v "${certs}:/c:ro" $AlpineImage cat "/c/$f")) + "`n" }
    $script:ExtCa = & $readCert 'ca.crt'
    $script:OtherCa = & $readCert 'other-ca.crt'
    $script:ClientCert = & $readCert 'client.crt'
    $script:ClientKey = & $readCert 'client.key'
    $extHolder = "$Id-ext-db-pod"
    docker run -d --name $extHolder --network $Id --network-alias $ExtHost --entrypoint sleep $AlpineImage infinity | Out-Null
    Assert-Native 'external database pod'
    $Containers.Add($extHolder)
    $script:ExtPg = "$Id-ext-postgresql"
    docker run -d --name $ExtPg --network "container:$extHolder" --read-only --cap-drop ALL --security-opt no-new-privileges --user 70:70 `
        -v "${certs}:/certs:ro" -v "$(New-EmptyVolume ext-data 70 '2775'):/var/lib/postgresql" `
        --tmpfs /var/run/postgresql:rw,uid=70,gid=70,mode=0775 --tmpfs /tmp:rw,uid=70,gid=70,mode=1777 `
        -e POSTGRES_USER=zbx_ext -e "POSTGRES_PASSWORD=$ExtPassword" -e POSTGRES_DB=zbx_ext_db `
        $PgImage postgres -c ssl=on -c ssl_cert_file=/certs/server.crt -c ssl_key_file=/certs/server.key `
        -c ssl_ca_file=/certs/ca.crt -c hba_file=/certs/pg_hba.conf | Out-Null
    Assert-Native 'external postgresql'
    $Containers.Add($ExtPg)
    Wait-Until { docker exec $ExtPg pg_isready -h 127.0.0.1 -q 2>$null; $LASTEXITCODE -eq 0 } 120 'the external database' $ExtPg
    # A role for a password with unencoded URI delimiters, and one for certificate auth.
    $script:RawPassword = 'Raw/Pa?ss#w@rd:' + [guid]::NewGuid().ToString('N').Substring(0, 8)
    Wait-Until { (Invoke-ExtSql "CREATE ROLE zbx_raw LOGIN PASSWORD '$RawPassword'") -notmatch 'ERROR' } 30 'role zbx_raw' $ExtPg
    Invoke-ExtSql 'CREATE DATABASE zbx_raw_db OWNER zbx_raw' | Out-Null
    Invoke-ExtSql 'CREATE ROLE zbx_cert LOGIN' | Out-Null
    Invoke-ExtSql 'CREATE DATABASE zbx_cert_db OWNER zbx_cert' | Out-Null

    # verify-full with a CA, from a connection URI.
    $script:External = Invoke-Helm -Release e @('database.mode=external', 'database.external.existingSecret=e-db',
        'database.external.format=uri', 'database.external.tls.caSecret=e-db-ca', 'agent.enabled=false')
    if ($External.ExitCode -ne 0) { throw "helm template (external) failed: $($External.Text)" }
    $script:EUri = "postgresql://zbx_ext:$extPwEncoded@${ExtHost}:5432/zbx_ext_db?sslmode=verify-full&application_name=x"
    $script:EAdminPassword = (Get-SecretData $External.Docs 'e-zabbix-admin')['password']
    $eSources = @{ 'e-db' = @{ uri = $EUri }; 'e-db-ca' = @{ 'ca.crt' = $ExtCa } }
    $script:ESrvPod = Start-RenderedPod -Rendered $External -Workload 'e-zabbix-server' -Name e-srv -Alias 'e-zabbix-server' -Sources $eSources
    Assert-PodStarted $ESrvPod
    $script:ESrvInit = $ESrvPod.Init['db']
    $script:EServer = $ESrvPod.Names['server']
    $script:EWebPod = Start-RenderedPod -Rendered $External -Workload 'e-zabbix-web' -Name e-web -Alias 'e-zabbix-web' -Sources $eSources
    Assert-PodStarted $EWebPod
    $script:EWebInit = $EWebPod.Init['db']
    $script:EAdmin = $EWebPod.Names['admin-password']
    $script:EBase = 'http://e-zabbix-web:8080'

    # sslmode=require (no CA) with a client certificate: the frontend must still use TLS and
    # the certificate (the role zbx_cert can only sign in with it).
    $script:CertRel = Invoke-Helm -Release r @('database.mode=external', 'database.external.existingSecret=r-db',
        'database.external.tls.sslmode=require', 'database.external.tls.clientCertSecret=r-client', 'agent.enabled=false')
    if ($CertRel.ExitCode -ne 0) { throw "helm template (cert) failed: $($CertRel.Text)" }
    $script:RAdminPassword = (Get-SecretData $CertRel.Docs 'r-zabbix-admin')['password']
    $rSources = @{ 'r-db' = @{ uri = "postgresql://zbx_cert@${ExtHost}:5432/zbx_cert_db" }
        'r-client' = @{ 'tls.crt' = $ClientCert; 'tls.key' = $ClientKey } }
    $script:RSrvPod = Start-RenderedPod -Rendered $CertRel -Workload 'r-zabbix-server' -Name r-srv -Alias 'r-zabbix-server' -Sources $rSources
    Assert-PodStarted $RSrvPod
    $script:RServer = $RSrvPod.Names['server']
    $script:RWebPod = Start-RenderedPod -Rendered $CertRel -Workload 'r-zabbix-web' -Name r-web -Alias 'r-zabbix-web' -Sources $rSources
    Assert-PodStarted $RWebPod
    $script:RWeb = $RWebPod.Names['web']
    $script:RBase = 'http://r-zabbix-web:8080'

    Wait-Ready $EWebPod 'admin-password' 300
    Wait-Ready $RWebPod 'admin-password' 300
}

AfterAll {
    if ($env:ZABBIX_TEST_KEEP -eq '1') {
        Write-Host "Kept: containers $Id-*; network $Id; volumes $Id-*"
        return
    }
    if ($Containers.Count) { docker rm -f @Containers 2>$null | Out-Null }
    docker ps -aq --filter "name=^$Id-" | ForEach-Object { docker rm -f $_ 2>$null | Out-Null }
    docker network rm $Id 2>$null | Out-Null
    if ($Volumes.Count) { docker volume rm -f @Volumes 2>$null | Out-Null }
    docker volume ls -q --filter "name=^$Id-" | ForEach-Object { docker volume rm -f $_ 2>$null | Out-Null }
    Remove-Item -Recurse -Force $Work -ErrorAction SilentlyContinue
}

Describe 'Container hardening' {
    BeforeAll {
        # Every running container of the bundled pods, with its manifest.
        $script:Running = foreach ($pod in $BPgPod, $BSrvPod, $BWebPod) {
            foreach ($c in $pod.Spec.containers) {
                [pscustomobject]@{ Name = $pod.Names[$c.name]; C = $c; PodSc = $pod.Spec.securityContext }
            }
        }
    }

    It 'runs all 7 containers of the bundled pods' {
        @($Running).Count | Should -Be 7
        foreach ($r in $Running) { (docker inspect -f '{{.State.Running}}' $r.Name) | Should -Be 'true' -Because $r.Name }
    }

    It 'runs every container as the uid, gid and fsGroup of its manifest (non-root)' {
        foreach ($r in $Running) {
            $uid = $r.C.securityContext.runAsUser ?? $r.PodSc.runAsUser
            $gid = $r.C.securityContext.runAsGroup ?? $r.PodSc.runAsGroup
            $uid | Should -Not -BeIn @($null, '0') -Because $r.Name
            docker exec $r.Name id -u | Should -Be $uid -Because $r.Name
            docker exec $r.Name id -g | Should -Be $gid -Because $r.Name
            (docker exec $r.Name id -G) -split ' ' | Should -Contain $r.PodSc.fsGroup -Because $r.Name
        }
    }

    It 'has a read-only root filesystem in every container' {
        foreach ($r in $Running) {
            $r.C.securityContext.readOnlyRootFilesystem | Should -Be 'true' -Because $r.Name
            docker exec $r.Name sh -c 'touch /etc/probe' 2>$null
            $LASTEXITCODE | Should -Not -Be 0 -Because $r.Name
        }
    }

    It 'has no effective capabilities and no-new-privileges in every container' {
        foreach ($r in $Running) {
            $r.C.securityContext.capabilities.drop | Should -Contain 'ALL' -Because $r.Name
            $r.C.securityContext.allowPrivilegeEscalation | Should -Be 'false' -Because $r.Name
            docker exec $r.Name sh -c 'grep CapEff /proc/1/status' | Should -Match '0000000000000000$' -Because $r.Name
            docker exec $r.Name sh -c 'grep NoNewPrivs /proc/1/status' | Should -Match '1$' -Because $r.Name
        }
    }

    It 'gives no container a password in its arguments or Docker environment' {
        foreach ($c in @($Running.Name) + @($EServer, $EWebPod.Names['web'], $RServer, $RWeb)) {
            $cfg = docker inspect -f '{{json .Config.Env}} {{json .Config.Cmd}} {{json .Config.Entrypoint}}' $c
            foreach ($pw in $BDbPassword, $BAdminPassword, $ExtPassword, $EAdminPassword) {
                $cfg | Should -Not -Match ([regex]::Escape($pw)) -Because $c
            }
        }
    }

    It 'keeps passwords out of every process command line in the server and web pods' {
        foreach ($c in $BServer, $BWeb, $BAdmin, $EServer) {
            $cmdlines = Join-Output (docker exec $c sh -c "for p in /proc/[0-9]*; do tr '\0' ' ' < `$p/cmdline 2>/dev/null; echo; done")
            foreach ($pw in $BDbPassword, $BAdminPassword, $ExtPassword) {
                $cmdlines | Should -Not -Match ([regex]::Escape($pw)) -Because $c
            }
        }
    }

    It 'keeps the bundled database password out of the PostgreSQL process environment' {
        docker exec $BPg sh -c "tr '\0' '\n' < /proc/1/environ" | Should -Not -Match ([regex]::Escape($BDbPassword))
    }

    It 'binds the agent (<Port>) to the pod loopback only' -ForEach @(@{ Port = 10050 }, @{ Port = 10052 }) {
        docker exec $Client nc -z -w 3 t-zabbix-server $Port 2>$null
        $LASTEXITCODE | Should -Not -Be 0
        docker exec $BServer nc -z -w 3 127.0.0.1 $Port
        $LASTEXITCODE | Should -Be 0
    }
}

Describe 'Rendered probes' {
    It 'pass in every container of the bundled pods' {
        $r = Test-AllProbes @($BPgPod, $BSrvPod, $BWebPod)
        $r.Count | Should -BeGreaterOrEqual 13
        $r.Failed | Should -BeNullOrEmpty
    }

    It 'pass in every container of the external and certificate pods' {
        $r = Test-AllProbes @($ESrvPod, $EWebPod, $RSrvPod, $RWebPod)
        $r.Count | Should -BeGreaterOrEqual 12
        $r.Failed | Should -BeNullOrEmpty
    }

    It 'fail when the checked process is gone (snmptrapd liveness)' {
        $n = "$Id-probe-check"
        $c = $BSrvPod.Spec.containers | Where-Object { $_.name -eq 'snmptraps' }
        # Same probe, run against a container of the same image without snmptrapd.
        docker run -d --name $n --entrypoint sleep $c.image 300 | Out-Null
        $Containers.Add($n)
        docker exec $n @($c.livenessProbe.exec.command) 2>$null | Out-Null
        $LASTEXITCODE | Should -Not -Be 0
        docker rm -f $n | Out-Null
    }
}

Describe 'Bundled PostgreSQL' {
    It 'runs Zabbix as the database owner without superuser rights' {
        Invoke-BundledSql "SELECT rolsuper FROM pg_roles WHERE rolname = current_user" | Should -Be 'f'
        Invoke-BundledSql "SELECT pg_get_userbyid(datdba) FROM pg_database WHERE datname = 'zabbix'" | Should -Be 'zabbix'
        Invoke-BundledSql "COPY (SELECT 1) TO PROGRAM 'id'" | Should -Match 'permission denied|must be superuser|pg_execute_server_program'
        docker logs $BPg 2>&1 | Out-String | Should -Match 'role zabbix \(not a superuser, owner of database zabbix\): password set from the Secret'
        docker logs $BPg 2>&1 | Out-String | Should -Not -Match ([regex]::Escape($BDbPassword))
    }

    It 'stops promptly when signalled during the first start (initdb), and starts cleanly afterwards' {
        $pod = Start-RenderedPod -Rendered $Bundled -Workload 't-zabbix-postgresql' -Name b-pg-init -Alias 'b-pg-init'
        $c = $pod.Names['postgresql']
        docker kill -s TERM $c | Out-Null
        $sw = [Diagnostics.Stopwatch]::StartNew()
        Wait-Until { -not (Test-Running $c) } 45 'the container to stop' $c
        $sw.Elapsed.TotalSeconds | Should -BeLessThan 40
        $logs = docker logs $c 2>&1 | Out-String
        $logs | Should -Match 'init process complete'          # initdb finished: no half-initialised data
        docker start $c | Out-Null
        Wait-Until { Invoke-Probe $pod 'postgresql' 'readinessProbe' } 90 'the database after the restart' $c
        docker exec $c psql -X -U zabbix -d zabbix -tAc 'SELECT current_user' | Should -Be 'zabbix'
        docker rm -f $c $pod.Holder | Out-Null
    }

    It 'recovers automatically when the first start is killed during initdb' {
        $script:KillPod = Start-RenderedPod -Rendered $Bundled -Workload 't-zabbix-postgresql' -Name b-pg-kill -Alias 'b-pg-kill'
        $c = $KillPod.Names['postgresql']
        # SIGKILL as soon as initdb has written PG_VERSION (a fraction of a second in).
        docker exec $c sh -c 'i=0; until [ -s /var/lib/postgresql/18/docker/PG_VERSION ] || [ $i -ge 3000 ]; do i=$((i + 1)); sleep 0.01; done' 2>$null
        docker kill -s KILL $c | Out-Null
        $vol = @($KillPod.Claims.Values)[0]
        $state = docker run --rm -v "${vol}:/v" $AlpineImage sh -c 'ls -A /v; echo "base: $(ls /v/18/docker/base 2>/dev/null | wc -l)"; test -e /v/18/docker/global/pg_control && echo pg_control; echo "marker: $(cat /v/.zabbix-initdb-started)"' | Out-String
        $state | Should -Match '\.zabbix-initdb-started'
        $state | Should -Not -Match '\.zabbix-initdb-complete'
        Write-Host "    volume after the kill: $(($state -split "`n" | Where-Object { $_ }) -join ', ')"
        docker start $c | Out-Null
        Wait-Until { (docker logs $c 2>&1 | Out-String) -match 'first start was interrupted (during initdb|before the database was complete \(cluster \d+\)): emptying' } 30 'the recovery' $c
        Wait-Until { Invoke-Probe $KillPod 'postgresql' 'readinessProbe' } 90 'the database after the recovery' $c
        docker exec $c psql -X -U zabbix -d zabbix -tAc 'SELECT current_user' | Should -Be 'zabbix'
        docker exec $c sh -c 'test -e /var/lib/postgresql/.zabbix-initdb-complete && ! test -e /var/lib/postgresql/.zabbix-initdb-started'
        $LASTEXITCODE | Should -Be 0
    }

    It 'uses an existing complete database without the chart''s marks (older layout), and marks it' {
        $c = $KillPod.Names['postgresql']
        docker exec $c psql -X -U zabbix -d zabbix -qc 'CREATE TABLE keep_me (x int)' | Out-Null
        docker stop $c | Out-Null
        $vol = @($KillPod.Claims.Values)[0]
        docker run --rm -v "${vol}:/v" $AlpineImage rm -f /v/.zabbix-initdb-complete /v/.zabbix-initdb-started
        Assert-Native 'remove the marks'
        docker start $c | Out-Null
        Wait-Until { Invoke-Probe $KillPod 'postgresql' 'readinessProbe' } 90 'the database with the existing data' $c
        (docker logs $c 2>&1 | Out-String) | Should -Match 'using the existing database cluster in /var/lib/postgresql/18/docker'
        docker exec $c psql -X -U zabbix -d zabbix -tAc "SELECT count(*) FROM pg_tables WHERE tablename = 'keep_me'" | Should -Be '1'
        docker exec $c test -e /var/lib/postgresql/.zabbix-initdb-complete
        $LASTEXITCODE | Should -Be 0
    }

    It 'logs the error when PostgreSQL runs but the role sync cannot connect' {
        $c = $KillPod.Names['postgresql']
        try {
            docker exec $c psql -X -U postgres -d zabbix -qc 'DROP DATABASE postgres' | Out-Null
            Assert-Native 'drop the postgres database'
            docker restart $c | Out-Null
            Wait-Until { (docker logs $c 2>&1 | Out-String) -match "ERROR: PostgreSQL doesn't answer \(the pod stays unready; retrying\):.*database `"postgres`" does not exist" } 30 'the role sync error' $c
            Invoke-Probe $KillPod 'postgresql' 'readinessProbe' | Should -BeFalse
            Invoke-Probe $KillPod 'postgresql' 'livenessProbe' | Should -BeTrue
        } finally {
            docker rm -f $c $KillPod.Holder | Out-Null
        }
    }

    It 'refuses a non-empty incomplete data directory it did not create, and leaves it alone' {
        $claim = New-EmptyVolume 'b-pg-foreign-data' '70' '2775'
        docker run --rm -v "${claim}:/v" $AlpineImage sh -c 'mkdir -p /v/18/docker/base/1 && echo 18 > /v/18/docker/PG_VERSION && chown -R 70:70 /v/18 && chmod 700 /v/18/docker'
        Assert-Native 'prepare the foreign data'
        $pod = Start-RenderedPod -Rendered $Bundled -Workload 't-zabbix-postgresql' -Name b-pg-foreign -Alias 'b-pg-foreign' `
            -Claims @{ 't-zabbix-postgresql-data' = $claim }
        $c = $pod.Names['postgresql']
        Wait-Until { -not (Test-Running $c) } 30 'the container to stop' $c
        docker inspect -f '{{.State.ExitCode}}' $c | Should -Be '1'
        (docker logs $c 2>&1 | Out-String) | Should -Match 'is not empty but holds no complete database cluster'
        $left = docker run --rm -v "${claim}:/v" $AlpineImage sh -c 'ls -A /v; ls /v/18/docker /v/18/docker/base' | Out-String
        $left | Should -Match 'PG_VERSION'
        $left | Should -Not -Match '\.zabbix-initdb'
        docker rm -f $c $pod.Holder | Out-Null
    }

    Context 'first start that failed after initdb (temporary server refuses its arguments)' {
        BeforeAll {
            $script:BadArgs = Invoke-Helm @('database.bundled.args={-c,shared_buffers=notanumber}')
            $script:SysId = { param($vol) docker run --rm --user 70:70 -v "${vol}:/var/lib/postgresql" --entrypoint sh $PgImage -c 'pg_controldata "$PGDATA" | sed -n "s/^Database system identifier: *//p"' }
            # Runs the database with bad arguments on a new claim until it fails; returns the claim.
            $script:FailFirstStart = {
                param([string]$Name)
                $p = Start-RenderedPod -Rendered $BadArgs -Workload 't-zabbix-postgresql' -Name $Name -Alias $Name
                $c = $p.Names['postgresql']
                Wait-Until { -not (Test-Running $c) } 60 'the failing first start to end' $c
                docker inspect -f '{{.State.ExitCode}}' $c | Should -Not -Be '0'
                docker rm -f $c $p.Holder | Out-Null
                @($p.Claims.Values)[0]
            }
        }

        It 'empties and initialises again its own cluster (<_>)' -ForEach @('same system identifier', 'empty marker, cluster made just after it') {
            $vol = & $FailFirstStart ('b-pg-bad' + ($_ -like 'empty*' ? 'e' : ''))
            $clusterId = & $SysId $vol
            $clusterId | Should -Match '^\d+$'
            docker run --rm -v "${vol}:/v" $AlpineImage sh -c 'cat /v/.zabbix-initdb-started; test ! -e /v/.zabbix-initdb-complete' | Should -Be $clusterId
            if ($_ -like 'empty*') {
                # As if killed before the identifier was recorded (the marker keeps its time).
                docker run --rm -v "${vol}:/v" $AlpineImage sh -c 'f=/v/.zabbix-initdb-started; m=$(stat -c %Y $f); : > $f; touch -d "@$m" $f'
                Assert-Native 'empty the marker'
            }
            $pod = Start-RenderedPod -Rendered $Bundled -Workload 't-zabbix-postgresql' -Name ('b-pg-fixed' + ($_ -like 'empty*' ? 'e' : '')) -Alias ('b-pg-fixed' + ($_ -like 'empty*' ? 'e' : '')) `
                -Claims @{ 't-zabbix-postgresql-data' = $vol }
            $c = $pod.Names['postgresql']
            Wait-Until { Invoke-Probe $pod 'postgresql' 'readinessProbe' } 90 'the database after the recovery' $c
            (docker logs $c 2>&1 | Out-String) | Should -Match "interrupted before the database was complete \(cluster $clusterId\): emptying"
            docker exec $c psql -X -U zabbix -d zabbix -tAc 'SELECT current_user' | Should -Be 'zabbix'
            docker rm -f $c $pod.Holder | Out-Null
            & $SysId $vol | Should -Not -Be $clusterId
        }

        It 'leaves a different cluster put into PGDATA afterwards alone (a restore), and says how to proceed' {
            $vol = & $FailFirstStart 'b-pg-bad2'
            $marker = docker run --rm -v "${vol}:/v" $AlpineImage cat /v/.zabbix-initdb-started
            # A restore: another cluster's files in PGDATA.
            docker run --rm --user 70:70 -v "${vol}:/var/lib/postgresql" --entrypoint sh $PgImage -c 'find "$PGDATA" -mindepth 1 -delete && initdb -D "$PGDATA" >/dev/null 2>&1'
            Assert-Native 'put another cluster into PGDATA'
            $foreign = & $SysId $vol
            $foreign | Should -Not -Be $marker
            $pod = Start-RenderedPod -Rendered $Bundled -Workload 't-zabbix-postgresql' -Name b-pg-restored -Alias 'b-pg-restored' `
                -Claims @{ 't-zabbix-postgresql-data' = $vol }
            $c = $pod.Names['postgresql']
            Wait-Until { -not (Test-Running $c) } 30 'the container to stop' $c
            docker inspect -f '{{.State.ExitCode}}' $c | Should -Be '1'
            $logs = docker logs $c 2>&1 | Out-String
            $logs | Should -Match "is left from an interrupted first start, but .* holds a database cluster that start didn't make"
            $logs | Should -Match 'delete /var/lib/postgresql/\.zabbix-initdb-started'
            $logs | Should -Not -Match 'emptying'
            & $SysId $vol | Should -Be $foreign
            docker run --rm -v "${vol}:/v" $AlpineImage cat /v/.zabbix-initdb-started | Should -Be $marker
            # Same with an empty marker (killed before the identifier was recorded) written an hour
            # after this cluster was made: not that start's cluster either.
            docker run --rm -v "${vol}:/v" $AlpineImage sh -c ': > /v/.zabbix-initdb-started && touch -d "@$(( $(date +%s) + 3600 ))" /v/.zabbix-initdb-started'
            Assert-Native 'empty the marker'
            docker start $c | Out-Null
            Wait-Until { -not (Test-Running $c) } 30 'the container to stop again' $c
            docker inspect -f '{{.State.ExitCode}}' $c | Should -Be '1'
            ([regex]::Matches((docker logs $c 2>&1 | Out-String), 'is left from an interrupted first start')).Count | Should -Be 2
            & $SysId $vol | Should -Be $foreign
            # Following the advice: without the marker the cluster is used.
            docker run --rm -v "${vol}:/v" $AlpineImage rm /v/.zabbix-initdb-started
            docker start $c | Out-Null
            Wait-Until { (docker logs $c 2>&1 | Out-String) -match 'using the existing database cluster' } 30 'the cluster to be accepted' $c
            & $SysId $vol | Should -Be $foreign
            docker rm -f $c $pod.Holder | Out-Null
        }
    }

    It 'refuses a PGDATA that is the volume itself or not strictly below it (<_>)' -ForEach @('/var/lib/postgresql/.', '/var/lib/postgresql/', '/var/lib/postgresql/18/..', '/var/lib/postgresql') {
        $n = 'b-pg-path' + [array]::IndexOf(@('/var/lib/postgresql/.', '/var/lib/postgresql/', '/var/lib/postgresql/18/..', '/var/lib/postgresql'), $_)
        $pod = Start-RenderedPod -Rendered $Bundled -Workload 't-zabbix-postgresql' -Name $n -Alias $n -SetEnv @{ postgresql = @{ PGDATA = $_ } }
        $c = $pod.Names['postgresql']
        Wait-Until { -not (Test-Running $c) } 30 'the container to stop' $c
        docker inspect -f '{{.State.ExitCode}}' $c | Should -Be '1'
        (docker logs $c 2>&1 | Out-String) | Should -Match 'must be a directory below /var/lib/postgresql'
        docker rm -f $c $pod.Holder | Out-Null
    }

    It 'runs the PostgreSQL major the chart pins' {
        Invoke-BundledSql 'SHOW server_version' | Should -Match '^18\.'
    }

    It 'keeps data in the volume (PGDATA under /var/lib/postgresql/18)' {
        docker exec $BPg sh -c 'test -f /var/lib/postgresql/18/docker/PG_VERSION && cat /var/lib/postgresql/18/docker/PG_VERSION' | Should -Be '18'
    }

    It 'accepts the generated password over the network and refuses a wrong one' {
        # From the server pod, like the Zabbix containers (loopback inside the database pod is trusted).
        $psql = @('psql', '-X', '-h', 't-zabbix-postgresql', '-U', 'zabbix', '-d', 'zabbix', '-tAc', 'SELECT 1')
        docker run --rm --network "container:$($BSrvPod.Holder)" --user 1997:1995 -e "PGPASSWORD=$BDbPassword" $PgImage @psql | Should -Be '1'
        docker run --rm --network "container:$($BSrvPod.Holder)" --user 1997:1995 -e 'PGPASSWORD=wrong' $PgImage @psql 2>$null
        $LASTEXITCODE | Should -Not -Be 0
    }
}

Describe 'Database check (db init container)' {
    It 'connects in bundled mode and reports the server version' {
        $BSrvInit.Output | Should -Match 'connected: PostgreSQL 18\.\d+, TLS off'
        $BSrvInit.Output | Should -Match 'connection: zabbix@t-zabbix-postgresql:5432/zabbix'
    }

    It 'reports a missing schema on first start' {
        $BSrvInit.Output | Should -Match 'Zabbix schema not created yet'
    }

    It 'runs upgrade hooks with the connection in the environment' {
        $BSrvInit.Output | Should -Match 'running upgrade hook 10-report\.sh'
        $BSrvInit.Output | Should -Match 'hook-report: schema=false target=8\.0\.0'
        $BSrvInit.Output | Should -Match 'hook-psql: zabbix'
    }

    It 'connects to the external database over verified TLS from a URI' {
        $ESrvInit.Output | Should -Match ('connection: zbx_ext@' + [regex]::Escape($ExtHost) + ':5432/zbx_ext_db \(schema public, sslmode verify-full\)')
        $ESrvInit.Output | Should -Match 'TLS on'
        $ESrvInit.Output | Should -Match "ignoring URI parameter 'application_name'"
    }

    It 'never prints a password' {
        foreach ($o in $BSrvInit.Output, $BWebInit.Output, $ESrvInit.Output, $EWebInit.Output) {
            $o | Should -Not -Match ([regex]::Escape($BDbPassword))
            $o | Should -Not -Match ([regex]::Escape($ExtPassword))
        }
    }

    It 'writes the connection for the Zabbix containers, secrets only in 0600 files' {
        $ls = docker exec $BServer ls -l /run/zabbix-db
        (Join-Output $ls) | Should -Match '-rw-------\s.*password'
        $envFile = Join-Output (docker exec $BServer cat /run/zabbix-db/env)
        $envFile | Should -Match "DB_SERVER_HOST='t-zabbix-postgresql'"
        $envFile | Should -Match "POSTGRES_PASSWORD_FILE='/run/zabbix-db/password'"
        $envFile | Should -Match "PGSSLMODE='disable'"
        $envFile | Should -Not -Match ([regex]::Escape($BDbPassword))
        $eEnv = Join-Output (docker exec $EServer cat /run/zabbix-db/env)
        $eEnv | Should -Match 'ZBX_DBTLSCONNECT=verify_full'
        $eEnv | Should -Match 'ZBX_DB_VERIFY_HOST=true'
        $eEnv | Should -Match "ZBX_DBTLSCAFILE='/run/secrets/zabbix-db-ca/ca.crt'"
        $eEnv | Should -Match "PGSSLMODE='verify-full'"
        $eEnv | Should -Match "PGSSLROOTCERT='/run/secrets/zabbix-db-ca/ca.crt'"
        docker exec $EServer cat /run/zabbix-db/password | Should -Be $ExtPassword   # percent-decoded
    }
}

Describe 'Zabbix server (bundled)' {
    It 'created the schema once, on its first start' {
        $logs = Join-Output (docker logs $BServer 2>&1)
        ([regex]::Matches($logs, "Creating 'zabbix' schema")).Count | Should -Be 1
        Invoke-BundledSql "SELECT count(*) FROM users WHERE username = 'Admin'" | Should -Be '1'
        Invoke-BundledSql 'SELECT count(*) FROM dbversion' | Should -Be '1'
    }

    It 'runs Zabbix 8.0' {
        docker logs $BServer 2>&1 | Select-String 'Starting Zabbix Server\. Zabbix 8\.0\.' | Should -Not -BeNullOrEmpty
    }

    It 'listens on the trapper port for agents and proxies' {
        docker exec $Client nc -z -w 3 t-zabbix-server 10051
        $LASTEXITCODE | Should -Be 0
    }

    It 'can run ICMP checks with the copied fping and the pod''s sysctl' {
        $sysctl = $BSrvPod.Spec.securityContext.sysctls | Where-Object { $_.name -eq 'net.ipv4.ping_group_range' }
        $sysctl | Should -Not -BeNullOrEmpty
        (docker exec $BServer cat /proc/sys/net/ipv4/ping_group_range) -replace '\s+', ' ' | Should -Be $sysctl.value
        docker exec $BServer /opt/zabbix-fping/fping 127.0.0.1 | Should -Match 'is alive'
        Get-ProcessEnv $BServer | Should -Match '(?m)^ZBX_FPINGLOCATION=/opt/zabbix-fping/fping$'
    }

    It 'cannot ping without that sysctl (Kubernetes default "1 0")' {
        $c = $BSrvPod.Spec.containers | Where-Object { $_.name -eq 'server' }
        $out = docker run --rm --network none --sysctl 'net.ipv4.ping_group_range=1 0' --user 1997:1995 --read-only --cap-drop ALL `
            --security-opt no-new-privileges --tmpfs /tmp:rw,exec,mode=1777 --entrypoint sh $c.image `
            -c 'cp /usr/sbin/fping /tmp/fping && /tmp/fping 127.0.0.1' 2>&1
        $LASTEXITCODE | Should -Not -Be 0 -Because (Join-Output $out)
    }

    It 'turns global scripts off' {
        Get-ProcessEnv $BServer | Should -Match '(?m)^ZBX_ENABLEGLOBALSCRIPTS=0$'
    }

    It 'reaches its own agent (zabbix_get)' {
        docker exec $BServer zabbix_get -s 127.0.0.1 -k agent.hostname | Should -Be 'Zabbix server'
        docker exec $BServer zabbix_get -s 127.0.0.1 -k agent.version | Should -Match '^8\.0\.'
    }

    It 'collects data from the agent for the "Zabbix server" host' {
        $token = Get-ApiToken $BBase 'Admin' $BAdminPassword
        $token | Should -Not -BeNullOrEmpty
        $hostId = (Invoke-ZabbixApi -Base $BBase -Method 'host.get' -Token $token -Params @{
                filter = @{ host = @('Zabbix server') }; output = @('hostid') }).result[0].hostid
        $hostId | Should -Not -BeNullOrEmpty
        $script:AgentItem = $null
        Wait-Until {
            $items = (Invoke-ZabbixApi -Base $BBase -Method 'item.get' -Token $token -Params @{
                    hostids = @($hostId); search = @{ key_ = 'agent.' }; output = @('key_', 'lastvalue', 'lastclock') }).result
            $script:AgentItem = $items | Where-Object { [int64]$_.lastclock -gt 0 -and $_.key_ -in 'agent.ping', 'agent.version', 'agent.hostname' } |
                Select-Object -First 1
            [bool]$script:AgentItem
        } 300 'an agent item of "Zabbix server" to get a value' $BServer
        $AgentItem.lastvalue | Should -Not -BeNullOrEmpty
    }

    It 'starts the Java gateway on 127.0.0.1:10052 and Java pollers' {
        docker logs $BSrvPod.Names['java-gateway'] 2>&1 | Select-String 'has started' | Should -Not -BeNullOrEmpty
        docker exec $BServer sh -c "ps | grep -c '[j]ava poller'" | Should -BeGreaterThan 0
    }

    It 'receives SNMP traps and hands them to the server''s trapper' {
        docker exec $BServer sh -c "ps | grep -c '[s]nmp trapper'" | Should -BeGreaterThan 0
        # SNMPv2c trap, community "public": sysUpTime.0 = 0, snmpTrapOID.0 = 1.3.6.1.4.1.8072.2.3.0.1,
        # 1.3.6.1.4.1.8072.2.3.2.1 = "zbx-test-trap".
        function Tlv([byte]$Tag, [byte[]]$Value) { , ([byte[]](@($Tag, [byte]$Value.Length) + $Value)) }
        function Oid([int[]]$Arcs) {
            $b = [System.Collections.Generic.List[byte]]::new(); $b.Add([byte](40 * $Arcs[0] + $Arcs[1]))
            foreach ($a in $Arcs[2..($Arcs.Count - 1)]) {
                $chunk = [System.Collections.Generic.List[byte]]::new(); $chunk.Insert(0, [byte]($a -band 0x7f)); $a = $a -shr 7
                while ($a -gt 0) { $chunk.Insert(0, [byte](($a -band 0x7f) -bor 0x80)); $a = $a -shr 7 }
                $b.AddRange($chunk)
            }
            Tlv 0x06 $b.ToArray()
        }
        $vb1 = Tlv 0x30 ((Oid 1, 3, 6, 1, 2, 1, 1, 3, 0) + (Tlv 0x43 @(0)))
        $vb2 = Tlv 0x30 ((Oid 1, 3, 6, 1, 6, 3, 1, 1, 4, 1, 0) + (Oid 1, 3, 6, 1, 4, 1, 8072, 2, 3, 0, 1))
        $vb3 = Tlv 0x30 ((Oid 1, 3, 6, 1, 4, 1, 8072, 2, 3, 2, 1) + (Tlv 0x04 ([Text.Encoding]::ASCII.GetBytes('zbx-test-trap'))))
        $pdu = Tlv 0xA7 ((Tlv 0x02 @(1)) + (Tlv 0x02 @(0)) + (Tlv 0x02 @(0)) + (Tlv 0x30 ($vb1 + $vb2 + $vb3)))
        $msg = Tlv 0x30 ((Tlv 0x02 @(1)) + (Tlv 0x04 ([Text.Encoding]::ASCII.GetBytes('public'))) + $pdu)
        $hex = ($msg | ForEach-Object { '\x{0:x2}' -f $_ }) -join ''
        Wait-Until {
            docker exec -e "HEX=$hex" $Client sh -c 'printf "$HEX" | nc -u -w 1 t-zabbix-server 1162' 2>$null | Out-Null
            $log = docker exec $BServer sh -c 'cat /var/lib/zabbix/snmptraps/snmptraps.log 2>/dev/null'
            (Join-Output $log) -match 'zbx-test-trap'
        } 30 'the trap in the server''s trap file' $BSrvPod.Names['snmptraps']
        $log = Join-Output (docker exec $BServer cat /var/lib/zabbix/snmptraps/snmptraps.log)
        $log | Should -Match 'ZBXTRAP'
    }

    It 'keeps the trap file in memory, limited to snmptraps.sizeLimit' {
        $vol = $BSrvPod.Spec.volumes | Where-Object { $_.name -eq 'snmptraps' }
        $vol.emptyDir.medium | Should -Be 'Memory'
        $vol.emptyDir.sizeLimit | Should -Be '64Mi'
    }
}

Describe 'Web frontend and API (bundled)' {
    It 'answers apiinfo.version with 8.0' {
        (Invoke-ZabbixApi -Base $BBase -Method 'apiinfo.version').result | Should -Match '^8\.0\.'
    }

    It 'set the Admin password from the Secret' {
        docker logs $BAdmin 2>&1 | Select-String 'Admin password set from the Secret' | Should -Not -BeNullOrEmpty
        Invoke-BundledSql "SELECT passwd FROM users WHERE username = 'Admin'" |
            Should -Not -Be '$2y$10$92nDno4n0Zm7Ej7Jfsz8WukBfgSS/U0QkIuu8WkJPihXBb2A1UrEK'
    }

    It 'logs in with the configured Admin password (API)' {
        Get-ApiToken $BBase 'Admin' $BAdminPassword | Should -Match '^[0-9a-f]{32}$'
    }

    It 'logs in with the configured Admin password (web form)' {
        Invoke-WebLogin $BBase 'Admin' $BAdminPassword | Should -Match '^302 .*action=dashboard\.view'
    }

    It 'refuses Admin / zabbix (<Via>)' -ForEach @(@{ Via = 'API' }, @{ Via = 'web form' }) {
        if ($Via -eq 'API') {
            $r = Invoke-ZabbixApi -Base $BBase -Method 'user.login' -Params @{ username = 'Admin'; password = 'zabbix' }
            $r.result | Should -BeNullOrEmpty
            $r.error.data | Should -Match 'Incorrect user name or password'
        } else {
            Invoke-WebLogin $BBase 'Admin' 'zabbix' | Should -Match '^200'
        }
    }

    It 'never logs the Admin password' {
        foreach ($c in $BAdmin, $BWeb, $EAdmin) {
            $logs = docker logs $c 2>&1 | Out-String
            $logs | Should -Not -Match ([regex]::Escape($BAdminPassword))
            $logs | Should -Not -Match ([regex]::Escape($EAdminPassword))
        }
    }

    It 'serves PHP-FPM /status only on the pod loopback, /ping to everyone' {
        $code = { param($c, $u) docker exec $c curl -s -o /dev/null -w '%{http_code}' -m 10 $u }
        & $code $Client 'http://t-zabbix-web:8080/status' | Should -Be '403'
        & $code $Client 'http://t-zabbix-web:8080/status?full' | Should -Be '403'
        & $code $Client 'http://t-zabbix-web:8080/ping' | Should -Be '200'
        & $code $BWeb 'http://127.0.0.1:8080/status' | Should -Be '200'
        $BWebPod.Init['web-config'].Output | Should -Match '/status limited to localhost'
    }

    It 'does nothing once the password was changed (no failed logins on Admin)' {
        $before = Invoke-BundledSql "SELECT attempt_failed FROM users WHERE username = 'Admin'"
        $r = Invoke-InitAgain $BWebPod 'db'
        $r.ExitCode | Should -Be 0
        $r.Output | Should -Match 'Admin password: custom'
        docker restart $BAdmin | Out-Null
        Wait-Ready $BWebPod 'admin-password' 60
        (docker logs --since 1m $BAdmin 2>&1 | Out-String) | Should -Match 'nothing to do'
        Invoke-BundledSql "SELECT attempt_failed FROM users WHERE username = 'Admin'" | Should -Be $before
    }

    It 'replaces the password again when it is reset to the default (running container)' {
        $default = '$2y$10$92nDno4n0Zm7Ej7Jfsz8WukBfgSS/U0QkIuu8WkJPihXBb2A1UrEK'
        $since = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        Invoke-BundledSql "UPDATE users SET passwd = '$default' WHERE username = 'Admin'" | Out-Null
        # The container re-checks every 30 s; the unready window is short, so follow its log.
        Wait-Until { (docker logs --since $since $BAdmin 2>&1 | Out-String) -match '(?s)default password again: not ready.*Admin password set from the Secret' } 60 'the password to be replaced again' $BAdmin
        Wait-Ready $BWebPod 'admin-password' 30
        Get-ApiToken $BBase 'Admin' 'zabbix' | Should -BeNullOrEmpty
        Get-ApiToken $BBase 'Admin' $BAdminPassword | Should -Match '^[0-9a-f]{32}$'
    }

    It 'stays unready while Admin is blocked by failed logins, then replaces the default password' {
        $default = '$2y$10$92nDno4n0Zm7Ej7Jfsz8WukBfgSS/U0QkIuu8WkJPihXBb2A1UrEK'
        docker stop -t 2 $BAdmin | Out-Null
        Invoke-BundledSql "UPDATE users SET passwd = '$default', attempt_failed = 0 WHERE username = 'Admin'" | Out-Null
        # Five wrong logins block Admin (login_attempts 5, login_block 30s by default).
        1..5 | ForEach-Object { Get-ApiToken $BBase 'Admin' 'wrong-password' | Out-Null }
        $r = Invoke-ZabbixApi -Base $BBase -Method 'user.login' -Params @{ username = 'Admin'; password = 'zabbix' }
        $r.result | Should -BeNullOrEmpty
        $r.error.data | Should -Match 'temporarily blocked'
        $since = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        docker start $BAdmin | Out-Null
        # Not ready while blocked (the API's error looks like "wrong password").
        foreach ($i in 1..6) {
            Start-Sleep -Seconds 3
            Invoke-Probe $BWebPod 'admin-password' 'readinessProbe' | Should -BeFalse -Because "check $i, while Admin is blocked"
        }
        (docker logs --since $since $BAdmin 2>&1 | Out-String) | Should -Match 'refused Admin/zabbix .*retrying'
        (docker logs --since $since $BAdmin 2>&1 | Out-String) | Should -Not -Match 'nothing to do'
        Wait-Ready $BWebPod 'admin-password' 90
        (docker logs --since $since $BAdmin 2>&1 | Out-String) | Should -Match 'Admin password set from the Secret'
        # Its own Admin session was logged out: no active Admin session from since it started.
        Invoke-BundledSql "SELECT count(*) FROM sessions s JOIN users u USING (userid) WHERE u.username = 'Admin' AND s.status = 0 AND s.lastaccess >= $since" |
            Should -Be '0'
        Invoke-BundledSql "SELECT count(*) FROM sessions s JOIN users u USING (userid) WHERE u.username = 'Admin' AND s.lastaccess >= $since" |
            Should -BeGreaterThan 0   # (it did have one)
        (docker logs --since $since $BAdmin 2>&1 | Out-String) | Should -Not -Match 'could not log out'
        Get-ApiToken $BBase 'Admin' 'zabbix' | Should -BeNullOrEmpty
        Get-ApiToken $BBase 'Admin' $BAdminPassword | Should -Match '^[0-9a-f]{32}$'
        Invoke-BundledSql "SELECT passwd FROM users WHERE username = 'Admin'" | Should -Not -Be $default
    }

    It 'lets only one of several web pods try Admin/zabbix (advisory lock, no failed logins)' {
        $default = '$2y$10$92nDno4n0Zm7Ej7Jfsz8WukBfgSS/U0QkIuu8WkJPihXBb2A1UrEK'
        docker stop -t 2 $BAdmin | Out-Null
        Invoke-BundledSql "UPDATE users SET passwd = '$default', attempt_failed = 0 WHERE username = 'Admin'" | Out-Null
        # Three more copies of the container (as more web replicas would run), started together.
        $copies = foreach ($i in 1..3) { "$Id-b-web-admin-copy$i" }
        foreach ($n in $copies) { $Containers.Add($n) }
        $since = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        docker start $BAdmin | Out-Null
        foreach ($n in $copies) { docker run -d --name $n @($BWebPod.Args['admin-password']) | Out-Null }
        $all = @($BAdmin) + $copies
        Wait-Until {
            @($all | Where-Object { docker exec $_ test -e /tmp/done 2>$null; $LASTEXITCODE -eq 0 }).Count -eq $all.Count
        } 90 'all copies to be ready' $BAdmin
        $set = @($all | Where-Object { (docker logs --since $since $_ 2>&1 | Out-String) -match 'Admin password set from the Secret' })
        $set.Count | Should -Be 1
        Invoke-BundledSql "SELECT attempt_failed FROM users WHERE username = 'Admin'" | Should -Be '0'
        Get-ApiToken $BBase 'Admin' $BAdminPassword | Should -Match '^[0-9a-f]{32}$'
        docker rm -f @copies | Out-Null
    }

    It 'reads the Admin state despite connection warnings (stale collation version)' {
        $su = { param($q) Join-Output (docker exec $BPg psql -X -q -tA -U postgres -d postgres -c $q 2>&1) }
        $old = & $su "SELECT coalesce(quote_literal(datcollversion), 'NULL') FROM pg_database WHERE datname = 'zabbix'"
        & $su "UPDATE pg_database SET datcollversion = '0.0' WHERE datname = 'zabbix'" | Out-Null
        try {
            (Join-Output (docker exec $BPg psql -X -U zabbix -d zabbix -h 127.0.0.1 -tAc 'SELECT 1' 2>&1)) | Should -Match 'WARNING: .*collation version'
            $since = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
            docker restart $BAdmin | Out-Null
            Wait-Ready $BWebPod 'admin-password' 60
            $logs = docker logs --since $since $BAdmin 2>&1 | Out-String
            $logs | Should -Match 'nothing to do'
            $logs | Should -Not -Match 'waiting for the Zabbix server|cannot read'
            $r = Invoke-InitAgain $BWebPod 'db'
            $r.ExitCode | Should -Be 0 -Because $r.Output
            $r.Output | Should -Match 'Admin password: custom'
            $r.Output | Should -Match 'Zabbix schema present'
        } finally {
            & $su "UPDATE pg_database SET datcollversion = $old WHERE datname = 'zabbix'" | Out-Null
        }
    }
}

Describe 'Node agent setup Job (bundled)' {
    # The post-install/post-upgrade Job of nodeAgent, run like its manifest against the bundled
    # stack's API (the frontend's Service is the web pod's alias here, port 8080).
    BeforeAll {
        $script:NaSet = @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/24}')
        # A server without an autoregistration PSK, whatever ran before.
        Reset-ArPsk
        # The generated PSK of one render, for every run below: in a cluster the Secret keeps
        # it (lookup), while helm template generates a new key on every render, which the Job
        # would (rightly) refuse as another key for the recorded identity.
        $script:NaPsk = Get-SecretData (Invoke-Helm $NaSet).Docs 't-zabbix-node-agent-psk'
        # Runs the rendered Job's pod to completion. Returns exit code and log. -Env and -Extra:
        # more environment and docker run arguments for the container (tests only).
        function Invoke-SetupJob([string[]]$Set = @(), [string]$Name = 'setup', [hashtable]$Sources = @{}, [string]$ApiUrl = "$BBase/api_jsonrpc.php", [string]$Timeout = '60',
            [hashtable]$Env = @{}, [string[]]$Extra = @()) {
            $r = Invoke-Helm ($NaSet + $Set)
            if ($r.ExitCode -ne 0) { throw "helm template failed: $($r.Text)" }
            $src = @{ 't-zabbix-admin' = @{ password = $BAdminPassword }; 't-zabbix-node-agent-psk' = $NaPsk }
            foreach ($k in $Sources.Keys) { $src[$k] = $Sources[$k] }
            $setEnv = @{ ZBX_API_URL = $ApiUrl; ZBX_SETUP_TIMEOUT = $Timeout }
            foreach ($k in $Env.Keys) { $setEnv[$k] = $Env[$k] }
            $pod = Start-RenderedPod -Rendered $r -Workload 't-zabbix-node-agent-setup' -Name "$Name-$([guid]::NewGuid().ToString('N').Substring(0, 6))" `
                -Sources $src -SetEnv @{ setup = $setEnv } -Extra @{ setup = $Extra }
            $c = $pod.Names['setup']
            $code = docker wait $c
            [pscustomobject]@{ ExitCode = [int](Join-Output $code); Log = (Join-Output (docker logs $c 2>&1)); Rendered = $r }
        }
        $activeSessions = "SELECT count(*) FROM sessions s JOIN users u ON u.userid = s.userid WHERE u.username = 'Admin' AND s.status = 0"
        $script:SessionsBefore = Invoke-BundledSql $activeSessions
        $script:Setup1 = Invoke-SetupJob
        $script:Setup2 = Invoke-SetupJob
        $script:SessionsAfter = Invoke-BundledSql $activeSessions
        $script:NaToken = Get-ApiToken $BBase 'Admin' $BAdminPassword
    }

    It 'configures Zabbix and exits 0' {
        $Setup1.ExitCode | Should -Be 0 -Because $Setup1.Log
        $Setup1.Log | Should -Match 'created host group "Kubernetes nodes"'
        $Setup1.Log | Should -Match 'created autoregistration action "k8s node agents \(t\)"'
        $Setup1.Log | Should -Match 'autoregistration accepts PSK'
        $Setup1.Log | Should -Match 'recorded the PSK \(identity and the key''s SHA-256\) in the global macro \{\$K8S\.NODE\.AUTOREG\.PSK\.IDENTITY\}'
        $Setup1.Log | Should -Not -Match 'takeOverPsk'   # a server without a PSK needs no takeOverPsk
    }

    It 'creates the host group and the action once (second run updates in place)' {
        $Setup2.ExitCode | Should -Be 0 -Because $Setup2.Log
        $Setup2.Log | Should -Match 'host group "Kubernetes nodes" exists'
        $Setup2.Log | Should -Match 'updated autoregistration action'
        @((Invoke-ZabbixApi -Base $BBase -Method 'hostgroup.get' -Token $NaToken -Params @{ filter = @{ name = @('Kubernetes nodes') } }).result).Count | Should -Be 1
        @((Invoke-ZabbixApi -Base $BBase -Method 'action.get' -Token $NaToken -Params @{ filter = @{ name = @('k8s node agents (t)') } }).result).Count | Should -Be 1
    }

    It 'matches the host metadata and adds the host, its group and the template' {
        $a = (Invoke-ZabbixApi -Base $BBase -Method 'action.get' -Token $NaToken -Params @{
            filter = @{ name = @('k8s node agents (t)') }; selectFilter = 'extend'; selectOperations = 'extend' }).result[0]
        $a.eventsource | Should -Be '2'
        $a.status | Should -Be '0'
        $cond = @($a.filter.conditions)
        $cond.Count | Should -Be 1
        $cond[0].conditiontype | Should -Be '24'
        $cond[0].operator | Should -Be '2'
        $cond[0].value | Should -Be 'k8s-node'
        @($a.operations | ForEach-Object { $_.operationtype } | Sort-Object) -join ',' | Should -Be '2,4,6'
        $gid = (Invoke-ZabbixApi -Base $BBase -Method 'hostgroup.get' -Token $NaToken -Params @{ filter = @{ name = @('Kubernetes nodes') } }).result[0].groupid
        ($a.operations | Where-Object { $_.operationtype -eq '4' }).opgroup[0].groupid | Should -Be $gid
        $tid = (Invoke-ZabbixApi -Base $BBase -Method 'template.get' -Token $NaToken -Params @{ filter = @{ host = @('Linux by Zabbix agent active') } }).result[0].templateid
        ($a.operations | Where-Object { $_.operationtype -eq '6' }).optemplate[0].templateid | Should -Be $tid
    }

    It 'sets the autoregistration PSK and keeps unencrypted autoregistration as it was' {
        $ar = (Invoke-ZabbixApi -Base $BBase -Method 'autoregistration.get' -Token $NaToken -Params @{ output = 'extend' }).result
        $ar.tls_accept | Should -Be '3'   # 1 (unencrypted, the default) + 2 (PSK)
        $NaPsk['psk'] | Should -Match '^[0-9a-f]{64}$'
        Get-ArPsk | Should -Be "3 $($NaPsk['identity']) $($NaPsk['psk'])"
    }

    It 'records the PSK identity and the key''s SHA-256 (not the key), and a second run with the same PSK passes' {
        Get-ArMarker | Should -Be 't-zabbix-node-agent'
        Get-ArMarkerHash | Should -Be (Get-KeyHash $NaPsk['psk'])
        Invoke-BundledSql "SELECT count(*) FROM globalmacro WHERE description LIKE '%$($NaPsk['psk'])%' OR value LIKE '%$($NaPsk['psk'])%'" | Should -Be '0'
        $Setup2.Log | Should -Match 'the autoregistration PSK \(identity and key\) matches the one recorded in \{\$K8S\.NODE\.AUTOREG\.PSK\.IDENTITY\}'
        $Setup2.Log | Should -Not -Match 'recorded the PSK'
    }

    It 'refuses to replace the autoregistration PSK with another identity (another cluster), changing nothing' {
        # As a second release with its own PSK (e.g. a remote cluster's existingSecret) would.
        $before = Get-ArPsk
        $other = @{ identity = 'other-cluster'; psk = ('ef' * 32) }
        $r = Invoke-SetupJob @('nodeAgent.psk.existingSecret=t-other-psk', 'nodeAgent.hostGroup=Other cluster nodes') 'setup-other-id' @{ 't-other-psk' = $other }
        $r.ExitCode | Should -Not -Be 0
        $r.Log | Should -Match 'was set with the identity "t-zabbix-node-agent" \(recorded in the global macro \{\$K8S\.NODE\.AUTOREG\.PSK\.IDENTITY\}\), and this release''s PSK has the identity "other-cluster"'
        $r.Log | Should -Match 'Use one shared nodeAgent\.psk\.existingSecret'
        $r.Log | Should -Match 'Nothing was changed'
        $r.Log | Should -Not -Match $other['psk']
        Get-ArPsk | Should -Be $before
        Get-ArMarker | Should -Be 't-zabbix-node-agent'
        Get-ArMarkerHash | Should -Be (Get-KeyHash $NaPsk['psk'])
        # Refused before anything changed: no group.
        (Invoke-ZabbixApi -Base $BBase -Method 'hostgroup.get' -Token $NaToken -Params @{ filter = @{ name = @('Other cluster nodes') } }).result | Should -BeNullOrEmpty
    }

    It 'refuses to replace the autoregistration PSK with the same identity and another key, changing nothing' {
        $before = Get-ArPsk
        $other = @{ identity = $NaPsk['identity']; psk = ('12' * 32) }
        $r = Invoke-SetupJob @('nodeAgent.hostGroup=Other key nodes') 'setup-other-key' @{ 't-zabbix-node-agent-psk' = $other }
        $r.ExitCode | Should -Not -Be 0
        $r.Log | Should -Match 'has the identity "t-zabbix-node-agent", like this release''s, but another key \(the SHA-256 recorded in the global macro'
        $r.Log | Should -Match 'set nodeAgent\.autoregistration\.rotatePsk=true for one upgrade'
        $r.Log | Should -Not -Match '[0-9a-f]{32}'   # neither key nor hash
        Get-ArPsk | Should -Be $before
        Get-ArMarkerHash | Should -Be (Get-KeyHash $NaPsk['psk'])
        (Invoke-ZabbixApi -Base $BBase -Method 'hostgroup.get' -Token $NaToken -Params @{ filter = @{ name = @('Other key nodes') } }).result | Should -BeNullOrEmpty
    }

    It 'replaces the recorded PSK with rotatePsk (and back)' {
        $new = @{ identity = 'rotated-identity'; psk = ('34' * 32) }
        $r = Invoke-SetupJob @('nodeAgent.autoregistration.rotatePsk=true') 'setup-rotate' @{ 't-zabbix-node-agent-psk' = $new }
        $r.ExitCode | Should -Be 0 -Because $r.Log
        $r.Log | Should -Match 'NOTE: nodeAgent\.autoregistration\.rotatePsk: the PSK recorded in .+ \(identity "t-zabbix-node-agent"\) is replaced with this release''s \(identity "rotated-identity"\)'
        $r.Log | Should -Match 'recorded this release''s PSK .+ \(rotatePsk\)'
        Get-ArPsk | Should -Be "3 rotated-identity $($new['psk'])"
        Get-ArMarker | Should -Be 'rotated-identity'
        Get-ArMarkerHash | Should -Be (Get-KeyHash $new['psk'])
        @(Invoke-BundledSql "SELECT macro FROM globalmacro WHERE macro = '$ArMarker'").Count | Should -Be 1
        # Back to this Describe's PSK (the same identity, another key).
        $back = Invoke-SetupJob @('nodeAgent.autoregistration.rotatePsk=true') 'setup-rotate-back'
        $back.ExitCode | Should -Be 0 -Because $back.Log
        Get-ArPsk | Should -Be "3 $($NaPsk['identity']) $($NaPsk['psk'])"
        Get-ArMarker | Should -Be $NaPsk['identity']
        Get-ArMarkerHash | Should -Be (Get-KeyHash $NaPsk['psk'])
        # With the same PSK, rotatePsk changes nothing.
        $same = Invoke-SetupJob @('nodeAgent.autoregistration.rotatePsk=true') 'setup-rotate-same'
        $same.ExitCode | Should -Be 0 -Because $same.Log
        $same.Log | Should -Match 'the autoregistration PSK \(identity and key\) matches'
        $same.Log | Should -Not -Match 'rotatePsk'
    }

    It 'never logs the password, the token or the PSK' {
        foreach ($s in $Setup1, $Setup2) {
            $s.Log | Should -Not -Match ([regex]::Escape($BAdminPassword))
            $s.Log | Should -Not -Match ([regex]::Escape($NaPsk['psk']))
            $s.Log | Should -Not -Match '[0-9a-f]{32}'   # API session tokens, the key's hash
        }
    }

    It 'logs out its API session' {
        $SessionsAfter | Should -Be $SessionsBefore
    }

    It 'fails clearly on a missing template, and leaves the action as it was' {
        $r = Invoke-SetupJob @('nodeAgent.templates={Linux by Zabbix agent active,No such template}') 'setup-bad'
        $r.ExitCode | Should -Not -Be 0
        $r.Log | Should -Match 'template\(s\) not found: "No such template"'
        $a = (Invoke-ZabbixApi -Base $BBase -Method 'action.get' -Token $NaToken -Params @{ filter = @{ name = @('k8s node agents (t)') }; selectOperations = 'extend' }).result[0]
        @(($a.operations | Where-Object { $_.operationtype -eq '6' }).optemplate).Count | Should -Be 1
    }

    It 'fails clearly when the Admin password is wrong (one login attempt)' {
        $r = Invoke-Helm $NaSet
        $pod = Start-RenderedPod -Rendered $r -Workload 't-zabbix-node-agent-setup' -Name 'setup-pw' `
            -Sources @{ 't-zabbix-admin' = @{ password = 'Wrong-Password-1' } } `
            -SetEnv @{ setup = @{ ZBX_API_URL = "$BBase/api_jsonrpc.php"; ZBX_SETUP_TIMEOUT = '60' } }
        $code = Join-Output (docker wait $pod.Names['setup'])
        $log = Join-Output (docker logs $pod.Names['setup'] 2>&1)
        [int]$code | Should -Not -Be 0
        $log | Should -Match 'refused the Admin login'
        $log | Should -Not -Match 'Wrong-Password-1'
        # One failed login only; reset the counter so later tests start clean.
        Invoke-BundledSql "SELECT attempt_failed FROM users WHERE username = 'Admin'" | Should -Be '1'
        Invoke-BundledSql "UPDATE users SET attempt_failed = 0 WHERE username = 'Admin'" | Out-Null
    }

    Context 'API token (nodeAgent.autoregistration.apiTokenSecret)' {
        BeforeAll {
            # A real API token of Admin, made over the bundled stack's API.
            $admin = (Invoke-ZabbixApi -Base $BBase -Method 'user.get' -Token $NaToken -Params @{ filter = @{ username = @('Admin') }; output = @('userid') }).result[0].userid
            $created = Invoke-ZabbixApi -Base $BBase -Method 'token.create' -Token $NaToken -Params @{ name = 'node-agent-setup test'; userid = $admin }
            $script:ApiTokenId = $created.result.tokenids[0]
            if (-not $ApiTokenId) { throw "token.create failed: $($created | ConvertTo-Json -Compress -Depth 5)" }
            $script:ApiToken = (Invoke-ZabbixApi -Base $BBase -Method 'token.generate' -Token $NaToken -Params @($ApiTokenId)).result[0].token
            $script:TokenSet = @('nodeAgent.autoregistration.apiTokenSecret.name=t-api-token')
            $script:SessionsBeforeToken = Invoke-BundledSql $activeSessions
            # With a trailing newline, as a Secret made from a file often has.
            $script:TokenRun = Invoke-SetupJob $TokenSet 'setup-token' @{ 't-api-token' = @{ token = "$ApiToken`n" } }
            $script:SessionsAfterToken = Invoke-BundledSql $activeSessions
        }

        It 'configures Zabbix with the token, without signing in or the admin Secret' {
            $TokenRun.ExitCode | Should -Be 0 -Because $TokenRun.Log
            $TokenRun.Log | Should -Match 'using the API token from the Secret'
            $TokenRun.Log | Should -Not -Match 'signed in as Admin'
            $TokenRun.Log | Should -Match 'updated autoregistration action "k8s node agents \(t\)"'
            @((Get-Manifest $TokenRun.Rendered.Docs 'Job' 't-zabbix-node-agent-setup').spec.template.spec.volumes | Where-Object { $_.name -eq 'admin' }).Count | Should -Be 0
            @((Invoke-ZabbixApi -Base $BBase -Method 'action.get' -Token $NaToken -Params @{ filter = @{ name = @('k8s node agents (t)') } }).result).Count | Should -Be 1
            $SessionsAfterToken | Should -Be $SessionsBeforeToken   # no login, nothing to log out
            $TokenRun.Log | Should -Not -Match ([regex]::Escape($ApiToken))
        }

        It 'doesn''t need the Admin password (a wrong admin Secret doesn''t matter)' {
            $r = Invoke-SetupJob $TokenSet 'setup-token-pw' @{ 't-api-token' = @{ token = $ApiToken }; 't-zabbix-admin' = @{ password = 'Not-The-Password-9' } }
            $r.ExitCode | Should -Be 0 -Because $r.Log
            Invoke-BundledSql "SELECT attempt_failed FROM users WHERE username = 'Admin'" | Should -Be '0'
        }

        It 'fails clearly on a refused token, without an Admin login' {
            $r = Invoke-SetupJob $TokenSet 'setup-token-bad' @{ 't-api-token' = @{ token = ('0' * 64) } }
            $r.ExitCode | Should -Not -Be 0
            $r.Log | Should -Match 'the API refused the API token \(.+\)\. nodeAgent\.autoregistration\.apiTokenSecret must hold'
            $r.Log | Should -Not -Match '0{64}'
            Invoke-BundledSql "SELECT attempt_failed FROM users WHERE username = 'Admin'" | Should -Be '0'
        }

        AfterAll {
            if ($ApiTokenId) { Invoke-ZabbixApi -Base $BBase -Method 'token.delete' -Token $NaToken -Params @($ApiTokenId) | Out-Null }
        }
    }

    Context 'an autoregistration PSK that no setup Job recorded (takeOverPsk)' {
        # E.g. set by hand in the UI before the chart's node agents.
        BeforeAll {
            Remove-ArMarker
            Invoke-BundledSql "UPDATE settings SET value_int = 3 WHERE name = 'autoreg_tls_accept'; UPDATE config_autoreg_tls SET tls_psk_identity = 'hand-set', tls_psk = '$('56' * 32)'" | Out-Null
            $script:HandPsk = Get-ArPsk
            $script:Unmarked = Invoke-SetupJob @('nodeAgent.hostGroup=Takeover nodes') 'setup-unmarked'
            $script:AfterUnmarked = Get-ArPsk
            $script:MarkerAfterUnmarked = Get-ArMarker
            $script:TakeOver = Invoke-SetupJob @('nodeAgent.autoregistration.takeOverPsk=true') 'setup-takeover'
        }

        It 'refuses to replace it, changing nothing' {
            $Unmarked.ExitCode | Should -Not -Be 0
            $Unmarked.Log | Should -Match 'already has an autoregistration PSK \(Administration > General > Autoregistration\), but no global macro \{\$K8S\.NODE\.AUTOREG\.PSK\.IDENTITY\} records which'
            $Unmarked.Log | Should -Match 'set nodeAgent\.autoregistration\.takeOverPsk=true \(or create the macro by hand'
            $Unmarked.Log | Should -Match 'Nothing was changed'
            $HandPsk | Should -Be "3 hand-set $('56' * 32)"
            $AfterUnmarked | Should -Be $HandPsk
            $MarkerAfterUnmarked | Should -BeNullOrEmpty
            (Invoke-ZabbixApi -Base $BBase -Method 'hostgroup.get' -Token $NaToken -Params @{ filter = @{ name = @('Takeover nodes') } }).result | Should -BeNullOrEmpty
        }

        It 'replaces it with takeOverPsk, and records it' {
            $TakeOver.ExitCode | Should -Be 0 -Because $TakeOver.Log
            $TakeOver.Log | Should -Match 'NOTE: nodeAgent\.autoregistration\.takeOverPsk: the autoregistration PSK set before, not by this chart'
            $TakeOver.Log | Should -Match 'recorded the PSK \(identity and the key''s SHA-256\)'
            Get-ArPsk | Should -Be "3 $($NaPsk['identity']) $($NaPsk['psk'])"
            Get-ArMarker | Should -Be $NaPsk['identity']
            Get-ArMarkerHash | Should -Be (Get-KeyHash $NaPsk['psk'])
        }

        It 'needs neither on a server without an autoregistration PSK' {
            Reset-ArPsk
            $r = Invoke-SetupJob @() 'setup-fresh'
            $r.ExitCode | Should -Be 0 -Because $r.Log
            $r.Log | Should -Match 'recorded the PSK \(identity and the key''s SHA-256\)'
            Get-ArPsk | Should -Be "3 $($NaPsk['identity']) $($NaPsk['psk'])"
        }
    }

    Context 'two runs at once (the record is the lock)' {
        # Another run (another release installed at the same time) records its PSK between this
        # run's read of the record and its own create. The test puts a stand-in curl first in the
        # Job's PATH (a test-only volume, nothing of the chart): when the script is about to
        # create the record, it first creates it as the other run would, then runs the real curl.
        BeforeAll {
            $script:Shim = @'
#!/bin/sh
# Test stand-in for curl: the other run's usermacro.createglobal, once, just before the script's.
for a; do case $a in @*) last=${a#@} ;; esac; done
if [ -n "${last:-}" ] && grep -q '"method":"usermacro.createglobal"' "$last" 2>/dev/null && [ ! -e /tmp/shim-raced ]; then
    : > /tmp/shim-raced
    /usr/bin/curl -sS -o /dev/null -H 'Content-Type: application/json-rpc' -H @/shim/auth --data-binary @/shim/race.json "$ZBX_API_URL"
fi
exec /usr/bin/curl "$@"
'@
            function Invoke-RacedSetupJob([string]$Identity, [string]$Key, [string[]]$Set, [string]$Name) {
                $race = @{ jsonrpc = '2.0'; method = 'usermacro.createglobal'; id = 1
                    params = @{ macro = $ArMarker; value = $Identity; description = "Another run: sha256:$(Get-KeyHash $Key)" } } | ConvertTo-Json -Compress
                $vol = New-SourceVolume "$Name-shim" @{ curl = $Shim; 'race.json' = $race; auth = "Authorization: Bearer $NaToken`n" } @{ defaultMode = '0555' } '0'
                Invoke-SetupJob $Set $Name -Env @{ PATH = '/shim:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin' } -Extra @('-v', "${vol}:/shim:ro")
            }
        }

        It 'refuses when the other run recorded another PSK, changing nothing' {
            Reset-ArPsk
            $before = Get-ArPsk
            $r = Invoke-RacedSetupJob 'racer' ('78' * 32) @('nodeAgent.hostGroup=Race nodes') 'setup-race'
            $r.ExitCode | Should -Not -Be 0
            $r.Log | Should -Match 'another run \(another release installed at the same time\?\) recorded a PSK in .+ after this run had read it'
            $r.Log | Should -Match 'was set with the identity "racer" .+ Nothing was changed'
            Get-ArPsk | Should -Be $before
            Get-ArMarker | Should -Be 'racer'
            (Invoke-ZabbixApi -Base $BBase -Method 'hostgroup.get' -Token $NaToken -Params @{ filter = @{ name = @('Race nodes') } }).result | Should -BeNullOrEmpty
        }

        It 'goes on when the other run recorded the same PSK' {
            Reset-ArPsk
            $r = Invoke-RacedSetupJob $NaPsk['identity'] $NaPsk['psk'] @() 'setup-race-same'
            $r.ExitCode | Should -Be 0 -Because $r.Log
            $r.Log | Should -Match 'another run recorded the same PSK in .+ just now: going on'
            Get-ArPsk | Should -Be "3 $($NaPsk['identity']) $($NaPsk['psk'])"
            @(Invoke-BundledSql "SELECT macro FROM globalmacro WHERE macro = '$ArMarker'").Count | Should -Be 1
        }
    }

    It 'registers a node agent with PSK although the identity file ends with a newline' {
        # The setup Job and the DaemonSet's agent container (its rendered command, args, env and
        # probe) read the same identity file with a trailing newline: both must drop it, or the
        # TLS handshake fails and the node never registers.
        $psk = @{ identity = "na-psk-identity`n"; psk = ('ab' * 32) }
        $set = @('nodeAgent.psk.existingSecret=t-known-psk')
        # Another PSK than the earlier runs': as an administrator would, record it by hand (the
        # README's alternative to takeOverPsk: identity and the key's SHA-256), so it may take
        # over (the refusals are tested above).
        Remove-ArMarker
        $m = Invoke-ZabbixApi -Base $BBase -Method 'usermacro.createglobal' -Token $NaToken -Params @{ macro = $ArMarker; value = 'na-psk-identity'; description = "By hand: sha256:$(Get-KeyHash $psk['psk'])" }
        $m.result | Should -Not -BeNullOrEmpty -Because ($m | ConvertTo-Json -Compress -Depth 5)
        $r = Invoke-SetupJob $set 'setup-known-psk' @{ 't-known-psk' = $psk }
        $r.ExitCode | Should -Be 0 -Because $r.Log
        Invoke-BundledSql 'SELECT tls_psk_identity FROM config_autoreg_tls' | Should -Be 'na-psk-identity'
        $r.Log | Should -Match 'the autoregistration PSK \(identity and key\) matches'
        Get-ArMarker | Should -Be 'na-psk-identity'   # without the newline, as set
        $ds = Get-Manifest $r.Rendered.Docs 'DaemonSet' 't-zabbix-node-agent'
        $c = (Get-ContainerSpec $ds 'agent').Container
        $vol = New-SourceVolume 'na-psk' $psk ($ds.spec.template.spec.volumes | Where-Object { $_.name -eq 'psk' }).secret $ds.spec.template.spec.securityContext.fsGroup
        $user = "$($ds.spec.template.spec.securityContext.runAsUser):$($ds.spec.template.spec.securityContext.runAsGroup)"
        # /etc/zabbix as in the pod: an emptyDir (mode 0777) the init container fills with the
        # image's files, run as the agent's own user (the entrypoint writes its settings there).
        $etc = New-DockerVolume 'na-etc'
        docker run --rm -v "${etc}:/v" $AlpineImage chmod 0777 /v | Out-Null
        Assert-Native "prepare volume $etc"
        $init = (Get-ContainerSpec $ds 'agent-config').Container
        docker run --rm --user $user -v "${etc}:/work/etc-zabbix" --entrypoint $init.command[0] $init.image @($init.command | Select-Object -Skip 1) | Out-Null
        Assert-Native 'node agent config copy (init container)'
        $a = @('-d', '--name', "$Id-node-agent", '--network', $Id, '--user', $user,
            '--group-add', $ds.spec.template.spec.securityContext.fsGroup, '-v', "${vol}:/run/secrets/zabbix-node-agent:ro", '-v', "${etc}:/etc/zabbix")
        foreach ($e in $c.env) { if (-not $e.Contains('valueFrom')) { $a += @('-e', "$($e.name)=$($e.value)") } }
        $a += @('-e', 'ZBX_HOSTNAME=na-test-node', '-e', 'ZBX_SERVER_HOST=t-zabbix-server:10051', '--entrypoint', $c.command[0], $c.image)
        $a += @($c.command | Select-Object -Skip 1) + @($c.args)
        $Containers.Add("$Id-node-agent")
        docker run @a | Out-Null
        Assert-Native 'node agent'
        $script:NaHostId = $null
        Wait-Until {
            $h = (Invoke-ZabbixApi -Base $BBase -Method 'host.get' -Token $NaToken -Params @{ filter = @{ host = @('na-test-node') }; output = @('hostid', 'active_available', 'tls_connect') }).result
            if ($h) { $script:NaHostId = $h[0].hostid }
            $h -and $h[0].active_available -eq '1'
        } 120 'the node agent to register with PSK and be available' "$Id-node-agent"
        $h = (Invoke-ZabbixApi -Base $BBase -Method 'host.get' -Token $NaToken -Params @{ hostids = @($NaHostId); output = @('tls_connect', 'tls_accept'); selectHostGroups = @('name') }).result[0]
        $h.tls_accept | Should -Be '2'   # registered over PSK
        $h.hostgroups.name | Should -Contain 'Kubernetes nodes'
        # The probe sets the identity the same way.
        docker exec "$Id-node-agent" @($c.livenessProbe.exec.command) | Out-Null
        $LASTEXITCODE | Should -Be 0
    }

    It 'reports curl''s error when the API can''t be reached' {
        $r = Invoke-SetupJob @() 'setup-net' -ApiUrl 'http://no-such-host.invalid:8080/api_jsonrpc.php' -Timeout '1'
        $r.ExitCode | Should -Not -Be 0
        $r.Log | Should -Match 'did not answer within 1s \(curl: \(6\) Could not resolve host: no-such-host\.invalid'
    }

    AfterAll {
        if ($NaHostId) { Invoke-ZabbixApi -Base $BBase -Method 'host.delete' -Token $NaToken -Params @($NaHostId) | Out-Null }
        if ($NaToken) { Invoke-ZabbixApi -Base $BBase -Method 'user.logout' -Token $NaToken | Out-Null }
        # No PSK and no record left for later Describes (another identity would be refused).
        Reset-ArPsk
    }
}

Describe 'Node agent item keys (denyKeys)' {
    # The rendered agent container, run like its manifest (its env, own user, the config copy of
    # the init container) without a network, asked for item keys with zabbix_agent2 -t. The
    # image's entrypoint writes DenyKey=${ZBX_DENYKEY_<n>} into the configuration when it starts
    # the agent, and the agent expands the variables when it reads it: so the keys are tested
    # with docker exec in the running container, which has the same environment.
    BeforeAll {
        # Remote mode without PSK: the container runs the image's own entrypoint and command.
        $r = Invoke-Helm @('nodeAgent.enabled=true', 'nodeAgent.serverActive=127.0.0.1:10051', 'nodeAgent.psk.enabled=false')
        if ($r.ExitCode -ne 0) { throw "helm template failed: $($r.Text)" }
        $ds = Get-Manifest $r.Docs 'DaemonSet' 't-zabbix-node-agent'
        $c = (Get-ContainerSpec $ds 'agent').Container
        $psc = $ds.spec.template.spec.securityContext
        $user = "$($psc.runAsUser):$($psc.runAsGroup)"
        $etc = New-DockerVolume 'na-keys-etc'
        docker run --rm -v "${etc}:/v" $AlpineImage chmod 0777 /v | Out-Null
        Assert-Native "prepare volume $etc"
        $init = (Get-ContainerSpec $ds 'agent-config').Container
        docker run --rm --user $user -v "${etc}:/work/etc-zabbix" --entrypoint $init.command[0] $init.image @($init.command | Select-Object -Skip 1) | Out-Null
        Assert-Native 'node agent config copy (init container)'
        $script:KeysAgent = "$Id-node-agent-keys"
        $a = @('-d', '--name', $KeysAgent, '--network', 'none', '--user', $user, '--read-only', '--cap-drop', 'ALL',
            '--security-opt', 'no-new-privileges', '--tmpfs', '/tmp', '-v', "${etc}:/etc/zabbix")
        foreach ($e in $c.env) { if (-not $e.Contains('valueFrom')) { $a += @('-e', "$($e.name)=$($e.value)") } }
        $a += @('-e', 'ZBX_HOSTNAME=na-keys-node', $c.image)
        $Containers.Add($KeysAgent)
        docker run @a | Out-Null
        Assert-Native 'node agent'
        Wait-Until { (docker exec $KeysAgent sh -c 'grep -c "^DenyKey=" /etc/zabbix/zabbix_agent2_item_keys.conf' 2>$null) -gt 0 } 30 'the agent configuration' $KeysAgent
        function Test-Key([string]$Key) {
            Join-Output (docker exec $KeysAgent zabbix_agent2 -c /etc/zabbix/zabbix_agent2.conf -t $Key 2>&1)
        }
    }

    It 'refuses <Key>' -ForEach @(
        @{ Key = 'web.page.get[169.254.169.254]' }
        @{ Key = 'zabbix.stats' }
        @{ Key = 'zabbix.stats[127.0.0.1,10051]' }
        @{ Key = 'ember.get' }
        @{ Key = 'net.dns.record[127.0.0.1,x,A]' }
        @{ Key = 'net.dns.perf[169.254.169.254,x]' }
        @{ Key = 'net.tcp.port[127.0.0.1,1]' }
        @{ Key = 'redis.ping' }
    ) {
        Test-Key $Key | Should -Match '\[m\|ZBX_NOTSUPPORTED\] \[Unsupported item key\.\]'
    }

    It 'answers <Key>' -ForEach @(
        @{ Key = 'agent.ping'; Value = '\[s\|1\]' }
        @{ Key = 'proc.num'; Value = '\[[su]\|[1-9][0-9]*\]' }
        @{ Key = 'vfs.file.cksum[/etc/passwd,sha256]'; Value = '\[s\|[0-9a-f]{64}\]' }
    ) {
        Test-Key $Key | Should -Match $Value
    }
}

Describe 'Remote mode: proxy, register Job and central setup (bundled stack as the central server)' {
    # A remote-mode release (no server, frontend or database) whose proxy, register Job and node
    # agents' setup Job are run like their manifests against the bundled stack, which stands in
    # for the central Zabbix server: the Jobs use its API with a real API token, the proxy
    # connects to its trapper with the generated PSK. One render for everything: helm template
    # generates a new PSK on every render.
    BeforeAll {
        # A central server without an autoregistration PSK, whatever ran before.
        Reset-ArPsk
        $script:RmSession = Get-ApiToken $BBase 'Admin' $BAdminPassword
        $admin = (Invoke-ZabbixApi -Base $BBase -Method 'user.get' -Token $RmSession -Params @{ filter = @{ username = @('Admin') }; output = @('userid') }).result[0].userid
        $created = Invoke-ZabbixApi -Base $BBase -Method 'token.create' -Token $RmSession -Params @{ name = 'remote mode test'; userid = $admin }
        $script:RmTokenId = $created.result.tokenids[0]
        if (-not $RmTokenId) { throw "token.create failed: $($created | ConvertTo-Json -Compress -Depth 5)" }
        $script:RmToken = (Invoke-ZabbixApi -Base $BBase -Method 'token.generate' -Token $RmSession -Params @($RmTokenId)).result[0].token
        # Not a real ServiceAccount token (no cluster here), but shaped like one.
        $script:RmKubeToken = 'eyJhbGciOiJSUzI1NiJ9.eyJzdWIiOiJyZW1vdGUtbW9kZS10ZXN0In0.c2lnbmF0dXJlLW9mLXRoZS10ZXN0'
        $script:RmArPsk = @{ identity = 'rm-autoreg'; psk = ('cd' * 32) }
        $script:RmBase = @('server.enabled=false', 'web.enabled=false', 'database.mode=none', 'clusterName=rm',
            'proxy.enabled=true', 'proxy.serverAddress=t-zabbix-server', 'proxy.hostname=rm-proxy',
            "nodeAgent.autoregistration.apiUrl=$BBase/api_jsonrpc.php", 'nodeAgent.autoregistration.apiTokenSecret.name=rm-api-token',
            # The bundled stack's frontend is plain HTTP (a test network).
            'nodeAgent.autoregistration.allowInsecureHttp=true')
        $script:RmSet = $RmBase + @('proxy.register.enabled=true', 'kubernetesMonitoring.enabled=true',
            'nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/8}', 'nodeAgent.psk.existingSecret=rm-ar-psk')
        $script:Rm = Invoke-Helm $RmSet 'rm'
        if ($Rm.ExitCode -ne 0) { throw "helm template (remote mode) failed: $($Rm.Text)" }
        $script:RmProxyPsk = Get-SecretData $Rm.Docs 'rm-zabbix-proxy-psk'
        foreach ($img in @((Get-ContainerSpec (Get-Manifest $Rm.Docs 'Deployment' 'rm-zabbix-proxy') 'proxy').Image,
                (Get-ContainerSpec (Get-Manifest $Rm.Docs 'Job' 'rm-zabbix-proxy-register') 'register').Image)) {
            docker image inspect $img 2>$null | Out-Null
            if ($LASTEXITCODE -ne 0) { docker pull -q $img | Out-Null; Assert-Native "docker pull $img" }
        }
        $script:RmSources = @{ 'rm-api-token' = @{ token = "$RmToken`n" }; 'rm-zabbix-kubernetes-token' = @{ token = $RmKubeToken }; 'rm-ar-psk' = $RmArPsk }

        # Runs a rendered hook Job's pod to completion. Returns exit code and log.
        function Invoke-RmJob($Rendered, [string]$Job, [string]$Container, [string]$Name, [hashtable]$Sources = $RmSources) {
            $pod = Start-RenderedPod -Rendered $Rendered -Workload $Job -Name "$Name-$([guid]::NewGuid().ToString('N').Substring(0, 6))" -Sources $Sources
            $c = $pod.Names[$Container]
            $code = docker wait $c
            [pscustomobject]@{ ExitCode = [int](Join-Output $code); Log = (Join-Output (docker logs $c 2>&1)) }
        }
        function Invoke-Rm([string]$Method, $Params) { Invoke-ZabbixApi -Base $BBase -Method $Method -Token $RmSession -Params $Params }
        # The value of the proxy's record macro (the cluster that registered it), or nothing.
        function Get-RmRecord([string]$Proxy) {
            (Invoke-Rm 'usermacro.get' @{ globalmacro = $true; output = @('value'); filter = @{ macro = @("{`$K8S.PROXY.CLUSTER:`"$Proxy`"}") } }).result.value
        }
        # The proxy's PSK as the server has it.
        function Get-RmProxyPsk([string]$Proxy) { Invoke-BundledSql "SELECT tls_accept || ' ' || tls_psk_identity || ' ' || tls_psk FROM proxy WHERE name = '$Proxy'" }
        # The sources with this Describe's proxy PSK, for renders other than $Rm (each render
        # generates a new one, which the register Job would push to the server).
        $script:RmSourcesSamePsk = $RmSources + @{ 'rm-zabbix-proxy-psk' = $RmProxyPsk }
        function Get-RmHost { (Invoke-Rm 'host.get' @{ filter = @{ host = @('k8s-rm') }; output = @('hostid', 'monitored_by', 'proxyid')
            selectParentTemplates = @('host'); selectHostGroups = @('name'); selectMacros = @('macro', 'value', 'type') }).result }

        $script:Reg1 = Invoke-RmJob $Rm 'rm-zabbix-proxy-register' 'register' 'rm-reg1'
        $script:RmProxy = (Invoke-Rm 'proxy.get' @{ filter = @{ name = @('rm-proxy') }; output = 'extend' }).result
        $script:RmHost1 = Get-RmHost
        # Things an administrator added on the central server, which a later run must keep.
        if ($RmHost1) {
            $hid = $RmHost1[0].hostid
            Invoke-Rm 'usermacro.create' @{ hostid = $hid; macro = '{$RM.ADMIN.MACRO}'; value = 'kept' } | Out-Null
            Invoke-Rm 'usermacro.update' @{ hostmacroid = (Invoke-Rm 'usermacro.get' @{ hostids = @($hid); filter = @{ macro = '{$KUBE.API.URL}' } }).result[0].hostmacroid; value = 'https://changed.invalid' } | Out-Null
            $gid = (Invoke-Rm 'hostgroup.get' @{ filter = @{ name = @('Linux servers') } }).result[0].groupid
            $tid = (Invoke-Rm 'template.get' @{ filter = @{ host = @('ICMP Ping') } }).result[0].templateid
            Invoke-Rm 'host.massadd' @{ hosts = @(@{ hostid = $hid }); groups = @(@{ groupid = $gid }); templates = @(@{ templateid = $tid }) } | Out-Null
        }
        $script:Reg2 = Invoke-RmJob $Rm 'rm-zabbix-proxy-register' 'register' 'rm-reg2'
        $script:RmHost2 = Get-RmHost
    }

    It 'registers the proxy: active, PSK from the generated Secret' {
        $Reg1.ExitCode | Should -Be 0 -Because $Reg1.Log
        $Reg1.Log | Should -Match 'using the API token from the Secret'
        $Reg1.Log | Should -Match 'created proxy "rm-proxy" \(\d+, active, PSK\)'
        @($RmProxy).Count | Should -Be 1
        $RmProxy[0].operating_mode | Should -Be '0'
        $RmProxy[0].tls_accept | Should -Be '2'
        Invoke-BundledSql "SELECT tls_psk_identity || ' ' || tls_psk FROM proxy WHERE name = 'rm-proxy'" | Should -Be "$($RmProxyPsk['identity']) $($RmProxyPsk['psk'])"
        $RmProxyPsk['identity'] | Should -Be 'rm-proxy'
        # The record of the proxy's owner, a global macro with the proxy's name as its context.
        $Reg1.Log | Should -Match 'recorded cluster "rm" as the owner of proxy "rm-proxy" in the global macro \{\$K8S\.PROXY\.CLUSTER:"rm-proxy"\}'
        Get-RmRecord 'rm-proxy' | Should -Be 'rm'
        $RmProxyPsk['psk'] | Should -Match '^[0-9a-f]{64}$'
    }

    It 'creates the cluster host monitored by the proxy, with the template, group and macros' {
        $Reg1.Log | Should -Match 'created host group "Kubernetes clusters"'
        $Reg1.Log | Should -Match 'created host "k8s-rm" \(\d+\), monitored by proxy "rm-proxy", template "Kubernetes Cluster by HTTP"'
        $h = $RmHost1[0]
        $h.monitored_by | Should -Be '1'
        $h.proxyid | Should -Be $RmProxy[0].proxyid
        $h.parentTemplates.host | Should -Be 'Kubernetes Cluster by HTTP'
        $h.hostgroups.name | Should -Be 'Kubernetes clusters'
        ($h.macros | Where-Object { $_.macro -eq '{$KUBE.API.URL}' }).value | Should -Be 'https://kubernetes.default.svc'
        ($h.macros | Where-Object { $_.macro -eq '{$HTTP.TLS.VERIFY:"Kubernetes Cluster"}' }).value | Should -Be 'none'
        ($h.macros | Where-Object { $_.macro -eq '{$KUBE.API.TOKEN}' }).type | Should -Be '1'   # secret text
        Invoke-BundledSql "SELECT value FROM hostmacro WHERE hostid = $($h.hostid) AND macro = '{`$KUBE.API.TOKEN}'" | Should -Be $RmKubeToken
    }

    It 'updates in place on the next run: no duplicates, the administrator''s additions kept' {
        $Reg2.ExitCode | Should -Be 0 -Because $Reg2.Log
        $Reg2.Log | Should -Match 'updated proxy "rm-proxy"'
        $Reg2.Log | Should -Match 'updated host "k8s-rm"'
        @((Invoke-Rm 'proxy.get' @{ filter = @{ name = @('rm-proxy') } }).result).Count | Should -Be 1
        @($RmHost2).Count | Should -Be 1
        @((Invoke-Rm 'hostgroup.get' @{ filter = @{ name = @('Kubernetes clusters') } }).result).Count | Should -Be 1
        $h = $RmHost2[0]
        $h.monitored_by | Should -Be '1'
        $h.proxyid | Should -Be $RmProxy[0].proxyid
        @((Invoke-Rm 'usermacro.get' @{ globalmacro = $true; search = @{ macro = '{$K8S.PROXY.CLUSTER:' } }).result | Where-Object { $_.macro -like '*"rm-proxy"*' }).Count | Should -Be 1
        ($h.macros | Where-Object { $_.macro -eq '{$KUBE.API.URL}' }).value | Should -Be 'https://kubernetes.default.svc'   # put back
        ($h.macros | Where-Object { $_.macro -eq '{$RM.ADMIN.MACRO}' }).value | Should -Be 'kept'
        @($h.macros | Where-Object { $_.macro -eq '{$KUBE.API.TOKEN}' }).Count | Should -Be 1
        @($h.parentTemplates.host | Sort-Object) -join ',' | Should -Be 'ICMP Ping,Kubernetes Cluster by HTTP'
        @($h.hostgroups.name | Sort-Object) -join ',' | Should -Be 'Kubernetes clusters,Linux servers'
    }

    It 'refuses a cluster host monitored by the server (made by hand, or changed), changing nothing; takes it over with proxy.register.takeOver' {
        $hid = $RmHost2[0].hostid
        Invoke-Rm 'host.update' @{ hostid = $hid; monitored_by = 0 } | Out-Null
        $before = Get-RmProxyPsk 'rm-proxy'
        $j = Invoke-RmJob $Rm 'rm-zabbix-proxy-register' 'register' 'rm-reg-byserver'
        $j.ExitCode | Should -Not -Be 0
        $j.Log | Should -Match 'the host "k8s-rm" exists on the central server \(\d+\), monitored by the server, not by proxy "rm-proxy": it was made by hand, or changed since\. .+ Nothing was changed\. If it is this cluster''s host, set proxy\.register\.takeOver=true'
        (Get-RmHost)[0].monitored_by | Should -Be '0'
        Get-RmProxyPsk 'rm-proxy' | Should -Be $before
        # The same release with takeOver (and this Describe's proxy PSK).
        $r = Invoke-Helm ($RmSet + @('proxy.register.takeOver=true')) 'rm'
        $r.ExitCode | Should -Be 0 -Because $r.Text
        $j = Invoke-RmJob $r 'rm-zabbix-proxy-register' 'register' 'rm-reg-takeover-host' $RmSourcesSamePsk
        $j.ExitCode | Should -Be 0 -Because $j.Log
        $j.Log | Should -Match 'NOTE: proxy\.register\.takeOver: the host "k8s-rm" \(\d+\), monitored by the server, is taken over'
        $h = (Get-RmHost)[0]
        $h.monitored_by | Should -Be '1'
        $h.proxyid | Should -Be $RmProxy[0].proxyid
        Get-RmProxyPsk 'rm-proxy' | Should -Be $before
    }

    It 'refuses the proxy of another cluster (proxy.hostname used twice), changing nothing' {
        $before = Get-RmProxyPsk 'rm-proxy'
        $r = Invoke-Helm ($RmBase + @('clusterName=rm2', 'proxy.register.enabled=true', 'kubernetesMonitoring.enabled=true')) 'rm'
        $r.ExitCode | Should -Be 0 -Because $r.Text
        $j = Invoke-RmJob $r 'rm-zabbix-proxy-register' 'register' 'rm-reg-twice'
        $j.ExitCode | Should -Not -Be 0
        $j.Log | Should -Match 'proxy\.hostname "rm-proxy" is already registered by cluster "rm" on this central server \(global macro \{\$K8S\.PROXY\.CLUSTER:"rm-proxy"\}\), not by this cluster \("rm2"\)\. Proxy names must be unique per central server'
        $j.Log | Should -Match 'Nothing was changed'
        # The generated PSK of this render differs: it was not pushed.
        Get-RmProxyPsk 'rm-proxy' | Should -Be $before
        Get-RmRecord 'rm-proxy' | Should -Be 'rm'
        (Invoke-Rm 'host.get' @{ filter = @{ host = @('k8s-rm2') } }).result | Should -BeNullOrEmpty
        # The node agents' setup Job of that cluster refuses the proxy too.
        $r = Invoke-Helm ($RmBase + @('clusterName=rm2', 'nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/8}', 'nodeAgent.psk.existingSecret=rm-ar-psk', 'nodeAgent.hostGroup=RM2 nodes')) 'rm'
        $r.ExitCode | Should -Be 0 -Because $r.Text
        $j = Invoke-RmJob $r 'rm-zabbix-node-agent-setup' 'setup' 'rm-setup-twice'
        $j.ExitCode | Should -Not -Be 0
        $j.Log | Should -Match 'the proxy "rm-proxy" on the server at .+ is registered by cluster "rm" \(global macro \{\$K8S\.PROXY\.CLUSTER:"rm-proxy"\}\), not by this cluster \("rm2"\)'
        (Invoke-Rm 'action.get' @{ filter = @{ name = @('k8s node agents (rm2)') } }).result | Should -BeNullOrEmpty
        (Invoke-Rm 'hostgroup.get' @{ filter = @{ name = @('RM2 nodes') } }).result | Should -BeNullOrEmpty
    }

    It 'refuses a proxy made by hand (no record), changing nothing; adopts it with proxy.register.takeOver' {
        $created = Invoke-Rm 'proxy.create' @{ name = 'rm-hand-proxy'; operating_mode = 0; description = 'made by hand' }
        $created.result | Should -Not -BeNullOrEmpty -Because ($created | ConvertTo-Json -Compress -Depth 5)
        $handId = $created.result.proxyids[0]
        $set = $RmBase + @('proxy.hostname=rm-hand-proxy', 'clusterName=rmhand', 'proxy.register.enabled=true')
        $r = Invoke-Helm $set 'rm'
        $r.ExitCode | Should -Be 0 -Because $r.Text
        $j = Invoke-RmJob $r 'rm-zabbix-proxy-register' 'register' 'rm-reg-hand'
        $j.ExitCode | Should -Not -Be 0
        $j.Log | Should -Match 'the proxy "rm-hand-proxy" exists on the central server \(\d+\), but no global macro \{\$K8S\.PROXY\.CLUSTER:"rm-hand-proxy"\} records which cluster registered it'
        $j.Log | Should -Match 'set proxy\.register\.takeOver=true for one upgrade'
        $j.Log | Should -Match 'Nothing was changed'
        Get-RmRecord 'rm-hand-proxy' | Should -BeNullOrEmpty
        Get-RmProxyPsk 'rm-hand-proxy' | Should -Be '1'
        $r = Invoke-Helm ($set + @('proxy.register.takeOver=true')) 'rm'
        $r.ExitCode | Should -Be 0 -Because $r.Text
        $psk = Get-SecretData $r.Docs 'rm-zabbix-proxy-psk'
        $j = Invoke-RmJob $r 'rm-zabbix-proxy-register' 'register' 'rm-reg-hand-takeover'
        $j.ExitCode | Should -Be 0 -Because $j.Log
        $j.Log | Should -Match 'NOTE: proxy\.register\.takeOver: the proxy "rm-hand-proxy" \(\d+\), not registered by this chart'
        $j.Log | Should -Match 'updated proxy "rm-hand-proxy"'
        Get-RmRecord 'rm-hand-proxy' | Should -Be 'rmhand'
        Get-RmProxyPsk 'rm-hand-proxy' | Should -Be "2 $($psk['identity']) $($psk['psk'])"
        $p = (Invoke-Rm 'proxy.get' @{ proxyids = @($handId); output = @('description') }).result[0]
        $p.description | Should -Be 'made by hand'
        # From now on the record says it is this cluster's: no takeOver needed.
        $j = Invoke-RmJob $r 'rm-zabbix-proxy-register' 'register' 'rm-reg-hand-again'
        $j.ExitCode | Should -Be 0 -Because $j.Log
        $j = Invoke-RmJob (Invoke-Helm $set 'rm') 'rm-zabbix-proxy-register' 'register' 'rm-reg-hand-plain' ($RmSources + @{ 'rm-zabbix-proxy-psk' = $psk })
        $j.ExitCode | Should -Be 0 -Because $j.Log
        $j.Log | Should -Not -Match 'takeOver'
    }

    It 'never logs the API token, the PSK or the ServiceAccount token' {
        foreach ($l in $Reg1.Log, $Reg2.Log) {
            $l | Should -Not -Match ([regex]::Escape($RmToken))
            $l | Should -Not -Match ([regex]::Escape($RmProxyPsk['psk']))
            $l | Should -Not -Match ([regex]::Escape($RmKubeToken))
            $l | Should -Not -Match 'eyJ'
        }
    }

    It 'fails clearly on a missing template' {
        $r = Invoke-Helm ($RmBase + @('proxy.hostname=rm-bad-proxy', 'clusterName=rmbad', 'proxy.register.enabled=true', 'kubernetesMonitoring.enabled=true',
            'proxy.register.template=No such template')) 'rm'
        $r.ExitCode | Should -Be 0 -Because $r.Text
        $j = Invoke-RmJob $r 'rm-zabbix-proxy-register' 'register' 'rm-reg-bad'
        $j.ExitCode | Should -Not -Be 0
        $j.Log | Should -Match 'template "No such template" not found on the central server \(proxy\.register\.template'
        (Invoke-Rm 'host.get' @{ filter = @{ host = @('k8s-rmbad') } }).result | Should -BeNullOrEmpty
        (Invoke-Rm 'proxy.get' @{ filter = @{ name = @('rm-bad-proxy') } }).result | Should -BeNullOrEmpty
        Get-RmRecord 'rm-bad-proxy' | Should -BeNullOrEmpty
    }

    It 'fails clearly on a refused API token' {
        $j = Invoke-RmJob $Rm 'rm-zabbix-proxy-register' 'register' 'rm-reg-token' @{ 'rm-api-token' = @{ token = ('0' * 64) }; 'rm-zabbix-kubernetes-token' = @{ token = $RmKubeToken } }
        $j.ExitCode | Should -Not -Be 0
        $j.Log | Should -Match 'the API refused the API token \(.+\)\. nodeAgent\.autoregistration\.apiTokenSecret must hold'
    }

    It 'runs the proxy as rendered: it connects to the server with the PSK and is online' {
        $pod = Start-RenderedPod -Rendered $Rm -Workload 'rm-zabbix-proxy' -Name 'rm-proxy' -Alias 'rm-zabbix-proxy'
        $script:RmProxyPod = $pod
        $since = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        Wait-Until {
            $p = (Invoke-Rm 'proxy.get' @{ filter = @{ name = @('rm-proxy') }; output = @('state', 'lastaccess') }).result
            $p -and $p[0].state -eq '2' -and [long]$p[0].lastaccess -ge $since
        } 120 'the proxy to be online on the server' $pod.Names['proxy']
        $logs = Join-Output (docker logs $pod.Names['proxy'] 2>&1)
        $logs | Should -Match 'Starting Zabbix Proxy \(active\) \[rm-proxy\]'
        $logs | Should -Not -Match ([regex]::Escape($RmProxyPsk['psk']))
        $probes = Test-AllProbes @($pod)
        $probes.Count | Should -Be 3
        $probes.Failed | Should -BeNullOrEmpty
    }

    It 'refuses to set the central server''s autoregistration PSK over another release''s identity' {
        # The central server's own node agents (or another cluster) registered with another
        # identity: this cluster's setup Job must not overwrite their PSK.
        Remove-ArMarker
        Invoke-Rm 'usermacro.createglobal' @{ macro = $ArMarker; value = 'central-own-agents' } | Out-Null
        $tls = 'SELECT tls_psk_identity || '' '' || tls_psk FROM config_autoreg_tls'
        $before = Invoke-BundledSql $tls
        $j = Invoke-RmJob $Rm 'rm-zabbix-node-agent-setup' 'setup' 'rm-setup-other'
        $j.ExitCode | Should -Not -Be 0
        $j.Log | Should -Match 'was set with the identity "central-own-agents" .+ this release''s PSK has the identity "rm-autoreg"'
        $j.Log | Should -Not -Match ([regex]::Escape($RmArPsk['psk']))
        Invoke-BundledSql $tls | Should -Be $before
        (Invoke-Rm 'action.get' @{ filter = @{ name = @('k8s node agents (rm)') } }).result | Should -BeNullOrEmpty
        # The administrator decides the old identity is gone.
        Remove-ArMarker
    }

    It 'sets up the central server for the node agents: the action matches the cluster and the proxy' {
        Remove-ArMarker
        $j = Invoke-RmJob $Rm 'rm-zabbix-node-agent-setup' 'setup' 'rm-setup'
        $j.ExitCode | Should -Be 0 -Because $j.Log
        $j.Log | Should -Match 'proxy "rm-proxy" exists'
        $j.Log | Should -Not -Match ([regex]::Escape($RmToken))
        $j.Log | Should -Not -Match ([regex]::Escape($RmArPsk['psk']))
        $a = (Invoke-Rm 'action.get' @{ filter = @{ name = @('k8s node agents (rm)') }; selectFilter = 'extend'; selectOperations = 'extend' }).result
        @($a).Count | Should -Be 1
        $c = @($a[0].filter.conditions | Sort-Object conditiontype)
        "$($c[0].conditiontype) $($c[0].operator) $($c[0].value)" | Should -Be "20 0 $($RmProxy[0].proxyid)"
        "$($c[1].conditiontype) $($c[1].operator) $($c[1].value)" | Should -Be '24 2 k8s-node rm'
        Invoke-BundledSql 'SELECT tls_psk_identity FROM config_autoreg_tls' | Should -Be 'rm-autoreg'
        Get-ArMarker | Should -Be 'rm-autoreg'
        # The same identity again (the next upgrade, or another cluster with the shared Secret).
        $j2 = Invoke-RmJob $Rm 'rm-zabbix-node-agent-setup' 'setup' 'rm-setup2'
        $j2.ExitCode | Should -Be 0 -Because $j2.Log
        $j2.Log | Should -Match 'the autoregistration PSK \(identity and key\) matches'
        @((Invoke-Rm 'action.get' @{ filter = @{ name = @('k8s node agents (rm)') } }).result).Count | Should -Be 1
    }

    # Needs the proxy pod of 'runs the proxy as rendered' above (Pester runs the tests in file
    # order): skipped when that one couldn't start it.
    It 'registers a node agent through the proxy, monitored by the proxy' {
        if (-not $RmProxyPod) { Set-ItResult -Skipped -Because 'the proxy pod didn''t start (see the test that runs it)'; return }
        $ds = Get-Manifest $Rm.Docs 'DaemonSet' 'rm-zabbix-node-agent'
        $c = (Get-ContainerSpec $ds 'agent').Container
        (Get-ContainerSpec $ds 'agent').Env['ZBX_SERVER_HOST'] | Should -Be 'rm-zabbix-proxy.default.svc:10051'
        (Get-ContainerSpec $ds 'agent').Env['ZBX_METADATA'] | Should -Be 'k8s-node rm'
        $psc = $ds.spec.template.spec.securityContext
        $user = "$($psc.runAsUser):$($psc.runAsGroup)"
        $vol = New-SourceVolume 'rm-na-psk' $RmArPsk ($ds.spec.template.spec.volumes | Where-Object { $_.name -eq 'psk' }).secret $psc.fsGroup
        $etc = New-DockerVolume 'rm-na-etc'
        docker run --rm -v "${etc}:/v" $AlpineImage chmod 0777 /v | Out-Null
        Assert-Native "prepare volume $etc"
        $init = (Get-ContainerSpec $ds 'agent-config').Container
        docker run --rm --user $user -v "${etc}:/work/etc-zabbix" --entrypoint $init.command[0] $init.image @($init.command | Select-Object -Skip 1) | Out-Null
        Assert-Native 'node agent config copy (init container)'
        $a = @('-d', '--name', "$Id-rm-node-agent", '--network', $Id, '--user', $user, '--group-add', $psc.fsGroup,
            '-v', "${vol}:/run/secrets/zabbix-node-agent:ro", '-v', "${etc}:/etc/zabbix")
        foreach ($e in $c.env) { if (-not $e.Contains('valueFrom')) { $a += @('-e', "$($e.name)=$($e.value)") } }
        # The proxy's Service name, as the alias of the proxy pod here.
        $a += @('-e', 'ZBX_HOSTNAME=rm-test-node', '-e', 'ZBX_SERVER_HOST=rm-zabbix-proxy:10051', '--entrypoint', $c.command[0], $c.image)
        $a += @($c.command | Select-Object -Skip 1) + @($c.args)
        # The server and the proxy load the new action and autoregistration PSK into their
        # configuration caches on their next sync. Reload the server's now and wait until it is
        # done; then restart the proxy, whose first sync fetches the whole configuration from
        # the server (logged as "received configuration data"; later syncs log only changes, so
        # they can't tell "already up to date" from "not synced yet").
        $since = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
        docker exec $BServer zabbix_server -R config_cache_reload | Out-Null
        Wait-Until { (Join-Output (docker logs --since $since $BServer 2>&1)) -match 'finished forced reloading of the configuration cache' } 60 'the server to reload its configuration cache' $BServer
        $proxyC = $RmProxyPod.Names['proxy']
        $since = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
        docker restart $proxyC | Out-Null
        Assert-Native 'restart the proxy'
        Wait-Until { (Join-Output (docker logs --since $since $proxyC 2>&1)) -match 'received configuration data from server' } 60 'the proxy to fetch its configuration' $proxyC
        $Containers.Add("$Id-rm-node-agent")
        docker run @a | Out-Null
        Assert-Native 'node agent'
        Wait-Until {
            $h = (Invoke-Rm 'host.get' @{ filter = @{ host = @('rm-test-node') }; output = @('hostid', 'active_available') }).result
            if ($h) { $script:RmNodeId = $h[0].hostid }
            $h -and $h[0].active_available -eq '1'
        } 180 'the node agent to register through the proxy and be available' "$Id-rm-node-agent"
        $h = (Invoke-Rm 'host.get' @{ hostids = @($RmNodeId); output = @('monitored_by', 'proxyid', 'tls_accept'); selectHostGroups = @('name') }).result[0]
        $h.monitored_by | Should -Be '1'
        $h.proxyid | Should -Be $RmProxy[0].proxyid
        $h.tls_accept | Should -Be '2'
        $h.hostgroups.name | Should -Contain 'Kubernetes nodes'
    }

    It 'refuses to take over the cluster host of another proxy (clusterName used twice), changing nothing' {
        $r = Invoke-Helm ($RmBase + @('proxy.hostname=rm-dup-proxy', 'proxy.register.enabled=true', 'kubernetesMonitoring.enabled=true')) 'rm'
        $r.ExitCode | Should -Be 0 -Because $r.Text
        $j = Invoke-RmJob $r 'rm-zabbix-proxy-register' 'register' 'rm-reg-dup'
        $j.ExitCode | Should -Not -Be 0
        $j.Log | Should -Match 'the host "k8s-rm" on the central server is monitored by another proxy \(id \d+\), not by "rm-dup-proxy": it belongs to another cluster with the same clusterName\. clusterName must be unique per central server'
        $j.Log | Should -Match 'Nothing was changed'
        (Invoke-Rm 'proxy.get' @{ filter = @{ name = @('rm-dup-proxy') } }).result | Should -BeNullOrEmpty
        Get-RmRecord 'rm-dup-proxy' | Should -BeNullOrEmpty
        $j.Log | Should -Match 'If you renamed proxy\.hostname, rename the proxy on the central server first'
        $h = Get-RmHost
        $h[0].monitored_by | Should -Be '1'
        $h[0].proxyid | Should -Be $RmProxy[0].proxyid
    }

    It 'refuses to take over the node agents'' action of another proxy (clusterName used twice), changing nothing' {
        $created = Invoke-Rm 'proxy.create' @{ name = 'rm-other-proxy'; operating_mode = 0 }
        $created.result | Should -Not -BeNullOrEmpty -Because ($created | ConvertTo-Json -Compress -Depth 5)
        $get = { (Invoke-Rm 'action.get' @{ filter = @{ name = @('k8s node agents (rm)') }; selectFilter = 'extend'; selectOperations = 'extend' }).result | ConvertTo-Json -Compress -Depth 10 }
        $before = & $get
        $r = Invoke-Helm ($RmBase + @('proxy.hostname=rm-other-proxy', 'nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/8}', 'nodeAgent.psk.existingSecret=rm-ar-psk', 'nodeAgent.hostGroup=RM dup nodes')) 'rm'
        $r.ExitCode | Should -Be 0 -Because $r.Text
        $j = Invoke-RmJob $r 'rm-zabbix-node-agent-setup' 'setup' 'rm-setup-dup'
        $j.ExitCode | Should -Not -Be 0
        $j.Log | Should -Match 'the autoregistration action "k8s node agents \(rm\)" on the server at .+ is not this cluster''s: its condition "Proxy" names another proxy \(id \d+\), not "rm-other-proxy" \(\d+\)'
        $j.Log | Should -Match 'clusterName must be unique per central server'
        & $get | Should -Be $before
        (Invoke-Rm 'hostgroup.get' @{ filter = @{ name = @('RM dup nodes') } }).result | Should -BeNullOrEmpty
    }

    It 'refuses an autoregistration PSK on the central server that nothing recorded, and takes it over with takeOverPsk' {
        # The PSK this Describe's setup Job set, as if set by hand: no record.
        Remove-ArMarker
        $before = Get-ArPsk
        $j = Invoke-RmJob $Rm 'rm-zabbix-node-agent-setup' 'setup' 'rm-setup-unmarked'
        $j.ExitCode | Should -Not -Be 0
        $j.Log | Should -Match 'already has an autoregistration PSK .+ but no global macro .+ records which'
        Get-ArPsk | Should -Be $before
        Get-ArMarker | Should -BeNullOrEmpty
        $r = Invoke-Helm ($RmSet + @('nodeAgent.autoregistration.takeOverPsk=true')) 'rm'
        $r.ExitCode | Should -Be 0 -Because $r.Text
        (Get-ContainerSpec (Get-Manifest $r.Docs 'Job' 'rm-zabbix-node-agent-setup') 'setup').Env['ZBX_PSK_TAKEOVER'] | Should -Be 'true'
        $j = Invoke-RmJob $r 'rm-zabbix-node-agent-setup' 'setup' 'rm-setup-takeover'
        $j.ExitCode | Should -Be 0 -Because $j.Log
        $j.Log | Should -Match 'NOTE: nodeAgent\.autoregistration\.takeOverPsk'
        Get-ArPsk | Should -Be "3 rm-autoreg $($RmArPsk['psk'])"
        Get-ArMarker | Should -Be 'rm-autoreg'
        Get-ArMarkerHash | Should -Be (Get-KeyHash $RmArPsk['psk'])
    }

    It 'fails the setup Job clearly when the proxy doesn''t exist on the central server' {
        $r = Invoke-Helm ($RmBase + @('proxy.hostname=rm-no-such-proxy', 'nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/8}', 'nodeAgent.psk.existingSecret=rm-ar-psk')) 'rm'
        $r.ExitCode | Should -Be 0 -Because $r.Text
        $j = Invoke-RmJob $r 'rm-zabbix-node-agent-setup' 'setup' 'rm-setup-noproxy'
        $j.ExitCode | Should -Not -Be 0
        $j.Log | Should -Match 'proxy "rm-no-such-proxy" not found on the server at .+: create it'
    }

    It 'imports the templates into the central server and moves the cluster host to the wrapper, keeping its items (kubernetesMonitoring.templates)' {
        # The host is linked to "Kubernetes Cluster by HTTP" directly (registered above).
        $before = Get-RmHost
        $before[0].parentTemplates.host | Should -Contain 'Kubernetes Cluster by HTTP'
        $hid = $before[0].hostid
        $items = @((Invoke-Rm 'item.get' @{ hostids = @($hid); output = @('itemid', 'key_'); inherited = $true }).result)
        $items.Count | Should -BeGreaterThan 0
        $r = Invoke-Helm ($RmSet + @('kubernetesMonitoring.templates.enabled=true')) 'rm'
        $r.ExitCode | Should -Be 0 -Because $r.Text
        # Central mode: the central API with the API token.
        $jobEnv = (Get-ContainerSpec (Get-Manifest $r.Docs 'Job' 'rm-zabbix-template-import') 'import').Env
        $jobEnv['ZBX_API_URL'] | Should -Be "$BBase/api_jsonrpc.php"
        $jobEnv['ZBX_API_TOKEN_FILE'] | Should -Be '/run/secrets/zabbix-api/token'
        $imp = Invoke-RmJob $r 'rm-zabbix-template-import' 'import' 'rm-tpl' $RmSourcesSamePsk
        $imp.ExitCode | Should -Be 0 -Because $imp.Log
        $imp.Log | Should -Match 'using the API token from the Secret'
        $imp.Log | Should -Match 'imported kubernetes_pvc_usage\.yaml'
        $imp.Log | Should -Match 'imported kubernetes_cluster_extended\.yaml'
        $imp.Log | Should -Not -Match ([regex]::Escape($RmToken))
        $reg = Invoke-RmJob $r 'rm-zabbix-proxy-register' 'register' 'rm-reg-wrapper' $RmSourcesSamePsk
        $reg.ExitCode | Should -Be 0 -Because $reg.Log
        $reg.Log | Should -Match 'moved host "k8s-rm" \(\d+\) from template "Kubernetes Cluster by HTTP" to "Kubernetes Cluster by HTTP \(extended\)"'
        $after = Get-RmHost
        $after[0].parentTemplates.host | Should -Contain 'Kubernetes Cluster by HTTP extended'
        $after[0].parentTemplates.host | Should -Not -Contain 'Kubernetes Cluster by HTTP'
        # The administrator's own template (added above) stays.
        $after[0].parentTemplates.host | Should -Contain 'ICMP Ping'
        # Unlinked without clearing: the same items (and so their history), now from the wrapper.
        $now = @((Invoke-Rm 'item.get' @{ hostids = @($hid); output = @('itemid', 'key_'); inherited = $true }).result)
        foreach ($i in $items) { $now.itemid | Should -Contain $i.itemid }
        @($now | Group-Object key_ | Where-Object Count -gt 1).Count | Should -Be 0
        # Again: nothing to move, no duplicates.
        $reg2 = Invoke-RmJob $r 'rm-zabbix-proxy-register' 'register' 'rm-reg-wrapper2' $RmSourcesSamePsk
        $reg2.ExitCode | Should -Be 0 -Because $reg2.Log
        $reg2.Log | Should -Not -Match 'moved host'
        @((Invoke-Rm 'item.get' @{ hostids = @($hid); output = @('itemid'); inherited = $true }).result).Count | Should -Be $now.Count
    }

    It 'moves the cluster host back to "Kubernetes Cluster by HTTP" when kubernetesMonitoring.templates is turned off again, keeping its items' {
        # The host has the wrapper (the test above); $Rm has kubernetesMonitoring on, its templates off.
        $before = Get-RmHost
        $before[0].parentTemplates.host | Should -Contain 'Kubernetes Cluster by HTTP extended'
        $hid = $before[0].hostid
        $items = @((Invoke-Rm 'item.get' @{ hostids = @($hid); output = @('itemid', 'key_') }).result)
        $items.Count | Should -BeGreaterThan 0
        (Get-ContainerSpec (Get-Manifest $Rm.Docs 'Job' 'rm-zabbix-proxy-register') 'register').Env['ZBX_TEMPLATE'] | Should -Be '"Kubernetes Cluster by HTTP"'
        $reg = Invoke-RmJob $Rm 'rm-zabbix-proxy-register' 'register' 'rm-reg-back'
        $reg.ExitCode | Should -Be 0 -Because $reg.Log
        $reg.Log | Should -Match 'moved host "k8s-rm" \(\d+\) from template "Kubernetes Cluster by HTTP extended" back to "Kubernetes Cluster by HTTP"'
        $reg.Log | Should -Not -Match 'would be linked twice'
        $after = Get-RmHost
        $after[0].parentTemplates.host | Should -Contain 'Kubernetes Cluster by HTTP'
        $after[0].parentTemplates.host | Should -Not -Contain 'Kubernetes Cluster by HTTP extended'
        $after[0].parentTemplates.host | Should -Contain 'ICMP Ping'
        # Unlinked without clearing: the same items (and so their history); the vendor's linked to it again.
        $now = @((Invoke-Rm 'item.get' @{ hostids = @($hid); output = @('itemid', 'key_') }).result)
        foreach ($i in $items) { $now.itemid | Should -Contain $i.itemid }
        @($now | Group-Object key_ | Where-Object Count -gt 1).Count | Should -Be 0
        $vendorId = (Invoke-Rm 'template.get' @{ filter = @{ host = @('Kubernetes Cluster by HTTP') }; output = @('templateid') }).result[0].templateid
        $vendorItems = @((Invoke-Rm 'item.get' @{ templateids = @($vendorId); output = @('itemid', 'key_') }).result)
        $vendorItems.Count | Should -BeGreaterThan 0
        foreach ($vi in $vendorItems) {
            $hi = @($now | Where-Object key_ -eq $vi.key_)
            $hi.Count | Should -Be 1 -Because $vi.key_
            (Invoke-Rm 'item.get' @{ itemids = @($hi[0].itemid); output = @('templateid') }).result[0].templateid | Should -Be $vi.itemid -Because $vi.key_
        }
        # Again: nothing to move, nothing changes.
        $reg2 = Invoke-RmJob $Rm 'rm-zabbix-proxy-register' 'register' 'rm-reg-back2'
        $reg2.ExitCode | Should -Be 0 -Because $reg2.Log
        $reg2.Log | Should -Not -Match 'moved host'
        @((Get-RmHost)[0].parentTemplates.host | Sort-Object) -join ',' | Should -Be (@($after[0].parentTemplates.host | Sort-Object) -join ',')
        @((Invoke-Rm 'item.get' @{ hostids = @($hid); output = @('itemid') }).result).Count | Should -Be $now.Count
    }

    It 'links templates.link of the cluster host on a first install: the import Job leaves it to the register Job, which creates the host' {
        $set = $RmSet + @('clusterName=rmlink', 'proxy.hostname=rmlink-proxy', 'templates.link.k8s-rmlink={ICMP Ping}')
        $r = Invoke-Helm $set 'rm'
        $r.ExitCode | Should -Be 0 -Because $r.Text
        $hostOf = { (Invoke-Rm 'host.get' @{ filter = @{ host = @('k8s-rmlink') }; output = @('hostid'); selectParentTemplates = @('host') }).result }
        & $hostOf | Should -BeNullOrEmpty
        # A host of templates.link that doesn't exist (not the cluster's) still fails the import Job before it imports anything.
        $bad = Invoke-Helm ($set + @('templates.link.rm-no-such-host={ICMP Ping}')) 'rm'
        $badJob = Invoke-RmJob $bad 'rm-zabbix-template-import' 'import' 'rm-link-bad'
        $badJob.ExitCode | Should -Not -Be 0
        $badJob.Log | Should -Match 'templates\.link: host "rm-no-such-host"; not found in Zabbix'
        $badJob.Log | Should -Not -Match 'k8s-rmlink'
        # Hook order: the import Job, then the register Job.
        $imp = Invoke-RmJob $r 'rm-zabbix-template-import' 'import' 'rm-link-imp'
        $imp.ExitCode | Should -Be 0 -Because $imp.Log
        $imp.Log | Should -Match 'templates\.link of host "k8s-rmlink" \(the cluster''s host\): linked by the proxy register Job'
        $reg = Invoke-RmJob $r 'rm-zabbix-proxy-register' 'register' 'rm-link-reg'
        $reg.ExitCode | Should -Be 0 -Because $reg.Log
        $reg.Log | Should -Match 'created host "k8s-rmlink"'
        $reg.Log | Should -Match 'linked template "ICMP Ping" to host "k8s-rmlink" \(templates\.link\)'
        $h = & $hostOf
        @($h[0].parentTemplates.host | Sort-Object) -join ',' | Should -Be 'ICMP Ping,Kubernetes Cluster by HTTP'
        # Again (the next upgrade): nothing changes.
        $imp2 = Invoke-RmJob $r 'rm-zabbix-template-import' 'import' 'rm-link-imp2'
        $imp2.ExitCode | Should -Be 0 -Because $imp2.Log
        $reg2 = Invoke-RmJob $r 'rm-zabbix-proxy-register' 'register' 'rm-link-reg2'
        $reg2.ExitCode | Should -Be 0 -Because $reg2.Log
        $reg2.Log | Should -Match 'host "k8s-rmlink" has template "ICMP Ping" \(templates\.link\)'
        $reg2.Log | Should -Not -Match 'linked template'
        @((& $hostOf)[0].parentTemplates.host | Sort-Object) -join ',' | Should -Be 'ICMP Ping,Kubernetes Cluster by HTTP'
    }

    It 'leaves a cluster host that has the vendor template through another template without the wrapper, with a warning' {
        # A host registered with the vendor template, then moved by hand to a template that links it.
        $set = $RmSet + @('clusterName=rmvia', 'proxy.hostname=rmvia-proxy')
        $r = Invoke-Helm $set 'rm'
        $r.ExitCode | Should -Be 0 -Because $r.Text
        $reg = Invoke-RmJob $r 'rm-zabbix-proxy-register' 'register' 'rm-via-reg'
        $reg.ExitCode | Should -Be 0 -Because $reg.Log
        $hid = (Invoke-Rm 'host.get' @{ filter = @{ host = @('k8s-rmvia') }; output = @('hostid') }).result[0].hostid
        $vendor = (Invoke-Rm 'template.get' @{ filter = @{ host = @('Kubernetes Cluster by HTTP') }; output = @('templateid') }).result[0].templateid
        $tgid = (Invoke-Rm 'templategroup.get' @{ filter = @{ name = @('Templates/Applications') }; output = @('groupid') }).result[0].groupid
        $via = (Invoke-Rm 'template.create' @{ host = 'Test rm via'; groups = @(@{ groupid = $tgid }); templates = @(@{ templateid = $vendor }) }).result.templateids[0]
        $via | Should -Not -BeNullOrEmpty
        Invoke-Rm 'host.update' @{ hostid = $hid; templates = @(@{ templateid = $via }) } | Out-Null
        # The built-in templates on: the wrapper would link the vendor template a second time.
        $on = Invoke-Helm ($set + @('kubernetesMonitoring.templates.enabled=true')) 'rm'
        $on.ExitCode | Should -Be 0 -Because $on.Text
        $imp = Invoke-RmJob $on 'rm-zabbix-template-import' 'import' 'rm-via-imp'
        $imp.ExitCode | Should -Be 0 -Because $imp.Log
        $reg2 = Invoke-RmJob $on 'rm-zabbix-proxy-register' 'register' 'rm-via-reg2'
        $reg2.ExitCode | Should -Be 0 -Because $reg2.Log
        $reg2.Log | Should -Match 'WARNING: host "k8s-rmvia" \(\d+\) has template "Kubernetes Cluster by HTTP" through another template it links \(template ids: \d+\), not directly: not linking "Kubernetes Cluster by HTTP \(extended\)"'
        $reg2.Log | Should -Not -Match 'would be linked twice'
        @((Invoke-Rm 'host.get' @{ hostids = @($hid); output = @('hostid'); selectParentTemplates = @('host') }).result[0].parentTemplates.host) -join ',' | Should -Be 'Test rm via'
    }

    It 'leaves the vendor template to a templates.link template that links it: not linked directly, no move back (the administrator''s own wrapper)' {
        $vendor = (Invoke-Rm 'template.get' @{ filter = @{ host = @('Kubernetes Cluster by HTTP') }; output = @('templateid') }).result[0].templateid
        $tgid = (Invoke-Rm 'templategroup.get' @{ filter = @{ name = @('Templates/Applications') }; output = @('groupid') }).result[0].groupid
        $own = (Invoke-Rm 'template.create' @{ host = 'Test rm own'; groups = @(@{ groupid = $tgid }); templates = @(@{ templateid = $vendor }) }).result.templateids[0]
        $own | Should -Not -BeNullOrEmpty
        $hostOf = { (Invoke-Rm 'host.get' @{ filter = @{ host = @('k8s-rmown') }; output = @('hostid'); selectParentTemplates = @('host') }).result }
        # A first install: the host is created without the vendor template, which "Test rm own" brings.
        $r = Invoke-Helm ($RmSet + @('clusterName=rmown', 'proxy.hostname=rmown-proxy', 'templates.link.k8s-rmown={Test rm own}')) 'rm'
        $r.ExitCode | Should -Be 0 -Because $r.Text
        $reg = Invoke-RmJob $r 'rm-zabbix-proxy-register' 'register' 'rm-own-reg'
        $reg.ExitCode | Should -Be 0 -Because $reg.Log
        $reg.Log | Should -Match 'templates\.link of host "k8s-rmown" has "Test rm own", which links "Kubernetes Cluster by HTTP": not linking "Kubernetes Cluster by HTTP" directly'
        $reg.Log | Should -Match 'created host "k8s-rmown" \(\d+\), monitored by proxy "rmown-proxy", macros set'
        $reg.Log | Should -Match 'linked template "Test rm own" to host "k8s-rmown" \(templates\.link\)'
        @((& $hostOf)[0].parentTemplates.host) -join ',' | Should -Be 'Test rm own'
        # Again: nothing changes.
        $reg2 = Invoke-RmJob $r 'rm-zabbix-proxy-register' 'register' 'rm-own-reg2'
        $reg2.ExitCode | Should -Be 0 -Because $reg2.Log
        $reg2.Log | Should -Match 'host "k8s-rmown" has template "Test rm own" \(templates\.link\)'
        $reg2.Log | Should -Not -Match 'linked template|moved host'
        @((& $hostOf)[0].parentTemplates.host) -join ',' | Should -Be 'Test rm own'
        # The chart's wrapper in ZBX_EXTRA_TEMPLATES with the built-ins off (the render refuses it;
        # given to the script directly): a host on the wrapper stays on it, not moved back.
        $wrapper = (Invoke-Rm 'template.get' @{ filter = @{ host = @('Kubernetes Cluster by HTTP extended') }; output = @('templateid') }).result[0].templateid
        $wrapper | Should -Not -BeNullOrEmpty
        Invoke-Rm 'host.update' @{ hostid = (& $hostOf)[0].hostid; templates = @(@{ templateid = $wrapper }) } | Out-Null
        $pod = Start-RenderedPod -Rendered $r -Workload 'rm-zabbix-proxy-register' -Name "rm-own-wrap-$([guid]::NewGuid().ToString('N').Substring(0, 6))" `
            -Sources $RmSources -SetEnv @{ register = @{ ZBX_EXTRA_TEMPLATES = '"Kubernetes Cluster by HTTP (extended)"' } }
        $c = $pod.Names['register']
        $code = [int](Join-Output (docker wait $c))
        $log = Join-Output (docker logs $c 2>&1)
        $code | Should -Be 0 -Because $log
        $log | Should -Match 'has "Kubernetes Cluster by HTTP \(extended\)", which links "Kubernetes Cluster by HTTP": not linking'
        $log | Should -Match 'host "k8s-rmown" has template "Kubernetes Cluster by HTTP \(extended\)" \(templates\.link\)'
        $log | Should -Not -Match 'moved host|would be linked twice'
        @((& $hostOf)[0].parentTemplates.host) -join ',' | Should -Be 'Kubernetes Cluster by HTTP extended'
    }

    It 'reads the vendor template: {$KUBE.LLD.FILTER.NODE.NOT_MATCHES} = .* filters out every node of the node host prototype''s discovery' {
        # "Kubernetes Cluster by HTTP" creates the "Node <name>" hosts from the host prototype of
        # its rule kube.node.discovery, whose filter (and/or) requires {#NAME} not to match the
        # macro: ".*" matches every name, so no node is discovered.
        $tid = (Invoke-Rm 'template.get' @{ filter = @{ host = @('Kubernetes Cluster by HTTP') }; output = @('templateid')
            selectMacros = @('macro', 'value') }).result
        ($tid[0].macros | Where-Object { $_.macro -eq '{$KUBE.LLD.FILTER.NODE.NOT_MATCHES}' }).value | Should -Be 'CHANGE_IF_NEEDED'
        $rule = (Invoke-Rm 'discoveryrule.get' @{ templateids = @($tid[0].templateid); filter = @{ key_ = @('kube.node.discovery') }; output = @('itemid', 'name')
            selectFilter = 'extend'; selectHostPrototypes = @('host', 'name') }).result
        @($rule).Count | Should -Be 1
        $rule[0].filter.evaltype | Should -Be '1'   # and
        $c = @($rule[0].filter.conditions | Where-Object { $_.value -eq '{$KUBE.LLD.FILTER.NODE.NOT_MATCHES}' })
        $c.Count | Should -Be 1
        $c[0].macro | Should -Be '{#NAME}'
        $c[0].operator | Should -Be '9'   # does not match
        @($rule[0].hostPrototypes).Count | Should -Be 1
        $rule[0].hostPrototypes[0].name | Should -Be 'Node {#NAME}'
        # No other rule of the template uses the macro.
        $all = (Invoke-Rm 'discoveryrule.get' @{ templateids = @($tid[0].templateid); output = @('key_'); selectFilter = 'extend' }).result
        @($all | Where-Object { $_.filter.conditions.value -contains '{$KUBE.LLD.FILTER.NODE.NOT_MATCHES}' }).key_ | Should -Be 'kube.node.discovery'
    }

    It 'sets proxy.register.macros and hideDiscoveredNodes on the cluster host: creates, updates, leaves other macros, removes only what it recorded' {
        $hostOf = { (Invoke-Rm 'host.get' @{ filter = @{ host = @('k8s-rmmac') }; output = @('hostid') }).result }
        $macrosOf = { param($h) @((Invoke-Rm 'usermacro.get' @{ hostids = @($h); output = @('hostmacroid', 'macro', 'value', 'type', 'description') }).result) }
        $macroOf = { param($ms, [string]$name) $ms | Where-Object { $_.macro -eq $name } }
        $recordOf = { param($ms) @(((& $macroOf $ms '{$K8S.REGISTER.MACROS}').value -split ' ') | Where-Object { $_ }) }
        $sources = $RmSources + @{ 'rmmac-sec' = @{ pw = "s3cr3t-value`n"; pw2 = 'other-secret' } }
        $set = $RmSet + @('clusterName=rmmac', 'proxy.hostname=rmmac-proxy')
        $values = {
            param([string]$Name, [string]$Macros)
            $f = Join-Path $TestDrive "$Name.yaml"
            Set-Content -Path $f -Value "proxy:`n  register:`n    macros:$Macros"
            @('-f', $f)
        }
        $first = & $values 'rmmac1' @'

      "{$RM.TEXT}": "one"
      "{$RM.NUM}": 42
      "{$RM.CTX:\"a/b\"}": { value: 'q"uo\te/', description: "desc <1>" }
      "{$RM.SECRET}": { type: secret, secretName: rmmac-sec, key: pw, description: "s" }
      "{$RM.SECRET2}": { type: secret, secretName: rmmac-sec, key: pw2 }
      "{$RM.GONE}": "bye"
      "{$RM.EDITED}": "orig"
'@
        $r = Invoke-Helm $set 'rm' $first
        $r.ExitCode | Should -Be 0 -Because $r.Text
        $j = Invoke-RmJob $r 'rm-zabbix-proxy-register' 'register' 'rm-mac1' $sources
        $j.ExitCode | Should -Be 0 -Because $j.Log
        $j.Log | Should -Match 'created macro \{\$RM\.TEXT\} on host "k8s-rmmac" \(proxy\.register\.macros\)'
        $j.Log | Should -Match 'created macro \{\$RM\.CTX:"a/b"\} on host "k8s-rmmac" \(proxy\.register\.macros\)'
        $j.Log | Should -Match 'created macro \{\$RM\.SECRET\} on host "k8s-rmmac" \(proxy\.register\.macros\)'
        $j.Log | Should -Match 'created macro \{\$KUBE\.LLD\.FILTER\.NODE\.NOT_MATCHES\} on host "k8s-rmmac" \(proxy\.register\.hideDiscoveredNodes\)'
        foreach ($s in 's3cr3t-value', 'other-secret', 'q"uo', 'bye', 'orig') { $j.Log | Should -Not -Match ([regex]::Escape($s)) }
        $hid = (& $hostOf)[0].hostid
        $ms = & $macrosOf $hid
        (& $macroOf $ms '{$RM.TEXT}').value | Should -Be 'one'
        (& $macroOf $ms '{$RM.NUM}').value | Should -Be '42'
        $ctx = & $macroOf $ms '{$RM.CTX:"a/b"}'
        $ctx.value | Should -Be 'q"uo\te/'
        $ctx.description | Should -Be 'desc <1>'
        $ctx.type | Should -Be '0'
        $sec = & $macroOf $ms '{$RM.SECRET}'
        $sec.type | Should -Be '1'
        $sec.description | Should -Be 's'
        # (The API doesn't return secret values; the trailing line break of the Secret is dropped.)
        Invoke-BundledSql "SELECT value FROM hostmacro WHERE hostid = $hid AND macro = '{`$RM.SECRET}'" | Should -Be 's3cr3t-value'
        Invoke-BundledSql "SELECT value FROM hostmacro WHERE hostid = $hid AND macro = '{`$RM.SECRET2}'" | Should -Be 'other-secret'
        $nm = & $macroOf $ms '{$KUBE.LLD.FILTER.NODE.NOT_MATCHES}'
        $nm.value | Should -Be '.*'
        $nm.description | Should -Match 'proxy\.register\.hideDiscoveredNodes'
        # The three macros the Job owns, as before.
        (& $macroOf $ms '{$KUBE.API.URL}').value | Should -Be 'https://kubernetes.default.svc'
        # The record: one entry per macro it set (7 + the node filter).
        $rec = & $recordOf $ms
        $rec.Count | Should -Be 8
        $rec | ForEach-Object { $_ | Should -Match '^\d+:[0-9a-f]{16}:([0-9a-f]{16}|-)$' }
        @($rec | Where-Object { $_ -like '*:-' }).Count | Should -Be 2
        ($rec | Where-Object { $_ -like "$($sec.hostmacroid):*" }) | Should -Not -BeNullOrEmpty

        # The administrator adds a macro, and changes one the Job set.
        Invoke-Rm 'usermacro.create' @{ hostid = $hid; macro = '{$RM.ADMIN}'; value = 'mine' } | Out-Null
        Invoke-Rm 'usermacro.update' @{ hostmacroid = (& $macroOf $ms '{$RM.EDITED}').hostmacroid; value = 'hand-edited-value' } | Out-Null
        # Next upgrade: {$RM.TEXT} changed; {$RM.GONE}, {$RM.EDITED} and {$RM.SECRET2} removed; the node filter off.
        $second = & $values 'rmmac2' @'

      "{$RM.TEXT}": "two"
      "{$RM.NUM}": 42
      "{$RM.CTX:\"a/b\"}": { value: 'q"uo\te/', description: "desc <1>" }
      "{$RM.SECRET}": { type: secret, secretName: rmmac-sec, key: pw, description: "s" }
'@
        $r2 = Invoke-Helm ($set + @('proxy.register.hideDiscoveredNodes=false')) 'rm' $second
        $r2.ExitCode | Should -Be 0 -Because $r2.Text
        $j = Invoke-RmJob $r2 'rm-zabbix-proxy-register' 'register' 'rm-mac2' $sources
        $j.ExitCode | Should -Be 0 -Because $j.Log
        $j.Log | Should -Match 'updated macro \{\$RM\.TEXT\} on host "k8s-rmmac" \(proxy\.register\.macros\)'
        $j.Log | Should -Match 'deleted macro \{\$RM\.GONE\} on host "k8s-rmmac": this Job had set it, and neither proxy\.register\.macros nor hideDiscoveredNodes has it any more'
        $j.Log | Should -Match 'deleted macro \{\$KUBE\.LLD\.FILTER\.NODE\.NOT_MATCHES\} on host "k8s-rmmac"'
        $j.Log | Should -Match 'left macro \{\$RM\.EDITED\} on host "k8s-rmmac" as it is: neither proxy\.register\.macros nor hideDiscoveredNodes has it any more, but it was changed by hand since this Job set it; no longer recorded'
        $j.Log | Should -Match 'NOTE: left the secret macro \{\$RM\.SECRET2\} on host "k8s-rmmac" as it is: .+ a secret value can''t be read back through the API .+ Delete it by hand'
        $j.Log | Should -Not -Match 'RM\.ADMIN'
        foreach ($s in 's3cr3t-value', 'other-secret', 'hand-edited-value', '"two"') { $j.Log | Should -Not -Match ([regex]::Escape($s)) }
        $ms = & $macrosOf $hid
        (& $macroOf $ms '{$RM.TEXT}').value | Should -Be 'two'
        @($ms | Where-Object { $_.macro -eq '{$RM.TEXT}' }).Count | Should -Be 1
        & $macroOf $ms '{$RM.GONE}' | Should -BeNullOrEmpty
        & $macroOf $ms '{$KUBE.LLD.FILTER.NODE.NOT_MATCHES}' | Should -BeNullOrEmpty
        (& $macroOf $ms '{$RM.EDITED}').value | Should -Be 'hand-edited-value'
        (& $macroOf $ms '{$RM.SECRET2}').type | Should -Be '1'
        (& $macroOf $ms '{$RM.ADMIN}').value | Should -Be 'mine'
        (& $macroOf $ms '{$KUBE.API.URL}').value | Should -Be 'https://kubernetes.default.svc'
        $rec = & $recordOf $ms
        $rec.Count | Should -Be 4
        $count = $ms.Count

        # The same again: nothing created or deleted, the record unchanged.
        $j = Invoke-RmJob $r2 'rm-zabbix-proxy-register' 'register' 'rm-mac3' $sources
        $j.ExitCode | Should -Be 0 -Because $j.Log
        $j.Log | Should -Not -Match 'created macro|deleted macro|left '
        $ms = & $macrosOf $hid
        $ms.Count | Should -Be $count
        (& $recordOf $ms) -join ' ' | Should -Be ($rec -join ' ')

        # hideDiscoveredNodes on again, but the macro was set by hand meanwhile: left as it is.
        $hand = (Invoke-Rm 'usermacro.create' @{ hostid = $hid; macro = '{$KUBE.LLD.FILTER.NODE.NOT_MATCHES}'; value = '^worker-' }).result.hostmacroids[0]
        $r4 = Invoke-Helm $set 'rm' $second
        $j = Invoke-RmJob $r4 'rm-zabbix-proxy-register' 'register' 'rm-mac4' $sources
        $j.ExitCode | Should -Be 0 -Because $j.Log
        $j.Log | Should -Match 'left macro \{\$KUBE\.LLD\.FILTER\.NODE\.NOT_MATCHES\} on host "k8s-rmmac" as it is: set by hand, not by this Job \(proxy\.register\.hideDiscoveredNodes doesn''t change it; an entry in proxy\.register\.macros would\)'
        (& $macroOf (& $macrosOf $hid) '{$KUBE.LLD.FILTER.NODE.NOT_MATCHES}').value | Should -Be '^worker-'
        # Turned off again: not the Job's, so not deleted.
        $j = Invoke-RmJob $r2 'rm-zabbix-proxy-register' 'register' 'rm-mac5' $sources
        $j.ExitCode | Should -Be 0 -Because $j.Log
        $j.Log | Should -Not -Match 'NODE\.NOT_MATCHES'
        (& $macroOf (& $macrosOf $hid) '{$KUBE.LLD.FILTER.NODE.NOT_MATCHES}').value | Should -Be '^worker-'
        # Deleted by hand: the next run with it on creates it; changed by hand since, turning it off leaves it.
        Invoke-Rm 'usermacro.delete' @($hand) | Out-Null
        $j = Invoke-RmJob $r4 'rm-zabbix-proxy-register' 'register' 'rm-mac6' $sources
        $j.ExitCode | Should -Be 0 -Because $j.Log
        $j.Log | Should -Match 'created macro \{\$KUBE\.LLD\.FILTER\.NODE\.NOT_MATCHES\} on host "k8s-rmmac" \(proxy\.register\.hideDiscoveredNodes\)'
        $nm = & $macroOf (& $macrosOf $hid) '{$KUBE.LLD.FILTER.NODE.NOT_MATCHES}'
        $nm.value | Should -Be '.*'
        Invoke-Rm 'usermacro.update' @{ hostmacroid = $nm.hostmacroid; value = '^n2$' } | Out-Null
        $j = Invoke-RmJob $r4 'rm-zabbix-proxy-register' 'register' 'rm-mac7' $sources
        $j.ExitCode | Should -Be 0 -Because $j.Log
        $j.Log | Should -Match 'left macro \{\$KUBE\.LLD\.FILTER\.NODE\.NOT_MATCHES\} on host "k8s-rmmac" as it is: changed by hand since this Job set it .+; no longer recorded'
        (& $macroOf (& $macrosOf $hid) '{$KUBE.LLD.FILTER.NODE.NOT_MATCHES}').value | Should -Be '^n2$'

        # An entry in proxy.register.macros wins over a value set by hand.
        $third = & $values 'rmmac3' @'

      "{$KUBE.LLD.FILTER.NODE.NOT_MATCHES}": "^n1$"
'@
        $r8 = Invoke-Helm $set 'rm' $third
        $j = Invoke-RmJob $r8 'rm-zabbix-proxy-register' 'register' 'rm-mac8' $sources
        $j.ExitCode | Should -Be 0 -Because $j.Log
        $j.Log | Should -Match 'updated macro \{\$KUBE\.LLD\.FILTER\.NODE\.NOT_MATCHES\} on host "k8s-rmmac" \(proxy\.register\.macros\)'
        # The ones it no longer has: the unchanged text macros go, the secret one stays.
        $j.Log | Should -Match 'deleted macro \{\$RM\.TEXT\}'
        $j.Log | Should -Match 'deleted macro \{\$RM\.NUM\}'
        $j.Log | Should -Match 'deleted macro \{\$RM\.CTX:"a/b"\}'
        $j.Log | Should -Match 'NOTE: left the secret macro \{\$RM\.SECRET\}'
        $ms = & $macrosOf $hid
        (& $macroOf $ms '{$KUBE.LLD.FILTER.NODE.NOT_MATCHES}').value | Should -Be '^n1$'
        @(& $recordOf $ms).Count | Should -Be 1

        # No macros and the node filter off: the last recorded one goes, and with it the record.
        $r9 = Invoke-Helm ($set + @('proxy.register.hideDiscoveredNodes=false')) 'rm'
        (Get-ContainerSpec (Get-Manifest $r9.Docs 'Job' 'rm-zabbix-proxy-register') 'register').Env.Contains('ZBX_MACROS') | Should -BeFalse
        $j = Invoke-RmJob $r9 'rm-zabbix-proxy-register' 'register' 'rm-mac9' $sources
        $j.ExitCode | Should -Be 0 -Because $j.Log
        $j.Log | Should -Match 'deleted macro \{\$KUBE\.LLD\.FILTER\.NODE\.NOT_MATCHES\}'
        $ms = & $macrosOf $hid
        & $macroOf $ms '{$K8S.REGISTER.MACROS}' | Should -BeNullOrEmpty
        $want = @('{$HTTP.TLS.VERIFY:"Kubernetes Cluster"}', '{$KUBE.API.TOKEN}', '{$KUBE.API.URL}', '{$RM.ADMIN}', '{$RM.EDITED}', '{$RM.SECRET2}', '{$RM.SECRET}') | Sort-Object
        $have = @($ms.macro) | Sort-Object
        ($have -join ',') | Should -Be ($want -join ',')
    }

    It 'renames 30 recorded macros at once, sets .* again on a node filter it owns, takes back its own .*, and finds the other spelling of a context' {
        $hostOf = { (Invoke-Rm 'host.get' @{ filter = @{ host = @('k8s-rmren') }; output = @('hostid') }).result }
        $macrosOf = { param($h) @((Invoke-Rm 'usermacro.get' @{ hostids = @($h); output = @('hostmacroid', 'macro', 'value', 'type', 'description') }).result) }
        $macroOf = { param($ms, [string]$name) $ms | Where-Object { $_.macro -eq $name } }
        $recordOf = { param($ms) @(((& $macroOf $ms '{$K8S.REGISTER.MACROS}').value -split ' ') | Where-Object { $_ }) }
        # (With node agents: hideDiscoveredNodes adds the node filter, the 31st macro.)
        $set = $RmSet + @('clusterName=rmren', 'proxy.hostname=rmren-proxy')
        $values = {
            param([string]$Name, [string[]]$Lines)
            $f = Join-Path $TestDrive "$Name.yaml"
            Set-Content -Path $f -Value ("proxy:`n  register:`n    macros:" + $(if ($Lines) { ($Lines | ForEach-Object { "`n      $_" }) -join '' } else { ' {}' }))
            @('-f', $f)
        }
        $a = 1..30 | ForEach-Object { '"{$RMREN.A' + $_.ToString('00') + '}": "a' + $_ + '"' }
        $b = 1..30 | ForEach-Object { '"{$RMREN.B' + $_.ToString('00') + '}": "b' + $_ + '"' }
        $r = Invoke-Helm $set 'rm' (& $values 'rmren1' $a)
        $r.ExitCode | Should -Be 0 -Because $r.Text
        $j = Invoke-RmJob $r 'rm-zabbix-proxy-register' 'register' 'rm-ren1'
        $j.ExitCode | Should -Be 0 -Because $j.Log
        $hid = (& $hostOf)[0].hostid
        $ms = & $macrosOf $hid
        @(& $recordOf $ms).Count | Should -Be 31
        # A record entry for a macro deleted by hand since: forgotten.
        Invoke-Rm 'usermacro.delete' @((& $macroOf $ms '{$RMREN.A01}').hostmacroid) | Out-Null

        # All 30 renamed in one run: the old ones go first, so the record never lists both.
        $r = Invoke-Helm $set 'rm' (& $values 'rmren2' $b)
        $r.ExitCode | Should -Be 0 -Because $r.Text
        $j = Invoke-RmJob $r 'rm-zabbix-proxy-register' 'register' 'rm-ren2'
        $j.ExitCode | Should -Be 0 -Because $j.Log
        ([regex]::Matches($j.Log, 'deleted macro \{\$RMREN\.A')).Count | Should -Be 29
        ([regex]::Matches($j.Log, 'created macro \{\$RMREN\.B')).Count | Should -Be 30
        $j.Log | Should -Not -Match 'RMREN\.A01'
        $ms = & $macrosOf $hid
        @($ms | Where-Object { $_.macro -like '{$RMREN.A*' }).Count | Should -Be 0
        @($ms | Where-Object { $_.macro -like '{$RMREN.B*' }).Count | Should -Be 30
        $rec = & $recordOf $ms
        $rec.Count | Should -Be 31
        $ids = @($ms | Where-Object { $_.macro -like '{$RMREN.B*' -or $_.macro -eq '{$KUBE.LLD.FILTER.NODE.NOT_MATCHES}' } | ForEach-Object hostmacroid) | Sort-Object
        (@($rec | ForEach-Object { ($_ -split ':')[0] }) | Sort-Object) -join ',' | Should -Be ($ids -join ',')

        # The node filter set by an entry, then the entry removed with hideDiscoveredNodes still
        # on: the Job set it and it is unchanged, so it is set to .* again.
        $r = Invoke-Helm $set 'rm' (& $values 'rmren3' @('"{$KUBE.LLD.FILTER.NODE.NOT_MATCHES}": "^master"'))
        $j = Invoke-RmJob $r 'rm-zabbix-proxy-register' 'register' 'rm-ren3'
        $j.ExitCode | Should -Be 0 -Because $j.Log
        $j.Log | Should -Match 'updated macro \{\$KUBE\.LLD\.FILTER\.NODE\.NOT_MATCHES\} on host "k8s-rmren" \(proxy\.register\.macros\)'
        (& $macroOf (& $macrosOf $hid) '{$KUBE.LLD.FILTER.NODE.NOT_MATCHES}').value | Should -Be '^master'
        $r = Invoke-Helm $set 'rm' (& $values 'rmren4' @())
        $j = Invoke-RmJob $r 'rm-zabbix-proxy-register' 'register' 'rm-ren4'
        $j.ExitCode | Should -Be 0 -Because $j.Log
        $j.Log | Should -Match 'updated macro \{\$KUBE\.LLD\.FILTER\.NODE\.NOT_MATCHES\} on host "k8s-rmren" \(proxy\.register\.hideDiscoveredNodes\)'
        $ms = & $macrosOf $hid
        $nm = & $macroOf $ms '{$KUBE.LLD.FILTER.NODE.NOT_MATCHES}'
        $nm.value | Should -Be '.*'
        $nm.description | Should -Match 'proxy\.register\.hideDiscoveredNodes'
        @(& $recordOf $ms).Count | Should -Be 1
        @(& $recordOf $ms)[0] | Should -BeLike "$($nm.hostmacroid):*"

        # A run that failed after creating the node filter, before recording it (the record
        # deleted here): the next run takes it as its own (its value and description), so
        # turning hideDiscoveredNodes off deletes it.
        Invoke-Rm 'usermacro.delete' @((& $macroOf $ms '{$K8S.REGISTER.MACROS}').hostmacroid) | Out-Null
        $j = Invoke-RmJob $r 'rm-zabbix-proxy-register' 'register' 'rm-ren5'
        $j.ExitCode | Should -Be 0 -Because $j.Log
        $j.Log | Should -Match 'recorded macro \{\$KUBE\.LLD\.FILTER\.NODE\.NOT_MATCHES\} on host "k8s-rmren" as set by this Job \(proxy\.register\.hideDiscoveredNodes\)'
        $j.Log | Should -Not -Match 'left macro'
        @(& $recordOf (& $macrosOf $hid)).Count | Should -Be 1
        $r = Invoke-Helm ($set + @('proxy.register.hideDiscoveredNodes=false')) 'rm' (& $values 'rmren6' @())
        $j = Invoke-RmJob $r 'rm-zabbix-proxy-register' 'register' 'rm-ren6'
        $j.ExitCode | Should -Be 0 -Because $j.Log
        $j.Log | Should -Match 'deleted macro \{\$KUBE\.LLD\.FILTER\.NODE\.NOT_MATCHES\}'
        & $macroOf (& $macrosOf $hid) '{$KUBE.LLD.FILTER.NODE.NOT_MATCHES}' | Should -BeNullOrEmpty

        # {$X:abc} and {$X:"abc"} are one macro to Zabbix: an entry finds the one made by hand in
        # the other spelling, and owns it from then on (deleted when the entry goes).
        Invoke-Rm 'usermacro.create' @{ hostid = $hid; macro = '{$RMREN.CTX:"abc"}'; value = 'by-hand' } | Out-Null
        $r = Invoke-Helm ($set + @('proxy.register.hideDiscoveredNodes=false')) 'rm' (& $values 'rmren7' @('"{$RMREN.CTX:abc}": "chart"'))
        $r.ExitCode | Should -Be 0 -Because $r.Text
        $j = Invoke-RmJob $r 'rm-zabbix-proxy-register' 'register' 'rm-ren7'
        $j.ExitCode | Should -Be 0 -Because $j.Log
        $j.Log | Should -Match 'updated macro \{\$RMREN\.CTX:abc\} on host "k8s-rmren" \(proxy\.register\.macros\)'
        $ctx = @(& $macrosOf $hid | Where-Object { $_.macro -like '{$RMREN.CTX*' })
        $ctx.Count | Should -Be 1
        $ctx[0].value | Should -Be 'chart'
        $r = Invoke-Helm ($set + @('proxy.register.hideDiscoveredNodes=false')) 'rm' (& $values 'rmren8' @())
        $j = Invoke-RmJob $r 'rm-zabbix-proxy-register' 'register' 'rm-ren8'
        $j.ExitCode | Should -Be 0 -Because $j.Log
        $j.Log | Should -Match 'deleted macro \{\$RMREN\.CTX:"abc"\}'
        @(& $macrosOf $hid | Where-Object { $_.macro -like '{$RMREN.*' }).Count | Should -Be 0
    }

    It 'never takes a quoted context starting with regex: for a regular expression, nor the other way round' {
        # {$X:"regex:a"} is the context "regex:a", {$X:regex:a} the regular expression a: two
        # macros to Zabbix. An entry of one spelling leaves a macro made by hand in the other.
        $hostOf = { (Invoke-Rm 'host.get' @{ filter = @{ host = @('k8s-rmrgx') }; output = @('hostid') }).result }
        $macrosOf = { param($h) @((Invoke-Rm 'usermacro.get' @{ hostids = @($h); output = @('hostmacroid', 'macro', 'value', 'type', 'description') }).result) }
        $macroOf = { param($ms, [string]$name) $ms | Where-Object { $_.macro -eq $name } }
        $recordOf = { param($ms) @(((& $macroOf $ms '{$K8S.REGISTER.MACROS}').value -split ' ') | Where-Object { $_ }) }
        $set = $RmSet + @('clusterName=rmrgx', 'proxy.hostname=rmrgx-proxy', 'proxy.register.hideDiscoveredNodes=false')
        $values = {
            param([string]$Name, [string[]]$Lines)
            $f = Join-Path $TestDrive "$Name.yaml"
            Set-Content -Path $f -Value ("proxy:`n  register:`n    macros:" + $(if ($Lines) { ($Lines | ForEach-Object { "`n      $_" }) -join '' } else { ' {}' }))
            @('-f', $f)
        }
        # The host first, then the macros made by hand.
        $r = Invoke-Helm $set 'rm' (& $values 'rmrgx0' @())
        $r.ExitCode | Should -Be 0 -Because $r.Text
        $j = Invoke-RmJob $r 'rm-zabbix-proxy-register' 'register' 'rm-rgx0'
        $j.ExitCode | Should -Be 0 -Because $j.Log
        $hid = (& $hostOf)[0].hostid
        $handRe = (Invoke-Rm 'usermacro.create' @{ hostid = $hid; macro = '{$RMRGX.A:regex:a}'; value = 'hand-regex' }).result.hostmacroids[0]
        $handCtx = (Invoke-Rm 'usermacro.create' @{ hostid = $hid; macro = '{$RMRGX.B:"regex:b"}'; value = 'hand-context' }).result.hostmacroids[0]
        $handRe | Should -Not -BeNullOrEmpty
        $handCtx | Should -Not -BeNullOrEmpty

        $r = Invoke-Helm $set 'rm' (& $values 'rmrgx1' @('"{$RMRGX.A:\"regex:a\"}": "chart-context"', '"{$RMRGX.B:regex:b}": "chart-regex"'))
        $r.ExitCode | Should -Be 0 -Because $r.Text
        # Twice: the second run finds the same two macros (no flip to the ones made by hand).
        foreach ($n in 'rm-rgx1', 'rm-rgx2') {
            $j = Invoke-RmJob $r 'rm-zabbix-proxy-register' 'register' $n
            $j.ExitCode | Should -Be 0 -Because $j.Log
            if ($n -eq 'rm-rgx1') {
                $j.Log | Should -Match 'created macro \{\$RMRGX\.A:"regex:a"\} on host "k8s-rmrgx" \(proxy\.register\.macros\)'
                $j.Log | Should -Match 'created macro \{\$RMRGX\.B:regex:b\} on host "k8s-rmrgx" \(proxy\.register\.macros\)'
            } else {
                # (Each run sets every entry's macro again: the Job's own two.)
                $j.Log | Should -Match 'updated macro \{\$RMRGX\.A:"regex:a"\} on host "k8s-rmrgx"'
                $j.Log | Should -Match 'updated macro \{\$RMRGX\.B:regex:b\} on host "k8s-rmrgx"'
                $j.Log | Should -Not -Match 'created macro|deleted macro|left '
            }
            $j.Log | Should -Not -Match 'RMRGX\.A:regex:a|RMRGX\.B:"regex:b"|hand-|chart-'
            $ms = & $macrosOf $hid
            (& $macroOf $ms '{$RMRGX.A:regex:a}').value | Should -Be 'hand-regex'
            (& $macroOf $ms '{$RMRGX.A:"regex:a"}').value | Should -Be 'chart-context'
            (& $macroOf $ms '{$RMRGX.B:"regex:b"}').value | Should -Be 'hand-context'
            (& $macroOf $ms '{$RMRGX.B:regex:b}').value | Should -Be 'chart-regex'
            $rec = & $recordOf $ms
            $rec.Count | Should -Be 2
            @($rec | Where-Object { $_ -like "${handRe}:*" -or $_ -like "${handCtx}:*" }).Count | Should -Be 0
        }

        # The entries removed: the Job's two go, the ones made by hand stay.
        $r = Invoke-Helm $set 'rm' (& $values 'rmrgx3' @())
        $j = Invoke-RmJob $r 'rm-zabbix-proxy-register' 'register' 'rm-rgx3'
        $j.ExitCode | Should -Be 0 -Because $j.Log
        $j.Log | Should -Match 'deleted macro \{\$RMRGX\.A:"regex:a"\}'
        $j.Log | Should -Match 'deleted macro \{\$RMRGX\.B:regex:b\}'
        $ms = & $macrosOf $hid
        (@($ms | Where-Object { $_.macro -like '{$RMRGX.*' }).macro | Sort-Object) -join ',' | Should -Be '{$RMRGX.A:regex:a},{$RMRGX.B:"regex:b"}'
        (& $macroOf $ms '{$RMRGX.A:regex:a}').value | Should -Be 'hand-regex'
        (& $macroOf $ms '{$RMRGX.B:"regex:b"}').value | Should -Be 'hand-context'
        & $macroOf $ms '{$K8S.REGISTER.MACROS}' | Should -BeNullOrEmpty
    }

    It 'fails clearly on a secret macro whose value file is missing, without logging values' {
        $f = Join-Path $TestDrive 'rmmacmiss.yaml'
        Set-Content -Path $f -Value "proxy:`n  register:`n    macros:`n      `"{`$RM.SECRET}`": { type: secret, secretName: rmmacmiss-sec, key: pw }"
        $r = Invoke-Helm ($RmSet + @('clusterName=rmmacmiss', 'proxy.hostname=rmmacmiss-proxy')) 'rm' @('-f', $f)
        $r.ExitCode | Should -Be 0 -Because $r.Text
        # (A missing Secret or key keeps the pod from starting; given to the script directly.)
        $pod = Start-RenderedPod -Rendered $r -Workload 'rm-zabbix-proxy-register' -Name "rm-macmiss-$([guid]::NewGuid().ToString('N').Substring(0, 6))" `
            -Sources ($RmSources + @{ 'rmmacmiss-sec' = @{ pw = 'never-logged' } }) `
            -SetEnv @{ register = @{ ZBX_MACROS = "secret`t`"{`$RM.SECRET}`"`t/run/secrets/register-macros/m9`t" } }
        $c = $pod.Names['register']
        $code = [int](Join-Output (docker wait $c))
        $log = Join-Output (docker logs $c 2>&1)
        $code | Should -Not -Be 0
        $log | Should -Match 'no file /run/secrets/register-macros/m9 with the value of macro \{\$RM\.SECRET\} \(proxy\.register\.macros: its Secret and key\)'
        $log | Should -Not -Match 'never-logged'
        (Invoke-Rm 'host.get' @{ filter = @{ host = @('k8s-rmmacmiss') } }).result | Should -BeNullOrEmpty
        (Invoke-Rm 'proxy.get' @{ filter = @{ name = @('rmmacmiss-proxy') } }).result | Should -BeNullOrEmpty
    }

    It 'fails clearly, changing nothing, on a secret macro value with <Why>' -ForEach @(
        @{ Why = 'a line break inside'; Value = "line one`nline two"; Secret = 'line one|line two'; Fail = 'must be one line without control characters' }
        @{ Why = 'a tab'; Value = "tab-before`ttab-after"; Secret = 'tab-before|tab-after'; Fail = 'must be one line without control characters' }
        @{ Why = 'a control character'; Value = "ctl-before$([char]1)ctl-after"; Secret = 'ctl-before|ctl-after'; Fail = 'must be one line without control characters' }
        # 2049 characters of two bytes each (4098 bytes): counted as characters, as Zabbix does.
        @{ Why = 'more than 2048 characters'; Value = ([string][char]0xE9 * 2049); Secret = ([string][char]0xE9 * 8); Fail = 'is longer than the 2048 characters Zabbix allows' }
    ) {
        $f = Join-Path $TestDrive 'rmmacbad.yaml'
        Set-Content -Path $f -Value "proxy:`n  register:`n    macros:`n      `"{`$RM.SECRET}`": { type: secret, secretName: rmmacbad-sec, key: pw }"
        $r = Invoke-Helm ($RmSet + @('clusterName=rmmacbad', 'proxy.hostname=rmmacbad-proxy')) 'rm' @('-f', $f)
        $r.ExitCode | Should -Be 0 -Because $r.Text
        $j = Invoke-RmJob $r 'rm-zabbix-proxy-register' 'register' 'rm-macbad' ($RmSources + @{ 'rmmacbad-sec' = @{ pw = $Value } })
        $j.ExitCode | Should -Not -Be 0
        $j.Log | Should -Match ('the value of macro \{\$RM\.SECRET\} \(proxy\.register\.macros, from its Secret\) ' + $Fail)
        $j.Log | Should -Not -Match $Secret
        (Invoke-Rm 'host.get' @{ filter = @{ host = @('k8s-rmmacbad') } }).result | Should -BeNullOrEmpty
        (Invoke-Rm 'proxy.get' @{ filter = @{ name = @('rmmacbad-proxy') } }).result | Should -BeNullOrEmpty
    }

    It 'sets a secret of 2048 multi-byte characters, leaves a secret node filter it set, and ignores glob characters in a hand-edited record' {
        $hostOf = { (Invoke-Rm 'host.get' @{ filter = @{ host = @('k8s-rmsec') }; output = @('hostid') }).result }
        $macrosOf = { param($h) @((Invoke-Rm 'usermacro.get' @{ hostids = @($h); output = @('hostmacroid', 'macro', 'value', 'type', 'description') }).result) }
        $macroOf = { param($ms, [string]$name) $ms | Where-Object { $_.macro -eq $name } }
        $recordOf = { param($ms) @(((& $macroOf $ms '{$K8S.REGISTER.MACROS}').value -split ' ') | Where-Object { $_ }) }
        $long = [string][char]0xE9 * 2048
        $sources = $RmSources + @{ 'rmsec-sec' = @{ long = $long; nm = 'node-filter-secret' } }
        $set = $RmSet + @('clusterName=rmsec', 'proxy.hostname=rmsec-proxy', 'proxy.register.hideDiscoveredNodes=true')
        $values = {
            param([string]$Name, [string]$Macros)
            $f = Join-Path $TestDrive "$Name.yaml"
            Set-Content -Path $f -Value "proxy:`n  register:`n    macros:$Macros"
            @('-f', $f)
        }
        # The node filter set by a secret entry (an entry wins over hideDiscoveredNodes).
        $r = Invoke-Helm $set 'rm' (& $values 'rmsec1' @'

      "{$RM.KEEP}": "keep"
      "{$RM.LONG}": { type: secret, secretName: rmsec-sec, key: long }
      "{$KUBE.LLD.FILTER.NODE.NOT_MATCHES}": { type: secret, secretName: rmsec-sec, key: nm }
'@)
        $r.ExitCode | Should -Be 0 -Because $r.Text
        $j = Invoke-RmJob $r 'rm-zabbix-proxy-register' 'register' 'rm-sec1' $sources
        $j.ExitCode | Should -Be 0 -Because $j.Log
        $j.Log | Should -Match 'created macro \{\$RM\.LONG\} on host "k8s-rmsec" \(proxy\.register\.macros\)'
        $j.Log | Should -Match 'created macro \{\$KUBE\.LLD\.FILTER\.NODE\.NOT_MATCHES\} on host "k8s-rmsec" \(proxy\.register\.macros\)'
        $j.Log | Should -Not -Match ([string][char]0xE9 * 8)
        $j.Log | Should -Not -Match 'node-filter-secret'
        $hid = (& $hostOf)[0].hostid
        Invoke-BundledSql "SELECT char_length(value) FROM hostmacro WHERE hostid = $hid AND macro = '{`$RM.LONG}'" | Should -Be '2048'
        (Invoke-BundledSql "SELECT value = '$long' FROM hostmacro WHERE hostid = $hid AND macro = '{`$RM.LONG}'") | Should -Be 't'
        $ms = & $macrosOf $hid
        $rec = & $recordOf $ms
        $rec.Count | Should -Be 3
        $keep = @($rec | Where-Object { $_ -like "$((& $macroOf $ms '{$RM.KEEP}').hostmacroid):*" })
        $keep.Count | Should -Be 1

        # An administrator edits the record: entries with glob characters (never expanded, and
        # not well-formed: ignored and dropped).
        Invoke-Rm 'usermacro.update' @{ hostmacroid = (& $macroOf $ms '{$K8S.REGISTER.MACROS}').hostmacroid
            value = (($rec + @('*', '/*', '?:[0-9a-f]*:-', '1*:0123456789abcdef:-')) -join ' ') } | Out-Null

        # The secret entries removed, hideDiscoveredNodes still on: the secret node filter the Job
        # set is not overwritten with .* (its value can't be checked), but left and dropped from
        # the record, like the other secret one.
        $r2 = Invoke-Helm $set 'rm' (& $values 'rmsec2' @'

      "{$RM.KEEP}": "keep"
'@)
        $r2.ExitCode | Should -Be 0 -Because $r2.Text
        $j = Invoke-RmJob $r2 'rm-zabbix-proxy-register' 'register' 'rm-sec2' $sources
        $j.ExitCode | Should -Be 0 -Because $j.Log
        $j.Log | Should -Match 'NOTE: left the secret macro \{\$KUBE\.LLD\.FILTER\.NODE\.NOT_MATCHES\} on host "k8s-rmsec" as it is: this Job set it \(proxy\.register\.macros no longer has it\), but a secret value can''t be read back through the API .+proxy\.register\.hideDiscoveredNodes doesn''t change it.+; no longer recorded'
        $j.Log | Should -Match 'NOTE: left the secret macro \{\$RM\.LONG\} on host "k8s-rmsec" as it is'
        $j.Log | Should -Not -Match 'created macro|deleted macro|NOT_MATCHES\} on host "k8s-rmsec" \(proxy'
        $j.Log | Should -Not -Match 'node-filter-secret'
        $ms = & $macrosOf $hid
        $nm = & $macroOf $ms '{$KUBE.LLD.FILTER.NODE.NOT_MATCHES}'
        $nm.type | Should -Be '1'
        Invoke-BundledSql "SELECT value FROM hostmacro WHERE hostid = $hid AND macro = '{`$KUBE.LLD.FILTER.NODE.NOT_MATCHES}'" | Should -Be 'node-filter-secret'
        (& $macroOf $ms '{$RM.LONG}').type | Should -Be '1'
        # Only the well-formed entry of the wanted macro is left.
        (& $recordOf $ms) -join ' ' | Should -Be ($keep -join ' ')

        # The next run: the node filter is no longer recorded, so it is as if set by hand.
        $j = Invoke-RmJob $r2 'rm-zabbix-proxy-register' 'register' 'rm-sec3' $sources
        $j.ExitCode | Should -Be 0 -Because $j.Log
        $j.Log | Should -Match 'left macro \{\$KUBE\.LLD\.FILTER\.NODE\.NOT_MATCHES\} on host "k8s-rmsec" as it is: set by hand, not by this Job'
        Invoke-BundledSql "SELECT value FROM hostmacro WHERE hostid = $hid AND macro = '{`$KUBE.LLD.FILTER.NODE.NOT_MATCHES}'" | Should -Be 'node-filter-secret'
    }

    AfterAll {
        if ($RmProxyPod) { docker rm -f @($RmProxyPod.Names.Values) $RmProxyPod.Holder 2>$null | Out-Null }
        docker rm -f "$Id-rm-node-agent" 2>$null | Out-Null
        if ($RmSession) {
            $hosts = @((Invoke-Rm 'host.get' @{ filter = @{ host = @('k8s-rm', 'k8s-rmbad', 'rm-test-node', 'k8s-rmlink', 'k8s-rmvia', 'k8s-rmown', 'k8s-rmmac', 'k8s-rmmacbad', 'k8s-rmren', 'k8s-rmmacmiss', 'k8s-rmsec', 'k8s-rmrgx') }; output = @('hostid') }).result.hostid | Where-Object { $_ })
            if ($hosts) { Invoke-Rm 'host.delete' $hosts | Out-Null }
            $tpls = @((Invoke-Rm 'template.get' @{ filter = @{ host = @('Test rm via', 'Test rm own') }; output = @('templateid') }).result.templateid | Where-Object { $_ })
            if ($tpls) { Invoke-Rm 'template.delete' $tpls | Out-Null }
            $actions = @((Invoke-Rm 'action.get' @{ filter = @{ name = @('k8s node agents (rm)') } }).result.actionid | Where-Object { $_ })
            if ($actions) { Invoke-Rm 'action.delete' $actions | Out-Null }
            $proxies = @((Invoke-Rm 'proxy.get' @{ filter = @{ name = @('rm-proxy', 'rm-bad-proxy', 'rm-dup-proxy', 'rm-other-proxy', 'rm-hand-proxy', 'rmlink-proxy', 'rmvia-proxy', 'rmown-proxy', 'rmmac-proxy', 'rmmacbad-proxy', 'rmren-proxy', 'rmmacmiss-proxy', 'rmsec-proxy', 'rmrgx-proxy') } }).result.proxyid | Where-Object { $_ })
            if ($proxies) { Invoke-Rm 'proxy.delete' $proxies | Out-Null }
            $records = @((Invoke-Rm 'usermacro.get' @{ globalmacro = $true; output = @('globalmacroid'); search = @{ macro = '{$K8S.PROXY.CLUSTER:' } }).result.globalmacroid | Where-Object { $_ })
            if ($records) { Invoke-Rm 'usermacro.deleteglobal' $records | Out-Null }
            if ($RmTokenId) { Invoke-Rm 'token.delete' @($RmTokenId) | Out-Null }
            Invoke-Rm 'user.logout' @() | Out-Null
        }
        # The record and the autoregistration PSK the setup Jobs set: later Describes start from
        # a server without them (another identity would be refused).
        Reset-ArPsk
    }
}

Describe 'Zabbix templates: import Job and template-sync (bundled)' {
    # The template import Job (kubernetesMonitoring.templates, templates.import, templates.link)
    # and the template-sync container (templates.folder), run like their manifests against the
    # bundled stack's API.
    BeforeAll {
        $script:TplSession = Get-ApiToken $BBase 'Admin' $BAdminPassword
        function Invoke-Tpl([string]$Method, $Params) { Invoke-ZabbixApi -Base $BBase -Method $Method -Token $TplSession -Params $Params }
        # A fixed UUIDv4 (32 hex digits, as Zabbix wants it) for a name, so a file imported again
        # updates the same template.
        function Get-TplUuid([string]$Name) {
            $h = ([Security.Cryptography.MD5]::HashData([Text.Encoding]::UTF8.GetBytes($Name)) | ForEach-Object { $_.ToString('x2') }) -join ''
            $h.Substring(0, 12) + '4' + $h.Substring(13, 3) + '8' + $h.Substring(17)
        }
        # A Zabbix 8.0 template export (YAML) with trapper items "<key>" named "<name>", linking $Links.
        function New-TplYaml([string]$Name, [hashtable]$Items, [string[]]$Links = @()) {
            $y = "zabbix_export:`n  version: '8.0'`n  template_groups:`n    - uuid: a571c0d144b14fd4a87a9d9b2aa9fcd6`n      name: Templates/Applications`n"
            $y += "  templates:`n    - uuid: $(Get-TplUuid $Name)`n      template: '$Name'`n      name: '$Name'`n"
            if ($Links) { $y += "      templates:`n" + (($Links | ForEach-Object { "        - name: '$_'`n" }) -join '') }
            $y += "      groups:`n        - name: Templates/Applications`n"
            if ($Items.Count) {
                $y += "      items:`n"
                foreach ($k in ($Items.Keys | Sort-Object)) {
                    $y += "        - uuid: $(Get-TplUuid "$Name/$k")`n          name: '$($Items[$k])'`n          type: TRAP`n          key: $k`n"
                }
            }
            $y
        }
        function Get-Tpl([string]$Name) {
            (Invoke-Tpl 'template.get' @{ filter = @{ host = @($Name) }; output = @('templateid', 'host', 'name')
                selectParentTemplates = @('host'); selectItems = @('itemid', 'key_', 'name') }).result
        }
        function Export-Tpl([string[]]$Names) {
            $ids = @(foreach ($n in $Names) { (Get-Tpl $n).templateid })
            (Invoke-Tpl 'configuration.export' @{ format = 'yaml'; options = @{ templates = $ids } }).result
        }

        # The user's templates: a_child links z_base (name order is the wrong order), plus JSON.
        $script:TplFiles = @{
            'a_child.yaml' = New-TplYaml 'Test tpl child' @{ 'test.child' = 'Child item' } @('Test tpl base')
            'z_base.yaml'  = New-TplYaml 'Test tpl base' @{ 'test.base.a' = 'Base item A'; 'test.base.b' = 'Base item B' }
            't.json'       = '{"zabbix_export":{"version":"8.0","template_groups":[{"uuid":"a571c0d144b14fd4a87a9d9b2aa9fcd6","name":"Templates/Applications"}],"templates":[{"uuid":"' + (Get-TplUuid 'Test tpl json') + '","template":"Test tpl json","name":"Test tpl json","groups":[{"name":"Templates/Applications"}]}]}}'
        }
        $script:TplFileArgs = @(foreach ($k in $TplFiles.Keys) {
            $p = Join-Path $Work "tpl-$k"
            [IO.File]::WriteAllText($p, $TplFiles[$k])
            '--set-file'; "templates.import.$($k -replace '\.', '\.')=$p"
        })
        # Hosts to link to (the Job never creates hosts).
        $gid = (Invoke-Tpl 'hostgroup.get' @{ filter = @{ name = @('Linux servers') } }).result[0].groupid
        $vendor = (Get-Tpl 'Kubernetes Cluster by HTTP').templateid
        foreach ($h in @{ host = 'tpl-host' }, @{ host = 'tpl-vendor'; templates = @(@{ templateid = $vendor }) }) {
            Invoke-Tpl 'host.create' ($h + @{ groups = @(@{ groupid = $gid }) }) | Out-Null
        }
        $script:TplSet = @('kubernetesMonitoring.enabled=true', 'kubernetesMonitoring.templates.enabled=true',
            'templates.link.tpl-host={Test tpl child,Kubernetes Cluster by HTTP (extended)}')

        # Renders the chart and runs the template import Job's pod to completion.
        function Invoke-TplJob([string[]]$Set = $TplSet, [string]$Name = 'tpl', [hashtable]$Sources = @{}, [string[]]$Extra = $TplFileArgs) {
            $r = Invoke-Helm $Set 't' $Extra
            if ($r.ExitCode -ne 0) { throw "helm template failed: $($r.Text)" }
            $src = @{ 't-zabbix-admin' = @{ password = $BAdminPassword } }
            foreach ($k in $Sources.Keys) { $src[$k] = $Sources[$k] }
            $pod = Start-RenderedPod -Rendered $r -Workload 't-zabbix-template-import' -Name "$Name-$([guid]::NewGuid().ToString('N').Substring(0, 6))" `
                -Sources $src -SetEnv @{ import = @{ ZBX_API_URL = "$BBase/api_jsonrpc.php"; ZBX_IMPORT_TIMEOUT = '60' } }
            $c = $pod.Names['import']
            $code = docker wait $c
            [pscustomobject]@{ ExitCode = [int](Join-Output $code); Log = (Join-Output (docker logs $c 2>&1)); Rendered = $r }
        }
        $activeSessions = "SELECT count(*) FROM sessions s JOIN users u ON u.userid = s.userid WHERE u.username = 'Admin' AND s.status = 0"
        $script:TplSessionsBefore = Invoke-BundledSql $activeSessions
        $script:Tpl1 = Invoke-TplJob -Name 'tpl1'
        $script:TplNames = @('Kubernetes PVC usage by HTTP', 'Kubernetes Cluster by HTTP extended', 'Test tpl child', 'Test tpl base', 'Test tpl json')
        $script:TplExport1 = Export-Tpl $TplNames
        $script:TplItems1 = @(foreach ($n in $TplNames) { (Get-Tpl $n).items.itemid })
        $script:Tpl2 = Invoke-TplJob -Name 'tpl2'
        $script:TplExport2 = Export-Tpl $TplNames
        $script:TplItems2 = @(foreach ($n in $TplNames) { (Get-Tpl $n).items.itemid })
        $script:TplSessionsAfter = Invoke-BundledSql $activeSessions
    }

    It 'imports the built-in templates, then the user''s in passes (YAML and JSON), then links' {
        $Tpl1.ExitCode | Should -Be 0 -Because $Tpl1.Log
        $Tpl1.Log | Should -Match 'imported kubernetes_pvc_usage\.yaml(.|\n)*imported kubernetes_cluster_extended\.yaml'
        $Tpl1.Log | Should -Match 'imported t\.json \(json\)'
        # a_child links z_base: tried again after it.
        $Tpl1.Log | Should -Match 'trying again after the templates imported in this pass: a_child\.yaml'
        $Tpl1.Log | Should -Match 'imported z_base\.yaml \(yaml\)(.|\n)*imported a_child\.yaml \(yaml\)'
        $Tpl1.Log | Should -Match 'linked template "Test tpl child" to host "tpl-host"'
        $Tpl1.Log | Should -Match 'linked template "Kubernetes Cluster by HTTP \(extended\)" to host "tpl-host"'
        $w = Get-Tpl 'Kubernetes Cluster by HTTP extended'
        $w.name | Should -Be 'Kubernetes Cluster by HTTP (extended)'
        @($w.parentTemplates.host | Sort-Object) -join ',' | Should -Be 'Kubernetes Cluster by HTTP,Kubernetes PVC usage by HTTP'
        @((Get-Tpl 'Kubernetes PVC usage by HTTP').items.key_ | Sort-Object) -join ',' | Should -Be 'kube.pvc.usage.errors,kube.pvc.usage.errors.nodes,kube.pvc.usage.get'
        # The script as in the file, backslashes and quotes included (the request is JSON-escaped).
        $js = (Invoke-Tpl 'item.get' @{ templated = $true; output = @('params'); filter = @{ key_ = @('kube.pvc.usage.get') } }).result[0].params
        $js | Should -Match ([regex]::Escape('!/^https:\/\//i.test(url)'))
        $js | Should -Match ([regex]::Escape('or set {$'' + ''HTTP.TLS.VERIFY} to `none`'))
        (Get-Tpl 'Test tpl child').parentTemplates.host | Should -Be 'Test tpl base'
        Get-Tpl 'Test tpl json' | Should -Not -BeNullOrEmpty
        $h = (Invoke-Tpl 'host.get' @{ filter = @{ host = @('tpl-host') }; selectParentTemplates = @('host') }).result[0]
        @($h.parentTemplates.host | Sort-Object) -join ',' | Should -Be 'Kubernetes Cluster by HTTP extended,Test tpl child'
    }

    It 'changes nothing on a second run (same export, same items, links kept)' {
        $Tpl2.ExitCode | Should -Be 0 -Because $Tpl2.Log
        $Tpl2.Log | Should -Match 'host "tpl-host" has template "Test tpl child"'
        $Tpl2.Log | Should -Not -Match 'linked template'
        $Tpl2.Log | Should -Not -Match 'trying again'   # z_base is there now
        $TplExport2 | Should -BeExactly $TplExport1
        @($TplItems2 | Sort-Object) -join ',' | Should -Be (@($TplItems1 | Sort-Object) -join ',')
    }

    It 'updates an edited item in place, deletes an item the file no longer has, and makes no duplicates' {
        $pvc = (Get-Manifest $Tpl1.Rendered.Docs 'ConfigMap' 't-zabbix-template-builtin').data
        $edited = @{}; foreach ($k in $pvc.Keys) { $edited[$k] = $pvc[$k] }
        $edited['kubernetes_pvc_usage.yaml'] = $pvc['kubernetes_pvc_usage.yaml'].Replace("name: 'Get PVC usage'", "name: 'Get PVC usage (edited)'")
        $edited['kubernetes_pvc_usage.yaml'] | Should -Not -Be $pvc['kubernetes_pvc_usage.yaml']
        $get = (Get-Tpl 'Kubernetes PVC usage by HTTP').items | Where-Object key_ -eq 'kube.pvc.usage.get'
        # z_base.yaml (the user's third ConfigMap, by name order) without item B, and item A renamed.
        $base = New-TplYaml 'Test tpl base' @{ 'test.base.a' = 'Base item A (edited)' }
        $r = Invoke-TplJob -Name 'tpl-edit' -Sources @{ 't-zabbix-template-builtin' = $edited; 't-zabbix-template-import-2' = @{ 'z_base.yaml' = $base } }
        $r.ExitCode | Should -Be 0 -Because $r.Log
        $now = (Get-Tpl 'Kubernetes PVC usage by HTTP').items | Where-Object key_ -eq 'kube.pvc.usage.get'
        @($now).Count | Should -Be 1
        $now.itemid | Should -Be $get.itemid
        $now.name | Should -Be 'Get PVC usage (edited)'
        $b = Get-Tpl 'Test tpl base'
        @($b.items.key_) -join ',' | Should -Be 'test.base.a'
        $b.items[0].name | Should -Be 'Base item A (edited)'
        # On the host too: one item per key.
        $hostItems = (Invoke-Tpl 'item.get' @{ host = 'tpl-host'; output = @('key_', 'name') }).result
        @($hostItems | Group-Object key_ | Where-Object Count -gt 1).Count | Should -Be 0
        ($hostItems | Where-Object key_ -eq 'kube.pvc.usage.get').name | Should -Be 'Get PVC usage (edited)'
        $hostItems.key_ | Should -Not -Contain 'test.base.b'
        # And back, as the chart has it.
        $back = Invoke-TplJob -Name 'tpl-back'
        $back.ExitCode | Should -Be 0 -Because $back.Log
        ((Get-Tpl 'Kubernetes PVC usage by HTTP').items | Where-Object key_ -eq 'kube.pvc.usage.get').name | Should -Be 'Get PVC usage'
        @((Get-Tpl 'Test tpl base').items.key_ | Sort-Object) -join ',' | Should -Be 'test.base.a,test.base.b'
    }

    It 'never logs the password, and logs out its API session' {
        foreach ($j in $Tpl1, $Tpl2) {
            $j.Log | Should -Not -Match ([regex]::Escape($BAdminPassword))
            $j.Log | Should -Not -Match '[0-9a-f]{32}'
        }
        $TplSessionsAfter | Should -Be $TplSessionsBefore
    }

    It 'fails before importing anything when a host of templates.link doesn''t exist' {
        $r = Invoke-TplJob -Set ($TplSet + @('templates.link.no-such-host={Test tpl json}')) -Name 'tpl-nohost'
        $r.ExitCode | Should -Not -Be 0
        $r.Log | Should -Match 'templates\.link: host "no-such-host"; not found in Zabbix'
        $r.Log | Should -Match 'Nothing was imported or linked'
        $r.Log | Should -Not -Match 'template-import: imported '
    }

    It 'fails on a template file Zabbix refuses, with its reason, and links nothing' {
        $bad = Join-Path $Work 'tpl-bad.yaml'
        [IO.File]::WriteAllText($bad, "zabbix_export:`n  version: '8.0'`n  templates:`n    - template: 'Test tpl bad'`n")
        $r = Invoke-TplJob -Set @('templates.link.tpl-vendor={Test tpl json}') -Name 'tpl-bad' -Extra ($TplFileArgs + @('--set-file', "templates.import.bad\.yaml=$bad"))
        $r.ExitCode | Should -Not -Be 0
        $r.Log | Should -Match 'ERROR: configuration\.import of bad\.yaml failed: .+'
        $r.Log | Should -Match 'these templates \(templates\.import\) were not imported: bad\.yaml'
        $h = (Invoke-Tpl 'host.get' @{ filter = @{ host = @('tpl-vendor') }; selectParentTemplates = @('host') }).result[0]
        $h.parentTemplates.host | Should -Not -Contain 'Test tpl json'
    }

    It 'refuses to link the wrapper next to the vendor template, with how to move the host' {
        $r = Invoke-TplJob -Set @('kubernetesMonitoring.enabled=true', 'kubernetesMonitoring.templates.enabled=true',
            'templates.link.tpl-vendor={Kubernetes Cluster by HTTP (extended)}') -Name 'tpl-twice' -Extra @()
        $r.ExitCode | Should -Not -Be 0
        $r.Log | Should -Match 'would be linked twice'
        $r.Log | Should -Match 'unlink that one from the host WITHOUT clearing'
        $h = (Invoke-Tpl 'host.get' @{ filter = @{ host = @('tpl-vendor') }; selectParentTemplates = @('host') }).result[0]
        $h.parentTemplates.host | Should -Be 'Kubernetes Cluster by HTTP'
    }

    It 'fails before importing anything without "Kubernetes Cluster by HTTP"' {
        $v = Get-Tpl 'Kubernetes Cluster by HTTP'
        Invoke-Tpl 'template.update' @{ templateid = $v.templateid; host = 'Kubernetes Cluster by HTTP renamed'; name = 'Kubernetes Cluster by HTTP renamed' } | Out-Null
        try {
            $r = Invoke-TplJob -Name 'tpl-novendor' -Extra @() -Set @('kubernetesMonitoring.enabled=true', 'kubernetesMonitoring.templates.enabled=true')
        } finally {
            Invoke-Tpl 'template.update' @{ templateid = $v.templateid; host = 'Kubernetes Cluster by HTTP'; name = 'Kubernetes Cluster by HTTP' } | Out-Null
        }
        $r.ExitCode | Should -Not -Be 0
        $r.Log | Should -Match 'import Kubernetes Cluster by HTTP first'
        $r.Log | Should -Match 'Nothing was imported'
        $r.Log | Should -Not -Match 'template-import: imported '
    }

    It 'skips a built-in that Zabbix has in a newer revision, and imports it on an equal or older one' {
        $t = Get-Tpl 'Kubernetes PVC usage by HTTP'
        function Set-TplRevision([string]$Rev) {
            Invoke-Tpl 'template.update' @{ templateid = $t.templateid; tags = @(@{ tag = 'chart-template-revision'; value = $Rev }) } | Out-Null
        }
        function Get-TplRevision {
            ((Invoke-Tpl 'template.get' @{ templateids = @($t.templateid); output = @('templateid'); selectTags = @('tag', 'value') }).result[0].tags |
                Where-Object tag -eq 'chart-template-revision').value
        }
        function Get-PvcGetName { ((Get-Tpl 'Kubernetes PVC usage by HTTP').items | Where-Object key_ -eq 'kube.pvc.usage.get').name }
        # A changed file (as an older chart's would be), so an import shows.
        $pvc = (Get-Manifest $Tpl1.Rendered.Docs 'ConfigMap' 't-zabbix-template-builtin').data
        $edited = @{}; foreach ($k in $pvc.Keys) { $edited[$k] = $pvc[$k] }
        $edited['kubernetes_pvc_usage.yaml'] = $pvc['kubernetes_pvc_usage.yaml'].Replace("name: 'Get PVC usage'", "name: 'Get PVC usage (other chart)'")
        Get-TplRevision | Should -Be '1'
        try {
            # Newer in Zabbix (another cluster's newer chart): skipped, nothing of it changes.
            Set-TplRevision '999'
            $r = Invoke-TplJob -Name 'tpl-newer' -Sources @{ 't-zabbix-template-builtin' = $edited }
            $r.ExitCode | Should -Be 0 -Because $r.Log
            $r.Log | Should -Match 'skipped kubernetes_pvc_usage\.yaml: "Kubernetes PVC usage by HTTP" in Zabbix has revision 999 \(chart-template-revision tag\), newer than this chart''s 1'
            $r.Log | Should -Not -Match 'imported kubernetes_pvc_usage\.yaml'
            $r.Log | Should -Match 'imported kubernetes_cluster_extended\.yaml'
            Get-PvcGetName | Should -Be 'Get PVC usage'
            Get-TplRevision | Should -Be '999'
            # Older in Zabbix: imported, with this file's revision.
            Set-TplRevision '0'
            $r = Invoke-TplJob -Name 'tpl-older' -Sources @{ 't-zabbix-template-builtin' = $edited }
            $r.ExitCode | Should -Be 0 -Because $r.Log
            $r.Log | Should -Match 'imported kubernetes_pvc_usage\.yaml'
            Get-PvcGetName | Should -Be 'Get PVC usage (other chart)'
            Get-TplRevision | Should -Be '1'
        } finally {
            if ((Get-TplRevision) -ne '1') { Set-TplRevision '0' }
            # Equal: imported (the chart's file again).
            $back = Invoke-TplJob -Name 'tpl-rev-back'
        }
        $back.ExitCode | Should -Be 0 -Because $back.Log
        $back.Log | Should -Match 'imported kubernetes_pvc_usage\.yaml'
        Get-PvcGetName | Should -Be 'Get PVC usage'
        Get-TplRevision | Should -Be '1'
    }

    It 'gives the API''s error message unescaped in the curl image (busybox sed)' {
        $img = (Get-ContainerSpec (Get-Manifest $Tpl1.Rendered.Docs 'Job' 't-zabbix-template-import') 'import').Image
        $dir = Join-Path $Work 'api-error'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        Copy-Item "$Chart/files/zabbix-api.sh" $dir
        [IO.File]::WriteAllText((Join-Path $dir 'reply'), '{"jsonrpc":"2.0","error":{"code":-32602,"message":"Invalid params.","data":"Template \"a\/b\" has a \\ and \"q\"."},"id":1}')
        $out = docker run --rm -v "${dir}:/w:ro" --entrypoint /bin/sh $img -c 'LOG_NAME=t WORK=/w; . /w/zabbix-api.sh; api_error'
        $LASTEXITCODE | Should -Be 0
        Join-Output $out | Should -BeExactly 'Template "a/b" has a \ and "q".'
    }

    It 'stops a hanging Admin login at once on TERM, leaving no request file (api_login like every request)' {
        $img = (Get-ContainerSpec (Get-Manifest $Tpl1.Rendered.Docs 'Job' 't-zabbix-template-import') 'import').Image
        # An API that accepts the connection and never answers (nc on the container's loopback).
        # (The password only in a file, so no command line of the container has it but a leak.)
        $sh = 'WORK=$(mktemp -d); export WORK; ' +
            '(sleep 60 | nc -l -p 8080 > /dev/null) & usleep 500000; ' +
            '( LOG_NAME=t API=http://127.0.0.1:8080/api_jsonrpc.php CA_FILE= TIMEOUT=5; . /s/zabbix-api.sh; trap api_cleanup EXIT; trap "exit 1" TERM; api_login /s/pw ) & p=$!; ' +
            'sleep 1; echo "args=$(ps -o args | grep -c "[s]3cret-login-pw")"; ' +
            's=$(date +%s); kill -TERM $p; wait $p; echo "rc=$? took=$(( $(date +%s) - s )) left=$(ls "$WORK" | tr "\n" " ")"'
        $dir = Join-Path $Work 'api-login-term'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        Copy-Item "$Chart/files/zabbix-api.sh" $dir
        [IO.File]::WriteAllText("$dir/pw", 's3cret-login-pw')
        $out = Join-Output (docker run --rm --network none --read-only --tmpfs /tmp:mode=1777 --user 1997:1995 -v "${dir}:/s:ro" --entrypoint /bin/sh $img -c $sh 2>&1)
        $out | Should -Match 'args=0'
        $out | Should -Match 'rc=1 took=[01] '
        # The request (with the password) and any reply are gone; curl's error file holds no secret.
        $out | Should -Match 'left=(curl\.err )?$'
        $out | Should -Not -Match 's3cret-login-pw'
    }

    It 'waits ZBX_SYNC_BACKOFF_MIN, never 1 s, when no retry is due: after a refused Admin login, and once the failed file is gone' {
        $img = (Get-ContainerSpec (Get-Manifest $Tpl1.Rendered.Docs 'Job' 't-zabbix-template-import') 'import').Image
        $dir = Join-Path $Work 'sync-spin'
        New-Item -ItemType Directory -Path "$dir/s", "$dir/sw", "$dir/api" -Force | Out-Null
        Copy-Item "$Chart/files/template-sync.sh", "$Chart/files/zabbix-api.sh" "$dir/s"
        # A sleep that records each pause of the loop, then sleeps.
        $sw = Join-Path $dir 'sw/sleep'
        [IO.File]::WriteAllText($sw, "#!/bin/sh`necho `"`$1`" >> /tmp/sleeps`nexec /bin/sleep `"`$@`"`n")
        [IO.File]::SetUnixFileMode($sw, [IO.UnixFileMode]493)   # 0755
        # A fake API (file://): every request gets this reply. It answers apiinfo.version and an API
        # token's check; as a login reply it has no session id, so the Admin login is refused.
        [IO.File]::WriteAllText("$dir/api/reply.json", '{"jsonrpc":"2.0","result":"8.0.0","id":1}')
        [IO.File]::WriteAllText("$dir/api/password", 'not-the-password')
        [IO.File]::WriteAllText("$dir/api/token", 'fake-token')
        $cases = [ordered]@{
            # A file to import; the login is refused.
            refused = @('ZBX_ADMIN_PASSWORD_FILE=/api/password', 'printf "zabbix_export: {}\n" > /t/x.yaml; sh /s/template-sync.sh & until [ -s /tmp/sleeps ]; do usleep 100000; done; wait')
            # A file that fails (a control character, refused before any API call), deleted once
            # the first round is over: nothing left to retry.
            deleted = @('ZBX_API_TOKEN_FILE=/api/token', 'printf "a\001b\n" > /t/x.yaml; sh /s/template-sync.sh & until [ -s /tmp/sleeps ]; do usleep 100000; done; rm /t/x.yaml; wait')
        }
        $names = @{}
        try {
            foreach ($k in $cases.Keys) {
                $n = "$Id-spin-$k"
                $names[$k] = $n
                docker run -d --name $n --user 1997:1995 --read-only --tmpfs /tmp:mode=1777 --tmpfs /t:mode=1777 `
                    -v "$dir/s:/s:ro" -v "$dir/sw:/sw:ro" -v "$dir/api:/api:ro" -e PATH=/sw:/usr/bin:/bin `
                    -e ZBX_API_URL=file:///api/reply.json -e ZBX_TEMPLATE_DIR=/t -e ZBX_SYNC_BACKOFF_MIN=3 -e ZBX_RESCAN_INTERVAL=0 `
                    -e $cases[$k][0] --entrypoint /bin/sh $img -c $cases[$k][1] | Out-Null
                Assert-Native "docker run $n"
            }
            Start-Sleep -Seconds 11
            $sleeps = @{}; $logs = @{}
            foreach ($k in $cases.Keys) {
                $sleeps[$k] = @((Join-Output (docker exec $names[$k] cat /tmp/sleeps)) -split "`n" | Where-Object { $_ })
                $logs[$k] = Join-Output (docker logs $names[$k] 2>&1)
            }
            # Refused: the password file is checked every 3 s, without signing in again.
            $sleeps['refused'] | Should -Not -Contain '1' -Because $logs['refused']
            @($sleeps['refused'] | Where-Object { $_ -ne '3' }).Count | Should -Be 0 -Because ($sleeps['refused'] -join ',')
            $sleeps['refused'].Count | Should -BeLessOrEqual 5
            ([regex]::Matches($logs['refused'], 'refused the Admin login')).Count | Should -Be 1
            $logs['refused'] | Should -Match 'not trying again until the admin Secret changes'
            $logs['refused'] | Should -Not -Match 'trying again in 3s'
            # Deleted: the retry pause, then nothing more to do (no rescan interval).
            $logs['deleted'] | Should -Match 'x\.yaml was not imported: the file has control characters'
            $sleeps['deleted'] -join ',' | Should -Be '3,3600'
        } finally {
            docker rm -f @($names.Values) 2>$null | Out-Null
        }
    }

    Context 'templates.folder (template-sync container in the server pod)' {
        BeforeAll {
            # A claim laid out like a ConfigMap volume (the kubelet's ..data link to a
            # timestamped folder, a link per key), with a subfolder, a file of another type and
            # a dotfile that would fail if imported.
            $script:SyncVol = New-EmptyVolume 'tsync-claim' '1995' '2775'
            function Set-SyncFiles([hashtable]$Files, [string]$Stamp) {
                $dir = Join-Path $Work "sync-$Stamp"
                New-Item -ItemType Directory -Path $dir -Force | Out-Null
                foreach ($k in $Files.Keys) { [IO.File]::WriteAllText((Join-Path $dir $k), $Files[$k]) }
                $links = ($Files.Keys | ForEach-Object { "ln -sfn ..data/$_ /v/tpl/$_" }) -join ' && '
                # Swapped like the kubelet does: the new folder first, then ..data in one rename.
                docker run --rm -v "${dir}:/src:ro" -v "${SyncVol}:/v" $AlpineImage sh -c (
                    "mkdir -p /v/tpl/..$Stamp && cp /src/* /v/tpl/..$Stamp/ && chmod 0644 /v/tpl/..$Stamp/* && " +
                    "ln -sfn ..$Stamp /v/tpl/..data_tmp && mv -T /v/tpl/..data_tmp /v/tpl/..data && $links") | Out-Null
                Assert-Native 'sync files'
            }
            $script:SyncFiles = @{
                'a-child.yaml' = New-TplYaml 'Test sync child' @{ 'sync.child' = 'Sync child' } @('Test sync base')
                'b-base.yaml'  = New-TplYaml 'Test sync base' @{ 'sync.base' = 'Sync base' }
                'readme.txt'   = 'not a template'
            }
            Set-SyncFiles $SyncFiles '2026_01_01_00_00_00.1'
            docker run --rm -v "${SyncVol}:/v" $AlpineImage sh -c "printf 'not: [valid' > /v/tpl/.hidden.yaml && mkdir -p /v/tpl/sub && cp /v/tpl/..data/b-base.yaml /v/tpl/sub/" | Out-Null
            $r = Invoke-Helm @('templates.folder.enabled=true', 'templates.folder.volume.persistentVolumeClaim.claimName=tsync',
                'templates.folder.volume.persistentVolumeClaim.readOnly=true', 'templates.folder.subPath=tpl', 'templates.folder.rescanInterval=3')
            if ($r.ExitCode -ne 0) { throw "helm template failed: $($r.Text)" }
            $script:SyncPod = Start-RenderedPod -Rendered $r -Workload 't-zabbix-server' -Name 'tsync' -Only 'template-sync' `
                -Sources @{ 't-zabbix-admin' = @{ password = $BAdminPassword } } -Claims @{ tsync = $SyncVol } `
                -SetEnv @{ 'template-sync' = @{ ZBX_API_URL = "$BBase/api_jsonrpc.php" } }
            $script:SyncC = $SyncPod.Names['template-sync']
            function Get-SyncLog { Join-Output (docker logs $SyncC 2>&1) }
            Wait-Until { (Get-SyncLog) -match 'all templates in /var/lib/zabbix-templates/tpl are imported' } 120 'the first sync' $SyncC
            $script:SyncLog1 = Get-SyncLog
        }

        It 'imports the folder''s templates in passes, skipping other files, subfolders and dotfiles' {
            $SyncLog1 | Should -Match 'importing the templates in /var/lib/zabbix-templates/tpl, checking for changes every 3s'
            $SyncLog1 | Should -Match 'imported b-base\.yaml(.|\n)*imported a-child\.yaml'
            $SyncLog1 | Should -Match 'skipped \(not \*\.yaml.*readme\.txt'
            $SyncLog1 | Should -Not -Match 'hidden|\.\.data|\.\.2026'
            (Get-Tpl 'Test sync child').parentTemplates.host | Should -Be 'Test sync base'
        }

        It 'imports nothing again while the files are unchanged' {
            Start-Sleep -Seconds 8
            $log = Get-SyncLog
            ([regex]::Matches($log, 'imported a-child\.yaml')).Count | Should -Be 1
            ([regex]::Matches($log, 'imported b-base\.yaml')).Count | Should -Be 1
        }

        It 'imports only the file that changed when the ConfigMap-style folder is updated' {
            $files = @{} + $SyncFiles
            $files['b-base.yaml'] = New-TplYaml 'Test sync base' @{ 'sync.base' = 'Sync base (edited)' }
            Set-SyncFiles $files '2026_01_01_00_05_00.2'
            Wait-Until { ([regex]::Matches((Get-SyncLog), 'imported b-base\.yaml')).Count -ge 2 } 60 'the changed file' $SyncC
            Start-Sleep -Seconds 4
            $log = Get-SyncLog
            ([regex]::Matches($log, 'imported a-child\.yaml')).Count | Should -Be 1
            ([regex]::Matches($log, 'imported b-base\.yaml')).Count | Should -Be 2
            ((Get-Tpl 'Test sync base').items | Where-Object key_ -eq 'sync.base').name | Should -Be 'Sync base (edited)'
            @((Get-Tpl 'Test sync base').items).Count | Should -Be 1
        }

        It 'waits after a refused Admin login until the password file changes, and keeps running on a bad rescan interval' {
            $vol = New-EmptyVolume 'tsync-refused' '1995' '2775'
            $src = Join-Path $Work 'sync-refused.yaml'
            [IO.File]::WriteAllText($src, (New-TplYaml 'Test sync refused' @{ 'sync.refused' = 'Sync refused' }))
            $pw = Join-Path $Work 'sync-refused-password'
            [IO.File]::WriteAllText($pw, $BAdminPassword)
            docker run --rm -v "${src}:/src.yaml:ro" -v "${vol}:/v" $AlpineImage sh -c 'cp /src.yaml /v/r.yaml && chmod 0644 /v/r.yaml' | Out-Null
            Assert-Native 'refused sync files'
            $r = Invoke-Helm @('templates.folder.enabled=true', 'templates.folder.volume.persistentVolumeClaim.claimName=tsyncr',
                'templates.folder.volume.persistentVolumeClaim.readOnly=true')
            if ($r.ExitCode -ne 0) { throw "helm template failed: $($r.Text)" }
            $pod = Start-RenderedPod -Rendered $r -Workload 't-zabbix-server' -Name 'tsyncr' -Only 'template-sync' `
                -Sources @{ 't-zabbix-admin' = @{ password = 'not-the-admin-password' } } -Claims @{ tsyncr = $vol } `
                -SetEnv @{ 'template-sync' = @{ ZBX_API_URL = "$BBase/api_jsonrpc.php"; ZBX_RESCAN_INTERVAL = 'often'; ZBX_SYNC_BACKOFF_MIN = '2' } }
            try {
                $c = $pod.Names['template-sync']
                function Get-RefusedLog { Join-Output (docker logs $c 2>&1) }
                Wait-Until { (Get-RefusedLog) -match 'not trying again until the admin Secret changes' } 90 'the refused login' $c
                # It checks the file every 2 s (ZBX_SYNC_BACKOFF_MIN), without signing in again.
                Start-Sleep -Seconds 8
                $log = Get-RefusedLog
                $log | Should -Match 'ZBX_RESCAN_INTERVAL must be a whole number of seconds, not "often" \(templates\.folder\.rescanInterval\): importing only when the pod starts'
                ([regex]::Matches($log, 'refused the Admin login')).Count | Should -Be 1
                $log | Should -Not -Match 'not-the-admin-password'
                (docker inspect -f '{{.State.Running}}' $c) | Should -Be 'true'
                # The Secret is updated, as the kubelet does it: a new file in its place.
                docker run --rm -v "${pw}:/pw:ro" -v "$($pod.Vols['template-sync-credentials']):/v" $AlpineImage sh -c `
                    'cp /pw /v/.new && chown 0:1995 /v/.new && chmod 0440 /v/.new && mv /v/.new /v/password' | Out-Null
                Assert-Native 'new password file'
                Wait-Until { (Get-RefusedLog) -match 'all templates in /var/lib/zabbix-templates are imported' } 60 'the import after the Secret changed' $c
                Get-Tpl 'Test sync refused' | Should -Not -BeNullOrEmpty
                Get-RefusedLog | Should -Not -Match ([regex]::Escape($BAdminPassword))
                (docker inspect -f '{{.State.Running}}' $c) | Should -Be 'true'
            } finally {
                docker rm -f @($pod.Names.Values) $pod.Holder 2>$null | Out-Null
            }
        }

        It 'runs as the pod''s user with a read-only root filesystem, and never logs the password' {
            (docker inspect -f '{{.Config.User}} {{.HostConfig.ReadonlyRootfs}}' $SyncC) | Should -Be '1997:1995 true'
            Get-SyncLog | Should -Not -Match ([regex]::Escape($BAdminPassword))
            (docker inspect -f '{{.State.Running}}' $SyncC) | Should -Be 'true'
        }

        AfterAll {
            if ($SyncPod) { docker rm -f @($SyncPod.Names.Values) $SyncPod.Holder 2>$null | Out-Null }
        }
    }

    AfterAll {
        if ($TplSession) {
            $hosts = @((Invoke-Tpl 'host.get' @{ filter = @{ host = @('tpl-host', 'tpl-vendor') }; output = @('hostid') }).result.hostid | Where-Object { $_ })
            if ($hosts) { Invoke-Tpl 'host.delete' $hosts | Out-Null }
            # The test templates (children first); the chart's built-ins stay, as in a cluster.
            foreach ($n in 'Test tpl child', 'Test tpl base', 'Test tpl json', 'Test sync child', 'Test sync base', 'Test sync refused') {
                $t = Get-Tpl $n
                if ($t) { Invoke-Tpl 'template.delete' @($t.templateid) | Out-Null }
            }
            Invoke-Tpl 'user.logout' @() | Out-Null
        }
    }
}

Describe 'External PostgreSQL over TLS (connection URI)' {
    It 'created the schema in the external database' {
        docker logs $EServer 2>&1 | Select-String "Database schema successfully created" | Should -Not -BeNullOrEmpty
        Invoke-ExtSql 'SELECT count(*) FROM dbversion' | Should -Be '1'
    }

    It 'connects the server and the frontend with TLS only' {
        Wait-Until {
            [int](Invoke-ExtSql "SELECT count(*) FROM pg_stat_activity WHERE usename = 'zbx_ext' AND client_addr IS NOT NULL") -gt 0
        } 60 'server connections'
        Invoke-ExtSql "SELECT count(*) FROM pg_stat_activity a JOIN pg_stat_ssl s USING (pid) WHERE a.usename = 'zbx_ext' AND a.client_addr IS NOT NULL AND NOT s.ssl" |
            Should -Be '0'
    }

    It 'serves the API and logs in with the Admin password, not admin/zabbix' {
        (Invoke-ZabbixApi -Base $EBase -Method 'apiinfo.version').result | Should -Match '^8\.0\.'
        Get-ApiToken $EBase 'Admin' $EAdminPassword | Should -Match '^[0-9a-f]{32}$'
        Get-ApiToken $EBase 'Admin' 'zabbix' | Should -BeNullOrEmpty
    }
}

Describe 'sslmode=require with a client certificate (no CA)' {
    It 'connects the db check with TLS' {
        $o = $RSrvPod.Init['db'].Output
        $o | Should -Match ('connection: zbx_cert@' + [regex]::Escape($ExtHost) + ':5432/zbx_cert_db \(schema public, sslmode require\)')
        $o | Should -Match 'TLS on'
    }

    It 'connects the server with TLS and the certificate' {
        docker logs $RServer 2>&1 | Select-String "Database schema successfully created" | Should -Not -BeNullOrEmpty
        $q = "SELECT count(*) || ' ' || count(*) FILTER (WHERE s.ssl AND s.client_dn = '/CN=zbx_cert') FROM pg_stat_activity a JOIN pg_stat_ssl s USING (pid) WHERE a.usename = 'zbx_cert' AND a.client_addr IS NOT NULL"
        Wait-Until { (Invoke-ExtSql $q 'zbx_cert_db') -match '^[1-9]' } 60 'server connections as zbx_cert'
        $all, $good = (Invoke-ExtSql $q 'zbx_cert_db') -split ' '
        $good | Should -Be $all
    }

    It 'gives the frontend libpq the TLS settings (PGSSLMODE, PGSSLCERT, PGSSLKEY)' {
        $env = Get-ProcessEnv $RWeb
        $env | Should -Match '(?m)^PGSSLMODE=require$'
        $env | Should -Match '(?m)^PGSSLCERT=/run/secrets/zabbix-db-client/tls\.crt$'
        $env | Should -Match '(?m)^PGSSLKEY=/run/secrets/zabbix-db-client/tls\.key$'
    }

    It 'lets the frontend sign in, which the database only allows over TLS with the certificate' {
        # pg_hba: zbx_cert only with "hostssl ... cert"; non-TLS connections are rejected.
        docker logs $RWebPod.Names['admin-password'] 2>&1 | Select-String 'Admin password set from the Secret' | Should -Not -BeNullOrEmpty
        Get-ApiToken $RBase 'Admin' $RAdminPassword | Should -Match '^[0-9a-f]{32}$'
        Invoke-WebLogin $RBase 'Admin' $RAdminPassword | Should -Match '^302 .*action=dashboard\.view'
    }
}

Describe 'CloudNativePG-style Secret' {
    BeforeAll {
        $c = Invoke-Helm -Release c @('database.mode=external', 'database.external.existingSecret=c-app',
            'database.external.tls.sslmode=verify-full', 'database.external.tls.caSecret=c-ca')
        $script:CSpec = Get-ContainerSpec (Get-Manifest $c.Docs 'Deployment' 'c-zabbix-server') 'db'
        # Keys as CloudNativePG writes them into <cluster>-app (password raw, uri encoded).
        $sources = @{
            'c-app' = @{
                host = $ExtHost; port = '5432'; dbname = 'zbx_ext_db'; user = 'zbx_ext'; username = 'zbx_ext'
                password = $ExtPassword; uri = $EUri; 'jdbc-uri' = "jdbc:postgresql://${ExtHost}:5432/zbx_ext_db"
                pgpass = "${ExtHost}:5432:zbx_ext_db:zbx_ext:$ExtPassword"
            }
            'c-ca' = @{ 'ca.crt' = $ExtCa }
        }
        $script:CPod = Start-RenderedPod -Rendered $c -Workload 'c-zabbix-server' -Name c-srv -Sources $sources -Only 'db'
        $script:CInit = $CPod.Init['db']
    }

    It 'renders format auto for a named Secret' {
        $CSpec.Env['ZDB_FORMAT'] | Should -Be 'auto'
    }

    It 'connects with the separate keys over verified TLS' {
        $CInit.ExitCode | Should -Be 0 -Because $CInit.Output
        $CInit.Output | Should -Match ('connection: zbx_ext@' + [regex]::Escape($ExtHost) + ':5432/zbx_ext_db')
        $CInit.Output | Should -Match 'TLS on'
        $CInit.Output | Should -Match 'Zabbix schema present: dbversion mandatory 8\d{6}'
    }

    It 'writes the same settings for the Zabbix containers' {
        $vol = $CPod.Vols['zabbix-db']
        $envFile = Join-Output (docker run --rm -v "${vol}:/z:ro" $AlpineImage cat /z/env)
        $envFile | Should -Match ("DB_SERVER_HOST='" + [regex]::Escape($ExtHost) + "'")
        $envFile | Should -Match "POSTGRES_DB='zbx_ext_db'"
        (Join-Output (docker run --rm -v "${vol}:/z:ro" $AlpineImage cat /z/password)) | Should -Be $ExtPassword
    }
}

Describe 'Database check failures and URI handling' {
    BeforeAll {
        # Runs only the server pod's "db" init container of a release with an external database
        # Secret (and optional CA / hooks).
        function Invoke-Init([hashtable]$Secret, [string[]]$Set = @(), [hashtable]$Hooks, [string]$Ca, [hashtable]$SetEnv, [string[]]$Extra) {
            $n = 'f' + [guid]::NewGuid().ToString('N').Substring(0, 6)
            $set = @('database.mode=external', "database.external.existingSecret=$n") + $Set
            if ($Ca) { $set += "database.external.tls.caSecret=$n-ca" }
            if ($Hooks) { $set += "dbInit.hooksConfigMap=$n-hooks" }
            $r = Invoke-Helm -Release $n $set
            if ($r.ExitCode -ne 0) { throw $r.Text }
            $sources = @{ $n = $Secret }
            if ($Ca) { $sources["$n-ca"] = @{ 'ca.crt' = $Ca } }
            if ($Hooks) { $sources["$n-hooks"] = $Hooks }
            $pod = Start-RenderedPod -Rendered $r -Workload "$n-zabbix-server" -Name $n -Sources $sources -Only 'db' `
                -SetEnv @{ db = ($SetEnv ?? @{}) } -Extra @{ db = $Extra }
            $pod.Init['db']
        }
        $script:Wrong = 'Wrong-' + [guid]::NewGuid().ToString('N').Substring(0, 12)
        $script:Fragments = 'Fr4gA', 'Fr4gB', 'Fr4gC', 'Fr4gD', 'Fr4gE', 'Fr4gF'
    }

    It 'fails at once with a clear message on a wrong password, without printing it' {
        $r = Invoke-Init @{ host = 't-zabbix-postgresql'; dbname = 'zabbix'; user = 'zabbix'; password = $Wrong } @('database.external.tls.sslmode=disable')
        $r.ExitCode | Should -Not -Be 0
        $r.Output | Should -Match 'ERROR: cannot use database zabbix on t-zabbix-postgresql:5432 as zabbix: .*password authentication failed'
        $r.Output | Should -Not -Match 'waiting for the database'
        $r.Output | Should -Not -Match $Wrong
    }

    It 'gives up on an unreachable host after dbInit.timeoutSeconds' {
        $r = Invoke-Init @{ uri = "postgresql://zabbix:$Wrong@nothing-here.invalid:5432/zabbix" } @('dbInit.timeoutSeconds=4')
        $r.ExitCode | Should -Not -Be 0
        $r.Output | Should -Match 'ERROR: database nothing-here\.invalid:5432 not reachable after 4s'
        $r.Output | Should -Not -Match $Wrong
    }

    It 'connects with a password that has unencoded / ? # @ : in the URI' {
        $r = Invoke-Init @{ uri = "postgresql://zbx_raw:$RawPassword@${ExtHost}:5432/zbx_raw_db?sslmode=verify-full" } -Ca $ExtCa
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match ('connection: zbx_raw@' + [regex]::Escape($ExtHost) + ':5432/zbx_raw_db')
        $r.Output | Should -Match 'TLS on'
        $r.Output | Should -Not -Match ([regex]::Escape($RawPassword))
        foreach ($part in $RawPassword -split '[/?#@:]') { if ($part.Length -ge 3) { $r.Output | Should -Not -MatchExactly ([regex]::Escape($part)) } }
    }

    It 'prints no part of a password with URI delimiters (<Why>)' -ForEach @(
        @{ Why = 'wrong password'; Uri = 'postgresql://zbx_ext:Fr4gA/Fr4gB?Fr4gC#Fr4gD@{host}:5432/zbx_ext_db?sslmode=verify-full'; Msg = 'password authentication failed' }
        @{ Why = 'bad port'; Uri = 'postgresql://u:Fr4gA:Fr4gB@h1:Fr4gC/db'; Msg = 'the database port is not a number' }
        @{ Why = 'port out of range'; Uri = 'postgresql://u:Fr4gA@h1:99999/db'; Msg = 'the database port is out of range' }
        @{ Why = 'bad host'; Uri = 'postgresql://u:Fr4gA@h1 Fr4gB/db'; Msg = 'not a valid host name' }
        @{ Why = 'unknown parameters'; Uri = 'postgresql://u:Fr4gA@nothing-here.invalid/db?Fr4gE=1&x_y=Fr4gF'; Msg = 'ignoring an unknown URI parameter' }
        @{ Why = 'bad sslmode'; Uri = 'postgresql://u:Fr4gA@h1/db?sslmode=Fr4gE'; Msg = 'unknown sslmode' }
    ) {
        $r = Invoke-Init @{ uri = $Uri.Replace('{host}', $ExtHost) } @('dbInit.timeoutSeconds=2') -Ca $ExtCa
        $r.ExitCode | Should -Not -Be 0
        $r.Output | Should -Match $Msg
        foreach ($f in $Fragments) { $r.Output | Should -Not -Match $f }
    }

    It 'refuses <Why>' -ForEach @(
        @{ Why = 'a URI with several hosts'; Uri = 'postgresql://u:p@h1:5432,h2:5432/db'; Msg = 'lists several hosts' }
        @{ Why = 'a URI without a host'; Uri = 'postgresql:///db'; Msg = 'no database host' }
        @{ Why = 'a non-PostgreSQL URI'; Uri = 'mysql://u:p@h1/db'; Msg = 'must start with postgresql://' }
        @{ Why = 'verify-full without a CA'; Uri = 'postgresql://u:p@h1/db?sslmode=verify-full'; Msg = 'needs the server''s CA certificate' }
        @{ Why = 'an encoded NUL in the password'; Uri = 'postgresql://u:Fr4gA%00Fr4gB@h1/db'; Msg = 'password in the connection URI contains an encoded control character' }
        @{ Why = 'an encoded line break at the end of the password'; Uri = 'postgresql://u:Fr4gA%0A@h1/db'; Msg = 'password in the connection URI contains an encoded control character' }
        @{ Why = 'an encoded control character in the user'; Uri = 'postgresql://Fr4gA%1B:p@h1/db'; Msg = 'user in the connection URI contains an encoded control character' }
    ) {
        $r = Invoke-Init @{ uri = $Uri }
        $r.ExitCode | Should -Not -Be 0
        $r.Output | Should -Match $Msg
        foreach ($f in $Fragments) { $r.Output | Should -Not -Match $f }
    }

    It 'refuses control characters in a password from separate keys' {
        $r = Invoke-Init @{ host = 'h1'; dbname = 'db'; user = 'u'; password = "Fr4gA`tFr4gB" }
        $r.ExitCode | Should -Not -Be 0
        $r.Output | Should -Match 'the database password contains a control character'
        foreach ($f in $Fragments) { $r.Output | Should -Not -Match $f }
    }

    It 'keeps a percent-encoded password exactly (no characters lost)' {
        $r = Invoke-Init @{ uri = "postgresql://zbx_ext:$([uri]::EscapeDataString($ExtPassword + ' '))@${ExtHost}:5432/zbx_ext_db?sslmode=verify-full" } -Ca $ExtCa
        # The trailing space is part of the password, so authentication fails rather than
        # silently succeeding with a shortened password.
        $r.ExitCode | Should -Not -Be 0
        $r.Output | Should -Match 'password authentication failed'
    }

    It 'fails at once on a server certificate it cannot verify' {
        $r = Invoke-Init @{ uri = $EUri } -Ca $OtherCa
        $r.ExitCode | Should -Not -Be 0
        $r.Output | Should -Match 'certificate verify failed'
        $r.Output | Should -Not -Match 'waiting for the database'
    }

    It 'retries transient TLS errors (SSL SYSCALL) instead of failing' {
        $fake = "#!/bin/sh`nn=`$(cat /tmp/fake-psql 2>/dev/null || echo 0); n=`$((n + 1)); echo `$n > /tmp/fake-psql`n" +
            "if [ `$n -le 2 ]; then echo 'psql: error: connection to server at ""x"" (10.0.0.1), port 5432 failed: SSL SYSCALL error: EOF detected' >&2; exit 2; fi`n" +
            "exec /usr/local/bin/psql `"`$@`"`n"
        $vol = New-SourceVolume "fake-psql-$([guid]::NewGuid().ToString('N').Substring(0, 6))" @{ psql = $fake } @{ defaultMode = '0555' } '0'
        $r = Invoke-Init @{ uri = $EUri } -Ca $ExtCa -Extra @('-v', "${vol}:/opt/fake:ro") `
            -SetEnv @{ PATH = '/opt/fake:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin' }
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'waiting for the database: .*SSL SYSCALL error'
        $r.Output | Should -Match 'TLS on'
    }

    It 'stops the start when an upgrade hook fails' {
        $r = Invoke-Init @{ host = 't-zabbix-postgresql'; dbname = 'zabbix'; user = 'zabbix'; password = $BDbPassword } `
            @('database.external.tls.sslmode=disable') @{ '20-fail.sh' = "#!/bin/sh`necho hook-says-no`nexit 3`n" }
        $r.ExitCode | Should -Not -Be 0
        $r.Output | Should -Match 'hook-says-no'
        $r.Output | Should -Match 'upgrade hook 20-fail\.sh failed'
    }

    It 'only prepares the settings when dbInit.enabled is false' {
        $r = Invoke-Init @{ uri = "postgresql://zabbix:$Wrong@nothing-here.invalid:5432/zabbix" } @('dbInit.enabled=false')
        $r.ExitCode | Should -Be 0
        $r.Output | Should -Match 'database check disabled'
        $r.Output | Should -Not -Match 'waiting for the database'
    }
}

Describe 'Restart' {
    BeforeAll {
        $script:AdminHashBefore = Invoke-BundledSql "SELECT passwd FROM users WHERE username = 'Admin'"
        docker restart $BPg | Out-Null
        Wait-Until { Invoke-Probe $BPgPod 'postgresql' 'readinessProbe' } 60 'PostgreSQL after restart' $BPg
        docker restart $BServer | Out-Null
        Wait-Until { Invoke-Probe $BSrvPod 'server' 'readinessProbe' } 120 'the server after restart' $BServer
    }

    It 'keeps the database across a PostgreSQL restart' {
        Invoke-BundledSql "SELECT passwd FROM users WHERE username = 'Admin'" | Should -Be $AdminHashBefore
        Invoke-BundledSql 'SELECT count(*) FROM hosts' | Should -BeGreaterThan 0
    }

    It 'does not create the schema again' {
        $logs = Join-Output (docker logs $BServer 2>&1)
        ([regex]::Matches($logs, "Creating 'zabbix' schema")).Count | Should -Be 1
        $logs | Should -Match "Table 'zabbix\.dbversion' already exists"
    }

    It 'still logs in with the Admin password' {
        Wait-Until { [bool](Get-ApiToken $BBase 'Admin' $BAdminPassword) } 60 'login after restart'
    }

    It 'is ready only after this start''s role sync (marker)' {
        docker exec $BPg test -e /var/run/postgresql/zabbix-role-ready
        $LASTEXITCODE | Should -Be 0
        docker exec $BPg rm /var/run/postgresql/zabbix-role-ready
        Invoke-Probe $BPgPod 'postgresql' 'readinessProbe' | Should -BeFalse
        Invoke-Probe $BPgPod 'postgresql' 'livenessProbe' | Should -BeTrue
        docker restart $BPg | Out-Null
        Wait-Until { Invoke-Probe $BPgPod 'postgresql' 'readinessProbe' } 90 'readiness after the restart' $BPg
        docker exec $BPg test -e /var/run/postgresql/zabbix-role-ready
        $LASTEXITCODE | Should -Be 0
    }

    It 'sets the database password from the Secret at every PostgreSQL start (rotation)' {
        $vol = $BPgPod.Vols['password']
        $setSecret = {
            param($pw)
            docker run --rm -e "PW=$pw" -v "${vol}:/v" $AlpineImage sh -c 'printf %s "$PW" > /v/password'
            Assert-Native 'update the password Secret'
        }
        $login = {
            param($pw)
            docker run --rm --network "container:$($BSrvPod.Holder)" --user 1997:1995 -e "PGPASSWORD=$pw" $PgImage `
                psql -X -h t-zabbix-postgresql -U zabbix -d zabbix -tAc 'SELECT 1' 2>$null
            $LASTEXITCODE -eq 0
        }
        # Restarts PostgreSQL and waits until the role sync after that start has run.
        $restart = {
            param($pw)
            $before = ([regex]::Matches((docker logs $BPg 2>&1 | Out-String), 'password set from the Secret')).Count
            docker restart $BPg | Out-Null
            Wait-Until { ([regex]::Matches((docker logs $BPg 2>&1 | Out-String), 'password set from the Secret')).Count -gt $before } 90 'the role password sync' $BPg
            Wait-Until { & $login $pw } 30 'a login with the Secret''s password' $BPg
        }
        $new = 'Rot-' + [guid]::NewGuid().ToString('N')
        try {
            & $setSecret $new
            & $restart $new
            & $login $new | Should -BeTrue
            & $login $BDbPassword | Should -BeFalse
            $logs = docker logs $BPg 2>&1 | Out-String
            $logs | Should -Not -Match ([regex]::Escape($new))
            $logs | Should -Not -Match ([regex]::Escape($BDbPassword))
        } finally {
            & $setSecret $BDbPassword
            & $restart $BDbPassword
        }
        & $login $BDbPassword | Should -BeTrue
        Invoke-BundledSql "SELECT rolsuper FROM pg_roles WHERE rolname = 'zabbix'" | Should -Be 'f'
    }

    It 'lets only one PostgreSQL use the data volume at a time (volume lock)' {
        $copy = "$Id-b-pg-copy"
        $Containers.Add($copy)
        # Same container, same volumes (data claim included), outside the pod's network.
        $a = @($BPgPod.Args['postgresql'])
        $i = [array]::IndexOf($a, '--network')
        $a[$i + 1] = 'none'
        docker run -d --name $copy @a | Out-Null
        Wait-Until { (docker logs $copy 2>&1 | Out-String) -match 'another PostgreSQL holds this volume' } 30 'the copy to wait for the lock' $copy
        Start-Sleep -Seconds 5
        (docker logs $copy 2>&1 | Out-String) | Should -Not -Match 'ready to accept connections'
        docker exec $copy sh -c 'ps -o args | grep -c "^postgres"' | Should -Be '0'
        try {
            docker stop $BPg | Out-Null
            Wait-Until { (docker logs $copy 2>&1 | Out-String) -match 'ready to accept connections' } 60 'the copy to start after the first stopped' $copy
            docker stop $copy | Out-Null
        } finally {
            docker rm -f $copy | Out-Null
            docker start $BPg | Out-Null
            Wait-Until { Invoke-Probe $BPgPod 'postgresql' 'readinessProbe' } 90 'the database after the lock test' $BPg
        }
        Invoke-BundledSql 'SELECT count(*) FROM dbversion' | Should -Be '1'
    }
}

Describe 'Chart' {
    BeforeAll {
        $script:Default = Invoke-Helm
        function Get-Rendered([string[]]$Set = @(), [string]$Release = 't') { Invoke-Helm $Set $Release }
        # Keys rendered without a value ("key:" with nothing under it), as "line: text". Kubernetes
        # reads them as null, which a CRD refuses under server-side apply. Block scalar bodies
        # (scripts, config files) are skipped.
        function Get-NullKeys([string]$Text) {
            $lines = $Text -split "`r?`n"
            $block = -1
            for ($i = 0; $i -lt $lines.Count; $i++) {
                $l = $lines[$i]
                $ind = $l.Length - $l.TrimStart().Length
                if ($block -ge 0) { if ($l.Trim() -eq '' -or $ind -gt $block) { continue } else { $block = -1 } }
                if ($l -match '^\s*(- )?[^\s#].*:\s*[|>][+-]?[1-9]?[+-]?\s*$') { $block = $ind; continue }
                if ($l -notmatch '^(?<ind>\s*)(?<dash>- )?(?<key>[^\s#-][^#]*?):\s*$') { continue }
                $col = $Matches.ind.Length + "$($Matches.dash)".Length
                $j = $i + 1
                while ($j -lt $lines.Count -and ($lines[$j].Trim() -eq '' -or $lines[$j].TrimStart().StartsWith('#'))) { $j++ }
                $next = if ($j -lt $lines.Count) { $lines[$j] } else { '---' }
                $nind = $next.Length - $next.TrimStart().Length
                if ($next.StartsWith('---') -or $nind -lt $col -or ($nind -eq $col -and -not $next.TrimStart().StartsWith('- '))) {
                    "$($i + 1): $($l.Trim())"
                }
            }
        }
    }

    It 'renders with defaults' {
        $Default.ExitCode | Should -Be 0 -Because $Default.Text
    }

    It 'lints' {
        helm lint $Chart | Out-Null
        $LASTEXITCODE | Should -Be 0
    }

    It 'pins every image by tag and digest' {
        $all = Get-Rendered @('javaGateway.enabled=true', 'snmptraps.enabled=true')
        $imgs = [regex]::Matches($all.Text, '(?m)^\s+image: "([^"]+)"') | ForEach-Object { $_.Groups[1].Value }
        $imgs.Count | Should -BeGreaterThan 0
        foreach ($i in $imgs) { $i | Should -Match '^docker\.io/[a-z0-9/-]+:[^@]*alpine[^@]*@sha256:[0-9a-f]{64}$' }
        $imgs | Should -Contain 'docker.io/zabbix/zabbix-server-pgsql:alpine-8.0.0@sha256:27a82a0d504e63943697bdccc964e0a8270d7c0176f4f922161bd482eec5b95c'
    }

    It 'knows the default Admin hash of the pinned server image' {
        $img = (Get-ContainerSpec (Get-Manifest $Default.Docs 'Deployment' 't-zabbix-server') 'server').Image
        $sql = docker run --rm --entrypoint sh $img -c 'zcat /usr/share/doc/zabbix-server-postgresql/postgresql/create.sql.gz | grep -m1 "INSERT INTO users "'
        $hash = [regex]::Match($Scripts['zabbix-db.sh'], "DEFAULT_ADMIN_HASH='([^']+)'").Groups[1].Value
        $hash | Should -Not -BeNullOrEmpty
        (Join-Output $sql) | Should -Match ([regex]::Escape("'Admin','Zabbix','Administrator','$hash'"))
        [regex]::Match($Scripts['admin-password.sh'], "DEFAULT_ADMIN_HASH='([^']+)'").Groups[1].Value | Should -Be $hash
    }

    It 'runs every container non-root, read-only, without capabilities or privilege escalation' {
        $all = Get-Rendered @('javaGateway.enabled=true', 'snmptraps.enabled=true')
        $workloads = $all.Docs | Where-Object { $_.kind -eq 'Deployment' }
        $containers = @($workloads | ForEach-Object { Get-PodContainers $_ })
        $containers.Count | Should -Be 11   # postgresql; server pod: db, agent-config, server, agent, java-gateway, snmptraps; web pod: db, web-config, web, admin-password
        foreach ($c in $containers) {
            $c.securityContext.readOnlyRootFilesystem | Should -Be 'true' -Because $c.name
            $c.securityContext.allowPrivilegeEscalation | Should -Be 'false' -Because $c.name
            $c.securityContext.capabilities.drop | Should -Contain 'ALL' -Because $c.name
            $c.securityContext.privileged | Should -Not -Be 'true' -Because $c.name
        }
        foreach ($w in $workloads) {
            $s = $w.spec.template.spec
            $s.securityContext.runAsNonRoot | Should -Be 'true'
            $s.securityContext.runAsUser | Should -Not -Be '0'
            $s.securityContext.seccompProfile.type | Should -Be 'RuntimeDefault'
            $s.automountServiceAccountToken | Should -Be 'false'
            $s.Contains('hostNetwork') -or $s.Contains('hostPID') | Should -BeFalse
            @($s.volumes | Where-Object { $_.Contains('hostPath') }).Count | Should -Be 0
        }
    }

    It 'only uses a "safe" sysctl for ICMP, and drops it with server.icmpPing=false' {
        $Default.Text | Should -Match 'name: net\.ipv4\.ping_group_range'
        $r = Get-Rendered @('server.icmpPing=false')
        $r.Text | Should -Not -Match 'sysctls'
        $r.Text | Should -Not -Match 'fping'
    }

    It 'turns global scripts off by default and on with server.enableGlobalScripts' {
        (Get-ContainerSpec (Get-Manifest $Default.Docs 'Deployment' 't-zabbix-server') 'server').Env['ZBX_ENABLEGLOBALSCRIPTS'] | Should -Be '0'
        $r = Get-Rendered @('server.enableGlobalScripts=true')
        (Get-ContainerSpec (Get-Manifest $r.Docs 'Deployment' 't-zabbix-server') 'server').Env['ZBX_ENABLEGLOBALSCRIPTS'] | Should -Be '1'
    }

    It 'keeps secrets out of the ConfigMap and the pod specs' {
        foreach ($s in 't-zabbix-admin', 't-zabbix-postgresql') {
            $plain = (Get-SecretData $Default.Docs $s)['password']
            $Default.Text | Should -Not -Match ([regex]::Escape($plain))   # only base64, only in the Secret
        }
        $Default.Text | Should -Not -Match '(?m)^\s+- name: \S*PASSWORD\s*\n\s+value:'
        $r = Get-Rendered @('database.mode=external', 'database.external.uri=postgresql://u:SuperSecret1@db:5432/z')
        $r.Text | Should -Not -Match 'SuperSecret1'   # only base64 in the Secret
        (Get-SecretData $r.Docs 't-zabbix-db')['uri'] | Should -Be 'postgresql://u:SuperSecret1@db:5432/z'
    }

    It 'generates and keeps the database and Admin passwords (resource-policy keep)' {
        ([regex]::Matches($Default.Text, 'helm.sh/resource-policy: keep')).Count | Should -Be 3   # admin Secret, db Secret, PVC
        (Get-SecretData $Default.Docs 't-zabbix-admin')['password'] | Should -Match '^[A-Za-z0-9]{32}$'
        (Get-SecretData $Default.Docs 't-zabbix-postgresql')['password'] | Should -Match '^[A-Za-z0-9]{32}$'
    }

    It 'uses existing Secrets instead of generating them' {
        $r = Get-Rendered @('admin.existingSecret=my-admin', 'admin.passwordKey=pw', 'database.bundled.existingSecret=my-db')
        $r.ExitCode | Should -Be 0
        $r.Text | Should -Not -Match '(?m)^kind: Secret'
        $r.Text | Should -Match 'secretName: my-admin'
        $r.Text | Should -Match 'secretName: my-db'
        $r.Text | Should -Match '- key: pw'
    }

    It 'runs one server at a time (Recreate) and scales the web frontend' {
        $srv = Get-Manifest $Default.Docs 'Deployment' 't-zabbix-server'
        $srv.spec.replicas | Should -Be '1'
        $srv.spec.strategy.type | Should -Be 'Recreate'
        (Get-Manifest (Get-Rendered @('web.replicas=3')).Docs 'Deployment' 't-zabbix-web').spec.replicas | Should -Be '3'
    }

    It 'keeps a stopping web pod serving for web.preStopSleepSeconds' {
        $web = Get-Manifest $Default.Docs 'Deployment' 't-zabbix-web'
        $c = $web.spec.template.spec.containers | Where-Object name -eq 'web'
        $c.lifecycle.preStop.sleep.seconds | Should -Be '20'
        $c = (Get-Manifest (Get-Rendered @('web.preStopSleepSeconds=45')).Docs 'Deployment' 't-zabbix-web').spec.template.spec.containers | Where-Object name -eq 'web'
        $c.lifecycle.preStop.sleep.seconds | Should -Be '45'
        # 0 = no hook at all (a zero sleep needs a newer API server than the sleep action itself).
        $c = (Get-Manifest (Get-Rendered @('web.preStopSleepSeconds=0')).Docs 'Deployment' 't-zabbix-web').spec.template.spec.containers | Where-Object name -eq 'web'
        $c.Contains('lifecycle') | Should -BeFalse
        # Only the web container stops slowly.
        $srv = Get-Manifest $Default.Docs 'Deployment' 't-zabbix-server'
        @($srv.spec.template.spec.containers | Where-Object { $_.Contains('lifecycle') }) | Should -BeNullOrEmpty
    }

    It 'refuses web.preStopSleepSeconds <Value>' -ForEach @(
        @{ Value = '60'; Set = @('web.preStopSleepSeconds=60'); Why = 'must be less than terminationGracePeriodSeconds \(60\)' }
        @{ Value = 'above a shorter grace period'; Set = @('terminationGracePeriodSeconds=15'); Why = 'web.preStopSleepSeconds \(20\) must be less than terminationGracePeriodSeconds \(15\)' }
        @{ Value = '-1'; Set = @('web.preStopSleepSeconds=-1'); Why = 'must be a whole number of seconds' }
        @{ Value = 'abc'; Set = @('web.preStopSleepSeconds=abc'); Why = 'must be a whole number of seconds' }
    ) {
        $r = Get-Rendered $Set
        $r.ExitCode | Should -Not -Be 0
        $r.Text | Should -Match $Why
    }

    It 'renders the server and database as <Kind>' -ForEach @(
        @{ Kind = 'Deployment'; Api = 'apps/v1' }, @{ Kind = 'StatefulSet'; Api = 'apps/v1' }, @{ Kind = 'Singleton'; Api = 'odickins.github.io/v1' }
    ) {
        $r = Get-Rendered @("workload.kind=$Kind")
        $r.ExitCode | Should -Be 0 -Because $r.Text
        $srv = Get-Doc $r.Text $Kind 't-zabbix-server'
        $pg = Get-Doc $r.Text $Kind 't-zabbix-postgresql'
        $srv | Should -Match "(?m)^apiVersion: $([regex]::Escape($Api))$"
        $pg | Should -Match "(?m)^apiVersion: $([regex]::Escape($Api))$"
        (Get-Doc $r.Text 'Deployment' 't-zabbix-web') | Should -Match 'kind: Deployment'
        switch ($Kind) {
            'Deployment'  { $r.Text | Should -Match 'kind: PersistentVolumeClaim'; $pg | Should -Match 'claimName: t-zabbix-postgresql-data' }
            'StatefulSet' { $pg | Should -Match 'volumeClaimTemplates:'; $pg | Should -Match 'whenDeleted: Retain'; $r.Text | Should -Not -Match 'kind: PersistentVolumeClaim' }
            'Singleton'   {
                $pg | Should -Match '(?m)^  storage:$'; $pg | Should -Not -Match 'strategy:'
                $srv | Should -Not -Match '(?m)^  storage:'
                $r.Text | Should -Not -Match 'volumeClaims|persistentVolumeClaimRetentionPolicy|kind: PersistentVolumeClaim'
            }
        }
    }

    It 'renders no null values as <_>' -ForEach 'Deployment', 'StatefulSet', 'Singleton' {
        foreach ($set in @(@(), @('database.bundled.persistence.enabled=false', 'admin.setPassword=false'),
                @('snmptraps.enabled=true', 'javaGateway.enabled=true', 'podAnnotations.a=b'),
                @('database.mode=external', 'database.external.existingSecret=s', 'agent.enabled=false'))) {
            $r = Get-Rendered (@("workload.kind=$_") + $set)
            $r.ExitCode | Should -Be 0 -Because $r.Text
            Get-NullKeys $r.Text | Should -BeNullOrEmpty -Because ($set -join ' ')
        }
        Get-NullKeys "a:`n  b:`nc: 1`n" | Should -Be '2: b:'   # the check itself works
    }

    It 'gives StatefulSets headless Services as serviceName' {
        $r = Get-Rendered @('workload.kind=StatefulSet')
        foreach ($n in 't-zabbix-server', 't-zabbix-postgresql') {
            $sts = Get-Manifest $r.Docs 'StatefulSet' $n
            $svc = Get-Manifest $r.Docs 'Service' $sts.spec.serviceName
            $svc.metadata.name | Should -Be "$n-headless"
            $svc.spec.clusterIP | Should -Be 'None'
            $svc.spec.selector['app.kubernetes.io/component'] | Should -Be $sts.spec.selector.matchLabels['app.kubernetes.io/component']
        }
        $Default.Text | Should -Not -Match 'headless'
    }

    It 'keeps names within Kubernetes limits for a long release name' {
        $rel = 'a-very-long-release-name-for-checking-name-limits'
        $r = Get-Rendered @('workload.kind=StatefulSet', 'snmptraps.enabled=true') $rel
        $r.ExitCode | Should -Be 0 -Because $r.Text
        foreach ($d in $r.Docs) {
            $d.metadata.name.Length | Should -BeLessOrEqual 63 -Because "$($d.kind) $($d.metadata.name)"
            # StatefulSet pods get a controller-revision-hash label <name>-<10 chars>: names up to 52.
            if ($d.kind -eq 'StatefulSet') { $d.metadata.name.Length | Should -BeLessOrEqual 52 -Because $d.metadata.name }
            foreach ($v in $d.metadata.labels.Values) { "$v".Length | Should -BeLessOrEqual 63 }
        }
    }

    It 'quotes label values (release "y" stays a string)' {
        $r = Get-Rendered @('workload.kind=StatefulSet') 'y'
        $r.ExitCode | Should -Be 0
        $r.Text | Should -Match '(?m)^\s+app\.kubernetes\.io/instance: "y"$'
        $r.Text | Should -Not -Match '(?m)^\s+app\.kubernetes\.io/(instance|name|component): [^"\s]'
    }

    It 'passes Singleton options through' {
        $r = Get-Rendered @('workload.kind=Singleton', 'workload.singleton.nodeLossRecovery.enabled=true',
            'workload.singleton.nodeLossRecovery.timeoutSeconds=60', 'workload.pvcRetentionWhenDeleted=Delete',
            'database.bundled.persistence.existingClaim=pgdata')
        $r.ExitCode | Should -Not -Be 0   # Delete + existingClaim refused
        $r = Get-Rendered @('workload.kind=Singleton', 'workload.singleton.nodeLossRecovery.enabled=true',
            'workload.singleton.nodeLossRecovery.timeoutSeconds=60', 'workload.pvcRetentionWhenDeleted=Delete')
        $pg = Get-Manifest $r.Docs 'Singleton' 't-zabbix-postgresql'
        $pg.spec.nodeLossRecovery.enabled | Should -Be 'true'
        $pg.spec.nodeLossRecovery.timeoutSeconds | Should -Be '60'
        $pg.spec.storage[0].retainOnDelete | Should -Be 'false'
        $srv = Get-Manifest $r.Docs 'Singleton' 't-zabbix-server'
        $srv.spec.nodeLossRecovery.enabled | Should -Be 'true'
        foreach ($w in $pg, $srv) {
            @($w.spec.Keys) | Should -Not -Contain 'persistentVolumeClaimRetentionPolicy'
            @($w.spec.Keys) | Should -Not -Contain 'volumeClaims'
        }
    }

    It 'gives the database Singleton its claim as a storage entry (<Retention>)' -ForEach @(
        @{ Retention = 'Retain'; Keep = 'true' }, @{ Retention = 'Delete'; Keep = 'false' }
    ) {
        $r = Get-Rendered @('workload.kind=Singleton', "workload.pvcRetentionWhenDeleted=$Retention",
            'database.bundled.persistence.size=20Gi', 'database.bundled.persistence.storageClassName=fast',
            'database.bundled.persistence.annotations.backup=daily')
        $r.ExitCode | Should -Be 0 -Because $r.Text
        $pg = Get-Manifest $r.Docs 'Singleton' 't-zabbix-postgresql'
        @($pg.spec.storage).Count | Should -Be 1
        $s = $pg.spec.storage[0]
        @($s.Keys) -join ',' | Should -Be 'name,size,mountPath,retainOnDelete,accessModes,storageClassName,annotations'
        $s.name | Should -Be 'data'   # claim t-zabbix-postgresql-data, as with a Deployment
        $s.size | Should -Be '20Gi'
        $s.mountPath | Should -Be '/var/lib/postgresql'
        $s.retainOnDelete | Should -Be $Keep
        # Always explicit: the operator's default (ReadWriteOncePod) would not match older claims.
        @($s.accessModes) -join ',' | Should -Be 'ReadWriteOnce'
        $s.storageClassName | Should -Be 'fast'
        $s.annotations.backup | Should -Be 'daily'
        # The operator adds the pod volume; the template must not declare one of the same name.
        @($pg.spec.template.spec.volumes | ForEach-Object { $_.name }) | Should -Not -Contain 'data'
        # It mounts the claim into every container: postgresql is the only one, and its own
        # mount at mountPath is kept as written.
        @(Get-PodContainers $pg | ForEach-Object { $_.name }) -join ',' | Should -Be 'postgresql'
        $m = @((Get-ContainerSpec $pg 'postgresql').Container.volumeMounts | Where-Object { $_.name -eq 'data' })
        @($m | ForEach-Object { $_.mountPath }) -join ',' | Should -Be $s.mountPath
        # The server pod has no claims.
        @((Get-Manifest $r.Docs 'Singleton' 't-zabbix-server').spec.Keys) | Should -Not -Contain 'storage'
    }

    It 'takes over database.bundled.persistence.existingClaim with claimName' {
        $r = Get-Rendered @('workload.kind=Singleton', 'database.bundled.persistence.existingClaim=data-t-zabbix-postgresql-0',
            'database.bundled.persistence.accessModes={ReadWriteOncePod}')
        $r.ExitCode | Should -Be 0 -Because $r.Text
        $s = (Get-Manifest $r.Docs 'Singleton' 't-zabbix-postgresql').spec.storage[0]
        @($s.Keys) -join ',' | Should -Be 'name,size,mountPath,retainOnDelete,accessModes,claimName'
        $s.claimName | Should -Be 'data-t-zabbix-postgresql-0'
        $s.retainOnDelete | Should -Be 'true'
        $s.size | Should -Be '10Gi'
        @($s.accessModes) -join ',' | Should -Be 'ReadWriteOncePod'
    }

    It 'renders no storage for a Singleton without persistence or with an external database' {
        $r = Get-Rendered @('workload.kind=Singleton', 'database.bundled.persistence.enabled=false')
        $pg = Get-Manifest $r.Docs 'Singleton' 't-zabbix-postgresql'
        @($pg.spec.Keys) | Should -Not -Contain 'storage'
        ($pg.spec.template.spec.volumes | Where-Object { $_.name -eq 'data' }).Keys | Should -Contain 'emptyDir'
        $r = Get-Rendered @('workload.kind=Singleton', 'database.mode=external', 'database.external.existingSecret=pg-app')
        $r.ExitCode | Should -Be 0 -Because $r.Text
        @((Get-Manifest $r.Docs 'Singleton' 't-zabbix-server').spec.Keys) | Should -Not -Contain 'storage'
        $r.Text | Should -Not -Match 'volumeClaims|persistentVolumeClaimRetentionPolicy'
    }

    # The guards that look at the cluster (zabbix.validateKindSwitch, zabbix.validateClaimHandover).
    # helm template has no cluster: their lookups are fed by the chart's test-only value
    # zzTestOnlyLookups (see zabbix.lookup), as a cluster would answer.
    Context 'cluster guards' {
        BeforeAll {
            # Renders with these objects "in the cluster" (key: apiVersion/kind/namespace/name).
            function Get-WithCluster([hashtable]$Objects, [string[]]$Set = @()) {
                $f = Join-Path $TestDrive "lookups-$([guid]::NewGuid().ToString('N')).json"
                @{ zzTestOnlyLookups = $Objects } | ConvertTo-Json -Depth 20 | Set-Content $f
                Invoke-Helm $Set 't' @('-f', $f, '--api-versions', 'odickins.github.io/v1/Singleton')
            }
        }

        It 'refuses <Why>' -ForEach @(
            @{ Why = 'StatefulSet, but the PersistentVolumeClaim t-zabbix-postgresql-data'; Set = @('workload.kind=StatefulSet')
               Objects = @{ 'v1/PersistentVolumeClaim/default/t-zabbix-postgresql-data' = @{ metadata = @{ name = 'x' } } } }
            @{ Why = 'Singleton, but the PersistentVolumeClaim data-t-zabbix-postgresql-0'; Set = @('workload.kind=Singleton')
               Objects = @{ 'v1/PersistentVolumeClaim/default/data-t-zabbix-postgresql-0' = @{ metadata = @{ name = 'x' } } } }
            @{ Why = 'the StatefulSet t-zabbix-postgresql still runs'; Set = @('database.bundled.persistence.existingClaim=data-t-zabbix-postgresql-0')
               Objects = @{ 'apps/v1/StatefulSet/default/t-zabbix-postgresql' = @{ spec = @{ replicas = 1 } } } }
            @{ Why = 'deletes its claims when it is deleted'; Set = @('database.bundled.persistence.existingClaim=data-t-zabbix-postgresql-0')
               Objects = @{ 'apps/v1/StatefulSet/default/t-zabbix-postgresql' = @{ spec = @{ replicas = 0; persistentVolumeClaimRetentionPolicy = @{ whenDeleted = 'Delete' } } } } }
            @{ Why = 'the Deployment t-zabbix-postgresql still runs'; Set = @('workload.kind=Singleton', 'database.bundled.persistence.existingClaim=t-zabbix-postgresql-data')
               Objects = @{ 'apps/v1/Deployment/default/t-zabbix-postgresql' = @{ spec = @{ replicas = 1 } } } }
            @{ Why = 'the Singleton t-zabbix-postgresql is not suspended'; Set = @('database.bundled.persistence.existingClaim=t-zabbix-postgresql-data')
               Objects = @{ 'odickins.github.io/v1/Singleton/default/t-zabbix-postgresql' = @{ spec = @{ template = @{} } } } }
            @{ Why = 'the database pod old-pg-0 of the previous workload still exists'; Set = @('database.bundled.persistence.existingClaim=data-t-zabbix-postgresql-0')
               Objects = @{ 'v1/Pod/default/' = @{ items = @(@{ metadata = @{ name = 'old-pg-0'; labels = @{ 'app.kubernetes.io/instance' = 't'; 'app.kubernetes.io/component' = 'postgresql' }
                   ownerReferences = @(@{ kind = 'StatefulSet'; name = 'x'; uid = 'u' }) } }) } } }
            @{ Why = 'PersistentVolumeClaim t-zabbix-postgresql-data is owned by the Singleton t-zabbix-postgresql'; Set = @('database.bundled.persistence.existingClaim=t-zabbix-postgresql-data')
               Objects = @{ 'v1/PersistentVolumeClaim/default/t-zabbix-postgresql-data' = @{ metadata = @{ name = 't-zabbix-postgresql-data'
                   ownerReferences = @(@{ apiVersion = 'odickins.github.io/v1'; kind = 'Singleton'; name = 't-zabbix-postgresql'; uid = 'u' }) } } } }
        ) {
            $r = Get-WithCluster $Objects $Set
            $r.ExitCode | Should -Not -Be 0
            $r.Text | Should -Match ([regex]::Escape($Why))
        }

        It 'allows <What>' -ForEach @(
            @{ What = 'Deployment -> Singleton on the same claim (the operator waits for the label)'; Set = @('workload.kind=Singleton')
               Objects = @{ 'v1/PersistentVolumeClaim/default/t-zabbix-postgresql-data' = @{ metadata = @{ name = 'x' } } } }
            @{ What = 'Singleton -> Deployment once suspended and the claim released'; Set = @('database.bundled.persistence.existingClaim=t-zabbix-postgresql-data')
               Objects = @{ 'odickins.github.io/v1/Singleton/default/t-zabbix-postgresql' = @{ spec = @{ suspend = $true } }
                            'v1/PersistentVolumeClaim/default/t-zabbix-postgresql-data' = @{ metadata = @{ name = 'x' } } } }
            @{ What = 'StatefulSet -> Singleton once scaled down, its pod gone'; Set = @('workload.kind=Singleton', 'database.bundled.persistence.existingClaim=data-t-zabbix-postgresql-0')
               Objects = @{ 'apps/v1/StatefulSet/default/t-zabbix-postgresql' = @{ spec = @{ replicas = 0 } }
                            'v1/Pod/default/' = @{ items = @(@{ metadata = @{ name = 't-zabbix-postgresql'; labels = @{ 'app.kubernetes.io/instance' = 't'; 'app.kubernetes.io/component' = 'postgresql' }
                   ownerReferences = @(@{ kind = 'Singleton'; name = 'x'; uid = 'u' }) } }) } } }
            @{ What = 'an upgrade that stays a Singleton with a Singleton-owned claim'; Set = @('workload.kind=Singleton', 'database.bundled.persistence.existingClaim=t-zabbix-postgresql-data')
               Objects = @{ 'v1/PersistentVolumeClaim/default/t-zabbix-postgresql-data' = @{ metadata = @{ name = 'x'
                   ownerReferences = @(@{ apiVersion = 'odickins.github.io/v1'; kind = 'Singleton'; name = 't-zabbix-postgresql'; uid = 'u' }) } } } }
        ) {
            $r = Get-WithCluster $Objects $Set
            $r.ExitCode | Should -Be 0 -Because $r.Text
        }
    }

    Context 'node agents (nodeAgent)' {
        BeforeAll {
            $script:NaOn = @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/24,10.0.1.0/24}')
            $script:Na = Get-Rendered $NaOn
            $script:NaDs = Get-Manifest $Na.Docs 'DaemonSet' 't-zabbix-node-agent'
            $script:NaAgent = Get-ContainerSpec $NaDs 'agent'
            $script:NaJob = Get-Manifest $Na.Docs 'Job' 't-zabbix-node-agent-setup'
            function Get-NaWithCluster([hashtable]$Objects, [string[]]$Set = @()) {
                $f = Join-Path $TestDrive "na-lookups-$([guid]::NewGuid().ToString('N')).json"
                @{ zzTestOnlyLookups = $Objects } | ConvertTo-Json -Depth 20 | Set-Content $f
                Invoke-Helm ($NaOn + $Set) 't' @('-f', $f)
            }
            # The rendered text without ConfigMaps (the scripts ConfigMap mentions node agents in
            # the scripts' comments).
            function Get-NonScripts([string]$Text) {
                (($Text -split '(?m)^---\s*$') | Where-Object { $_ -notmatch '(?m)^kind: ConfigMap\s*$' }) -join "---`n"
            }
        }

        It 'renders no node agent, Secret, Job or hook by default' {
            $Default.Text | Should -Not -Match 'node-agent'
            $Default.Text | Should -Not -Match '(?m)^kind: (DaemonSet|Job)\s*$'
            $Default.Text | Should -Not -Match 'helm\.sh/hook'
            $Default.Text | Should -Not -Match 'ipBlock'
        }

        It 'renders the DaemonSet with the agent pinned like the server''s agent' {
            $Na.ExitCode | Should -Be 0 -Because $Na.Text
            $NaAgent.Image | Should -Be (Get-ContainerSpec (Get-Manifest $Default.Docs 'Deployment' 't-zabbix-server') 'agent').Image
            $NaAgent.Image | Should -Match '@sha256:[0-9a-f]{64}$'
            (Get-ContainerSpec $NaDs 'agent-config').Image | Should -Be $NaAgent.Image
        }

        It 'runs active checks only, as the node, towards the in-cluster trapper' {
            $e = $NaAgent.Env
            $e['ZBX_PASSIVE_ALLOW'] | Should -Be 'false'
            $e['ZBX_ACTIVE_ALLOW'] | Should -Be 'true'
            $e['ZBX_SERVER_HOST'] | Should -Be 't-zabbix-server.default.svc:10051'
            $e['ZBX_METADATA'] | Should -Be 'k8s-node'
            $h = $NaAgent.Container.env | Where-Object { $_.name -eq 'ZBX_HOSTNAME' }
            $h.valueFrom.fieldRef.fieldPath | Should -Be 'spec.nodeName'
            ($NaAgent.Container.env | Where-Object { $_.name -eq 'ZBX_HOSTINTERFACE' }).valueFrom.fieldRef.fieldPath | Should -Be 'status.hostIP'
            @($NaAgent.Container.Keys) | Should -Not -Contain 'ports'
            $NaAgent.Container.livenessProbe.exec.command -join ' ' | Should -Match '-R metrics'
            (Get-Rendered ($NaOn + 'server.service.port=10061')).Text | Should -Match 'value: "t-zabbix-server\.default\.svc:10061"'
        }

        It 'sees the node: host network, PID namespace and read-only host root' {
            $s = $NaDs.spec.template.spec
            $s.hostNetwork | Should -Be 'true'
            $s.hostPID | Should -Be 'true'
            $s.dnsPolicy | Should -Be 'ClusterFirstWithHostNet'
            $s.Contains('hostIPC') | Should -BeFalse
            $root = $s.volumes | Where-Object { $_.name -eq 'host-root' }
            $root.hostPath.path | Should -Be '/'
            $m = $NaAgent.Container.volumeMounts | Where-Object { $_.name -eq 'host-root' }
            $m.mountPath | Should -Be '/host'
            $m.readOnly | Should -Be 'true'
            # Node mounts made or removed later propagate in: the agent pins no private copies.
            $m.mountPropagation | Should -Be 'HostToContainer'
            # (Kubernetes allows recursiveReadOnly only with propagation None.)
            $m.Contains('recursiveReadOnly') | Should -BeFalse
            @($s.volumes | Where-Object { $_.Contains('hostPath') }).Count | Should -Be 1
            foreach ($v in $s.volumes | Where-Object { $_.Contains('emptyDir') }) { $v.emptyDir.medium | Should -Be 'Memory' -Because $v.name }
        }

        It 'keeps privileges minimal: non-root, read-only, no capabilities, no token' {
            $s = $NaDs.spec.template.spec
            $s.automountServiceAccountToken | Should -Be 'false'
            $s.securityContext.runAsNonRoot | Should -Be 'true'
            $s.securityContext.runAsUser | Should -Not -Be '0'
            $s.securityContext.seccompProfile.type | Should -Be 'RuntimeDefault'
            foreach ($c in Get-PodContainers $NaDs) {
                $c.securityContext.privileged | Should -Be 'false' -Because $c.name
                $c.securityContext.allowPrivilegeEscalation | Should -Be 'false' -Because $c.name
                $c.securityContext.readOnlyRootFilesystem | Should -Be 'true' -Because $c.name
                $c.securityContext.capabilities.drop | Should -Contain 'ALL' -Because $c.name
                $c.securityContext.capabilities.Contains('add') | Should -BeFalse -Because $c.name
            }
        }

        It 'runs as a user and group of its own, not those of the other pods (hostPID exposes same-id processes)' {
            # With hostPID a process may read /proc/<pid>/environ and /proc/<pid>/root/... of every
            # process with its own uid and gid: the agent must not share them with the Zabbix or
            # PostgreSQL pods (their database and Admin passwords).
            $sc = $NaDs.spec.template.spec.securityContext
            $sc.runAsUser | Should -Be '10050'
            $sc.runAsGroup | Should -Be '10050'
            $sc.fsGroup | Should -Be '10050'
            $others = @((Get-Manifest $Na.Docs 'Deployment' 't-zabbix-server'), (Get-Manifest $Na.Docs 'Deployment' 't-zabbix-web'),
                (Get-Manifest $Na.Docs 'Deployment' 't-zabbix-postgresql'), $NaJob)
            foreach ($w in $others) {
                $o = $w.spec.template.spec.securityContext
                $o.runAsUser | Should -Not -BeNullOrEmpty -Because $w.metadata.name
                $o.runAsUser | Should -Not -Be $sc.runAsUser -Because $w.metadata.name
                $o.runAsGroup | Should -Not -Be $sc.runAsGroup -Because $w.metadata.name
            }
            # The values the other pods use, as configured.
            $r = Get-Rendered ($NaOn + @('podSecurityContext.runAsUser=2001', 'podSecurityContext.runAsGroup=2002', 'nodeAgent.podSecurityContext.runAsUser=3001',
                'nodeAgent.podSecurityContext.runAsGroup=3002'))
            $r.ExitCode | Should -Be 0 -Because $r.Text
            $s = (Get-Manifest $r.Docs 'DaemonSet' 't-zabbix-node-agent').spec.template.spec.securityContext
            "$($s.runAsUser):$($s.runAsGroup)" | Should -Be '3001:3002'
            $s = (Get-Manifest $r.Docs 'Deployment' 't-zabbix-web').spec.template.spec.securityContext
            "$($s.runAsUser):$($s.runAsGroup)" | Should -Be '2001:2002'
        }

        It 'refuses item keys that connect elsewhere from the node''s network (denyKeys)' {
            $deny = @($NaAgent.Container.env | Where-Object { $_.name -like 'ZBX_DENYKEY*' })
            $deny.Count | Should -BeGreaterThan 5
            # Numbered from 0 without gaps: the image refuses anything else.
            for ($i = 0; $i -lt $deny.Count; $i++) { $deny[$i].name | Should -Be "ZBX_DENYKEY_$i" }
            $vals = @($deny | ForEach-Object { $_.value })
            foreach ($k in 'web.page.*[*]', 'web.certificate.get[*]', 'net.tcp.port[*]', 'net.tcp.service*[*]', 'net.udp.service*[*]', 'net.dns*[*]',
                'zabbix.stats', 'zabbix.stats[*]', 'ember.get', 'ember.get[*]', 'redis.*', 'redis.*[*]', 'pgsql.*[*]') {
                $vals | Should -Contain $k
            }
            # Nothing that "Linux by Zabbix agent active" uses (its keys start like these).
            foreach ($k in $vals) { $k | Should -Not -Match '^(vfs|system|proc|net\.if|vm|kernel|agent)\.' }
            # [] = no DenyKey at all (system.run stays refused by the agent itself).
            $f = Join-Path $TestDrive 'deny-none.yaml'
            "nodeAgent:`n  denyKeys: []" | Set-Content $f
            $r = Invoke-Helm $NaOn 't' @('-f', $f)
            $r.ExitCode | Should -Be 0 -Because $r.Text
            $r.Text | Should -Not -Match 'ZBX_DENYKEY'
            # An own list, with extraEnv next to it: the extra variables come after the numbered keys.
            $r = Get-Rendered ($NaOn + @('nodeAgent.denyKeys[0]=vfs.dir.get[*]', 'nodeAgent.denyKeys[1]=web.page.get[*]',
                'nodeAgent.extraEnv[0].name=ZBX_ALLOWKEY_0', 'nodeAgent.extraEnv[0].value=vfs.dir.get[/host/var/log]',
                'nodeAgent.extraEnv[1].name=ZBX_DENYKEY_REGEXP_0', 'nodeAgent.extraEnv[1].value=^x'))
            $r.ExitCode | Should -Be 0 -Because $r.Text
            $e = (Get-ContainerSpec (Get-Manifest $r.Docs 'DaemonSet' 't-zabbix-node-agent') 'agent').Env
            $e['ZBX_DENYKEY_0'] | Should -Be 'vfs.dir.get[*]'
            $e['ZBX_DENYKEY_1'] | Should -Be 'web.page.get[*]'
            $e.Contains('ZBX_DENYKEY_2') | Should -BeFalse
            $e['ZBX_ALLOWKEY_0'] | Should -Be 'vfs.dir.get[/host/var/log]'
            $e['ZBX_DENYKEY_REGEXP_0'] | Should -Be '^x'
            $keys = @($e.Keys)
            $keys.IndexOf('ZBX_ALLOWKEY_0') | Should -BeGreaterThan $keys.IndexOf('ZBX_DENYKEY_1')
            # The remote mode refuses the same keys.
            $r = Get-Rendered @('nodeAgent.enabled=true', 'nodeAgent.serverActive=z:10051', 'nodeAgent.psk.enabled=false')
            (Get-ContainerSpec (Get-Manifest $r.Docs 'DaemonSet' 't-zabbix-node-agent') 'agent').Env['ZBX_DENYKEY_0'] | Should -Be $vals[0]
        }

        It 'gives the config copy (init container) the agent''s resources, not dbInit''s' {
            $init = (Get-ContainerSpec $NaDs 'agent-config').Container.resources
            ($init | ConvertTo-Json -Depth 5) | Should -Be ($NaAgent.Container.resources | ConvertTo-Json -Depth 5)
            $r = Get-Rendered ($NaOn + @('dbInit.resources.limits.memory=999Mi', 'nodeAgent.resources.limits.memory=77Mi'))
            $ds = Get-Manifest $r.Docs 'DaemonSet' 't-zabbix-node-agent'
            (Get-ContainerSpec $ds 'agent-config').Container.resources.limits.memory | Should -Be '77Mi'
            (Get-ContainerSpec $ds 'agent').Container.resources.limits.memory | Should -Be '77Mi'
        }

        It 'runs on every node by default, with its own scheduling settings' {
            $s = $NaDs.spec.template.spec
            @($s.tolerations).Count | Should -Be 1
            $s.tolerations[0].operator | Should -Be 'Exists'
            $s.Contains('nodeSelector') | Should -BeFalse
            $r = Get-Rendered ($NaOn + @('nodeAgent.nodeSelector.kubernetes\.io/os=linux', 'nodeAgent.priorityClassName=system-node-critical',
                'nodeAgent.tolerations=null', 'nodeSelector.pool=infra', 'nodeAgent.extraEnv[0].name=ZBX_DEBUGLEVEL', 'nodeAgent.extraEnv[0].value=4'))
            $s = (Get-Manifest $r.Docs 'DaemonSet' 't-zabbix-node-agent').spec.template.spec
            $s.nodeSelector['kubernetes.io/os'] | Should -Be 'linux'
            $s.nodeSelector.Contains('pool') | Should -BeFalse   # the server pods' nodeSelector is not used
            $s.priorityClassName | Should -Be 'system-node-critical'
            $s.Contains('tolerations') | Should -BeFalse
            (Get-ContainerSpec (Get-Manifest $r.Docs 'DaemonSet' 't-zabbix-node-agent') 'agent').Env['ZBX_DEBUGLEVEL'] | Should -Be '4'
        }

        It 'encrypts with a generated PSK: identity and key from files of the Secret' {
            $e = $NaAgent.Env
            $e['ZBX_TLSCONNECT'] | Should -Be 'psk'
            $e['ZBX_TLSACCEPT'] | Should -Be 'psk'
            $e['ZBX_TLSPSKFILE'] | Should -Be '/run/secrets/zabbix-node-agent/psk'
            # The identity comes from its file (trailing line breaks dropped, as the setup Job
            # reads it), for the agent and its probe alike; then the image's entrypoint.
            $e.Contains('ZBX_TLSPSKIDENTITY') | Should -BeFalse
            $cmd = @($NaAgent.Container.command)
            $cmd[0..1] -join ' ' | Should -Be '/bin/sh -c'
            $cmd[2] | Should -Match 'ZBX_TLSPSKIDENTITY=\$\(cat /run/secrets/zabbix-node-agent/identity\); export ZBX_TLSPSKIDENTITY; exec /usr/bin/docker-entrypoint "\$@"'
            @($NaAgent.Container.args) -join ' ' | Should -Be '/usr/sbin/zabbix_agent2 --foreground -c /etc/zabbix/zabbix_agent2.conf'
            $NaAgent.Container.livenessProbe.exec.command[2] | Should -Match 'export ZBX_TLSPSKIDENTITY; exec zabbix_agent2 .* -R metrics'
            $v = $NaDs.spec.template.spec.volumes | Where-Object { $_.name -eq 'psk' }
            $v.secret.secretName | Should -Be 't-zabbix-node-agent-psk'
            @($v.secret.items | ForEach-Object { "$($_.key)=$($_.path)" }) -join ',' | Should -Be 'identity=identity,psk=psk'
            $d = Get-SecretData $Na.Docs 't-zabbix-node-agent-psk'
            $d['identity'] | Should -Be 't-zabbix-node-agent'
            $d['psk'] | Should -Match '^[0-9a-f]{64}$'
            $sec = Get-Manifest $Na.Docs 'Secret' 't-zabbix-node-agent-psk'
            $sec.metadata.annotations['helm.sh/resource-policy'] | Should -Be 'keep'
            $sec.metadata.labels['app.kubernetes.io/component'] | Should -Be 'node-agent'
            $sec.metadata.labels['app.kubernetes.io/managed-by'] | Should -Be 'Helm'
            $Na.Text | Should -Not -Match ([regex]::Escape($d['psk']))   # only base64, only in the Secret
        }

        It 'keeps the PSK of an installed release (lookup)' {
            $kept = @{ identity = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('kept-identity'))
                       psk = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('00112233445566778899aabbccddeeff')) }
            $r = Get-NaWithCluster @{ 'v1/Secret/default/t-zabbix-node-agent-psk' = @{ data = $kept } }
            $r.ExitCode | Should -Be 0 -Because $r.Text
            $d = Get-SecretData $r.Docs 't-zabbix-node-agent-psk'
            $d['identity'] | Should -Be 'kept-identity'
            $d['psk'] | Should -Be '00112233445566778899aabbccddeeff'
            # A different key on each render without the Secret (nothing is cached across renders).
            (Get-SecretData (Get-Rendered $NaOn).Docs 't-zabbix-node-agent-psk')['psk'] | Should -Not -Be (Get-SecretData $Na.Docs 't-zabbix-node-agent-psk')['psk']
        }

        It 'restarts the agents when the generated PSK changes (checksum/psk of the saved key)' {
            $sum = { param($r) (Get-Manifest $r.Docs 'DaemonSet' 't-zabbix-node-agent').spec.template.metadata.annotations['checksum/psk'] }
            $b64 = { param($t) [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($t)) }
            $stored = @{ 'v1/Secret/default/t-zabbix-node-agent-psk' = @{ data = @{ identity = (& $b64 'kept-identity'); psk = (& $b64 ('ab' * 32)) } } }
            $a = Get-NaWithCluster $stored
            $b = Get-NaWithCluster $stored
            & $sum $a | Should -Match '^[0-9a-f]{64}$'
            & $sum $b | Should -Be (& $sum $a)   # stable across renders
            $stored['v1/Secret/default/t-zabbix-node-agent-psk'].data.psk = & $b64 ('cd' * 32)
            & $sum (Get-NaWithCluster $stored) | Should -Not -Be (& $sum $a)
            # First install: the checksum is of the key the Secret saves (one draw, cached), not
            # of a second random key that would change on the next upgrade.
            foreach ($r in $Na, (Get-NaWithCluster @{})) {
                $sec = Get-Manifest $r.Docs 'Secret' 't-zabbix-node-agent-psk'
                $json = '{"identity":"' + $sec.data['identity'] + '","psk":"' + $sec.data['psk'] + '"}'
                $hash = ([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($json)) | ForEach-Object { $_.ToString('x2') }) -join ''
                & $sum $r | Should -Be $hash
            }
        }

        It 'checksums psk.existingSecret as lookup finds it (nothing without cluster access)' {
            $sum = { param($r) (Get-Manifest $r.Docs 'DaemonSet' 't-zabbix-node-agent').spec.template.metadata.annotations['checksum/psk'] }
            $set = @('nodeAgent.psk.existingSecret=my-psk')
            $r = Get-Rendered ($NaOn + $set)
            (Get-Manifest $r.Docs 'DaemonSet' 't-zabbix-node-agent').spec.template.metadata.annotations.Contains('checksum/psk') | Should -BeFalse
            $one = Get-NaWithCluster @{ 'v1/Secret/default/my-psk' = @{ data = @{ identity = 'aWQ='; psk = 'MDA=' } } } $set
            $two = Get-NaWithCluster @{ 'v1/Secret/default/my-psk' = @{ data = @{ identity = 'aWQ='; psk = 'MTE=' } } } $set
            & $sum $one | Should -Match '^[0-9a-f]{64}$'
            & $sum $two | Should -Not -Be (& $sum $one)
            (Get-Rendered ($NaOn + 'nodeAgent.psk.enabled=false')).Text | Should -Not -Match 'checksum/psk'
        }

        It 'ships the setup script in its own ConfigMap: the server and web pods don''t restart for it' {
            $cm = Get-Manifest $Na.Docs 'ConfigMap' 't-zabbix-node-agent-setup'
            $cm.data['node-agent-setup.sh'] | Should -Match 'node-agent-setup: configures'
            ($NaJob.spec.template.spec.volumes | Where-Object { $_.name -eq 'scripts' }).configMap.name | Should -Be 't-zabbix-node-agent-setup'
            (Get-Manifest $Na.Docs 'ConfigMap' 't-zabbix-scripts').data.Contains('node-agent-setup.sh') | Should -BeFalse
            $Default.Text | Should -Not -Match 'node-agent-setup'
            # checksum/scripts of server and web: the same with and without node agents, and
            # after a chart version bump (it hashes the scripts, not the labels).
            $sums = { param($r) foreach ($n in 't-zabbix-server', 't-zabbix-web') { (Get-Manifest $r.Docs 'Deployment' $n).spec.template.metadata.annotations['checksum/scripts'] } }
            $want = (& $sums $Default) -join ','
            $want | Should -Match '^[0-9a-f]{64},[0-9a-f]{64}$'
            (& $sums $Na) -join ',' | Should -Be $want
            $copy = Join-Path $TestDrive 'chart-bumped'
            Copy-Item -Recurse $Chart $copy
            (Get-Content "$copy/Chart.yaml") -replace '^version: .*', 'version: 99.0.0' | Set-Content "$copy/Chart.yaml"
            Add-Content "$copy/files/node-agent-setup.sh" '# changed'
            $out = helm template t $copy 2>&1
            $LASTEXITCODE | Should -Be 0 -Because (Join-Output $out)
            (& $sums ([pscustomobject]@{ Docs = (ConvertFrom-HelmYaml (Join-Output $out)) })) -join ',' | Should -Be $want
            Add-Content "$copy/files/web-config.sh" '# changed'
            $out = helm template t $copy 2>&1
            (& $sums ([pscustomobject]@{ Docs = (ConvertFrom-HelmYaml (Join-Output $out)) })) -join ',' | Should -Not -Be $want
        }

        It 'uses psk.existingSecret instead of generating one' {
            $r = Get-Rendered ($NaOn + 'nodeAgent.psk.existingSecret=my-psk')
            $r.Text | Should -Not -Match 't-zabbix-node-agent-psk'
            $ds = Get-Manifest $r.Docs 'DaemonSet' 't-zabbix-node-agent'
            ($ds.spec.template.spec.volumes | Where-Object { $_.name -eq 'psk' }).secret.secretName | Should -Be 'my-psk'
            ((Get-Manifest $r.Docs 'Job' 't-zabbix-node-agent-setup').spec.template.spec.volumes | Where-Object { $_.name -eq 'psk' }).secret.secretName | Should -Be 'my-psk'
        }

        It 'runs unencrypted with psk.enabled=false' {
            $r = Get-Rendered ($NaOn + 'nodeAgent.psk.enabled=false')
            $r.Text | Should -Not -Match 'node-agent-psk|ZBX_TLS'
            (Get-ContainerSpec (Get-Manifest $r.Docs 'Job' 't-zabbix-node-agent-setup') 'setup').Env['ZBX_PSK'] | Should -Be 'false'
        }

        It 'configures Zabbix in a post-install/post-upgrade hook Job' {
            $NaJob.metadata.annotations['helm.sh/hook'] | Should -Be 'post-install,post-upgrade'
            $NaJob.metadata.annotations['helm.sh/hook-delete-policy'] | Should -Be 'before-hook-creation,hook-succeeded'
            $NaJob.spec.backoffLimit | Should -Be '2'
            # Hooks survive helm uninstall: a failed Job goes after a day.
            $NaJob.spec.ttlSecondsAfterFinished | Should -Be '86400'
            $s = $NaJob.spec.template.spec
            $s.restartPolicy | Should -Be 'Never'
            $s.automountServiceAccountToken | Should -Be 'false'
            $c = Get-ContainerSpec $NaJob 'setup'
            $c.Image | Should -Match '^docker\.io/curlimages/curl:[0-9.]+@sha256:[0-9a-f]{64}$'
            $c.Env['ZBX_API_URL'] | Should -Be 'http://t-zabbix-web.default.svc:80/api_jsonrpc.php'
            $c.Env['ZBX_GROUP'] | Should -Be '"Kubernetes nodes"'
            $c.Env['ZBX_METADATA'] | Should -Be '"k8s-node"'
            $c.Env['ZBX_ACTION_NAME'] | Should -Be '"k8s node agents (t)"'
            $c.Env['ZBX_TEMPLATES'] | Should -Be '"Linux by Zabbix agent active"'
            ($s.volumes | Where-Object { $_.name -eq 'admin' }).secret.secretName | Should -Be 't-zabbix-admin'
            $r = Get-Rendered ($NaOn + @('nodeAgent.templates={A "quoted" one,B\\back}', 'nodeAgent.hostGroup=Nodes/k8s'))
            $c = Get-ContainerSpec (Get-Manifest $r.Docs 'Job' 't-zabbix-node-agent-setup') 'setup'
            $c.Env['ZBX_TEMPLATES'] | Should -Be "`"A \`"quoted\`" one`"`n`"B\\back`""
            $c.Env['ZBX_GROUP'] | Should -Be '"Nodes/k8s"'
            # Non-string values stay JSON strings (--set turns true, 123, 1.5 into other types).
            $r = Get-Rendered ($NaOn + @('nodeAgent.hostGroup=true', 'nodeAgent.hostMetadata=123', 'nodeAgent.templates={1.5}'))
            $c = Get-ContainerSpec (Get-Manifest $r.Docs 'Job' 't-zabbix-node-agent-setup') 'setup'
            $c.Env['ZBX_GROUP'] | Should -Be '"true"'
            $c.Env['ZBX_METADATA'] | Should -Be '"123"'
            $c.Env['ZBX_TEMPLATES'] | Should -Be '"1.5"'
            $c = Get-ContainerSpec (Get-Manifest (Get-Rendered ($NaOn + 'admin.setPassword=false', 'admin.existingSecret=adm', 'admin.passwordKey=pw')).Docs 'Job' 't-zabbix-node-agent-setup') 'setup'
            ($c.Container.volumeMounts | Where-Object { $_.name -eq 'admin' }).mountPath | Should -Be '/run/secrets/zabbix-admin'
        }

        It 'uses an API token instead of the Admin login with autoregistration.apiTokenSecret' {
            $c = Get-ContainerSpec $NaJob 'setup'
            $c.Env.Contains('ZBX_API_TOKEN_FILE') | Should -BeFalse
            $r = Get-Rendered ($NaOn + @('nodeAgent.autoregistration.apiTokenSecret.name=zbx-token', 'nodeAgent.autoregistration.apiTokenSecret.key=tok',
                'admin.setPassword=false'))   # no admin Secret needed
            $r.ExitCode | Should -Be 0 -Because $r.Text
            $job = Get-Manifest $r.Docs 'Job' 't-zabbix-node-agent-setup'
            $c = Get-ContainerSpec $job 'setup'
            $c.Env['ZBX_API_TOKEN_FILE'] | Should -Be '/run/secrets/zabbix-api/token'
            $v = $job.spec.template.spec.volumes | Where-Object { $_.name -eq 'api-token' }
            $v.secret.secretName | Should -Be 'zbx-token'
            "$($v.secret.items[0].key)=$($v.secret.items[0].path)" | Should -Be 'tok=token'
            ($c.Container.volumeMounts | Where-Object { $_.name -eq 'api-token' }).mountPath | Should -Be '/run/secrets/zabbix-api'
            @($job.spec.template.spec.volumes | Where-Object { $_.name -eq 'admin' }).Count | Should -Be 0
            # The NetworkPolicies are the same as with the Admin login.
            (Get-Doc $r.Text 'NetworkPolicy' 't-zabbix-node-agent-setup') | Should -Be (Get-Doc $Na.Text 'NetworkPolicy' 't-zabbix-node-agent-setup')
        }

        It 'keeps every pod but the node agents restricted' {
            $r = Get-Rendered ($NaOn + @('javaGateway.enabled=true', 'snmptraps.enabled=true'))
            $pods = $r.Docs | Where-Object { $_.kind -in 'Deployment', 'Job' }
            @($pods).Count | Should -Be 4
            foreach ($w in $pods) {
                $s = $w.spec.template.spec
                $s.Contains('hostNetwork') -or $s.Contains('hostPID') | Should -BeFalse -Because $w.metadata.name
                @($s.volumes | Where-Object { $_.Contains('hostPath') }).Count | Should -Be 0
                $s.securityContext.runAsNonRoot | Should -Be 'true'
                $s.securityContext.seccompProfile.type | Should -Be 'RuntimeDefault'
                foreach ($c in Get-PodContainers $w) {
                    $c.securityContext.capabilities.drop | Should -Contain 'ALL' -Because $c.name
                    $c.securityContext.allowPrivilegeEscalation | Should -Be 'false' -Because $c.name
                }
            }
        }

        It 'lets the nodes in to the trapper (ipBlock) and the setup Job to the API only' {
            $srv = Get-Doc $Na.Text 'NetworkPolicy' 't-zabbix-server'
            $srv | Should -Match '(?s)port: 10051.*ipBlock:\s+cidr: "10\.0\.0\.0/24"\s+- ipBlock:\s+cidr: "10\.0\.1\.0/24"'
            $web = Get-Doc $Na.Text 'NetworkPolicy' 't-zabbix-web'
            $web | Should -Match '(?s)port: 8080.*component: "node-agent-setup"'
            $job = Get-Manifest $Na.Docs 'NetworkPolicy' 't-zabbix-node-agent-setup'
            @($job.spec.policyTypes) -join ',' | Should -Be 'Ingress,Egress'
            $job.spec.Contains('ingress') | Should -BeFalse
            $job.spec.egress[0].to[0].podSelector.matchLabels['app.kubernetes.io/component'] | Should -Be 'web'
            $job.spec.egress[0].ports[0].port | Should -Be '8080'
            (Get-Doc (Get-Rendered @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={fd00::/64}')).Text 'NetworkPolicy' 't-zabbix-server') | Should -Match 'cidr: "fd00::/64"'
            $r = Get-Rendered @('nodeAgent.enabled=true', 'networkPolicy.enabled=false')
            $r.ExitCode | Should -Be 0 -Because $r.Text   # nodeCidrs only needed with the policy
            $r.Text | Should -Not -Match 'kind: NetworkPolicy'
        }

        It 'sends to a remote server without the hook, the PSK Secret or nodeCidrs (<Why>)' -ForEach @(
            @{ Why = 'PSK from existingSecret'; Set = @('nodeAgent.psk.existingSecret=remote-psk'); Tls = $true }
            @{ Why = 'unencrypted, chosen'; Set = @('nodeAgent.psk.enabled=false'); Tls = $false }
        ) {
            $r = Get-Rendered (@('nodeAgent.enabled=true', 'nodeAgent.serverActive=zabbix.example.net:10051') + $Set)
            $r.ExitCode | Should -Be 0 -Because $r.Text
            Get-NonScripts $r.Text | Should -Not -Match 'helm\.sh/hook|node-agent-setup|node-agent-psk|ipBlock'
            $a = Get-ContainerSpec (Get-Manifest $r.Docs 'DaemonSet' 't-zabbix-node-agent') 'agent'
            $a.Env['ZBX_SERVER_HOST'] | Should -Be 'zabbix.example.net:10051'
            if ($Tls) {
                $a.Env['ZBX_TLSCONNECT'] | Should -Be 'psk'
                ((Get-Manifest $r.Docs 'DaemonSet' 't-zabbix-node-agent').spec.template.spec.volumes | Where-Object { $_.name -eq 'psk' }).secret.secretName | Should -Be 'remote-psk'
            } else {
                $a.Env.Contains('ZBX_TLSCONNECT') | Should -BeFalse
            }
        }

        It 'renders no Job with nodeAgent.setup.enabled=false' {
            $r = Get-Rendered ($NaOn + 'nodeAgent.setup.enabled=false')
            Get-NonScripts $r.Text | Should -Not -Match 'helm\.sh/hook|node-agent-setup'
            $r.Text | Should -Match 'kind: DaemonSet'
        }

        It 'refuses <Why>' -ForEach @(
            @{ Set = @('nodeAgent.enabled=true'); Why = 'nodeAgent.nodeCidrs is required with networkPolicy.enabled' }
            @{ Set = @('nodeAgent.enabled=true', 'nodeAgent.serverActive=zbx.example.net'); Why = 'choose how they authenticate' }
            @{ Set = @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/8}', 'admin.setPassword=false'); Why = 'nodeAgent.setup needs credentials for the Zabbix API' }
            @{ Set = @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/8}', 'nodeAgent.autoregistration.apiTokenSecret.name=t', 'nodeAgent.autoregistration.apiTokenSecret.key='); Why = 'apiTokenSecret.key must not be empty' }
            @{ Set = @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/8}', 'nodeAgent.autoregistration.apiTokenSecret=t'); Why = 'apiTokenSecret must be a map' }
            @{ Set = @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs[0]='); Why = 'nodeAgent.nodeCidrs: "" is not a CIDR' }
            @{ Set = @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/24,10.0.1.0}'); Why = 'nodeAgent.nodeCidrs: "10.0.1.0" is not a CIDR' }
            @{ Set = @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs=10.0.0.0/24'); Why = 'nodeAgent.nodeCidrs must be a list' }
            @{ Set = @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/33}'); Why = 'nodeAgent.nodeCidrs: "10\.0\.0\.0/33" is not a CIDR' }
            @{ Set = @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={999.1.1.1/8}'); Why = 'nodeAgent.nodeCidrs: "999\.1\.1\.1/8" is not a CIDR' }
            @{ Set = @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.256.0/24}'); Why = 'nodeAgent.nodeCidrs: "10\.0\.256\.0/24" is not a CIDR' }
            @{ Set = @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={fd00::/129}'); Why = 'nodeAgent.nodeCidrs: "fd00::/129" is not a CIDR' }
            @{ Set = @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={1::2::3/64}'); Why = 'nodeAgent.nodeCidrs: "1::2::3/64" is not a CIDR' }
            @{ Set = @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={12345::/64}'); Why = 'nodeAgent.nodeCidrs: "12345::/64" is not a CIDR' }
            @{ Set = @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={172.20.20.140/29}'); Why = 'nodeAgent\.nodeCidrs: "172\.20\.20\.140/29" has bits set beyond the prefix; use 172\.20\.20\.136/29 \(or one /32 per node\)' }
            @{ Set = @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/24,10.42.0.1/24}'); Why = 'nodeAgent\.nodeCidrs: "10\.42\.0\.1/24" has bits set beyond the prefix; use 10\.42\.0\.0/24 ' }
            @{ Set = @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={fd00::1/64}'); Why = 'nodeAgent\.nodeCidrs: "fd00::1/64" has bits set beyond the prefix; use fd00::/64 \(or one /128 per node\)' }
            @{ Set = @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={2001:db8::8000/96}'); Why = 'nodeAgent\.nodeCidrs: "2001:db8::8000/96" has bits set beyond the prefix; use 2001:db8::/96 ' }
            @{ Set = @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={FD00::1/64}'); Why = 'nodeAgent\.nodeCidrs: "FD00::1/64" has bits set beyond the prefix; use fd00::/64 ' }
            @{ Set = @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={::ffff:1.2.3.4/120}'); Why = 'nodeAgent\.nodeCidrs: "::ffff:1\.2\.3\.4/120" has bits set beyond the prefix; use ::ffff:1\.2\.3\.0/120 ' }
            @{ Set = @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/8}', 'securityContext.runAsUser=1997'); Why = 'securityContext\.runAsUser is applied to every container, the node agents'' included, and would override nodeAgent\.podSecurityContext\.runAsUser' }
            @{ Set = @('nodeAgent.enabled=true', 'nodeAgent.serverActive=z:10051', 'nodeAgent.psk.enabled=false', 'securityContext.runAsGroup=1995'); Why = 'securityContext\.runAsGroup is applied to every container' }
            @{ Set = @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/8}', 'nodeAgent.setup.backoffLimit=null'); Why = 'backoffLimit must be a whole number from 0 to 3 \(got <nil>\)' }
            @{ Set = @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/8}', 'nodeAgent.setup.backoffLimit=4'); Why = 'backoffLimit must be a whole number from 0 to 3 \(got 4\)' }
            @{ Set = @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/8}', 'nodeAgent.hostMetadata='); Why = 'hostMetadata must not be empty' }
            @{ Set = @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/8}', 'nodeAgent.templates=x'); Why = 'templates must be a list' }
            @{ Set = @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/8}', 'nodeAgent.podSecurityContext.runAsUser=1997'); Why = 'nodeAgent\.podSecurityContext\.runAsUser \(1997\) must differ from podSecurityContext\.runAsUser' }
            @{ Set = @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/8}', 'nodeAgent.podSecurityContext.runAsGroup=70'); Why = 'runAsGroup \(70\) must differ from postgresqlPodSecurityContext\.runAsGroup' }
            @{ Set = @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/8}', 'podSecurityContext.runAsGroup=10050'); Why = 'runAsGroup \(10050\) must differ from podSecurityContext\.runAsGroup' }
            @{ Set = @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/8}', 'nodeAgent.podSecurityContext=null'); Why = 'runAsUser must be set to a non-zero id' }
            @{ Set = @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/8}', 'nodeAgent.podSecurityContext.runAsGroup=0'); Why = 'runAsGroup must be set to a non-zero id' }
            @{ Set = @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/8}', 'nodeAgent.setup=null'); Why = 'nodeAgent\.setup must be a map' }
            @{ Set = @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/8}', 'nodeAgent.psk=null'); Why = 'nodeAgent\.psk must be a map' }
            @{ Set = @('nodeAgent.enabled=true', 'nodeAgent.serverActive=z:10051', 'nodeAgent.psk=null'); Why = 'nodeAgent\.psk must be a map' }
            @{ Set = @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/8}', 'nodeAgent.denyKeys=x'); Why = 'denyKeys must be a list' }
            @{ Set = @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/8}', 'nodeAgent.extraEnv[0].name=ZBX_DENYKEY_0', 'nodeAgent.extraEnv[0].value=x[*]'); Why = 'extraEnv: ZBX_DENYKEY_0 is not allowed: put the item keys to refuse in nodeAgent\.denyKeys' }
            @{ Set = @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/8}', 'nodeAgent.extraEnv[0].name=ZBX_DENYKEY', 'nodeAgent.extraEnv[0].value=x[*]'); Why = 'extraEnv: ZBX_DENYKEY is not allowed' }
        ) {
            $r = Get-Rendered $Set
            $r.ExitCode | Should -Not -Be 0
            $r.Text | Should -Match $Why
        }

        It 'accepts IPv4 and IPv6 CIDRs with valid prefixes in nodeCidrs' {
            $r = Get-Rendered @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={0.0.0.0/0,10.0.0.0/32,255.255.255.255/32,172.18.0.0/16,fd00::/64,::/0,fd00::1/128}')
            $r.ExitCode | Should -Be 0 -Because $r.Text
            $np = Get-Doc $r.Text 'NetworkPolicy' 't-zabbix-server'
            foreach ($c in '0.0.0.0/0', '10.0.0.0/32', '255.255.255.255/32', '172.18.0.0/16', 'fd00::/64', '::/0', 'fd00::1/128') {
                $np | Should -Match ([regex]::Escape("cidr: `"$c`""))
            }
        }

        It 'accepts nodeCidrs whose address has no bits set beyond the prefix' {
            # The API server refuses an ipBlock.cidr with host bits set; these are all network
            # addresses (or single hosts), in more than one spelling.
            $cidrs = '172.20.20.136/29', '10.42.0.0/32', '0.0.0.0/0', '172.20.20.141/32', 'fd00::/64', '2001:db8::/32', '::/0', 'fd00:0::/64', '::ffff:1.2.3.0/120'
            $r = Get-Rendered @('nodeAgent.enabled=true', "nodeAgent.nodeCidrs={$($cidrs -join ',')}")
            $r.ExitCode | Should -Be 0 -Because $r.Text
            $np = Get-Doc $r.Text 'NetworkPolicy' 't-zabbix-server'
            foreach ($c in $cidrs) {
                $np | Should -Match ([regex]::Escape("cidr: `"$c`""))
            }
        }

        It 'keeps container runAsUser/runAsGroup out of securityContext only with the node agents on' {
            # Chart-wide container ids would override the agents' own (pod-level) ids; without node
            # agents the setting stays the user's business.
            $r = Get-Rendered @('securityContext.runAsUser=1997', 'securityContext.runAsGroup=1995')
            $r.ExitCode | Should -Be 0 -Because $r.Text
            $r = Get-Rendered ($NaOn + @('securityContext.runAsNonRoot=true'))
            $r.ExitCode | Should -Be 0 -Because $r.Text
            foreach ($n in 'agent', 'agent-config') {
                $c = (Get-ContainerSpec (Get-Manifest $r.Docs 'DaemonSet' 't-zabbix-node-agent') $n).Container.securityContext
                $c.Contains('runAsUser') | Should -BeFalse -Because $n
                $c.Contains('runAsGroup') | Should -BeFalse -Because $n
            }
        }

        It 'renders with nodeAgent.setup or nodeAgent.psk null while the node agents are off' {
            $r = Get-Rendered @('nodeAgent.setup=null', 'nodeAgent.psk=null')
            $r.ExitCode | Should -Be 0 -Because $r.Text
        }

        It 'renders no null values' {
            foreach ($set in @($NaOn, ($NaOn + 'nodeAgent.psk.enabled=false'), ($NaOn + 'nodeAgent.autoregistration.apiTokenSecret.name=tok'),
                    @('nodeAgent.enabled=true', 'nodeAgent.serverActive=z:10051', 'nodeAgent.psk.enabled=false'))) {
                $r = Get-Rendered $set
                $r.ExitCode | Should -Be 0 -Because $r.Text
                Get-NullKeys $r.Text | Should -BeNullOrEmpty -Because ($set -join ' ')
            }
        }

        It 'says in the notes what it created and what the namespace needs (<Why>)' -ForEach @(
            @{ Why = 'in-cluster'; Set = @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/24}')
               Match = @('privileged', 'n-zabbix-node-agent', 'Kubernetes nodes', 'host\.get', 'signed in as Admin', 'put the new one in the Secret too',
                   'logs -l app\.kubernetes\.io/instance=n,app\.kubernetes\.io/component=node-agent -c agent --prefix') }
            @{ Why = 'in-cluster, API token'; Set = @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/24}', 'nodeAgent.autoregistration.apiTokenSecret.name=zbx-token')
               Match = @('with the API token\s+from the Secret zbx-token', 'Change it in the UI') }
            @{ Why = 'remote, unencrypted'; Set = @('nodeAgent.enabled=true', 'nodeAgent.serverActive=z:10051', 'nodeAgent.psk.enabled=false'); Match = @('privileged', 'unencrypted', 'remote') }
        ) {
            $a = @('install', 'n', $Chart, '--dry-run=client', '--namespace', 'default')
            foreach ($s in $Set) { $a += @('--set', $s) }
            $out = Join-Output (helm @a 2>&1)
            foreach ($m in $Match) { $out | Should -Match $m }
        }
    }

    It 'renders the bundled database mode' {
        $Default.Text | Should -Match '(?m)^  name: t-zabbix-postgresql$'
        $db = Get-ContainerSpec (Get-Manifest $Default.Docs 'Deployment' 't-zabbix-server') 'db'
        $db.Env['ZDB_FORMAT'] | Should -Be 'fields'
        $db.Env['ZDB_HOST'] | Should -Be 't-zabbix-postgresql'
        $db.Env['ZDB_SSLMODE'] | Should -Be 'disable'
        $db.Env['ZDB_MIGRATE'] | Should -Be 'true'
    }

    It 'renders the external database mode without a bundled PostgreSQL' {
        $r = Get-Rendered @('database.mode=external', 'database.external.existingSecret=pg-app',
            'database.external.tls.sslmode=verify-full', 'database.external.tls.caSecret=pg-ca', 'database.external.tls.clientCertSecret=pg-client')
        $r.ExitCode | Should -Be 0 -Because $r.Text
        $r.Text | Should -Not -Match 't-zabbix-postgresql'
        $r.Text | Should -Not -Match 'kind: PersistentVolumeClaim'
        $r.Text | Should -Match 'secretName: pg-app'
        $r.Text | Should -Match 'secretName: pg-ca'
        $r.Text | Should -Match 'secretName: pg-client'
        $db = Get-ContainerSpec (Get-Manifest $r.Docs 'Deployment' 't-zabbix-web') 'db'
        $db.Env['ZDB_SSLMODE'] | Should -Be 'verify-full'
        $db.Env['ZDB_CA_FILE'] | Should -Be '/run/secrets/zabbix-db-ca/ca.crt'
        $db.Env['ZDB_KEY_FILE'] | Should -Be '/run/secrets/zabbix-db-client/tls.key'
        $db.Env['ZDB_ADMIN_STATE'] | Should -Be 'true'
        $db.Env['ZDB_MIGRATE'] | Should -Be 'false'
        $srv = Get-Manifest $r.Docs 'Deployment' 't-zabbix-server'
        @(Get-PodContainers $srv | Where-Object { $_.volumeMounts.mountPath -contains '/run/secrets/zabbix-db-ca' }).name | Should -Be @('db', 'server')
    }

    It 'denies egress except DNS, the database and the monitored hosts' {
        $srv = Get-Doc $Default.Text 'NetworkPolicy' 't-zabbix-server'
        $srv | Should -Match 'policyTypes: \[Ingress, Egress\]'
        $srv | Should -Match 'port: 53'
        $srv | Should -Match 'port: 10050'
        $srv | Should -Match 'port: 161\s*\n\s+protocol: UDP'
        $srv | Should -Match 'component: "?postgresql'
        $srv | Should -Not -Match '- \{\}'
        $web = Get-Doc $Default.Text 'NetworkPolicy' 't-zabbix-web'
        $web | Should -Match 'port: 8080'
        $web | Should -Match 'component: "?server'
        $pg = Get-Doc $Default.Text 'NetworkPolicy' 't-zabbix-postgresql'
        $pg | Should -Not -Match 'egress:'
        $pg | Should -Match 'component: "?server'
        $pg | Should -Match 'component: "?web'
    }

    It 'limits the trapper but always lets the web pods in' {
        $r = Get-Rendered @('networkPolicy.trapperFrom[0].namespaceSelector.matchLabels.team=agents', 'snmptraps.enabled=true',
            'networkPolicy.serverAllowAllEgress=true')
        $srv = Get-Doc $r.Text 'NetworkPolicy' 't-zabbix-server'
        $srv | Should -Match 'team: agents'
        $srv | Should -Match 'port: 1162\s*\n\s+protocol: UDP'
        $srv | Should -Match '(?s)port: 10051.*component: "?web'
        $srv | Should -Match '- \{\}'
    }

    It 'leaves out the NetworkPolicies when disabled' {
        (Get-Rendered @('networkPolicy.enabled=false')).Text | Should -Not -Match 'kind: NetworkPolicy'
    }

    It 'renders the ingress and optional components' {
        $r = Get-Rendered @('ingress.enabled=true', 'ingress.host=zabbix.example.com', 'ingress.className=nginx',
            'snmptraps.enabled=true', 'javaGateway.enabled=true', 'agent.enabled=false', 'admin.setPassword=false')
        $r.ExitCode | Should -Be 0 -Because $r.Text
        $r.Text | Should -Match 'host: "zabbix\.example\.com"'
        $r.Text | Should -Match 'name: java-gateway'
        $r.Text | Should -Match 'name: snmptraps'
        $r.Text | Should -Not -Match 'name: agent\s*$'
        $r.Text | Should -Not -Match 'name: admin-password'
        $r.Text | Should -Not -Match 't-zabbix-admin'
    }

    Context 'remote mode and Kubernetes monitoring' {
        BeforeAll {
            $script:RmOn = @('server.enabled=false', 'web.enabled=false', 'database.mode=none', 'clusterName=c1',
                'proxy.enabled=true', 'proxy.serverAddress=zabbix.example.net', 'proxy.hostname=c1-proxy')
            $script:RmR = Get-Rendered $RmOn
            $script:RmDep = Get-Manifest $RmR.Docs 'Deployment' 't-zabbix-proxy'
            $script:RmProxyC = Get-ContainerSpec $RmDep 'proxy'
            $script:RmApi = @('nodeAgent.autoregistration.apiUrl=https://zabbix.example.net/api_jsonrpc.php', 'nodeAgent.autoregistration.apiTokenSecret.name=central-token')
            # Every rendered object as "Kind name".
            function Get-Objects($R) { @($R.Docs | Where-Object { $_ -is [System.Collections.IDictionary] -and $_.kind } | ForEach-Object { "$($_.kind) $($_.metadata.name)" } | Sort-Object) }
            # The rendered text with generated values (passwords, PSKs, their checksums) and the
            # chart version label masked.
            # -NoSetupScript: without the node agents' setup script ConfigMap (its text changed
            # since: remote mode, the PSK identity record, the CA file, the exact metadata match).
            # -ListNodes: without the ClusterRole's comments and its "list nodes" rule (added for
            # the PVC usage template). The scripts' ConfigMaps of the register Job too (it and
            # the setup Job source the shared API client since).
            function Get-Masked([string]$Text, [switch]$NoSetupScript, [switch]$ListNodes) {
                if ($NoSetupScript) {
                    $Text = (($Text -split "`n---`n") | Where-Object { $_ -notmatch '(?s)kind: ConfigMap.*(node-agent-setup|proxy-register)\.sh: \|' }) -join "`n---`n"
                }
                if ($ListNodes) {
                    $Text = (($Text -split "`n---`n") | ForEach-Object {
                        if ($_ -match 'kind: ClusterRole\n') {
                            (($_ -replace '(?m)^  - apiGroups: \[""\]\n    resources: \[nodes\]\n    verbs: \[list\]\n', '') -split "`n" | Where-Object { $_ -notmatch '^#' }) -join "`n"
                        } else { $_ }
                    }) -join "`n---`n"
                }
                ($Text -split "`r?`n" | Where-Object { $_ -notmatch '^\s+helm\.sh/chart: "zabbix-[0-9.]+"$' } |
                    ForEach-Object { $_ -replace '^(\s+(password|psk|identity)): .*', '$1: X' -replace '(checksum/psk): .*', '$1: X' }) -join "`n"
            }
        }

        It 'renders the same as $env:ZABBIX_BASE_REF, apart from the chart version label (<Why>)' -ForEach @(
            @{ Why = 'defaults'; Set = @() }
            @{ Why = 'StatefulSet, Java gateway, SNMP traps'; Set = @('workload.kind=StatefulSet', 'javaGateway.enabled=true', 'snmptraps.enabled=true') }
            @{ Why = 'external database, no NetworkPolicy'; Set = @('database.mode=external', 'database.external.existingSecret=s', 'networkPolicy.enabled=false') }
            @{ Why = 'node agents to a remote server'; Set = @('nodeAgent.enabled=true', 'nodeAgent.serverActive=z:10051', 'nodeAgent.psk.existingSecret=p') }
            @{ Why = 'node agents with the in-cluster server and setup Job, without its script'; Set = @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/24}'); NoSetupScript = $true }
            @{ Why = 'Kubernetes monitoring, without the ClusterRole''s list nodes'; Set = @('kubernetesMonitoring.enabled=true'); ListNodes = $true }
            # (hideDiscoveredNodes off: on, its auto default with these node agents adds the register Job's ZBX_MACROS.)
            @{ Why = 'remote mode with every Job and hideDiscoveredNodes off, without their scripts and list nodes'; Set = @('server.enabled=false', 'web.enabled=false', 'database.mode=none', 'clusterName=c1',
                'proxy.enabled=true', 'proxy.serverAddress=z.example', 'proxy.hostname=c1-proxy', 'kubernetesMonitoring.enabled=true', 'proxy.register.enabled=true',
                'nodeAgent.autoregistration.apiUrl=https://z.example/api_jsonrpc.php', 'nodeAgent.autoregistration.apiTokenSecret.name=tok',
                'nodeAgent.enabled=true', 'nodeAgent.psk.existingSecret=p', 'nodeAgent.nodeCidrs={10.0.0.0/24}', 'proxy.register.hideDiscoveredNodes=false'); NoSetupScript = $true; ListNodes = $true }
        ) {
            # The chart as of $env:ZABBIX_BASE_REF (opt-in: see .NOTES at the top).
            $ref = $env:ZABBIX_BASE_REF
            if (-not $ref) { Set-ItResult -Skipped -Because 'set $env:ZABBIX_BASE_REF to a git ref to compare the renders with that commit''s chart'; return }
            $base = Join-Path $TestDrive "base-$($ref -replace '[^A-Za-z0-9._-]', '_')"
            if (-not (Test-Path $base)) {
                git -C $Root rev-parse --verify -q "$ref^{commit}" 2>$null | Out-Null
                # Asked for, so a ref git can't find fails the test (rather than skipping it).
                $LASTEXITCODE | Should -Be 0 -Because "git can't find ZABBIX_BASE_REF $ref"
                New-Item -ItemType Directory -Path $base | Out-Null
                # The chart's path in the commit: under this directory's prefix, or at the top.
                $prefix = (Join-Output (git -C $Root rev-parse --show-prefix)).Trim()
                git -C $Root cat-file -e "${ref}:${prefix}chart/Chart.yaml" 2>$null
                if ($LASTEXITCODE -ne 0) { $prefix = '' }
                # (From the top of the repository: in a subdirectory, git archive only takes that one.)
                $top = (Join-Output (git -C $Root rev-parse --show-toplevel)).Trim()
                git -C $top archive --format=tar --prefix=chart/ "${ref}:${prefix}chart" | tar -x -C $base
                Assert-Native 'git archive'
            }
            $a = @('template', 't', "$base/chart"); foreach ($s in $Set) { $a += @('--set', $s) }
            $old = Join-Output (helm @a 2>&1)
            $LASTEXITCODE | Should -Be 0 -Because $old
            $new = Get-Rendered $Set
            $new.ExitCode | Should -Be 0 -Because $new.Text
            if ($NoSetupScript) {
                # The script's ConfigMap is there in both, and only it is left out.
                $old | Should -Match 'node-agent-setup\.sh: \|'
                $new.Text | Should -Match 'node-agent-setup\.sh: \|'
                $new.Text | Should -Match 'kind: Job'
            }
            if ($ListNodes) { $new.Text | Should -Match 'resources: \[nodes\]\n    verbs: \[list\]' }
            Get-Masked $new.Text -NoSetupScript:$NoSetupScript -ListNodes:$ListNodes | Should -BeExactly (Get-Masked $old -NoSetupScript:$NoSetupScript -ListNodes:$ListNodes)
        }

        It 'renders no proxy, RBAC or Kubernetes token by default' {
            $Default.Text | Should -Not -Match 'proxy|ClusterRole|service-account-token'
        }

        It 'renders only the proxy, its Service, PSK Secret and NetworkPolicy in remote mode' {
            $RmR.ExitCode | Should -Be 0 -Because $RmR.Text
            (Get-Objects $RmR) -join ', ' | Should -Be 'Deployment t-zabbix-proxy, NetworkPolicy t-zabbix-proxy, Secret t-zabbix-proxy-psk, Service t-zabbix-proxy, ServiceAccount t-zabbix'
            Get-NullKeys $RmR.Text | Should -BeNullOrEmpty
        }

        It 'runs the proxy active, pinned, towards the central server' {
            $RmProxyC.Image | Should -Be 'docker.io/zabbix/zabbix-proxy-sqlite3:alpine-8.0.0@sha256:7be029140ccdb35da8cdd64e1f0156d93d85b59e7980232454f12d3199122800'
            $e = $RmProxyC.Env
            $e['ZBX_PROXYMODE'] | Should -Be '0'
            $e['ZBX_SERVER_HOST'] | Should -Be 'zabbix.example.net:10051'
            $e['ZBX_HOSTNAME'] | Should -Be 'c1-proxy'
            $e['ZBX_PROXYCONFIGFREQUENCY'] | Should -Be '10'
            $e['ZBX_DATASENDERFREQUENCY'] | Should -Be '1'
            $e['ZBX_CACHESIZE'] | Should -Be '32M'
            $e['ZBX_STARTPOLLERS'] | Should -Be '5'
            $e['ZBX_STARTHTTPPOLLERS'] | Should -Be '1'
            $e['ZBX_TLSCONNECT'] | Should -Be 'psk'
            $e['ZBX_TLSACCEPT'] | Should -Be 'psk'
            $e['ZBX_TLSPSKFILE'] | Should -Be '/run/secrets/zabbix-proxy/psk'
            $RmProxyC.Container.command -join ' ' | Should -Match 'ZBX_TLSPSKIDENTITY=\$\(cat /run/secrets/zabbix-proxy/identity\)'
            $p = $RmDep.spec.template.spec.containers[0]
            foreach ($k in 'startupProbe', 'readinessProbe', 'livenessProbe') { $p[$k].tcpSocket.port | Should -Be 'trapper' -Because $k }
            $RmDep.spec.replicas | Should -Be '1'
            $RmDep.spec.strategy.type | Should -Be 'Recreate'
            $s = Get-Manifest $RmR.Docs 'Service' 't-zabbix-proxy'
            $s.spec.type | Should -Be 'ClusterIP'
            $s.spec.ports[0].port | Should -Be '10051'
            $r = Get-Rendered ($RmOn + @('proxy.serverAddress=fd00::10', 'proxy.serverPort=31051', 'proxy.cacheSize=64M', 'proxy.startHTTPAgentPollers=3', 'proxy.extraEnv[0].name=ZBX_DEBUGLEVEL', 'proxy.extraEnv[0].value=4'))
            $e = (Get-ContainerSpec (Get-Manifest $r.Docs 'Deployment' 't-zabbix-proxy') 'proxy').Env
            $e['ZBX_SERVER_HOST'] | Should -Be '[fd00::10]:31051'
            $e['ZBX_CACHESIZE'] | Should -Be '64M'
            $e['ZBX_STARTHTTPAGENTPOLLERS'] | Should -Be '3'
            $e['ZBX_DEBUGLEVEL'] | Should -Be '4'
        }

        It 'keeps the proxy pod restricted: non-root, read-only, no capabilities, no token' {
            $s = $RmDep.spec.template.spec
            $s.securityContext.runAsNonRoot | Should -Be 'true'
            $s.securityContext.runAsUser | Should -Be '1997'
            $s.securityContext.seccompProfile.type | Should -Be 'RuntimeDefault'
            $s.automountServiceAccountToken | Should -Be 'false'
            $c = $s.containers[0]
            $c.securityContext.readOnlyRootFilesystem | Should -Be 'true'
            $c.securityContext.allowPrivilegeEscalation | Should -Be 'false'
            $c.securityContext.capabilities.drop | Should -Contain 'ALL'
            @($s.volumes | Where-Object { $_.Contains('hostPath') }).Count | Should -Be 0
            ($s.volumes | Where-Object { $_.name -eq 'data' }).emptyDir.sizeLimit | Should -Be '2Gi'
        }

        It 'puts the SQLite database on a claim with proxy.persistence (<Kind>)' -ForEach @(
            @{ Kind = 'Deployment' }, @{ Kind = 'StatefulSet' }, @{ Kind = 'Singleton' }
        ) {
            $r = Get-Rendered ($RmOn + @("workload.kind=$Kind", 'proxy.persistence.enabled=true', 'proxy.persistence.size=5Gi'))
            $r.ExitCode | Should -Be 0 -Because $r.Text
            Get-NullKeys $r.Text | Should -BeNullOrEmpty
            $w = Get-Manifest $r.Docs $Kind 't-zabbix-proxy'
            switch ($Kind) {
                'Deployment' {
                    (Get-Manifest $r.Docs 'PersistentVolumeClaim' 't-zabbix-proxy-data').spec.resources.requests.storage | Should -Be '5Gi'
                    ($w.spec.template.spec.volumes | Where-Object { $_.name -eq 'data' }).persistentVolumeClaim.claimName | Should -Be 't-zabbix-proxy-data'
                }
                'StatefulSet' {
                    $w.spec.volumeClaimTemplates[0].spec.resources.requests.storage | Should -Be '5Gi'
                    (Get-Manifest $r.Docs 'Service' 't-zabbix-proxy-headless').spec.clusterIP | Should -Be 'None'
                }
                'Singleton' { $r.Text | Should -Match 'mountPath: /var/lib/zabbix/db_data' }
            }
        }

        It 'uses an existing PSK Secret, or none with proxy.psk.enabled=false' {
            $r = Get-Rendered ($RmOn + 'proxy.psk.existingSecret=my-proxy-psk')
            (Get-Objects $r) | Should -Not -Contain 'Secret t-zabbix-proxy-psk'
            ((Get-Manifest $r.Docs 'Deployment' 't-zabbix-proxy').spec.template.spec.volumes | Where-Object { $_.name -eq 'psk' }).secret.secretName | Should -Be 'my-proxy-psk'
            $r = Get-Rendered ($RmOn + 'proxy.psk.enabled=false')
            (Get-Objects $r) | Should -Not -Contain 'Secret t-zabbix-proxy-psk'
            $c = Get-ContainerSpec (Get-Manifest $r.Docs 'Deployment' 't-zabbix-proxy') 'proxy'
            $c.Env.Keys -join ',' | Should -Not -Match 'ZBX_TLS'
            $c.Container.Contains('command') | Should -BeFalse
        }

        It 'generates the proxy PSK once per render: identity = proxy name, 32-byte hex key, kept' {
            $d = Get-SecretData $RmR.Docs 't-zabbix-proxy-psk'
            $d['identity'] | Should -Be 'c1-proxy'
            $d['psk'] | Should -Match '^[0-9a-f]{64}$'
            $sec = Get-Manifest $RmR.Docs 'Secret' 't-zabbix-proxy-psk'
            $sec.metadata.annotations['helm.sh/resource-policy'] | Should -Be 'keep'
            $RmDep.spec.template.metadata.annotations['checksum/psk'] | Should -Match '^[0-9a-f]{64}$'
        }

        It 'lets agents in and the proxy out (NetworkPolicy)' {
            $np = Get-Manifest $RmR.Docs 'NetworkPolicy' 't-zabbix-proxy'
            $np.spec.ingress[0].ports[0].port | Should -Be '10051'
            $np.spec.ingress[0].from[0].Contains('podSelector') | Should -BeTrue
            $np.spec.egress[0].ports[0].port | Should -Be '10051'
            $np.spec.egress[0].Contains('to') | Should -BeFalse
            $ports = @($np.spec.egress | ForEach-Object { $_.ports } | ForEach-Object { "$($_.port)/$($_.protocol)" })
            $ports | Should -Contain '10050/TCP'
            $ports | Should -Contain '161/UDP'
            $ports | Should -Not -Contain '6443/TCP'
            $r = Get-Rendered ($RmOn + @('kubernetesMonitoring.enabled=true', 'proxy.serverEgress[0].ipBlock.cidr=203.0.113.10/32', 'nodeAgent.enabled=true',
                'nodeAgent.nodeCidrs={10.0.0.0/24}', 'nodeAgent.psk.enabled=false'))
            $np = Get-Manifest $r.Docs 'NetworkPolicy' 't-zabbix-proxy'
            $np.spec.ingress[1].from[0].ipBlock.cidr | Should -Be '10.0.0.0/24'
            $np.spec.egress[0].to[0].ipBlock.cidr | Should -Be '203.0.113.10/32'
            $ports = @($np.spec.egress | ForEach-Object { $_.ports } | ForEach-Object { "$($_.port)/$($_.protocol)" })
            foreach ($p in '443/TCP', '6443/TCP', '8080/TCP', '9100/TCP') { $ports | Should -Contain $p }
            $r = Get-Rendered ($RmOn + @('kubernetesMonitoring.enabled=true', 'proxy.egress[0].ports[0].port=12345'))
            $ports = @((Get-Manifest $r.Docs 'NetworkPolicy' 't-zabbix-proxy').spec.egress | ForEach-Object { $_.ports } | ForEach-Object { "$($_.port)" })
            $ports | Should -Contain '12345'
            $ports | Should -Not -Contain '10050'
            $ports | Should -Not -Contain '6443'
        }

        It 'gives the Kubernetes template exactly the access it needs (<Why>)' -ForEach @(
            @{ Why = 'full mode'; Set = @('kubernetesMonitoring.enabled=true'); NodeProxy = $true }
            @{ Why = 'remote mode, without nodes/proxy'; Remote = $true; Set = @('kubernetesMonitoring.enabled=true', 'kubernetesMonitoring.nodeProxy=false'); NodeProxy = $false }
        ) {
            $r = Get-Rendered ($(if ($Remote) { $RmOn } else { @() }) + $Set)
            $r.ExitCode | Should -Be 0 -Because $r.Text
            Get-NullKeys $r.Text | Should -BeNullOrEmpty
            $sa = Get-Manifest $r.Docs 'ServiceAccount' 't-zabbix-kubernetes'
            $sa.automountServiceAccountToken | Should -Be 'false'
            $tok = Get-Manifest $r.Docs 'Secret' 't-zabbix-kubernetes-token'
            $tok.type | Should -Be 'kubernetes.io/service-account-token'
            $tok.metadata.annotations['kubernetes.io/service-account.name'] | Should -Be 't-zabbix-kubernetes'
            $cr = Get-Manifest $r.Docs 'ClusterRole' 'default-t-zabbix-kubernetes'
            $rules = @($cr.rules | ForEach-Object { "$((@($_.resources) + @($_.nonResourceURLs) | Where-Object { $_ }) -join '+'):$(@($_.verbs) -join '+')" })
            # list nodes: for the PVC usage template (kubernetesMonitoring.templates).
            $want = @('endpoints:list', 'nodes:list') + $(if ($NodeProxy) { @('nodes/proxy:get') } else { @() }) + @('/livez+/readyz:get')
            $rules -join ' ' | Should -Be ($want -join ' ')
            $b = Get-Manifest $r.Docs 'ClusterRoleBinding' 'default-t-zabbix-kubernetes'
            $b.roleRef.name | Should -Be 'default-t-zabbix-kubernetes'
            $b.subjects[0].name | Should -Be 't-zabbix-kubernetes'
            $b.subjects[0].namespace | Should -Be 'default'
            if (-not $Remote) {
                $ports = @((Get-Manifest $r.Docs 'NetworkPolicy' 't-zabbix-server').spec.egress | ForEach-Object { $_.ports } | ForEach-Object { "$($_.port)" })
                foreach ($p in '443', '6443', '8080', '9100') { $ports | Should -Contain $p }
            }
        }

        It 'sends the Kubernetes token only to kubernetesMonitoring''s peers (<Why>)' -ForEach @(
            @{ Why = 'full mode, the server'; Np = 't-zabbix-server' }
            @{ Why = 'remote mode, the proxy'; Remote = $true; Np = 't-zabbix-proxy' }
        ) {
            # The egress rules with this port.
            function Get-Rule($R, [string]$Port) {
                @((Get-Manifest $R.Docs 'NetworkPolicy' $Np).spec.egress | Where-Object { @($_.ports | ForEach-Object { "$($_.port)" }) -contains $Port })
            }
            $on = $(if ($Remote) { $RmOn } else { @() }) + @('kubernetesMonitoring.enabled=true')
            # Default: any address, so it works out of the box.
            $r = Get-Rendered $on
            $r.ExitCode | Should -Be 0 -Because $r.Text
            foreach ($port in '443', '6443', '8080', '9100') {
                $rule = @(Get-Rule $r $port)
                $rule.Count | Should -Be 1 -Because $port
                $rule[0].Contains('to') | Should -BeFalse -Because $port
            }
            $r = Get-Rendered ($on + @('kubernetesMonitoring.stateMetricsPeers[0].namespaceSelector.matchLabels.team=monitoring',
                'kubernetesMonitoring.stateMetricsPeers[0].podSelector.matchLabels.app=ksm', 'kubernetesMonitoring.nodeExporterPeers[0].ipBlock.cidr=10.0.0.0/24',
                'kubernetesMonitoring.apiServerPeers[0].ipBlock.cidr=10.0.0.10/32'))
            $r.ExitCode | Should -Be 0 -Because $r.Text
            Get-NullKeys $r.Text | Should -BeNullOrEmpty
            $ksm = @(Get-Rule $r '8080')
            $ksm.Count | Should -Be 1
            @($ksm[0].ports).Count | Should -Be 1
            $ksm[0].to[0].namespaceSelector.matchLabels.team | Should -Be 'monitoring'
            $ksm[0].to[0].podSelector.matchLabels.app | Should -Be 'ksm'
            @(Get-Rule $r '9100')[0].to[0].ipBlock.cidr | Should -Be '10.0.0.0/24'
            $api = @(Get-Rule $r '6443')
            $api[0].to[0].ipBlock.cidr | Should -Be '10.0.0.10/32'
            @($api[0].ports | ForEach-Object { "$($_.port)" }) -join ',' | Should -Be '443,6443'
        }

        It 'warns in the notes that the Kubernetes token goes to any kube-state-metrics endpoint until stateMetricsPeers is set (<Why>)' -ForEach @(
            @{ Why = 'full mode'; Set = @('kubernetesMonitoring.enabled=true'); Warn = $true; Match = 'Narrow where the server may connect' }
            @{ Why = 'remote mode'; Remote = $true; Set = @('kubernetesMonitoring.enabled=true'); Warn = $true; Match = 'Narrow where the proxy may connect' }
            @{ Why = 'peers set'; Set = @('kubernetesMonitoring.enabled=true', 'kubernetesMonitoring.stateMetricsPeers[0].podSelector.matchLabels.app=ksm'); Warn = $false }
        ) {
            $a = @('install', 'n', $Chart, '--dry-run=client', '--namespace', 'default')
            foreach ($s in $(if ($Remote) { $RmOn } else { @() }) + $Set) { $a += @('--set', $s) }
            $out = Join-Output (helm @a 2>&1)
            $LASTEXITCODE | Should -Be 0 -Because $out
            $notes = $out.Substring($out.IndexOf('NOTES:'))
            if ($Warn) {
                $notes | Should -Match 'WARNING: the template sends the token to the kube-state-metrics endpoint it finds by name'
                $notes | Should -Match $Match
                $notes | Should -Match 'namespaceSelector: \{ matchLabels: \{ kubernetes\.io/metadata\.name: monitoring \} \}'
                $notes | Should -Match 'podSelector: \{ matchLabels: \{ app\.kubernetes\.io/name: kube-state-metrics \} \}'
                $notes | Should -Match 'kubernetesMonitoring\.nodeProxy=false'
            } else {
                $notes | Should -Not -Match 'WARNING: the template sends the token'
            }
        }

        It 'says in the notes that Kubernetes monitoring without a proxy needs a proxy in the cluster' {
            $a = @('install', 'n', $Chart, '--dry-run=client', '--namespace', 'default')
            foreach ($s in @('server.enabled=false', 'web.enabled=false', 'database.mode=none', 'kubernetesMonitoring.enabled=true')) { $a += @('--set', $s) }
            $out = Join-Output (helm @a 2>&1)
            $LASTEXITCODE | Should -Be 0 -Because $out
            $notes = $out.Substring($out.IndexOf('NOTES:'))
            $notes | Should -Match 'This release runs no proxy: the cluster''s host must be monitored by a Zabbix proxy that runs inside\s+this cluster'
            $notes | Should -Not -Match 'monitored by server'
            $notes | Should -Match 'monitored by that proxy'
        }

        It 'matches only its own node agents with clusterName in full mode (central server of remote clusters)' {
            $na = @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/24}')
            $r = Get-Rendered ($na + @('clusterName=prod.eu'))
            $r.ExitCode | Should -Be 0 -Because $r.Text
            (Get-ContainerSpec (Get-Manifest $r.Docs 'DaemonSet' 't-zabbix-node-agent') 'agent').Env['ZBX_METADATA'] | Should -Be 'k8s-node prod.eu'
            $c = Get-ContainerSpec (Get-Manifest $r.Docs 'Job' 't-zabbix-node-agent-setup') 'setup'
            $c.Env['ZBX_METADATA'] | Should -Be '"k8s-node prod.eu"'
            # A JSON string with a regular expression: exactly this metadata (the dot escaped), so
            # "k8s-node prod.eu2" or "k8s-node prodXeu" from another cluster doesn't match.
            $c.Env['ZBX_METADATA_MATCH'] | Should -Be '"^k8s-node prod\\.eu$"'
            $c.Env['ZBX_ACTION_NAME'] | Should -Be '"k8s node agents (t)"'
            $c.Env['ZBX_PROXY_NAME'] | Should -BeNullOrEmpty
            # Without clusterName: "contains", as before.
            $c = Get-ContainerSpec (Get-Manifest (Get-Rendered $na).Docs 'Job' 't-zabbix-node-agent-setup') 'setup'
            $c.Env['ZBX_METADATA'] | Should -Be '"k8s-node"'
            $c.Env.Contains('ZBX_METADATA_MATCH') | Should -BeFalse
            # Remote mode keeps "contains" plus the proxy condition.
            $r = Get-Rendered ($RmOn + $RmApi + @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/24}', 'nodeAgent.psk.existingSecret=central-autoreg-psk'))
            (Get-ContainerSpec (Get-Manifest $r.Docs 'Job' 't-zabbix-node-agent-setup') 'setup').Env.Contains('ZBX_METADATA_MATCH') | Should -BeFalse
        }

        It 'verifies the central API with nodeAgent.autoregistration.caSecret in both Jobs' {
            $r = Get-Rendered ($RmOn + $RmApi + @('nodeAgent.autoregistration.caSecret.name=central-ca', 'proxy.register.enabled=true',
                'nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/24}', 'nodeAgent.psk.existingSecret=central-autoreg-psk'))
            $r.ExitCode | Should -Be 0 -Because $r.Text
            Get-NullKeys $r.Text | Should -BeNullOrEmpty
            foreach ($j in @(@{ Job = 't-zabbix-proxy-register'; C = 'register' }, @{ Job = 't-zabbix-node-agent-setup'; C = 'setup' })) {
                $m = Get-Manifest $r.Docs 'Job' $j.Job
                $c = Get-ContainerSpec $m $j.C
                $c.Env['ZBX_API_CA_FILE'] | Should -Be '/run/secrets/zabbix-api-ca/ca.crt' -Because $j.Job
                ($c.Container.volumeMounts | Where-Object { $_.name -eq 'api-ca' }).mountPath | Should -Be '/run/secrets/zabbix-api-ca' -Because $j.Job
                $v = ($m.spec.template.spec.volumes | Where-Object { $_.name -eq 'api-ca' }).secret
                $v.secretName | Should -Be 'central-ca' -Because $j.Job
                $v.items[0].key | Should -Be 'ca.crt'
                $v.items[0].path | Should -Be 'ca.crt'
            }
            # Without it: the image's CA bundle, nothing mounted.
            $r = Get-Rendered ($RmOn + $RmApi + @('proxy.register.enabled=true'))
            $c = Get-ContainerSpec (Get-Manifest $r.Docs 'Job' 't-zabbix-proxy-register') 'register'
            $c.Env.Contains('ZBX_API_CA_FILE') | Should -BeFalse
            $r.Text | Should -Not -Match 'api-ca'
        }

        It 'registers on the central server with proxy.register (hook Job, token only, restricted)' {
            $r = Get-Rendered ($RmOn + $RmApi + @('proxy.register.enabled=true', 'kubernetesMonitoring.enabled=true'))
            $r.ExitCode | Should -Be 0 -Because $r.Text
            Get-NullKeys $r.Text | Should -BeNullOrEmpty
            $j = Get-Manifest $r.Docs 'Job' 't-zabbix-proxy-register'
            $j.metadata.annotations['helm.sh/hook'] | Should -Be 'post-install,post-upgrade'
            $j.metadata.annotations['helm.sh/hook-weight'] | Should -Be '-1'
            $s = $j.spec.template.spec
            $s.securityContext.runAsNonRoot | Should -Be 'true'
            $s.securityContext.seccompProfile.type | Should -Be 'RuntimeDefault'
            $s.automountServiceAccountToken | Should -Be 'false'
            $c = Get-ContainerSpec $j 'register'
            $c.Container.securityContext.readOnlyRootFilesystem | Should -Be 'true'
            $c.Container.securityContext.capabilities.drop | Should -Contain 'ALL'
            $c.Env['ZBX_API_URL'] | Should -Be 'https://zabbix.example.net/api_jsonrpc.php'
            # (JSON strings: the script puts them into its API calls as they are.)
            $c.Env['ZBX_HOST_NAME'] | Should -Be '"k8s-c1"'
            $c.Env['ZBX_PROXY_NAME'] | Should -Be '"c1-proxy"'
            ($s.volumes | Where-Object { $_.name -eq 'api-token' }).secret.secretName | Should -Be 'central-token'
            ($s.volumes | Where-Object { $_.name -eq 'kubernetes-token' }).secret.secretName | Should -Be 't-zabbix-kubernetes-token'
            @($s.volumes | Where-Object { $_.name -eq 'admin' }).Count | Should -Be 0
            $np = Get-Manifest $r.Docs 'NetworkPolicy' 't-zabbix-proxy-register'
            $np.spec.egress[0].ports[0].port | Should -Be '443'
            $np.spec.Contains('ingress') | Should -BeFalse
        }

        It 'points the node agents at the proxy, with the cluster in their metadata' {
            $r = Get-Rendered ($RmOn + @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/24}', 'nodeAgent.psk.existingSecret=central-autoreg-psk'))
            $r.ExitCode | Should -Be 0 -Because $r.Text
            $a = Get-ContainerSpec (Get-Manifest $r.Docs 'DaemonSet' 't-zabbix-node-agent') 'agent'
            $a.Env['ZBX_SERVER_HOST'] | Should -Be 't-zabbix-proxy.default.svc:10051'
            $a.Env['ZBX_METADATA'] | Should -Be 'k8s-node c1'
            # No central API: no Job, no hook.
            (Get-Objects $r) | Should -Not -Contain 'Job t-zabbix-node-agent-setup'
            $r.Text | Should -Not -Match 'helm\.sh/hook'
            # An explicit serverActive still wins.
            $r = Get-Rendered ($RmOn + @('nodeAgent.enabled=true', 'nodeAgent.serverActive=other.example.net:10051', 'nodeAgent.psk.enabled=false'))
            (Get-ContainerSpec (Get-Manifest $r.Docs 'DaemonSet' 't-zabbix-node-agent') 'agent').Env['ZBX_SERVER_HOST'] | Should -Be 'other.example.net:10051'
        }

        It 'sets up the central server for the node agents with its API' {
            $r = Get-Rendered ($RmOn + $RmApi + @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/24}', 'nodeAgent.psk.existingSecret=central-autoreg-psk'))
            $r.ExitCode | Should -Be 0 -Because $r.Text
            $c = Get-ContainerSpec (Get-Manifest $r.Docs 'Job' 't-zabbix-node-agent-setup') 'setup'
            $c.Env['ZBX_API_URL'] | Should -Be 'https://zabbix.example.net/api_jsonrpc.php'
            $c.Env['ZBX_ACTION_NAME'] | Should -Be '"k8s node agents (c1)"'
            $c.Env['ZBX_PROXY_NAME'] | Should -Be '"c1-proxy"'
            $c.Env['ZBX_METADATA'] | Should -Match '^"?k8s-node c1"?$'
            $np = Get-Manifest $r.Docs 'NetworkPolicy' 't-zabbix-node-agent-setup'
            $np.spec.egress[0].ports[0].port | Should -Be '443'
        }

        It 'leaves out the frontend with web.enabled=false (full mode)' {
            $r = Get-Rendered @('web.enabled=false')
            $r.ExitCode | Should -Be 0 -Because $r.Text
            (Get-Objects $r) -join ',' | Should -Not -Match 't-zabbix-web|t-zabbix-admin'
            (Get-Objects $r) | Should -Contain 'Deployment t-zabbix-server'
            # Nor do the notes point at it or its Admin Secret.
            $out = Join-Output (helm install n $Chart --dry-run=client --namespace default --set web.enabled=false 2>&1)
            $LASTEXITCODE | Should -Be 0 -Because $out
            $notes = $out.Substring($out.IndexOf('NOTES:'))
            $notes | Should -Match 'No web frontend here \(web\.enabled=false\)'
            $notes | Should -Not -Match 'Web frontend:|n-zabbix-web|n-zabbix-admin|Sign in as Admin|web pod'
            $notes | Should -Match 'Agents and proxies \(trapper\): n-zabbix-server\.default\.svc:10051'
        }

        It 'says in the notes how to finish remote mode, without printing secrets (<Why>)' -ForEach @(
            @{ Why = 'by hand'; Set = @('kubernetesMonitoring.enabled=true'); Match = @('Create the proxy in the central Zabbix', 'get secret n-zabbix-proxy-psk', 'get secret n-zabbix-kubernetes-token', 'monitored by proxy "c1-proxy"', 'kube-state-metrics') }
            @{ Why = 'proxy.register'; Set = @('kubernetesMonitoring.enabled=true', 'proxy.register.enabled=true') + @('nodeAgent.autoregistration.apiUrl=https://zabbix.example.net/api_jsonrpc.php', 'nodeAgent.autoregistration.apiTokenSecret.name=central-token'); Match = @('The register Job', 'k8s-c1') }
            @{ Why = 'no PSK'; Set = @('proxy.psk.enabled=false'); Match = @('WARNING: proxy\.psk\.enabled is false') }
            @{ Why = 'no NetworkPolicy'; Set = @('networkPolicy.enabled=false'); Match = @('WARNING: networkPolicy\.enabled is false') }
            @{ Why = 'node agents by hand'; Set = @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/24}', 'nodeAgent.psk.existingSecret=central-autoreg-psk'); Match = @('Proxy equals c1-proxy', 'Host metadata contains\s+k8s-node c1') }
            @{ Why = 'node agents unencrypted, by hand'; Set = @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/24}', 'nodeAgent.psk.enabled=false'); Match = @('CENTRAL server''s autoregistration must accept unencrypted', 'allow\s+"No encryption"', 'can then register hosts there without a key') }
            @{ Why = 'node agents unencrypted, setup Job'; Set = @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/24}', 'nodeAgent.psk.enabled=false') + @('nodeAgent.autoregistration.apiUrl=https://zabbix.example.net/api_jsonrpc.php', 'nodeAgent.autoregistration.apiTokenSecret.name=central-token'); Match = @('the setup\s+Job added "No encryption" there', 'without a key', 'release is marked failed \(--atomic rolls it back, the proxy too\)') }
            @{ Why = 'register Job: unreachable API'; Set = @('proxy.register.enabled=true') + @('nodeAgent.autoregistration.apiUrl=https://zabbix.example.net/api_jsonrpc.php', 'nodeAgent.autoregistration.apiTokenSecret.name=central-token'); Match = @('proxy\.register\.timeoutSeconds, the Job \(a post-install/post-upgrade hook\) fails and the release is\s+marked failed \(--atomic rolls it back, the proxy too\)') }
        ) {
            $a = @('install', 'n', $Chart, '--dry-run=client', '--namespace', 'default')
            foreach ($s in $RmOn + $Set) { $a += @('--set', $s) }
            $out = Join-Output (helm @a 2>&1)
            $LASTEXITCODE | Should -Be 0 -Because $out
            $notes = $out.Substring($out.IndexOf('NOTES:'))
            foreach ($m in $Match) { $notes | Should -Match $m }
            $notes | Should -Not -Match '[0-9a-f]{64}'
        }

        It 'accepts an http:// apiUrl only with allowInsecureHttp, and warns in the notes' {
            $set = $RmOn + @('proxy.register.enabled=true', 'kubernetesMonitoring.enabled=true', 'nodeAgent.autoregistration.apiUrl=http://zabbix.example.net/api_jsonrpc.php',
                'nodeAgent.autoregistration.apiTokenSecret.name=central-token', 'nodeAgent.autoregistration.allowInsecureHttp=true')
            $r = Get-Rendered $set
            $r.ExitCode | Should -Be 0 -Because $r.Text
            (Get-ContainerSpec (Get-Manifest $r.Docs 'Job' 't-zabbix-proxy-register') 'register').Env['ZBX_API_URL'] | Should -Be 'http://zabbix.example.net/api_jsonrpc.php'
            (Get-Manifest $r.Docs 'NetworkPolicy' 't-zabbix-proxy-register').spec.egress[0].ports[0].port | Should -Be '80'
            $a = @('install', 'n', $Chart, '--dry-run=client', '--namespace', 'default'); foreach ($x in $set) { $a += @('--set', $x) }
            $out = Join-Output (helm @a 2>&1)
            $LASTEXITCODE | Should -Be 0 -Because $out
            $notes = $out.Substring($out.IndexOf('NOTES:'))
            $notes | Should -Match 'WARNING: nodeAgent\.autoregistration\.apiUrl is http:// \(allowInsecureHttp\): the central server''s API\s+token and this cluster''s ServiceAccount token \(\{\$KUBE\.API\.TOKEN\}\) cross the network unencrypted'
            # https: no warning.
            $a = @('install', 'n', $Chart, '--dry-run=client', '--namespace', 'default'); foreach ($x in ($RmOn + $RmApi + @('proxy.register.enabled=true'))) { $a += @('--set', $x) }
            $out = Join-Output (helm @a 2>&1)
            $out | Should -Not -Match 'is http://'
        }

        It 'replaces the Jobs'' API egress rule with nodeAgent.autoregistration.apiEgress' {
            $set = $RmOn + $RmApi + @('proxy.register.enabled=true', 'nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/24}', 'nodeAgent.psk.existingSecret=central-autoreg-psk',
                'nodeAgent.autoregistration.apiEgress[0].to[0].ipBlock.cidr=10.9.0.0/16', 'nodeAgent.autoregistration.apiEgress[0].ports[0].port=8080', 'nodeAgent.autoregistration.apiEgress[0].ports[0].protocol=TCP')
            $r = Get-Rendered $set
            $r.ExitCode | Should -Be 0 -Because $r.Text
            Get-NullKeys $r.Text | Should -BeNullOrEmpty
            foreach ($np in 't-zabbix-proxy-register', 't-zabbix-node-agent-setup') {
                $e = @((Get-Manifest $r.Docs 'NetworkPolicy' $np).spec.egress)
                $ports = @($e | ForEach-Object { $_.ports } | ForEach-Object { "$($_.port)" })
                $ports | Should -Contain '8080' -Because $np
                $ports | Should -Not -Contain '443' -Because $np
                ($e | Where-Object { "$($_.ports[0].port)" -eq '8080' }).to[0].ipBlock.cidr | Should -Be '10.9.0.0/16' -Because $np
                $ports | Should -Contain '53' -Because "$np keeps DNS"
            }
        }

        It 'takes the API''s port from apiUrl for the Jobs'' egress rule (<Url>)' -ForEach @(
            @{ Url = 'https://zbx.example.net:8443/api_jsonrpc.php'; Port = '8443' }
            @{ Url = 'https://[fd00::1]:8443/api_jsonrpc.php'; Port = '8443' }
            @{ Url = 'https://[fd00::1]/api_jsonrpc.php'; Port = '443' }
            @{ Url = 'https://10.1.2.3:65535/api_jsonrpc.php'; Port = '65535' }
        ) {
            $r = Get-Rendered ($RmOn + @('proxy.register.enabled=true', "nodeAgent.autoregistration.apiUrl=$Url", 'nodeAgent.autoregistration.apiTokenSecret.name=central-token'))
            $r.ExitCode | Should -Be 0 -Because $r.Text
            (Get-Manifest $r.Docs 'NetworkPolicy' 't-zabbix-proxy-register').spec.egress[0].ports[0].port | Should -Be $Port
        }

        It 'passes the proxy''s record macro, clusterName and takeOver to the register Job, and the record to the central setup Job' {
            $set = $RmOn + $RmApi + @('proxy.register.enabled=true', 'nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/24}', 'nodeAgent.psk.existingSecret=central-autoreg-psk')
            $r = Get-Rendered $set
            $r.ExitCode | Should -Be 0 -Because $r.Text
            $reg = (Get-ContainerSpec (Get-Manifest $r.Docs 'Job' 't-zabbix-proxy-register') 'register').Env
            $reg['ZBX_PROXY_RECORD'] | Should -Be '"{$K8S.PROXY.CLUSTER:\"c1-proxy\"}"'
            $reg['ZBX_CLUSTER_NAME'] | Should -Be 'c1'
            $reg.Contains('ZBX_TAKEOVER') | Should -BeFalse
            $setup = (Get-ContainerSpec (Get-Manifest $r.Docs 'Job' 't-zabbix-node-agent-setup') 'setup').Env
            $setup['ZBX_PROXY_RECORD'] | Should -Be '"{$K8S.PROXY.CLUSTER:\"c1-proxy\"}"'
            $setup['ZBX_CLUSTER_NAME'] | Should -Be 'c1'
            $r = Get-Rendered ($set + @('proxy.register.takeOver=true'))
            (Get-ContainerSpec (Get-Manifest $r.Docs 'Job' 't-zabbix-proxy-register') 'register').Env['ZBX_TAKEOVER'] | Should -Be 'true'
            # The in-cluster setup Job has no proxy.
            $c = (Get-ContainerSpec (Get-Manifest (Get-Rendered @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/24}')).Docs 'Job' 't-zabbix-node-agent-setup') 'setup').Env
            $c.Contains('ZBX_PROXY_RECORD') | Should -BeFalse
        }

        It 'passes takeOverPsk and rotatePsk to the setup Job only when set, in both modes (<Why>)' -ForEach @(
            @{ Why = 'remote mode'; Set = @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/24}', 'nodeAgent.psk.existingSecret=central-autoreg-psk'); Remote = $true }
            @{ Why = 'full mode'; Set = @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/24}') }
        ) {
            $base = $(if ($Remote) { $RmOn + $RmApi } else { @() }) + $Set
            $c = Get-ContainerSpec (Get-Manifest (Get-Rendered $base).Docs 'Job' 't-zabbix-node-agent-setup') 'setup'
            $c.Env.Contains('ZBX_PSK_TAKEOVER') | Should -BeFalse
            $c.Env.Contains('ZBX_PSK_ROTATE') | Should -BeFalse
            $r = Get-Rendered ($base + @('nodeAgent.autoregistration.takeOverPsk=true', 'nodeAgent.autoregistration.rotatePsk=true'))
            $r.ExitCode | Should -Be 0 -Because $r.Text
            $c = Get-ContainerSpec (Get-Manifest $r.Docs 'Job' 't-zabbix-node-agent-setup') 'setup'
            $c.Env['ZBX_PSK_TAKEOVER'] | Should -Be 'true'
            $c.Env['ZBX_PSK_ROTATE'] | Should -Be 'true'
            # Without PSK there is nothing to take over or rotate.
            $r = Get-Rendered ($base + @('nodeAgent.psk.enabled=false', 'nodeAgent.autoregistration.takeOverPsk=true', 'nodeAgent.autoregistration.rotatePsk=true'))
            $c = Get-ContainerSpec (Get-Manifest $r.Docs 'Job' 't-zabbix-node-agent-setup') 'setup'
            $c.Env.Contains('ZBX_PSK_TAKEOVER') | Should -BeFalse
            # The notes warn while rotatePsk is on.
            $a = @('install', 'n', $Chart, '--dry-run=client', '--namespace', 'default'); foreach ($x in ($base + @('nodeAgent.autoregistration.rotatePsk=true'))) { $a += @('--set', $x) }
            $out = Join-Output (helm @a 2>&1)
            $LASTEXITCODE | Should -Be 0 -Because $out
            $out | Should -Match 'WARNING: nodeAgent\.autoregistration\.rotatePsk is true'
        }

        It 'limits the Jobs that use the central API to timeoutSeconds + 120 s, and says how long Helm must wait' {
            $r = Get-Rendered ($RmOn + $RmApi + @('proxy.register.enabled=true', 'nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/24}', 'nodeAgent.psk.existingSecret=central-autoreg-psk'))
            $r.ExitCode | Should -Be 0 -Because $r.Text
            (Get-Manifest $r.Docs 'Job' 't-zabbix-proxy-register').spec.activeDeadlineSeconds | Should -Be '240'   # 120 + 120: within Helm's default 5m
            (Get-Manifest $r.Docs 'Job' 't-zabbix-node-agent-setup').spec.activeDeadlineSeconds | Should -Be '720'   # 600 + 120
            # The in-cluster setup Job keeps its limit (600 + 300).
            (Get-Manifest (Get-Rendered @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/24}')).Docs 'Job' 't-zabbix-node-agent-setup').spec.activeDeadlineSeconds | Should -Be '900'
            $a = @('install', 'n', $Chart, '--dry-run=client', '--namespace', 'default')
            foreach ($x in ($RmOn + $RmApi + @('proxy.register.enabled=true', 'nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/24}', 'nodeAgent.psk.existingSecret=central-autoreg-psk'))) { $a += @('--set', $x) }
            $out = Join-Output (helm @a 2>&1)
            $LASTEXITCODE | Should -Be 0 -Because $out
            $out | Should -Match 'The Job may run up to 240s\s+\(activeDeadlineSeconds\); Helm waits for it at most --timeout \(default 5m\)'
            $out | Should -Match 'The Job may run up to 720s \(activeDeadlineSeconds\); Helm waits for it at most --timeout'
        }

        It 'refuses <Why>' -ForEach @(
            @{ Set = @('proxy.enabled=true', 'proxy.serverAddress=z', 'proxy.hostname=p', 'clusterName=c'); Why = 'proxy\.enabled is remote mode: set server\.enabled=false' }
            @{ Set = @('server.enabled=false'); Why = 'web\.enabled needs server\.enabled' }
            @{ Set = @('server.enabled=false', 'web.enabled=false'); Why = 'runs no database: set database\.mode=none' }
            @{ Set = @('server.enabled=false', 'web.enabled=false', 'database.mode=none'); Why = 'server\.enabled=false leaves nothing to install' }
            @{ Set = @('database.mode=none'); Why = 'database\.mode none is for remote mode' }
            @{ Set = @('web.enabled=false', 'ingress.enabled=true', 'ingress.host=z'); Why = 'ingress\.enabled needs web\.enabled' }
            @{ Set = @('web.enabled=false', 'nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/8}'); Why = 'web\.enabled=false leaves out' }
            @{ Set = @('server.enabled=false', 'web.enabled=false', 'database.mode=none', 'nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/8}'); Why = 'nodeAgent needs somewhere to send to' }
            @{ Set = @('server.enabled=false', 'web.enabled=false', 'database.mode=none', 'proxy.enabled=true', 'proxy.hostname=p', 'clusterName=c'); Why = 'proxy\.serverAddress is required' }
            @{ Set = @('server.enabled=false', 'web.enabled=false', 'database.mode=none', 'proxy.enabled=true', 'proxy.serverAddress=z', 'clusterName=c'); Why = 'proxy\.hostname is required' }
            @{ Set = @('server.enabled=false', 'web.enabled=false', 'database.mode=none', 'proxy.enabled=true', 'proxy.serverAddress=z', 'proxy.hostname=p'); Why = 'clusterName is required' }
            @{ OnRm = $true; Set = @('clusterName=a b'); Why = 'clusterName must be 1 to 60' }
            @{ OnRm = $true; Set = @('proxy.serverAddress=z:10051'); Why = 'must not include the port' }
            @{ OnRm = $true; Set = @('proxy.psk=null'); Why = 'proxy\.psk must be a map' }
            @{ OnRm = $true; Set = @('proxy.register.enabled=true'); Why = 'proxy\.register needs the central server''s API' }
            @{ OnRm = $true; Set = @('nodeAgent.autoregistration.apiUrl=https://z/api_jsonrpc.php'); Why = 'apiUrl needs nodeAgent\.autoregistration\.apiTokenSecret' }
            @{ OnRm = $true; Set = @('nodeAgent.autoregistration.apiUrl=ftp://z', 'nodeAgent.autoregistration.apiTokenSecret.name=t'); Why = 'must be an http:// or https:// URL' }
            @{ OnRm = $true; Set = @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/8}'); Why = 'nodeAgent with proxy\.enabled: the node agents autoregister on the central Zabbix server through the proxy' }
            @{ OnRm = $true; Set = @('nodeAgent.enabled=true', 'nodeAgent.psk.existingSecret=x'); Why = 'nodeAgent\.nodeCidrs is required' }
            @{ OnRm = $true; Set = @('proxy.register.enabled=true', 'nodeAgent.autoregistration.apiUrl=https://z/a', 'nodeAgent.autoregistration.apiTokenSecret.name=t', 'proxy.register.backoffLimit=7'); Why = 'backoffLimit must be a whole number from 0 to 3' }
            @{ OnRm = $true; Set = @('workload.kind=StatefulSet', 'proxy.persistence.enabled=true', 'proxy.persistence.existingClaim=x'); Why = 'existingClaim' }
            @{ OnRm = $true; Set = @('proxy.trapperFrom=x'); Why = 'trapperFrom must be a list' }
            @{ Set = @('proxy=null'); Why = 'proxy must be a map \(see values\.yaml\)' }
            @{ Set = @('kubernetesMonitoring=null'); Why = 'kubernetesMonitoring must be a map \(see values\.yaml\)' }
            @{ Set = @('nodeAgent=null'); Why = 'nodeAgent must be a map \(see values\.yaml\)' }
            @{ OnRm = $true; Set = @('proxy=null'); Why = 'proxy must be a map \(see values\.yaml\)' }
            @{ OnRm = $true; Set = @('proxy.service.port=0'); Why = 'proxy\.service\.port must be 1 to 65535, got 0' }
            @{ OnRm = $true; Set = @('proxy.service.port=70000'); Why = 'proxy\.service\.port must be 1 to 65535, got 70000' }
            @{ OnRm = $true; Set = @('proxy.persistence.size='); Why = 'proxy\.persistence\.size must be a size such as 2Gi' }
            @{ OnRm = $true; Set = @('proxy.persistence.enabled=true', 'proxy.persistence.size=lots'); Why = 'proxy\.persistence\.size must be a size' }
            @{ Set = @('clusterName=a b'); Why = 'clusterName must be 1 to 60' }
            @{ Set = @('kubernetesMonitoring.enabled=true', 'kubernetesMonitoring.stateMetricsPeers=x'); Why = 'kubernetesMonitoring\.stateMetricsPeers must be a list of NetworkPolicy peers' }
            @{ OnRm = $true; Set = @('kubernetesMonitoring.enabled=true', 'proxy.egress[0].ports[0].port=1', 'kubernetesMonitoring.stateMetricsPeers[0].ipBlock.cidr=10.0.0.1/32'); Why = 'which proxy\.egress replaces' }
            @{ OnRm = $true; Set = @('nodeAgent.autoregistration.caSecret.name=ca'); Why = 'caSecret verifies the central server''s API certificate: it needs an https:// nodeAgent\.autoregistration\.apiUrl' }
            @{ OnRm = $true; Set = @('nodeAgent.autoregistration.apiUrl=http://z/api_jsonrpc.php', 'nodeAgent.autoregistration.allowInsecureHttp=true', 'nodeAgent.autoregistration.apiTokenSecret.name=t', 'nodeAgent.autoregistration.caSecret.name=ca'); Why = 'it needs an https://' }
            @{ OnRm = $true; Set = @('nodeAgent.autoregistration.apiUrl=http://z/api_jsonrpc.php', 'nodeAgent.autoregistration.apiTokenSecret.name=t'); Why = 'apiUrl is http:// \(http://z/api_jsonrpc\.php\): the central server''s API token, and with proxy\.register and kubernetesMonitoring this cluster''s ServiceAccount token, would cross the network unencrypted\. Use https:// .+ or set nodeAgent\.autoregistration\.allowInsecureHttp=true' }
            @{ OnRm = $true; Set = @('nodeAgent.autoregistration.apiUrl=https://user:secret@z/api_jsonrpc.php', 'nodeAgent.autoregistration.apiTokenSecret.name=t'); Why = 'apiUrl must not contain a user name or password' }
            @{ OnRm = $true; Set = @('nodeAgent.autoregistration.apiUrl=https://token@z/api_jsonrpc.php', 'nodeAgent.autoregistration.apiTokenSecret.name=t'); Why = 'apiUrl must not contain a user name or password' }
            @{ OnRm = $true; Set = @('nodeAgent.autoregistration.allowInsecureHttp=yes'); Why = 'allowInsecureHttp must be true or false' }
            @{ OnRm = $true; Set = @('nodeAgent.autoregistration.takeOverPsk=1'); Why = 'takeOverPsk must be true or false' }
            @{ OnRm = $true; Set = @('nodeAgent.autoregistration.rotatePsk=on'); Why = 'rotatePsk must be true or false' }
            @{ OnRm = $true; Set = @('nodeAgent.autoregistration.apiEgress=x'); Why = 'apiEgress must be a list of NetworkPolicy egress rules' }
            @{ OnRm = $true; Set = @('nodeAgent.autoregistration.apiUrl=https://zbx:0/x', 'nodeAgent.autoregistration.apiTokenSecret.name=t'); Why = 'apiUrl''s port must be 1 to 65535, got 0 in "https://zbx:0/x"' }
            @{ OnRm = $true; Set = @('nodeAgent.autoregistration.apiUrl=https://zbx:99999/x', 'nodeAgent.autoregistration.apiTokenSecret.name=t'); Why = 'apiUrl''s port must be 1 to 65535, got 99999' }
            @{ OnRm = $true; Set = @('nodeAgent.autoregistration.apiUrl=https://zbx:abc/x', 'nodeAgent.autoregistration.apiTokenSecret.name=t'); Why = 'apiUrl must have a host name or IP address with an optional port \(host or host:port, an IPv6 address in brackets\), got "zbx:abc"' }
            @{ OnRm = $true; Set = @('nodeAgent.autoregistration.apiUrl=https://fd00::1/x', 'nodeAgent.autoregistration.apiTokenSecret.name=t'); Why = 'apiUrl must have a host name or IP address with an optional port' }
            # The token Secret's shape, also without the node agents (proxy.register uses it too).
            @{ OnRm = $true; Set = @('proxy.register.enabled=true', 'nodeAgent.autoregistration.apiUrl=https://z/a', 'nodeAgent.autoregistration.apiTokenSecret=tok'); Why = 'apiTokenSecret must be a map' }
            @{ OnRm = $true; Set = @('proxy.register.enabled=true', 'nodeAgent.autoregistration.apiUrl=https://z/a', 'nodeAgent.autoregistration.apiTokenSecret.name=t', 'nodeAgent.autoregistration.apiTokenSecret.key='); Why = 'apiTokenSecret\.key must not be empty when name is set' }
            @{ Set = @('nodeAgent.autoregistration.apiTokenSecret=tok'); Why = 'apiTokenSecret must be a map' }
            @{ OnRm = $true; Set = @('nodeAgent.autoregistration.apiUrl=https://z/api_jsonrpc.php', 'nodeAgent.autoregistration.apiTokenSecret.name=t', 'nodeAgent.autoregistration.caSecret.name=ca', 'nodeAgent.autoregistration.caSecret.key='); Why = 'caSecret\.key must not be empty' }
            @{ OnRm = $true; Set = @('nodeAgent.autoregistration.caSecret=x'); Why = 'caSecret must be a map' }
        ) {
            # OnRm: on top of a valid remote mode.
            $r = Get-Rendered ($(if ($OnRm) { $RmOn } else { @() }) + $Set)
            $r.ExitCode | Should -Not -Be 0
            $r.Text | Should -Match $Why
        }

        It 'passes proxy.register.macros to the register Job: JSON names and values, secret values from their Secrets as files' {
            $f = Join-Path $TestDrive 'register-macros.yaml'
            Set-Content -Path $f -Value @'
proxy:
  register:
    macros:
      "{$A.TEXT}": "x y"
      "{$A.NUM}": 100000
      "{$A.NEG}": -5
      "{$A.FLOAT}": "1.10"
      "{$A.CTX:\"k8s/x\"}": { value: 'a"b\c<', description: "d" }
      "{$A.SECRET}": { type: secret, secretName: app-secret, key: password, description: "" }
'@
            $r = Invoke-Helm ($RmOn + $RmApi + @('proxy.register.enabled=true', 'kubernetesMonitoring.enabled=true')) 't' @('-f', $f)
            $r.ExitCode | Should -Be 0 -Because $r.Text
            Get-NullKeys $r.Text | Should -BeNullOrEmpty
            $j = Get-Manifest $r.Docs 'Job' 't-zabbix-proxy-register'
            $c = Get-ContainerSpec $j 'register'
            # One per line, tab-separated, sorted by name: kind, name, value (or the secret's file), description.
            $t = "`t"
            $c.Env['ZBX_MACROS'] -split "`n" | Should -Be @(
                ('text' + $t + '"{$A.CTX:\"k8s/x\"}"' + $t + '"a\"b\\c\u003c"' + $t + '"d"')
                ('text' + $t + '"{$A.FLOAT}"' + $t + '"1.10"' + $t)
                ('text' + $t + '"{$A.NEG}"' + $t + '"-5"' + $t)
                ('text' + $t + '"{$A.NUM}"' + $t + '"100000"' + $t)
                ('secret' + $t + '"{$A.SECRET}"' + $t + '/run/secrets/register-macros/m4' + $t + '""')
                ('text' + $t + '"{$A.TEXT}"' + $t + '"x y"' + $t))
            $s = $j.spec.template.spec
            $v = $s.volumes | Where-Object { $_.name -eq 'register-macros' }
            @($v.projected.sources).Count | Should -Be 1
            $v.projected.defaultMode | Should -Be '0440'
            $v.projected.sources[0].secret.name | Should -Be 'app-secret'
            $v.projected.sources[0].secret.items[0].key | Should -Be 'password'
            $v.projected.sources[0].secret.items[0].path | Should -Be 'm4'
            $m = $c.Container.volumeMounts | Where-Object { $_.name -eq 'register-macros' }
            $m.mountPath | Should -Be '/run/secrets/register-macros'
            $m.readOnly | Should -Be 'true'
            # Never through the environment.
            $r.Text | Should -Not -Match 'valueFrom|secretKeyRef'
            # Without a secret macro: no volume.
            $r2 = Get-Rendered ($RmOn + $RmApi + @('proxy.register.enabled=true', 'kubernetesMonitoring.enabled=true', 'proxy.register.hideDiscoveredNodes=true'))
            $r2.ExitCode | Should -Be 0 -Because $r2.Text
            @($r2.Docs | Where-Object { $_.kind -eq 'Job' } | ForEach-Object { $_.spec.template.spec.volumes.name }) | Should -Not -Contain 'register-macros'
        }

        It 'takes whole numbers from --set (int64) as they are' {
            $r = Invoke-Helm ($RmOn + $RmApi + @('proxy.register.enabled=true', 'kubernetesMonitoring.enabled=true',
                'proxy.register.macros.{$A}=12345', 'proxy.register.macros.{$B}=-9007199254740993', 'proxy.register.macros.{$C}=1.10'))
            $r.ExitCode | Should -Be 0 -Because $r.Text
            $t = "`t"
            (Get-ContainerSpec (Get-Manifest $r.Docs 'Job' 't-zabbix-proxy-register') 'register').Env['ZBX_MACROS'] -split "`n" | Should -Be @(
                ('text' + $t + '"{$A}"' + $t + '"12345"' + $t)
                ('text' + $t + '"{$B}"' + $t + '"-9007199254740993"' + $t)
                ('text' + $t + '"{$C}"' + $t + '"1.10"' + $t))
        }

        It 'writes the whole numbers of a values file as plain integers (1.0, 1e3, -0, 0x1F, 0123)' {
            $f = Join-Path $TestDrive 'register-macros-numbers.yaml'
            Set-Content -Path $f -Value "proxy:`n  register:`n    macros:`n      `"{`$A}`": 1.0`n      `"{`$B}`": 1e3`n      `"{`$C}`": -0`n      `"{`$D}`": 0x1F`n      `"{`$E}`": 0123`n      `"{`$F}`": 9007199254740991"
            $r = Invoke-Helm ($RmOn + $RmApi + @('proxy.register.enabled=true', 'kubernetesMonitoring.enabled=true')) 't' @('-f', $f)
            $r.ExitCode | Should -Be 0 -Because $r.Text
            $l = (Get-ContainerSpec (Get-Manifest $r.Docs 'Job' 't-zabbix-proxy-register') 'register').Env['ZBX_MACROS'] -split "`n"
            @($l | ForEach-Object { ($_ -split "`t")[2] }) | Should -Be @('"1"', '"1000"', '"0"', '"31"', '"83"', '"9007199254740991"')
        }

        It 'accepts {$HTTP.TLS.VERIFY:Kubernetes Cluster } (its unquoted trailing space counts: another macro than the Job''s own)' {
            $f = Join-Path $TestDrive 'register-macros-tls-space.yaml'
            Set-Content -Path $f -Value "proxy:`n  register:`n    macros:`n      `"{`$HTTP.TLS.VERIFY:Kubernetes Cluster }`": peer"
            $r = Invoke-Helm ($RmOn + $RmApi + @('proxy.register.enabled=true', 'kubernetesMonitoring.enabled=true')) 't' @('-f', $f)
            $r.ExitCode | Should -Be 0 -Because $r.Text
            $l = (Get-ContainerSpec (Get-Manifest $r.Docs 'Job' 't-zabbix-proxy-register') 'register').Env['ZBX_MACROS'] -split "`n"
            @($l | ForEach-Object { ($_ -split "`t")[1] }) | Should -Be @('"{$HTTP.TLS.VERIFY:Kubernetes Cluster }"')
        }

        It 'takes descriptions of up to 2048 characters, and macros of up to 100000 bytes together' {
            # 2048 characters of two bytes each (characters are counted), the same in a description.
            $f = Join-Path $TestDrive 'register-macros-desc.yaml'
            Set-Content -Path $f -Value ("proxy:`n  register:`n    macros:`n      `"{`$A}`": { value: x, description: `"" + ([string][char]0xE9 * 2048) + '" }')
            $r = Invoke-Helm ($RmOn + $RmApi + @('proxy.register.enabled=true', 'kubernetesMonitoring.enabled=true')) 't' @('-f', $f)
            $r.ExitCode | Should -Be 0 -Because $r.Text
            $zm = (Get-ContainerSpec (Get-Manifest $r.Docs 'Job' 't-zabbix-proxy-register') 'register').Env['ZBX_MACROS']
            ($zm -split "`t")[3] | Should -Be ('"' + ([string][char]0xE9 * 2048) + '"')
            # 24 macros with a value and a description of 2048 characters each: 98783 bytes (25 would be 102899).
            $lines = 1..24 | ForEach-Object { '"{$M' + $_.ToString('00') + '}": { value: "' + ('v' * 2048) + '", description: "' + ('d' * 2048) + '" }' }
            Set-Content -Path $f -Value ("proxy:`n  register:`n    macros:`n      " + ($lines -join "`n      "))
            $r = Invoke-Helm ($RmOn + $RmApi + @('proxy.register.enabled=true', 'kubernetesMonitoring.enabled=true', 'proxy.register.hideDiscoveredNodes=false')) 't' @('-f', $f)
            $r.ExitCode | Should -Be 0 -Because $r.Text
            $zm = (Get-ContainerSpec (Get-Manifest $r.Docs 'Job' 't-zabbix-proxy-register') 'register').Env['ZBX_MACROS']
            [Text.Encoding]::UTF8.GetByteCount($zm) | Should -Be 98783
            @($zm -split "`n").Count | Should -Be 24
        }

        It 'quotes the Secret name of a secret macro (secretName 123)' {
            $f = Join-Path $TestDrive 'register-macros-num-secret.yaml'
            Set-Content -Path $f -Value @'
proxy:
  register:
    macros:
      "{$A.SECRET}": { type: secret, secretName: 123, key: password }
'@
            $r = Invoke-Helm ($RmOn + $RmApi + @('proxy.register.enabled=true', 'kubernetesMonitoring.enabled=true')) 't' @('-f', $f)
            $r.ExitCode | Should -Be 0 -Because $r.Text
            $r.Text | Should -Match '(?m)^ +name: "123"$'
            $v = (Get-Manifest $r.Docs 'Job' 't-zabbix-proxy-register').spec.template.spec.volumes | Where-Object { $_.name -eq 'register-macros' }
            $v.projected.sources[0].secret.name | Should -BeOfType [string]
            $v.projected.sources[0].secret.name | Should -Be '123'
        }

        It 'refuses proxy.register.macros where the register Job doesn''t run: <Why>' -ForEach @(
            @{ Why = 'full mode'; Yaml = '"{$A}": x'; Fail = $true }
            @{ Why = 'full mode, a secret entry'; Yaml = '"{$A}": { type: secret, secretName: s, key: k }'; Fail = $true }
            @{ Why = 'full mode, not a map'; Raw = "proxy:`n  register:`n    macros: [x]"; Fail = $true }
            @{ Why = 'remote mode without proxy.register'; Remote = $true; Yaml = '"{$A}": x'; Fail = $true }
            @{ Why = 'full mode, only null entries, is fine'; Yaml = '"{$A}": null' }
            @{ Why = 'full mode, empty, is fine'; Raw = "proxy:`n  register:`n    macros: {}" }
            @{ Why = 'full mode, null, is fine'; Raw = "proxy:`n  register:`n    macros: null" }
            @{ Why = 'remote mode without proxy.register, only null entries, is fine'; Remote = $true; Yaml = '"{$A}": null' }
        ) {
            $f = Join-Path $TestDrive 'register-macros-off.yaml'
            Set-Content -Path $f -Value $(if ($Raw) { $Raw } else { "proxy:`n  register:`n    macros:`n      $Yaml" })
            $r = Invoke-Helm $(if ($Remote) { $RmOn } else { @() }) 't' @('-f', $f)
            if ($Fail) {
                $r.ExitCode | Should -Not -Be 0
                $r.Text | Should -Match 'proxy\.register\.macros is set, but only the register Job sets those macros, on the cluster''s host k8s-<clusterName>, and it runs only with proxy\.enabled and proxy\.register\.enabled \(remote mode\).+In full mode \(or without proxy\.register\) the chart doesn''t manage the cluster''s host: set the macros on it yourself.+README, Kubernetes monitoring'
            } else {
                $r.ExitCode | Should -Be 0 -Because $r.Text
                $r.Text | Should -Not -Match 'ZBX_MACROS'
            }
        }

        It 'sets {$KUBE.LLD.FILTER.NODE.NOT_MATCHES} = .* with hideDiscoveredNodes (<Why>)' -ForEach @(
            @{ Why = 'auto, node agents to the proxy'; Set = @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/24}', 'nodeAgent.psk.existingSecret=central-autoreg-psk'); On = $true }
            @{ Why = 'auto, no node agents'; Set = @(); On = $false }
            @{ Why = 'false, node agents to the proxy'; Set = @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/24}', 'nodeAgent.psk.existingSecret=central-autoreg-psk', 'proxy.register.hideDiscoveredNodes=false'); On = $false }
            @{ Why = 'true, no node agents'; Set = @('proxy.register.hideDiscoveredNodes=true'); On = $true }
            @{ Why = 'unset (--reuse-values from 0.2.x), node agents to the proxy'; Set = @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/24}', 'nodeAgent.psk.existingSecret=central-autoreg-psk', 'proxy.register.hideDiscoveredNodes=null'); On = $true }
        ) {
            $r = Get-Rendered ($RmOn + $RmApi + @('proxy.register.enabled=true', 'kubernetesMonitoring.enabled=true') + $Set)
            $r.ExitCode | Should -Be 0 -Because $r.Text
            $env = (Get-ContainerSpec (Get-Manifest $r.Docs 'Job' 't-zabbix-proxy-register') 'register').Env
            if ($On) {
                $l = $env['ZBX_MACROS'] -split "`t"
                $l[0] | Should -Be 'default'
                $l[1] | Should -Be '"{$KUBE.LLD.FILTER.NODE.NOT_MATCHES}"'
                $l[2] | Should -Be '".*"'
                $l[3] | Should -Match '^"Set by the zabbix Helm chart''s proxy register Job \(proxy\.register\.hideDiscoveredNodes\)'
            } else {
                $env.Contains('ZBX_MACROS') | Should -BeFalse
            }
        }

        It 'lets an entry in proxy.register.macros win over hideDiscoveredNodes' {
            $f = Join-Path $TestDrive 'register-macros-node.yaml'
            Set-Content -Path $f -Value @'
proxy:
  register:
    macros:
      "{$KUBE.LLD.FILTER.NODE.NOT_MATCHES}": "^n1$"
'@
            $r = Invoke-Helm ($RmOn + $RmApi + @('proxy.register.enabled=true', 'kubernetesMonitoring.enabled=true', 'proxy.register.hideDiscoveredNodes=true')) 't' @('-f', $f)
            $r.ExitCode | Should -Be 0 -Because $r.Text
            (Get-ContainerSpec (Get-Manifest $r.Docs 'Job' 't-zabbix-proxy-register') 'register').Env['ZBX_MACROS'] |
                Should -Be ("text`t" + '"{$KUBE.LLD.FILTER.NODE.NOT_MATCHES}"' + "`t" + '"^n1$"' + "`t")
        }

        It 'takes a null entry in proxy.register.macros as no entry (a later -f can drop one), and accepts every context spelling Zabbix does' {
            $f = Join-Path $TestDrive 'register-macros-null.yaml'
            Set-Content -Path $f -Value @'
proxy:
  register:
    macros:
      "{$A.DROPPED}": null
      "{$KUBE.LLD.FILTER.NODE.NOT_MATCHES}": null
      "{$B:\"x\\\"y\"}": q
      "{$C:abc}": q
      "{$D: \"q\" }": q
      "{$E:regex:\"^a\"}": q
      "{$F:regex:^b}": q
      "{$G:a\"b}": q
      "{$H:\"a\\b\"}": q
'@
            $r = Invoke-Helm ($RmOn + $RmApi + @('proxy.register.enabled=true', 'kubernetesMonitoring.enabled=true', 'proxy.register.hideDiscoveredNodes=true')) 't' @('-f', $f)
            $r.ExitCode | Should -Be 0 -Because $r.Text
            $l = (Get-ContainerSpec (Get-Manifest $r.Docs 'Job' 't-zabbix-proxy-register') 'register').Env['ZBX_MACROS'] -split "`n"
            @($l | ForEach-Object { ($_ -split "`t")[1] }) | Should -Be @(
                '"{$B:\"x\\\"y\"}"', '"{$C:abc}"', '"{$D: \"q\" }"', '"{$E:regex:\"^a\"}"', '"{$F:regex:^b}"', '"{$G:a\"b}"', '"{$H:\"a\\b\"}"',
                '"{$KUBE.LLD.FILTER.NODE.NOT_MATCHES}"')
            # The null entry for the node filter is no entry: hideDiscoveredNodes sets it.
            ($l[-1] -split "`t")[0] | Should -Be 'default'
            # Only null entries: as without any.
            Set-Content -Path $f -Value "proxy:`n  register:`n    macros:`n      `"{`$A}`": null"
            $r = Invoke-Helm ($RmOn + $RmApi + @('proxy.register.enabled=true', 'kubernetesMonitoring.enabled=false')) 't' @('-f', $f)
            $r.ExitCode | Should -Be 0 -Because $r.Text
            # 2048 characters of two bytes each: within the limit (it counts characters).
            Set-Content -Path $f -Value ("proxy:`n  register:`n    macros:`n      `"{`$A}`": `"" + ([string][char]0xE9 * 2048) + '"')
            $r = Invoke-Helm ($RmOn + $RmApi + @('proxy.register.enabled=true', 'kubernetesMonitoring.enabled=true')) 't' @('-f', $f)
            $r.ExitCode | Should -Be 0 -Because $r.Text
        }

        It 'checks hideDiscoveredNodes wherever it is set: <Why>' -ForEach @(
            @{ Why = 'true in full mode fails'; Set = @('proxy.register.hideDiscoveredNodes=true'); Fail = 'proxy\.register\.hideDiscoveredNodes is true, but the register Job only manages the cluster''s host .+In full mode \(or without proxy\.register\) the chart doesn''t manage the cluster''s host: set \{\$KUBE\.LLD\.FILTER\.NODE\.NOT_MATCHES\} = \.\* on it yourself \(README, Kubernetes monitoring' }
            @{ Why = 'true in full mode with kubernetesMonitoring fails'; Set = @('kubernetesMonitoring.enabled=true', 'proxy.register.hideDiscoveredNodes=true'); Fail = 'hideDiscoveredNodes is true, but' }
            @{ Why = 'maybe in full mode fails'; Set = @('proxy.register.hideDiscoveredNodes=maybe'); Fail = 'proxy\.register\.hideDiscoveredNodes must be auto, true or false .+got string "maybe"' }
            @{ Why = 'true in remote mode without proxy.register fails'; Remote = $true; Set = @('kubernetesMonitoring.enabled=true', 'proxy.register.hideDiscoveredNodes=true'); Fail = 'hideDiscoveredNodes is true, but' }
            @{ Why = 'maybe in remote mode without proxy.register fails'; Remote = $true; Set = @('proxy.register.hideDiscoveredNodes=maybe'); Fail = 'must be auto, true or false' }
            @{ Why = 'auto in full mode is fine'; Set = @('proxy.register.hideDiscoveredNodes=auto') }
            @{ Why = 'false in full mode is fine'; Set = @('proxy.register.hideDiscoveredNodes=false') }
            @{ Why = 'null in full mode is fine'; Set = @('proxy.register.hideDiscoveredNodes=null') }
            @{ Why = 'false in remote mode without proxy.register is fine'; Remote = $true; Set = @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/24}', 'nodeAgent.psk.existingSecret=central-autoreg-psk', 'proxy.register.hideDiscoveredNodes=false') }
            @{ Why = 'auto in remote mode without proxy.register is fine'; Remote = $true; Set = @('kubernetesMonitoring.enabled=true', 'proxy.register.hideDiscoveredNodes=auto') }
        ) {
            $r = Invoke-Helm ($(if ($Remote) { $RmOn } else { @() }) + $Set)
            if ($Fail) {
                $r.ExitCode | Should -Not -Be 0
                $r.Text | Should -Match $Fail
            } else {
                $r.ExitCode | Should -Be 0 -Because $r.Text
                $r.Text | Should -Not -Match 'ZBX_MACROS'
            }
        }

        It 'refuses proxy.register.macros and hideDiscoveredNodes values the Job can''t set (<Why>)' -ForEach @(
            @{ Yaml = '"{$lower.case}": x'; Why = 'proxy\.register\.macros "\{\$lower\.case\}" is not a Zabbix user macro name: \{\$NAME\} or \{\$NAME:"context"\}' }
            @{ Yaml = '"{$A B}": x'; Why = 'is not a Zabbix user macro name' }
            @{ Yaml = '"$A": x'; Why = 'is not a Zabbix user macro name' }
            @{ Yaml = '"{$A:}": x'; Why = 'proxy\.register\.macros "\{\$A:\}" is not a Zabbix user macro name' }
            @{ Yaml = '"{$A: }": x'; Why = 'is not a Zabbix user macro name' }
            @{ Yaml = '"{$B:\"x\"y}": x'; Why = 'is not a Zabbix user macro name' }
            @{ Yaml = '"{$B:\"x}": x'; Why = 'is not a Zabbix user macro name' }
            @{ Yaml = '"{$B:\"x\\\\\"}": x'; Why = 'is not a Zabbix user macro name' }
            @{ Yaml = '"{$B:a}b}": x'; Why = 'is not a Zabbix user macro name' }
            @{ Yaml = '"{$B:regex:\"x\" y}": x'; Why = 'is not a Zabbix user macro name' }
            @{ Yaml = '"{$KUBE.API.TOKEN}": x'; Why = 'proxy\.register\.macros "\{\$KUBE\.API\.TOKEN\}": the register Job sets \{\$KUBE\.API\.URL\}, \{\$KUBE\.API\.TOKEN\} and \{\$HTTP\.TLS\.VERIFY:"Kubernetes Cluster"\} on the cluster''s host itself' }
            @{ Yaml = '"{$KUBE.API.URL}": x'; Why = 'the register Job sets \{\$KUBE\.API\.URL\}' }
            @{ Yaml = '"{$HTTP.TLS.VERIFY:\"Kubernetes Cluster\"}": peer'; Why = 'the register Job sets \{\$KUBE\.API\.URL\}' }
            @{ Yaml = '"{$HTTP.TLS.VERIFY:Kubernetes Cluster}": peer'; Why = 'the register Job sets \{\$KUBE\.API\.URL\}' }
            @{ Yaml = '"{$K8S.REGISTER.MACROS}": x'; Why = 'that is the register Job''s record of the macros it set' }
            @{ Yaml = '"{$HTTP.TLS.VERIFY: \"Kubernetes Cluster\" }": peer'; Why = 'the register Job sets \{\$KUBE\.API\.URL\}' }
            @{ Yaml = '"{$HTTP.TLS.VERIFY:  \"Kubernetes Cluster\"}": peer'; Why = 'proxy\.register\.macros "\{\$HTTP\.TLS\.VERIFY:  \\"Kubernetes Cluster\\"\}": the register Job sets' }
            @{ Yaml = '"{$X:a}": 1' + "`n      " + '"{$X:\"a\"}": 2'; Why = 'proxy\.register\.macros "\{\$X:a\}" and "\{\$X:\\"a\\"\}" are the same macro to Zabbix' }
            @{ Yaml = '"{$X: \"a\" }": 1' + "`n      " + '"{$X:\"a\"}": 2'; Why = 'are the same macro to Zabbix' }
            @{ Yaml = '"{$X:regex:^a}": 1' + "`n      " + '"{$X: regex: \"^a\" }": 2'; Why = 'are the same macro to Zabbix' }
            @{ Yaml = '"{$X:a\"b}": 1' + "`n      " + '"{$X:\"a\\\"b\"}": 2'; Why = 'are the same macro to Zabbix' }
            @{ Yaml = '"{$A}": 1.10'; Why = 'proxy\.register\.macros "\{\$A\}": quote the value \("1\.10", not 1\.10\): YAML reads it as a number, and unquoted only whole numbers below 2\^53 are taken, written as plain integers \(1\.0, 1e3, 0x1F and 0123 become 1, 1000, 31 and 83\); a fraction or a bigger number is refused\. Quote anything whose spelling matters' }
            @{ Yaml = '"{$A}": { value: 1.5 }'; Why = 'quote the value' }
            @{ Yaml = '"{$A}": 1e21'; Why = 'quote the value' }
            @{ Yaml = '"{$A}": 1e-7'; Why = 'quote the value' }
            @{ Yaml = '"{$A}": 12345678901234567890'; Why = 'quote the value' }
            @{ Yaml = '"{$A}": 9007199254740993'; Why = 'quote the value' }
            @{ Yaml = '"{$A}": true'; Why = 'proxy\.register\.macros "\{\$A\}": the value must be a string \(quote it: "true"\), a number, or a map \{ value, type, description \}.+got bool' }
            @{ Yaml = '"{$A}": [x]'; Why = 'the value must be a string .+got slice' }
            @{ Yaml = '"{$A}": { value: [x] }'; Why = 'the value must be a string .+got slice' }
            @{ Yaml = '"{$A}": { type: secret, value: x, secretName: s, key: k }'; Why = 'type secret takes its value from a Secret \(secretName and key\), never inline: remove value' }
            @{ Yaml = '"{$A}": { type: secret, key: k }'; Why = 'type secret needs secretName, the name of a Secret in the release namespace' }
            @{ Yaml = '"{$A}": { type: secret, secretName: Bad_Name, key: k }'; Why = 'type secret needs secretName' }
            @{ Yaml = '"{$A}": { type: secret, secretName: s }'; Why = 'type secret needs key, the Secret''s key that holds the value' }
            @{ Yaml = '"{$A}": { value: x, secretName: s, key: k }'; Why = 'secretName and key are for type secret \(set type: secret\), not text' }
            @{ Yaml = '"{$A}": { type: vault, value: x }'; Why = 'type must be text or secret, got "vault"' }
            @{ Yaml = '"{$A}": { value: x, other: y }'; Why = 'unknown key "other"' }
            @{ Yaml = '"{$A}": { description: d }'; Why = 'type text needs a value' }
            @{ Yaml = '"{$A}": { value: x, description: 5 }'; Why = 'description must be a string' }
            @{ Yaml = ('"{$A}": { value: x, description: "' + ('d' * 2049) + '" }'); Why = 'proxy\.register\.macros "\{\$A\}": the description is 2049 characters long: at most 2048 here' }
            @{ Yaml = ('"{$A}": { value: x, description: "' + ([string][char]0xE9 * 2049) + '" }'); Why = 'the description is 2049 characters long: at most 2048 here' }
            @{ Yaml = ((1..25 | ForEach-Object { '"{$M' + $_.ToString('00') + '}": { value: "' + ('v' * 2048) + '", description: "' + ('d' * 2048) + '" }' }) -join "`n      "); Set = @('proxy.register.hideDiscoveredNodes=false'); Why = 'proxy\.register\.macros: together the macros come to 102899 bytes for the register Job \(names, values and descriptions, JSON-encoded\): at most 100000, as the Job gets them in one environment variable and Linux allows at most 128 KiB in one' }
            @{ Yaml = ('"{$A}": "' + ('x' * 2049) + '"'); Why = 'the value is 2049 characters long: Zabbix allows at most 2048' }
            @{ Yaml = ('"{$A}": "' + ([string][char]0xE9 * 2049) + '"'); Why = 'the value is 2049 characters long: Zabbix allows at most 2048' }
            @{ Yaml = ((1..31 | ForEach-Object { "`"{`$M$_}`": x" }) -join "`n      "); Why = 'proxy\.register\.macros has 31 macros: at most 30' }
            @{ Yaml = '"{$A}": x'; Set = @('kubernetesMonitoring.enabled=false'); Why = 'proxy\.register\.macros: the register Job sets them on the cluster''s host k8s-<clusterName>, which it only manages with kubernetesMonitoring\.enabled' }
            @{ Raw = "proxy:`n  register:`n    macros: [x]"; Why = 'proxy\.register\.macros must be a map of macro name -> value' }
            @{ Raw = "proxy:`n  register:`n    hideDiscoveredNodes: `"true`""; Why = 'proxy\.register\.hideDiscoveredNodes must be auto, true or false \(true and false as booleans, not strings\), got string "true"' }
            @{ Raw = "proxy:`n  register:`n    hideDiscoveredNodes: yes-please"; Why = 'hideDiscoveredNodes must be auto, true or false .+got string "yes-please"' }
            @{ Raw = "proxy:`n  register:`n    hideDiscoveredNodes: 1"; Why = 'hideDiscoveredNodes must be auto, true or false .+got float64 1' }
            @{ Raw = "proxy:`n  register:`n    hideDiscoveredNodes: true"; Set = @('kubernetesMonitoring.enabled=false'); Why = 'proxy\.register\.hideDiscoveredNodes is true, but the register Job only manages the cluster''s host k8s-<clusterName> with proxy\.enabled, proxy\.register\.enabled and kubernetesMonitoring\.enabled' }
        ) {
            $f = Join-Path $TestDrive 'register-macros-bad.yaml'
            $text = if ($Raw) { $Raw } else { "proxy:`n  register:`n    macros:`n      $Yaml" }
            Set-Content -Path $f -Value $text
            $r = Invoke-Helm ($RmOn + $RmApi + @('proxy.register.enabled=true', 'kubernetesMonitoring.enabled=true') + @($Set | Where-Object { $_ })) 't' @('-f', $f)
            $r.ExitCode | Should -Not -Be 0
            $r.Text | Should -Match $Why
        }
    }

    Context 'Zabbix templates (kubernetesMonitoring.templates, templates)' {
        BeforeAll {
            $script:TOn = @('kubernetesMonitoring.enabled=true', 'kubernetesMonitoring.templates.enabled=true')
            $script:TR = Get-Rendered ($TOn + @('templates.link.k8s-a={Kubernetes Cluster by HTTP (extended)}'))
            $script:TJob = Get-Manifest $TR.Docs 'Job' 't-zabbix-template-import'
            $script:TRemote = @('server.enabled=false', 'web.enabled=false', 'database.mode=none', 'clusterName=c1',
                'proxy.enabled=true', 'proxy.serverAddress=zabbix.example.net', 'proxy.hostname=c1-proxy')
            $script:TApi = @('nodeAgent.autoregistration.apiUrl=https://zabbix.example.net/api_jsonrpc.php', 'nodeAgent.autoregistration.apiTokenSecret.name=central-token')
            $script:TFolder = @('templates.folder.enabled=true', 'templates.folder.volume.configMap.name=my-templates')
            function Get-Env($C, [string]$Name) { $C.Env[$Name] }
            function Get-Kinds($R) { @($R.Docs | Where-Object { $_ -is [System.Collections.IDictionary] -and $_.kind } | ForEach-Object { "$($_.kind) $($_.metadata.name)" } | Sort-Object) }
        }

        It 'renders nothing for templates by default, and list nodes only with kubernetesMonitoring' {
            $Default.Text | Should -Not -Match 'template-import|template-sync|zabbix-templates'
            $cr = Get-Manifest (Get-Rendered @('kubernetesMonitoring.enabled=true')).Docs 'ClusterRole' 'default-t-zabbix-kubernetes'
            $nodes = @($cr.rules | Where-Object { $_.resources -contains 'nodes' })
            $nodes.Count | Should -Be 1
            @($nodes[0].verbs) -join ',' | Should -Be 'list'
        }

        It 'renders the import Job as a hook before the other Jobs, with its ConfigMaps' {
            $TR.ExitCode | Should -Be 0 -Because $TR.Text
            $TJob.metadata.annotations['helm.sh/hook'] | Should -Be 'post-install,post-upgrade'
            $TJob.metadata.annotations['helm.sh/hook-weight'] | Should -Be '-2'
            $TJob.metadata.annotations['helm.sh/hook-delete-policy'] | Should -Be 'before-hook-creation,hook-succeeded'
            $TJob.metadata.annotations['checksum/templates'] | Should -Match '^[0-9a-f]{64}$'
            $TJob.spec.backoffLimit | Should -Be '2'
            $TJob.spec.activeDeadlineSeconds | Should -Be '900'
            $c = Get-ContainerSpec $TJob 'import'
            $c.image | Should -Match 'curlimages/curl:[^@]+@sha256:'
            Get-Env $c 'ZBX_API_URL' | Should -Be 'http://t-zabbix-web.default.svc:80/api_jsonrpc.php'
            Get-Env $c 'ZBX_BUILTIN_FILES' | Should -Be "kubernetes_pvc_usage.yaml`nkubernetes_cluster_extended.yaml"
            Get-Env $c 'ZBX_LINKS' | Should -Be "`"k8s-a`"`t`"Kubernetes Cluster by HTTP (extended)`""
            # The chart's files, unchanged.
            $b = (Get-Manifest $TR.Docs 'ConfigMap' 't-zabbix-template-builtin').data
            $b['kubernetes_pvc_usage.yaml'] | Should -BeExactly ([IO.File]::ReadAllText("$Chart/files/zabbix-templates/kubernetes_pvc_usage.yaml"))
            $b['kubernetes_cluster_extended.yaml'] | Should -BeExactly ([IO.File]::ReadAllText("$Chart/files/zabbix-templates/kubernetes_cluster_extended.yaml"))
            $s = (Get-Manifest $TR.Docs 'ConfigMap' 't-zabbix-template-import').data
            $s['zabbix-api.sh'] | Should -BeExactly ([IO.File]::ReadAllText("$Chart/files/zabbix-api.sh"))
            # The pods' checksum/scripts doesn't see any of it.
            (Get-Manifest $TR.Docs 'ConfigMap' 't-zabbix-scripts').data.Keys | Should -Not -Contain 'zabbix-api.sh'
        }

        It 'runs the Job under the restricted policy' {
            $spec = $TJob.spec.template.spec
            $spec.securityContext.runAsNonRoot | Should -Be 'true'
            $spec.securityContext.seccompProfile.type | Should -Be 'RuntimeDefault'
            $spec.automountServiceAccountToken | Should -Be 'false'
            $c = Get-ContainerSpec $TJob 'import'
            $c.Container.securityContext.allowPrivilegeEscalation | Should -Be 'false'
            $c.Container.securityContext.readOnlyRootFilesystem | Should -Be 'true'
            @($c.Container.securityContext.capabilities.drop) | Should -Be 'ALL'
        }

        It 'changes checksum/templates with what it imports or links' {
            $other = Get-Manifest (Get-Rendered ($TOn + @('templates.link.k8s-b={Kubernetes Cluster by HTTP (extended)}'))).Docs 'Job' 't-zabbix-template-import'
            $other.metadata.annotations['checksum/templates'] | Should -Not -Be $TJob.metadata.annotations['checksum/templates']
            $same = Get-Manifest (Get-Rendered ($TOn + @('templates.link.k8s-a={Kubernetes Cluster by HTTP (extended)}'))).Docs 'Job' 't-zabbix-template-import'
            $same.metadata.annotations['checksum/templates'] | Should -Be $TJob.metadata.annotations['checksum/templates']
        }

        It 'puts each user template in its own ConfigMap, under import/' {
            $f = Join-Path $TestDrive 'x.xml'; [IO.File]::WriteAllText($f, '<zabbix_export/>')
            $r = Invoke-Helm @('templates.import.a\.yaml=x: 1') 't' @('--set-file', "templates.import.x\.xml=$f")
            $r.ExitCode | Should -Be 0 -Because $r.Text
            (Get-Manifest $r.Docs 'ConfigMap' 't-zabbix-template-import-0').data['a.yaml'] | Should -Be "x: 1`n"
            (Get-Manifest $r.Docs 'ConfigMap' 't-zabbix-template-import-1').data['x.xml'] | Should -Be "<zabbix_export/>`n"
            $j = Get-Manifest $r.Docs 'Job' 't-zabbix-template-import'
            $paths = @($j.spec.template.spec.volumes | Where-Object name -eq 'templates').projected.sources.configMap.items.path
            @($paths) -join ',' | Should -Be 'import/a.yaml,import/x.xml'
            Get-Env (Get-ContainerSpec $j 'import') 'ZBX_USER_FILES' | Should -Be "a.yaml`nx.xml"
            Get-Env (Get-ContainerSpec $j 'import') 'ZBX_BUILTIN_FILES' | Should -BeNullOrEmpty
        }

        It 'uses the central API and the API token in remote mode' {
            $r = Get-Rendered ($TRemote + $TApi + $TOn)
            $r.ExitCode | Should -Be 0 -Because $r.Text
            $j = Get-Manifest $r.Docs 'Job' 't-zabbix-template-import'
            $c = Get-ContainerSpec $j 'import'
            Get-Env $c 'ZBX_API_URL' | Should -Be 'https://zabbix.example.net/api_jsonrpc.php'
            Get-Env $c 'ZBX_API_TOKEN_FILE' | Should -Be '/run/secrets/zabbix-api/token'
            ($j.spec.template.spec.volumes | Where-Object name -eq 'api-token').secret.secretName | Should -Be 'central-token'
            $j.spec.activeDeadlineSeconds | Should -Be '720'
            $np = Get-Manifest $r.Docs 'NetworkPolicy' 't-zabbix-template-import'
            @($np.spec.egress.ports.port) | Should -Contain '443'
        }

        It 'links the wrapper with proxy.register, replacing the vendor template' {
            $r = Get-Rendered ($TRemote + $TApi + $TOn + @('proxy.register.enabled=true'))
            $c = Get-ContainerSpec (Get-Manifest $r.Docs 'Job' 't-zabbix-proxy-register') 'register'
            Get-Env $c 'ZBX_TEMPLATE' | Should -Be '"Kubernetes Cluster by HTTP (extended)"'
            Get-Env $c 'ZBX_TEMPLATE_REPLACES' | Should -Be '"Kubernetes Cluster by HTTP"'
            $off = Get-ContainerSpec (Get-Manifest (Get-Rendered ($TRemote + $TApi + @('kubernetesMonitoring.enabled=true', 'proxy.register.enabled=true'))).Docs 'Job' 't-zabbix-proxy-register') 'register'
            Get-Env $off 'ZBX_TEMPLATE' | Should -Be '"Kubernetes Cluster by HTTP"'
            Get-Env $off 'ZBX_TEMPLATE_REPLACES' | Should -BeNullOrEmpty
            $bad = Get-Rendered ($TRemote + $TApi + $TOn + @('proxy.register.enabled=true', 'proxy.register.template=Other'))
            $bad.ExitCode | Should -Not -Be 0
            $bad.Text | Should -Match 'proxy\.register\.template is "Other", but with kubernetesMonitoring\.templates\.enabled'
        }

        It 'refuses the wrapper in templates.link of the cluster host with the built-ins off (the register Job links the vendor template)' {
            foreach ($w in 'Kubernetes Cluster by HTTP (extended)', 'Kubernetes Cluster by HTTP extended') {
                $r = Get-Rendered ($TRemote + $TApi + @('kubernetesMonitoring.enabled=true', 'proxy.register.enabled=true', "templates.link.k8s-c1={ICMP Ping,$w}"))
                $r.ExitCode | Should -Not -Be 0
                $r.Text | Should -Match 'templates\.link\.k8s-c1 links the chart''s "Kubernetes Cluster by HTTP \(extended\)" to the cluster''s host, but kubernetesMonitoring\.templates\.enabled is false: .*"would be linked twice".* Set kubernetesMonitoring\.templates\.enabled: true instead'
            }
            # With the built-ins on, or for another host: rendered.
            (Get-Rendered ($TRemote + $TApi + $TOn + @('proxy.register.enabled=true', 'templates.link.k8s-c1={Kubernetes Cluster by HTTP (extended)}'))).ExitCode | Should -Be 0
            (Get-Rendered ($TRemote + $TApi + @('kubernetesMonitoring.enabled=true', 'proxy.register.enabled=true', 'templates.link.h={Kubernetes Cluster by HTTP (extended)}'))).ExitCode | Should -Be 0
        }

        It 'keeps templates.job and templates.folder values that merge would take for empty (0, no limits)' {
            $r = Get-Rendered @('templates.link.h={x}', 'templates.job.backoffLimit=0', 'templates.job.timeoutSeconds=0', 'templates.job.resources.limits=null')
            $r.ExitCode | Should -Be 0 -Because $r.Text
            $doc = Get-Doc $r.Text 'Job' 't-zabbix-template-import'
            $doc | Should -Match '(?m)^  backoffLimit: 0$'
            # timeoutSeconds 0: no wait for the API (one try), the Job's limit the 300 s for the calls.
            $doc | Should -Match '(?m)^  activeDeadlineSeconds: 300$'
            $c = Get-ContainerSpec (Get-Manifest $r.Docs 'Job' 't-zabbix-template-import') 'import'
            Get-Env $c 'ZBX_IMPORT_TIMEOUT' | Should -Be '0'
            $c.Container.resources.Contains('limits') | Should -BeFalse
            $c.Container.resources.requests.memory | Should -Be '32Mi'
            $f = Get-Rendered ($TFolder + @('templates.folder.resources.limits=null', 'templates.folder.resources.requests.cpu=1m'))
            $f.ExitCode | Should -Be 0 -Because $f.Text
            $sc = Get-ContainerSpec (Get-Manifest $f.Docs 'Deployment' 't-zabbix-server') 'template-sync'
            $sc.Container.resources.Contains('limits') | Should -BeFalse
            $sc.Container.resources.requests.cpu | Should -Be '1m'
            $sc.Container.resources.requests.memory | Should -Be '16Mi'
            # Defaults: as values.yaml.
            $d = Get-Doc (Get-Rendered @('templates.link.h={x}')).Text 'Job' 't-zabbix-template-import'
            $d | Should -Match '(?m)^  backoffLimit: 2$'
            $d | Should -Match '(?m)^  activeDeadlineSeconds: 900$'
        }

        It 'refuses an apiEgress rule without "to" next to the Kubernetes monitoring peers (it would allow any address)' {
            $base = $TRemote + $TApi + $TFolder + @('kubernetesMonitoring.enabled=true', 'kubernetesMonitoring.stateMetricsPeers[0].ipBlock.cidr=10.0.0.0/24',
                'nodeAgent.autoregistration.apiEgress[0].to[0].ipBlock.cidr=192.0.2.10/32', 'nodeAgent.autoregistration.apiEgress[0].ports[0].port=443')
            (Get-Rendered $base).ExitCode | Should -Be 0
            $r = Get-Rendered ($base + @('nodeAgent.autoregistration.apiEgress[1].ports[0].port=443'))
            $r.ExitCode | Should -Not -Be 0
            $r.Text | Should -Match 'nodeAgent\.autoregistration\.apiEgress\[1\] has no "to": .*allows its ports to any address, which undoes kubernetesMonitoring\.apiServerPeers'
            # Without the peers, a rule without "to" is the user's choice.
            (Get-Rendered ($TRemote + $TApi + $TFolder + @('kubernetesMonitoring.enabled=true', 'nodeAgent.autoregistration.apiEgress[0].ports[0].port=443'))).ExitCode | Should -Be 0
        }

        It 'renders no Job without an API, and the notes say what to import by hand' {
            $r = Get-Rendered ($TRemote + $TOn)
            $r.ExitCode | Should -Be 0 -Because $r.Text
            Get-Kinds $r | Should -Not -Contain 'Job t-zabbix-template-import'
            $a = @('install', 't', $Chart, '--dry-run=client', '--namespace', 'default')
            foreach ($s in $TRemote + $TOn) { $a += @('--set', $s) }
            $out = Join-Output (helm @a 2>&1)
            $LASTEXITCODE | Should -Be 0 -Because $out
            $notes = $out.Substring($out.IndexOf('NOTES:'))
            $notes | Should -Match 'nothing was imported'
            $notes | Should -Match 'kubernetes_pvc_usage\.yaml first, then kubernetes_cluster_extended\.yaml'
        }

        It 'refuses broken values: <Why>' -ForEach @(
            @{ Why = 'built-ins without nodeProxy'; Set = @('kubernetesMonitoring.enabled=true', 'kubernetesMonitoring.templates.enabled=true', 'kubernetesMonitoring.nodeProxy=false'); Err = 'it needs kubernetesMonitoring\.nodeProxy=true' }
            @{ Why = 'a file name with a space'; Set = @('templates.import.a b=x'); Err = 'templates\.import: "a b" is not a usable file name' }
            @{ Why = 'an empty file'; Set = @('templates.import.a=  '); Err = 'templates\.import\.a is empty' }
            @{ Why = 'link to a string'; Set = @('templates.link.h=x'); Err = 'templates\.link\.h must be a list of template names' }
            @{ Why = 'backoffLimit 4'; Set = @('templates.link.h={x}', 'templates.job.backoffLimit=4'); Err = 'templates\.job\.backoffLimit must be a whole number from 0 to 3' }
            @{ Why = 'timeoutSeconds -1'; Set = @('templates.link.h={x}', 'templates.job.timeoutSeconds=-1'); Err = 'templates\.job\.timeoutSeconds must be a whole number of seconds' }
            @{ Why = 'folder without a volume'; Set = @('templates.folder.enabled=true'); Err = 'templates\.folder\.enabled needs templates\.folder\.volume' }
            @{ Why = 'folder volume with a name'; Set = @('templates.folder.enabled=true', 'templates.folder.volume.name=x', 'templates.folder.volume.configMap.name=x'); Err = 'without a name' }
            @{ Why = 'folder on a hostPath volume'; Set = @('templates.folder.enabled=true', 'templates.folder.volume.hostPath.path=/srv/tpl'); Err = 'templates\.folder\.volume: hostPath is not allowed: the pod runs under the "restricted" Pod Security Standard' }
            @{ Why = 'folder on an nfs volume'; Set = @('templates.folder.enabled=true', 'templates.folder.volume.nfs.server=x', 'templates.folder.volume.nfs.path=/x'); Err = 'templates\.folder\.volume: nfs is not allowed' }
            @{ Why = 'folder subPath with ..'; Set = @('templates.folder.enabled=true', 'templates.folder.volume.configMap.name=x', 'templates.folder.subPath=a/../b'); Err = 'templates\.folder\.subPath must be a relative path' }
            @{ Why = 'folder without the frontend'; Set = @('templates.folder.enabled=true', 'templates.folder.volume.configMap.name=x', 'web.enabled=false'); Err = 'web\.enabled=false leaves out' }
            @{ Why = 'folder in remote mode without the central API'; Set = @('server.enabled=false', 'web.enabled=false', 'database.mode=none', 'clusterName=c1', 'proxy.enabled=true', 'proxy.serverAddress=z', 'proxy.hostname=p', 'templates.folder.enabled=true', 'templates.folder.volume.configMap.name=x'); Err = 'templates\.folder\.enabled needs a Zabbix API' }
            @{ Why = 'a string for templates.folder.enabled'; Set = @('templates.folder.enabled=yes'); Err = 'templates\.folder\.enabled must be true or false' }
        ) {
            $r = Get-Rendered $Set
            $r.ExitCode | Should -Not -Be 0
            $r.Text | Should -Match $Err
        }

        It 'adds the template-sync container to the server pod only, with the volume as given' {
            $r = Get-Rendered ($TFolder + @('templates.folder.subPath=zbx/tpl', 'templates.folder.rescanInterval=60'))
            $r.ExitCode | Should -Be 0 -Because $r.Text
            $srv = Get-Manifest $r.Docs 'Deployment' 't-zabbix-server'
            $c = Get-ContainerSpec $srv 'template-sync'
            Get-Env $c 'ZBX_TEMPLATE_DIR' | Should -Be '/var/lib/zabbix-templates/zbx/tpl'
            Get-Env $c 'ZBX_RESCAN_INTERVAL' | Should -Be '60'
            Get-Env $c 'ZBX_API_URL' | Should -Be 'http://t-zabbix-web.default.svc:80/api_jsonrpc.php'
            ($c.Container.volumeMounts | Where-Object name -eq 'template-folder').readOnly | Should -Be 'true'
            ($c.Container.volumeMounts | Where-Object name -eq 'template-folder').subPath | Should -BeNullOrEmpty
            ($srv.spec.template.spec.volumes | Where-Object name -eq 'template-folder').configMap.name | Should -Be 'my-templates'
            $srv.spec.template.metadata.annotations['checksum/template-sync'] | Should -Match '^[0-9a-f]{64}$'
            (Get-PodContainers (Get-Manifest $r.Docs 'Deployment' 't-zabbix-web')).name | Should -Not -Contain 'template-sync'
            (Get-Manifest $r.Docs 'ConfigMap' 't-zabbix-template-sync').data.Keys | Sort-Object | Should -Be @('template-sync.sh', 'zabbix-api.sh')
            # The server, the web pod and their other containers are as without it.
            $plain = Get-Manifest $Default.Docs 'Deployment' 't-zabbix-server'
            (Get-ContainerSpec $srv 'server') | ConvertTo-Json -Depth 20 | Should -Be ((Get-ContainerSpec $plain 'server') | ConvertTo-Json -Depth 20)
            (Get-Manifest $r.Docs 'Deployment' 't-zabbix-web') | ConvertTo-Json -Depth 30 | Should -Be ((Get-Manifest $Default.Docs 'Deployment' 't-zabbix-web') | ConvertTo-Json -Depth 30)
        }

        It 'adds the template-sync container to the proxy pod in remote mode, with the central API' {
            $r = Get-Rendered ($TRemote + $TApi + @('templates.folder.enabled=true', 'templates.folder.volume.persistentVolumeClaim.claimName=tpl'))
            $r.ExitCode | Should -Be 0 -Because $r.Text
            $p = Get-Manifest $r.Docs 'Deployment' 't-zabbix-proxy'
            $c = Get-ContainerSpec $p 'template-sync'
            Get-Env $c 'ZBX_API_URL' | Should -Be 'https://zabbix.example.net/api_jsonrpc.php'
            Get-Env $c 'ZBX_API_TOKEN_FILE' | Should -Be '/run/secrets/zabbix-template-sync/token'
            ($p.spec.template.spec.volumes | Where-Object name -eq 'template-folder').persistentVolumeClaim.claimName | Should -Be 'tpl'
            ($p.spec.template.spec.volumes | Where-Object name -eq 'template-sync-credentials').secret.secretName | Should -Be 'central-token'
            $p.spec.template.metadata.annotations['checksum/template-sync'] | Should -Match '^[0-9a-f]{64}$'
            $np = Get-Manifest $r.Docs 'NetworkPolicy' 't-zabbix-proxy'
            @($np.spec.egress.ports.port) | Should -Contain '443'
        }

        It 'lets the Job and the server''s template-sync reach the frontend (NetworkPolicy)' {
            $r = Get-Rendered ($TOn + $TFolder)
            $web = Get-Manifest $r.Docs 'NetworkPolicy' 't-zabbix-web'
            $from = @($web.spec.ingress | Where-Object { $_.from } | ForEach-Object { $_.from[0].podSelector.matchLabels['app.kubernetes.io/component'] })
            $from | Should -Contain 'template-import'
            $from | Should -Contain 'server'
            $srv = Get-Manifest $r.Docs 'NetworkPolicy' 't-zabbix-server'
            @($srv.spec.egress | Where-Object { $_.to -and $_.to[0].podSelector -and $_.to[0].podSelector.matchLabels['app.kubernetes.io/component'] -eq 'web' }).Count | Should -Be 1
            $job = Get-Manifest $r.Docs 'NetworkPolicy' 't-zabbix-template-import'
            @($job.spec.policyTypes) -join ',' | Should -Be 'Ingress,Egress'
            $job.spec.ingress | Should -BeNullOrEmpty
            $job.spec.egress[0].to[0].podSelector.matchLabels['app.kubernetes.io/component'] | Should -Be 'web'
            $job.spec.egress[0].ports[0].port | Should -Be '8080'
        }

        It 'quotes the templates.import file names, so YAML reads them as strings (true, 1_000)' {
            $r = Invoke-Helm @() 't' @('--set-string', 'templates.import.true=x: 1', '--set-string', 'templates.import.1_000=y: 2')
            $r.ExitCode | Should -Be 0 -Because $r.Text
            # Parsed by a real YAML parser (Helm's fromYaml, as Kubernetes reads manifests): unquoted,
            # true would be a boolean and 1_000 the number 1000.
            $parse = Join-Path $TestDrive 'yaml-parse'
            New-Item -ItemType Directory -Force "$parse/templates" | Out-Null
            [IO.File]::WriteAllText("$parse/Chart.yaml", "apiVersion: v2`nname: yaml-parse`nversion: 0.0.1`n")
            [IO.File]::WriteAllText("$parse/templates/out.yaml", '{{ range $p, $_ := .Files.Glob "in/*.yaml" }}# {{ base $p }} {{ $.Files.Get $p | fromYaml | toJson }}{{ "\n" }}{{ end }}')
            New-Item -ItemType Directory -Force "$parse/in" | Out-Null
            [IO.File]::WriteAllText("$parse/in/cm0.yaml", (Get-Doc $r.Text 'ConfigMap' 't-zabbix-template-import-0'))
            [IO.File]::WriteAllText("$parse/in/cm1.yaml", (Get-Doc $r.Text 'ConfigMap' 't-zabbix-template-import-1'))
            [IO.File]::WriteAllText("$parse/in/job.yaml", (Get-Doc $r.Text 'Job' 't-zabbix-template-import'))
            $out = Join-Output (helm template p $parse 2>&1)
            $LASTEXITCODE | Should -Be 0 -Because $out
            $parsed = @{}
            foreach ($m in [regex]::Matches($out, '(?m)^# (\S+)\.yaml (\{.*\})$')) { $parsed[$m.Groups[1].Value] = $m.Groups[2].Value | ConvertFrom-Json -AsHashtable }
            $parsed.Keys.Count | Should -Be 3
            @($parsed['cm0'].data.Keys) | Should -Be @('1_000')
            $parsed['cm0'].data['1_000'] | Should -Be "y: 2`n"
            @($parsed['cm1'].data.Keys) | Should -Be @('true')
            $items = @(($parsed['job'].spec.template.spec.volumes | Where-Object { $_.name -eq 'templates' }).projected.sources.configMap.items)
            $items.Count | Should -Be 2
            foreach ($i in $items) {
                $i.key | Should -BeOfType [string]
                $i.path | Should -BeOfType [string]
            }
            @($items.key) -join ',' | Should -BeExactly '1_000,true'
            @($items.path) -join ',' | Should -BeExactly 'import/1_000,import/true'
        }

        It 'leaves templates.link of the cluster host to the register Job, which creates it (remote mode)' {
            $set = $TRemote + $TApi + @('kubernetesMonitoring.enabled=true', 'proxy.register.enabled=true', 'templates.link.k8s-c1={ICMP Ping,Other}', 'templates.link.h={x}')
            $r = Get-Rendered $set
            $r.ExitCode | Should -Be 0 -Because $r.Text
            $c = Get-ContainerSpec (Get-Manifest $r.Docs 'Job' 't-zabbix-template-import') 'import'
            # Other hosts: linked (and checked before any import) by the import Job.
            Get-Env $c 'ZBX_LINKS' | Should -BeExactly "`"h`"`t`"x`""
            Get-Env $c 'ZBX_REGISTER_HOST' | Should -BeExactly '"k8s-c1"'
            Get-Env $c 'ZBX_REGISTER_LINKS' | Should -BeExactly "`"ICMP Ping`"`n`"Other`""
            $reg = Get-ContainerSpec (Get-Manifest $r.Docs 'Job' 't-zabbix-proxy-register') 'register'
            Get-Env $reg 'ZBX_EXTRA_TEMPLATES' | Should -BeExactly "`"ICMP Ping`"`n`"Other`""
            # Only the cluster's host: no other host and no ZBX_LINKS.
            $only = Get-Rendered ($TRemote + $TApi + @('kubernetesMonitoring.enabled=true', 'proxy.register.enabled=true', 'templates.link.k8s-c1={ICMP Ping}'))
            $oc = Get-ContainerSpec (Get-Manifest $only.Docs 'Job' 't-zabbix-template-import') 'import'
            $oc.Env.Contains('ZBX_LINKS') | Should -BeFalse
            Get-Env $oc 'ZBX_REGISTER_LINKS' | Should -BeExactly '"ICMP Ping"'
            # Without the register Job (or without kubernetesMonitoring) the host is the user's: the import Job links it.
            foreach ($off in @('proxy.register.enabled=false'), @('kubernetesMonitoring.enabled=false', 'proxy.register.enabled=true')) {
                $o = Get-Rendered ($TRemote + $TApi + @('kubernetesMonitoring.enabled=true', 'templates.link.k8s-c1={ICMP Ping}') + $off)
                $o.ExitCode | Should -Be 0 -Because $o.Text
                $c2 = Get-ContainerSpec (Get-Manifest $o.Docs 'Job' 't-zabbix-template-import') 'import'
                Get-Env $c2 'ZBX_LINKS' | Should -BeExactly "`"k8s-c1`"`t`"ICMP Ping`""
                $c2.Env.Contains('ZBX_REGISTER_LINKS') | Should -BeFalse
            }
            # No templates.link for that host: the register Job gets none.
            $none = Get-Rendered ($TRemote + $TApi + @('kubernetesMonitoring.enabled=true', 'proxy.register.enabled=true', 'templates.link.h={x}'))
            (Get-ContainerSpec (Get-Manifest $none.Docs 'Job' 't-zabbix-proxy-register') 'register').Env.Contains('ZBX_EXTRA_TEMPLATES') | Should -BeFalse
        }

        It 'refuses the proxy''s template-sync with <Peers> but no apiEgress (its API rule would allow any address)' -ForEach @(
            @{ Peers = 'apiServerPeers' }
            @{ Peers = 'stateMetricsPeers' }
            @{ Peers = 'nodeExporterPeers' }
        ) {
            $base = $TRemote + $TApi + $TFolder + @('kubernetesMonitoring.enabled=true', "kubernetesMonitoring.$Peers[0].ipBlock.cidr=10.0.0.0/24")
            $r = Get-Rendered $base
            $r.ExitCode | Should -Not -Be 0
            $r.Text | Should -Match 'templates\.folder\.enabled runs the template-sync container in the proxy pod, .*allows port 443 to any address, which undoes kubernetesMonitoring\.apiServerPeers, stateMetricsPeers and nodeExporterPeers.*Set nodeAgent\.autoregistration\.apiEgress to the central API''s address'
            # With apiEgress: the proxy's egress has that rule, and no other rule to any address on 443.
            $ok = Get-Rendered ($base + @('nodeAgent.autoregistration.apiEgress[0].to[0].ipBlock.cidr=192.0.2.10/32', 'nodeAgent.autoregistration.apiEgress[0].ports[0].port=443'))
            $ok.ExitCode | Should -Be 0 -Because $ok.Text
            $eg = @((Get-Manifest $ok.Docs 'NetworkPolicy' 't-zabbix-proxy').spec.egress)
            @($eg | Where-Object { $_.to -and $_.to[0].ipBlock -and $_.to[0].ipBlock.cidr -eq '192.0.2.10/32' }).Count | Should -Be 1
            @($eg | Where-Object { -not $_.to -and @($_.ports.port) -contains '443' }).Count | Should -Be ($Peers -eq 'apiServerPeers' ? 0 : 1)
            # Without NetworkPolicies, or without the folder, nothing to refuse.
            (Get-Rendered ($base + @('networkPolicy.enabled=false'))).ExitCode | Should -Be 0
            (Get-Rendered ($TRemote + $TApi + @('kubernetesMonitoring.enabled=true', "kubernetesMonitoring.$Peers[0].ipBlock.cidr=10.0.0.0/24"))).ExitCode | Should -Be 0
        }

        It 'reduces the PVC discovery to its LLD macros and discards an unchanged list (preprocessing)' {
            $y = [IO.File]::ReadAllText("$Chart/files/zabbix-templates/kubernetes_pvc_usage.yaml")
            $lld = $y.Substring($y.IndexOf('key: kube.pvc.usage.discovery'))
            $pre = $lld.Substring($lld.LastIndexOf("          preprocessing:`n"))
            $pre | Should -Match "(?s)^          preprocessing:\n            - type: JSONPATH\n.*?- type: JAVASCRIPT\n.*?- type: DISCARD_UNCHANGED_HEARTBEAT\n              parameters:\n                - 1h\n      tags:"
            foreach ($f in 'namespace', 'pvc', 'node', 'usable') { $pre | Should -Match "\b${f}: p\.$f\b|\b${f}: \(typeof p\.$f" }
        }

        It 'renders values from earlier chart versions (helm upgrade --reuse-values): <Why>' -ForEach @(
            @{ Why = 'no templates section'; Yaml = "templates: null`n" }
            @{ Why = 'templates.job and templates.folder null'; Yaml = "templates:`n  job: null`n  folder: null`n" }
            @{ Why = 'no kubernetesMonitoring.templates'; Yaml = "kubernetesMonitoring:`n  templates: null`n" }
        ) {
            $f = Join-Path $TestDrive 'old.yaml'
            [IO.File]::WriteAllText($f, $Yaml)
            $r = Invoke-Helm @() 't' @('-f', $f)
            $r.ExitCode | Should -Be 0 -Because $r.Text
            $r.Text | Should -Not -Match 'template-import|template-sync'
            # With the Job on (only templates.link given: --set can't add under a null), values.yaml's defaults are filled in.
            $link = Join-Path $TestDrive 'link.yaml'
            [IO.File]::WriteAllText($link, "templates:`n  link:`n    h: [x]`n")
            $on = Invoke-Helm @() 't' @('-f', $f, '-f', $link)
            $on.ExitCode | Should -Be 0 -Because $on.Text
            $j = Get-Manifest $on.Docs 'Job' 't-zabbix-template-import'
            $j.spec.backoffLimit | Should -Be '2'
            $j.spec.activeDeadlineSeconds | Should -Be '900'
            (Get-ContainerSpec $j 'import').Container.resources.limits.memory | Should -Be '128Mi'
        }

        It 'gives each built-in template a revision (template tag chart-template-revision)' {
            foreach ($f in 'kubernetes_pvc_usage.yaml', 'kubernetes_cluster_extended.yaml') {
                $y = [IO.File]::ReadAllText("$Chart/files/zabbix-templates/$f")
                # The template's own tags (indented 8), as template-import.sh reads them.
                $y | Should -Match "(?m)^        - tag: chart-template-revision\n          value: '[1-9][0-9]*'$"
                $y | Should -Match "(?m)^      template: '[^']+'$"
                ([regex]::Matches($y, 'chart-template-revision$', 'Multiline')).Count | Should -Be 1
            }
        }

        It 'renders no null keys' {
            Get-NullKeys (Get-Rendered ($TOn + $TFolder + @('templates.link.h={x}'))).Text | Should -BeNullOrEmpty
            # Only links: no template files, so no templates volume (an empty projected volume's sources would be null).
            $links = Get-Rendered @('templates.link.h={x}')
            Get-NullKeys $links.Text | Should -BeNullOrEmpty
            @((Get-Manifest $links.Docs 'Job' 't-zabbix-template-import').spec.template.spec.volumes.name) | Should -Not -Contain 'templates'
            Get-NullKeys (Get-Rendered ($TRemote + $TApi + $TOn + $TFolder + @('proxy.register.enabled=true'))).Text | Should -BeNullOrEmpty
        }
    }

    Context 'on/off values must be booleans' {
        BeforeDiscovery {
            # Every on/off value of the chart, with its default. A string is true for the
            # templates' "if" unless empty, so "false" would turn things on.
            $script:BoolFlags = [ordered]@{
                'server.enabled' = $true; 'server.icmpPing' = $true; 'server.enableGlobalScripts' = $false
                'web.enabled' = $true; 'agent.enabled' = $true; 'admin.setPassword' = $true; 'dbInit.enabled' = $true
                'database.bundled.persistence.enabled' = $true; 'javaGateway.enabled' = $false; 'snmptraps.enabled' = $false
                'ingress.enabled' = $false; 'networkPolicy.enabled' = $true; 'networkPolicy.allowDNS' = $true
                'networkPolicy.serverAllowAllEgress' = $false; 'proxy.enabled' = $false; 'proxy.psk.enabled' = $true
                'proxy.register.enabled' = $false; 'proxy.register.takeOver' = $false; 'proxy.persistence.enabled' = $false
                'kubernetesMonitoring.enabled' = $false; 'kubernetesMonitoring.nodeProxy' = $true
                'nodeAgent.enabled' = $false; 'nodeAgent.psk.enabled' = $true; 'nodeAgent.setup.enabled' = $true
                'nodeAgent.autoregistration.takeOverPsk' = $false; 'nodeAgent.autoregistration.rotatePsk' = $false
                'nodeAgent.autoregistration.allowInsecureHttp' = $false
            }
        }
        BeforeAll {
            function Get-Kinds($R) { @($R.Docs | Where-Object { $_ -is [System.Collections.IDictionary] -and $_.kind } | ForEach-Object { "$($_.kind) $($_.metadata.name)" } | Sort-Object) }
        }

        It 'refuses <Path> as the string "false" or "true", or the number 0 or 1' -ForEach @($BoolFlags.Keys | ForEach-Object { @{ Path = $_ } }) {
            foreach ($v in 'false', 'true') {
                $r = Invoke-Helm @() 't' @('--set-string', "$Path=$v")
                $r.ExitCode | Should -Not -Be 0 -Because "--set-string $Path=$v"
                $r.Text | Should -Match ([regex]::Escape("$Path must be true or false, got string `"$v`""))
            }
            foreach ($v in '0', '1') {
                $r = Invoke-Helm @("$Path=$v")
                $r.ExitCode | Should -Not -Be 0 -Because "--set $Path=$v"
                $r.Text | Should -Match ([regex]::Escape("$Path must be true or false, got int64 $v"))
            }
        }

        It 'refuses a quoted "false" from a values file' {
            $f = Join-Path $TestDrive 'quoted.yaml'
            Set-Content $f "kubernetesMonitoring:`n  nodeProxy: `"false`"`n"
            $r = Invoke-Helm @() 't' @('-f', $f)
            $r.ExitCode | Should -Not -Be 0
            $r.Text | Should -Match 'kubernetesMonitoring\.nodeProxy must be true or false, got string "false"'
        }

        It 'refuses null for a value without a default of its own, and takes null as false for the autoregistration switches' {
            $r = Get-Rendered @('server.icmpPing=null')
            $r.ExitCode | Should -Not -Be 0
            $r.Text | Should -Match 'server\.icmpPing must be true or false, got null'
            (Get-Rendered @('nodeAgent.autoregistration.rotatePsk=null', 'nodeAgent.autoregistration.takeOverPsk=null', 'nodeAgent.autoregistration.allowInsecureHttp=null')).ExitCode | Should -Be 0
        }

        It 'renders with every on/off value set to its default as a real boolean' -ForEach @(@{ Defaults = $BoolFlags }) {
            $set = @($Defaults.Keys | ForEach-Object { "$_=$("$($Defaults[$_])".ToLower())" })
            $r = Get-Rendered $set
            $r.ExitCode | Should -Be 0 -Because $r.Text
            Get-Kinds $r | Should -Be (Get-Kinds $Default)
        }

        It 'turns things off with real booleans: <Why>' -ForEach @(
            @{ Why = 'no Kubernetes RBAC'; Set = @('kubernetesMonitoring.enabled=false') }
            @{ Why = 'no PSK rotation'; Set = @('nodeAgent.enabled=true', 'nodeAgent.nodeCidrs={10.0.0.0/24}', 'nodeAgent.autoregistration.rotatePsk=false', 'nodeAgent.autoregistration.takeOverPsk=false') }
        ) {
            $r = Get-Rendered $Set
            $r.ExitCode | Should -Be 0 -Because $r.Text
            @($r.Docs | Where-Object { $_ -is [System.Collections.IDictionary] -and $_.kind -eq 'ClusterRole' }) | Should -BeNullOrEmpty
            $job = $r.Docs | Where-Object { $_ -is [System.Collections.IDictionary] -and $_.kind -eq 'Job' -and $_.metadata.name -eq 't-zabbix-node-agent-setup' }
            if ($job) {
                $c = (Get-ContainerSpec $job 'setup').Env
                $c.Contains('ZBX_PSK_ROTATE') | Should -BeFalse
                $c.Contains('ZBX_PSK_TAKEOVER') | Should -BeFalse
            }
        }

        It 'checks them in remote mode too (proxy.psk.enabled)' {
            $r = Invoke-Helm @('server.enabled=false', 'web.enabled=false', 'database.mode=none', 'clusterName=c1', 'proxy.enabled=true',
                'proxy.serverAddress=z', 'proxy.hostname=p') 't' @('--set-string', 'proxy.psk.enabled=false')
            $r.ExitCode | Should -Not -Be 0
            $r.Text | Should -Match 'proxy\.psk\.enabled must be true or false, got string "false"'
        }
    }

    Context 'SAML and extra volumes (web.saml, web.extraVolumes)' {
        BeforeAll {
            $script:SamlOn = @('web.saml.enabled=true', 'web.saml.idpCertSecret.name=zbx-idp')
            $script:SamlSp = $SamlOn + @('web.saml.spSecret.name=zbx-sp', 'web.saml.spSecret.keyKey=tls.key', 'web.saml.spSecret.certKey=tls.crt')
            # Renders with values from a file (JSON, which YAML reads too) and these --set values.
            function Get-WithValues([hashtable]$Values, [string[]]$Set = @()) {
                $f = Join-Path $TestDrive "saml-$([guid]::NewGuid().ToString('N')).json"
                [IO.File]::WriteAllText($f, ($Values | ConvertTo-Json -Depth 20))
                Invoke-Helm $Set 't' @('-f', $f)
            }
            function Get-Web($R) { Get-Manifest $R.Docs 'Deployment' 't-zabbix-web' }
            function Get-WebVolume($R, [string]$Name) { (Get-Web $R).spec.template.spec.volumes | Where-Object { $_.name -eq $Name } }
            function Get-SamlSum($R) { (Get-Web $R).spec.template.metadata.annotations['checksum/saml'] }
            $b64 = { param($t) [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($t)) }
            # The release namespace as lookup sees it in a cluster (kube-root-ca.crt), and Secrets.
            $script:SamlCluster = {
                param([string]$Idp = 'IDP', [string]$Sp = 'SPKEY')
                @{ 'v1/ConfigMap/default/kube-root-ca.crt' = @{ data = @{ 'ca.crt' = 'x' } }
                   'v1/Secret/default/zbx-idp' = @{ data = @{ 'idp.crt' = (& $b64 $Idp) } }
                   'v1/Secret/default/zbx-sp' = @{ data = @{ 'tls.key' = (& $b64 $Sp); 'tls.crt' = (& $b64 'SPCERT') } } }
            }.GetNewClosure()
        }

        It 'renders no SAML volume, variable or checksum, and no extra volumes, by default' {
            $Default.Text | Should -Not -Match 'saml|ZBX_SSO_|ZBX_CERT_STORAGE|/etc/zabbix/web/certs'
            $names = @((Get-Web $Default).spec.template.spec.volumes | ForEach-Object { $_.name })
            $names | Should -Be @('zabbix-db', 'tmp-db', 'db-source', 'scripts', 'etc-nginx', 'etc-php', 'etc-zabbix', 'tmp-web', 'php-session', 'ssl-ca-internal', 'tmp-admin-password', 'admin')
        }

        It 'mounts the IdP certificate read-only at /etc/zabbix/web/certs and uses file storage' {
            $r = Get-Rendered $SamlOn
            $r.ExitCode | Should -Be 0 -Because $r.Text
            $web = Get-ContainerSpec (Get-Web $r) 'web'
            $web.Env['ZBX_CERT_STORAGE'] | Should -Be 'file'
            $web.Env['ZBX_SSO_IDP_CERTFILE'] | Should -Be '/etc/zabbix/web/certs/idp.crt'
            foreach ($k in 'ZBX_SSO_SP_KEYFILE', 'ZBX_SSO_SP_CERTFILE', 'ZBX_SSO_SETTINGS') { $web.Env.Contains($k) | Should -BeFalse -Because $k }
            $m = $web.Container.volumeMounts | Where-Object { $_.name -eq 'saml-certs' }
            $m.mountPath | Should -Be '/etc/zabbix/web/certs'
            $m.readOnly | Should -Be 'true'
            # Mounted after (inside) the etc-zabbix emptyDir.
            $paths = @($web.Container.volumeMounts | ForEach-Object { $_.mountPath })
            $paths.IndexOf('/etc/zabbix/web/certs') | Should -BeGreaterThan $paths.IndexOf('/etc/zabbix')
            $v = Get-WebVolume $r 'saml-certs'
            $v.projected.defaultMode | Should -Be '0440'
            @($v.projected.sources).Count | Should -Be 1
            $v.projected.sources[0].secret.name | Should -Be 'zbx-idp'
            $v.projected.sources[0].secret.items[0].key | Should -Be 'idp.crt'
            $v.projected.sources[0].secret.items[0].path | Should -Be 'idp.crt'
            # Only the web container gets it.
            foreach ($c in Get-PodContainers (Get-Web $r)) {
                if ($c.name -ne 'web') { @($c.volumeMounts | Where-Object { $_.name -eq 'saml-certs' }).Count | Should -Be 0 -Because $c.name }
            }
            (Get-Web $r).spec.template.metadata.annotations.Contains('checksum/saml') | Should -BeFalse   # no cluster
        }

        It 'adds the SP key and certificate from web.saml.spSecret (its own keys, mode 0440)' {
            $r = Get-Rendered ($SamlSp + 'web.saml.idpCertSecret.key=cert.pem')
            $web = Get-ContainerSpec (Get-Web $r) 'web'
            $web.Env['ZBX_SSO_SP_KEYFILE'] | Should -Be '/etc/zabbix/web/certs/sp.key'
            $web.Env['ZBX_SSO_SP_CERTFILE'] | Should -Be '/etc/zabbix/web/certs/sp.crt'
            $v = Get-WebVolume $r 'saml-certs'
            $v.projected.defaultMode | Should -Be '0440'
            $v.projected.sources[0].secret.items[0].key | Should -Be 'cert.pem'
            $sp = $v.projected.sources[1].secret
            $sp.name | Should -Be 'zbx-sp'
            ($sp.items | ForEach-Object { "$($_.key)=$($_.path)" }) -join ' ' | Should -Be 'tls.key=sp.key tls.crt=sp.crt'
            (Get-Web $r).spec.template.spec.securityContext.fsGroup | Should -Be '1995'
        }

        It 'passes web.saml.settings as JSON that survives the frontend''s quote replacement and Kubernetes'' $(VAR) expansion' {
            $org = 'O''Brien "Q" \ back\slash é ü 日本 <x>& a$$b $(HOME) $' + [char]0x2028 + 'x ' + [char]::ConvertFromUtf32(0x1F600)
            $settings = [ordered]@{ baseurl = 'https://zabbix.example.com'; use_proxy_headers = $true; strict = $false
                organization = @{ 'en-US' = @{ name = $org; displayname = 'x'; url = 'https://e.example' } }
                security = @{ requestedAuthnContext = @('urn:a', 'urn:b') } }
            $r = Get-WithValues @{ web = @{ saml = @{ settings = $settings } } } $SamlOn
            $r.ExitCode | Should -Be 0 -Because $r.Text
            $json = (Get-ContainerSpec (Get-Web $r) 'web').Env['ZBX_SSO_SETTINGS']
            $json | Should -Not -Match "'"
            # Kubernetes expands $(VAR) in env values and turns $$ into $: with no "$" left in the
            # value, its expansion changes nothing.
            $json | Should -Not -Match '\$'
            $expanded = [regex]::Replace($json, '\$\$|\$\(([A-Za-z_][A-Za-z0-9_]*)\)', { param($m) if ($m.Value -eq '$$') { '$' } else { 'EXPANDED' } })
            $expanded | Should -BeExactly $json
            # zabbix.conf.php of the image: json_decode(str_replace("'", '"', $value), true).
            $d = $json.Replace("'", '"') | ConvertFrom-Json -AsHashtable
            $d.baseurl | Should -Be 'https://zabbix.example.com'
            $d.use_proxy_headers | Should -BeTrue
            $d.strict | Should -BeFalse
            $d.organization['en-US'].name | Should -BeExactly $org
            $d.security.requestedAuthnContext | Should -Be @('urn:a', 'urn:b')
        }

        It 'checksums the Secrets as lookup finds them (only the hash; nothing without cluster access)' {
            $a = Get-WithValues @{ zzTestOnlyLookups = (& $SamlCluster) } $SamlSp
            $a.ExitCode | Should -Be 0 -Because $a.Text
            Get-SamlSum $a | Should -Match '^[0-9a-f]{64}$'
            Get-SamlSum (Get-WithValues @{ zzTestOnlyLookups = (& $SamlCluster) } $SamlSp) | Should -Be (Get-SamlSum $a)
            Get-SamlSum (Get-WithValues @{ zzTestOnlyLookups = (& $SamlCluster 'IDP2') } $SamlSp) | Should -Not -Be (Get-SamlSum $a)
            Get-SamlSum (Get-WithValues @{ zzTestOnlyLookups = (& $SamlCluster 'IDP' 'SPKEY2') } $SamlSp) | Should -Not -Be (Get-SamlSum $a)
            # Without the SP Secret mounted, its changes don't count.
            $i1 = Get-WithValues @{ zzTestOnlyLookups = (& $SamlCluster 'IDP' 'A') } $SamlOn
            Get-SamlSum $i1 | Should -Be (Get-SamlSum (Get-WithValues @{ zzTestOnlyLookups = (& $SamlCluster 'IDP' 'B') } $SamlOn))
            $a.Text | Should -Not -Match ([regex]::Escape((& $b64 'IDP')))
            # A Secret lookup can't see (namespace not visible): no annotation, the render goes on.
            $none = Get-WithValues @{ zzTestOnlyLookups = @{ 'v1/Secret/default/zbx-idp' = @{ data = @{ 'idp.crt' = 'SURQ' } } } } $SamlSp
            $none.ExitCode | Should -Be 0 -Because $none.Text
            (Get-Web $none).spec.template.metadata.annotations.Contains('checksum/saml') | Should -BeFalse
        }

        It 'refuses a missing <Why> when lookup can see the namespace' -ForEach @(
            @{ Why = 'IdP Secret'; Drop = 'v1/Secret/default/zbx-idp'; Match = 'the Secret "zbx-idp" \(for idp\.crt\) is not in the namespace "default"' }
            @{ Why = 'SP Secret'; Drop = 'v1/Secret/default/zbx-sp'; Match = 'the Secret "zbx-sp" \(for sp\.key\) is not in the namespace "default"' }
            @{ Why = 'key'; Key = 'idp.pem'; Match = 'the Secret "zbx-idp" has no key "idp\.pem" \(for idp\.crt\); its keys: idp\.crt' }
        ) {
            $objects = & $SamlCluster
            if ($Drop) { $objects.Remove($Drop) }
            $set = $SamlSp; if ($Key) { $set += "web.saml.idpCertSecret.key=$Key" }
            $r = Get-WithValues @{ zzTestOnlyLookups = $objects } $set
            $r.ExitCode | Should -Not -Be 0
            $r.Text | Should -Match $Match
        }

        It 'renders web.extraVolumes and web.extraVolumeMounts as given, in the web container only' {
            $r = Get-WithValues @{ web = @{
                    extraVolumes = @(@{ name = 'branding'; configMap = @{ name = 'zabbix-branding' } }, @{ name = 'scratch'; emptyDir = @{ sizeLimit = '1Mi' } })
                    extraVolumeMounts = @(@{ name = 'branding'; mountPath = '/usr/share/zabbix/local/conf'; readOnly = $true }) } }
            $r.ExitCode | Should -Be 0 -Because $r.Text
            (Get-WebVolume $r 'branding').configMap.name | Should -Be 'zabbix-branding'
            (Get-WebVolume $r 'scratch').emptyDir.sizeLimit | Should -Be '1Mi'
            $m = (Get-ContainerSpec (Get-Web $r) 'web').Container.volumeMounts | Where-Object { $_.name -eq 'branding' }
            $m.mountPath | Should -Be '/usr/share/zabbix/local/conf'
            $m.readOnly | Should -Be 'true'
            foreach ($c in Get-PodContainers (Get-Web $r)) {
                if ($c.name -ne 'web') { @($c.volumeMounts | Where-Object { $_.name -eq 'branding' }).Count | Should -Be 0 -Because $c.name }
            }
            # Next to SAML's volume.
            $s = Get-WithValues @{ web = @{ extraVolumes = @(@{ name = 'b'; secret = @{ secretName = 's' } }); extraVolumeMounts = @(@{ name = 'b'; mountPath = '/etc/zabbix/web/other' }) } } $SamlOn
            $s.ExitCode | Should -Be 0 -Because $s.Text
            @((Get-Web $s).spec.template.spec.volumes | ForEach-Object { $_.name })[-2..-1] | Should -Be @('saml-certs', 'b')
        }

        It 'refuses broken values: <Why>' -ForEach @(
            @{ Why = 'no IdP Secret'; Set = @('web.saml.enabled=true'); Match = 'needs web\.saml\.idpCertSecret\.name' }
            @{ Why = 'bad Secret name'; Set = @('web.saml.enabled=true', 'web.saml.idpCertSecret.name=Bad_Name'); Match = 'idpCertSecret\.name must be a Secret name' }
            @{ Why = 'bad key'; Set = @('web.saml.enabled=true', 'web.saml.idpCertSecret.name=a', 'web.saml.idpCertSecret.key=a/b'); Match = 'idpCertSecret\.key must be a key' }
            @{ Why = 'SP key = SP cert'; Set = @('web.saml.enabled=true', 'web.saml.idpCertSecret.name=a', 'web.saml.spSecret.name=b', 'web.saml.spSecret.certKey=sp.key'); Match = 'keyKey and certKey must be different' }
            @{ Why = 'bad SP key'; Set = @('web.saml.enabled=true', 'web.saml.idpCertSecret.name=a', 'web.saml.spSecret.name=b', 'web.saml.spSecret.keyKey=a/b'); Match = 'spSecret\.keyKey must be a key' }
            @{ Why = 'SP key = SP cert by default'; Set = @('web.saml.enabled=true', 'web.saml.idpCertSecret.name=a', 'web.saml.spSecret.name=b', 'web.saml.spSecret.keyKey=', 'web.saml.spSecret.certKey=sp.key'); Match = 'keyKey and certKey must be different' }
            @{ Why = 'settings a string'; Set = @('web.saml.enabled=true', 'web.saml.idpCertSecret.name=a', 'web.saml.settings=x'); Match = 'web\.saml\.settings must be a map' }
            @{ Why = 'settings a list'; Set = @('web.saml.enabled=true', 'web.saml.idpCertSecret.name=a', 'web.saml.settings={a,b}'); Match = 'web\.saml\.settings must be a map' }
            @{ Why = 'web.saml a string'; Set = @('web.saml=x'); Match = 'web\.saml must be a map' }
            @{ Why = 'enabled as a string'; Set = @('web.saml.enabled="true"'); String = $true; Match = 'web\.saml\.enabled must be true or false' }
            @{ Why = 'without the frontend'; Set = @('web.saml.enabled=true', 'web.saml.idpCertSecret.name=a', 'web.enabled=false'); Match = 'which web\.enabled=false leaves out' }
            @{ Why = 'SAML variable in extraEnv'; Set = @('web.saml.enabled=true', 'web.saml.idpCertSecret.name=a', 'web.extraEnv[0].name=ZBX_SSO_IDP_CERT', 'web.extraEnv[0].value=x'); Match = 'web\.extraEnv must not set ZBX_SSO_IDP_CERT with web\.saml\.enabled' }
            @{ Why = 'hostPath volume'; Set = @('web.extraVolumes[0].name=h', 'web.extraVolumes[0].hostPath.path=/'); Match = 'hostPath is not allowed: the web pod runs under the "restricted" Pod Security Standard' }
            @{ Why = 'two sources'; Set = @('web.extraVolumes[0].name=h', 'web.extraVolumes[0].emptyDir.medium=Memory', 'web.extraVolumes[0].secret.secretName=s'); Match = 'exactly one volume source .*got emptyDir, secret' }
            @{ Why = 'no source'; Set = @('web.extraVolumes[0].name=h'); Match = 'exactly one volume source .*got none' }
            @{ Why = 'a chart volume name'; Set = @('web.extraVolumes[0].name=etc-zabbix', 'web.extraVolumes[0].emptyDir.medium=Memory'); Match = '"etc-zabbix" is taken' }
            @{ Why = 'SAML''s volume name'; Set = @('web.extraVolumes[0].name=saml-certs', 'web.extraVolumes[0].emptyDir.medium=Memory'); Match = '"saml-certs" is taken' }
            @{ Why = 'a name twice'; Set = @('web.extraVolumes[0].name=h', 'web.extraVolumes[0].emptyDir.medium=Memory', 'web.extraVolumes[1].name=h', 'web.extraVolumes[1].emptyDir.medium=Memory'); Match = 'the name "h" is used twice' }
            @{ Why = 'a volume name with capitals'; Set = @('web.extraVolumes[0].name=Big', 'web.extraVolumes[0].emptyDir.medium=Memory'); Match = 'must be a volume name' }
            @{ Why = 'a chart mount path'; Set = @('web.extraVolumes[0].name=h', 'web.extraVolumes[0].emptyDir.medium=Memory', 'web.extraVolumeMounts[0].name=h', 'web.extraVolumeMounts[0].mountPath=/etc/zabbix/'); Match = 'mountPath /etc/zabbix is taken' }
            @{ Why = 'a directory above a chart mount path (/etc/zabbix/web hides zabbix.conf.php)'; Set = @('web.extraVolumes[0].name=h', 'web.extraVolumes[0].emptyDir.medium=Memory', 'web.extraVolumeMounts[0].name=h', 'web.extraVolumeMounts[0].mountPath=/etc/zabbix/web'); Match = 'mountPath /etc/zabbix/web is taken: it is or contains /etc/zabbix/web/certs' }
            @{ Why = 'a directory above a chart mount path, uncleaned'; Set = @('web.extraVolumes[0].name=h', 'web.extraVolumes[0].emptyDir.medium=Memory', 'web.extraVolumeMounts[0].name=h', 'web.extraVolumeMounts[0].mountPath=//etc/./zabbix/web/../'); Match = 'mountPath /etc/zabbix is taken: it is or contains /etc/zabbix' }
            @{ Why = '/etc'; Set = @('web.extraVolumes[0].name=h', 'web.extraVolumes[0].emptyDir.medium=Memory', 'web.extraVolumeMounts[0].name=h', 'web.extraVolumeMounts[0].mountPath=/etc'); Match = 'mountPath /etc is taken: it is or contains /etc/nginx' }
            @{ Why = '/'; Set = @('web.extraVolumes[0].name=h', 'web.extraVolumes[0].emptyDir.medium=Memory', 'web.extraVolumeMounts[0].name=h', 'web.extraVolumeMounts[0].mountPath=/'); Match = 'mountPath / is taken: it is or contains /run/zabbix-db' }
            @{ Why = 'a directory above the database TLS mounts'; Set = @('web.extraVolumes[0].name=h', 'web.extraVolumes[0].emptyDir.medium=Memory', 'web.extraVolumeMounts[0].name=h', 'web.extraVolumeMounts[0].mountPath=/run/secrets'); Match = 'mountPath /run/secrets is taken: it is or contains /run/secrets/zabbix-db-ca' }
            @{ Why = 'a mount path twice'; Set = @('web.extraVolumes[0].name=h', 'web.extraVolumes[0].emptyDir.medium=Memory', 'web.extraVolumeMounts[0].name=h', 'web.extraVolumeMounts[0].mountPath=/opt/x', 'web.extraVolumeMounts[1].name=h', 'web.extraVolumeMounts[1].mountPath=/opt/x/'); Match = 'the mountPath /opt/x is used twice' }
            @{ Why = 'the SAML mount path'; Set = @('web.extraVolumes[0].name=h', 'web.extraVolumes[0].emptyDir.medium=Memory', 'web.extraVolumeMounts[0].name=h', 'web.extraVolumeMounts[0].mountPath=/etc/zabbix/web/certs'); Match = 'mountPath /etc/zabbix/web/certs is taken' }
            @{ Why = 'inside the SAML volume'; Set = @('web.saml.enabled=true', 'web.saml.idpCertSecret.name=a', 'web.extraVolumes[0].name=h', 'web.extraVolumes[0].emptyDir.medium=Memory', 'web.extraVolumeMounts[0].name=h', 'web.extraVolumeMounts[0].mountPath=/etc/zabbix/web/certs/x'); Match = 'inside web\.saml''s read-only certificate volume' }
            @{ Why = 'a relative mount path'; Set = @('web.extraVolumes[0].name=h', 'web.extraVolumes[0].emptyDir.medium=Memory', 'web.extraVolumeMounts[0].name=h', 'web.extraVolumeMounts[0].mountPath=x'); Match = 'mountPath must be an absolute path' }
            @{ Why = 'a mount of an unknown volume'; Set = @('web.extraVolumeMounts[0].name=etc-zabbix', 'web.extraVolumeMounts[0].mountPath=/x'); Match = 'there is no volume "etc-zabbix" in web\.extraVolumes' }
            @{ Why = 'extraVolumes a string'; Set = @('web.extraVolumes=x'); Match = 'web\.extraVolumes must be a list' }
            @{ Why = 'extraVolumeMounts a string'; Set = @('web.extraVolumeMounts=x'); Match = 'web\.extraVolumeMounts must be a list' }
        ) {
            $r = if ($String) { Invoke-Helm @() 't' @('--set-string', 'web.saml.enabled=true') } else { Get-Rendered $Set }
            $r.ExitCode | Should -Not -Be 0
            $r.Text | Should -Match $Match
        }

        It 'renders Secret names YAML would read as other types as strings: <Name>' -ForEach @(
            @{ Name = 'null' }, @{ Name = 'true' }, @{ Name = '123' }, @{ Name = '1e3' }
        ) {
            $r = Invoke-Helm @('web.saml.enabled=true') 't' @('--set-string', "web.saml.idpCertSecret.name=$Name,web.saml.spSecret.name=$Name")
            $r.ExitCode | Should -Be 0 -Because $r.Text
            $v = Get-WebVolume $r 'saml-certs'
            foreach ($src in $v.projected.sources) {
                $src.secret.name | Should -BeOfType [string]
                $src.secret.name | Should -BeExactly $Name
            }
            # Quoted: a YAML reader takes it as a string, not null, a boolean or a number.
            ([regex]::Matches($r.Text, "(?m)^ +name: `"$([regex]::Escape($Name))`"$")).Count | Should -Be 2
        }

        It 'reads the default keys when web.saml''s key names are null or empty (helm upgrade --reuse-values)' {
            $f = Join-Path $TestDrive 'null-keys.yaml'
            [IO.File]::WriteAllText($f, "web:`n  saml:`n    enabled: true`n    idpCertSecret: { name: a, key: null }`n    spSecret: { name: b, keyKey: null, certKey: null }`n")
            foreach ($r in @((Invoke-Helm @() 't' @('-f', $f)),
                    (Get-Rendered @('web.saml.enabled=true', 'web.saml.idpCertSecret.name=a', 'web.saml.idpCertSecret.key=', 'web.saml.spSecret.name=b', 'web.saml.spSecret.keyKey=', 'web.saml.spSecret.certKey=')))) {
                $r.ExitCode | Should -Be 0 -Because $r.Text
                $v = Get-WebVolume $r 'saml-certs'
                (@($v.projected.sources | ForEach-Object { $_.secret.items } | ForEach-Object { "$($_.key)=$($_.path)" })) -join ' ' | Should -Be 'idp.crt=idp.crt sp.key=sp.key sp.crt=sp.crt'
            }
            # The checksum looks the same keys up.
            $c = Get-WithValues @{ zzTestOnlyLookups = @{ 'v1/ConfigMap/default/kube-root-ca.crt' = @{ data = @{ 'ca.crt' = 'x' } }
                    'v1/Secret/default/a' = @{ data = @{ 'idp.crt' = 'SURQ' } }; 'v1/Secret/default/b' = @{ data = @{ 'sp.key' = 'SURQ'; 'sp.crt' = 'SURQ' } } } } @('web.saml.enabled=true', 'web.saml.idpCertSecret.name=a', 'web.saml.idpCertSecret.key=', 'web.saml.spSecret.name=b', 'web.saml.spSecret.keyKey=', 'web.saml.spSecret.certKey=')
            $c.ExitCode | Should -Be 0 -Because $c.Text
            Get-SamlSum $c | Should -Match '^[0-9a-f]{64}$'
        }

        It 'allows extra mount paths outside or below the chart''s own: <Path>' -ForEach @(
            @{ Path = '/opt/x' }, @{ Path = '/usr/share/zabbix/custom' }, @{ Path = '/etc/zabbix/web/foo' }, @{ Path = '/etc/zabbix/web/certsx' }, @{ Path = '/etc/nginxx' }
        ) {
            foreach ($set in @(@(), $SamlOn)) {
                $r = Get-Rendered ($set + @('web.extraVolumes[0].name=h', 'web.extraVolumes[0].emptyDir.medium=Memory', 'web.extraVolumeMounts[0].name=h', "web.extraVolumeMounts[0].mountPath=$Path", 'web.extraVolumeMounts[1].name=h', 'web.extraVolumeMounts[1].mountPath=/srv/other'))
                $r.ExitCode | Should -Be 0 -Because $r.Text
                @((Get-ContainerSpec (Get-Web $r) 'web').Container.volumeMounts | Where-Object { $_.name -eq 'h' } | ForEach-Object { $_.mountPath }) | Should -Be @($Path, '/srv/other')
            }
        }

        It 'renders values from earlier chart versions (helm upgrade --reuse-values): no web.saml, extraVolumes or extraVolumeMounts' {
            $f = Join-Path $TestDrive 'old-web.yaml'
            [IO.File]::WriteAllText($f, "web:`n  saml: null`n  extraVolumes: null`n  extraVolumeMounts: null`n")
            $r = Invoke-Helm @() 't' @('-f', $f)
            $r.ExitCode | Should -Be 0 -Because $r.Text
            $r.Text | Should -Not -Match 'saml'
            # spSecret and settings left out: no SP files, no settings.
            [IO.File]::WriteAllText($f, "web:`n  saml:`n    enabled: true`n    idpCertSecret: { name: a, key: idp.crt }`n    spSecret: null`n    settings: null`n")
            $r = Invoke-Helm @() 't' @('-f', $f)
            $r.ExitCode | Should -Be 0 -Because $r.Text
            $r.Text | Should -Not -Match 'ZBX_SSO_SP_|ZBX_SSO_SETTINGS'
        }

        It 'renders no null keys with SAML and extra volumes' {
            $r = Get-WithValues @{ web = @{ saml = @{ settings = @{ baseurl = 'https://z.example' } }; extraVolumes = @(@{ name = 'b'; configMap = @{ name = 'c' } }); extraVolumeMounts = @(@{ name = 'b'; mountPath = '/b' }) } } $SamlSp
            $r.ExitCode | Should -Be 0 -Because $r.Text
            Get-NullKeys $r.Text | Should -BeNullOrEmpty
        }
    }

    It 'puts SNMP traps on their own Service' {
        $r = Get-Rendered @('snmptraps.enabled=true', 'snmptraps.service.type=LoadBalancer')
        $t = Get-Manifest $r.Docs 'Service' 't-zabbix-snmptraps'
        $t.spec.type | Should -Be 'LoadBalancer'
        $t.spec.externalTrafficPolicy | Should -Be 'Local'
        $t.spec.ports[0].port | Should -Be '162'
        $t.spec.ports[0].protocol | Should -Be 'UDP'
        $t.spec.ports[0].targetPort | Should -Be 'snmptrap'
        $srv = Get-Manifest $r.Docs 'Service' 't-zabbix-server'
        $srv.spec.type | Should -Be 'ClusterIP'
        @($srv.spec.ports).Count | Should -Be 1
    }

    It 'refuses <Set>' -ForEach @(
        @{ Set = @('workload.kind=DaemonSet'); Why = 'must be Deployment, StatefulSet or Singleton' }
        @{ Set = @('database.mode=sqlite'); Why = 'database.mode must be bundled, external or none' }
        @{ Set = @('database.mode=external'); Why = 'needs database.external.existingSecret' }
        @{ Set = @('database.mode=external', 'database.external.uri=mysql://x'); Why = 'must start with postgresql://' }
        @{ Set = @('database.mode=external', 'database.external.uri=postgresql://x/y', 'database.external.existingSecret=s'); Why = 'not both' }
        @{ Set = @('database.mode=external', 'database.external.existingSecret=s', 'database.external.tls.sslmode=verify-full'); Why = 'needs database.external.tls.caSecret' }
        @{ Set = @('database.mode=external', 'database.external.existingSecret=s', 'database.external.tls.sslmode=strict'); Why = 'sslmode must be one of' }
        @{ Set = @('database.mode=external', 'database.external.existingSecret=s', 'database.external.format=json'); Why = 'format must be auto, uri or fields' }
        @{ Set = @('database.bundled.username=Bad-Name'); Why = 'lowercase identifier' }
        @{ Set = @('database.bundled.username=postgres'); Why = 'must not be postgres' }
        @{ Set = @('workload.kind=StatefulSet', 'database.bundled.persistence.existingClaim=x'); Why = 'not supported with StatefulSet' }
        @{ Set = @('workload.kind=Singleton', 'workload.pvcRetentionWhenDeleted=Delete', 'database.bundled.persistence.existingClaim=x'); Why = 'would delete that claim with the Singleton' }
        @{ Set = @('database.schema=a;b'); Why = 'plain identifier' }
        @{ Set = @('dbInit.timeoutSeconds=soon'); Why = 'whole number of seconds' }
        @{ Set = @('ingress.enabled=true'); Why = 'ingress.host is required' }
        @{ Set = @('snmptraps.enabled=true', 'snmptraps.port=1162'); Why = 'moved to snmptraps.service.port' }
        @{ Set = @('podLabels.app\.kubernetes\.io/component=x'); Why = 'must not set' }
    ) {
        $r = Get-Rendered $Set
        $r.ExitCode | Should -Not -Be 0
        $r.Text | Should -Match $Why
    }

    It 'warns in the notes about <Why>' -ForEach @(
        @{ Set = @('admin.setPassword=false'); Why = 'Admin / zabbix' }
        @{ Set = @('networkPolicy.enabled=false'); Why = 'NetworkPolicy' }
        @{ Set = @('ingress.enabled=true', 'ingress.host=z.example.com'); Why = 'no tls entry' }
        @{ Set = @('database.mode=external', 'database.external.existingSecret=s'); Why = 'without verified TLS' }
        @{ Set = @('database.bundled.persistence.enabled=false'); Why = 'lost' }
        @{ Set = @('server.service.type=LoadBalancer'); Why = 'PSK' }
        @{ Set = @('snmptraps.enabled=true', 'snmptraps.service.type=LoadBalancer'); Why = 'new traps are lost' }
        @{ Set = @('server.enableGlobalScripts=true'); Why = 'enableGlobalScripts is true' }
        @{ Set = @('database.bundled.persistence.existingClaim=old-data'); Why = 'helm rollback' }
        @{ Set = @('zzTestOnlyLookups.x=1'); Why = 'zzTestOnlyLookups is set' }
    ) {
        $a = @('install', 'n', $Chart, '--dry-run=client', '--namespace', 'default')
        foreach ($s in $Set) { $a += @('--set', $s) }
        $out = Join-Output (helm @a 2>&1)
        $out | Should -Match $Why
    }
}
