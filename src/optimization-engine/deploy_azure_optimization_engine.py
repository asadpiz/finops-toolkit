# Copyright (c) Microsoft Corporation.
# Licensed under the MIT License.

"""Deploy self-contained private AOE using Azure CLI, without local Az PowerShell."""

import argparse
import base64
from datetime import datetime, timezone
import gzip
import ipaddress
import json
from pathlib import Path
import re
import secrets
import shutil
import subprocess
import sys
import time
import uuid
from urllib.parse import urlparse


SOURCE = Path(__file__).resolve().parent
DEFAULT_ARTIFACTS = "https://microsoft.github.io/finops-toolkit/deploy/optimization-engine/latest/"


class DeploymentError(RuntimeError):
    """A deployment or validation step failed."""


class AzureCli:
    def __init__(self, subscription=None):
        self.subscription = subscription
        self.sensitive_values = []

    def redact(self, text):
        for value in self.sensitive_values:
            text = text.replace(value, "[REDACTED]")
        return text

    def run(self, *args, payload=None, sensitive=False, timeout=7200):
        command = ["az", *args, "--output", "json", "--only-show-errors"]
        if self.subscription and args[0] != "cloud":
            command.extend(["--subscription", self.subscription])
        try:
            result = subprocess.run(
                command,
                input=json.dumps(payload) if payload is not None else None,
                capture_output=True,
                text=True,
                timeout=timeout,
                check=False,
            )
        except subprocess.TimeoutExpired as error:
            raise DeploymentError(f"Azure CLI timed out running {' '.join(args[:3])}.") from error
        if result.returncode:
            detail = "Credential-bearing request output withheld." if sensitive else self.redact(result.stderr or result.stdout)
            raise DeploymentError(f"Azure CLI {' '.join(args[:3])} failed (exit {result.returncode}): {detail}")
        if result.stderr.strip():
            print(self.redact(result.stderr.strip()), file=sys.stderr)
        try:
            return json.loads(result.stdout) if result.stdout.strip() else None
        except json.JSONDecodeError as error:
            raise DeploymentError(f"Azure CLI returned invalid JSON for {' '.join(args[:3])}.") from error

    def rest(self, method, url, payload=None, sensitive=False):
        args = ["rest", "--method", method, "--url", url]
        if payload is not None:
            # Cloud Shell is Linux. Keep passwords and tokens out of files and process arguments.
            args.extend(["--body", "@/dev/stdin"])
        return self.run(*args, payload=payload, sensitive=sensitive)

    def collection(self, url):
        while url:
            page = self.rest("get", url)
            yield from page["value"]
            url = page.get("nextLink")

    def token(self, resource):
        result = self.run("account", "get-access-token", "--resource", resource, timeout=120)
        if not result or not result.get("accessToken"):
            raise DeploymentError(f"Azure CLI didn't return an access token for {resource}.")
        self.sensitive_values.append(result["accessToken"])
        return result["accessToken"]


