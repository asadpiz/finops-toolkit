param location string
param automationAccountName string
param cloudEnvironment string
param addressPrefix string
param resourceTags object

var suffix = cloudEnvironment == 'AzureUSGovernment' ? {
  automation: 'azure-automation.us'
  monitor: 'azure.us'
} : {
  automation: 'azure-automation.net'
  monitor: 'azure.com'
}
var zones = {
  blob: 'privatelink.blob.${environment().suffixes.storage}'
  sql: 'privatelink${startsWith(environment().suffixes.sqlServerHostname, '.') ? '' : '.'}${environment().suffixes.sqlServerHostname}'
  automation: 'privatelink.${suffix.automation}'
  monitor: 'privatelink.monitor.${suffix.monitor}'
  oms: 'privatelink.oms.opinsights.${suffix.monitor}'
  ods: 'privatelink.ods.opinsights.${suffix.monitor}'
  agentsvc: 'privatelink.agentsvc.${suffix.automation}'
}

resource outboundIp 'Microsoft.Network/publicIPAddresses@2023-11-01' = {
  name: '${automationAccountName}-egress-ip'
  location: location
  tags: resourceTags
  sku: { name: 'Standard' }
  properties: { publicIPAllocationMethod: 'Static' }
}

resource nat 'Microsoft.Network/natGateways@2023-11-01' = {
  name: '${automationAccountName}-nat'
  location: location
  tags: resourceTags
  sku: { name: 'Standard' }
  properties: {
    publicIpAddresses: [{ id: outboundIp.id }]
  }
}

resource workerNsg 'Microsoft.Network/networkSecurityGroups@2023-11-01' = {
  name: '${automationAccountName}-worker-nsg'
  location: location
  tags: resourceTags
  properties: {
    securityRules: [
      {
        name: 'DenyInbound'
        properties: {
          priority: 4000
          direction: 'Inbound'
          access: 'Deny'
          protocol: '*'
          sourcePortRange: '*'
          destinationPortRange: '*'
          sourceAddressPrefix: '*'
          destinationAddressPrefix: '*'
        }
      }
    ]
  }
}

resource vnet 'Microsoft.Network/virtualNetworks@2023-11-01' = {
  name: '${automationAccountName}-vnet'
  location: location
  tags: resourceTags
  properties: {
    addressSpace: { addressPrefixes: [addressPrefix] }
    subnets: [
      {
        name: 'workers'
        properties: {
          addressPrefix: cidrSubnet(addressPrefix, 24, 0)
          defaultOutboundAccess: false
          natGateway: { id: nat.id }
          networkSecurityGroup: { id: workerNsg.id }
        }
      }
      {
        name: 'private-endpoints'
        properties: {
          addressPrefix: cidrSubnet(addressPrefix, 24, 1)
          defaultOutboundAccess: false
          privateEndpointNetworkPolicies: 'Disabled'
        }
      }
    ]
  }
}

resource dnsZones 'Microsoft.Network/privateDnsZones@2020-06-01' = [for zone in items(zones): {
  name: zone.value
  location: 'global'
  tags: resourceTags
}]

resource dnsLinks 'Microsoft.Network/privateDnsZones/virtualNetworkLinks@2020-06-01' = [for (zone, i) in items(zones): {
  parent: dnsZones[i]
  name: automationAccountName
  location: 'global'
  properties: {
    registrationEnabled: false
    virtualNetwork: { id: vnet.id }
  }
}]

resource monitorScope 'Microsoft.Insights/privateLinkScopes@2021-07-01-preview' = {
  name: '${automationAccountName}-ampls'
  location: 'global'
  tags: resourceTags
  properties: {
    accessModeSettings: {
      queryAccessMode: 'PrivateOnly'
      ingestionAccessMode: 'PrivateOnly'
    }
  }
}

output privateEndpointSubnetId string = '${vnet.id}/subnets/private-endpoints'
output workerSubnetId string = '${vnet.id}/subnets/workers'
output privateDnsZoneResourceIds object = toObject(items(zones), zone => zone.key, zone => resourceId('Microsoft.Network/privateDnsZones', zone.value))
output monitorPrivateLinkScopeResourceId string = monitorScope.id
