// Copyright (c) Microsoft Corporation.
// Licensed under the MIT License.

param scopeName string
param workspaceResourceId string
param dataCollectionEndpointResourceId string

resource monitorScope 'Microsoft.Insights/privateLinkScopes@2021-07-01-preview' existing = {
  name: scopeName
}

resource workspaceAssociation 'Microsoft.Insights/privateLinkScopes/scopedResources@2021-07-01-preview' = {
  parent: monitorScope
  name: 'aoe-workspace-${uniqueString(workspaceResourceId)}'
  properties: {
    linkedResourceId: workspaceResourceId
  }
}

resource endpointAssociation 'Microsoft.Insights/privateLinkScopes/scopedResources@2021-07-01-preview' = {
  parent: monitorScope
  name: 'aoe-dce-${uniqueString(dataCollectionEndpointResourceId)}'
  properties: {
    linkedResourceId: dataCollectionEndpointResourceId
  }
}
