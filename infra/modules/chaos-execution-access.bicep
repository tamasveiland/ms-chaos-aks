targetScope = 'resourceGroup'

@description('Explicitly approved AKS node scale set in this cluster node resource group.')
@minLength(1)
param vmssName string

@description('Chaos Studio Workspace managed identity object ID.')
param principalId string

resource vmss 'Microsoft.Compute/virtualMachineScaleSets@2024-11-01' existing = {
  name: vmssName
}

var roleId = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '9980e02c-c2be-4d73-94e8-173b1dc7cf3c')

resource executionAccess 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(vmss.id, principalId, roleId)
  scope: vmss
  properties: {
    roleDefinitionId: roleId
    principalId: principalId
    principalType: 'ServicePrincipal'
    description: 'Opt-in lab Compute Zone Down execution. Remove explicitly after the approved demo.'
  }
}

output roleAssignmentId string = executionAccess.id
output targetResourceId string = vmss.id
