# Copyright (c) Microsoft Corporation.
# Licensed under the MIT License.

param (
    [Parameter(Mandatory)][string] $ArmAccessToken,
    [Parameter(Mandatory)][string] $SqlAccessToken,
    [Parameter(Mandatory)][string] $GraphAccessToken,
    [Parameter(Mandatory)][string] $SettingsJson,
    [Parameter(Mandatory)][string] $FilesBase64
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$settings = $SettingsJson | ConvertFrom-Json
$workingDirectory = Join-Path $env:ProgramData "AzureOptimizationEngine/Setup/$([guid]::NewGuid())"
New-Item $workingDirectory -ItemType Directory -Force | Out-Null
try
{
    $inputStream = [IO.MemoryStream]::new([Convert]::FromBase64String($FilesBase64))
    $gzip = [IO.Compression.GZipStream]::new($inputStream, [IO.Compression.CompressionMode]::Decompress)
    $reader = [IO.StreamReader]::new($gzip)
    try { $files = $reader.ReadToEnd() | ConvertFrom-Json }
    finally { $reader.Dispose(); $gzip.Dispose(); $inputStream.Dispose() }
    foreach ($file in $files.PSObject.Properties)
    {
        $path = Join-Path $workingDirectory $file.Name
        New-Item (Split-Path $path) -ItemType Directory -Force | Out-Null
        Set-Content -LiteralPath $path -Value $file.Value -Encoding UTF8
    }
    Import-Module Az.Accounts -RequiredVersion $settings.AccountsVersion
    Disable-AzContextAutosave -Scope Process | Out-Null
    Connect-AzAccount -AccessToken $ArmAccessToken -MicrosoftGraphAccessToken $GraphAccessToken `
        -AccountId $settings.AccountId -Tenant $settings.TenantId `
        -Subscription $settings.SubscriptionId -Environment $settings.CloudEnvironment | Out-Null
    $secureSqlToken = ConvertTo-SecureString $SqlAccessToken -AsPlainText -Force
    & (Join-Path $workingDirectory 'Initialize-OptimizationDatabase.ps1') `
        -SqlServerEndpoint $settings.SqlServerEndpoint -SqlDatabaseName $settings.SqlDatabaseName `
        -AutomationAccountName $settings.AutomationAccountName -AutomationClientId $settings.AutomationClientId `
        -SqlAccessToken $secureSqlToken
    & (Join-Path $workingDirectory 'Setup-LogAnalyticsTablesAndDCRs.ps1') `
        -ResourceGroupName $settings.ResourceGroupName -AutomationAccountName $settings.AutomationAccountName `
        -WorkspaceName $settings.WorkspaceName -WorkspaceResourceGroupName $settings.WorkspaceResourceGroupName `
        -SqlServerName $settings.SqlServerEndpoint -SqlDatabaseName $settings.SqlDatabaseName `
        -CloudEnvironment $settings.CloudEnvironment -SqlAccessToken $secureSqlToken
    Write-Output 'AOE_PRIVATE_SETUP_SUCCEEDED'
}
catch
{
    Write-Error -Message $_.Exception.Message -ErrorAction Continue
    exit 1
}
finally
{
    $ArmAccessToken = $null
    $SqlAccessToken = $null
    $GraphAccessToken = $null
    $secureSqlToken = $null
    Remove-Item -LiteralPath $workingDirectory -Recurse -Force
}
