targetScope = 'subscription'

@description('Azure Developer CLI environment name.')
@minLength(1)
@maxLength(32)
param environmentName string

@description('Azure region supporting both AKS and Chaos Studio Workspaces.')
param location string

@description('Object ID of the user who will administer this lab cluster.')
@minLength(36)
@maxLength(36)
param principalId string

@description('Local recovery administrator password for the Windows jump box. Use Entra ID for normal sign-in.')
@secure()
@minLength(16)
param jumpBoxAdminPassword string

@description('Number of nodes. Three nodes allow a small lab to span three availability zones.')
@minValue(1)
@maxValue(10)
param nodeCount int = 3

@description('Non-burstable AKS node size. Check regional availability and vCPU quota before changing.')
param nodeVmSize string = 'Standard_D2s_v5'

@description('Opt-in fault execution access. Does not start a scenario. Disabling does not delete an existing role assignment.')
param enableChaosExecution bool = false

@description('Explicitly approved node VMSS name. Required only when enableChaosExecution is true.')
param chaosTargetVmssName string = ''

var suffix = uniqueString(subscription().id, environmentName, location)
var clusterName = 'aks-${environmentName}-${suffix}-private'
var nodeResourceGroupName = 'rg-${environmentName}-${suffix}-private-nodes'
var tags = {
  'azd-env-name': environmentName
  workload: 'aks-chaos-lab'
}

resource resourceGroup 'Microsoft.Resources/resourceGroups@2025-04-01' = {
  name: 'rg-${environmentName}-${suffix}'
  location: location
  tags: tags
}

module network './modules/network.bicep' = {
  name: 'network'
  scope: resourceGroup
  params: {
    name: 'vnet-${environmentName}-${suffix}'
    location: location
    tags: tags
  }
}

module aks 'br/public:avm/res/container-service/managed-cluster:0.15.0' = {
  name: 'aks'
  scope: resourceGroup
  params: {
    name: clusterName
    location: location
    tags: tags
    enableTelemetry: false
    skuName: 'Base'
    skuTier: 'Free'
    managedIdentities: {
      userAssignedResourceIds: [
        network.outputs.clusterIdentityResourceId
      ]
    }
    nodeResourceGroup: nodeResourceGroupName
    enableRBAC: true
    disableLocalAccounts: true
    aadProfile: {
      managed: true
      enableAzureRBAC: true
      tenantID: tenant().tenantId
    }
    publicNetworkAccess: 'Disabled'
    apiServerAccessProfile: {
      enablePrivateCluster: true
      enablePrivateClusterPublicFQDN: false
      privateDNSZone: 'system'
    }
    networkPlugin: 'azure'
    networkPluginMode: 'overlay'
    networkDataplane: 'cilium'
    networkPolicy: 'cilium'
    podCidr: '10.244.0.0/16'
    serviceCidr: '10.0.0.0/16'
    dnsServiceIP: '10.0.0.10'
    loadBalancerSku: 'standard'
    outboundType: 'userAssignedNATGateway'
    primaryAgentPoolProfiles: [
      {
        name: 'system'
        mode: 'System'
        type: 'VirtualMachineScaleSets'
        vnetSubnetResourceId: network.outputs.aksSubnetResourceId
        count: nodeCount
        vmSize: nodeVmSize
        osType: 'Linux'
        osSKU: 'AzureLinux3'
        osDiskType: 'Managed'
        osDiskSizeGB: 64
        enableNodePublicIP: false
        enableAutoScaling: false
        availabilityZones: [
          1
          2
          3
        ]
        maxPods: 30
        upgradeSettings: {
          maxSurge: '1'
        }
      }
    ]
    autoUpgradeProfile: {
      upgradeChannel: 'patch'
      nodeOSUpgradeChannel: 'NodeImage'
    }
    enableOidcIssuerProfile: true
    securityProfile: {
      workloadIdentity: {
        enabled: true
      }
    }
    omsAgentEnabled: false
    enableStorageProfileDiskCSIDriver: true
    enableStorageProfileFileCSIDriver: true
    enableStorageProfileSnapshotController: true
    roleAssignments: [
      {
        principalId: principalId
        principalType: 'User'
        roleDefinitionIdOrName: 'Azure Kubernetes Service Cluster User Role'
      }
      {
        principalId: principalId
        principalType: 'User'
        roleDefinitionIdOrName: 'Azure Kubernetes Service RBAC Cluster Admin'
      }
    ]
  }
}

module management './modules/management.bicep' = {
  name: 'management'
  scope: resourceGroup
  params: {
    name: 'jump-${environmentName}-${suffix}'
    location: location
    tags: tags
    virtualNetworkResourceId: network.outputs.resourceId
    jumpSubnetResourceId: network.outputs.jumpSubnetResourceId
    principalId: principalId
    adminPassword: jumpBoxAdminPassword
  }
}

resource nodeResourceGroup 'Microsoft.Resources/resourceGroups@2025-04-01' existing = {
  name: nodeResourceGroupName
}

module chaos './modules/chaos-workspace.bicep' = {
  name: 'chaos-workspace'
  scope: resourceGroup
  params: {
    name: 'chaos-${environmentName}-${suffix}'
    location: location
    tags: tags
    discoveryScope: nodeResourceGroup.id
  }
  dependsOn: [
    aks
  ]
}

module workspaceAccess './modules/workspace-access.bicep' = {
  name: 'chaos-discovery-access'
  scope: nodeResourceGroup
  params: {
    principalId: chaos.outputs.principalId
  }
}

module chaosExecutionAccess './modules/chaos-execution-access.bicep' = if (enableChaosExecution) {
  name: 'chaos-execution-access'
  scope: nodeResourceGroup
  params: {
    vmssName: chaosTargetVmssName
    principalId: chaos.outputs.principalId
  }
}

output AZURE_LOCATION string = location
output AZURE_RESOURCE_GROUP string = resourceGroup.name
output AZURE_AKS_CLUSTER_NAME string = aks.outputs.name
output AZURE_AKS_CLUSTER_RESOURCE_ID string = aks.outputs.resourceId
output AZURE_AKS_NODE_RESOURCE_GROUP string = nodeResourceGroup.name
output AZURE_CHAOS_WORKSPACE_NAME string = chaos.outputs.name
output AZURE_CHAOS_WORKSPACE_RESOURCE_ID string = chaos.outputs.resourceId
output AZURE_CHAOS_WORKSPACE_PRINCIPAL_ID string = chaos.outputs.principalId
output AZURE_VIRTUAL_NETWORK_RESOURCE_ID string = network.outputs.resourceId
output AZURE_BASTION_NAME string = management.outputs.bastionName
output AZURE_JUMPBOX_NAME string = management.outputs.jumpBoxName
output AZURE_JUMPBOX_RESOURCE_ID string = management.outputs.jumpBoxResourceId
output AZURE_CHAOS_EXECUTION_ROLE_ASSIGNMENT_ID string = enableChaosExecution ? chaosExecutionAccess!.outputs.roleAssignmentId : ''
output AZURE_CHAOS_EXECUTION_TARGET_RESOURCE_ID string = enableChaosExecution ? chaosExecutionAccess!.outputs.targetResourceId : ''
