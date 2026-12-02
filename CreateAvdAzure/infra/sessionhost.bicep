// On-demand AVD session host: Win11 multi-session, TrustedLaunch, Azure AD-joined.
// Run commands register the AVD agent with a fresh host-pool token — so this template
// stays free of versioned DSC artifacts. Used by deploy.sh and by the portal.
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
// When a registration token is supplied, the managed run command below installs +
// registers the AVD agent during provisioning.
@secure()
param registrationToken string = ''
param agentUrl string = 'https://go.microsoft.com/fwlink/?linkid=2310011'
param bootloaderUrl string = 'https://go.microsoft.com/fwlink/?linkid=2311028'
// RemoteHound provisioning code (rhp_…, from Key Vault rhProvisionCodeAvd). When given,
// a second run command enrols the host in RemoteHound after the AVD agent; empty = no
// enrolment. It is sent only in the X-RemoteHound-Code header, never in a URL.
@secure()
param rhProvisionCode string = ''
param rhServerUrl string = 'https://rh.aspl.net'

// Both secrets reach the host as custom data, a file that only SYSTEM and Administrators
// can read and that the scripts delete. NOT as run-command parameters: Windows logs
// PowerShell's command line, protected parameters included, and every signed-in user can
// read that log. Not through a managed identity either: any process on the host could
// then read the secrets from Key Vault for as long as the host lives.
var setupData = base64(string({ registrationToken: registrationToken, rhProvisionCode: rhProvisionCode }))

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
      customData: registrationToken == '' ? null : setupData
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

// Managed run commands, not a CustomScript with an inline -Command: Defender kills that
// long download-and-run command line (Behavior:Win32/Powessere.I) and the extension still
// reports success. Scripts travel as files, the secrets as custom data (above).
// The deployment FAILS when the host does not register.
resource avdAgent 'Microsoft.Compute/virtualMachines/runCommands@2023-09-01' = if (registrationToken != '') {
  parent: vm
  name: 'avd-agent'
  location: location
  dependsOn: [ aadJoin ]
  properties: {
    source: { script: loadTextContent('../avd-agent-install.ps1') }
    parameters: [
      { name: 'AgentUrl', value: agentUrl }
      { name: 'BootLoaderUrl', value: bootloaderUrl }
    ]
    asyncExecution: false
    timeoutInSeconds: 1200
    treatFailureAsDeploymentFailure: true
  }
}

// Same script as ../remotehound.sh. A failed enrolment never fails the deployment.
resource rhEnrol 'Microsoft.Compute/virtualMachines/runCommands@2023-09-01' = if (registrationToken != '' && rhProvisionCode != '') {
  parent: vm
  name: 'rh-enrol'
  location: location
  dependsOn: [ avdAgent ]
  properties: {
    source: { script: loadTextContent('../remotehound-enrol.ps1') }
    parameters: [ { name: 'RhServer', value: rhServerUrl } ]
    asyncExecution: false
    timeoutInSeconds: 900
    treatFailureAsDeploymentFailure: false
  }
}

output vmId string = vm.id
output principalId string = vm.identity.principalId
