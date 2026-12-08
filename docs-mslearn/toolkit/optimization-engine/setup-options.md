---
title: Setup options
description: This article describes advance scenarios for setting up or upgrading Azure optimization engine (AOE).
author: flanakin
ms.author: micflan
ms.date: 12/08/2026
ms.topic: concept-article
ms.service: finops
ms.subservice: finops-toolkit
ms.reviewer: hepint
#customer intent: As a FinOps user, I want to understand how to setup Azure optimization engine (AOE).
---

# Azure optimization engine setup options

This article describes advance scenarios for setting up or upgrading Azure optimization engine (AOE).

<br>

## Using a local repository

If you choose to deploy all the dependencies from your own local repository, you must publish the solution files into a publicly reachable URL. You must ensure the entire AOE project structure is available at the same base URL. Storage Account SAS Token-based URLs aren't supported.

```powershell
.\Deploy-AzureOptimizationEngine.ps1 -TemplateUri <URL to the Bicep file (for example, https://contoso.com/azuredeploy.bicep)> [-AzureEnvironment <AzureUSGovernment|AzureGermanCloud|AzureCloud>]

# Example - Deploying from a public endpoint
.\Deploy-AzureOptimizationEngine.ps1 -TemplateUri "https://contoso.com/azuredeploy.bicep"

# Example 2 - Deploying from a public endpoint, using resource tags
$tags = @{"CostCenter"="FinOps";"Environment"="Production"}
.\Deploy-AzureOptimizationEngine.ps1 -TemplateUri "https://contoso.com/azuredeploy.bicep" -ResourceTags $tags
```

<br>

## Silent deployment

Optionally, you can also use the `SilentDeploymentSettingsPath` input parameter to deploy AOE in a more automated way.

The file referencing should be a JSON file with the needed attributes defined (**all mandatory** unless specified).

An example of the content of such silent deployment file is:

```json
{
  "SubscriptionId": "<<SubscriptionId>>",
  "NamePrefix": "<<CustomNamePrefix>>", // prefix for all resources. Fill in 'EmptyNamePrefix' to specify the resource names
  "WorkspaceReuse": "n", // y = reuse existing workspace, n = create new workspace
  "ResourceGroupName": "<<CustomName>>-rg", // mandatory if NamePrefix is set to 'EmptyNamePrefix'
  "StorageAccountName": "<<CustomName>>sa", // mandatory if NamePrefix is set to 'EmptyNamePrefix'
  "AutomationAccountName": "<<CustomName>>-auto", // mandatory if NamePrefix is set to 'EmptyNamePrefix'
  "SqlServerName": "<<CustomName>>-sql", // mandatory if NamePrefix is set to 'EmptyNamePrefix'
  "SqlDatabaseName": "<<CustomName>>-db", // mandatory if NamePrefix is set to 'EmptyNamePrefix'
  "WorkspaceName": "<<ExistingName>>", // mandatory if WorkspaceReuse is set to 'n'
  "WorkspaceResourceGroupName": "<<ExistingName>>", // mandatory if workspaceReuse is set to 'n'
  "DeployWorkbooks": "y", // y = deploy the workbooks, n = don't deploy the workbooks
  "TargetLocation": "westeurope",
  "DeployBenefitsUsageDependencies": "y", // deploy the dependencies for the Azure commitments workbooks (EA/MCA customers only + agreement administrator role required)
  "CustomerType": "MCA", // mandatory if DeployBenefitsUsageDependencies is set to 'y', MCA/EA
  "BillingAccountId": "<guid>:<guid>_YYYY-MM-DD", // mandatory if DeployBenefitsUsageDependencies is set to 'y', MCA or EA Billing Account ID
  "BillingProfileId": "ABCD-DEF-GHI-JKL", // mandatory if CustomerType is set to 'MCA"
  "CurrencyCode": "EUR" // mandatory if DeployBenefitsUsageDependencies is set to 'y'
}
```

