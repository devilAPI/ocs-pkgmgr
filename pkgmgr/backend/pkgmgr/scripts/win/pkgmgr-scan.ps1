<#
.SYNOPSIS
    pkgmgr quick scan - refresh package data without a full inventory.

.DESCRIPTION
    Runs the staged pkgmgr collector (winget + WSL2 brew) and POSTs the rows to
    <ocs-server>/pkgmgr/scan/ together with this machine's name and agent
    serial.  The server ingests them exactly as it would ingest an inventory
    section, so installed packages, pending upgrades and the "last scan" time
    refresh without a reboot and without a full inventory run.

.PARAMETER Token
    The pkgmgr scan token (PkgSettings.quick_scan_token).  It is passed on the
    action command line by the deployment package, never written to disk here.

.PARAMETER ServerUrl
    Optional override of the OCS server URL.  Default: the URL in the local
    agent configuration.

.NOTES
    Deliberately written for Windows PowerShell 3.0+: machines without winget
    (no App Installer) are often older builds, and a "#requires -Version 5.1"
    directive made PowerShell refuse the whole script with a stderr-only error,
    which the deployment engine reports as the unhelpful "Unknown error: No
    output".

    The script writes a line to stdout before doing anything else and every
    failure path prints a reason, so a failing scan is diagnosable from the
    deployment result instead of looking like a silent crash.

    Exit codes: 0 ok / scan posted, 1 scan or post failed.
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)][string]$Token,
    [Parameter(Mandatory = $false)][string]$ServerUrl,
    [Parameter(Mandatory = $false)][int]$TimeoutSeconds = 600
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

