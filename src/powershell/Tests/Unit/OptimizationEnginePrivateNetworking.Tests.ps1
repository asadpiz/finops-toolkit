# Copyright (c) Microsoft Corporation.
# Licensed under the MIT License.

Describe 'Optimization Engine private networking' {
    BeforeAll {
        $repoRoot = (Resolve-Path "$PSScriptRoot/../../../..").Path
        $enginePath = Join-Path $repoRoot 'src/optimization-engine'
        $tokens = $null
        $parseErrors = $null
        $scriptAst = [System.Management.Automation.Language.Parser]::ParseFile(
            (Join-Path $enginePath 'Deploy-AzureOptimizationEngine.ps1'), [ref]$tokens, [ref]$parseErrors)
        if ($parseErrors) { throw ($parseErrors | Out-String) }
        foreach ($name in @('Assert-PrivateNetworkingSettings', 'ConvertTo-Hashtable'))
        {
            $functionAst = $scriptAst.Find({
                param($node)
                $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name
            }, $true)
            . ([scriptblock]::Create($functionAst.Extent.Text))
        }
        $resourcePrefix = '/subscriptions/test-sub/resourceGroups/network/providers'
        $validSettings = @{
            AzureEnvironment = 'AzureCloud'
            PrivateEndpointSubnetId = "$resourcePrefix/Microsoft.Network/virtualNetworks/vnet/subnets/endpoints"
            MonitorPrivateLinkScopeResourceId = "$resourcePrefix/Microsoft.Insights/privateLinkScopes/monitor"
            HybridWorkerGroupName = 'aoe-workers'
            PrivateDnsZoneResourceIds = @{}
        }
        foreach ($zone in @('blob', 'sql', 'automation', 'monitor', 'oms', 'ods', 'agentsvc'))
        {
            $validSettings.PrivateDnsZoneResourceIds[$zone] = "$resourcePrefix/Microsoft.Network/privateDnsZones/$zone.example"
        }
    }

    It 'Accepts complete existing-network settings' {
        { Assert-PrivateNetworkingSettings @validSettings } | Should -Not -Throw
    }

    It 'Creates private infrastructure when existing resource IDs are omitted' {
        { Assert-PrivateNetworkingSettings -AzureEnvironment AzureCloud } | Should -Not -Throw
    }

    It 'Rejects partially supplied existing infrastructure rather than ignoring it' {
        { Assert-PrivateNetworkingSettings -AzureEnvironment AzureCloud -MonitorPrivateLinkScopeResourceId $validSettings.MonitorPrivateLinkScopeResourceId } |
            Should -Throw '*settings together*'
        { Assert-PrivateNetworkingSettings -AzureEnvironment AzureCloud -PrivateDnsZoneResourceIds $validSettings.PrivateDnsZoneResourceIds } |
            Should -Throw '*settings together*'
    }

    It 'Rejects a missing <zone> DNS zone before deployment' -ForEach @(
        @{ zone = 'blob' }, @{ zone = 'sql' }, @{ zone = 'automation' }, @{ zone = 'monitor' },
        @{ zone = 'oms' }, @{ zone = 'ods' }, @{ zone = 'agentsvc' }
    ) {
        $settings = $validSettings.Clone()
        $settings.PrivateDnsZoneResourceIds = $validSettings.PrivateDnsZoneResourceIds.Clone()
        $settings.PrivateDnsZoneResourceIds.Remove($zone)
        { Assert-PrivateNetworkingSettings @settings } | Should -Throw "*PrivateDnsZoneResourceIds.$zone*"
    }

    It 'Rejects invalid <setting> settings' -ForEach @(
        @{ setting = 'PrivateEndpointSubnetId'; value = '/not-a-subnet'; message = '*PrivateEndpointSubnetId*' },
        @{ setting = 'MonitorPrivateLinkScopeResourceId'; value = '/not-a-scope'; message = '*MonitorPrivateLinkScopeResourceId*' },
        @{ setting = 'HybridWorkerGroupName'; value = ' '; message = '*HybridWorkerGroupName*' },
        @{ setting = 'AzureEnvironment'; value = 'AzureChinaCloud'; message = '*not available*' }
    ) {
        $settings = $validSettings.Clone()
        $settings[$setting] = $value
        { Assert-PrivateNetworkingSettings @settings } | Should -Throw $message
    }

    It 'Preserves private settings through deployment-state serialization' {
        $state = @{ EnablePrivateNetworking = $true; PrivateDnsZoneResourceIds = $validSettings.PrivateDnsZoneResourceIds }
        $restored = ConvertTo-Hashtable -InputObject ($state | ConvertTo-Json | ConvertFrom-Json)
        $restored.PrivateDnsZoneResourceIds | Should -BeOfType [hashtable]
        $restored.PrivateDnsZoneResourceIds['blob'] | Should -Be $validSettings.PrivateDnsZoneResourceIds.blob
        [bool]$restored.EnablePrivateNetworking | Should -BeTrue
    }

    It 'Does not discover public IPs or create or remove public SQL firewall rules in private mode' {
        function Invoke-WebRequest { throw 'Unexpected public IP lookup' }
        function New-AzSqlServerFirewallRule { throw 'Unexpected firewall creation' }
        function Remove-AzSqlServerFirewallRule { throw 'Unexpected firewall removal' }
        $EnablePrivateNetworking = $true
        $sqlServerName = 'aoe-sql'
        $firewallGuards = $scriptAst.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.IfStatementAst] -and
            $node.Clauses[0].Item1.Extent.Text -match 'EnablePrivateNetworking' -and
            $node.Extent.Text -match '(New|Remove)-AzSqlServerFirewallRule'
        }, $true)
        $firewallGuards.Count | Should -Be 3
        foreach ($guard in $firewallGuards)
        {
            { & ([scriptblock]::Create($guard.Extent.Text)) } | Should -Not -Throw
        }
    }

    It 'Does not create an unassociated public DCE during a private partial upgrade' {
        function New-AzDataCollectionEndpoint { throw 'Unexpected public DCE creation' }
        $EnablePrivateNetworking = $true
        $dce = $null
        $dceGuard = $scriptAst.Find({
            param($node)
            $node -is [System.Management.Automation.Language.IfStatementAst] -and
            $node.Clauses[0].Item1.Extent.Text -eq '$null -eq $dce'
        }, $true)
        { & ([scriptblock]::Create($dceGuard.Extent.Text)) } | Should -Throw '*full private deployment*'
    }

    It 'Uses the management plane for private upgrade containers without requiring storage connectivity' {
        function Get-AzStorageContainer { throw 'Unexpected storage data-plane read' }
        function New-AzStorageContainer { throw 'Unexpected storage data-plane write' }
        function Get-AzRmStorageContainer { param($ResourceGroupName, $StorageAccountName) }
        function New-AzRmStorageContainer { param($ResourceGroupName, $StorageAccountName, $Name, $PublicAccess) }
        $EnablePrivateNetworking = $true
        $resourceGroupName = 'aoe-rg'
        $storageAccountName = 'aoesa'
        $container = 'inventory'
        $guards = $scriptAst.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.IfStatementAst] -and
            $node.Clauses[0].Item1.Extent.Text -eq '$EnablePrivateNetworking' -and
            $node.Extent.Text -match '(Get|New)-AzRmStorageContainer'
        }, $true)
        $guards.Count | Should -Be 2
        foreach ($guard in $guards)
        {
            { & ([scriptblock]::Create($guard.Extent.Text)) } | Should -Not -Throw
        }
    }

    It 'Rejects a reused workspace in a different region from the private DCE' {
        $privateWorkspace = [pscustomobject]@{ Location = 'eastus' }
        $targetLocation = 'westus'
        $regionGuard = $scriptAst.Find({
            param($node)
            $node -is [System.Management.Automation.Language.IfStatementAst] -and
            $node.Clauses[0].Item1.Extent.Text -eq '$privateWorkspace.Location -ne $targetLocation'
        }, $true)
        { & ([scriptblock]::Create($regionGuard.Extent.Text)) } | Should -Throw '*Set TargetLocation to eastus*'
    }

    It 'Treats ingestion configuration failure as a private deployment failure' {
        $EnablePrivateNetworking = $true
        $catchAst = $scriptAst.Find({
            param($node)
            $node -is [System.Management.Automation.Language.CatchClauseAst] -and
            $node.Extent.Text -match 'Private deployment could not configure Log Analytics'
        }, $true)
        {
            try { throw 'ingestion setup failed' }
            catch { & ([scriptblock]::Create(($catchAst.Body.Statements.Extent.Text -join "`n"))) }
        } | Should -Throw '*Private deployment could not configure Log Analytics*ingestion setup failed*'
    }

    It 'Propagates SQL control-table setup failures instead of reporting ingestion setup success' {
        $setupAst = [System.Management.Automation.Language.Parser]::ParseFile(
            (Join-Path $enginePath 'Setup-LogAnalyticsTablesAndDCRs.ps1'), [ref]$null, [ref]$null)
        $catchAst = $setupAst.Find({
            param($node)
            $node -is [System.Management.Automation.Language.CatchClauseAst] -and
            $node.Extent.Text -match 'Could not update SQL control table'
        }, $true)
        {
            try { throw 'SQL access denied' }
            catch { & ([scriptblock]::Create(($catchAst.Body.Statements.Extent.Text -join "`n"))) }
        } | Should -Throw '*Could not update SQL control table*SQL access denied*'
    }

    It 'Discovers the DCE through ARM without requiring newer worker SDK cmdlets' {
        function Get-AzDataCollectionEndpoint { throw 'Unexpected newer SDK dependency' }
        function Invoke-AzRestMethod {
            param($Method, $Path)
            @{
                StatusCode = 200
                Content = '{"value":[{"id":"/dce/private","properties":{"logsIngestion":{"endpoint":"https://private.ingest.monitor.azure.com"}}}]}'
            }
        }
        $currentSubscriptionId = 'sub'
        $ResourceGroupName = 'aoe-rg'
        $dceLogsIngestionEndpoint = 'https://private.ingest.monitor.azure.com'
        $setupAst = [System.Management.Automation.Language.Parser]::ParseFile(
            (Join-Path $enginePath 'Setup-LogAnalyticsTablesAndDCRs.ps1'), [ref]$null, [ref]$null)
        $discovery = $setupAst.EndBlock.Statements | Where-Object {
            $_.Extent.Text -match '^\$(dceListPath|dceListResponse|matchedDce)\s*=' -or
            ($_ -is [System.Management.Automation.Language.IfStatementAst] -and
                $_.Clauses[0].Item1.Extent.Text -eq '$dceListResponse.StatusCode -ne 200')
        }
        . ([scriptblock]::Create(($discovery.Extent.Text -join "`n")))
        $matchedDce.Id | Should -Be '/dce/private'
    }

    Context 'Compiled deployment contract' {
        BeforeAll {
            $templatePath = Join-Path $TestDrive 'aoe.json'
            $bicepPath = Join-Path $enginePath 'azuredeploy.bicep'
            if (Get-Command bicep -ErrorAction SilentlyContinue)
            {
                bicep build $bicepPath --outfile $templatePath
            }
            elseif (Get-Command az -ErrorAction SilentlyContinue)
            {
                az bicep build --file $bicepPath --outfile $templatePath
            }
            else
            {
                throw 'Bicep CLI or Azure CLI is required to validate the private deployment contract.'
            }
            if ($LASTEXITCODE -ne 0) { throw 'AOE template compilation failed.' }
            $template = Get-Content $templatePath -Raw | ConvertFrom-Json -Depth 100
            $nestedDeployment = $template.resources | Where-Object name -EQ 'resourcesDeployment'
            $nested = $nestedDeployment.properties.template
        }

        It 'Keeps private mode opt-in and forwards its parameters into the resource deployment' {
            $template.parameters.enablePrivateNetworking.defaultValue | Should -BeFalse
            foreach ($name in @('enablePrivateNetworking', 'privateEndpointLocation'))
            {
                $nestedDeployment.properties.parameters.$name.value | Should -Be "[parameters('$name')]"
            }
            foreach ($name in @('privateEndpointSubnetId', 'privateDnsZoneResourceIds', 'monitorPrivateLinkScopeResourceId'))
            {
                $nestedDeployment.properties.parameters.$name | Should -Match "if\(variables\('createPrivateInfrastructure'\)"
                $nestedDeployment.properties.parameters.$name | Should -Match "parameters\('$name'\)"
            }
        }

        It 'Gates public data-plane access consistently and omits the public SQL firewall in private mode' {
            $disabledWhenPrivate = "[if(parameters('enablePrivateNetworking'), 'Disabled', 'Enabled')]"
            ($nested.resources | Where-Object type -EQ 'Microsoft.Storage/storageAccounts').properties.publicNetworkAccess | Should -Be $disabledWhenPrivate
            $sqlProperties = ($nested.resources | Where-Object type -EQ 'Microsoft.Sql/servers').properties
            $sqlProperties | Should -Match ([regex]::Escape("if(parameters('enablePrivateNetworking'), 'Disabled', 'Enabled')"))
            ($nested.resources | Where-Object type -EQ 'Microsoft.Insights/dataCollectionEndpoints').properties.networkAcls.publicNetworkAccess | Should -Be $disabledWhenPrivate
            $workspace = $nested.resources | Where-Object type -EQ 'microsoft.operationalinsights/workspaces'
            $workspace.properties.publicNetworkAccessForIngestion | Should -Be $disabledWhenPrivate
            $workspace.properties.publicNetworkAccessForQuery | Should -Be $disabledWhenPrivate
            ($nested.resources | Where-Object type -EQ 'Microsoft.Automation/automationAccounts').properties.publicNetworkAccess | Should -Be "[not(parameters('enablePrivateNetworking'))]"
            ($nested.resources | Where-Object type -EQ 'Microsoft.Sql/servers/firewallRules').condition | Should -Be "[not(parameters('enablePrivateNetworking'))]"
        }

        It 'Uses the SQL API principal type and preserves Entra-only authentication on private redeployment' {
            $sqlProperties = ($nested.resources | Where-Object type -EQ 'Microsoft.Sql/servers').properties
            $sqlProperties.administrators.principalType | Should -Be "[if(equals(parameters('sqlAdminPrincipalType'), 'ServicePrincipal'), 'Application', parameters('sqlAdminPrincipalType'))]"
            $sqlProperties.administrators.azureADOnlyAuthentication | Should -BeTrue
            ($nested.resources | Where-Object type -EQ 'Microsoft.Sql/servers/administrators').condition |
                Should -Be "[and(parameters('sqlServerAlreadyExists'), not(parameters('enablePrivateNetworking')))]"
        }

        It 'Routes every scheduled job to the selected worker only in private mode' {
            $schedules = @($nested.resources | Where-Object type -EQ 'Microsoft.Automation/automationAccounts/jobSchedules')
            $schedules.Count | Should -BeGreaterThan 0
            foreach ($schedule in $schedules)
            {
                $schedule.properties.runOn | Should -Match "^\[if\(parameters\('enablePrivateNetworking'\), .*parameters\('hybridWorkerGroupName'\).*null\(\)\)\]$"
                $schedule.dependsOn | Should -Contain "[resourceId('Microsoft.Automation/automationAccounts/hybridRunbookWorkerGroups', parameters('automationAccountName'), parameters('hybridWorkerGroupName'))]"
            }
        }

        It 'Creates an isolated network with explicit outbound NAT and all seven linked DNS zones' {
            $networkDeployment = $template.resources | Where-Object name -EQ 'aoe-private-network'
            $networkDeployment.condition | Should -Be "[variables('createPrivateInfrastructure')]"
            $network = $networkDeployment.properties.template
            $vnet = $network.resources | Where-Object type -EQ 'Microsoft.Network/virtualNetworks'
            $vnet.properties.subnets.Count | Should -Be 2
            foreach ($subnet in $vnet.properties.subnets)
            {
                $subnet.properties.defaultOutboundAccess | Should -BeFalse
            }
            $vnet.properties.subnets[0].properties.natGateway.id | Should -Not -BeNullOrEmpty
            ($network.resources | Where-Object type -EQ 'Microsoft.Network/privateDnsZones').copy.count | Should -Be "[length(items(variables('zones')))]"
            ($network.variables.zones.PSObject.Properties | Measure-Object).Count | Should -Be 7
            ($network.resources | Where-Object type -EQ 'Microsoft.Network/privateDnsZones/virtualNetworkLinks').properties.virtualNetwork.id |
                Should -Not -BeNullOrEmpty
            ($network.resources | Where-Object type -EQ 'Microsoft.Insights/privateLinkScopes').properties.accessModeSettings.queryAccessMode |
                Should -Be 'PrivateOnly'
        }

        It 'Creates a private Windows worker, installs modules, and registers the extension before completing' {
            $workerDeployment = $template.resources | Where-Object name -EQ 'aoe-private-worker'
            $workerDeployment.condition | Should -Be "[variables('createPrivateInfrastructure')]"
            $worker = $workerDeployment.properties.template
            $worker.parameters.adminPassword.type | Should -Be 'securestring'
            $vm = $worker.resources | Where-Object type -EQ 'Microsoft.Compute/virtualMachines'
            $vm.properties.storageProfile.imageReference.publisher | Should -Be 'MicrosoftWindowsServer'
            $nic = $worker.resources | Where-Object type -EQ 'Microsoft.Network/networkInterfaces'
            $nic.properties.ipConfigurations[0].properties.publicIPAddress | Should -BeNullOrEmpty
            $bootstrap = $worker.resources | Where-Object type -EQ 'Microsoft.Compute/virtualMachines/runCommands'
            $bootstrap.properties.treatFailureAsDeploymentFailure | Should -BeTrue
            ($worker.variables.PSObject.Properties.Value | Out-String) | Should -Match 'SkipDependencyCheck'
            $registration = $worker.resources | Where-Object type -EQ 'Microsoft.Automation/automationAccounts/hybridRunbookWorkerGroups/hybridRunbookWorkers'
            $registration.dependsOn | Should -Contain "[resourceId('Microsoft.Compute/virtualMachines/runCommands', variables('vmName'), 'aoe-install-modules')]"
        }

        It 'Connects blob, SQL, Automation, and Monitor with all required DNS zones' {
            $connections = $nested.variables.privateConnections | Out-String -Width 20000
            foreach ($groupId in @('blob', 'sqlServer', 'DSCAndHybridWorker', 'azuremonitor'))
            {
                $connections | Should -Match ([regex]::Escape($groupId))
            }
            foreach ($zone in @('blob', 'sql', 'automation', 'monitor', 'oms', 'ods', 'agentsvc'))
            {
                $connections | Should -Match "privateDnsZoneResourceIds'\)\.$zone"
            }
            $associationModule = $nested.resources | Where-Object name -EQ 'aoe-monitor-private-link'
            $associations = @($associationModule.properties.template.resources | Where-Object type -EQ 'Microsoft.Insights/privateLinkScopes/scopedResources')
            $associations.Count | Should -Be 2
            $associationModule.properties.parameters.workspaceResourceId.value | Should -Match "logAnalyticsWorkspaceRG"
        }

        Context 'Private setup through VM Run Command' {
            BeforeAll {
                function Get-AzContext { }
                function Get-AzADServicePrincipal { param($ObjectId) }
                function Get-AzAccessToken { param($ResourceUrl, [switch]$AsSecureString) }
                function Invoke-AzRestMethod { param($Path, $Method, $Payload) }
                $setupParameters = @{
                    ResourceGroupName = 'aoe-rg'; VmName = 'aoe-worker'; Location = 'eastus'
                    AutomationAccountName = 'aoe-auto'; AutomationPrincipalId = '12345678-1234-1234-1234-123456789012'
                    WorkspaceName = 'aoe-law'; WorkspaceResourceGroupName = 'aoe-rg'
                    SqlServerEndpoint = 'aoe.database.windows.net'; SqlDatabaseName = 'aoe'; CloudEnvironment = 'AzureCloud'
                }
            }
            BeforeEach {
                Mock Get-AzContext { [pscustomobject]@{ Subscription = @{ Id = 'sub' }; Tenant = @{ Id = 'tenant' }; Account = @{ Id = 'account' } } }
                Mock Get-AzADServicePrincipal { [pscustomobject]@{ AppId = '00112233-4455-6677-8899-aabbccddeeff' } }
                Mock Get-AzAccessToken { [pscustomobject]@{ Token = (ConvertTo-SecureString 'test-access-token' -AsPlainText -Force) } }
                Mock Start-Sleep { }
                Mock Invoke-AzRestMethod {
                    if ($Method -eq 'PUT')
                    {
                        return @{ StatusCode = 201 }
                    }
                    if ($Method -eq 'DELETE') { return @{ StatusCode = 204 } }
                    return @{
                        StatusCode = 200
                        Content = '{"properties":{"provisioningState":"Succeeded","instanceView":{"executionState":"Succeeded","exitCode":0,"output":"AOE_PRIVATE_SETUP_SUCCEEDED"}}}'
                    }
                }
            }
            It 'Passes credentials only as protected parameters and removes the setup command afterwards' {
                & (Join-Path $enginePath 'Invoke-PrivateDeploymentSetup.ps1') @setupParameters
                Should -Invoke Invoke-AzRestMethod -Times 1 -Exactly -ParameterFilter {
                    $Method -eq 'PUT' -and
                    ($Payload | ConvertFrom-Json).properties.protectedParameters.Count -eq 3 -and
                    (($Payload | ConvertFrom-Json).properties.parameters | ConvertTo-Json -Depth 10) -notmatch 'test-access-token'
                }
                Should -Invoke Invoke-AzRestMethod -Times 1 -Exactly -ParameterFilter { $Method -eq 'DELETE' }
            }
            It 'Rejects a zero exit code without the SQL and DCR success marker' {
                Mock Invoke-AzRestMethod {
                    @{ StatusCode = 200; Content = '{"properties":{"instanceView":{"executionState":"Succeeded","exitCode":0,"output":"not initialized"}}}' }
                } -ParameterFilter { $Method -eq 'GET' }
                { & (Join-Path $enginePath 'Invoke-PrivateDeploymentSetup.ps1') @setupParameters } |
                    Should -Throw '*did not confirm successful SQL and DCR*'
                Should -Invoke Invoke-AzRestMethod -Times 1 -Exactly -ParameterFilter { $Method -eq 'DELETE' }
            }
            It 'Propagates remote setup errors and still removes protected credentials' {
                Mock Invoke-AzRestMethod {
                    @{ StatusCode = 200; Content = '{"properties":{"instanceView":{"executionState":"Failed","exitCode":1,"error":"SQL permission denied"}}}' }
                } -ParameterFilter { $Method -eq 'GET' }
                { & (Join-Path $enginePath 'Invoke-PrivateDeploymentSetup.ps1') @setupParameters } |
                    Should -Throw '*SQL permission denied*'
                Should -Invoke Invoke-AzRestMethod -Times 1 -Exactly -ParameterFilter { $Method -eq 'DELETE' }
            }
        }
    }
}
