targetScope = 'resourceGroup'

@description('Windows jump box name.')
param name string

@description('Resource location.')
param location string

@description('Resource tags.')
param tags object

@description('Virtual network shared with the private AKS cluster.')
param virtualNetworkResourceId string

@description('Jump box subnet resource ID.')
param jumpSubnetResourceId string

@description('User object ID granted Entra administrator sign-in to the VM.')
param principalId string

@description('Local recovery administrator password.')
@secure()
param adminPassword string

var setupScript = base64(loadTextContent('../scripts/setup-jumpbox.ps1'))

module bastion 'br/public:avm/res/network/bastion-host:0.8.2' = {
  name: 'bastion'
  params: {
    name: '${name}-bastion'
    location: location
    tags: tags
    enableTelemetry: false
    virtualNetworkResourceId: virtualNetworkResourceId
    skuName: 'Basic'
    enableFileCopy: false
  }
}

module jumpBox 'br/public:avm/res/compute/virtual-machine:0.23.0' = {
  name: 'jump-box'
  params: {
    name: name
    computerName: 'aks-jumpbox'
    location: location
    tags: tags
    enableTelemetry: false
    osType: 'Windows'
    vmSize: 'Standard_D2s_v5'
    availabilityZone: -1
    adminUsername: 'labadmin'
    adminPassword: adminPassword
    imageReference: {
      publisher: 'MicrosoftWindowsServer'
      offer: 'WindowsServer'
      sku: '2025-datacenter-azure-edition'
      version: 'latest'
    }
    osDisk: {
      diskSizeGB: 128
      managedDisk: {
        storageAccountType: 'StandardSSD_LRS'
      }
      deleteOption: 'Delete'
    }
    securityType: 'TrustedLaunch'
    secureBootEnabled: true
    vTpmEnabled: true
    bootDiagnostics: true
    nicConfigurations: [
      {
        nicSuffix: '-nic'
        deleteOption: 'Delete'
        ipConfigurations: [
          {
            name: 'ipconfig'
            subnetResourceId: jumpSubnetResourceId
          }
        ]
      }
    ]
    managedIdentities: {
      systemAssigned: true
    }
    extensionAadJoinConfig: {
      enabled: true
    }
    extensionCustomScriptConfig: {
      name: 'setup-management-tools'
      settings: {
        commandToExecute: 'powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "& ([scriptblock]::Create([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(\'${setupScript}\'))))"'
      }
    }
    roleAssignments: [
      {
        principalId: principalId
        principalType: 'User'
        roleDefinitionIdOrName: 'Virtual Machine Administrator Login'
      }
    ]
  }
}

output bastionName string = bastion.outputs.name
output jumpBoxName string = jumpBox.outputs.name
output jumpBoxResourceId string = jumpBox.outputs.resourceId