def parse_args(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--subscription", help="Target subscription ID or name; defaults to the current CLI subscription.")
    parser.add_argument("--resource-group", required=True)
    parser.add_argument("--name-prefix", required=True, help="3-21 lowercase letters or digits; used for AOE resource names.")
    parser.add_argument("--location", required=True, help="Azure region, for example swedencentral.")
    parser.add_argument("--workspace-name", help="Defaults to <name-prefix>-la, in the target resource group.")
    parser.add_argument("--sql-database-name", default="azureoptimization")
    parser.add_argument("--sql-admin-name")
    parser.add_argument("--sql-admin-object-id")
    parser.add_argument("--sql-admin-type", choices=["User", "Group", "ServicePrincipal"], default="User")
    parser.add_argument("--address-prefix", default="10.245.0.0/16")
    parser.add_argument("--worker-vm-size", default="Standard_B2s_v2")
    parser.add_argument("--template-base-uri", default=DEFAULT_ARTIFACTS, help="HTTPS base URL for published AOE runbooks.")
    parser.add_argument("--tag", action="append", default=[], metavar="KEY=VALUE")
    parser.add_argument("--skip-workbooks", action="store_true")
    parser.add_argument("--setup-only", action="store_true", help="Resume SQL/DCR setup and workbooks on an existing private deployment; don't redeploy infrastructure.")
    args = parser.parse_args(argv)
    if not re.fullmatch(r"[a-z0-9]{3,21}", args.name_prefix):
        parser.error("--name-prefix must contain 3-21 lowercase letters or digits.")
    if bool(args.sql_admin_name) != bool(args.sql_admin_object_id):
        parser.error("Supply --sql-admin-name and --sql-admin-object-id together.")
    if args.sql_admin_type != "User" and not args.sql_admin_object_id:
        parser.error("Non-user SQL administrators require --sql-admin-name and --sql-admin-object-id.")
    if args.sql_admin_object_id:
        try:
            uuid.UUID(args.sql_admin_object_id)
        except ValueError:
            parser.error("--sql-admin-object-id must be an object GUID in the target tenant.")
    try:
        network = ipaddress.IPv4Network(args.address_prefix)
        if network.prefixlen > 23:
            raise ValueError("two /24 subnets are required")
    except ValueError as error:
        parser.error(f"--address-prefix must be an IPv4 network containing two /24 subnets: {error}")
    uri = urlparse(args.template_base_uri)
    if uri.scheme != "https" or not uri.netloc or uri.query or uri.fragment:
        parser.error("--template-base-uri must be an HTTPS base URL without query parameters or a fragment.")
    if any("=" not in tag or not tag.split("=", 1)[0].strip() for tag in args.tag):
        parser.error("--tag must use KEY=VALUE with a nonempty key.")
    return args


def ensure_role(cli, scope, principal_id, role_id):
    assignments = cli.collection(
        f"{scope}/providers/Microsoft.Authorization/roleAssignments?api-version=2022-04-01&$filter=atScope()"
    )
    if any(
        item["properties"]["principalId"].lower() == principal_id.lower()
        and item["properties"]["roleDefinitionId"].lower().endswith("/" + role_id)
        and item["properties"]["scope"].lower() == scope.lower()
        for item in assignments
    ):
        return
    name = uuid.uuid5(uuid.NAMESPACE_URL, f"{scope.lower()}/{principal_id.lower()}/{role_id}")
    cli.rest("put", f"{scope}/providers/Microsoft.Authorization/roleAssignments/{name}?api-version=2022-04-01", {
        "properties": {
            "roleDefinitionId": f"/subscriptions/{cli.subscription}/providers/Microsoft.Authorization/roleDefinitions/{role_id}",
            "principalId": principal_id,
            "principalType": "ServicePrincipal",
        }
    })


def initialize_private_deployment(cli, arm, graph, sql_audience, settings):
    manifest = json.loads((SOURCE / "upgrade-manifest.json").read_text(encoding="utf-8-sig"))
    settings["AccountsVersion"] = next(
        module["url"].rsplit("/", 1)[1] for module in manifest["modules"] if module["name"] == "Az.Accounts"
    )
    files = {
        name: (SOURCE / name).read_text(encoding="utf-8-sig")
        for name in ("Initialize-OptimizationDatabase.ps1", "Setup-LogAnalyticsTablesAndDCRs.ps1")
    }
    files.update({f"model/{path.name}": path.read_text(encoding="utf-8-sig") for path in (SOURCE / "model").glob("*.sql")})
    payload = {
        "location": settings["Location"],
        "properties": {
            "source": {"script": (SOURCE / "Initialize-PrivateDeployment.ps1").read_text(encoding="utf-8-sig")},
            "parameters": [
                {"name": "SettingsJson", "value": json.dumps(settings)},
                {"name": "FilesBase64", "value": base64.b64encode(gzip.compress(json.dumps(files).encode("utf-8"))).decode("ascii")},
            ],
            "protectedParameters": [
                {"name": "ArmAccessToken", "value": cli.token(arm)},
                {"name": "SqlAccessToken", "value": cli.token(sql_audience)},
                {"name": "GraphAccessToken", "value": cli.token(graph)},
            ],
            "timeoutInSeconds": 1800,
            "asyncExecution": False,
            "treatFailureAsDeploymentFailure": True,
        },
    }
    parent = f"{settings['ResourceGroupId']}/providers/Microsoft.Compute/virtualMachines/{settings['VmName']}/runCommands"
    name = "aoe-private-setup-" + uuid.uuid4().hex[:12]
    uri = f"{parent}/{name}?api-version=2024-07-01"
    try:
        cli.rest("put", uri, payload, sensitive=True)
        deadline = time.monotonic() + 2100
        while time.monotonic() < deadline:
            time.sleep(15)
            command = cli.rest("get", uri + "&$expand=instanceView")
            properties = command["properties"]
            view = properties.get("instanceView") or {}
            state = view.get("executionState")
            if state == "Succeeded":
                if view.get("exitCode") != 0 or "AOE_PRIVATE_SETUP_SUCCEEDED" not in view.get("output", ""):
                    raise DeploymentError("Worker setup didn't confirm successful SQL and DCR initialization: " + cli.redact(json.dumps(view)))
                print("SQL schema, Log Analytics tables, DCRs, and SQL ingestion mappings initialized.")
                break
            if state in ("Failed", "Canceled", "TimedOut") or properties.get("provisioningState") == "Failed":
                raise DeploymentError("Worker setup failed: " + cli.redact(json.dumps(view)))
        else:
            raise DeploymentError("Timed out waiting for private SQL and DCR initialization.")
    finally:
        failure_in_progress = sys.exc_info()[0] is not None
        payload.clear()
        try:
            cli.rest("delete", uri)
            deadline = time.monotonic() + 120
            while any(item["name"] == name for item in cli.collection(f"{parent}?api-version=2024-07-01")):
                if time.monotonic() >= deadline:
                    raise DeploymentError(f"Run Command cleanup didn't finish. Remove {parent}/{name} after checking its status.")
                time.sleep(5)
        except DeploymentError as error:
            if not failure_in_progress:
                raise
            print(f"ERROR: Private setup cleanup also failed: {error}", file=sys.stderr)


def deploy(args):
    if not shutil.which("az"):
        raise DeploymentError("Azure CLI is required. Run this script in Azure Cloud Shell.")
    if not Path("/dev/stdin").exists():
        raise DeploymentError("This launcher requires Linux, such as Azure Cloud Shell, for protected stdin payloads.")
    for name in ("azuredeploy.bicep", "Initialize-PrivateDeployment.ps1", "Initialize-OptimizationDatabase.ps1",
                 "Setup-LogAnalyticsTablesAndDCRs.ps1", "upgrade-manifest.json"):
        if not (SOURCE / name).is_file():
            raise DeploymentError(f"Missing deployment dependency: {name}. Use a complete AOE checkout or package.")
    workbooks = sorted((SOURCE / "views/workbooks").glob("*.bicep"))
    if not list((SOURCE / "model").glob("*.sql")) or (not args.skip_workbooks and not workbooks):
        raise DeploymentError("Missing SQL model or workbook files. Use a complete AOE checkout or package.")
    cli = AzureCli(args.subscription)
    account = cli.run("account", "show", timeout=120)
    cli.subscription = account["id"]
    cloud = cli.run("cloud", "show")
    if cloud["name"] not in ("AzureCloud", "AzureUSGovernment"):
        raise DeploymentError("Automation Private Link is supported here only in AzureCloud and AzureUSGovernment.")
    arm = cloud["endpoints"]["resourceManager"].rstrip("/")
    graph = cloud["endpoints"]["microsoftGraphResourceId"].rstrip("/")
    sql_domain = cloud["suffixes"]["sqlServerHostname"].lstrip(".")
    sql_audience = f"https://{sql_domain}/"
    tenant_id = account["tenantId"]
    print(f"Using Azure CLI subscription {cli.subscription} in tenant {tenant_id}.")

    # Fail before provisioning if any setup audience is unavailable; refresh after deployment.
    for audience in (arm + "/", graph + "/", sql_audience):
        cli.token(audience)
    cli.sensitive_values.clear()
    if args.sql_admin_object_id:
        admin_name, admin_id = args.sql_admin_name, args.sql_admin_object_id
    else:
        user = cli.rest("get", graph + "/v1.0/me?$select=id,userPrincipalName")
        if not user.get("id") or not user.get("userPrincipalName"):
            raise DeploymentError("Graph didn't return the signed-in user. Supply --sql-admin-name and --sql-admin-object-id.")
        admin_name, admin_id = user["userPrincipalName"], user["id"]

    prefix = args.name_prefix
    automation = prefix + "-auto"
    storage = prefix + "sa"
    sql_server = prefix + "-sql"
    workspace = args.workspace_name or prefix + "-la"
    group_id = f"/subscriptions/{cli.subscription}/resourceGroups/{args.resource_group}"
    group_url = arm + group_id
    automation_url = f"{group_url}/providers/Microsoft.Automation/automationAccounts/{automation}"
    workspace_id = f"{group_id}/providers/Microsoft.OperationalInsights/workspaces/{workspace}"
    tags = dict(tag.split("=", 1) for tag in args.tag)
    group_exists = cli.run("group", "exists", "--name", args.resource_group)
    resources = cli.run("resource", "list", "--resource-group", args.resource_group) if group_exists else []
    existing = {(item["type"].lower(), item["name"].lower()) for item in resources}
    if not args.setup_only:
        parameters = {
            "rgName": args.resource_group,
            "projectLocation": args.location,
            "templateLocation": args.template_base_uri.rstrip("/") + "/",
            "storageAccountName": storage,
            "automationAccountName": automation,
            "sqlServerName": sql_server,
            "sqlServerAlreadyExists": ("microsoft.sql/servers", sql_server) in existing,
            "sqlDatabaseName": args.sql_database_name,
            "logAnalyticsReuse": False,
            "logAnalyticsWorkspaceName": workspace,
            "logAnalyticsWorkspaceRG": args.resource_group,
            "userPrincipalName": admin_name,
            "userObjectId": admin_id,
            "sqlAdminPrincipalType": args.sql_admin_type,
            "cloudEnvironment": cloud["name"],
            "resourceTags": tags,
            "enablePrivateNetworking": True,
            "privateNetworkAddressPrefix": args.address_prefix,
            "hybridWorkerVmSize": args.worker_vm_size,
            "hybridWorkerVmAlreadyExists": ("microsoft.compute/virtualmachines", automation + "-worker") in existing,
        }
        if not parameters["hybridWorkerVmAlreadyExists"]:
            password = "aA1!" + secrets.token_urlsafe(32)
            cli.sensitive_values.append(password)
            parameters["hybridWorkerAdminPassword"] = password
        print("Deploying private infrastructure and configured Windows Hybrid Worker. This can take 30 minutes or more.")
        deployment = cli.run(
            "deployment", "sub", "create", "--name", "aoe-cli-" + uuid.uuid4().hex[:12],
            "--location", args.location, "--template-file", str(SOURCE / "azuredeploy.bicep"),
            "--parameters", "@/dev/stdin",
            payload={"parameters": {key: {"value": value} for key, value in parameters.items()}},
            sensitive=True,
        )
        if deployment["properties"].get("provisioningState") != "Succeeded":
            raise DeploymentError("Private infrastructure deployment didn't succeed. Inspect Azure deployment operations.")
        parameters.clear()
    elif not group_exists:
        raise DeploymentError("--setup-only requires an existing self-contained private deployment.")

    auto = cli.rest("get", automation_url + "?api-version=2023-11-01")
    vm_name = automation + "-worker"
    for url, access_properties in (
        (automation_url + "?api-version=2023-11-01", {"publicNetworkAccess": False}),
        (f"{group_url}/providers/Microsoft.Storage/storageAccounts/{storage}?api-version=2022-09-01", {"publicNetworkAccess": "Disabled"}),
        (f"{group_url}/providers/Microsoft.Sql/servers/{sql_server}?api-version=2022-05-01-preview", {"publicNetworkAccess": "Disabled"}),
        (arm + workspace_id + "?api-version=2020-08-01", {"publicNetworkAccessForIngestion": "Disabled", "publicNetworkAccessForQuery": "Disabled"}),
        (f"{group_url}/providers/Microsoft.Insights/dataCollectionEndpoints/{automation}-dce?api-version=2022-06-01", {"networkAcls": {"publicNetworkAccess": "Disabled"}}),
    ):
        resource = cli.rest("get", url)
        if any(resource["properties"].get(key) != value for key, value in access_properties.items()):
            raise DeploymentError(f"Expected private-only service configuration at {url}. Run a full private deployment first.")

    schedules = list(cli.collection(automation_url + "/jobSchedules?api-version=2023-11-01"))
    if not schedules or any(item["properties"].get("runOn") != automation + "-workers" for item in schedules):
        raise DeploymentError("All AOE schedule associations must target the self-contained Hybrid Worker group.")
    principal_id = auto["identity"]["principalId"]
    service_principal = cli.rest("get", f"{graph}/v1.0/servicePrincipals/{principal_id}?$select=appId")
    if not service_principal.get("appId"):
        raise DeploymentError("Could not resolve the Automation managed identity's application client ID.")
    ensure_role(cli, f"{group_id}/providers/Microsoft.Storage/storageAccounts/{storage}",
                principal_id, "ba92f5b4-2d11-453d-a403-e96b0029c9fe")
    variables_url = automation_url + "/variables"
    if not any(item["name"] == "AzureOptimization_DeploymentDate"
               for item in cli.collection(variables_url + "?api-version=2023-11-01")):
        cli.rest("put", variables_url + "/AzureOptimization_DeploymentDate?api-version=2023-11-01", {
            "properties": {
                "isEncrypted": False,
                "description": "The date of the initial engine deployment",
                "value": json.dumps(datetime.now(timezone.utc).date().isoformat()),
            }
        })
    initialize_private_deployment(cli, arm + "/", graph + "/", sql_audience, {
        "ResourceGroupName": args.resource_group,
        "ResourceGroupId": group_id,
        "VmName": vm_name,
        "Location": args.location,
        "AutomationAccountName": automation,
        "AutomationClientId": service_principal["appId"],
        "WorkspaceName": workspace,
        "WorkspaceResourceGroupName": args.resource_group,
        "SqlServerEndpoint": f"{sql_server}.{sql_domain}",
        "SqlDatabaseName": args.sql_database_name,
        "CloudEnvironment": cloud["name"],
        "SubscriptionId": cli.subscription,
        "TenantId": tenant_id,
        "AccountId": account["user"]["name"],
    })
    if not args.skip_workbooks:
        for template in workbooks:
            print(f"Deploying workbook: {template.stem}")
            result = cli.run(
                "deployment", "group", "create", "--resource-group", args.resource_group,
                "--name", "aoe-cli-" + template.stem,
                "--template-file", str(template),
                "--parameters", "@/dev/stdin",
                payload={"parameters": {"workbookSourceId": {"value": workspace_id}, "resourceTags": {"value": tags}}},
            )
            if result["properties"].get("provisioningState") != "Succeeded":
                raise DeploymentError(f"Workbook deployment didn't succeed: {template.stem}")
    cli.sensitive_values.clear()
    print(f"AOE deployment completed: {group_id}")
    print("Private infrastructure, SQL model, and ingestion configuration are ready. Verify actual inventory and recommendations after runbooks execute.")
    print("Optional directory-wide and billing permissions aren't granted by this launcher.")


def main(argv=None):
    args = parse_args(argv)
    try:
        deploy(args)
    except (DeploymentError, OSError, ValueError, KeyError) as error:
        print(f"ERROR: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
