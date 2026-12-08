# 🔍 Azure Optimization Engine

This folder contains all the assets needed to deploy and manage the Azure Optimization Engine (AOE). AOE is an extensible solution designed to generate optimization recommendations for your Azure environment. To contribute to AOE, we recommend you to first deploy it in your environment, preferably in an Azure tenant in which you have all the required and optional permissions (see [requirements](#-requirements)). Reading the [AOE documentation](https://aka.ms/AzureOptimizationEngine) is also recommended.

On this page:

- [🏯 Architecture](#-architecture)
  - [Resource inventory](#resource-inventory)
  - [Private DNS zones](#private-dns-zones)
  - [Data and setup flows](#data-and-setup-flows)
- [📋 Requirements](#-requirements)
- [➕ Deployment instructions](#-deployment-instructions)
  - [Self-contained private deployment](#self-contained-private-deployment)
- [🛫 Get started with AOE](#-get-started-with-aoe)

## 🏯 Architecture

AOE uses Azure Automation runbooks to collect Azure inventory and usage data, analyze it in Log Analytics, and store optimization recommendations in Azure SQL and Blob Storage.

The diagram shows a **self-contained private deployment** using `-EnablePrivateNetworking`. All resources inside the target resource group are created by the deployment when you don't select existing resources. Azure services remain outside the VNet; their private endpoints are inside it. Repeated child resources are grouped and detailed in the inventory below.

```mermaid
flowchart TB
    deployer["Deployment host<br/>Cloud Shell or authenticated PowerShell"]
    arm["Azure Resource Manager<br/>Deployment control plane"]
    dependencies["Outbound dependencies<br/>Microsoft Entra ID, Microsoft Graph, Azure APIs<br/>PowerShell Gallery and deployment artifacts"]
    clients["Report and query clients<br/>Existing private connectivity required"]

    subgraph subscription["Target Azure subscription"]
        reader["Reader role assignment<br/>Automation managed identity"]

        subgraph rg["Target resource group"]
            subgraph vnet["Virtual network - default 10.245.0.0/16"]
                subgraph workers["Worker subnet - default 10.245.0.0/24"]
                    nsg["Network security group<br/>Deny inbound connections"]
                    nic["Worker private NIC"]
                    vm["Windows Server 2022 Hybrid Worker VM<br/>Managed OS disk and system-assigned identity<br/>HybridWorkerForWindows extension"]
                    commands["VM Run Command<br/>Pinned module installation<br/>Temporary protected SQL and DCR setup"]
                end

                subgraph endpoints["Private endpoint subnet - default 10.245.1.0/24"]
                    blobPe["Blob private endpoint"]
                    sqlPe["SQL private endpoint"]
                    autoPe["Automation private endpoint"]
                    monitorPe["Azure Monitor private endpoint"]
                end
            end

            nat["NAT gateway"]
            ip["Standard static public IP<br/>Outbound only"]
            dns["Seven private DNS zones<br/>Seven VNet links"]
            zoneGroups["Four private DNS zone groups<br/>Private endpoint DNS records"]

            automation["Automation account and managed identity<br/>Runbooks, modules, variables<br/>Schedules and job schedule associations"]
            group["Hybrid Worker group<br/>Worker registration"]
            storage["Storage account<br/>Blob service and export, recommendation,<br/>and remediation log containers<br/>Lifecycle management policy"]
            sql["SQL server and database<br/>Entra-only administrator and Automation SQL user<br/>Schema, DCR mappings, recommendations<br/>Backup retention policy"]
            ampls["Azure Monitor Private Link Scope<br/>Private-only query and ingestion<br/>Two scoped-resource associations"]
            dce["Data collection endpoint"]
            dcr["Data collection rules"]
            law["Log Analytics workspace<br/>Custom tables"]
            workbooks["Azure Monitor workbooks<br/>Optional"]
            roles["Automation identity role assignments<br/>Contributor and Monitoring Metrics Publisher: resource group<br/>Storage Blob Data Contributor: storage account"]
        end
    end

    deployer --> arm
    arm -. "Protected setup" .-> commands
    commands -. "Run on VM" .-> vm
    reader -. "Assigned to" .-> automation
    roles -. "Assigned to" .-> automation
    automation --- group
    group -. "Registered VM" .-> vm
    nsg -. "Protects worker subnet" .-> nic
    nic --- vm

    vm -->|"Poll jobs and read Automation assets"| autoPe
    autoPe --> automation
    vm -->|"Read and write blobs"| blobPe
    blobPe --> storage
    vm -->|"Read and write SQL data"| sqlPe
    sqlPe --> sql
    vm -->|"Ingest logs and query data"| monitorPe
    monitorPe --> ampls
    ampls -. "DCE association" .-> dce
    ampls -. "Workspace association" .-> law
    dce --> dcr
    dcr --> law
    workbooks -. "Queries from connected clients" .-> law
    clients --> monitorPe
    clients --> sqlPe
    clients -. "Open reports" .-> workbooks

    vm -->|"Outbound connections"| nat
    nat --> ip
    ip --> dependencies
    dns -. "Linked to VNet" .-> vnet
    zoneGroups -. "Register endpoint addresses" .-> dns
    zoneGroups -. "Attached to all four endpoints" .-> endpoints
```

Solid arrows show traffic or data flow; dashed arrows and unlabelled lines show setup, configuration, or resource relationships. The deployment control plane provisions the resource group and its resources; the protected setup path is highlighted separately.

### Resource inventory

| Area | Resources and configuration |
| --- | --- |
| Network | One VNet, separate worker and private endpoint subnets, an inbound-deny network security group, one NAT gateway, and one outbound-only static public IP. Both subnets disable default outbound access; only the worker subnet uses the NAT gateway. |
| Private connectivity | Four private endpoints for Blob Storage, SQL, Automation Hybrid Workers, and Azure Monitor. Each endpoint has a service-managed NIC and a private DNS zone group. |
| DNS | Seven private DNS zones, seven VNet links, and private endpoint DNS records managed through the zone groups. |
| Worker | One Windows Server 2022 VM, private NIC, managed OS disk, system-assigned identity, Hybrid Worker extension, and persistent module-installation Run Command. The protected initialization Run Command is temporary and removed after setup. |
| Automation | Automation account with system-assigned identity, PowerShell modules, runbooks, variables, schedules, job schedule associations, Hybrid Worker group, and worker registration. All deployed schedules target the worker group. Worker modules are also installed locally on the VM. |
| Storage | Storage account, default Blob service, dataset export containers, recommendation and remediation log containers, and a lifecycle policy that deletes blobs older than 180 days. |
| SQL | Logical SQL server with a Microsoft Entra administrator and Entra-only authentication, database, short-term backup retention policy, AOE schema, Automation SQL user and database roles, and ingestion control mappings. No public SQL firewall rules are created in private mode. |
| Monitoring | Log Analytics workspace and custom tables, data collection endpoint (DCE), data collection rules (DCRs), Azure Monitor Private Link Scope (AMPLS), and two scoped-resource associations for the workspace and DCE. |
| Permissions | Automation identity receives Reader on the target subscription, Contributor and Monitoring Metrics Publisher on the target resource group, and Storage Blob Data Contributor on the storage account. The worker VM identity receives no additional Azure RBAC assignments for setup. |
| Reports | Azure Monitor workbooks when selected during deployment. Power BI report files are provided separately; no Power BI service resources are provisioned. |
| Deployment records | ARM module deployments and an optional anonymous telemetry deployment record. These aren't additional runtime services. |

### Private DNS zones

The self-contained deployment creates and links these zones for Azure Commercial:

| Service | Private DNS zone |
| --- | --- |
| Blob Storage | `privatelink.blob.core.windows.net` |
| Azure SQL | `privatelink.database.windows.net` |
| Azure Automation | `privatelink.azure-automation.net` |
| Azure Monitor | `privatelink.monitor.azure.com` |
| Log Analytics workspace services | `privatelink.oms.opinsights.azure.com` |
| Log Analytics ingestion | `privatelink.ods.opinsights.azure.com` |
| Azure Monitor agent services | `privatelink.agentsvc.azure-automation.net` |

The Azure Monitor endpoint uses the Monitor, OMS, ODS, agent services, and Blob zones. The other three endpoints use their corresponding service zone. Zone names are adjusted for Azure US Government; private mode supports Azure Commercial and Azure US Government.

### Data and setup flows

1. **Provision and initialize:** The deployment host uses Azure Resource Manager to create the resources, install pinned worker modules, and register the worker. SQL schema and DCR initialization run on the VM through Run Command. Short-lived credentials are sent as protected parameters, not saved in deployment state, and the temporary setup command is removed afterwards.
2. **Collect:** Runbooks execute on the Windows worker, authenticate using the Automation account identity, collect data from Azure APIs, and write CSV exports to private Blob Storage.
3. **Ingest:** Ingestion runbooks read the exports, use the SQL control mappings, and send data through the private DCE and DCRs into Log Analytics custom tables.
4. **Recommend:** Recommendation runbooks query Log Analytics, write recommendation exports to Blob Storage, and ingestion runbooks persist recommendations in SQL and Log Analytics.
5. **Report:** Workbooks query Log Analytics, and Power BI reports can read SQL recommendations. Report clients need private connectivity and DNS resolution for the services they query.

Public data-plane access is disabled on Storage, SQL, Automation, the DCE, and the newly created Log Analytics workspace. The worker has no public IP. **This isn't an internet-isolated deployment:** outbound access to identity, management, package, and artifact endpoints is still required. NAT allows outbound connections, not unsolicited inbound connections.

Without `-EnablePrivateNetworking`, the existing public-endpoint deployment remains available and schedules run on Azure Automation cloud workers. You can also [reuse existing private infrastructure](../../docs-mslearn/toolkit/optimization-engine/setup-options.md#reuse-existing-customer-infrastructure) instead of creating the network and worker shown above.

## 📋 Requirements

To deploy and test AOE in your development environment, you need to fulfill some tooling and Azure permissions requirements. See more details [here](https://aka.ms/AzureOptimizationEngine/requirements).

For a self-contained private deployment:

- No existing VNet, subnet, private DNS zones, AMPLS, Automation account, or Hybrid Worker group is required.
- The deploying identity needs permission to create resources, assign AOE roles, administer the SQL database, and read the Automation identity's application client ID in Microsoft Entra ID.
- Policies must allow the outbound-only NAT public IP, the selected Windows VM size, and the resource types listed above.
- The deployment host doesn't need private connectivity. Users querying private data still need a connected network and DNS resolution.
- Optional Microsoft Entra directory exports and billing-dependent features require additional permissions; they're not enabled by provisioning the private network.

## ➕ Deployment instructions

You can deploy from **Azure Cloud Shell** (PowerShell) or another authenticated PowerShell host. See the [deployment instructions](https://aka.ms/AzureOptimizationEngine/deployment) for tooling and authentication steps. Run the deployment script from this directory and keep all scripts, Bicep modules, and the upgrade manifest from the same version together.

If you are working on a branch other than `main` and need to test the AOE deployment, use the following PowerShell instruction:

```powershell
.\Deploy-AzureOptimizationEngine.ps1 -TemplateUri "https://raw.githubusercontent.com/<GitHub user>/<repository>/<branch name>/src/optimization-engine/azuredeploy.bicep"

# Example:

.\Deploy-AzureOptimizationEngine.ps1 -TemplateUri "https://raw.githubusercontent.com/helderpinto/finops-toolkit-hp-fork/features/aoe/src/optimization-engine/azuredeploy.bicep"
```

### Self-contained private deployment

For environments that deny public service endpoints, run:

```powershell
.\Deploy-AzureOptimizationEngine.ps1 -EnablePrivateNetworking
```

Choose the target subscription, location, resource names, and workbook options when prompted. Choose a new workspace to create everything in the target resource group. The script creates the network and configured Windows worker, then initializes SQL and ingestion through that worker.

You can override the default VNet range and VM size:

```powershell
.\Deploy-AzureOptimizationEngine.ps1 `
    -EnablePrivateNetworking `
    -PrivateNetworkAddressPrefix "10.245.0.0/16" `
    -HybridWorkerVmSize "Standard_B2s_v2"
```

The worker administrator password is generated securely unless you supply `-HybridWorkerAdminPassword` as a secure string. The generated password isn't retained; use Azure VM password reset if interactive administration is needed.

> [!IMPORTANT]
> The Windows VM, NAT gateway, public IP, private endpoints, storage, database, and monitoring resources incur ongoing charges. Peering, VPN connections, and corporate DNS integration aren't created automatically. If policies prohibit all public IP resources or require centralized egress, use the existing-infrastructure option with an approved outbound path.

After deployment, verify that all four private endpoints are approved and that the worker resolves the service hostnames to private addresses. Run an export and ingestion on the worker, then check actual Blob Storage contents, Log Analytics records, and SQL recommendations. A successful infrastructure deployment alone doesn't verify data collection.

See the [private networking deployment instructions](../../docs-mslearn/toolkit/optimization-engine/setup-options.md#deploy-with-private-networking) for silent settings, existing-resource reuse, permissions, and upgrades.

## 🛫 Get started with AOE

After deploying AOE, there are several ways for you to get started contributing:

1. Develop new Azure Workbooks or improve existing ones. AOE Workbooks are available from within the Log Analytics workspace chosen during installation (check the `Workbooks` blade inside the workspace). Check the Workbooks [code](./views/workbooks/) and [documentation](https://aka.ms/AzureOptimizationEngine/reports). 

1. Improve the built-in [Power BI report](./views/). See [documentation](https://aka.ms/AzureOptimizationEngine/reports) for an understanding of all report pages.

1. Contribute with new optimization recommendations or improve existing ones (check the [Runbooks folder](./runbooks/)).
