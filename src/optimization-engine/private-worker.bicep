param location string
param automationAccountName string
param automationAccountUrl string
param hybridWorkerGroupName string
param workerSubnetId string
param vmSize string
param vmAlreadyExists bool
param resourceTags object
param adminUsername string = 'aoeadmin'
@secure()
param adminPassword string

var vmName = '${automationAccountName}-worker'

resource nic 'Microsoft.Network/networkInterfaces@2023-11-01' = {
  name: '${vmName}-nic'
  location: location
  tags: resourceTags
  properties: {
    ipConfigurations: [
      {
        name: 'private'
        properties: {
          privateIPAllocationMethod: 'Dynamic'
          subnet: { id: workerSubnetId }
        }
      }
    ]
  }
}

resource vm 'Microsoft.Compute/virtualMachines@2024-07-01' = if (!vmAlreadyExists) {
  name: vmName
  location: location
  tags: resourceTags
  identity: { type: 'SystemAssigned' }
  properties: {
    hardwareProfile: { vmSize: vmSize }
    storageProfile: {
      imageReference: {
        publisher: 'MicrosoftWindowsServer'
        offer: 'WindowsServer'
        sku: '2022-datacenter-core-smalldisk'
        version: 'latest'
      }
      osDisk: {
        createOption: 'FromImage'
        deleteOption: 'Delete'
        managedDisk: { storageAccountType: 'Standard_LRS' }
      }
    }
    osProfile: {
      computerName: 'aoe-worker'
      adminUsername: adminUsername
      adminPassword: adminPassword
      windowsConfiguration: {
        provisionVMAgent: true
        enableAutomaticUpdates: true
      }
    }
    networkProfile: {
      networkInterfaces: [
        {
          id: nic.id
          properties: { deleteOption: 'Delete' }
        }
      ]
    }
  }
}

resource existingVm 'Microsoft.Compute/virtualMachines@2024-07-01' existing = {
  name: vmName
}

resource modules 'Microsoft.Compute/virtualMachines/runCommands@2024-07-01' = {
  parent: existingVm
  name: 'aoe-install-modules'
  location: location
  tags: resourceTags
  properties: {
    source: { script: loadTextContent('Initialize-HybridWorker.ps1') }
    parameters: [
      {
        name: 'ModulesJson'
        value: string(concat(loadJsonContent('upgrade-manifest.json').modules, loadJsonContent('upgrade-manifest.json').privateWorkerSetupModules))
      }
    ]
    timeoutInSeconds: 3600
    asyncExecution: false
    treatFailureAsDeploymentFailure: true
  }
  dependsOn: [vm]
}

resource automation 'Microsoft.Automation/automationAccounts@2023-11-01' existing = {
  name: automationAccountName
}

resource workerGroup 'Microsoft.Automation/automationAccounts/hybridRunbookWorkerGroups@2023-11-01' existing = {
  parent: automation
  name: hybridWorkerGroupName
}

resource worker 'Microsoft.Automation/automationAccounts/hybridRunbookWorkerGroups/hybridRunbookWorkers@2023-11-01' = {
  parent: workerGroup
  name: guid(resourceGroup().id, vmName)
  properties: { vmResourceId: existingVm.id }
  dependsOn: [modules]
}

resource extension 'Microsoft.Compute/virtualMachines/extensions@2024-07-01' = {
  parent: existingVm
  name: 'HybridWorkerForWindows'
  location: location
  tags: resourceTags
  properties: {
    publisher: 'Microsoft.Azure.Automation.HybridWorker'
    type: 'HybridWorkerForWindows'
    typeHandlerVersion: '1.1'
    autoUpgradeMinorVersion: true
    enableAutomaticUpgrade: true
    settings: { AutomationAccountURL: automationAccountUrl }
  }
  dependsOn: [worker]
}

output vmName string = vmName
