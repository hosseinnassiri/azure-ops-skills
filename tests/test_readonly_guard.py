"""Tests for .claude/hooks/readonly_guard.py, the read-only guard shared by every skill in this repo.

Run: python tests/test_readonly_guard.py   (exits 1 on any failure; CI runs it)

Deny cases live in this file, not on a command line: the guard (correctly) blocks a command
line that contains them.
"""

import json
import subprocess
import sys
from pathlib import Path

GUARD = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parent.parent / ".claude" / "hooks" / "readonly_guard.py"


def bash(c):
    return {"tool_name": "Bash", "tool_input": {"command": c}}


def ps(c):
    return {"tool_name": "PowerShell", "tool_input": {"command": c}}


ALLOW, DENY = 0, 2
CASES = [
    # --- reads used by the skills
    (bash('az graph query -q "authorizationresources | where type =~ \'x\' | take 1"'), ALLOW),
    (bash("az graph query -q @queries/01-unattached-disks.kql --first 1000"), ALLOW),
    (ps("az rest --method GET --url https://graph.microsoft.com/v1.0/users"), ALLOW),
    (bash("az ad sp list --all"), ALLOW),
    (bash("az ad signed-in-user show"), ALLOW),
    (bash("az role assignment list --all | jq ."), ALLOW),
    (bash("az account show"), ALLOW),
    (bash("az account management-group list -o table"), ALLOW),
    (bash("az monitor metrics list --resource x --metric Percentage"), ALLOW),
    (bash("az advisor recommendation list --category Cost --subscription s"), ALLOW),
    (bash("az consumption usage list --start-date 2026-01-01"), ALLOW),
    (bash("az consumption reservation summary list --grain monthly"), ALLOW),
    (bash("az cognitiveservices account deployment list -g rg -n acct"), ALLOW),
    (bash('az disk show --ids x --query "{state:diskState}"'), ALLOW),
    (bash('az vm get-instance-view --ids x --query "instanceView.statuses[].code"'), ALLOW),
    (bash("az keyvault list"), ALLOW),
    (bash("az extension show -n resource-graph"), ALLOW),
    (bash("az extension add -n resource-graph"), ALLOW),
    (bash("az version"), ALLOW),
    (bash("az --version"), ALLOW),
    (bash("az role assignment create --help"), ALLOW),
    # --- runners and dev commands
    (bash("pwsh -NoProfile -File .claude/skills/rbac-auditor/scripts/Invoke-RbacAudit.ps1 -Scope tenant"), ALLOW),
    (bash("pwsh ./.claude/skills/waste-hunter/tests/Test-WasteHunt.ps1"), ALLOW),
    (bash("uv run --project roastbot pytest -q"), ALLOW),
    (bash("git add .gitignore AGENTS.md"), ALLOW),
    ({"toolName": "powershell", "toolArgs": {"command": "az role definition list"}}, ALLOW),
    # --- writes
    (bash("az role assignment list --all && az role assignment delete --ids x"), DENY),
    (bash("az disk delete --ids x --yes"), DENY),
    (bash("az vm deallocate --ids x"), DENY),
    (bash("az group create -n rg -l eastus"), DENY),
    (bash("az tag create --resource-id x --tags a=b"), DENY),
    (bash("az ad app credential reset --id x"), DENY),
    (bash("az ad group member add --group g --member-id m"), DENY),
    (bash("az extension add -n some-other-extension"), DENY),
    (ps("New-AzRoleAssignment -ObjectId x"), DENY),
    ({"toolName": "bash", "toolArgs": json.dumps({"command": "az role assignment create --role Owner"})}, DENY),
    (bash('pwsh -Command "az role assignment create --role Owner"'), DENY),
    # --- HTTP methods and hosts
    (bash("az rest --method POST --url https://graph.microsoft.com/v1.0/x"), DENY),
    (bash("az rest --method=patch --url https://graph.microsoft.com/v1.0/x"), DENY),
    (bash("az rest --url https://graph.microsoft.com/v1.0/x"), DENY),
    (bash("az rest --method GET --url https://management.azure.com/x"), DENY),
    (bash("az rest --method GET --url https://graph.microsoft.com/v1.0/x --body {}"), DENY),
    (bash("curl -X POST https://graph.microsoft.com/v1.0/x"), DENY),
    # --- secrets
    (bash("az account get-access-token"), DENY),
    (bash("az storage account keys list -n st"), DENY),
    (bash("az storage account show-connection-string -n st"), DENY),
    (bash("az keyvault secret list --vault-name kv"), DENY),
    (bash("az webapp config appsettings list -g rg -n app"), DENY),
    (bash("az redis list-keys -g rg -n r"), DENY),
    (bash("az aks get-credentials -g rg -n k"), DENY),
    (bash("az ad app credential list --id x"), DENY),
    # --- CLI context (users run these themselves)
    (bash("az login --tenant x"), DENY),
    (bash("az account set -s x"), DENY),
    # --- reports
    (bash("git add reports/x.md"), DENY),
    (bash("git add -f ."), DENY),
]


def main():
    fails = 0
    for payload, want in CASES:
        p = subprocess.run([sys.executable, str(GUARD)], input=json.dumps(payload), capture_output=True, text=True)
        cmd = payload.get("tool_input", payload.get("toolArgs"))
        ok = p.returncode == want
        fails += not ok
        if not ok:
            print("FAIL", "want", want, "got", p.returncode, str(cmd)[:100], p.stderr.strip()[:120])
    print(f"{len(CASES) - fails}/{len(CASES)} guard cases passed")
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