# Always the first thing on stdout: even a failure before any work happens
# leaves the deployment result with a readable line.
Write-Output ("pkgmgr-scan: starting on {0} (PowerShell {1})" -f `
    $(if ($env:COMPUTERNAME) { $env:COMPUTERNAME } else { "unknown host" }),
    $PSVersionTable.PSVersion.ToString())

function Write-Failure([string]$Message) {
    Write-Output ("pkgmgr-scan: failed: {0}" -f $Message)
    exit 1
}

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $scriptDir) { $scriptDir = '.' }
$collector = Join-Path $scriptDir 'pkgmgr-collector.ps1'
# $env:ProgramData can be empty in a restricted service context; the literal
# default stays in the list either way.
$agentDirs = @()
if ($env:ProgramData) { $agentDirs += (Join-Path $env:ProgramData 'OCSInventory-Agent') }
$agentDirs += 'C:\ProgramData\OCSInventory-Agent'
$agentDirs = @($agentDirs | Select-Object -Unique)

# Test-Path throws under $ErrorActionPreference = 'Stop' when the path names a
# drive that does not exist, so every probe goes through this.
function Test-PathSafe([string]$Path) {
    try { return (Test-Path -LiteralPath $Path) } catch { return $false }
}

function Get-JsonField([string]$Path, [string]$Name) {
    if (-not (Test-PathSafe $Path)) { return '' }
    try {
        $data = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json
    }
    catch { return '' }
    if ($null -eq $data) { return '' }
    $value = $data.$Name
    if ($null -eq $value) { return '' }
    return [string]$value
}

function Find-First([string]$Leaf) {
    foreach ($dir in $agentDirs) {
        $candidate = ''
        try { $candidate = Join-Path $dir $Leaf } catch { $candidate = '' }
        if ($candidate -and (Test-PathSafe $candidate)) { return $candidate }
    }
    return ''
}

try {
    if (-not $Token) { $Token = $env:PKGMGR_SCAN_TOKEN }
    if (-not $Token) { Write-Failure 'no scan token supplied; refusing to run' }

    if (-not (Test-PathSafe $collector)) {
        Write-Failure ("collector not found at {0} - the pkgmgr bootstrap or an earlier quick scan must stage it" -f $collector)
    }

    if (-not $ServerUrl) {
        $configPath = Find-First 'config.json'
        if ($configPath) { $ServerUrl = Get-JsonField $configPath 'url' }
    }
    if (-not $ServerUrl) {
        Write-Failure ('no OCS server URL found in the agent configuration')
    }
    $endpoint = ($ServerUrl.TrimEnd('/')) + '/pkgmgr/scan/'

    $serialPath = Find-First 'serialNumber.json'
    $serial = if ($serialPath) { Get-JsonField $serialPath 'serial' } else { '' }
    $machineName = $env:COMPUTERNAME
    if (-not $machineName) { $machineName = $env:HOSTNAME }
    if (-not $machineName) { Write-Failure 'cannot determine this machine name' }

    # The collector reports unavailable package managers as rows with their
    # error text; empty output means it could not run at all.
    $collectorOut = ''
    try {
        $collectorOut = & powershell -NoProfile -ExecutionPolicy Bypass -File $collector 2>&1 |
            Out-String -Width 4096
    }
    catch {
        Write-Failure ("collector threw: {0}" -f $_.Exception.Message)
    }
    $collectorText = ($collectorOut | Out-String).Trim()
    if (-not $collectorText) {
        Write-Failure 'collector produced no output (no supported package manager, or the collector failed to start)'
    }
    try {
        $rows = $collectorText | ConvertFrom-Json
    }
    catch {
        $head = $collectorText
        if ($head.Length -gt 300) { $head = $head.Substring(0, 300) }
        Write-Failure ("collector did not return JSON: {0}" -f $head)
    }
    if ($null -eq $rows) { $rows = @() }
    $rowCount = @($rows).Count
    if ($rowCount -eq 0) {
        Write-Failure 'collector returned no package rows for this machine'
    }

    $payload = @{
        name   = $machineName
        serial = $serial
        rows   = @($rows)
    } | ConvertTo-Json -Depth 6 -Compress

    $response = $null
    try {
        $response = Invoke-WebRequest -UseBasicParsing -Method Post -Uri $endpoint `
            -ContentType 'application/json' -TimeoutSec $TimeoutSeconds `
            -Headers @{ 'X-PkgMgr-Scan-Token' = $Token } -Body $payload
    }
    catch {
        $status = ''
        if ($_.Exception.Response -and $_.Exception.Response.StatusCode) {
            $status = [int]$_.Exception.Response.StatusCode
        }
        # Invoke-WebRequest throws before the body is read, which used to hide
        # the server's own explanation ("quick scan is disabled", "invalid scan
        # token", "unknown machine") behind a bare "403 Unzulässig".
        $detail = ''
        try {
            if ($_.ErrorDetails -and $_.ErrorDetails.Message) { $detail = [string]$_.ErrorDetails.Message }
        }
        catch { $detail = '' }
        if (-not $detail) {
            try {
                $stream = $_.Exception.Response.GetResponseStream()
                if ($stream) {
                    $reader = New-Object System.IO.StreamReader($stream)
                    $detail = $reader.ReadToEnd()
                    $reader.Dispose()
                }
            }
            catch { $detail = '' }
        }
        $detail = ($detail -replace '\s+', ' ').Trim()
        if ($detail.Length -gt 300) { $detail = $detail.Substring(0, 300) }
        if (-not $detail) { $detail = $_.Exception.Message }
        $hint = ''
        if ($status -eq 403) { $hint = ' (check pkgmgr Settings: quick scan enabled and the token current)' }
        elseif ($status -eq 404) { $hint = ' (the server does not know this machine name/serial yet)' }
        Write-Failure ("POST {0} failed (status {1}): {2}{3}" -f $endpoint, $status, $detail, $hint)
    }

    $body = ''
    try { $body = $response.Content } catch { $body = '' }
    if ($body.Length -gt 300) { $body = $body.Substring(0, 300) }
    Write-Output ("pkgmgr-scan: posted {0} row(s) to {1} -> {2}" -f $rowCount, $endpoint, $body)
    exit 0
}
catch {
    # Last resort: never let the deployment engine see an empty result.
    Write-Output ("pkgmgr-scan: failed: {0}" -f $_.Exception.Message)
    exit 1
}
