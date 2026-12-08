# Copyright (c) Microsoft Corporation.
# Licensed under the MIT License.

param ([Parameter(Mandatory)][string] $ModulesJson)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 -Force | Out-Null
Install-Module Microsoft.PowerShell.PSResourceGet -RequiredVersion 1.1.1 -Repository PSGallery -Scope AllUsers -Force
Import-Module Microsoft.PowerShell.PSResourceGet -RequiredVersion 1.1.1

foreach ($module in ($ModulesJson | ConvertFrom-Json))
{
    $version = $module.url.Split('/')[-1]
    for ($attempt = 1; $attempt -le 3; $attempt++)
    {
        try
        {
            # The manifest pins dependencies; don't resolve incompatible Az.Accounts versions.
            Install-PSResource -Name $module.name -Version $version -Repository PSGallery -Scope AllUsers `
                -TrustRepository -SkipDependencyCheck -Quiet
            Import-Module $module.name -RequiredVersion $version -ErrorAction Stop
            break
        }
        catch
        {
            if ($attempt -eq 3) { throw }
            Write-Warning "Installing $($module.name) failed: $($_.Exception.Message). Retrying."
            Start-Sleep -Seconds ($attempt * 20)
        }
    }
    Write-Output "Installed $($module.name) $version"
}
Write-Output 'AOE_WINDOWS_MODULES_INSTALLED'
