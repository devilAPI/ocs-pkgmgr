$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$script = Join-Path $root 'pkgmgr/backend/pkgmgr/scripts/win/bootstrap.ps1'
$passed = 0
$failed = 0
function Assert-That([bool]$Condition, [string]$Name) {
    if ($Condition) { $script:passed++; Write-Host "ok - $Name" }
    else { $script:failed++; Write-Host "FAIL - $Name" }
}

$tokens = $null
$errors = $null
[System.Management.Automation.Language.Parser]::ParseFile($script, [ref]$tokens, [ref]$errors) > $null
Assert-That ($errors.Count -eq 0) 'bootstrap.ps1 parses'
$source = Get-Content -LiteralPath $script -Raw
Assert-That ($source -match 'SetAccessRuleProtection\(\$true, \$false\)') 'bootstrap replaces inherited ACLs explicitly'
Assert-That ($source -match 'Get-PkgMgrTree' -and $source -match 'SetAccessControl') 'bootstrap repairs every file and directory recursively'
Assert-That ($source -notmatch 'icacls\.exe') 'fragile icacls recursive invocation is not used'
Assert-That ($source -match 'S-1-5-18' -and $source -match 'S-1-5-32-544') 'bootstrap grants SYSTEM and Administrators'
Assert-That ($source -match 'WindowsIdentity.*GetCurrent') 'bootstrap grants the current agent identity'

$pwsh = (Get-Process -Id $PID).Path
$temp = Join-Path ([System.IO.Path]::GetTempPath()) ("pkgmgr-bootstrap-test-" + [guid]::NewGuid().ToString('N'))
$stage = Join-Path $temp 'pkgmgr'
$out = Join-Path $temp 'out.txt'
$err = Join-Path $temp 'err.txt'
New-Item -ItemType Directory -Path $temp -Force | Out-Null
$proc = Start-Process -FilePath $pwsh -ArgumentList @('-NoProfile', '-File', $script, '-StageDir', $stage) -Wait -PassThru -NoNewWindow -RedirectStandardOutput $out -RedirectStandardError $err
Assert-That ($proc.ExitCode -eq 0) 'bootstrap creates directories on a non-Windows fixture host'
Assert-That ((Test-Path -LiteralPath $stage) -and (Test-Path -LiteralPath (Join-Path $stage 'logs')) -and (Test-Path -LiteralPath (Join-Path $stage 'state'))) 'stage, logs and state directories exist'
# read each stream separately: Get-Content -Raw with multiple LiteralPath
# values is unreliable on Windows PowerShell 5.1
$outText = (Get-Content -LiteralPath $out -Raw)
$errText = (Get-Content -LiteralPath $err -Raw)
Assert-That (("$outText`n$errText") -match 'ACL hardening skipped|non-Windows test host') 'non-Windows ACL skip is explicit'

$bad = Join-Path $temp 'not-a-directory'
Set-Content -LiteralPath $bad -Value 'x'
Remove-Item -LiteralPath $out, $err -Force -ErrorAction SilentlyContinue
$proc = Start-Process -FilePath $pwsh -ArgumentList @('-NoProfile', '-File', $script, '-StageDir', $bad) -Wait -PassThru -NoNewWindow -RedirectStandardOutput $out -RedirectStandardError $err
Assert-That ($proc.ExitCode -ne 0) 'unsafe non-directory stage path fails closed'

Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue
Write-Host "`n$passed passed, $failed failed"
if ($failed -gt 0) { exit 1 }
exit 0
