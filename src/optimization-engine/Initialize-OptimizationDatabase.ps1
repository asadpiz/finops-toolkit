# Copyright (c) Microsoft Corporation.
# Licensed under the MIT License.

param (
    [Parameter(Mandatory)][string] $SqlServerEndpoint,
    [Parameter(Mandatory)][string] $SqlDatabaseName,
    [string] $AutomationAccountName,
    [guid] $AutomationClientId = [guid]::Empty,
    [securestring] $SqlAccessToken,
    [string] $SqlResourceUrl
)

$ErrorActionPreference = 'Stop'
if ($null -eq $SqlAccessToken)
{
    if (-not $SqlResourceUrl)
    {
        $sqlDomain = (Get-AzEnvironment -Name (Get-AzContext).Environment.Name).SqlDatabaseDnsSuffix.TrimStart('.')
        $SqlResourceUrl = "https://$sqlDomain/"
    }
    $SqlAccessToken = (Get-AzAccessToken -ResourceUrl $SqlResourceUrl -AsSecureString).Token
}
$modelFiles = @(
    'loganalyticsingestcontrol-table.sql', 'loganalyticsingestcontrol-initialize.sql',
    'loganalyticsingestcontrol-upgrade.sql', 'sqlserveringestcontrol-table.sql',
    'sqlserveringestcontrol-initialize.sql', 'recommendations-table.sql',
    'recommendations-sp.sql', 'filters-table.sql'
)
$queries = @($modelFiles | ForEach-Object { Get-Content (Join-Path $PSScriptRoot "model/$_") -Raw })
if ($AutomationAccountName)
{
    $userQuery = Get-Content (Join-Path $PSScriptRoot 'model/automation-user.sql') -Raw
    if ($AutomationClientId -ne [guid]::Empty)
    {
        $sid = '0x' + (($AutomationClientId.ToByteArray() | ForEach-Object { $_.ToString('X2') }) -join '')
        $userQuery = $userQuery.Replace('FROM EXTERNAL PROVIDER', "WITH SID = $sid, TYPE = E")
    }
    $queries += $userQuery.Replace('<automation-account-name>', $AutomationAccountName)
}

for ($attempt = 1; $attempt -le 3; $attempt++)
{
    $connection = New-Object System.Data.SqlClient.SqlConnection(
        "Server=tcp:$SqlServerEndpoint,1433;Database=$SqlDatabaseName;Encrypt=True;Connection Timeout=60;")
    $connection.AccessToken = [Net.NetworkCredential]::new('', $SqlAccessToken).Password
    try
    {
        $connection.Open()
        foreach ($query in $queries)
        {
            $command = $connection.CreateCommand()
            $command.CommandTimeout = 60
            $command.CommandText = $query
            try { $command.ExecuteNonQuery() | Out-Null }
            finally { $command.Dispose() }
        }
        Write-Host 'SQL database model deployed.' -ForegroundColor Green
        break
    }
    catch
    {
        if ($attempt -eq 3) { throw }
        Write-Warning "SQL setup attempt $attempt failed: $($_.Exception.Message). Retrying."
        Start-Sleep -Seconds ($attempt * 20)
    }
    finally
    {
        $connection.Dispose()
    }
}
