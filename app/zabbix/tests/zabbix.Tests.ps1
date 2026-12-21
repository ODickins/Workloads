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
        if ($v -match '^[|>][+-]?$') { return (Read-YamlBlock $p $Ind $v) }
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
    function New-SourceVolume([string]$Name, $Files, $Source, [string]$Gid) {
        $default = ConvertTo-Mode ($Source.defaultMode ?? '0644')
        $out = [ordered]@{}
        if ($Source.items) {
            foreach ($it in $Source.items) {
                if (-not $Files.Contains($it.key)) { throw "volume ${Name}: the source has no key '$($it.key)'" }
                $out[$it.path] = @($Files[$it.key], (ConvertTo-Mode ($it.mode ?? $default)))
            }
        } else {
            foreach ($k in $Files.Keys) { $out[$k] = @($Files[$k], $default) }
        }
        $dir = Join-Path $Work "src-$Name"
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        $chmod = foreach ($f in $out.Keys) {
            [IO.File]::WriteAllText((Join-Path $dir $f), $out[$f][0])
            "chmod $($out[$f][1]) '/v/$f'"
        }
        $vol = New-DockerVolume $Name
        docker run --rm -v "${dir}:/src:ro" -v "${vol}:/v" $AlpineImage sh -c `
            "cp -a /src/. /v/ && chown -R 0:$Gid /v && chmod 0755 /v && $($chmod -join ' && ')" | Out-Null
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
        # Runs the rendered Job's pod to completion. Returns exit code and log.
        function Invoke-SetupJob([string[]]$Set = @(), [string]$Name = 'setup', [hashtable]$Sources = @{}, [string]$ApiUrl = "$BBase/api_jsonrpc.php", [string]$Timeout = '60') {
            $r = Invoke-Helm ($NaSet + $Set)
            if ($r.ExitCode -ne 0) { throw "helm template failed: $($r.Text)" }
            $src = @{ 't-zabbix-admin' = @{ password = $BAdminPassword } }
            foreach ($k in $Sources.Keys) { $src[$k] = $Sources[$k] }
            $pod = Start-RenderedPod -Rendered $r -Workload 't-zabbix-node-agent-setup' -Name "$Name-$([guid]::NewGuid().ToString('N').Substring(0, 6))" `
                -Sources $src -SetEnv @{ setup = @{ ZBX_API_URL = $ApiUrl; ZBX_SETUP_TIMEOUT = $Timeout } }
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
        # The second run rendered (and set) a new generated key: helm template has no lookup.
        $psk = Get-SecretData $Setup2.Rendered.Docs 't-zabbix-node-agent-psk'
        $psk['psk'] | Should -Match '^[0-9a-f]{64}$'
        Invoke-BundledSql 'SELECT tls_psk_identity FROM config_autoreg_tls' | Should -Be $psk['identity']
        Invoke-BundledSql 'SELECT tls_psk FROM config_autoreg_tls' | Should -Be $psk['psk']
    }

    It 'never logs the password, the token or the PSK' {
        foreach ($s in $Setup1, $Setup2) {
            $psk = Get-SecretData $s.Rendered.Docs 't-zabbix-node-agent-psk'
            $s.Log | Should -Not -Match ([regex]::Escape($BAdminPassword))
            $s.Log | Should -Not -Match ([regex]::Escape($psk['psk']))
            $s.Log | Should -Not -Match '[0-9a-f]{32}'   # API session tokens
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

    It 'registers a node agent with PSK although the identity file ends with a newline' {
        # The setup Job and the DaemonSet's agent container (its rendered command, args, env and
        # probe) read the same identity file with a trailing newline: both must drop it, or the
        # TLS handshake fails and the node never registers.
        $psk = @{ identity = "na-psk-identity`n"; psk = ('ab' * 32) }
        $set = @('nodeAgent.psk.existingSecret=t-known-psk')
        $r = Invoke-SetupJob $set 'setup-known-psk' @{ 't-known-psk' = $psk }
        $r.ExitCode | Should -Be 0 -Because $r.Log
        Invoke-BundledSql 'SELECT tls_psk_identity FROM config_autoreg_tls' | Should -Be 'na-psk-identity'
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
                if ($l -match '^\s*(- )?[^\s#].*:\s*[|>][+-]?\s*$') { $block = $ind; continue }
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
        @{ Set = @('database.mode=sqlite'); Why = 'database.mode must be bundled or external' }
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
