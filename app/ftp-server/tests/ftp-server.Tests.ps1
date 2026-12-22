#Requires -Version 7.2
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }
<#
.SYNOPSIS
    End-to-end tests for the ftp-server image, run in local Docker (Pester 5+).

.DESCRIPTION
    Builds the image, then runs it the way the chart does: uid 1000, read-only root filesystem,
    all capabilities dropped, no-new-privileges, /tmp on tmpfs, separate state and data volumes.
    SFTPGo settings come from the chart itself (helm template of the ConfigMap), so the tests
    cover the real configuration.
    A curl container on the same Docker network acts as the FTPS/SFTP client.

    Covered: container hardening, ftp-user (add/list/passwd/groups/del/group/ban), group folder
    sharing, isolation between users and groups (incl. path traversal), password reset,
    group changes, deletion, brute-force protection, state surviving a restart, and the
    chart's workload kinds (Singleton storage entries). The chart's cluster guard (a claim owned by
    a Singleton) is tested without a cluster: its helm lookup is fed fake objects through the
    chart's test-only value zzTestOnlyLookups.
    With $env:FTP_TEST_KUBE_CONTEXT set, the chart is also installed into a Kubernetes cluster (each
    workload kind in its own throwaway namespace) to check that an upgrade with the same values
    changes nothing, and that editing the admin Secret by hand does restart the pod. Without it
    those tests are skipped.

    Needs: Docker, helm, Pester 5+ (Install-Module Pester -MinimumVersion 5.5.0 -Scope CurrentUser).
    For the cluster tests: kubectl (Docker is still needed: the image is always built) and a cluster (e.g. kind) with the Singleton CRD installed
    (https://github.com/ODickins/SingletonOperator); the pods do not need to start.

.EXAMPLE
    Invoke-Pester ./app/ftp-server/tests -Output Detailed

.EXAMPLE
    # CI: JUnit results file
    $c = New-PesterConfiguration
    $c.Run.Path = './app/ftp-server/tests'; $c.Run.Exit = $true
    $c.TestResult.Enabled = $true; $c.TestResult.OutputFormat = 'JUnitXml'
    Invoke-Pester -Configuration $c

.EXAMPLE
    # Also run the cluster tests against a kind cluster
    $env:FTP_TEST_KUBE_CONTEXT = 'kind-kind'
    Invoke-Pester ./app/ftp-server/tests -Output Detailed

.NOTES
    $env:FTP_TEST_KEEP = '1' keeps the containers, network and volumes (and the cluster test
    namespaces) for debugging.
#>

BeforeAll {
    $script:Root   = (Resolve-Path "$PSScriptRoot/..").Path
    $script:Id     = 'ftpt-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
    $script:Image  = "ftp-server:$Id"
    $script:Server = "$Id-server"
    $script:Client = "$Id-client"
    $script:Work   = Join-Path ([IO.Path]::GetTempPath()) $Id
    New-Item -ItemType Directory -Path $Work | Out-Null

    function Assert-Native([string]$What) {
        if ($LASTEXITCODE -ne 0) { throw "$What failed (exit $LASTEXITCODE)" }
    }

    function New-TestPassword { 'Pw-' + [guid]::NewGuid().ToString('N').Substring(0, 20) + '-Zq' }

    # ftp-user inside the server container. -Stdin feeds the password; without it nothing is
    # attached and ftp-user generates one.
    function Invoke-FtpUser {
        param([Parameter(Mandatory)][string[]]$Arguments, [string]$Stdin)
        if ($PSBoundParameters.ContainsKey('Stdin')) {
            $out = $Stdin | docker exec -i $Server ftp-user @Arguments 2>&1
        } else {
            $out = docker exec $Server ftp-user @Arguments 2>&1
        }
        [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = (($out | ForEach-Object { "$_" }) -join "`n") }
    }

    function Add-FtpUser([string]$User, [string]$Groups, [string]$Password) {
        $r = Invoke-FtpUser -Arguments add, $User, $Groups -Stdin $Password
        if ($r.ExitCode -ne 0) { throw "ftp-user add $User failed: $($r.Output)" }
    }

    # One curl call from the client container. Returns curl's exit code and output.
    #   0 ok, 67 login denied, 9 FTP access denied, 78 remote file not found / no permission.
    function Invoke-Client {
        param(
            [Parameter(Mandatory)][ValidateSet('ftps', 'sftp')][string]$Proto,
            [Parameter(Mandatory)][string]$User,
            [Parameter(Mandatory)][string]$Password,
            [string]$Path = '/',
            [ValidateSet('list', 'get', 'put')][string]$Op = 'list',
            [string]$Body = ''
        )
        $base = @{ ftps = "ftps://${Server}:2990"; sftp = "sftp://${Server}:2022" }[$Proto]
        # -k: self-signed certificate / unknown host key. --path-as-is: send ../ unchanged.
        $curl = @('-sS', '-k', '--path-as-is', '--connect-timeout', '10', '-m', '30', '-u', "${User}:${Password}")
        switch ($Op) {
            'list' { $curl += @('-l', "$base$Path") }
            'get'  { $curl += "$base$Path" }
            'put'  { $curl += @('-T', '-', "$base$Path") }
        }
        $out = docker exec -e "BODY=$Body" $Client sh -c 'printf %s "$BODY" | curl "$@"' sh @curl 2>&1
        [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = (($out | ForEach-Object { "$_" }) -join "`n") }
    }

    function Get-Listing([string]$Proto, [string]$User, [string]$Password, [string]$Path = '/') {
        $r = Invoke-Client -Proto $Proto -User $User -Password $Password -Path $Path -Op list
        if ($r.ExitCode -ne 0) { throw "listing $Path as $User failed (curl $($r.ExitCode)): $($r.Output)" }
        @($r.Output -split "`n" | ForEach-Object Trim | Where-Object { $_ -and $_ -notin '.', '..' } | Sort-Object)
    }

    function Test-Login([string]$Proto, [string]$User, [string]$Password) {
        (Invoke-Client -Proto $Proto -User $User -Password $Password -Op list).ExitCode
    }

    # Forget defender scores/bans so each block starts clean (failed logins add up across tests).
    function Clear-Defender {
        $r = Invoke-FtpUser -Arguments ban, list
        foreach ($line in ($r.Output -split "`n" | Select-Object -Skip 1)) {
            $ip = ($line -split '\s+')[0]
            if ($ip) { Invoke-FtpUser -Arguments ban, del, $ip | Out-Null }
        }
    }

    function Wait-Healthy {
        for ($i = 0; $i -lt 60; $i++) {
            docker exec $Server wget -q -O /dev/null http://127.0.0.1:10000/healthz 2>$null
            if ($LASTEXITCODE -eq 0) { return }
            if ((docker inspect -f '{{.State.Running}}' $Server) -ne 'true') { break }
            Start-Sleep -Seconds 1
        }
        throw "server not healthy:`n$((docker logs --tail 30 $Server 2>&1) -join "`n")"
    }

    # --- Image ---
    docker build -q -t $Image "$Root/image" | Out-Null
    Assert-Native 'docker build'

    # --- SFTPGo settings, rendered from the chart's ConfigMap ---
    $configMap = helm template t "$Root/chart" --show-only templates/configmap.yaml
    Assert-Native 'helm template'
    $envFile = Join-Path $Work 'sftpgo.env'
    $configMap | ForEach-Object {
        if ($_ -match '^\s{2}([A-Z][A-Z0-9_]*): (.*)$') {
            $value = $Matches[2]
            if ($value.StartsWith('"')) { $value = $value | ConvertFrom-Json }   # helm quote = JSON string
            "$($Matches[1])=$value"
        }
    } | Set-Content -Path $envFile -Encoding utf8NoBOM

    # --- Self-signed certificate in a volume (key readable by uid 1000) ---
    docker volume create "$Id-tls" | Out-Null
    docker run --rm -v "${Id}-tls:/c" --entrypoint sh alpine/openssl -c `
        'openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=ftp-test -keyout /c/tls.key -out /c/tls.crt 2>/dev/null && chmod 0444 /c/tls.key /c/tls.crt'
    Assert-Native 'certificate'

    # --- Server, run like the chart's securityContext ---
    docker network create $Id | Out-Null
    $script:AdminPassword = New-TestPassword
    docker run -d --name $Server --network $Id `
        --read-only --user 1000:1000 --cap-drop ALL --security-opt no-new-privileges `
        --tmpfs /tmp:rw,size=64m,mode=1777 `
        -v "${Id}-state:/var/lib/sftpgo" -v "${Id}-data:/srv/sftpgo" -v "${Id}-tls:/etc/sftpgo/tls:ro" `
        --env-file $envFile `
        -e SFTPGO_DEFAULT_ADMIN_USERNAME=admin -e "SFTPGO_DEFAULT_ADMIN_PASSWORD=$AdminPassword" `
        $Image | Out-Null
    Assert-Native 'docker run server'
    docker run -d --name $Client --network $Id --entrypoint sleep curlimages/curl infinity | Out-Null
    Assert-Native 'docker run client'
    Wait-Healthy

    # --- Shared fixture: usera in groupfolder1, userb in groupfolder2, userc in both ---
    $script:Pw = @{ usera = New-TestPassword; userb = New-TestPassword; userc = New-TestPassword }
    Add-FtpUser usera groupfolder1 $Pw.usera
    Add-FtpUser userb groupfolder2 $Pw.userb
    Add-FtpUser userc 'groupfolder1,groupfolder2' $Pw.userc
}

AfterAll {
    if ($env:FTP_TEST_KEEP -eq '1') {
        Write-Host "Kept: containers $Server, $Client; network $Id; volumes $Id-*; image $Image"
        return
    }
    docker rm -f $Server $Client 2>$null | Out-Null
    docker network rm $Id 2>$null | Out-Null
    docker volume rm "$Id-state" "$Id-data" "$Id-tls" 2>$null | Out-Null
    docker image rm $Image 2>$null | Out-Null
    Remove-Item -Recurse -Force $Work -ErrorAction SilentlyContinue
}

Describe 'Container hardening' {
    It 'runs as uid 1000' {
        docker exec $Server id -u | Should -Be '1000'
    }

    It 'has a read-only root filesystem' {
        docker exec $Server sh -c 'touch /etc/probe' 2>$null
        $LASTEXITCODE | Should -Not -Be 0
        docker inspect -f '{{.HostConfig.ReadonlyRootfs}}' $Server | Should -Be 'true'
    }

    It 'has no effective capabilities' {
        docker exec $Server sh -c 'grep CapEff /proc/1/status' | Should -Match '0000000000000000$'
    }

    It 'keeps the admin password out of the server process environment' {
        $environ = docker exec $Server sh -c "tr '\0' '\n' < /proc/1/environ"
        $environ | Should -Not -Match 'ADMIN_PASSWORD'
    }

    It 'leaves no admin dump in /tmp' {
        docker exec $Server sh -c 'ls /tmp/admin.* 2>/dev/null' | Should -BeNullOrEmpty
    }

    It 'does not expose the REST API (<Port>) outside the pod' -ForEach @(
        @{ Port = 8080 }, @{ Port = 10000 }
    ) {
        docker exec $Client curl -sS -m 5 "http://${Server}:$Port/" 2>$null | Out-Null
        $LASTEXITCODE | Should -Be 7   # connection refused: bound to 127.0.0.1
    }
}

Describe 'ftp-user' {
    It 'lists users with their groups' {
        $r = Invoke-FtpUser -Arguments list
        $r.ExitCode | Should -Be 0
        $r.Output | Should -Match '(?m)^usera\s+enabled\s+groupfolder1$'
        $r.Output | Should -Match '(?m)^userb\s+enabled\s+groupfolder2$'
        $r.Output | Should -Match '(?m)^userc\s+enabled\s+groupfolder1,groupfolder2$'
    }

    It 'lists groups with their members' {
        $r = Invoke-FtpUser -Arguments group, list
        $r.Output | Should -Match '(?m)^groupfolder1\s+usera,userc$'
        $r.Output | Should -Match '(?m)^groupfolder2\s+userb,userc$'
    }

    It 'refuses a password shorter than 12 characters' {
        $r = Invoke-FtpUser -Arguments add, shortpw, - -Stdin 'Short-1'
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'at least 12 characters'
    }

    It 'refuses a password that looks like a hash' {
        $r = Invoke-FtpUser -Arguments add, hashpw, - -Stdin '$2a$10$abcdefghijklmnop'
        $r.ExitCode | Should -Be 1
    }

    It 'refuses the invalid user name "<Name>"' -ForEach @(
        @{ Name = 'Upper' }, @{ Name = '1digit' }, @{ Name = 'a/b' }, @{ Name = '../x' },
        @{ Name = 'a b' }, @{ Name = ('x' * 33) }
    ) {
        $r = Invoke-FtpUser -Arguments add, $Name, - -Stdin (New-TestPassword)
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'invalid user name'
    }

    It 'refuses to add an existing user' {
        $r = Invoke-FtpUser -Arguments add, usera, - -Stdin (New-TestPassword)
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'exists'
    }

    It 'generates, prints and accepts a password when none is given' {
        $r = Invoke-FtpUser -Arguments add, usergen, -
        $r.ExitCode | Should -Be 0
        $r.Output -match '(?m)^password: ([A-Za-z0-9]{20})$' | Should -BeTrue   # Should -Match doesn't set $Matches
        $generated = $Matches[1]
        Test-Login sftp usergen $generated | Should -Be 0
    }

    It 'refuses passwd for an unknown user' {
        (Invoke-FtpUser -Arguments passwd, nosuchuser -Stdin (New-TestPassword)).ExitCode | Should -Not -Be 0
    }

    It 'refuses to delete a group that still has members' {
        $r = Invoke-FtpUser -Arguments group, del, groupfolder1
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'still has members: usera,userc'
    }

    It 'deletes an empty group and moves its folder aside' {
        Add-FtpUser usertmp grouptmp (New-TestPassword)
        (Invoke-FtpUser -Arguments groups, usertmp, -).ExitCode | Should -Be 0
        $r = Invoke-FtpUser -Arguments group, del, grouptmp
        $r.ExitCode | Should -Be 0
        $r.Output | Should -Match 'folder moved to /srv/sftpgo/deleted/group-grouptmp-'
        docker exec $Server sh -c 'ls -d /srv/sftpgo/groups/grouptmp 2>/dev/null' | Should -BeNullOrEmpty
        (Invoke-FtpUser -Arguments group, list).Output | Should -Not -Match 'grouptmp'
    }
}

Describe '<Name> isolation and sharing' -ForEach @(
    @{ Name = 'FTPS'; Proto = 'ftps' }
    @{ Name = 'SFTP'; Proto = 'sftp' }
) {
    BeforeAll {
        Clear-Defender
        $script:Tag = "$Proto-" + [guid]::NewGuid().ToString('N').Substring(0, 6)
        foreach ($put in @(
                @{ User = 'usera'; Path = '/secret.txt';              Body = "usera-home-$Tag" }
                @{ User = 'usera'; Path = '/groupfolder1/shared.txt'; Body = "g1-$Tag" }
                @{ User = 'userb'; Path = '/groupfolder2/shared.txt'; Body = "g2-$Tag" }
            )) {
            $r = Invoke-Client -Proto $Proto -User $put.User -Password $Pw[$put.User] -Op put -Path $put.Path -Body $put.Body
            if ($r.ExitCode -ne 0) { throw "setup upload $($put.Path) as $($put.User) failed: $($r.Output)" }
        }
    }

    It 'reads back a file from the own home' {
        $r = Invoke-Client -Proto $Proto -User usera -Password $Pw.usera -Op get -Path /secret.txt
        $r.ExitCode | Should -Be 0
        $r.Output | Should -Be "usera-home-$Tag"
    }

    It '<User> sees exactly the group folders <Expected>' -ForEach @(
        @{ User = 'usera'; Expected = @('groupfolder1');                 Hidden = @('groupfolder2') }
        @{ User = 'userb'; Expected = @('groupfolder2');                 Hidden = @('groupfolder1') }
        @{ User = 'userc'; Expected = @('groupfolder1', 'groupfolder2'); Hidden = @() }
    ) {
        $names = Get-Listing $Proto $User $Pw[$User]
        foreach ($g in $Expected) { $names | Should -Contain $g }
        foreach ($g in $Hidden)   { $names | Should -Not -Contain $g }
    }

    It 'does not show other users'' homes' {
        $names = Get-Listing $Proto userb $Pw.userb
        $names | Should -Not -Contain 'secret.txt'
        $names | Should -Not -Contain 'usera'
    }

    It 'shares a group file with another member (usera -> userc in groupfolder1)' {
        $r = Invoke-Client -Proto $Proto -User userc -Password $Pw.userc -Op get -Path /groupfolder1/shared.txt
        $r.ExitCode | Should -Be 0
        $r.Output | Should -Be "g1-$Tag"
    }

    It 'shares a group file with another member (userb -> userc in groupfolder2)' {
        $r = Invoke-Client -Proto $Proto -User userc -Password $Pw.userc -Op get -Path /groupfolder2/shared.txt
        $r.Output | Should -Be "g2-$Tag"
    }

    It 'lets a member write into the group folder (userc -> groupfolder1)' {
        $r = Invoke-Client -Proto $Proto -User userc -Password $Pw.userc -Op put -Path /groupfolder1/from-userc.txt -Body 'hi'
        $r.ExitCode | Should -Be 0
        (Invoke-Client -Proto $Proto -User usera -Password $Pw.usera -Op get -Path /groupfolder1/from-userc.txt).Output |
            Should -Be 'hi'
    }

    It 'refuses <User> reading <Path>' -ForEach @(
        @{ User = 'userb'; Path = '/groupfolder1/shared.txt' }             # not a member
        @{ User = 'usera'; Path = '/groupfolder2/shared.txt' }             # not a member
        @{ User = 'userb'; Path = '/usera/secret.txt' }
        @{ User = 'userb'; Path = '/../usera/secret.txt' }
        @{ User = 'userb'; Path = '/../../home/usera/secret.txt' }
        @{ User = 'userb'; Path = '/../../groups/groupfolder1/shared.txt' }
        @{ User = 'userb'; Path = '/groupfolder2/../../usera/secret.txt' }
        @{ User = 'userb'; Path = '/../../../../etc/passwd' }
        @{ User = 'userb'; Path = '/../../../var/lib/sftpgo/sftpgo.db' }
    ) {
        $r = Invoke-Client -Proto $Proto -User $User -Password $Pw[$User] -Op get -Path $Path
        $r.ExitCode | Should -BeIn @(9, 78)   # access denied / not found: never served
        $r.Output | Should -Not -Match "usera-home-|g1-|g2-|root:"
    }

    It 'refuses <User> writing <Path>' -ForEach @(
        @{ User = 'userb'; Path = '/groupfolder1/intruder.txt' }
        @{ User = 'userb'; Path = '/../usera/intruder.txt' }
        @{ User = 'userb'; Path = '/../../groups/groupfolder1/intruder.txt' }
    ) {
        $r = Invoke-Client -Proto $Proto -User $User -Password $Pw[$User] -Op put -Path $Path -Body 'x'
        $r.ExitCode | Should -BeIn @(9, 25, 78)
        $names = Get-Listing $Proto usera $Pw.usera '/groupfolder1/'
        $names | Should -Not -Contain 'intruder.txt'
        docker exec $Server sh -c 'find /srv/sftpgo -name intruder.txt' | Should -BeNullOrEmpty
    }

    It 'refuses a wrong password' {
        Test-Login $Proto usera 'Wrong-Password-123' | Should -Be 67
    }

    It 'refuses an unknown user' {
        Test-Login $Proto nosuchuser 'Whatever-Password-1' | Should -Be 67
    }
}

Describe 'Password reset' {
    BeforeAll {
        Clear-Defender
        $script:OldPw = New-TestPassword
        $script:NewPw = New-TestPassword
        Add-FtpUser userpw - $OldPw
    }

    It 'logs in with the original password' {
        Test-Login sftp userpw $OldPw | Should -Be 0
    }

    It 'resets the password' {
        $r = Invoke-FtpUser -Arguments passwd, userpw -Stdin $NewPw
        $r.ExitCode | Should -Be 0
        $r.Output | Should -Match 'password changed for userpw'
    }

    It 'refuses the old password over <_>' -ForEach 'ftps', 'sftp' {
        Test-Login $_ userpw $OldPw | Should -Be 67
    }

    It 'accepts the new password over <_>' -ForEach 'ftps', 'sftp' {
        Test-Login $_ userpw $NewPw | Should -Be 0
    }

    It 'keeps the user''s files' {
        Invoke-Client -Proto sftp -User userpw -Password $NewPw -Op put -Path /keep.txt -Body 'kept' | Out-Null
        (Invoke-FtpUser -Arguments passwd, userpw -Stdin $OldPw).ExitCode | Should -Be 0
        (Invoke-Client -Proto sftp -User userpw -Password $OldPw -Op get -Path /keep.txt).Output | Should -Be 'kept'
    }
}

Describe 'Group membership changes' {
    BeforeAll {
        Clear-Defender
        $script:GPw = New-TestPassword
        Add-FtpUser usergrp groupfolder1 $GPw
    }

    It 'starts with groupfolder1 only' {
        $names = Get-Listing sftp usergrp $GPw
        $names | Should -Contain 'groupfolder1'
        $names | Should -Not -Contain 'groupfolder2'
    }

    It 'moves to groupfolder2' {
        (Invoke-FtpUser -Arguments groups, usergrp, groupfolder2).ExitCode | Should -Be 0
        $names = Get-Listing sftp usergrp $GPw
        $names | Should -Contain 'groupfolder2'
        $names | Should -Not -Contain 'groupfolder1'
        (Invoke-Client -Proto sftp -User usergrp -Password $GPw -Op get -Path /groupfolder1/shared.txt).ExitCode |
            Should -Be 78
    }

    It 'drops all groups with "-"' {
        (Invoke-FtpUser -Arguments groups, usergrp, -).ExitCode | Should -Be 0
        $names = Get-Listing sftp usergrp $GPw
        $names | Should -Not -Contain 'groupfolder1'
        $names | Should -Not -Contain 'groupfolder2'
        (Invoke-FtpUser -Arguments list).Output | Should -Match '(?m)^usergrp\s+enabled\s+-$'
    }

    It 'creates a new group on first use' {
        (Invoke-FtpUser -Arguments groups, usergrp, groupnew).ExitCode | Should -Be 0
        Get-Listing sftp usergrp $GPw | Should -Contain 'groupnew'
        (Invoke-FtpUser -Arguments group, list).Output | Should -Match '(?m)^groupnew\s+usergrp$'
    }
}

Describe 'User deletion' {
    BeforeAll {
        Clear-Defender
        $script:DPw = New-TestPassword
        Add-FtpUser userdel groupfolder1 $DPw
        Invoke-Client -Proto sftp -User userdel -Password $DPw -Op put -Path /old.txt -Body 'old' | Out-Null
    }

    It 'deletes the user and moves the home aside' {
        $r = Invoke-FtpUser -Arguments del, userdel
        $r.ExitCode | Should -Be 0
        $r.Output | Should -Match 'home moved to /srv/sftpgo/deleted/userdel-'
        docker exec $Server sh -c 'cat /srv/sftpgo/deleted/userdel-*/old.txt' | Should -Be 'old'
    }

    It 'refuses the deleted user over <_>' -ForEach 'ftps', 'sftp' {
        Test-Login $_ userdel $DPw | Should -Be 67
    }

    It 'removes the user from its groups' {
        (Invoke-FtpUser -Arguments group, list).Output | Should -Match '(?m)^groupfolder1\s+usera,userc$'
    }

    It 'gives a re-added user an empty home' {
        Add-FtpUser userdel - $DPw
        Get-Listing sftp userdel $DPw | Should -BeNullOrEmpty
    }
}

Describe 'Brute-force protection' {
    BeforeAll {
        Clear-Defender
        $script:ClientIp = docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' $Client
    }

    It 'bans the client IP after repeated failed logins' {
        # unknown user = 2 points, ban at 15
        for ($i = 0; $i -lt 12; $i++) {
            Test-Login sftp nosuchuser 'Whatever-Password-1' | Out-Null
            if ((Invoke-FtpUser -Arguments ban, list).Output -match [regex]::Escape($ClientIp)) {
                if (Test-Login sftp usera $Pw.usera) { break }   # banned: even valid logins fail
            }
        }
        (Invoke-FtpUser -Arguments ban, list).Output | Should -Match ([regex]::Escape($ClientIp))
    }

    It 'refuses correct credentials while banned' {
        Test-Login sftp usera $Pw.usera | Should -Not -Be 0
        Test-Login ftps usera $Pw.usera | Should -Not -Be 0
    }

    It 'lifts the ban with "ftp-user ban del"' {
        $r = Invoke-FtpUser -Arguments ban, del, $ClientIp
        $r.ExitCode | Should -Be 0
        Test-Login sftp usera $Pw.usera | Should -Be 0
    }

    It 'refuses an invalid IP for ban del' {
        (Invoke-FtpUser -Arguments ban, del, 'x;y').ExitCode | Should -Be 1
    }
}

Describe 'Restart' {
    BeforeAll {
        Clear-Defender
        $script:KeysBefore = docker exec $Server sh -c 'md5sum /var/lib/sftpgo/id_*'
        $script:UsersBefore = (Invoke-FtpUser -Arguments list).Output
        docker restart $Server | Out-Null
        Wait-Healthy
    }

    It 'keeps users and groups' {
        (Invoke-FtpUser -Arguments list).Output | Should -Be $UsersBefore
    }

    It 'keeps the SFTP host keys' {
        docker exec $Server sh -c 'md5sum /var/lib/sftpgo/id_*' | Should -Be $KeysBefore
    }

    It 'keeps files and logins (<_>)' -ForEach 'ftps', 'sftp' {
        $r = Invoke-Client -Proto $_ -User userc -Password $Pw.userc -Op get -Path /groupfolder1/shared.txt
        $r.ExitCode | Should -Be 0
        $r.Output | Should -Match '^g1-'
    }

    It 'still keeps the admin password out of the environment' {
        docker exec $Server sh -c "tr '\0' '\n' < /proc/1/environ" | Should -Not -Match 'ADMIN_PASSWORD'
    }
}

Describe 'Chart' {
    BeforeAll {
        function Get-Rendered([string[]]$Set = @(), [string]$Values) {
            $a = @('template', 't', "$Root/chart")
            foreach ($x in $Set) { $a += @('--set', $x) }
            if ($Values) { $a += @('-f', $Values) }
            $out = helm @a 2>&1
            [pscustomobject]@{ ExitCode = $LASTEXITCODE; Text = ((@($out) | ForEach-Object { "$_" }) -join "`n") }
        }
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
    }

    It 'renders no null values as <_>' -ForEach 'Deployment', 'StatefulSet', 'Singleton' {
        foreach ($set in @(@(), @('persistence.enabled=false'), @('ftps.enabled=false', 'sftp.enabled=true'),
                @('persistence.data.existingClaim=x', 'persistence.state.existingClaim=y'))) {
            if ($_ -eq 'StatefulSet' -and $set -match 'existingClaim') { continue }
            $r = Get-Rendered (@("workload.kind=$_") + $set)
            $r.ExitCode | Should -Be 0 -Because $r.Text
            Get-NullKeys $r.Text | Should -BeNullOrEmpty -Because ($set -join ' ')
        }
        Get-NullKeys "a:`n  b:`nc: 1`n" | Should -Be '2: b:'   # the check itself works
    }

    It 'renders as <_>' -ForEach 'Deployment', 'StatefulSet', 'Singleton' {
        $r = Get-Rendered "workload.kind=$_"
        $r.ExitCode | Should -Be 0 -Because $r.Text
        $r.Text | Should -Match "(?m)^kind: $_$"
    }

    It 'gives a Singleton both claims as storage entries, mounted where sftpgo mounts them' {
        Get-Storage | Should -Be (Format-Expected @'
    - name: data
      size: "10Gi"
      mountPath: /srv/sftpgo
      retainOnDelete: true
      accessModes:
        - ReadWriteOnce
    - name: state
      size: "1Gi"
      mountPath: /var/lib/sftpgo
      retainOnDelete: true
      accessModes:
        - ReadWriteOnce
'@)
        # sftpgo, the only container, mounts each claim at its entry's mountPath (kept as written).
        $doc = Get-Doc (Get-Rendered 'workload.kind=Singleton').Text 'Singleton'
        Get-Block $doc '      initContainers:' | Should -BeNullOrEmpty
        $mounts = Get-Block $doc '          volumeMounts:'
        $mounts | Should -Match '(?m)^\s+- name: state\n\s+mountPath: /var/lib/sftpgo$'
        $mounts | Should -Match '(?m)^\s+- name: data\n\s+mountPath: /srv/sftpgo$'
        ([regex]::Matches((Get-Block $doc '      containers:'), '(?m)^        - name: ')).Count | Should -Be 1 -Because 'sftpgo is the only container'
    }

    It 'maps the persistence values onto the storage entries' {
        Get-Storage 'workload.pvcRetentionWhenDeleted=Delete', 'persistence.storageClassName=fast',
            'persistence.accessModes={ReadWriteOncePod}', 'persistence.annotations.backup=daily',
            'persistence.data.size=50Gi', 'persistence.state.size=2Gi' | Should -Be (Format-Expected @'
    - name: data
      size: "50Gi"
      mountPath: /srv/sftpgo
      retainOnDelete: false
      accessModes:
        - ReadWriteOncePod
      storageClassName: fast
      annotations:
        backup: daily
    - name: state
      size: "2Gi"
      mountPath: /var/lib/sftpgo
      retainOnDelete: false
      accessModes:
        - ReadWriteOncePod
      storageClassName: fast
      annotations:
        backup: daily
'@)
    }

    It 'takes over existing claims with claimName' {
        Get-Storage 'persistence.data.existingClaim=old-data', 'persistence.state.existingClaim=old-state' | Should -Be (Format-Expected @'
    - name: data
      size: "10Gi"
      mountPath: /srv/sftpgo
      retainOnDelete: true
      accessModes:
        - ReadWriteOnce
      claimName: old-data
    - name: state
      size: "1Gi"
      mountPath: /var/lib/sftpgo
      retainOnDelete: true
      accessModes:
        - ReadWriteOnce
      claimName: old-state
'@)
    }

    It 'leaves the claim volumes to the operator and drops the old API' {
        $r = Get-Rendered 'workload.kind=Singleton', 'workload.pvcRetentionWhenDeleted=Delete'
        $doc = Get-Doc $r.Text 'Singleton'
        $vols = [regex]::Matches((Get-Block $doc '      volumes:'), '(?m)^        - name: (\S+)$') | ForEach-Object { $_.Groups[1].Value }
        $vols | Should -Not -Contain 'data'
        $vols | Should -Not -Contain 'state'
        $vols | Should -Contain 'tmp'
        $r.Text | Should -Not -Match 'volumeClaims|persistentVolumeClaimRetentionPolicy|kind: PersistentVolumeClaim'
    }

    It 'uses emptyDir and no storage without persistence' {
        $doc = Get-Doc (Get-Rendered 'workload.kind=Singleton', 'persistence.enabled=false').Text 'Singleton'
        $doc | Should -Not -Match '(?m)^  storage:'
        Get-Block $doc '      volumes:' | Should -Match '- name: data\n\s+emptyDir: \{\}'
    }


    It 'hashes the admin Secret it renders into checksum/admin as <_>' -ForEach 'Deployment', 'StatefulSet', 'Singleton' {
        function Get-AdminHash([string]$Text) {
            $doc = Get-Doc $Text 'Secret'
            $u = [regex]::Match($doc, '(?m)^  username: (\S+)$').Groups[1].Value
            $p = [regex]::Match($doc, '(?m)^  password: (\S+)$').Groups[1].Value
            # Mirrors ftp-server.adminData's toJson (sorted keys, no spaces): tied to that format.
            $json = '{"password":"' + $p + '","username":"' + $u + '"}'
            -join ([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($json)) | ForEach-Object { $_.ToString('x2') })
        }
        $kind = $_
        function Get-Checksum([string]$Text) {
            [regex]::Match((Get-Doc $Text $kind), '(?m)^\s+checksum/admin: (\S+)$').Groups[1].Value
        }
        # First install: a new random password, and the checksum is of that same password (rendered
        # twice it would be of a second one that is never saved).
        $r = Get-Rendered "workload.kind=$_", 'ftps.enabled=false'
        $r.ExitCode | Should -Be 0 -Because $r.Text
        Get-Checksum $r.Text | Should -Be (Get-AdminHash $r.Text)
        # Upgrade: the existing Secret's data, as stored.
        $f = Join-Path $TestDrive 'secret.json'
        $u = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('admin'))
        $p = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('Stored-Password-1'))
        @{ zzTestOnlyLookups = @{ 'v1/Secret/default/t-ftp-server-admin' = @{ data = @{ username = $u; password = $p } } } } |
            ConvertTo-Json -Depth 10 | Set-Content $f
        $r = Get-Rendered "workload.kind=$_", 'ftps.enabled=false' -Values $f
        $r.ExitCode | Should -Be 0 -Because $r.Text
        Get-Doc $r.Text 'Secret' | Should -Match "(?m)^  password: $([regex]::Escape($p))$"
        Get-Checksum $r.Text | Should -Be (Get-AdminHash $r.Text)
        # With admin.existingSecret the chart neither renders nor hashes one.
        $r = Get-Rendered "workload.kind=$_", 'ftps.enabled=false', 'admin.existingSecret=mine'
        $r.Text | Should -Not -Match 'checksum/admin|(?m)^kind: Secret$'
    }

    # helm template has no cluster: the guard's lookup is fed by the chart's test-only value
    # zzTestOnlyLookups (see ftp-server.lookup), as a cluster would answer.
    It 'refuses to leave a Singleton that owns an existingClaim' {
        function Write-Lookups($Owners) {
            $f = Join-Path $TestDrive 'lookups.json'
            @{ zzTestOnlyLookups = @{ 'v1/PersistentVolumeClaim/default/old-data' = @{
                metadata = @{ name = 'old-data'; ownerReferences = @($Owners) } } } } |
                ConvertTo-Json -Depth 10 | Set-Content $f
            $f
        }
        $owned = Write-Lookups @{ apiVersion = 'odickins.github.io/v1'; kind = 'Singleton'; name = 't-ftp-server'; uid = 'u1' }
        $r = Get-Rendered 'persistence.data.existingClaim=old-data' -Values $owned
        $r.ExitCode | Should -Not -Be 0
        $r.Text | Should -Match 'PersistentVolumeClaim old-data is owned by the Singleton t-ftp-server'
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

    It 'refuses <Why>' -ForEach @(
        @{ Set = @('workload.kind=Singleton', 'workload.pvcRetentionWhenDeleted=Delete', 'persistence.data.existingClaim=x'); Why = 'would delete that claim' }
        @{ Set = @('workload.kind=Singleton', 'persistence.data.existingClaim=x', 'persistence.state.existingClaim=x'); Why = 'must differ' }
        @{ Set = @('workload.kind=StatefulSet', 'persistence.state.existingClaim=x'); Why = 'not supported with StatefulSet' }
    ) {
        $r = Get-Rendered $Set
        $r.ExitCode | Should -Not -Be 0
        $r.Text | Should -Match $Why
    }
}

# Needs a cluster: helm lookup only sees a real Secret there, and the bug this covers (the admin
# checksum changing on the first upgrade after an install) only shows on a real upgrade.
Describe 'Upgrade in a cluster as <Kind>' -Skip:(-not $env:FTP_TEST_KUBE_CONTEXT) -ForEach @(
    @{ Kind = 'Deployment' }, @{ Kind = 'StatefulSet' }, @{ Kind = 'Singleton' }
) {
    BeforeAll {
        $script:Ctx = $env:FTP_TEST_KUBE_CONTEXT
        $script:Ns  = "$Id-$($Kind.ToLowerInvariant())"
        $script:HelmArgs = @('--kube-context', $Ctx, '-n', $Ns)
        $script:Set = @('--set', "workload.kind=$Kind")
        function Invoke-Kubectl { $out = kubectl --context $Ctx -n $Ns @args 2>&1; Assert-Native "kubectl $args`n$out"; $out }
        # The one document of the workload kind in a manifest.
        function Get-Workload([string[]]$Manifest) {
            $d = @((($Manifest -join "`n") -split '(?m)^---\s*$') | Where-Object { $_ -match "(?m)^kind: $Kind\s*$" })
            $d.Count | Should -Be 1 -Because "one $Kind"
            $d[0].Trim()
        }
        function Get-Checksum([string]$Doc) { [regex]::Match($Doc, '(?m)^\s+checksum/admin: (\S+)$').Groups[1].Value }
        function Get-Installed { Get-Workload (helm get manifest r @HelmArgs) }
        # What the next upgrade with the same values would apply (lookup sees the cluster).
        function Get-Upgrade {
            $out = helm upgrade r "$Root/chart" @HelmArgs @Set --dry-run=server --hide-notes 2>&1
            Assert-Native "helm upgrade --dry-run=server`n$($out -join "`n")"
            Get-Workload $out
        }
        function Get-StoredHash {
            $data = (Invoke-Kubectl get secret r-ftp-server-admin -o json | ConvertFrom-Json).data
            $json = '{"password":"' + $data.password + '","username":"' + $data.username + '"}'
            -join ([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($json)) | ForEach-Object { $_.ToString('x2') })
        }

        kubectl --context $Ctx create namespace $Ns 2>&1 | Out-Null
        Assert-Native "create namespace $Ns"
        Invoke-Kubectl label namespace $Ns pod-security.kubernetes.io/enforce=restricted | Out-Null
        # No --wait: only the rendered objects matter, not the pod.
        $out = helm install r "$Root/chart" @HelmArgs @Set 2>&1
        Assert-Native "helm install`n$($out -join "`n")"
    }

    AfterAll {
        if ($env:FTP_TEST_KEEP -eq '1') { Write-Host "Kept: namespace $Ns (context $Ctx)"; return }
        helm uninstall r @HelmArgs 2>&1 | Out-Null
        # The admin and TLS Secrets are kept by resource-policy: the namespace takes them along.
        kubectl --context $Ctx delete namespace $Ns --wait=false 2>&1 | Out-Null
    }

    It 'hashes the admin password it saved' {
        Get-Checksum (Get-Installed) | Should -Be (Get-StoredHash)
    }

    It 'changes nothing in the <Kind> on the next upgrade' {
        Get-Upgrade | Should -Be (Get-Installed)
    }

    It 'changes checksum/admin (restarting the pod) when the admin password is changed in the Secret' {
        $before = Get-Checksum (Get-Installed)
        $pw = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes((New-TestPassword)))
        Invoke-Kubectl patch secret r-ftp-server-admin --type merge -p "{`"data`":{`"password`":`"$pw`"}}" | Out-Null
        $after = Get-Checksum (Get-Upgrade)
        $after | Should -Not -Be $before
        $after | Should -Be (Get-StoredHash)
    }
}
