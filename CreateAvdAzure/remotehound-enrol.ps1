# =============================================================================
# remotehound-enrol.ps1 - runs ON the AVD session host (as SYSTEM) through the
# managed run command that ./remotehound.sh creates. Enrols this host in
# RemoteHound with a provisioning code (RemoteHound docs/user/provisioning.md).
#
# The code arrives as the PROTECTED run-command parameter RhCode (a managed run
# command passes Windows parameters to the script as named arguments), so Azure
# keeps it encrypted and never shows it in the run command's view. It is moved
# into $env:RH_PROVISION_CODE, sent only in the X-RemoteHound-Code header (never
# in a URL), never printed, and removed when done.
#
# Exit status (from the RemoteHound script): 0 connected, 2 enrolled but not
# online within 60 s (its service keeps retrying), 1 any other failure.
# =============================================================================
param(
    [string]$RhCode = '',
    [string]$RhServer = 'https://rh.aspl.net'
)
$ErrorActionPreference = 'Stop'
if (-not $RhCode) { Write-Output 'RemoteHound: no provisioning code was passed; nothing to do.'; exit 1 }

$env:RH_PROVISION_CODE = $RhCode
Remove-Variable RhCode
$env:RH_TASKS = 'catalog'   # built-in device tasks; the code's task cap is the ceiling
$global:LASTEXITCODE = 0
$rc = 1
try {
    irm -Headers @{ 'X-RemoteHound-Code' = $env:RH_PROVISION_CODE } "$RhServer/e" | iex
    $rc = $LASTEXITCODE
} catch {
    Write-Output ('RemoteHound enrolment failed: ' + $_.Exception.Message)
} finally {
    Remove-Item Env:RH_PROVISION_CODE, Env:RH_TASKS -ErrorAction SilentlyContinue
}
Write-Output ('RemoteHound enrolment finished: exit {0} (0 connected, 2 enrolled but not online yet, 1 failed).' -f $rc)
exit $rc
