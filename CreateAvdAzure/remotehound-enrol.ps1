# =============================================================================
# remotehound-enrol.ps1 - runs ON the AVD session host (as SYSTEM) through a managed
# run command. Enrols this host in RemoteHound with a provisioning code
# (RemoteHound docs/user/provisioning.md).
#
# The code must never be a run-command parameter or part of any script text: Windows
# writes PowerShell's command line (events 400/403/600, even for PROTECTED parameters)
# and script text (event 4104) to logs that every signed-in user can read.
# It arrives in one of two ways:
#   new host    custom data (infra/sessionhost.bicep). avd-agent-install.ps1 leaves only
#               the code in C:\AzureData\CustomData.bin (SYSTEM + Administrators only).
#   by hand     remotehound.sh: RhCodeEnc, encrypted to a key that this host made
#               (remotehound-key.ps1, RhCertThumb) and that is deleted here.
# The file or key is removed before anything else happens. The code then lives only in
# this process's environment and goes out only in the X-RemoteHound-Code header.
#
# Exit status (from the RemoteHound script): 0 connected, 2 enrolled but not
# online within 60 s (its service keeps retrying), 1 any other failure.
# =============================================================================
param(
    [string]$RhCodeEnc = '',
    [string]$RhCertThumb = '',
    [string]$RhServer = 'https://rh.aspl.net'
)
$ErrorActionPreference = 'Stop'
$file = 'C:\AzureData\CustomData.bin'
$rc = 1
try {
    if ($RhCodeEnc) {
        $cert = Get-Item "Cert:\LocalMachine\My\$RhCertThumb"
        try {
            $key = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($cert)
            $plain = $key.Decrypt([Convert]::FromBase64String($RhCodeEnc), [System.Security.Cryptography.RSAEncryptionPadding]::OaepSHA256)
        } finally {
            Remove-Item "Cert:\LocalMachine\My\$RhCertThumb" -DeleteKey
        }
        $env:RH_PROVISION_CODE = [Text.Encoding]::ASCII.GetString($plain)
        $plain = $null
    } elseif (Test-Path $file) {
        try { $env:RH_PROVISION_CODE = ([IO.File]::ReadAllText($file) | ConvertFrom-Json).rhProvisionCode }
        finally { Remove-Item $file -Force }
    }
    if ($env:RH_PROVISION_CODE -cnotmatch '^rhp_[a-hjkmnp-z2-9]{32}\z') { throw 'no valid provisioning code was passed' }

    $env:RH_TASKS = 'catalog'   # built-in device tasks; the code's task cap is the ceiling
    $script = [string](Invoke-RestMethod -Headers @{ 'X-RemoteHound-Code' = $env:RH_PROVISION_CODE } "$RhServer/e")
    # The server fills the code into the script it returns ($Code = '...'). Point it at the
    # environment instead, so the text that Windows logs does not hold the code.
    $script = $script.Replace("'" + $env:RH_PROVISION_CODE + "'", '$env:RH_PROVISION_CODE')
    if ($script.Contains($env:RH_PROVISION_CODE)) { throw 'the RemoteHound script still holds the code; not running it' }
    $global:LASTEXITCODE = 0
    Invoke-Expression $script
    $rc = $LASTEXITCODE
} catch {
    Write-Output ('RemoteHound enrolment failed: ' + $_.Exception.Message)
} finally {
    Remove-Item Env:RH_PROVISION_CODE, Env:RH_TASKS -ErrorAction SilentlyContinue
}
Write-Output ('RemoteHound enrolment finished: exit {0} (0 connected, 2 enrolled but not online yet, 1 failed).' -f $rc)
exit $rc