When silently deploying AOE, which typically happens in automated continuous deployment workflows, you might want to use Microsoft Entra authentication for Azure SQL parameters. For example, to grant the SQL administrator role to a Microsoft Entra ID group having the workflow automation service principal as member. Here's an example:

```powershell
.\Deploy-AzureOptimizationEngine.ps1 -SilentDeploymentSettingsPath "<path to deployment settings file>" -SqlAdminPrincipalType Group -SqlAdminPrincipalName "<Group Name>" -SqlAdminPrincipalObjectId "<Group Object GUID>"
```

> [!NOTE]
> For public deployments or deployments that reuse existing private infrastructure, SQL user creation uses `FROM EXTERNAL PROVIDER`. When deploying those configurations with non-user identities (service principals), assign a system identity to the AOE SQL Server and grant it the `Directory Readers` role in Microsoft Entra ID. Follow the steps at [Microsoft Entra service principals with Azure SQL](https://aka.ms/sqlaadsetup). Self-contained private deployment creates the Automation SQL user using its application client ID instead; this step doesn't require SQL Server directory-reader permissions.

<br>

## Deploy with private networking

Use `EnablePrivateNetworking` when Azure Policy requires public service endpoints to be disabled. By default, this option creates all private infrastructure in the target resource group. The deployment without this option continues to use public service endpoints.

Private mode:

- Disables public network access on Storage, Azure SQL, the Automation account, and the data collection endpoint (DCE).
- Disables public ingestion and queries on a newly created Log Analytics workspace.
- Creates private endpoints for Blob Storage, SQL, Automation Hybrid Workers, and Azure Monitor Private Link Scope (AMPLS).
- Associates the workspace and DCE with the AMPLS and registers private endpoint records in private DNS zones.
- Routes all deployed runbook schedules to the Windows Hybrid Worker group.
- Skips public IP discovery and SQL public firewall rules during database setup.

### Create all private infrastructure

From the AOE deployment directory, run:

```powershell
.\Deploy-AzureOptimizationEngine.ps1 -EnablePrivateNetworking
```

No existing VNet, subnet, DNS zones, AMPLS, Automation account, or worker group is required. The deployment creates:

- A VNet with separate worker and private endpoint subnets.
- Seven private DNS zones and links to the new VNet.
- An AMPLS with private-only ingestion and query access.
- Four private endpoints and their DNS zone groups.
- A Windows Server 2022 VM without a public IP, an inbound-deny network security group, a Hybrid Worker group, worker registration, and the Hybrid Worker extension.
- The exact worker module versions from `upgrade-manifest.json`.
- A NAT gateway and one static public IP used **only for outbound connections**. There are no public inbound AOE service endpoints.

The script initializes the SQL schema and DCRs through the new VM using Azure VM Run Command. Short-lived deployment credentials are passed as protected parameters, aren't saved in deployment state, and the setup command is removed afterwards. The worker identity doesn't receive additional Azure roles for setup. The deploying identity still needs permission to deploy resources, assign AOE roles, and administer its SQL database, plus permission to read the Automation managed identity's client ID in Microsoft Entra ID.

The VNet defaults to `10.245.0.0/16`, with two `/24` subnets. Use `-PrivateNetworkAddressPrefix` to choose another IPv4 range large enough for both subnets. Use `-HybridWorkerVmSize` to change the default `Standard_B2s_v2` size. VM credentials are generated securely unless you supply `-HybridWorkerAdminPassword` as a secure string. The generated password isn't retained; use Azure VM password reset if interactive administration is needed.

The deployment host can use public Cloud Shell or another authenticated PowerShell host; it doesn't need a route into the new VNet. Private access to workbooks and queries still requires a connected network. Peering, VPN connections, and integration with existing corporate DNS aren't created automatically.

> [!IMPORTANT]
> The Windows VM, NAT gateway, public IP, and private endpoints incur ongoing charges. Your policies must allow the outbound-only NAT public IP. If your organization requires centralized egress or shared Azure Monitor DNS, use the existing-infrastructure option instead of creating an isolated network.

For silent deployment, add `"EnablePrivateNetworking": true` to the normal settings file. `PrivateNetworkAddressPrefix`, `HybridWorkerVmSize`, and `HybridWorkerGroupName` are optional. Don't supply existing resource IDs when creating a self-contained deployment.

### Deploy from Cloud Shell with Azure CLI

If Azure CLI authentication works but Az PowerShell token acquisition times out, run the CLI launcher from the complete private AOE source directory:

```bash
python3 ./deploy_azure_optimization_engine.py \
    --subscription "<subscription-id>" \
    --resource-group "rg-aoe-private" \
    --name-prefix "aoecustomer123" \
    --location "swedencentral"
```

This example uses Bash continuation syntax. In PowerShell Cloud Shell, use one line. The prefix must be 3-21 lowercase letters or digits and produce globally available Storage and SQL names. The launcher always creates self-contained private infrastructure, initializes SQL and DCRs through the Windows worker, and deploys the workbooks. Use `--skip-workbooks` to omit the workbooks.

Only Python 3, Azure CLI, and CLI Bicep support are needed on the deployment host. The launcher uses CLI tokens for Azure Resource Manager, Microsoft Graph, and SQL, and checks all three audiences before creating resources. The existing pinned PowerShell setup and runtime modules run on the Windows VM, not in Cloud Shell. Credentials are sent to the CLI over stdin and to the worker in protected Run Command parameters; no token files are created.

Use `--workspace-name`, `--sql-database-name`, `--address-prefix`, and `--worker-vm-size` to override defaults. By default, the SQL administrator is the signed-in CLI user; supply `--sql-admin-name` and `--sql-admin-object-id` together to select an explicit administrator in the target tenant. This doesn't remove other Microsoft Graph authentication requirements.

If infrastructure creation succeeded but setup was interrupted, rerun with the original naming and location arguments plus `--setup-only`. This resumes SQL/DCR initialization and workbooks without redeploying infrastructure. It requires the already provisioned self-contained private resources, verifies private service settings and worker schedule associations, and doesn't upgrade runbooks. Existing-infrastructure reuse, partial upgrades, optional directory-wide roles, and billing permission configuration remain separate workflows.

Azure CLI can also use Cloud Shell's portal token broker. If CLI token requests time out too, REST alone won't fix authentication. Refresh Cloud Shell or use an explicit Azure CLI sign-in or another deployment host approved by your tenant.

### Reuse existing customer infrastructure

Supply `PrivateEndpointSubnetId`, `PrivateDnsZoneResourceIds`, `MonitorPrivateLinkScopeResourceId`, and `HybridWorkerGroupName` together to reuse existing infrastructure. In this mode, prepare:

1. An Automation account with a healthy, extension-based **Windows Hybrid Worker** group. Use that account's name when deploying AOE. Install the PowerShell module versions listed in `upgrade-manifest.json` on each worker; Automation account module imports don't install modules on the worker. AOE uses Automation asset cmdlets such as `Get-AutomationVariable`, so installing PowerShell alone on a Linux worker isn't sufficient.
2. A subnet with enough addresses for the private endpoints, including the multiple addresses required by Azure Monitor. The deployment uses the VNet's region for private endpoints, independently of the AOE resources' region.
3. An AMPLS selected with your network administrator. AOE adds associations and a private endpoint but doesn't change the existing scope's access modes.
4. The private DNS zones below, already linked to the worker and deployment networks, or reachable through your DNS forwarding configuration.
5. A deployment host with private connectivity, such as a connected VM, self-hosted runner, or network-integrated Cloud Shell. This requirement applies only when reusing infrastructure: SQL initialization runs on that host.
6. Permission to deploy AOE, assign its roles, join the subnet, associate resources with the AMPLS, and attach the private DNS zones. Resources in other resource groups or subscriptions require permissions at those scopes too.

Use a dedicated worker with a consistent module set. Check `Get-Module -ListAvailable Az.Accounts` and avoid mixing the pinned AOE modules with incompatible dependency versions.

If reusing a Log Analytics workspace, disable its public ingestion and query access before deployment and use its region as `TargetLocation` so the DCE and workspace regions match. The script checks these settings and doesn't change a shared workspace automatically. Disabling access can affect other applications, so coordinate the change with the workspace owner.

> [!IMPORTANT]
> Private endpoints don't remove outbound dependencies. Allow the worker and deployment host to reach Microsoft Entra ID, Azure Resource Manager, Microsoft Graph, and any package or artifact sources required by AOE. Hybrid Workers must resolve the normal service hostnames to the private endpoint addresses.
>
> Azure Automation Private Link is supported in Azure Commercial and Azure US Government. Private mode rejects other clouds. Use the private DNS zone names for your target cloud.

#### Deploy from the connected host

The following example uses Azure Commercial DNS zone names. Replace the resource identifiers and names with your existing infrastructure. Keep all AOE deployment scripts, Bicep modules, and the upgrade manifest from the same version together.

```powershell
$dnsRoot = "/subscriptions/<network-subscription-id>/resourceGroups/<dns-resource-group>/providers/Microsoft.Network/privateDnsZones"
$zones = @{
    blob       = "$dnsRoot/privatelink.blob.core.windows.net"
    sql        = "$dnsRoot/privatelink.database.windows.net"
    automation = "$dnsRoot/privatelink.azure-automation.net"
    monitor    = "$dnsRoot/privatelink.monitor.azure.com"
    oms        = "$dnsRoot/privatelink.oms.opinsights.azure.com"
    ods        = "$dnsRoot/privatelink.ods.opinsights.azure.com"
    agentsvc   = "$dnsRoot/privatelink.agentsvc.azure-automation.net"
}

.\Deploy-AzureOptimizationEngine.ps1 `
    -EnablePrivateNetworking `
    -PrivateEndpointSubnetId "/subscriptions/<network-subscription-id>/resourceGroups/<network-resource-group>/providers/Microsoft.Network/virtualNetworks/<vnet>/subnets/<private-endpoints-subnet>" `
    -PrivateDnsZoneResourceIds $zones `
    -MonitorPrivateLinkScopeResourceId "/subscriptions/<monitor-subscription-id>/resourceGroups/<monitor-resource-group>/providers/Microsoft.Insights/privateLinkScopes/<scope>" `
    -HybridWorkerGroupName "<existing-worker-group>"
```

Select the resource group and Automation account containing the existing worker group. For silent deployment, use `NamePrefix: "EmptyNamePrefix"` and provide explicit resource names so the script doesn't replace the existing Automation account name.

You can also put `EnablePrivateNetworking` (a JSON boolean), `PrivateEndpointSubnetId`, `PrivateDnsZoneResourceIds` (an object with the seven keys above), `MonitorPrivateLinkScopeResourceId`, and `HybridWorkerGroupName` in the silent deployment settings. Explicit command-line parameters take precedence. Saved deployment state preserves these settings for subsequent runs.

### Validate and upgrade

Check that all four private endpoint connections are approved and that the worker resolves Blob Storage, SQL, Automation, and Monitor endpoints to private IP addresses. Run an export and an ingestion runbook on the selected worker group, then check for blobs, SQL data, and Log Analytics records. Deployment success alone doesn't verify data collection.

For private partial upgrades, use `DoPartialUpgrade` with the same private settings. The script requires the infrastructure to be private already and checks that existing AOE schedule associations use the selected group. New associations also use that group. Use a full private deployment to establish private infrastructure first.

An ingestion configuration failure stops private deployment rather than reporting completion. Existing public SQL firewall rules aren't deleted automatically, but public SQL network access is disabled. No policy exemptions are created.

For more information, see [Azure Automation Private Link](/azure/automation/how-to/private-link-security) and [Azure Monitor Private Link configuration](/azure/azure-monitor/fundamentals/private-link-configure).

<br>

## Enable Azure commitments workbooks

In order to use the Workbooks that allow you to analyze your Azure commitments usage (`Benefits Usage`, `Reservations Usage`, and `Savings Plans Usage`) or estimate the effect of having other consumption commitments (`Benefits Simulation` and `Reservations Potential`), you need to configure AOE and grant privileges to its Managed Identity at your consumption agreement level (EA or Microsoft Customer Agreement (MCA)). If you couldn't do it during setup/upgrade, you can still execute those extra configuration steps, provided you do it with a user that is **both Contributor in the AOE resource group and have administrative privileges over the consumption agreement** (Enterprise Enrollment Administrator for EA or Billing Profile Owner for MCA). You just have to use the `Setup-BenefitsUsageDependencies.ps1` script using the following syntax and answer the input requests:

```powershell
./Setup-BenefitsUsageDependencies.ps1 -AutomationAccountName <AOE automation account> -ResourceGroupName <AOE resource group> [-AzureEnvironment <AzureUSGovernment|AzureGermanCloud|AzureCloud>]
```

If you run into issues with the Azure Price sheet ingestion (due to the large size of the CVS export), you can create the following Azure Automation variable, to filter in the Price Sheet regions: `AzureOptimization_PriceSheetMeterRegions` set to the comma-separated billing regions of your virtual machines. For example, _EU West, EU, and North_.

The Reservations Usage Workbook has a couple of "Unused Reservations" tiles that require AOE to export Consumption data at the EA/MCA scope (instead of the default Subscription scope). You can switch to EA/MCA scope consumption by creating/updating the `AzureOptimization_ConsumptionScope` Automation variable with `BillingAccount` (EA/MCA, requiring another Billing Account Reader role manually granted to the AOE managed identity) or `BillingProfile` (MCA only) as value. This option can generate a large single consumption export which might lead to errors due to lack of memory (it would in turn require [deploying AOE with a Hybrid Worker](./customize.md#scale-aoe-runbooks-with-hybrid-worker)).

<br>

## Upgrading AOE

If you have a previous version of AOE and want to upgrade, it's as simple as rerunning the deployment script. Use the resource naming options you chose at the initial deployment. It redeploys the ARM template, adding new resources and updating existing ones.

However, if you previously customized components such as Automation variables or schedules, improved job execution performance with Hybrid Workers, or hardened the solution with Private Link, then you should run the deployment script with the `DoPartialUpgrade` switch, for example:

`.\Deploy-AzureOptimizationEngine.ps1 -DoPartialUpgrade`

With the `DoPartialUpgrade` switch, the deployment will only:

- Add new storage containers
- Update/add Automation runbooks
- Update/add Automation modules
- Add new Automation schedules
- Add new Automation variables
- Upgrade the SQL database model
- Update Log Analytics Workbooks

Some customers might also customize the SQL Server deployment, for example, migrating from SQL Database to a SQL Managed Instance. There's no tooling available to help the migration, but once the database migration is done manually, the AOE upgrade script supports future `DoPartialUpgrade` upgrades with the `IgnoreNamingAvailabilityErrors` switch on (skips SQL Server naming/existence validation).

<br>

## Related content

Related FinOps capabilities:

- [Data ingestion](../../framework/understand/ingestion.md)
- [Reporting and analytics](../../framework/understand/reporting.md)
- [Rate optimization](../../framework/optimize/rates.md)
- [Usage optimization](../../framework/optimize/workloads.md)

Related products:

- [Azure Advisor](/azure/advisor/)
- [Azure Resource Graph](/azure/governance/resource-graph/)

Related solutions:

- [FinOps hubs](../hubs/finops-hubs-overview.md)
- [FinOps toolkit Power BI reports](../power-bi/reports.md)
- [FinOps workbooks](../workbooks/finops-workbooks-overview.md)

<br>
