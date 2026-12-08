targetScope = 'resourceGroup'

@description('Virtual network name.')
param name string

@description('Resource location.')
param location string

@description('Resource tags.')
param tags object

module clusterIdentity 'br/public:avm/res/managed-identity/user-assigned-identity:0.6.0' = {
  name: 'cluster-identity'
  params: {
    name: '${name}-aks'
    location: location
    tags: tags
    enableTelemetry: false
  }
}

module jumpNsg 'br/public:avm/res/network/network-security-group:0.5.4' = {
  name: 'jump-nsg'
  params: {
    name: '${name}-jump-nsg'
    location: location
    tags: tags
    enableTelemetry: false
    securityRules: [
      {
        name: 'AllowRdpFromBastion'
        properties: {
          priority: 100
          direction: 'Inbound'
          access: 'Allow'
          protocol: 'Tcp'
          sourceAddressPrefix: '10.20.2.0/26'
          sourcePortRange: '*'
          destinationAddressPrefix: '*'
          destinationPortRange: '3389'
        }
      }
      {
        name: 'DenyOtherInbound'
        properties: {
          priority: 200
          direction: 'Inbound'
          access: 'Deny'
          protocol: '*'
          sourceAddressPrefix: '*'
          sourcePortRange: '*'
          destinationAddressPrefix: '*'
          destinationPortRange: '*'
        }
      }
    ]
  }
}

module nat 'br/public:avm/res/network/nat-gateway:2.1.1' = {
  name: 'outbound-nat'
  params: {
    name: '${name}-nat'
    location: location
    tags: tags
    availabilityZone: -1
    enableTelemetry: false
    publicIPAddresses: [
      {
        name: '${name}-egress-pip'
      }
    ]
  }
}

module virtualNetwork 'br/public:avm/res/network/virtual-network:0.10.2' = {
  name: 'virtual-network'
  params: {
    name: name
    location: location
    tags: tags
    enableTelemetry: false
    addressPrefixes: [
      '10.20.0.0/16'
    ]
    subnets: [
      {
        name: 'aks'
        addressPrefix: '10.20.0.0/23'
        defaultOutboundAccess: false
        natGatewayResourceId: nat.outputs.resourceId
      }
      {
        name: 'AzureBastionSubnet'
        addressPrefix: '10.20.2.0/26'
      }
      {
        name: 'jump'
        addressPrefix: '10.20.3.0/24'
        defaultOutboundAccess: false
        networkSecurityGroupResourceId: jumpNsg.outputs.resourceId
        natGatewayResourceId: nat.outputs.resourceId
      }
    ]
    roleAssignments: [
      {
        principalId: clusterIdentity.outputs.principalId
        principalType: 'ServicePrincipal'
        roleDefinitionIdOrName: 'Network Contributor'
      }
    ]
  }
}

output resourceId string = virtualNetwork.outputs.resourceId
output aksSubnetResourceId string = '${virtualNetwork.outputs.resourceId}/subnets/aks'
output jumpSubnetResourceId string = '${virtualNetwork.outputs.resourceId}/subnets/jump'
output clusterIdentityResourceId string = clusterIdentity.outputs.resourceId
