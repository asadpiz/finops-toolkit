# Copyright (c) Microsoft Corporation.
# Licensed under the MIT License.

param (
    [Parameter(Mandatory)][string] $ResourceGroupName,
    [Parameter(Mandatory)][string] $VmName,
    [Parameter(Mandatory)][string] $Location,
    [Parameter(Mandatory)][string] $AutomationAccountName,
    [Parameter(Mandatory)][guid] $AutomationPrincipalId,
    [Parameter(Mandatory)][string] $WorkspaceName,
    [Parameter(Mandatory)][string] $WorkspaceResourceGroupName,
    [Parameter(Mandatory)][string] $SqlServerEndpoint,
    [Parameter(Mandatory)][string] $SqlDatabaseName,
    [Parameter(Mandatory)][string] $CloudEnvironment
)

$ErrorActionPreference = 'Stop'
$VerbosePreference = 'SilentlyContinue'
$DebugPreference = 'SilentlyContinue'
$context = Get-AzContext
$manifest = Get-Content (Join-Path $PSScriptRoot 'upgrade-manifest.json') -Raw | ConvertFrom-Json
$settings = @{
    ResourceGroupName = $ResourceGroupName
    AutomationAccountName = $AutomationAccountName
    AutomationClientId = (Get-AzADServicePrincipal -ObjectId $AutomationPrincipalId -ErrorAction Stop).AppId
    WorkspaceName = $WorkspaceName
    WorkspaceResourceGroupName = $WorkspaceResourceGroupName
    SqlServerEndpoint = $SqlServerEndpoint
    SqlDatabaseName = $SqlDatabaseName
    CloudEnvironment = $CloudEnvironment
    SubscriptionId = $context.Subscription.Id
    TenantId = $context.Tenant.Id
    AccountId = $context.Account.Id
    AccountsVersion = (($manifest.modules | Where-Object name -EQ 'Az.Accounts').url).Split('/')[-1]
}
if (-not $settings.AutomationClientId) { throw 'Could not resolve the Automation managed identity client ID for SQL initialization.' }
$files = @{}
foreach ($name in @('Initialize-OptimizationDatabase.ps1', 'Setup-LogAnalyticsTablesAndDCRs.ps1'))
{
    $files[$name] = Get-Content (Join-Path $PSScriptRoot $name) -Raw
}
foreach ($file in Get-ChildItem (Join-Path $PSScriptRoot 'model') -Filter '*.sql')
{
    $files["model/$($file.Name)"] = Get-Content $file.FullName -Raw
}
$stream = [IO.MemoryStream]::new()
$gzip = [IO.Compression.GZipStream]::new($stream, [IO.Compression.CompressionMode]::Compress, $true)
$writer = [IO.StreamWriter]::new($gzip)
try { $writer.Write(($files | ConvertTo-Json -Compress)); $writer.Dispose(); $filesBase64 = [Convert]::ToBase64String($stream.ToArray()) }
finally { $gzip.Dispose(); $stream.Dispose() }
$sqlAudience = $SqlServerEndpoint.Substring($SqlServerEndpoint.IndexOf('.') + 1)
$armToken = (Get-AzAccessToken -AsSecureString).Token
$sqlToken = (Get-AzAccessToken -ResourceUrl "https://$sqlAudience/" -AsSecureString).Token
$graphAudience = if ($CloudEnvironment -eq 'AzureUSGovernment') { 'https://graph.microsoft.us/' } else { 'https://graph.microsoft.com/' }
$graphToken = (Get-AzAccessToken -ResourceUrl $graphAudience -AsSecureString).Token
$commandPath = "/subscriptions/$($context.Subscription.Id)/resourceGroups/$ResourceGroupName/providers/Microsoft.Compute/virtualMachines/$VmName/runCommands/aoe-private-setup"
$commandUri = "${commandPath}?api-version=2024-07-01"
$payload = @{
    location = $Location
    properties = @{
        source = @{ script = Get-Content (Join-Path $PSScriptRoot 'Initialize-PrivateDeployment.ps1') -Raw }
        parameters = @(
            @{ name = 'SettingsJson'; value = ($settings | ConvertTo-Json -Compress) },
            @{ name = 'FilesBase64'; value = $filesBase64 }
        )
        protectedParameters = @(
            @{ name = 'ArmAccessToken'; value = [Net.NetworkCredential]::new('', $armToken).Password },
            @{ name = 'SqlAccessToken'; value = [Net.NetworkCredential]::new('', $sqlToken).Password },
            @{ name = 'GraphAccessToken'; value = [Net.NetworkCredential]::new('', $graphToken).Password }
        )
        timeoutInSeconds = 1800
        asyncExecution = $false
        treatFailureAsDeploymentFailure = $true
    }
} | ConvertTo-Json -Depth 10 -Compress
try
{
    $response = Invoke-AzRestMethod -Path $commandUri -Method PUT -Payload $payload
    if ($response.StatusCode -notin @(200, 201, 202)) { throw "Private setup Run Command creation failed: $($response.Content)" }
    $deadline = (Get-Date).AddMinutes(35)
    do
    {
        Start-Sleep -Seconds 15
        $response = Invoke-AzRestMethod -Path "$commandUri&`$expand=instanceView" -Method GET
        if ($response.StatusCode -ne 200) { throw "Could not read private setup status: $($response.Content)" }
        $command = $response.Content | ConvertFrom-Json
        $view = $command.properties.instanceView
        if ($view.executionState -in @('Failed', 'Canceled', 'TimedOut') -or $command.properties.provisioningState -eq 'Failed')
        {
            throw "Private setup failed: $($view.error) $($view.output)"
        }
        if ($view.executionState -eq 'Succeeded')
        {
            if ($view.exitCode -ne 0 -or $view.output -notmatch 'AOE_PRIVATE_SETUP_SUCCEEDED')
            {
                throw "Private setup did not confirm successful SQL and DCR initialization: $($view.error) $($view.output)"
            }
            Write-Host 'Private SQL database and DCR setup completed through the Windows worker.' -ForegroundColor Green
            break
        }
        if ((Get-Date) -ge $deadline) { throw 'Timed out waiting for private SQL and DCR initialization.' }
    } while ($true)
}
finally
{
    $payload = $null
    $armToken = $null
    $sqlToken = $null
    $graphToken = $null
    $cleanup = Invoke-AzRestMethod -Path $commandUri -Method DELETE
    if ($cleanup.StatusCode -notin @(200, 202, 204, 404))
    {
        Write-Warning "Could not remove private setup Run Command: $($cleanup.Content)"
    }
}
