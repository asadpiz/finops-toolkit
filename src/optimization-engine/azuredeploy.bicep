targetScope = 'subscription'
param rgName string
param readerRoleAssignmentGuid string = guid(subscription().subscriptionId, rgName)
param contributorRoleAssignmentGuid string = guid(rgName)
param projectLocation string

@description('The base URI where artifacts required by this template are located')
param templateLocation string

param storageAccountName string
param automationAccountName string
param sqlServerName string
param sqlServerAlreadyExists bool = false
param sqlDatabaseName string = 'azureoptimization'
param logAnalyticsReuse bool
param logAnalyticsWorkspaceName string
param logAnalyticsWorkspaceRG string
param logAnalyticsRetentionDays int = 120
param sqlBackupRetentionDays int = 7
param userPrincipalName string
param userObjectId string
param sqlAdminPrincipalType string = 'User'
param cloudEnvironment string = 'AzureCloud'
param authenticationOption string = 'ManagedIdentity'

@description('Disable public data-plane access. Create networking and a Windows Hybrid Worker unless existing infrastructure is supplied.')
param enablePrivateNetworking bool = false

@description('Resource ID of an existing subnet for the private endpoints.')
param privateEndpointSubnetId string = ''

@description('Region of the existing virtual network.')
param privateEndpointLocation string = projectLocation

@description('Existing private DNS zone resource IDs keyed by blob, sql, automation, monitor, oms, ods, and agentsvc.')
param privateDnsZoneResourceIds object = {}

@description('Resource ID of the existing Azure Monitor Private Link Scope to associate with the workspace and DCE.')
param monitorPrivateLinkScopeResourceId string = ''

@description('Hybrid Worker group name. Created automatically unless existing networking is supplied.')
param hybridWorkerGroupName string = ''

@description('IPv4 VNet address space for self-contained private deployments, large enough for two /24 subnets.')
param privateNetworkAddressPrefix string = '10.245.0.0/16'

param hybridWorkerVmSize string = 'Standard_B2s_v2'
param hybridWorkerVmAlreadyExists bool = false

@secure()
@description('Windows worker administrator password. The deployment script generates this without saving it.')
param hybridWorkerAdminPassword string = ''

@description('Base time for all automation runbook schedules.')
param baseTime string = utcNow('u')
param resourceTags object

param roleReader string = '/subscriptions/${subscription().subscriptionId}/providers/Microsoft.Authorization/roleDefinitions/acdd72a7-3385-48ef-bd42-f606fba81ae7'

@description('Optional. Enable telemetry to track anonymous module usage trends, monitor for bugs, and improve future releases.')
param enableDefaultTelemetry bool = true

resource rg 'Microsoft.Resources/resourceGroups@2021-04-01' = {
  name: rgName
  location: projectLocation
  tags: resourceTags
  dependsOn: []
}

var createPrivateInfrastructure = enablePrivateNetworking && empty(privateEndpointSubnetId)
var selectedWorkerGroup = empty(hybridWorkerGroupName) ? '${automationAccountName}-workers' : hybridWorkerGroupName

module privateNetwork './private-network.bicep' = if (createPrivateInfrastructure) {
  name: 'aoe-private-network'
  scope: resourceGroup(rgName)
  params: {
    location: projectLocation
    automationAccountName: automationAccountName
    cloudEnvironment: cloudEnvironment
    addressPrefix: privateNetworkAddressPrefix
    resourceTags: resourceTags
  }
  dependsOn: [rg]
}

module resourcesDeployment './azuredeploy-nested.bicep' = {
  name: 'resourcesDeployment'
  scope: resourceGroup(rgName)
  params: {
    projectLocation: projectLocation
    templateLocation: templateLocation
    storageAccountName: storageAccountName
    automationAccountName: automationAccountName
    sqlServerName: sqlServerName
    sqlServerAlreadyExists: sqlServerAlreadyExists
    sqlDatabaseName: sqlDatabaseName
    logAnalyticsReuse: logAnalyticsReuse
    logAnalyticsWorkspaceName: logAnalyticsWorkspaceName
    logAnalyticsWorkspaceRG: logAnalyticsWorkspaceRG
    logAnalyticsRetentionDays: logAnalyticsRetentionDays
    sqlBackupRetentionDays: sqlBackupRetentionDays
    cloudEnvironment: cloudEnvironment
    authenticationOption: authenticationOption
    baseTime: baseTime
    contributorRoleAssignmentGuid: contributorRoleAssignmentGuid
    resourceTags: resourceTags
    userPrincipalName: userPrincipalName
    userObjectId: userObjectId
    sqlAdminPrincipalType: sqlAdminPrincipalType
    enableDefaultTelemetry: enableDefaultTelemetry
    enablePrivateNetworking: enablePrivateNetworking
    privateEndpointSubnetId: createPrivateInfrastructure ? privateNetwork!.outputs.privateEndpointSubnetId : privateEndpointSubnetId
    privateEndpointLocation: privateEndpointLocation
    privateDnsZoneResourceIds: createPrivateInfrastructure ? privateNetwork!.outputs.privateDnsZoneResourceIds : privateDnsZoneResourceIds
    monitorPrivateLinkScopeResourceId: createPrivateInfrastructure ? privateNetwork!.outputs.monitorPrivateLinkScopeResourceId : monitorPrivateLinkScopeResourceId
    hybridWorkerGroupName: selectedWorkerGroup
    createPrivateInfrastructure: createPrivateInfrastructure
  }
  dependsOn: [
    rg
  ]
}

module privateWorker './private-worker.bicep' = if (createPrivateInfrastructure) {
  name: 'aoe-private-worker'
  scope: resourceGroup(rgName)
  params: {
    location: projectLocation
    automationAccountName: automationAccountName
    automationAccountUrl: resourcesDeployment.outputs.automationHybridServiceUrl
    hybridWorkerGroupName: selectedWorkerGroup
    workerSubnetId: privateNetwork!.outputs.workerSubnetId
    vmSize: hybridWorkerVmSize
    vmAlreadyExists: hybridWorkerVmAlreadyExists
    adminPassword: hybridWorkerAdminPassword
    resourceTags: resourceTags
  }
}

resource readerRoleAssignmentGuid_resource 'Microsoft.Authorization/roleAssignments@2018-09-01-preview' = {
  name: readerRoleAssignmentGuid
  properties: {
    roleDefinitionId: roleReader
    principalId: resourcesDeployment.outputs.automationPrincipalId
    principalType: 'ServicePrincipal'
  }
}

output automationPrincipalId string = resourcesDeployment.outputs.automationPrincipalId
output hybridWorkerVmName string = createPrivateInfrastructure ? privateWorker!.outputs.vmName : ''
output hybridWorkerGroupName string = enablePrivateNetworking ? selectedWorkerGroup : ''
