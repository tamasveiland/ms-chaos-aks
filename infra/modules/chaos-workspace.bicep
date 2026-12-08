targetScope = 'resourceGroup'

@description('Chaos Studio Workspace name.')
param name string

@description('Region supporting Chaos Studio Workspaces.')
param location string

@description('Resource tags.')
param tags object

@description('AKS-managed node resource group ID, containing the node virtual machine scale sets.')
param discoveryScope string

resource workspace 'Microsoft.Chaos/workspaces@2026-11-01' = {
  name: name
  location: location
  tags: tags
  identity: {
    type: 'SystemAssigned'
  }
  properties: {
    scopes: [
      discoveryScope
    ]
  }
}

output name string = workspace.name
output resourceId string = workspace.id
output principalId string = workspace.identity.principalId
