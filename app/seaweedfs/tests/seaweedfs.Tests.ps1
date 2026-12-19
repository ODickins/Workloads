#Requires -Version 7.2
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }
<#
.SYNOPSIS
    End-to-end tests for the seaweedfs image and chart, run in local Docker (Pester 5+).

.DESCRIPTION
    Builds the image, then runs it the way the chart does: three containers (server, s3, admin)
    sharing one network namespace like a pod, uid 1000, read-only root filesystem, all
    capabilities dropped, no-new-privileges, /tmp on tmpfs. Settings come from the chart itself
    (helm template of the ConfigMap), so the tests cover the real configuration.
    A curl container on the same Docker network acts as the S3 / browser client (SigV4 signing
    with curl --aws-sigv4); an aws-cli container checks multipart uploads.

    Covered: container hardening and loopback-only ports, admin UI login, s3-user (users, keys,
    grants, buckets, input validation), per-bucket permissions (read / write / readwrite / admin /
    none), permission changes taking effect, key rotation, disable/enable, deletion, bucket
    deletion clearing grants, TLS for S3 and the admin UI, restart persistence, and chart
    rendering (restricted security settings, validation, Singleton storage). The chart's cluster
    guard (a claim owned by a Singleton) is tested without a cluster: its helm lookup is fed fake
    objects through the chart's test-only value zzTestOnlyLookups.

    Needs: Docker, helm, Pester 5+ (Install-Module Pester -MinimumVersion 5.5.0 -Scope CurrentUser).

.EXAMPLE
    Invoke-Pester ./app/seaweedfs/tests -Output Detailed

.NOTES
    $env:SEAWEEDFS_TEST_KEEP = '1' keeps the containers, network and volumes for debugging.
#>

