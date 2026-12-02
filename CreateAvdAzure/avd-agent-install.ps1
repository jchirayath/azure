# =============================================================================
# avd-agent-install.ps1 - runs ON a new AVD session host (as SYSTEM) through the
# managed run command in infra/sessionhost.bicep (portal Deploy). Installs the AVD
# agent and boot loader and waits until the host has registered with its pool.
#
# The registration token arrives as the PROTECTED run-command parameter
# RegistrationToken, so Azure keeps it encrypted. It is never printed.
#
# Exit status: 0 registered, 1 anything else (the run command then fails the
# deployment, so a host that cannot serve desktops never looks like a success).
#
# Never restart the agent here: a restart in the middle of registering ends in
# NAME_ALREADY_REGISTERED (see CLAUDE.md gotchas).
# =============================================================================
param(
    [string]$RegistrationToken = '',
    [string]$AgentUrl = 'https://go.microsoft.com/fwlink/?linkid=2310011',
    [string]$BootLoaderUrl = 'https://go.microsoft.com/fwlink/?linkid=2311028'
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
if (-not $RegistrationToken) { Write-Output 'AVD agent: no registration token was passed.'; exit 1 }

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
if ($registered -ne 1) { exit 1 }
exit 0
