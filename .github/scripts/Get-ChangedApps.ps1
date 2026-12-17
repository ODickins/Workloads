<#
.SYNOPSIS
    Decides which apps under app/ the workflow builds, and whether this run is a release.

.DESCRIPTION
    - Tag "<app>-v<version>": that app only, as a release. The version must equal the chart's
      `version` in app/<app>/chart/Chart.yaml.
    - Otherwise: apps with changes between -Base and HEAD. All apps when -All is set, when there
      is no usable base (new branch, force push), or when the workflow itself changed.

    An app is a folder app/<name> with chart/Chart.yaml. image/Dockerfile is optional: apps
    without one are chart-only (they deploy upstream images) and the workflow builds no image.
    Writes `apps` (JSON array), `release`, `tag_app` and `tag_version` to $env:GITHUB_OUTPUT when
    set, and returns the same as an object.

.EXAMPLE
    ./.github/scripts/Get-ChangedApps.ps1 -Base origin/main
.EXAMPLE
    ./.github/scripts/Get-ChangedApps.ps1 -Tag ftp-server-v0.1.0
#>
[CmdletBinding()]
param(
    [string]$Tag,       # set for tag pushes
    [string]$Base,      # commit to diff HEAD against
    [switch]$All
)
$ErrorActionPreference = 'Stop'
$repo = (git rev-parse --show-toplevel).Trim()

function Get-ChartField([string]$App, [string]$Field) {
    $m = Select-String -Path "$repo/app/$App/chart/Chart.yaml" -Pattern "^${Field}:\s*[`"']?([^`"'\s]+)"
    if (-not $m) { throw "app/$App/chart/Chart.yaml has no $Field" }
    $m.Matches[0].Groups[1].Value
}

$known = @(Get-ChildItem "$repo/app" -Directory |
    Where-Object { Test-Path "$($_.FullName)/chart/Chart.yaml" } |
    ForEach-Object Name | Sort-Object)

$result = [ordered]@{ apps = @(); release = $false; tag_app = ''; tag_version = '' }

if ($Tag) {
    if ($Tag -notmatch '^(?<app>[a-z0-9][a-z0-9-]*)-v(?<ver>\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?)$') {
        throw "Tag '$Tag' must look like <app>-v<major.minor.patch>, e.g. ftp-server-v0.1.0"
    }
    $app = $Matches.app; $ver = $Matches.ver
    if ($app -notin $known) { throw "Tag '$Tag': no app '$app' (known: $($known -join ', '))" }
    $chartVersion = Get-ChartField $app 'version'
    if ($chartVersion -ne $ver) {
        throw "Tag '$Tag' says $ver but app/$app/chart/Chart.yaml has version $chartVersion. Bump the chart first."
    }
    $result.apps = @($app); $result.release = $true; $result.tag_app = $app; $result.tag_version = $ver
}
else {
    $diffOk = $false
    if (-not $All -and $Base -and $Base -notmatch '^0+$') {
        git cat-file -e "$Base^{commit}" 2>$null
        if ($LASTEXITCODE -eq 0) {
            $changed = @(git diff --name-only $Base HEAD)
            $diffOk = $LASTEXITCODE -eq 0
        }
    }
    if (-not $diffOk -or ($changed | Where-Object { $_ -like '.github/workflows/apps.yml' -or $_ -like '.github/scripts/*' })) {
        $result.apps = $known
    } else {
        $result.apps = @($changed | ForEach-Object { if ($_ -match '^app/([^/]+)/') { $Matches[1] } } |
            Sort-Object -Unique | Where-Object { $_ -in $known })   # deleted apps drop out here
    }
}

if ($env:GITHUB_OUTPUT) {
    "apps=$(ConvertTo-Json -Compress -InputObject @($result.apps))" >> $env:GITHUB_OUTPUT
    "release=$($result.release.ToString().ToLower())" >> $env:GITHUB_OUTPUT
    "tag_app=$($result.tag_app)" >> $env:GITHUB_OUTPUT
    "tag_version=$($result.tag_version)" >> $env:GITHUB_OUTPUT
}
$global:LASTEXITCODE = 0    # git probes above may fail by design; don't fail the CI step
[pscustomobject]$result
