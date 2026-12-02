# =============================================================================
# avd-agent-install.ps1 - runs ON a new AVD session host (as SYSTEM) through the
# managed run command in infra/sessionhost.bicep. Installs the AVD
# agent and boot loader and waits until the host has registered with its pool.
#
# The registration token arrives as custom data: C:\AzureData\CustomData.bin, readable by
# SYSTEM and Administrators only. Not as a run-command parameter: Windows logs the whole
# PowerShell command line, protected parameters included, where every signed-in user can
# read it. The file is deleted before the install starts; when it also holds a RemoteHound
# code, only that is written back, for remotehound-enrol.ps1, which deletes it.
#
# Exit status: 0 registered, 1 anything else (the run command then fails the
# deployment, so a host that cannot serve desktops never looks like a success).
#
# Never restart the agent here: a restart in the middle of registering ends in
# NAME_ALREADY_REGISTERED (see CLAUDE.md gotchas).
# =============================================================================
param(
    [string]$AgentUrl = 'https://go.microsoft.com/fwlink/?linkid=2310011',
    [string]$BootLoaderUrl = 'https://go.microsoft.com/fwlink/?linkid=2311028'
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$file = 'C:\AzureData\CustomData.bin'
try {
    $text = [IO.File]::ReadAllText($file).Trim([char[]]@(0, 32, 13, 10))
    Remove-Item $file -Force
    # Windows may keep custom data as the base64 text it was sent as.
    if ($text -match '^[A-Za-z0-9+/=]+$') { $text = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($text)) }
    $data = $text | ConvertFrom-Json
    $RegistrationToken = $data.registrationToken
    if (-not $RegistrationToken) { throw 'it holds no registration token' }
    if ($data.rhProvisionCode) {
        [IO.File]::WriteAllText($file, (@{ rhProvisionCode = $data.rhProvisionCode } | ConvertTo-Json -Compress))
    }
} catch {
    Remove-Item $file -Force -ErrorAction SilentlyContinue
    Write-Output ('AVD agent: could not read the custom data: ' + $_.Exception.GetType().Name)
    exit 1
}

function Install-Msi([string]$Path, [string]$Extra) {
    $p = Start-Process msiexec.exe -Wait -PassThru -ArgumentList "/i `"$Path`" /quiet /norestart $Extra"
    # 3010: installed, reboot needed later.
    if ($p.ExitCode -notin 0, 3010) { throw "$(Split-Path $Path -Leaf): msiexec exit $($p.ExitCode)" }
    Write-Output "$(Split-Path $Path -Leaf) installed (exit $($p.ExitCode))"
}

$dir = 'C:\AVDAgent'
$key = 'HKLM:\SOFTWARE\Microsoft\RDInfraAgent'
try {
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    Invoke-WebRequest -Uri $AgentUrl -OutFile "$dir\agent.msi" -UseBasicParsing
    Invoke-WebRequest -Uri $BootLoaderUrl -OutFile "$dir\boot.msi" -UseBasicParsing
    Install-Msi "$dir\agent.msi" "REGISTRATIONTOKEN=$RegistrationToken"
    Install-Msi "$dir\boot.msi" ''
} catch {
    Remove-Item $file -Force -ErrorAction SilentlyContinue
    Write-Output ('AVD agent install failed: ' + $_.Exception.Message)
    exit 1
}

$registered = 0
for ($i = 0; $i -lt 60; $i++) {   # up to 5 min
    $registered = [int](Get-ItemProperty $key -ErrorAction SilentlyContinue).IsRegistered
    if ($registered -eq 1) { break }
    if ((Get-Service RDAgentBootLoader -ErrorAction SilentlyContinue).Status -eq 'Stopped') {
        Start-Service RDAgentBootLoader -ErrorAction SilentlyContinue
    }
    Start-Sleep 5
}
Write-Output ("IsRegistered=$registered RDAgentBootLoader=" + (Get-Service RDAgentBootLoader -ErrorAction SilentlyContinue).Status)
if ($registered -ne 1) { Remove-Item $file -Force -ErrorAction SilentlyContinue; exit 1 }
exit 0