BeforeAll {
    $script:Root   = (Resolve-Path "$PSScriptRoot/..").Path
    $script:Id     = 'swt-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
    $script:Image  = "seaweedfs:$Id"
    $script:Server = "$Id-server"
    $script:S3     = "$Id-s3"
    $script:Admin  = "$Id-admin"
    $script:Client = "$Id-client"
    $script:Aws    = "$Id-aws"
    $script:Extra  = [System.Collections.Generic.List[string]]::new()   # containers made by tests
    $script:Work   = Join-Path ([IO.Path]::GetTempPath()) $Id
    New-Item -ItemType Directory -Path $Work | Out-Null

    # Same restrictions as the chart's securityContext.
    $script:Hardening = @('--read-only', '--user', '1000:1000', '--cap-drop', 'ALL',
        '--security-opt', 'no-new-privileges', '--tmpfs', '/tmp:rw,size=64m,mode=1777')

    function Assert-Native([string]$What) {
        if ($LASTEXITCODE -ne 0) { throw "$What failed (exit $LASTEXITCODE)" }
    }

    function New-TestSecret { 'Sk-' + [guid]::NewGuid().ToString('N') }

    # s3-user inside the server container. -Stdin feeds the secret key; without it nothing is
    # attached and s3-user generates one.
    function Invoke-S3User {
        param([Parameter(Mandatory)][string[]]$Arguments, [string]$Stdin)
        if ($PSBoundParameters.ContainsKey('Stdin')) {
            $out = $Stdin | docker exec -i $Server s3-user @Arguments 2>&1
        } else {
            $out = docker exec $Server s3-user @Arguments 2>&1
        }
        [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = (($out | ForEach-Object { "$_" }) -join "`n") }
    }

    function Get-Keys([string]$Output) {
        $ak = if ($Output -match '(?m)^access key: (\S+)$') { $Matches[1] } else { throw "no access key in: $Output" }
        $sk = if ($Output -match '(?m)^secret key: (\S+)$') { $Matches[1] } else { throw "no secret key in: $Output" }
        [pscustomobject]@{ AccessKey = $ak; SecretKey = $sk }
    }

    # Adds a user and returns its keys.
    function Add-S3User([string]$User, [string]$Grants = '-', [string]$Secret) {
        $r = if ($Secret) { Invoke-S3User -Arguments add, $User, $Grants -Stdin $Secret }
             else { Invoke-S3User -Arguments add, $User, $Grants }
        if ($r.ExitCode -ne 0) { throw "s3-user add $User failed: $($r.Output)" }
        Get-Keys $r.Output
    }

    # weed shell in the server container, for changes made outside s3-user (like the admin UI).
    function Invoke-WeedShell([string]$Command) {
        $out = $Command | docker exec -i $Server weed '-logtostderr=true' shell '-master=127.0.0.1:9333' '-filer=127.0.0.1:8888' 2>&1
        if ($LASTEXITCODE -ne 0) { throw "weed shell '$Command' failed: $($out -join "`n")" }
        $out
    }

    function Add-Bucket([string]$Bucket) {
        $r = Invoke-S3User -Arguments bucket, add, $Bucket
        if ($r.ExitCode -ne 0) { throw "s3-user bucket add $Bucket failed: $($r.Output)" }
    }

    # One signed S3 request from the client container. Returns the HTTP status and body.
    # -Keys $null sends an anonymous request.
    function Invoke-S3 {
        param(
            [object]$Keys,
            [ValidateSet('GET', 'PUT', 'DELETE')][string]$Method = 'GET',
            [string]$Path = '/',
            [string]$Body,
            [string]$Base = "http://${Server}:8333",
            [string[]]$Headers = @()
        )
        $curl = @('-sS', '-k', '-m', '30', '-X', $Method, '-w', '\n%{http_code}')
        foreach ($h in $Headers) { $curl += @('-H', $h) }
        if ($Keys) { $curl += @('--aws-sigv4', 'aws:amz:us-east-1:s3', '-u', "$($Keys.AccessKey):$($Keys.SecretKey)") }
        if ($Method -eq 'PUT') { $curl += @('--data-binary', $Body) }
        $out = docker exec $Client curl @curl "$Base$Path" 2>&1
        $lines = @($out | ForEach-Object { "$_" })
        $code = [int]($lines[-1] -replace '\D', '0')
        [pscustomobject]@{ Code = $code; Body = (($lines | Select-Object -SkipLast 1) -join "`n") }
    }

    function Get-Bucket-Names([object]$Keys) {
        $r = Invoke-S3 -Keys $Keys -Path '/'
        if ($r.Code -ne 200) { throw "ListBuckets failed: $($r.Code) $($r.Body)" }
        @([regex]::Matches($r.Body, '<Name>([^<]+)</Name>') | ForEach-Object { $_.Groups[1].Value } | Sort-Object)
    }

    # Permission changes reach the S3 gateway asynchronously: retry until the expected status.
    function Wait-S3Status {
        param([object]$Keys, [string]$Method = 'GET', [string]$Path, [string]$Body, [int[]]$Expected, [int]$Seconds = 15)
        $deadline = (Get-Date).AddSeconds($Seconds)
        do {
            $r = Invoke-S3 -Keys $Keys -Method $Method -Path $Path -Body $Body
            if ($r.Code -in $Expected) { return $r }
            Start-Sleep -Milliseconds 500
        } while ((Get-Date) -lt $deadline)
        $r
    }

    function Wait-Url([string]$Url, [string]$Container = $Server) {
        for ($i = 0; $i -lt 90; $i++) {
            docker exec $Container wget -q --no-check-certificate -O /dev/null $Url 2>$null
            if ($LASTEXITCODE -eq 0) { return }
            Start-Sleep -Seconds 1
        }
        throw "$Url not up:`n$((docker logs --tail 20 $Container 2>&1) -join "`n")"
    }

    function Wait-Pod {
        Wait-Url 'http://127.0.0.1:8888/healthz'
        Wait-Url 'http://127.0.0.1:8333/healthz' $S3
        Wait-Url 'http://127.0.0.1:12535/health' $Admin
    }

    function Start-Pod {
        docker run -d --name $Server --network $Id @Hardening -v "${Id}-data:/data" --env-file $envFile `
            $Image seaweedfs-start server | Out-Null
        Assert-Native 'docker run server'
        Start-Sidecars
    }

    function Start-Sidecars {
        docker run -d --name $S3 --network "container:$Server" @Hardening --env-file $envFile `
            $Image seaweedfs-start s3 | Out-Null
        Assert-Native 'docker run s3'
        docker run -d --name $Admin --network "container:$Server" @Hardening --env-file $envFile `
            -v "${Id}-data:/data" -v "${Id}-admin:/run/secrets/admin:ro" `
            $Image seaweedfs-start admin | Out-Null
        Assert-Native 'docker run admin'
    }

    # Logs in to the admin UI from the client (fetches the CSRF token first). Returns the HTTP
    # status of an authenticated API call made with the resulting session ('000' = no session).
    function Test-AdminLogin([string]$User, [string]$Password, [string]$Base = "http://${Server}:12535") {
        $script = @'
set -e
j=$(mktemp)
token=$(curl -sk -c "$j" "$BASE/login" | sed -n 's/.*name="csrf_token" value="\([^"]*\)".*/\1/p')
curl -sk -b "$j" -c "$j" -o /dev/null --data-urlencode "csrf_token=$token" \
  --data-urlencode "username=$U" --data-urlencode "password=$P" "$BASE/login"
curl -sk -b "$j" -o /dev/null -w '%{http_code}' "$BASE/api/cluster/topology"
rm -f "$j"
'@
        docker exec -e "BASE=$Base" -e "U=$User" -e "P=$Password" $Client sh -c $script 2>&1
    }

    # --- Image ---
    docker build -q -t $Image "$Root/image" | Out-Null
    Assert-Native 'docker build'

    # --- Settings, rendered from the chart's ConfigMap ---
    $configMap = helm template t "$Root/chart" --show-only templates/configmap.yaml
    Assert-Native 'helm template'
    $script:envFile = Join-Path $Work 'seaweedfs.env'
    $configMap | ForEach-Object {
        if ($_ -match '^\s{2}([A-Z][A-Z0-9_]*): (.*)$') {
            $value = $Matches[2]
            if ($value.StartsWith('"')) { $value = $value | ConvertFrom-Json }   # helm quote = JSON string
            "$($Matches[1])=$value"
        }
    } | Set-Content -Path $envFile -Encoding utf8NoBOM

    # --- Admin credentials and a self-signed certificate in volumes (readable by uid 1000) ---
    $script:AdminPassword = 'Adm-' + [guid]::NewGuid().ToString('N')
    docker volume create "$Id-admin" | Out-Null
    docker run --rm -v "${Id}-admin:/s" -e "P=$AdminPassword" alpine sh -c `
        'printf admin > /s/username && printf %s "$P" > /s/password && chmod 0444 /s/username /s/password'
    Assert-Native 'admin secret'
    docker volume create "$Id-tls" | Out-Null
    docker run --rm -v "${Id}-tls:/c" --entrypoint sh alpine/openssl -c `
        "openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=$Server -addext subjectAltName=DNS:$Server -keyout /c/tls.key -out /c/tls.crt 2>/dev/null && chmod 0444 /c/tls.key /c/tls.crt"
    Assert-Native 'certificate'

    # --- Pod and clients ---
    docker network create $Id | Out-Null
    Start-Pod
    docker run -d --name $Client --network $Id --entrypoint sleep curlimages/curl infinity | Out-Null
    Assert-Native 'docker run client'
    docker run -d --name $Aws --network $Id --entrypoint sleep amazon/aws-cli infinity | Out-Null
    Assert-Native 'docker run aws-cli'
    Wait-Pod

    # --- Shared fixture ---
    #   photos: reader (read), writer (write), rw (readwrite)
    #   docs:   rw (read), boss (admin)
    #   nobody: no permissions
    Add-Bucket photos
    Add-Bucket docs
    $script:K = @{
        reader = Add-S3User reader 'photos:read'
        writer = Add-S3User writer 'photos:write'
        rw     = Add-S3User rw 'photos:readwrite,docs:read' (New-TestSecret)
        boss   = Add-S3User boss 'docs:admin'
        nobody = Add-S3User nobody '-'
    }
    $r = Wait-S3Status -Keys $K.rw -Method PUT -Path '/photos/seed.txt' -Body 'seed-photo' -Expected 200
    if ($r.Code -ne 200) { throw "fixture upload failed: $($r.Code) $($r.Body)" }
    $r = Wait-S3Status -Keys $K.boss -Method PUT -Path '/docs/seed.txt' -Body 'seed-doc' -Expected 200
    if ($r.Code -ne 200) { throw "fixture upload failed: $($r.Code) $($r.Body)" }
}

AfterAll {
    if ($env:SEAWEEDFS_TEST_KEEP -eq '1') {
        Write-Host "Kept: containers $Id-*; network $Id; volumes $Id-*; image $Image"
        return
    }
    docker rm -f $Admin $S3 @Extra $Server $Client $Aws 2>$null | Out-Null
    docker network rm $Id 2>$null | Out-Null
    docker volume rm "$Id-data" "$Id-admin" "$Id-tls" 2>$null | Out-Null
    docker image rm $Image 2>$null | Out-Null
    Remove-Item -Recurse -Force $Work -ErrorAction SilentlyContinue
}

Describe 'Container hardening' {
    It '<_> runs as uid 1000' -ForEach 'server', 's3', 'admin' {
        docker exec "$Id-$_" id -u | Should -Be '1000'
    }

    It '<_> has a read-only root filesystem' -ForEach 'server', 's3', 'admin' {
        docker exec "$Id-$_" sh -c 'touch /etc/probe' 2>$null
        $LASTEXITCODE | Should -Not -Be 0
        docker inspect -f '{{.HostConfig.ReadonlyRootfs}}' "$Id-$_" | Should -Be 'true'
    }

    It '<_> has no effective capabilities' -ForEach 'server', 's3', 'admin' {
        docker exec "$Id-$_" sh -c 'grep CapEff /proc/1/status' | Should -Match '0000000000000000$'
    }

    It 'keeps the admin password out of the admin process arguments and environment' {
        docker exec $Admin sh -c "tr '\0' '\n' < /proc/1/environ; tr '\0' ' ' < /proc/1/cmdline" |
            Should -Not -Match ([regex]::Escape($AdminPassword))
    }

    It 'keeps the rendered admin config private' {
        docker exec $Admin stat -c '%a %u' /tmp/seaweedfs-admin/security.toml | Should -Be '600 1000'
    }

    It 'writes no log files (logs go to stdout/stderr), also not from s3-user' {
        Invoke-S3User -Arguments list | Out-Null
        foreach ($c in $Server, $S3, $Admin) {
            docker exec $c sh -c 'ls /tmp/weed.* /data/*.log 2>/dev/null' | Should -BeNullOrEmpty
        }
    }

    It 'does not expose internal port <Port> outside the pod' -ForEach @(
        @{ Port = 9333 }, @{ Port = 19333 }, @{ Port = 8080 }, @{ Port = 18080 },
        @{ Port = 8888 }, @{ Port = 18888 }, @{ Port = 22535 }, @{ Port = 8181 }, @{ Port = 9101 }
    ) {
        docker exec $Client curl -sS -m 5 "http://${Server}:$Port/" 2>$null | Out-Null
        $LASTEXITCODE | Should -Be 7   # connection refused: bound to 127.0.0.1 or off
    }

    It 'refuses identity changes on the S3 gateway gRPC port from outside the pod' {
        $out = docker run --rm --network $Id fullstorydev/grpcurl -plaintext -max-time 10 `
            -d '{}' "${Server}:18333" messaging_pb.SeaweedS3IamCache/PutIdentity 2>&1
        ($out -join "`n") | Should -Match 'Unauthenticated|PermissionDenied'
    }

    It 'chooses and keeps a volume size limit' {
        $limit = docker exec $Server cat /data/.volume-size-limit-mb
        [int]$limit | Should -BeIn @(64, 128, 256, 512, 1024)
    }
}

Describe 'Admin web UI' {
    It 'redirects anonymous visitors to the login page' {
        docker exec $Client curl -s -o /dev/null -w '%{http_code} %{redirect_url}' "http://${Server}:12535/" |
            Should -Match '^30[27] .*/login'
    }

    It 'refuses anonymous API calls' {
        docker exec $Client curl -s -o /dev/null -w '%{http_code}' "http://${Server}:12535/api/cluster/topology" |
            Should -Be '401'
    }

    It 'accepts the admin password' {
        Test-AdminLogin admin $AdminPassword | Should -Be '200'
    }

    It 'refuses a wrong password' {
        Test-AdminLogin admin 'Wrong-Password-123' | Should -Not -Be '200'
    }

    It 'signs out existing sessions when it restarts' {
        $script = @'
set -e
token=$(curl -s -c /tmp/jar "$BASE/login" | sed -n 's/.*name="csrf_token" value="\([^"]*\)".*/\1/p')
curl -s -b /tmp/jar -c /tmp/jar -o /dev/null --data-urlencode "csrf_token=$token" \
  --data-urlencode "username=admin" --data-urlencode "password=$P" "$BASE/login"
curl -s -b /tmp/jar -o /dev/null -w '%{http_code}' "$BASE/api/cluster/topology"
'@
        docker exec -e "BASE=http://${Server}:12535" -e "P=$AdminPassword" $Client sh -c $script | Should -Be '200'
        docker restart $Admin | Out-Null
        Wait-Url 'http://127.0.0.1:12535/health' $Admin
        # An old cookie no longer decodes: refused (401 or 500), never served.
        $old = docker exec $Client curl -s -b /tmp/jar -w '\n%{http_code}' "http://${Server}:12535/api/cluster/topology"
        $old[-1] | Should -BeIn @('401', '500')
        ($old -join "`n") | Should -Not -Match 'volume|topology|datacenter'
        Test-AdminLogin admin $AdminPassword | Should -Be '200'
    }

    It 'refuses to start with a password that is not ASCII' {
        $name = "$Id-admin-latin1"; $Extra.Add($name)
        $vol = "$Id-admin-latin1"
        docker run --rm -v "${vol}:/s" alpine sh -c 'printf admin > /s/username; printf "AdminPass\366word12345" > /s/password; chmod 0444 /s/*' | Out-Null
        docker run --name $name --network "container:$Server" @Hardening --env-file $envFile `
            -v "${vol}:/run/secrets/admin:ro" $Image seaweedfs-start admin 2>&1 | Should -Match 'printable ASCII'
        docker volume rm $vol 2>$null | Out-Null
    }

    It 'refuses to start with a control character in the password' {
        $name = "$Id-admin-ctrl"; $Extra.Add($name)
        $vol = "$Id-admin-ctrl"
        docker run --rm -v "${vol}:/s" alpine sh -c 'printf admin > /s/username; printf "AdminPass\001word123" > /s/password; chmod 0444 /s/*' | Out-Null
        docker run --name $name --network "container:$Server" @Hardening --env-file $envFile `
            -v "${vol}:/run/secrets/admin:ro" $Image seaweedfs-start admin 2>&1 | Should -Match 'control characters'
        docker rm -f $name 2>$null | Out-Null
        docker volume rm $vol 2>$null | Out-Null
    }

    It 'refuses to start without credentials' {
        $name = "$Id-admin-nocreds"; $Extra.Add($name)
        docker run --name $name --network "container:$Server" @Hardening --env-file $envFile `
            $Image seaweedfs-start admin 2>&1 | Should -Match 'admin credentials not found'
    }

    It 'refuses to start with a short password' {
        $name = "$Id-admin-short"; $Extra.Add($name)
        $vol = "$Id-admin-short"
        docker run --rm -v "${vol}:/s" alpine sh -c 'printf admin > /s/username; printf short > /s/password; chmod 0444 /s/*' | Out-Null
        docker run --name $name --network "container:$Server" @Hardening --env-file $envFile `
            -v "${vol}:/run/secrets/admin:ro" $Image seaweedfs-start admin 2>&1 | Should -Match 'at least 16 characters'
        docker rm -f $name 2>$null | Out-Null
        docker volume rm $vol 2>$null | Out-Null
    }
}

Describe 's3-user' {
    It 'lists users with their permissions' {
        $r = Invoke-S3User -Arguments list
        $r.ExitCode | Should -Be 0
        $r.Output | Should -Match '(?m)^reader\s+enabled\s+photos:read$'
        $r.Output | Should -Match '(?m)^writer\s+enabled\s+photos:write$'
        $r.Output | Should -Match '(?m)^rw\s+enabled\s+docs:read,photos:readwrite$'
        $r.Output | Should -Match '(?m)^boss\s+enabled\s+docs:admin$'
        $r.Output | Should -Match '(?m)^nobody\s+enabled\s+-$'
        $r.Output | Should -Not -Match '(?m)^anonymous'   # nothing is public
    }

    It 'lists buckets with who can use them' {
        $r = Invoke-S3User -Arguments bucket, list
        $r.ExitCode | Should -Be 0
        $r.Output | Should -Match '(?m)^photos\s+\S+\s+(\S+,)?reader:read(,\S+)?$'
        $r.Output | Should -Match '(?m)^photos\s+.*rw:readwrite'
        $r.Output | Should -Match '(?m)^photos\s+.*writer:write'
        $r.Output | Should -Match '(?m)^docs\s+.*boss:admin'
    }

    It 'uses the secret key given on stdin' {
        $secret = New-TestSecret
        $keys = Add-S3User stdinuser 'photos:read' $secret
        $keys.SecretKey | Should -Be $secret
        (Wait-S3Status -Keys $keys -Path '/photos/seed.txt' -Expected 200).Body | Should -Be 'seed-photo'
    }

    It 'generates and prints a secret key when none is given' {
        $r = Invoke-S3User -Arguments add, genuser, 'photos:read'
        $r.ExitCode | Should -Be 0
        $r.Output | Should -Match '(?m)^access key: [A-Z0-9]{20}$'
        $r.Output | Should -Match '(?m)^secret key: [A-Za-z0-9]{40}$'
        (Wait-S3Status -Keys (Get-Keys $r.Output) -Path '/photos/seed.txt' -Expected 200).Code | Should -Be 200
    }

    It 'refuses the secret key "<Secret>"' -ForEach @(
        @{ Secret = 'short-1'; Why = 'at least 16' }
        @{ Secret = 'has a space in it 123'; Why = 'may only contain' }
        @{ Secret = 'quote"in-the-secret-123'; Why = 'may only contain' }
        @{ Secret = 'semicolon;in-the-secret'; Why = 'may only contain' }
        @{ Secret = ('x' * 129); Why = 'at most 128' }
    ) {
        $r = Invoke-S3User -Arguments add, badsecret, - -Stdin $Secret
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match $Why
    }

    It 'refuses the invalid user name "<Name>"' -ForEach @(
        @{ Name = 'Upper' }, @{ Name = '1digit' }, @{ Name = 'a/b' }, @{ Name = '../x' },
        @{ Name = 'a b' }, @{ Name = '-flag' }, @{ Name = ('x' * 33) }, @{ Name = 'anonymous' }
    ) {
        $r = Invoke-S3User -Arguments add, $Name, - -Stdin (New-TestSecret)
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'invalid user name'
    }

    It 'refuses the invalid bucket name "<Name>"' -ForEach @(
        @{ Name = 'ab' }, @{ Name = 'Upper' }, @{ Name = 'under_score' }, @{ Name = '-start' },
        @{ Name = 'end-' }, @{ Name = 'dot.ted' }, @{ Name = 'a b' }, @{ Name = ('b' * 64) }
    ) {
        $r = Invoke-S3User -Arguments bucket, add, $Name
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'invalid bucket name'
    }

    It 'refuses the grant "<Grant>"' -ForEach @(
        @{ Grant = 'photos'; Why = 'must look like' }
        @{ Grant = 'photos:delete'; Why = 'invalid permission' }
        @{ Grant = 'photos:read,Bad:read'; Why = 'invalid bucket name' }
        @{ Grant = 'nosuchbucket:read'; Why = 'does not exist' }
    ) {
        $r = Invoke-S3User -Arguments add, badgrant, $Grant -Stdin (New-TestSecret)
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match $Why
        (Invoke-S3User -Arguments list).Output | Should -Not -Match '(?m)^badgrant'
    }

    It 'refuses to add an existing user' {
        $r = Invoke-S3User -Arguments add, reader, - -Stdin (New-TestSecret)
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'exists'
    }

    It 'refuses to create an existing bucket' {
        (Invoke-S3User -Arguments bucket, add, photos).ExitCode | Should -Be 1
    }

    It 'refuses <Cmd> for an unknown user' -ForEach @(
        @{ Cmd = 'passwd'; Cmdline = @('passwd', 'nosuchuser') }
        @{ Cmd = 'grant'; Cmdline = @('grant', 'nosuchuser', 'photos', 'read') }
        @{ Cmd = 'access'; Cmdline = @('access', 'nosuchuser', 'photos:read') }
        @{ Cmd = 'del'; Cmdline = @('del', 'nosuchuser') }
        @{ Cmd = 'disable'; Cmdline = @('disable', 'nosuchuser') }
    ) {
        $r = Invoke-S3User -Arguments $Cmdline -Stdin (New-TestSecret)
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'not found'
    }

    It 'prints usage for an unknown command' {
        $r = Invoke-S3User -Arguments frobnicate
        $r.ExitCode | Should -Be 2
        $r.Output | Should -Match '^Manage SeaweedFS S3 users'
        $r.Output | Should -Match 'Env: S3_USER_MASTER'
        $r.Output | Should -Not -Match 'set -'
    }
}

Describe 'Bucket permissions' {
    It '<User> <Method> <Path> -> <Code>' -ForEach @(
        # read: list and download only
        @{ User = 'reader'; Method = 'GET';    Path = '/photos/seed.txt';     Code = 200 }
        @{ User = 'reader'; Method = 'GET';    Path = '/photos?list-type=2';  Code = 200 }
        @{ User = 'reader'; Method = 'PUT';    Path = '/photos/r.txt';        Code = 403 }
        @{ User = 'reader'; Method = 'DELETE'; Path = '/photos/seed.txt';     Code = 403 }
        @{ User = 'reader'; Method = 'GET';    Path = '/docs/seed.txt';       Code = 403 }
        # write: upload and delete, no download or listing
        @{ User = 'writer'; Method = 'PUT';    Path = '/photos/w.txt';        Code = 200 }
        @{ User = 'writer'; Method = 'GET';    Path = '/photos/seed.txt';     Code = 403 }
        @{ User = 'writer'; Method = 'GET';    Path = '/photos?list-type=2';  Code = 403 }
        @{ User = 'writer'; Method = 'DELETE'; Path = '/photos/w.txt';        Code = 204 }
        @{ User = 'writer'; Method = 'PUT';    Path = '/docs/w.txt';          Code = 403 }
        # readwrite on photos, read on docs
        @{ User = 'rw';     Method = 'PUT';    Path = '/photos/rw.txt';       Code = 200 }
        @{ User = 'rw';     Method = 'GET';    Path = '/photos/rw.txt';       Code = 200 }
        @{ User = 'rw';     Method = 'DELETE'; Path = '/photos/rw.txt';       Code = 204 }
        @{ User = 'rw';     Method = 'GET';    Path = '/docs/seed.txt';       Code = 200 }
        @{ User = 'rw';     Method = 'PUT';    Path = '/docs/rw.txt';         Code = 403 }
        # admin on docs only
        @{ User = 'boss';   Method = 'PUT';    Path = '/docs/b.txt';          Code = 200 }
        @{ User = 'boss';   Method = 'GET';    Path = '/docs/b.txt';          Code = 200 }
        @{ User = 'boss';   Method = 'GET';    Path = '/docs?versioning';     Code = 200 }
        @{ User = 'boss';   Method = 'GET';    Path = '/photos/seed.txt';     Code = 403 }
        @{ User = 'boss';   Method = 'PUT';    Path = '/photos/b.txt';        Code = 403 }
        # no permissions
        @{ User = 'nobody'; Method = 'GET';    Path = '/photos/seed.txt';     Code = 403 }
        @{ User = 'nobody'; Method = 'PUT';    Path = '/photos/n.txt';        Code = 403 }
        @{ User = 'nobody'; Method = 'GET';    Path = '/docs?list-type=2';    Code = 403 }
        # nobody but an admin identity may create buckets
        @{ User = 'boss';   Method = 'PUT';    Path = '/newbucket';           Code = 403 }
        @{ User = 'rw';     Method = 'PUT';    Path = '/newbucket2';          Code = 403 }
        @{ User = 'boss';   Method = 'DELETE'; Path = '/photos';              Code = 403 }
        # admin may not hand out access or lock data: bucket policy, ACLs, object lock
        @{ User = 'boss';   Method = 'PUT';    Path = '/docs?policy';         Code = 403 }
        @{ User = 'boss';   Method = 'DELETE'; Path = '/docs?policy';         Code = 403 }
        @{ User = 'boss';   Method = 'PUT';    Path = '/docs?acl';            Code = 403 }
        @{ User = 'boss';   Method = 'PUT';    Path = '/docs/seed.txt?acl';   Code = 403 }
        @{ User = 'boss';   Method = 'PUT';    Path = '/docs?object-lock';    Code = 403 }
        @{ User = 'boss';   Method = 'PUT';    Path = '/docs/seed.txt?retention'; Code = 403 }
        @{ User = 'boss';   Method = 'PUT';    Path = '/docs/seed.txt?legal-hold'; Code = 403 }
        @{ User = 'boss';   Method = 'DELETE'; Path = '/docs?publicAccessBlock'; Code = 403 }
        @{ User = 'boss';   Method = 'PUT';    Path = '/docs?ownershipControls'; Code = 403 }
        # nor lift the operator's quota
        @{ User = 'boss';   Method = 'PUT';    Path = '/docs?seaweedfs-quota'; Code = 403 }
        # a drop box user does not see other uploads in progress
        @{ User = 'writer'; Method = 'GET';    Path = '/photos?uploads';      Code = 403 }
    ) {
        $body = switch -Wildcard ($Path) {
            '*?policy' { '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":"*","Action":"s3:GetObject","Resource":"arn:aws:s3:::docs/*"}]}' }
            '*?object-lock' { '<ObjectLockConfiguration><ObjectLockEnabled>Enabled</ObjectLockEnabled><Rule><DefaultRetention><Mode>COMPLIANCE</Mode><Years>50</Years></DefaultRetention></Rule></ObjectLockConfiguration>' }
            '*?retention' { '<Retention><Mode>COMPLIANCE</Mode><RetainUntilDate>2076-01-01T00:00:00Z</RetainUntilDate></Retention>' }
            '*?legal-hold' { '<LegalHold><Status>ON</Status></LegalHold>' }
            '*?acl' { '<AccessControlPolicy><AccessControlList><Grant><Grantee xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xsi:type="Group"><URI>http://acs.amazonaws.com/groups/global/AllUsers</URI></Grantee><Permission>READ</Permission></Grant></AccessControlList></AccessControlPolicy>' }
            default { "body-$User" }
        }
        $r = Invoke-S3 -Keys $K[$User] -Method $Method -Path $Path -Body $body
        $r.Code | Should -Be $Code
        if ($Code -eq 403) { $r.Body | Should -Not -Match 'seed-' }
    }

    It 'lets a bucket admin change <Setting>' -ForEach @(
        @{ Setting = 'versioning'; Body = '<VersioningConfiguration><Status>Enabled</Status></VersioningConfiguration>' }
        @{ Setting = 'lifecycle'; Body = '<LifecycleConfiguration><Rule><ID>tmp</ID><Filter><Prefix>tmp/</Prefix></Filter><Status>Enabled</Status><Expiration><Days>7</Days></Expiration></Rule></LifecycleConfiguration>' }
        @{ Setting = 'cors'; Body = '<CORSConfiguration><CORSRule><AllowedOrigin>https://example.com</AllowedOrigin><AllowedMethod>GET</AllowedMethod></CORSRule></CORSConfiguration>' }
        @{ Setting = 'tagging'; Body = '<Tagging><TagSet><Tag><Key>team</Key><Value>docs</Value></Tag></TagSet></Tagging>' }
    ) {
        $md5 = [Convert]::ToBase64String([Security.Cryptography.MD5]::HashData([Text.Encoding]::UTF8.GetBytes($Body)))
        $r = Invoke-S3 -Keys $K.boss -Method PUT -Path "/docs?$Setting" -Body $Body -Headers "Content-MD5: $md5"
        $r.Code | Should -BeIn @(200, 204) -Because $r.Body
        (Invoke-S3 -Keys $K.rw -Method PUT -Path "/photos?$Setting" -Body $Body -Headers "Content-MD5: $md5").Code |
            Should -Be 403   # readwrite is not admin
    }

    It 'lets a reader get object attributes (checksum checks)' {
        $r = Invoke-S3 -Keys $K.reader -Path '/photos/seed.txt?attributes' -Headers 'x-amz-object-attributes: ObjectSize'
        $r.Code | Should -Be 200 -Because $r.Body
        $r.Body | Should -Match '<ObjectSize>10</ObjectSize>'
    }

    It 'refuses uploads that set an ACL (<Header>)' -ForEach @(
        @{ Header = 'x-amz-acl: private' }, @{ Header = 'x-amz-acl: public-read' }
    ) {
        (Invoke-S3 -Keys $K.rw -Method PUT -Path '/photos/acl.txt' -Body 'x' -Headers $Header).Code | Should -Be 403
        (Invoke-S3 -Keys $null -Path '/photos/acl.txt').Code | Should -Be 403
    }

    It 'refuses copying from a bucket the user cannot read' {
        $r = Invoke-S3 -Keys $K.writer -Method PUT -Path '/photos/stolen.txt' -Headers 'x-amz-copy-source: /docs/seed.txt'
        $r.Code | Should -Be 403
        (Invoke-S3 -Keys $K.rw -Path '/photos/stolen.txt').Code | Should -Be 404
    }

    It 'refuses a copy that sets a public ACL' {
        $r = Invoke-S3 -Keys $K.rw -Method PUT -Path '/photos/copy-public.txt' `
            -Headers 'x-amz-copy-source: /photos/seed.txt', 'x-amz-acl: public-read'
        $r.Code | Should -Be 403
        (Invoke-S3 -Keys $null -Path '/photos/copy-public.txt').Code | Should -Be 403
    }

    It 'refuses multipart uploads that set an ACL (<User>, <Option>)' -ForEach @(
        foreach ($u in @(@{ User = 'writer'; Bucket = 'photos' }, @{ User = 'rw'; Bucket = 'photos' }, @{ User = 'boss'; Bucket = 'docs' })) {
            foreach ($o in @(
                    @{ Option = '--acl public-read' }
                    @{ Option = '--grant-read uri="http://acs.amazonaws.com/groups/global/AllUsers"' }
                    @{ Option = '--grant-full-control uri="http://acs.amazonaws.com/groups/global/AllUsers"' })) {
                @{ User = $u.User; Bucket = $u.Bucket; Option = $o.Option }
            }
        }
    ) {
        $uk = $K[$User]
        $key = 'mpu-acl-' + [guid]::NewGuid().ToString('N').Substring(0, 6)
        $flag, $value = $Option -split ' ', 2
        $out = docker exec -e "AWS_ACCESS_KEY_ID=$($uk.AccessKey)" -e "AWS_SECRET_ACCESS_KEY=$($uk.SecretKey)" `
            -e AWS_DEFAULT_REGION=us-east-1 $Aws aws --endpoint-url "http://${Server}:8333" `
            s3api create-multipart-upload --bucket $Bucket --key $key $flag $value 2>&1
        $LASTEXITCODE | Should -Not -Be 0 -Because ($out -join "`n")
        ($out -join "`n") | Should -Match 'AccessDenied'
        (Invoke-S3 -Keys $null -Path "/$Bucket/$key").Code | Should -Be 403
    }

    It 'still allows multipart uploads without an ACL' {
        $uk = $K.writer
        $out = docker exec -e "AWS_ACCESS_KEY_ID=$($uk.AccessKey)" -e "AWS_SECRET_ACCESS_KEY=$($uk.SecretKey)" `
            -e AWS_DEFAULT_REGION=us-east-1 $Aws aws --endpoint-url "http://${Server}:8333" `
            s3api create-multipart-upload --bucket photos --key mpu-plain 2>&1
        $LASTEXITCODE | Should -Be 0 -Because ($out -join "`n")
    }

    It 'lists only the buckets <User> may use' -ForEach @(
        @{ User = 'reader'; Expected = @('photos') }
        @{ User = 'writer'; Expected = @() }            # write-only buckets are not listed
        @{ User = 'rw';     Expected = @('docs', 'photos') }
        @{ User = 'boss';   Expected = @('docs') }
        @{ User = 'nobody'; Expected = @() }
    ) {
        @(Get-Bucket-Names $K[$User]) | Should -Be $Expected
    }

    It 'refuses anonymous <Method> <Path>' -ForEach @(
        @{ Method = 'GET'; Path = '/' }
        @{ Method = 'GET'; Path = '/photos/seed.txt' }
        @{ Method = 'GET'; Path = '/photos?list-type=2' }
        @{ Method = 'PUT'; Path = '/photos/anon.txt' }
    ) {
        $r = Invoke-S3 -Keys $null -Method $Method -Path $Path -Body 'anon'
        $r.Code | Should -Be 403
        $r.Body | Should -Not -Match 'seed-'
    }

    It 'refuses a wrong secret key' {
        $bad = [pscustomobject]@{ AccessKey = $K.reader.AccessKey; SecretKey = 'wrong-secret-key-123456' }
        (Invoke-S3 -Keys $bad -Path '/photos/seed.txt').Code | Should -Be 403
    }

    It 'refuses an unknown access key' {
        $bad = [pscustomobject]@{ AccessKey = 'AAAAAAAAAAAAAAAAAAAA'; SecretKey = $K.reader.SecretKey }
        (Invoke-S3 -Keys $bad -Path '/photos/seed.txt').Code | Should -Be 403
    }

    It 'refuses path tricks: <Path>' -ForEach @(
        @{ Path = '/photos/../docs/seed.txt' }
        @{ Path = '/photos/%2e%2e/docs/seed.txt' }
        @{ Path = '/photos/..%2fdocs/seed.txt' }
        @{ Path = '/buckets/docs/seed.txt' }
    ) {
        $r = Invoke-S3 -Keys $K.reader -Path $Path
        $r.Body | Should -Not -Match 'seed-doc'
    }

    It 'allows multipart uploads with <User> (<Perm>)' -ForEach @(
        @{ User = 'rw'; Perm = 'readwrite' }
        @{ User = 'writer'; Perm = 'write' }
    ) {
        $uk = $K[$User]   # not $k: PowerShell names are case-insensitive ($k is $K)
        $out = docker exec -e "AWS_ACCESS_KEY_ID=$($uk.AccessKey)" -e "AWS_SECRET_ACCESS_KEY=$($uk.SecretKey)" `
            -e AWS_DEFAULT_REGION=us-east-1 $Aws sh -c @"
head -c 12582912 /dev/urandom > /tmp/big.bin &&
aws configure set default.s3.multipart_threshold 5MB &&
aws configure set default.s3.multipart_chunksize 5MB &&
aws --endpoint-url http://${Server}:8333 s3 cp /tmp/big.bin s3://photos/big-$User.bin --only-show-errors
"@ 2>&1
        $LASTEXITCODE | Should -Be 0 -Because ($out -join "`n")
        $rk = $K.rw
        $head = docker exec -e "AWS_ACCESS_KEY_ID=$($rk.AccessKey)" -e "AWS_SECRET_ACCESS_KEY=$($rk.SecretKey)" `
            -e AWS_DEFAULT_REGION=us-east-1 $Aws aws --endpoint-url "http://${Server}:8333" `
            s3api head-object --bucket photos --key "big-$User.bin" 2>&1
        ($head -join "`n") | Should -Match '"ContentLength": 12582912'
    }
}

Describe 'Permission changes' {
    BeforeAll {
        Add-Bucket changes
        $script:CK = Add-S3User changer '-'
        Wait-S3Status -Keys $K.rw -Method PUT -Path '/photos/c.txt' -Body 'x' -Expected 200 | Out-Null
    }

    It 'grant read takes effect' {
        (Invoke-S3User -Arguments grant, changer, photos, read).Output | Should -Match 'changer access=photos:read'
        (Wait-S3Status -Keys $CK -Path '/photos/seed.txt' -Expected 200).Code | Should -Be 200
        (Invoke-S3 -Keys $CK -Method PUT -Path '/photos/c2.txt' -Body 'x').Code | Should -Be 403
    }

    It 'grant readwrite replaces read on the same bucket' {
        (Invoke-S3User -Arguments grant, changer, photos, readwrite).Output | Should -Match 'changer access=photos:readwrite$'
        (Wait-S3Status -Keys $CK -Method PUT -Path '/photos/c2.txt' -Body 'x' -Expected 200).Code | Should -Be 200
    }

    It 'access replaces all permissions' {
        (Invoke-S3User -Arguments access, changer, 'changes:write').Output | Should -Match 'changer access=changes:write$'
        (Wait-S3Status -Keys $CK -Path '/photos/seed.txt' -Expected 403).Code | Should -Be 403
        (Wait-S3Status -Keys $CK -Method PUT -Path '/changes/x.txt' -Body 'x' -Expected 200).Code | Should -Be 200
    }

    It 'revoke removes the permission' {
        (Invoke-S3User -Arguments revoke, changer, changes).Output | Should -Match 'changer access=-$'
        (Wait-S3Status -Keys $CK -Method PUT -Path '/changes/y.txt' -Body 'x' -Expected 403).Code | Should -Be 403
    }

    It 'refuses to revoke a permission the user does not have' {
        $r = Invoke-S3User -Arguments revoke, changer, photos
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'no permission on photos'
    }

    It 'leaves other users alone' {
        (Invoke-S3 -Keys $K.reader -Path '/photos/seed.txt').Code | Should -Be 200
    }
}

Describe 'Key rotation' {
    BeforeAll {
        $script:Old = Add-S3User rotator 'photos:read'
        Wait-S3Status -Keys $Old -Path '/photos/seed.txt' -Expected 200 | Out-Null
        $script:NewSecret = New-TestSecret
        $script:Rot = Invoke-S3User -Arguments passwd, rotator -Stdin $NewSecret
    }

    It 'replaces the keys' {
        $Rot.ExitCode | Should -Be 0 -Because $Rot.Output
        $Rot.Output | Should -Match 'keys replaced for rotator'
        (Get-Keys $Rot.Output).SecretKey | Should -Be $NewSecret
    }

    It 'refuses the old keys' {
        (Wait-S3Status -Keys $Old -Path '/photos/seed.txt' -Expected 403).Code | Should -Be 403
    }

    It 'accepts the new keys with the same permissions' {
        $new = Get-Keys $Rot.Output
        (Wait-S3Status -Keys $new -Path '/photos/seed.txt' -Expected 200).Body | Should -Be 'seed-photo'
        (Invoke-S3 -Keys $new -Method PUT -Path '/photos/rot.txt' -Body 'x').Code | Should -Be 403
    }

    It 'also removes old keys with characters s3-user does not generate' {
        $odd = [pscustomobject]@{ AccessKey = 'odd-key_1.x'; SecretKey = New-TestSecret }
        Invoke-WeedShell "s3.accesskey.create -user rotator -access_key $($odd.AccessKey) -secret_key $($odd.SecretKey)" | Out-Null
        (Wait-S3Status -Keys $odd -Path '/photos/seed.txt' -Expected 200).Code | Should -Be 200
        (Invoke-S3User -Arguments passwd, rotator).ExitCode | Should -Be 0
        (Wait-S3Status -Keys $odd -Path '/photos/seed.txt' -Expected 403).Code | Should -Be 403
        Invoke-WeedShell 's3.user.show -name rotator' | Should -Not -Match 'odd-key_1'
    }

    It 'generates new keys when none are given' {
        $r = Invoke-S3User -Arguments passwd, rotator
        $r.ExitCode | Should -Be 0
        $gen = Get-Keys $r.Output
        $gen.SecretKey | Should -Match '^[A-Za-z0-9]{40}$'
        (Wait-S3Status -Keys $gen -Path '/photos/seed.txt' -Expected 200).Code | Should -Be 200
        (Wait-S3Status -Keys (Get-Keys $Rot.Output) -Path '/photos/seed.txt' -Expected 403).Code | Should -Be 403
    }
}

Describe 'Disable and enable' {
    BeforeAll {
        $script:DK = Add-S3User toggler 'photos:read'
        Wait-S3Status -Keys $DK -Path '/photos/seed.txt' -Expected 200 | Out-Null
    }

    It 'disable blocks the keys' {
        (Invoke-S3User -Arguments disable, toggler).ExitCode | Should -Be 0
        (Wait-S3Status -Keys $DK -Path '/photos/seed.txt' -Expected 403).Code | Should -Be 403
        (Invoke-S3User -Arguments list).Output | Should -Match '(?m)^toggler\s+disabled\s+photos:read$'
    }

    It 'enable restores access' {
        (Invoke-S3User -Arguments enable, toggler).ExitCode | Should -Be 0
        (Wait-S3Status -Keys $DK -Path '/photos/seed.txt' -Expected 200).Code | Should -Be 200
    }
}

Describe 'User deletion' {
    BeforeAll {
        $script:XK = Add-S3User leaver 'photos:readwrite'
        Wait-S3Status -Keys $XK -Method PUT -Path '/photos/leaver.txt' -Body 'left' -Expected 200 | Out-Null
        $script:Del = Invoke-S3User -Arguments del, leaver
    }

    It 'deletes the user' {
        $Del.ExitCode | Should -Be 0
        (Invoke-S3User -Arguments list).Output | Should -Not -Match '(?m)^leaver\s'
        (Invoke-S3User -Arguments bucket, list).Output | Should -Not -Match 'leaver:'
    }

    It 'refuses the deleted user''s keys' {
        (Wait-S3Status -Keys $XK -Path '/photos/seed.txt' -Expected 403).Code | Should -Be 403
    }

    It 'keeps the objects it uploaded' {
        (Invoke-S3 -Keys $K.rw -Path '/photos/leaver.txt').Body | Should -Be 'left'
    }

    It 'gives a re-added user no old permissions' {
        $again = Add-S3User leaver '-'
        Start-Sleep -Seconds 2
        (Invoke-S3 -Keys $again -Path '/photos/seed.txt').Code | Should -Be 403
        (Invoke-S3User -Arguments list).Output | Should -Match '(?m)^leaver\s+enabled\s+-$'
    }
}

Describe 'Bucket deletion' {
    BeforeAll {
        Add-Bucket doomed
        Add-Bucket emptyone
        $script:BK = Add-S3User doomer 'doomed:readwrite,photos:read'
        Wait-S3Status -Keys $BK -Method PUT -Path '/doomed/x.txt' -Body 'doomed-data' -Expected 200 | Out-Null
    }

    It 'deletes an empty bucket' {
        (Invoke-S3User -Arguments bucket, del, emptyone).ExitCode | Should -Be 0
        (Invoke-S3User -Arguments bucket, list).Output | Should -Not -Match '(?m)^emptyone\s'
    }

    It 'refuses to delete a bucket with objects' {
        $r = Invoke-S3User -Arguments bucket, del, doomed
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'not empty'
        (Invoke-S3 -Keys $BK -Path '/doomed/x.txt').Body | Should -Be 'doomed-data'
    }

    It 'refuses to delete a bucket that only holds an unfinished multipart upload' {
        Add-Bucket mpu-only
        Invoke-S3User -Arguments grant, rw, mpu-only, readwrite | Out-Null
        $rk = $K.rw
        $deadline = (Get-Date).AddSeconds(15)
        do {
            $out = docker exec -e "AWS_ACCESS_KEY_ID=$($rk.AccessKey)" -e "AWS_SECRET_ACCESS_KEY=$($rk.SecretKey)" `
                -e AWS_DEFAULT_REGION=us-east-1 $Aws aws --endpoint-url "http://${Server}:8333" `
                s3api create-multipart-upload --bucket mpu-only --key half.bin 2>&1
            if ($LASTEXITCODE -eq 0) { break }
            Start-Sleep -Milliseconds 500
        } while ((Get-Date) -lt $deadline)
        $LASTEXITCODE | Should -Be 0 -Because ($out -join "`n")
        $r = Invoke-S3User -Arguments bucket, del, mpu-only
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'not empty'
    }

    It 'deletes a bucket whose objects are all gone (empty folders left behind)' {
        Add-Bucket emptied
        Invoke-S3User -Arguments grant, rw, emptied, readwrite | Out-Null
        $rk = $K.rw
        Wait-S3Status -Keys $rk -Method PUT -Path '/emptied/a/b/s.txt' -Body 'x' -Expected 200 | Out-Null
        $out = docker exec -e "AWS_ACCESS_KEY_ID=$($rk.AccessKey)" -e "AWS_SECRET_ACCESS_KEY=$($rk.SecretKey)" `
            -e AWS_DEFAULT_REGION=us-east-1 $Aws sh -c @"
head -c 12582912 /dev/urandom > /tmp/e.bin &&
aws configure set default.s3.multipart_threshold 5MB &&
aws --endpoint-url http://${Server}:8333 s3 cp /tmp/e.bin s3://emptied/dir/big.bin --only-show-errors &&
aws --endpoint-url http://${Server}:8333 s3 rm s3://emptied/dir/big.bin --only-show-errors
"@ 2>&1
        $LASTEXITCODE | Should -Be 0 -Because ($out -join "`n")
        (Invoke-S3 -Keys $rk -Method DELETE -Path '/emptied/a/b/s.txt').Code | Should -Be 204
        $r = Invoke-S3User -Arguments bucket, del, emptied
        $r.ExitCode | Should -Be 0 -Because $r.Output
    }

    It 'refuses to delete a bucket holding only an empty object in a folder' {
        Add-Bucket zerobyte
        Invoke-S3User -Arguments grant, rw, zerobyte, readwrite | Out-Null
        Wait-S3Status -Keys $K.rw -Method PUT -Path '/zerobyte/deep/er/empty.txt' -Body '' -Expected 200 | Out-Null
        $r = Invoke-S3User -Arguments bucket, del, zerobyte
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'not empty'
    }

    It 'refuses an unknown option or bucket' {
        (Invoke-S3User -Arguments bucket, del, doomed, --yes).ExitCode | Should -Be 2
        (Invoke-S3User -Arguments bucket, del, nosuchbucket).Output | Should -Match 'not found'
    }

    It 'clears permissions left on the name of a bucket that is already gone' {
        Add-Bucket halfgone
        Add-S3User halfuser 'halfgone:read,photos:read' | Out-Null
        Invoke-WeedShell 's3.bucket.delete -name halfgone' | Out-Null   # e.g. an interrupted bucket del
        $r = Invoke-S3User -Arguments bucket, del, halfgone
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'bucket halfgone not found \(cleared any permissions left on that name\)'
        (Invoke-S3User -Arguments list).Output | Should -Match '(?m)^halfuser\s+enabled\s+photos:read$'
    }

    It 'deletes it with --force and removes it from users'' permissions' {
        $r = Invoke-S3User -Arguments bucket, del, doomed, --force
        $r.ExitCode | Should -Be 0 -Because $r.Output
        (Invoke-S3User -Arguments list).Output | Should -Match '(?m)^doomer\s+enabled\s+photos:read$'
    }

    It 'does not hand old permissions to a new bucket with the same name' {
        Add-Bucket doomed
        Start-Sleep -Seconds 2
        (Invoke-S3 -Keys $BK -Method PUT -Path '/doomed/y.txt' -Body 'x').Code | Should -Be 403
        (Invoke-S3 -Keys $BK -Path '/doomed/x.txt').Body | Should -Not -Match 'doomed-data'
    }
}

Describe 'Changes made outside s3-user' {
    BeforeAll {
        Add-Bucket oob-a
        Add-Bucket oob-b
        Add-Bucket oob-c
    }

    It 'does not revive the permissions of a user deleted elsewhere' {
        Add-S3User ghost 'oob-a:write' | Out-Null
        Invoke-WeedShell 's3.user.delete -name ghost' | Out-Null    # its policy stays behind
        $again = Add-S3User ghost '-'
        (Invoke-S3User -Arguments list).Output | Should -Match '(?m)^ghost\s+enabled\s+-$'
        (Invoke-S3User -Arguments bucket, list).Output | Should -Not -Match 'ghost:'
        (Invoke-S3User -Arguments grant, ghost, oob-b, read).Output | Should -Match 'ghost access=oob-b:read$'
        Start-Sleep -Seconds 2
        (Invoke-S3 -Keys $again -Method PUT -Path '/oob-a/ghost.txt' -Body 'x').Code | Should -Be 403
    }

    It 'deletes a bucket even when a deleted user''s policy still names it' {
        Add-S3User phantom 'oob-c:write' | Out-Null
        Add-S3User keeper 'oob-c:read,oob-b:read' | Out-Null
        Invoke-WeedShell 's3.user.delete -name phantom' | Out-Null
        $r = Invoke-S3User -Arguments bucket, del, oob-c
        $r.ExitCode | Should -Be 0 -Because $r.Output
        (Invoke-S3User -Arguments list).Output | Should -Match '(?m)^keeper\s+enabled\s+oob-b:read$'
        Invoke-WeedShell 's3.policy -list' | Should -Not -Match 'Name: s3-user-phantom'
    }

    It 'lets a bucket admin manage the bucket''s contents but not delete or re-create it' {
        Add-Bucket oob-own
        $bk = Add-S3User bucketboss 'oob-own:admin'
        (Wait-S3Status -Keys $bk -Method PUT -Path '/oob-own/x.txt' -Body 'x' -Expected 200).Code | Should -Be 200
        (Invoke-S3 -Keys $bk -Method DELETE -Path '/oob-own/x.txt').Code | Should -Be 204
        (Invoke-S3 -Keys $bk -Method DELETE -Path '/oob-own').Code | Should -Be 403   # empty, so only the policy stops it
        (Invoke-S3User -Arguments bucket, list).Output | Should -Match '(?m)^oob-own\s'
        Invoke-WeedShell 's3.bucket.delete -name oob-own' | Out-Null               # deleted elsewhere
        Start-Sleep -Seconds 2
        (Invoke-S3 -Keys $bk -Method PUT -Path '/oob-own').Code | Should -Be 403
    }

    It 'drops grants on buckets deleted elsewhere when permissions change' {
        # bucketboss still has oob-own:admin, but oob-own is gone.
        $r = Invoke-S3User -Arguments grant, bucketboss, oob-b, read
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'bucketboss access=oob-b:read$'
    }

    It 'gives a re-created bucket no access left over from before' {
        $lk = Add-S3User leftover 'oob-a:readwrite'
        Wait-S3Status -Keys $lk -Method PUT -Path '/oob-a/x.txt' -Body 'old' -Expected 200 | Out-Null
        Invoke-WeedShell 's3.bucket.delete -name oob-a' | Out-Null                 # e.g. in the admin UI
        Add-Bucket oob-a
        (Invoke-S3User -Arguments list).Output | Should -Match '(?m)^leftover\s+enabled\s+-$'
        Start-Sleep -Seconds 2
        (Invoke-S3 -Keys $lk -Method PUT -Path '/oob-a/y.txt' -Body 'x').Code | Should -Be 403
    }
}

Describe 'Authentication with no users' {
    BeforeAll {
        # A second, empty pod: SeaweedFS turns authentication off when it knows no identities,
        # unless it has a config file. This is the state of a fresh install, and of one whose last
        # user was deleted, after a restart.
        $script:Bare = "$Id-bare"; $Extra.Add($Bare)
        $script:BareS3 = "$Id-bare-s3"; $Extra.Add($BareS3)
        docker run -d --name $Bare --network $Id @Hardening --env-file $envFile $Image seaweedfs-start server | Out-Null
        docker run -d --name $BareS3 --network "container:$Bare" @Hardening --env-file $envFile $Image seaweedfs-start s3 | Out-Null
        Wait-Url 'http://127.0.0.1:8888/healthz' $Bare
        Wait-Url 'http://127.0.0.1:8333/healthz' $BareS3
        Invoke-S3User -Arguments bucket, add, existing | Out-Null   # (on the main pod; harmless)
        docker exec $Bare s3-user bucket add existing | Out-Null
    }

    It 'refuses anonymous <Method> <Path>' -ForEach @(
        @{ Method = 'GET'; Path = '/' }
        @{ Method = 'PUT'; Path = '/anon-bucket' }
        @{ Method = 'PUT'; Path = '/existing/anon.txt' }
        @{ Method = 'GET'; Path = '/existing?list-type=2' }
    ) {
        (Invoke-S3 -Keys $null -Method $Method -Path $Path -Body 'x' -Base "http://${Bare}:8333").Code | Should -Be 403
        docker exec $Bare s3-user bucket list | Should -Not -Match 'anon-bucket'
    }

    It 'still accepts users added later' {
        $out = docker exec $Bare s3-user add late 'existing:readwrite' 2>&1
        $keys = Get-Keys ($out -join "`n")
        $deadline = (Get-Date).AddSeconds(15)
        do {
            $r = Invoke-S3 -Keys $keys -Method PUT -Path '/existing/late.txt' -Body 'late' -Base "http://${Bare}:8333"
            if ($r.Code -eq 200) { break }
            Start-Sleep -Milliseconds 500
        } while ((Get-Date) -lt $deadline)
        $r.Code | Should -Be 200
    }
}

Describe 'Service accounts' {
    BeforeAll {
        # Made outside s3-user (admin UI / weed shell): extra keys acting with the user's permissions.
        function New-ServiceAccount([string]$User) {
            $out = (Invoke-WeedShell "s3.serviceaccount.create -user $User") -join "`n"
            $ak = if ($out -match '(?m)^Access Key:\s+(\S+)') { $Matches[1] } else { throw "no key: $out" }
            $sk = if ($out -match '(?m)^Secret Key:\s+(\S+)') { $Matches[1] } else { throw "no secret: $out" }
            [pscustomobject]@{ AccessKey = $ak; SecretKey = $sk }
        }
        Add-Bucket sa-bucket
        Add-S3User saowner 'sa-bucket:readwrite' | Out-Null
        $script:Sa1 = New-ServiceAccount saowner
        Wait-S3Status -Keys $Sa1 -Method PUT -Path '/sa-bucket/x.txt' -Body 'x' -Expected 200 | Out-Null
    }

    It 'counts them in list' {
        (Invoke-S3User -Arguments list).Output | Should -Match '(?m)^saowner\s+enabled\s+sa-bucket:readwrite \(\+1 service accounts\)$'
    }

    It 'disable blocks them too' {
        (Invoke-S3User -Arguments disable, saowner).ExitCode | Should -Be 0
        (Wait-S3Status -Keys $Sa1 -Path '/sa-bucket/x.txt' -Expected 403).Code | Should -Be 403
        (Invoke-S3User -Arguments enable, saowner).ExitCode | Should -Be 0
        (Wait-S3Status -Keys $Sa1 -Path '/sa-bucket/x.txt' -Expected 200).Code | Should -Be 200
    }

    It 'passwd removes them' {
        $r = Invoke-S3User -Arguments passwd, saowner
        $r.Output | Should -Match 'removed 1 service account'
        (Wait-S3Status -Keys $Sa1 -Path '/sa-bucket/x.txt' -Expected 403).Code | Should -Be 403
    }

    It 'del removes them, and a re-added user does not get them back' {
        $sa2 = New-ServiceAccount saowner
        (Wait-S3Status -Keys $sa2 -Path '/sa-bucket/x.txt' -Expected 200).Code | Should -Be 200
        (Invoke-S3User -Arguments del, saowner).ExitCode | Should -Be 0
        Invoke-WeedShell 's3.serviceaccount.list' | Should -Not -Match '\ssaowner\s'
        Add-S3User saowner 'sa-bucket:read' | Out-Null
        Start-Sleep -Seconds 2
        (Invoke-S3 -Keys $sa2 -Path '/sa-bucket/x.txt').Code | Should -Be 403
    }

    It 'add removes ones left behind by a user deleted elsewhere' {
        Add-S3User saghost 'sa-bucket:read' | Out-Null
        $sa3 = New-ServiceAccount saghost
        (Wait-S3Status -Keys $sa3 -Path '/sa-bucket/x.txt' -Expected 200).Code | Should -Be 200
        Invoke-WeedShell 's3.user.delete -name saghost' | Out-Null
        Add-S3User saghost 'sa-bucket:read' | Out-Null
        Start-Sleep -Seconds 2
        (Invoke-S3 -Keys $sa3 -Path '/sa-bucket/x.txt').Code | Should -Be 403
    }
}

Describe 'Public access set elsewhere' {
    BeforeAll {
        Add-Bucket pub-reuse
        $script:PubKeys = Add-S3User pubwriter 'pub-reuse:readwrite'
        Wait-S3Status -Keys $PubKeys -Method PUT -Path '/pub-reuse/p.txt' -Body 'public-data' -Expected 200 | Out-Null
        Invoke-WeedShell 's3.anonymous.set -bucket pub-reuse -access Read,List' | Out-Null   # e.g. in the admin UI
        Wait-S3Status -Keys $null -Path '/pub-reuse/p.txt' -Expected 200 | Out-Null
    }

    It 'shows it in bucket list and list' {
        (Invoke-S3User -Arguments bucket, list).Output | Should -Match '(?m)^pub-reuse\s+\S+\s+PUBLIC\(List,Read\),pubwriter:readwrite$'
        (Invoke-S3User -Arguments list).Output | Should -Match '(?m)^anonymous\s+\S+\s+pub-reuse:PUBLIC\(List,Read\)'
    }

    It 'is removed when the bucket is deleted and created again' {
        (Invoke-S3User -Arguments bucket, del, pub-reuse, --force).ExitCode | Should -Be 0
        Add-Bucket pub-reuse
        Wait-S3Status -Keys $PubKeys -Path '/pub-reuse/p.txt' -Expected 403 | Out-Null
        (Invoke-S3 -Keys $null -Path '/pub-reuse?list-type=2').Code | Should -Be 403
        (Invoke-S3 -Keys $null -Path '/pub-reuse/p.txt').Code | Should -Be 403
        (Invoke-S3User -Arguments bucket, list).Output | Should -Match '(?m)^pub-reuse\s+\S+\s+-$'
    }

    It 'is removed by bucket add even when the bucket was deleted elsewhere' {
        Add-Bucket pub-other
        Invoke-WeedShell 's3.anonymous.set -bucket pub-other -access Read,List' | Out-Null
        Invoke-WeedShell 's3.bucket.delete -name pub-other' | Out-Null
        Add-Bucket pub-other
        Start-Sleep -Seconds 2
        (Invoke-S3 -Keys $null -Path '/pub-other?list-type=2').Code | Should -Be 403
        Invoke-WeedShell 's3.anonymous.list' | Should -Not -Match 'pub-other'
    }

    It 'leaves the anonymous row out of list once nothing is public' {
        (Invoke-S3User -Arguments list).Output | Should -Not -Match '(?m)^anonymous'
    }

    It 'shows a policy attached to anonymous in list and bucket list' {
        Add-Bucket pub-pol
        try { Invoke-WeedShell 's3.user.create -name anonymous' | Out-Null } catch { }   # may exist
        '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":["s3:GetObject","s3:ListBucket"],"Resource":["arn:aws:s3:::pub-pol","arn:aws:s3:::pub-pol/*"]}]}' |
            docker exec -i $Server sh -c 'cat > /tmp/anon-pol.json'
        Invoke-WeedShell 's3.policy -put -name anon-pol -file /tmp/anon-pol.json' | Out-Null
        Invoke-WeedShell 's3.policy.attach -user anonymous -policy anon-pol' | Out-Null
        try {
            (Invoke-S3User -Arguments list).Output | Should -Match '(?m)^anonymous\s+\S+\s+- \(\+1 other policies\)'
            (Invoke-S3User -Arguments bucket, list).Output | Should -Match '(?m)^pub-pol\s+\S+\s+PUBLIC\(anonymous policy\)$'
            (Invoke-S3User -Arguments bucket, list).Output | Should -Match '(?m)^photos\s+\S+\s+(?!PUBLIC)'
        } finally {
            Invoke-WeedShell 's3.policy.detach -user anonymous -policy anon-pol' | Out-Null
        }
    }

    It 'refuses a new bucket that a policy attached to anonymous would make public' {
        try { Invoke-WeedShell 's3.user.create -name anonymous' | Out-Null } catch { }   # may exist
        '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":["s3:GetObject","s3:PutObject"],"Resource":"arn:aws:s3:::*"}]}' |
            docker exec -i $Server sh -c 'cat > /tmp/anon-all.json'
        Invoke-WeedShell 's3.policy -put -name anon-all -file /tmp/anon-all.json' | Out-Null
        Invoke-WeedShell 's3.policy.attach -user anonymous -policy anon-all' | Out-Null
        try {
            $r = Invoke-S3User -Arguments bucket, add, pub-anonpol
            $r.ExitCode | Should -Be 1
            $r.Output | Should -Match 'a policy attached to anonymous \(public\) allows a bucket named pub-anonpol'
        } finally {
            Invoke-WeedShell 's3.policy.detach -user anonymous -policy anon-all' | Out-Null
        }
    }

    It 'treats a policy on anonymous with an empty Resource as covering every bucket' {
        try { Invoke-WeedShell 's3.user.create -name anonymous' | Out-Null } catch { }   # may exist
        '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":["s3:GetObject"],"Resource":""}]}' |
            docker exec -i $Server sh -c 'cat > /tmp/anon-empty.json'
        Invoke-WeedShell 's3.policy -put -name anon-empty -file /tmp/anon-empty.json' | Out-Null
        Invoke-WeedShell 's3.policy.attach -user anonymous -policy anon-empty' | Out-Null
        try {
            (Invoke-S3User -Arguments bucket, list).Output | Should -Match '(?m)^photos\s+\S+\s+PUBLIC\(anonymous policy\)'
            (Invoke-S3User -Arguments bucket, add, pub-empty).ExitCode | Should -Be 1
        } finally {
            Invoke-WeedShell 's3.policy.detach -user anonymous -policy anon-empty' | Out-Null
        }
    }

    It 'shows anonymous access to a path in a bucket and refuses a new bucket it covers' {
        Invoke-WeedShell 's3.configure -user anonymous -actions Read -buckets pub-path/* -apply' | Out-Null
        try {
            (Invoke-S3User -Arguments list).Output | Should -Match '(?m)^anonymous\s+\S+\s+pub-path/\*:PUBLIC\(Read\)'
            $r = Invoke-S3User -Arguments bucket, add, pub-path
            $r.ExitCode | Should -Be 1
            $r.Output | Should -Match 'anonymous \(public\) Read access'
        } finally {
            Invoke-WeedShell 's3.user.delete -name anonymous' | Out-Null
        }
    }

    It 'treats a wildcard target that can reach into object keys as covering every bucket' {
        # SeaweedFS lets * match "/" too: Read:*.txt makes every .txt object public.
        Invoke-WeedShell 's3.configure -user anonymous -actions Read -buckets *.txt -apply' | Out-Null
        try {
            (Invoke-S3User -Arguments bucket, list).Output | Should -Match '(?m)^photos\s+\S+\s+PUBLIC\(Read\),'
            $r = Invoke-S3User -Arguments bucket, add, pub-txt
            $r.ExitCode | Should -Be 1
            $r.Output | Should -Match 'anonymous \(public\) Read access'
        } finally {
            Invoke-WeedShell 's3.user.delete -name anonymous' | Out-Null
        }
    }

    It 'shows anonymous access for all buckets and refuses new buckets it would make public' {
        # What the admin UI's "Anonymous" user with "All Buckets" scope sets.
        Invoke-WeedShell 's3.configure -user anonymous -actions Read,List -apply' | Out-Null
        try {
            (Invoke-S3User -Arguments list).Output | Should -Match '(?m)^anonymous\s+\S+\s+\*:PUBLIC\(List,Read\)'
            (Invoke-S3User -Arguments bucket, list).Output | Should -Match '(?m)^photos\s+\S+\s+PUBLIC\(List,Read\),'
            $r = Invoke-S3User -Arguments bucket, add, pub-global
            $r.ExitCode | Should -Be 1
            $r.Output | Should -Match 'anonymous \(public\) List,Read access'
            (Invoke-S3User -Arguments bucket, list).Output | Should -Not -Match '(?m)^pub-global\s'
        } finally {
            Invoke-WeedShell 's3.user.delete -name anonymous' | Out-Null
        }
        Add-Bucket pub-global
    }
}

Describe 'Bucket policies set elsewhere' {
    BeforeAll {
        # A user allowed to set bucket policies (as the admin UI can), through a policy made
        # with weed shell.
        Add-Bucket bp-named
        Add-Bucket bp-public
        Add-Bucket bp-canon
        Add-Bucket bp-empty
        $script:BpKeys = Add-S3User bpsetter '-'
        '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":"s3:PutBucketPolicy","Resource":["arn:aws:s3:::bp-named","arn:aws:s3:::bp-public","arn:aws:s3:::bp-canon","arn:aws:s3:::bp-empty"]}]}' |
            docker exec -i $Server sh -c 'cat > /tmp/bp-setter.json'
        Invoke-WeedShell 's3.policy -put -name bp-setter -file /tmp/bp-setter.json' | Out-Null
        Invoke-WeedShell 's3.policy.attach -user bpsetter -policy bp-setter' | Out-Null
        $named = '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"AWS":["arn:aws:iam::000000000000:user/bpsetter","arn:aws:iam::000000000000:user/futureuser","arn:aws:iam::*:user/car*","*:user/dave"]},"Action":"s3:GetObject","Resource":"arn:aws:s3:::bp-named/*"}]}'
        $public = '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":"*","Action":"s3:GetObject","Resource":"arn:aws:s3:::bp-public/*"}]}'
        # Everyone, written another way SeaweedFS accepts.
        $canon = '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"CanonicalUser":"*"},"Action":"s3:GetObject","Resource":"arn:aws:s3:::bp-canon/*"}]}'
        # An empty principal also applies to everyone.
        $empty = '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":"","Action":"s3:GetObject","Resource":"arn:aws:s3:::bp-empty/*"}]}'
        foreach ($p in @(@('/bp-named?policy', $named), @('/bp-public?policy', $public), @('/bp-canon?policy', $canon),
                         @('/bp-empty?policy', $empty))) {
            $r = Wait-S3Status -Keys $BpKeys -Method PUT -Path $p[0] -Body $p[1] -Expected 200, 204
            if ($r.Code -notin 200, 204) { throw "PutBucketPolicy $($p[0]) failed: $($r.Code) $($r.Body)" }
        }
    }

    It 'shows them in bucket list' {
        $out = (Invoke-S3User -Arguments bucket, list).Output
        $out | Should -Match '(?m)^bp-named\s+\S+\s+POLICY$'
        $out | Should -Match '(?m)^bp-public\s+\S+\s+PUBLIC\(policy\)$'
        $out | Should -Match '(?m)^bp-canon\s+\S+\s+PUBLIC\(policy\)$'
        $out | Should -Match '(?m)^bp-empty\s+\S+\s+PUBLIC\(policy\)$'
    }

    It 'shows the users a bucket policy names in list' {
        (Invoke-S3User -Arguments list).Output | Should -Match '(?m)^bpsetter\s+enabled\s+- \(\+1 other policies\) \(\+bucket policy on bp-named\)$'
    }

    It 'refuses to add a user a bucket policy names' {
        $r = Invoke-S3User -Arguments add, futureuser, '-'
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'bucket policy of bp-named grants access to the name futureuser'
        (Invoke-S3User -Arguments list).Output | Should -Not -Match '(?m)^futureuser\s'
    }

    It 'refuses to add a user a bucket policy names through a wildcard' {
        $r = Invoke-S3User -Arguments add, carol, '-'
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'bucket policy of bp-named grants access to the name carol'
        $r = Invoke-S3User -Arguments add, dave, '-'   # matched against the user's whole ARN
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'bucket policy of bp-named grants access to the name dave'
    }

    It 'reminds of them when the user is deleted' {
        $r = Invoke-S3User -Arguments del, bpsetter
        $r.ExitCode | Should -Be 0
        $r.Output | Should -Match 'note: the bucket policy of bp-named still names bpsetter'
    }
}

Describe 'Groups' {
    BeforeAll {
        Add-Bucket grp-bucket
        Add-S3User grouped 'grp-bucket:read' | Out-Null
        Invoke-WeedShell 's3.group.create -name team' | Out-Null
        Invoke-WeedShell 's3.group.add-user -group team -user grouped' | Out-Null
    }

    It 'shows group membership in list' {
        (Invoke-S3User -Arguments list).Output | Should -Match '(?m)^grouped\s+enabled\s+grp-bucket:read \(groups: team\)$'
    }

    It 'del takes the user out of its groups' {
        (Invoke-S3User -Arguments del, grouped).ExitCode | Should -Be 0
        Invoke-WeedShell 's3.group.show -name team' | Should -Not -Match 'grouped'
    }

    It 'add takes a new user out of groups left by a user deleted elsewhere' {
        Add-S3User grouped2 '-' | Out-Null
        Invoke-WeedShell 's3.group.add-user -group team -user grouped2' | Out-Null
        Invoke-WeedShell 's3.user.delete -name grouped2' | Out-Null
        Add-S3User grouped2 '-' | Out-Null
        Invoke-WeedShell 's3.group.show -name team' | Should -Not -Match 'grouped2'
        (Invoke-S3User -Arguments list).Output | Should -Match '(?m)^grouped2\s+enabled\s+-$'
    }
}

Describe 'S3 options' {
    BeforeAll {
        # Third S3 gateway in the pod with a domain name (virtual-host style) and an external URL.
        $script:S3Opt = "$Id-s3opt"; $Extra.Add($S3Opt)
        docker run -d --name $S3Opt --network "container:$Server" @Hardening --env-file $envFile `
            -e SEAWEEDFS_S3_PORT=9555 -e SEAWEEDFS_S3_DOMAIN_NAME=s3.test `
            -e SEAWEEDFS_S3_EXTERNAL_URL=http://s3.test:9555 $Image seaweedfs-start s3 | Out-Null
        Wait-Url 'http://127.0.0.1:9555/healthz' $S3Opt
    }

    It 'starts with the domain name and external URL flags' {
        docker exec $S3Opt sh -c "tr '\0' ' ' < /proc/1/cmdline" |
            Should -Match '-domainName=s3\.test .*-externalUrl=http://s3\.test:9555'
    }

    It 'serves virtual-host style requests' {
        $k = $K.reader
        $out = docker exec $Client curl -sS -m 10 --connect-to "photos.s3.test:9555:${Server}:9555" `
            --aws-sigv4 aws:amz:us-east-1:s3 -u "$($k.AccessKey):$($k.SecretKey)" `
            'http://photos.s3.test:9555/seed.txt' 2>&1
        ($out -join "`n") | Should -Be 'seed-photo'
    }
}

Describe 'TLS' {
    BeforeAll {
        # Second S3 gateway and admin UI in the same pod, on other ports, with the certificate.
        $script:S3Tls = "$Id-s3tls"; $Extra.Add($S3Tls)
        $script:AdminTls = "$Id-admintls"; $Extra.Add($AdminTls)
        docker run -d --name $S3Tls --network "container:$Server" @Hardening --env-file $envFile `
            -e SEAWEEDFS_S3_TLS=true -e SEAWEEDFS_S3_PORT=9443 -v "${Id}-tls:/etc/seaweedfs/tls:ro" `
            $Image seaweedfs-start s3 | Out-Null
        docker run -d --name $AdminTls --network "container:$Server" @Hardening --env-file $envFile `
            -e SEAWEEDFS_ADMIN_TLS=true -e SEAWEEDFS_ADMIN_PORT=12443 -v "${Id}-tls:/etc/seaweedfs/tls:ro" `
            -v "${Id}-data:/data" -v "${Id}-admin:/run/secrets/admin:ro" `
            $Image seaweedfs-start admin | Out-Null
        Wait-Url 'https://127.0.0.1:9443/healthz' $S3Tls
        Wait-Url 'https://127.0.0.1:12443/health' $AdminTls
    }

    It 'serves S3 over HTTPS with the certificate' {
        $r = Invoke-S3 -Keys $K.reader -Path '/photos/seed.txt' -Base "https://${Server}:9443"
        $r.Body | Should -Be 'seed-photo'
        docker exec $Client sh -c "curl -sv -k -o /dev/null https://${Server}:9443/healthz 2>&1 | grep -i 'subject:'" |
            Should -Match "CN=$Server"
    }

    It 'does not answer plain HTTP on the TLS S3 port' {
        $r = Invoke-S3 -Keys $K.reader -Path '/photos/seed.txt' -Base "http://${Server}:9443"
        $r.Body | Should -Not -Match 'seed-photo'
    }

    It 'serves the admin UI over HTTPS behind the login' {
        Test-AdminLogin admin $AdminPassword "https://${Server}:12443" | Should -Be '200'
        docker exec $Client curl -sk -o /dev/null -w '%{http_code}' "https://${Server}:12443/api/cluster/topology" |
            Should -Be '401'
    }

    It 'refuses to start TLS without a certificate' {
        $name = "$Id-s3nocert"; $Extra.Add($name)
        docker run --name $name --network "container:$Server" @Hardening --env-file $envFile `
            -e SEAWEEDFS_S3_TLS=true -e SEAWEEDFS_S3_PORT=9444 $Image seaweedfs-start s3 2>&1 |
            Should -Match 'tls.crt or tls.key is missing'
    }
}

Describe 'Restart' {
    BeforeAll {
        $script:UsersBefore = (Invoke-S3User -Arguments list).Output
        $script:LimitBefore = docker exec $Server cat /data/.volume-size-limit-mb
        # Like a pod restart: every container stops, the server comes back first.
        docker rm -f $Admin $S3 @Extra 2>$null | Out-Null
        $Extra.Clear()
        docker restart $Server | Out-Null
        Start-Sidecars
        Wait-Pod
    }

    It 'keeps users and permissions' {
        (Invoke-S3User -Arguments list).Output | Should -Be $UsersBefore
    }

    It 'keeps objects and keys' {
        (Wait-S3Status -Keys $K.reader -Path '/photos/seed.txt' -Expected 200).Body | Should -Be 'seed-photo'
        (Invoke-S3 -Keys $K.rw -Path '/docs/seed.txt').Body | Should -Be 'seed-doc'
    }

    It 'keeps permissions enforced' {
        (Invoke-S3 -Keys $K.reader -Method PUT -Path '/photos/after.txt' -Body 'x').Code | Should -Be 403
        (Invoke-S3 -Keys $K.nobody -Path '/photos/seed.txt').Code | Should -Be 403
    }

    It 'keeps the volume size limit' {
        docker exec $Server cat /data/.volume-size-limit-mb | Should -Be $LimitBefore
    }

    It 'keeps the admin login working' {
        Test-AdminLogin admin $AdminPassword | Should -Be '200'
    }
}

Describe 'Chart' {
    BeforeAll {
        function Get-Rendered([string[]]$Set = @(), [string]$Values) {
            $a = @('template', 't', "$Root/chart")
            foreach ($s in $Set) { $a += @('--set', $s) }
            if ($Values) { $a += @('-f', $Values) }
            $yaml = helm @a 2>&1
            [pscustomobject]@{ ExitCode = $LASTEXITCODE; Text = ($yaml -join "`n") }
        }
        $script:Default = Get-Rendered
        # Raw text of the one document of this kind.
        function Get-Doc([string]$Text, [string]$Kind) {
            $d = @(($Text -split '(?m)^---\s*$') | Where-Object { $_ -match "(?m)^kind: $Kind\s*$" })
            $d.Count | Should -Be 1 -Because "one $Kind"
            $d[0]
        }
        # The lines indented below the line $Line (matched in full), joined with LF; $null if absent.
        function Get-Block([string]$Doc, [string]$Line) {
            $lines = $Doc -split "`r?`n"
            $i = [array]::IndexOf($lines, $Line)
            if ($i -lt 0) { return $null }
            $ind = $Line.Length - $Line.TrimStart().Length
            $out = foreach ($l in $lines[($i + 1)..($lines.Count - 1)]) {
                if ($l.Trim() -and ($l.Length - $l.TrimStart().Length) -le $ind) { break }
                $l
            }
            ($out -join "`n").TrimEnd()
        }
        function Get-Storage([string[]]$Set = @()) {
            $r = Get-Rendered (@('workload.kind=Singleton') + $Set)
            $r.ExitCode | Should -Be 0 -Because $r.Text
            Get-Block (Get-Doc $r.Text 'Singleton') '  storage:'
        }
        function Format-Expected([string]$s) { ($s -replace "`r", '').TrimEnd() }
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
        # volumeMounts of one container of the workload, as "name path [ro]" lines.
        function Get-Mounts([string]$Doc, [string]$Container) {
            $m = Get-Block (Get-Block $Doc "        - name: $Container") '          volumeMounts:'
            [regex]::Matches("$m", '(?m)^\s+- name: (\S+)\n\s+mountPath: (\S+)(\n\s+readOnly: true)?') |
                ForEach-Object { "$($_.Groups[1].Value) $($_.Groups[2].Value)$(if ($_.Groups[3].Success) { ' ro' })" }
        }
    }

    It 'renders with defaults' {
        $Default.ExitCode | Should -Be 0 -Because $Default.Text
    }

    It 'runs every container read-only, without capabilities or privilege escalation' {
        ([regex]::Matches($Default.Text, 'readOnlyRootFilesystem: true')).Count | Should -Be 3
        ([regex]::Matches($Default.Text, 'allowPrivilegeEscalation: false')).Count | Should -Be 3
        ([regex]::Matches($Default.Text, '(?m)^\s+drop:\s*\n\s+- ALL')).Count | Should -Be 3
        $Default.Text | Should -Match 'runAsNonRoot: true'
        $Default.Text | Should -Match 'type: RuntimeDefault'
        $Default.Text | Should -Match 'automountServiceAccountToken: false'
    }

    It 'denies egress and limits ingress to the S3 and admin ports' {
        $Default.Text | Should -Match 'policyTypes: \[Ingress, Egress\]'
        $Default.Text | Should -Not -Match '(?m)^\s+egress:'
    }

    It 'keeps the Service internal by default' {
        $Default.Text | Should -Match '(?m)^\s+type: ClusterIP'
    }

    It 'keeps the server up while the S3 API drains' {
        $Default.Text | Should -Match 'command: \["sleep", "5"\]'
    }

    It 'renders as <Kind>' -ForEach @(
        @{ Kind = 'StatefulSet' }, @{ Kind = 'Singleton' }
    ) {
        $r = Get-Rendered "workload.kind=$Kind"
        $r.ExitCode | Should -Be 0 -Because $r.Text
        $r.Text | Should -Match "(?m)^kind: $Kind$"
    }

    It 'renders no null values as <_>' -ForEach 'Deployment', 'StatefulSet', 'Singleton' {
        foreach ($set in @(@(), @('persistence.enabled=false', 'admin.enabled=false'), @('tls.s3=true', 'tls.admin=true'),
                @('persistence.data.existingClaim=x'))) {
            if ($_ -eq 'StatefulSet' -and $set -match 'existingClaim') { continue }
            $r = Get-Rendered (@("workload.kind=$_") + $set)
            $r.ExitCode | Should -Be 0 -Because $r.Text
            Get-NullKeys $r.Text | Should -BeNullOrEmpty -Because ($set -join ' ')
        }
        Get-NullKeys "a:`n  b:`nc: 1`n" | Should -Be '2: b:'   # the check itself works
    }

    It 'gives a Singleton the data claim as a storage entry at /data' {
        Get-Storage | Should -Be (Format-Expected @'
    - name: data
      size: "20Gi"
      mountPath: /data
      retainOnDelete: true
      accessModes:
        - ReadWriteOnce
'@)
    }

    It 'maps the persistence values onto the storage entry' {
        Get-Storage 'workload.pvcRetentionWhenDeleted=Delete', 'persistence.storageClassName=fast',
            'persistence.accessModes={ReadWriteOncePod}', 'persistence.annotations.backup=daily',
            'persistence.data.size=100Gi' | Should -Be (Format-Expected @'
    - name: data
      size: "100Gi"
      mountPath: /data
      retainOnDelete: false
      accessModes:
        - ReadWriteOncePod
      storageClassName: fast
      annotations:
        backup: daily
'@)
        Get-Storage 'persistence.data.existingClaim=old-data' | Should -Be (Format-Expected @'
    - name: data
      size: "20Gi"
      mountPath: /data
      retainOnDelete: true
      accessModes:
        - ReadWriteOnce
      claimName: old-data
'@)
    }

    It 'leaves the claim volume to the operator and drops the old API' {
        $r = Get-Rendered 'workload.kind=Singleton', 'workload.pvcRetentionWhenDeleted=Delete'
        $doc = Get-Doc $r.Text 'Singleton'
        $vols = [regex]::Matches((Get-Block $doc '      volumes:'), '(?m)^        - name: (\S+)$') | ForEach-Object { $_.Groups[1].Value }
        $vols | Should -Not -Contain 'data'
        $vols | Should -Contain 'tmp-s3'
        $r.Text | Should -Not -Match 'volumeClaims|persistentVolumeClaimRetentionPolicy|kind: PersistentVolumeClaim'
    }

    It 'mounts /data read-only in the s3 container only for a Singleton' {
        # The operator mounts the claim into every container; s3 never needs the data.
        $doc = Get-Doc (Get-Rendered 'workload.kind=Singleton').Text 'Singleton'
        Get-Block $doc '      initContainers:' | Should -BeNullOrEmpty
        Get-Mounts $doc 'server' | Should -Contain 'data /data'
        Get-Mounts $doc 'admin' | Should -Contain 'data /data'
        Get-Mounts $doc 's3' | Should -Contain 'data /data ro'
        foreach ($k in 'Deployment', 'StatefulSet') {
            $d = Get-Doc (Get-Rendered "workload.kind=$k").Text $k
            Get-Mounts $d 's3' | Where-Object { $_ -like 'data *' } | Should -BeNullOrEmpty -Because $k
        }
        # Without persistence the data volume is an emptyDir of the template, as before.
        $doc = Get-Doc (Get-Rendered 'workload.kind=Singleton', 'persistence.enabled=false').Text 'Singleton'
        $doc | Should -Not -Match '(?m)^  storage:'
        Get-Mounts $doc 's3' | Where-Object { $_ -like 'data *' } | Should -BeNullOrEmpty
        Get-Block $doc '      volumes:' | Should -Match '- name: data\n\s+emptyDir: \{\}'
    }

    It 'leaves out the admin UI when disabled' {
        $r = Get-Rendered 'admin.enabled=false'
        $r.ExitCode | Should -Be 0
        $r.Text | Should -Not -Match 'name: admin'
        $r.Text | Should -Not -Match 'kind: Secret'
    }

    It 'renders TLS and ingress settings' {
        $r = Get-Rendered 'tls.s3=true', 'tls.admin=true', 'ingress.s3.enabled=true', 'ingress.s3.host=s3.example.com',
            's3.domainName=s3.example.com', 'ingress.admin.enabled=true', 'ingress.admin.host=admin.example.com'
        $r.ExitCode | Should -Be 0 -Because $r.Text
        $r.Text | Should -Match 'type: kubernetes.io/tls'
        $r.Text | Should -Match 'scheme: HTTPS'
        $r.Text | Should -Match 'host: "\*\.s3\.example\.com"'
    }


    # helm template has no cluster: the guard's lookup is fed by the chart's test-only value
    # zzTestOnlyLookups (see seaweedfs.lookup), as a cluster would answer.
    It 'refuses to leave a Singleton that owns an existingClaim' {
        function Write-Lookups($Owners) {
            $f = Join-Path $TestDrive 'lookups.json'
            @{ zzTestOnlyLookups = @{ 'v1/PersistentVolumeClaim/default/old-data' = @{
                metadata = @{ name = 'old-data'; ownerReferences = @($Owners) } } } } |
                ConvertTo-Json -Depth 10 | Set-Content $f
            $f
        }
        $owned = Write-Lookups @{ apiVersion = 'odickins.github.io/v1'; kind = 'Singleton'; name = 't-seaweedfs'; uid = 'u1' }
        $r = Get-Rendered 'persistence.data.existingClaim=old-data' -Values $owned
        $r.ExitCode | Should -Not -Be 0
        $r.Text | Should -Match 'PersistentVolumeClaim old-data is owned by the Singleton t-seaweedfs'
        # Released (pvcRetentionWhenDeleted: Retain): the switch goes ahead.
        $free = Write-Lookups @()
        (Get-Rendered 'persistence.data.existingClaim=old-data' -Values $free).ExitCode | Should -Be 0
        # Owned by something else: not this guard's business (the old StatefulSet guards cover it).
        $other = Write-Lookups @{ apiVersion = 'apps/v1'; kind = 'ReplicaSet'; name = 'x'; uid = 'u2' }
        (Get-Rendered 'persistence.data.existingClaim=old-data' -Values $other).ExitCode | Should -Be 0
        # Staying a Singleton: the operator handles its own claim.
        (Get-Rendered 'workload.kind=Singleton', 'persistence.data.existingClaim=old-data' -Values $owned).ExitCode | Should -Be 0
        # The test-only value is flagged loudly if it ever reaches a real install.
        (helm install n "$Root/chart" --dry-run=client -n default -f $free 2>&1) -join "`n" | Should -Match 'zzTestOnlyLookups is set'
        (helm install n "$Root/chart" --dry-run=client -n default 2>&1) -join "`n" | Should -Not -Match 'zzTestOnlyLookups'
    }

    It 'refuses <Set>' -ForEach @(
        @{ Set = 's3.containerPort=8888';          Why = 'used by the SeaweedFS server' }
        @{ Set = 's3.containerPort=22535';         Why = 'clash on port 22535' }
        @{ Set = 's3.containerPort=2535';          Why = 'clash on port 12535' }
        @{ Set = 's3.containerPort=60000';         Why = '<= 55535' }
        @{ Set = 'server.volumeSizeLimitMB=30001'; Why = 'at most 30000' }
        @{ Set = 's3.containerPort=80';            Why = '>= 1024' }
        @{ Set = 'admin.containerPort=8333';       Why = 'must differ' }
        @{ Set = 'server.volumeSizeLimitMB=lots';  Why = 'whole number' }
        @{ Set = 's3.preStopSeconds=60';           Why = 'less than terminationGracePeriodSeconds' }
        @{ Set = 'ingress.s3.enabled=true';        Why = 'ingress.s3.host is required' }
        @{ Set = 'admin.username=';                Why = 'admin.username must not be empty' }
        @{ Set = 'workload.kind=DaemonSet';        Why = 'must be Deployment, StatefulSet or Singleton' }
        @{ Set = 'workload.kind=Singleton', 'workload.pvcRetentionWhenDeleted=Delete', 'persistence.data.existingClaim=x'; Why = 'would delete that claim' }
        @{ Set = 'workload.kind=StatefulSet', 'persistence.data.existingClaim=x'; Why = 'not supported with StatefulSet' }
        @{ Set = 'podLabels.app\.kubernetes\.io/name=x'; Why = 'must not set' }
    ) {
        $r = Get-Rendered $Set
        $r.ExitCode | Should -Not -Be 0
        $r.Text | Should -Match $Why
    }
}
