# =============================================================================
# remotehound-key.ps1 - runs ON the AVD session host (as SYSTEM), first step of
# remotehound.sh. Makes a one-time key pair whose private half cannot leave this host
# and prints the public certificate (base64). remotehound.sh encrypts the provisioning
# code to it; remotehound-enrol.ps1 decrypts the code and deletes the key.
# =============================================================================
$ErrorActionPreference = 'Stop'
# Left over from a run that stopped half way. (-DeleteKey needs the path; it does not work on piped input.)
Get-ChildItem Cert:\LocalMachine\My | Where-Object { $_.Subject -eq 'CN=rh-enrol' } |
    ForEach-Object { Remove-Item "Cert:\LocalMachine\My\$($_.Thumbprint)" -DeleteKey }
$cert = New-SelfSignedCertificate -Subject 'CN=rh-enrol' -CertStoreLocation Cert:\LocalMachine\My `
    -KeyAlgorithm RSA -KeyLength 2048 -KeyExportPolicy NonExportable -KeyUsage KeyEncipherment, DataEncipherment `
    -Provider 'Microsoft Software Key Storage Provider' -NotAfter (Get-Date).AddHours(1)
Write-Output ('CERT ' + $cert.Thumbprint + ' ' + [Convert]::ToBase64String($cert.RawData))
