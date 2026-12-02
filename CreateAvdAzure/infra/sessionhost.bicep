// On-demand AVD session host: Win11 multi-session, TrustedLaunch, Azure AD-joined.
// The AVD agent is registered post-deploy via run-command (deploy.sh / portal) with a
// fresh host-pool token — so this template stays free of versioned DSC artifacts.
param location string
param shName string
param vmSize string
param adminUser string
@secure()
param adminPassword string
param subnetId string
param imagePublisher string = 'microsoftwindowsdesktop'
param imageOffer string = 'windows-11'
// 24H2: Windows 11 Enterprise 23H2 left servicing in Nov 2026. The AVD image is ~127 GB,
// so the OS disk cannot be smaller than the image.
param imageSku string = 'win11-24h2-avd'
// Live hosts run Standard SSD (cheaper while deallocated); Premium_LRS for performance.
@allowed([ 'Standard_LRS', 'StandardSSD_LRS', 'Premium_LRS' ])
param osDiskType string = 'StandardSSD_LRS'
// When a registration token is supplied (portal deploy), a CustomScript installs +
// registers the AVD agent during provisioning — so the host self-registers, no
// post-deploy run-command needed. (deploy.sh leaves this empty and uses run-command.)
@secure()
param registrationToken string = ''
param agentUrl string = 'https://go.microsoft.com/fwlink/?linkid=2310011'
param bootloaderUrl string = 'https://go.microsoft.com/fwlink/?linkid=2311028'
// RemoteHound provisioning code (rhp_…, from Key Vault rhProvisionCodeAvd). When given
// (portal deploy), the same CustomScript enrols the host in RemoteHound after the AVD
// agent; empty = no enrolment. It only travels in protectedSettings (encrypted, never
// shown in the extension's view) and in the X-RemoteHound-Code header, never in a URL.
// A failed enrolment is printed but never fails the extension or the deployment.
@secure()
param rhProvisionCode string = ''
param rhServerUrl string = 'https://rh.aspl.net'

// Waits for the agent to register (up to 5 min) and never restarts it: a restart in the
// middle of registering ends in NAME_ALREADY_REGISTERED (see ../deploy.sh step 10).
var avdInstallPs = 'New-Item -ItemType Directory -Force -Path C:\\AVDAgent | Out-Null; Invoke-WebRequest -Uri \'${agentUrl}\' -OutFile C:\\AVDAgent\\agent.msi -UseBasicParsing; Invoke-WebRequest -Uri \'${bootloaderUrl}\' -OutFile C:\\AVDAgent\\boot.msi -UseBasicParsing; Start-Process msiexec.exe -Wait -ArgumentList \'/i C:\\AVDAgent\\agent.msi /quiet /norestart REGISTRATIONTOKEN=${registrationToken}\'; Start-Process msiexec.exe -Wait -ArgumentList \'/i C:\\AVDAgent\\boot.msi /quiet /norestart\'; for ($i = 0; $i -lt 60; $i++) { if ((Get-ItemProperty \'HKLM:\\SOFTWARE\\Microsoft\\RDInfraAgent\' -ErrorAction SilentlyContinue).IsRegistered -eq 1) { break }; if ((Get-Service RDAgentBootLoader -ErrorAction SilentlyContinue).Status -eq \'Stopped\') { Start-Service RDAgentBootLoader -ErrorAction SilentlyContinue }; Start-Sleep 5 }'
// Same as ../remotehound-enrol.ps1 (RemoteHound docs/user/provisioning.md, Windows form).
// Single quotes only: the whole script sits inside -Command "…".
var rhEnrolPs = empty(rhProvisionCode) ? '' : '; try { $env:RH_PROVISION_CODE = \'${rhProvisionCode}\'; $env:RH_TASKS = \'catalog\'; $global:LASTEXITCODE = 0; irm -Headers @{ \'X-RemoteHound-Code\' = $env:RH_PROVISION_CODE } \'${rhServerUrl}/e\' -ErrorAction Stop | iex; Write-Output (\'RemoteHound enrolment exit \' + $LASTEXITCODE) } catch { Write-Output (\'RemoteHound enrolment failed: \' + $_.Exception.Message) } finally { Remove-Item Env:RH_PROVISION_CODE, Env:RH_TASKS -ErrorAction SilentlyContinue }'
var avdInstallCmd = 'powershell -ExecutionPolicy Unrestricted -NoProfile -Command "${avdInstallPs}${rhEnrolPs}"'

resource nic 'Microsoft.Network/networkInterfaces@2023-09-01' = {
  name: '${shName}-nic'
  location: location
  properties: {
    ipConfigurations: [
      {
        name: 'ipconfig1'
        properties: {
          privateIPAllocationMethod: 'Dynamic'
          subnet: { id: subnetId }
        }
      }
    ]
  }
}

resource vm 'Microsoft.Compute/virtualMachines@2023-09-01' = {
  name: shName
  location: location
  identity: { type: 'SystemAssigned' }
  properties: {
    hardwareProfile: { vmSize: vmSize }
    osProfile: {
      computerName: shName
      adminUsername: adminUser
      adminPassword: adminPassword
    }
    storageProfile: {
      imageReference: {
        publisher: imagePublisher
        offer: imageOffer
        sku: imageSku
        version: 'latest'
      }
      osDisk: {
        name: '${shName}-osdisk'
        createOption: 'FromImage'
        managedDisk: { storageAccountType: osDiskType }
      }
    }
    networkProfile: { networkInterfaces: [ { id: nic.id } ] }
    securityProfile: {
      securityType: 'TrustedLaunch'
      uefiSettings: { secureBootEnabled: true, vTpmEnabled: true }
    }
  }
}

// Azure AD join (lets users sign in with their AAD account; needs system identity).
resource aadJoin 'Microsoft.Compute/virtualMachines/extensions@2023-09-01' = {
  parent: vm
  name: 'AADLoginForWindows'
  location: location
  properties: {
    publisher: 'Microsoft.Azure.ActiveDirectory'
    type: 'AADLoginForWindows'
    typeHandlerVersion: '2.0'
    autoUpgradeMinorVersion: true
  }
}

// Install + register the AVD agent during provisioning (only when a token is given),
// then enrol in RemoteHound when rhProvisionCode is given.
resource avdAgent 'Microsoft.Compute/virtualMachines/extensions@2023-09-01' = if (registrationToken != '') {
  parent: vm
  name: 'InstallAVDAgent'
  location: location
  dependsOn: [ aadJoin ]
  properties: {
    publisher: 'Microsoft.Compute'
    type: 'CustomScriptExtension'
    typeHandlerVersion: '1.10'
    autoUpgradeMinorVersion: true
    protectedSettings: {
      commandToExecute: avdInstallCmd
    }
  }
}

output vmId string = vm.id
output principalId string = vm.identity.principalId
