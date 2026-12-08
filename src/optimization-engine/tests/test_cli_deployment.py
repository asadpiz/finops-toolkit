# Copyright (c) Microsoft Corporation.
# Licensed under the MIT License.

import base64
import contextlib
import gzip
import importlib.util
import io
import json
from pathlib import Path
import subprocess
import unittest
from unittest.mock import Mock, patch


MODULE_PATH = Path(__file__).resolve().parents[1] / "deploy_azure_optimization_engine.py"
SPEC = importlib.util.spec_from_file_location("aoe_cli", MODULE_PATH)
aoe = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(aoe)


class CliDeploymentTests(unittest.TestCase):
    def setUp(self):
        self.settings = {
            "Location": "swedencentral",
            "ResourceGroupId": "/subscriptions/sub/resourceGroups/rg",
            "VmName": "aoe-auto-worker",
        }
        self.cli = Mock()
        self.cli.subscription = "sub"
        self.cli.token.side_effect = lambda audience: "secret-" + audience
        self.cli.redact.side_effect = lambda text: text
        self.cli.collection.return_value = iter([])
        self.cli.rest.side_effect = [
            {},
            {"properties": {"instanceView": {"executionState": "Succeeded", "exitCode": 0, "output": "AOE_PRIVATE_SETUP_SUCCEEDED"}}},
            None,
        ]

    def initialize(self):
        with patch.object(aoe.time, "sleep"), contextlib.redirect_stdout(io.StringIO()):
            aoe.initialize_private_deployment(self.cli, "arm", "graph", "sql", self.settings)

    def test_sends_secrets_on_stdin_not_in_argv(self):
        cli = aoe.AzureCli("sub")
        payload = {"protectedParameters": [{"value": "secret-token"}]}
        with patch.object(aoe.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, "{}", "")) as run:
            cli.rest("put", "https://management.azure.com/test", payload, sensitive=True)
        command = run.call_args.args[0]
        self.assertIn("@/dev/stdin", command)
        self.assertNotIn("secret-token", " ".join(command))
        self.assertEqual(json.loads(run.call_args.kwargs["input"]), payload)
        self.assertIn("--subscription", command)

    def test_suppresses_credential_bearing_failure_output(self):
        cli = aoe.AzureCli()
        with patch.object(aoe.subprocess, "run", return_value=subprocess.CompletedProcess([], 1, "", "secret-token")):
            with self.assertRaises(aoe.DeploymentError) as failure:
                cli.rest("put", "/test", {"secret": "secret-token"}, sensitive=True)
        self.assertNotIn("secret-token", str(failure.exception))
        self.assertIn("exit 1", str(failure.exception))

    def test_cloud_metadata_command_does_not_receive_unsupported_subscription_argument(self):
        cli = aoe.AzureCli("sub")
        with patch.object(aoe.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, "{}", "")) as run:
            cli.run("cloud", "show")
        self.assertNotIn("--subscription", run.call_args.args[0])

    def test_packages_shared_setup_and_models_with_only_protected_tokens(self):
        payloads = []
        original_side_effect = self.cli.rest.side_effect

        def capture(method, uri, payload=None, **kwargs):
            if method == "put":
                payloads.append(json.loads(json.dumps(payload)))
            return next(original_side_effect)

        self.cli.rest.side_effect = capture
        self.initialize()
        properties = payloads[0]["properties"]
        self.assertEqual({item["name"] for item in properties["protectedParameters"]},
                         {"ArmAccessToken", "SqlAccessToken", "GraphAccessToken"})
        self.assertNotIn("secret-", json.dumps(properties["parameters"]))
        files_parameter = next(item["value"] for item in properties["parameters"] if item["name"] == "FilesBase64")
        files = json.loads(gzip.decompress(base64.b64decode(files_parameter)))
        self.assertIn("Setup-LogAnalyticsTablesAndDCRs.ps1", files)
        self.assertIn("Initialize-OptimizationDatabase.ps1", files)
        self.assertIn("model/recommendations-table.sql", files)
        self.assertEqual(self.cli.rest.call_args_list[-1].args[0], "delete")

    def test_rejects_provisioning_success_without_execution_success(self):
        self.cli.rest.side_effect = [
            {},
            {"properties": {"provisioningState": "Succeeded", "instanceView": {"executionState": "Failed", "exitCode": 1}}},
            None,
        ]
        with self.assertRaisesRegex(aoe.DeploymentError, "Worker setup failed"):
            self.initialize()
        self.assertEqual(self.cli.rest.call_args_list[-1].args[0], "delete")

    def test_requires_both_zero_exit_code_and_success_marker(self):
        for code, output in [(1, "AOE_PRIVATE_SETUP_SUCCEEDED"), (0, "unconfirmed")]:
            with self.subTest(code=code, output=output):
                self.cli.rest.side_effect = [
                    {},
                    {"properties": {"instanceView": {"executionState": "Succeeded", "exitCode": code, "output": output}}},
                    None,
                ]
                with self.assertRaisesRegex(aoe.DeploymentError, "didn't confirm"):
                    self.initialize()

    def test_cleans_up_after_run_command_submission_failure(self):
        self.cli.rest.side_effect = [aoe.DeploymentError("submission failed"), None]
        with self.assertRaisesRegex(aoe.DeploymentError, "submission failed"):
            self.initialize()
        self.assertEqual(self.cli.rest.call_args_list[-1].args[0], "delete")

    def test_cleanup_failure_prevents_success(self):
        self.cli.rest.side_effect = [
            {},
            {"properties": {"instanceView": {"executionState": "Succeeded", "exitCode": 0, "output": "AOE_PRIVATE_SETUP_SUCCEEDED"}}},
            aoe.DeploymentError("cleanup failed"),
        ]
        with self.assertRaisesRegex(aoe.DeploymentError, "cleanup failed"):
            self.initialize()

    def test_existing_role_assignment_is_not_recreated_with_another_name(self):
        scope = "/subscriptions/sub/resourceGroups/rg/providers/Microsoft.Storage/storageAccounts/aoesa"
        self.cli.collection.return_value = iter([{
            "properties": {"principalId": "PRINCIPAL", "scope": scope.upper(), "roleDefinitionId": "/roles/role"}
        }])
        aoe.ensure_role(self.cli, scope, "principal", "role")
        self.cli.rest.assert_not_called()

    def test_rejects_partial_admin_and_invalid_network_before_calling_azure(self):
        required = ["--resource-group", "rg", "--name-prefix", "aoe123", "--location", "swedencentral"]
        for extra in (["--sql-admin-name", "user"], ["--address-prefix", "10.0.0.0/24"],
                      ["--template-base-uri", "http://example.com/"], ["--name-prefix", "INVALID"]):
            with self.subTest(extra=extra), contextlib.redirect_stderr(io.StringIO()):
                with self.assertRaises(SystemExit) as failure:
                    aoe.parse_args(required + extra)
                self.assertEqual(failure.exception.code, 2)

    def test_full_deployment_orchestrates_infrastructure_and_setup_without_local_powershell(self):
        for existing_vm in (False, True):
            with self.subTest(existing_vm=existing_vm):
                cli = Mock()
                cli.sensitive_values = []
                cli.token.return_value = "access-token"
                payloads = []

                def run(*args, **kwargs):
                    if args[:2] == ("account", "show"):
                        return {"id": "sub", "tenantId": "tenant", "user": {"name": "user@contoso.com"}}
                    if args[:2] == ("cloud", "show"):
                        return {
                            "name": "AzureCloud",
                            "endpoints": {"resourceManager": "https://management.azure.com/", "microsoftGraphResourceId": "https://graph.microsoft.com/"},
                            "suffixes": {"sqlServerHostname": ".database.windows.net"},
                        }
                    if args[:2] == ("group", "exists"):
                        return existing_vm
                    if args[:2] == ("resource", "list"):
                        return [{"type": "Microsoft.Compute/virtualMachines", "name": "aoe123-auto-worker"}]
                    if args[:3] == ("deployment", "sub", "create"):
                        payloads.append(json.loads(json.dumps(kwargs["payload"])))
                        return {"properties": {"provisioningState": "Succeeded"}}
                    raise AssertionError(f"Unexpected CLI command: {args}")

                def rest(method, url, *args, **kwargs):
                    if "/me?" in url:
                        return {"id": "user-id", "userPrincipalName": "user@contoso.com"}
                    if "/servicePrincipals/" in url:
                        return {"appId": "client-id"}
                    if "/automationAccounts/" in url:
                        return {"identity": {"principalId": "principal-id"}, "properties": {"publicNetworkAccess": False}}
                    if "/workspaces/" in url:
                        return {"properties": {"publicNetworkAccessForIngestion": "Disabled", "publicNetworkAccessForQuery": "Disabled"}}
                    if "/dataCollectionEndpoints/" in url:
                        return {"properties": {"networkAcls": {"publicNetworkAccess": "Disabled"}}}
                    return {"properties": {"publicNetworkAccess": "Disabled"}}

                def collection(url):
                    if "/jobSchedules?" in url:
                        return iter([{"properties": {"runOn": "aoe123-auto-workers"}}])
                    return iter([{"name": "AzureOptimization_DeploymentDate"}])

                cli.run.side_effect = run
                cli.rest.side_effect = rest
                cli.collection.side_effect = collection
                args = aoe.parse_args(["--resource-group", "rg", "--name-prefix", "aoe123",
                                       "--location", "swedencentral", "--skip-workbooks"])
                with patch.object(aoe, "AzureCli", return_value=cli), patch.object(aoe.shutil, "which", return_value="/usr/bin/az"), \
                        patch.object(aoe, "ensure_role") as role, patch.object(aoe, "initialize_private_deployment") as setup, \
                        contextlib.redirect_stdout(io.StringIO()):
                    aoe.deploy(args)
                parameters = payloads[0]["parameters"]
                self.assertTrue(parameters["enablePrivateNetworking"]["value"])
                self.assertEqual(parameters["hybridWorkerVmAlreadyExists"]["value"], existing_vm)
                self.assertEqual("hybridWorkerAdminPassword" in parameters, not existing_vm)
                role.assert_called_once()
                setup.assert_called_once()
                self.assertEqual(setup.call_args.args[-1]["AutomationClientId"], "client-id")
                self.assertEqual(setup.call_args.args[-1]["SqlServerEndpoint"], "aoe123-sql.database.windows.net")

    def test_token_failure_stops_before_creating_resources(self):
        cli = Mock()
        cli.run.side_effect = [
            {"id": "sub", "tenantId": "tenant", "user": {"name": "user"}},
            {"name": "AzureCloud", "endpoints": {"resourceManager": "arm", "microsoftGraphResourceId": "graph"},
             "suffixes": {"sqlServerHostname": ".database.windows.net"}},
        ]
        cli.token.side_effect = aoe.DeploymentError("SQL token unavailable")
        args = aoe.parse_args(["--resource-group", "rg", "--name-prefix", "aoe123", "--location", "swedencentral"])
        with patch.object(aoe, "AzureCli", return_value=cli), patch.object(aoe.shutil, "which", return_value="/usr/bin/az"), \
                contextlib.redirect_stdout(io.StringIO()):
            with self.assertRaisesRegex(aoe.DeploymentError, "SQL token unavailable"):
                aoe.deploy(args)
        cli.rest.assert_not_called()
        self.assertEqual(cli.run.call_count, 2)


if __name__ == "__main__":
    unittest.main()
