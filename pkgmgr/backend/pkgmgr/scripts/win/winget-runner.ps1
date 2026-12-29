# Deprecated shim - kept for one release.
#
# The Windows runner used to be called winget-runner.ps1, back when winget was
# the only provider it could handle.  It runs winget and Chocolatey now and is
# called pkgmgr-runner.ps1.  Deployment packages that were generated before an
# upgrade still call the old file name, so this shim forwards to the new runner
# instead of failing those (usually already queued) jobs with "file not found".
#
# Nothing generates a reference to this file any more: it can be deleted once
# no job built before the upgrade can still run.
$runner = Join-Path $PSScriptRoot 'pkgmgr-runner.ps1'
if (-not (Test-Path -LiteralPath $runner)) {
    Write-Output "FAILURE: pkgmgr-runner.ps1 is missing next to this deprecated winget-runner.ps1 shim."
    exit 4
}
& $runner @args
exit $LASTEXITCODE
