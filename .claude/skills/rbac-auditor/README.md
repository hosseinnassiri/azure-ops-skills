# rbac-auditor

A **read-only** agent skill that audits Azure RBAC and Entra ID app credentials and
flags risky or stale access. It works with **Claude Code** and **GitHub Copilot**
(agent mode in VS Code / Visual Studio / JetBrains, Copilot CLI, and the cloud agent).
Part of [azure-ops-skills](https://github.com/hosseinnassiri/azure-ops-skills).

It writes a markdown report (summary by risk, then findings by check) and a CSV to
`./reports/rbac-auditor/` in the folder you run it from. Reports contain identity data, so gitignore
`reports/` there.

## What it checks

| # | Check |
|---:|---|
| 1 | Owner / Contributor / User Access Administrator / RBAC Administrator at root, management group or subscription scope |
| 2 | Roles assigned directly to users instead of groups |
| 3 | Guest (external) users and foreign groups with any role |
| 4 | Orphaned assignments (principal deleted) |
| 5 | Service principals and managed identities with Owner or UAA |
| 6 | Custom roles with wildcard actions (`*`, `*/write`, `Microsoft.Authorization/*`, ...) |
| 7 | App registration secrets/certificates expired or expiring within 30 days |
| 8 | Permanent (non-PIM) privileged assignments, when PIM data is readable (Entra ID P2) |
| 9 | Principals with no sign-in in 90+ days, when sign-in data is readable |

A check that needs a permission or licence you don't have is reported as
`not assessed (missing permission: X)` / `not assessed (missing licence: X)`, and the
rest of the audit still runs. See [SKILL.md](SKILL.md) for the risk rules and the
permission table.

## Prerequisites

- Azure CLI 2.60+ with the `resource-graph` extension (`az extension add -n resource-graph`)
- PowerShell 7+ (`pwsh`)
- `az login` to the tenant you want to audit: Reader on the scope, and a Graph token that
  can read directory objects, applications and (optionally) audit logs

## Install

| | Claude Code | GitHub Copilot CLI |
|---|---|---|
| Add the marketplace | `/plugin marketplace add hosseinnassiri/azure-ops-skills` | `copilot plugin marketplace add hosseinnassiri/azure-ops-skills` |
| Install | `/plugin install rbac-auditor@azure-ops-skills` | `copilot plugin install rbac-auditor@azure-ops-skills` |

On Claude Code 2.1.275 or later, one step also works:
`/plugin install rbac-auditor --marketplace hosseinnassiri/azure-ops-skills`.

Installs follow the latest commit on `main`. Inside a clone of azure-ops-skills, the
skill is available without installing anything (both agents read `.claude/skills/`).

## Use

Ask the agent, e.g. *"audit RBAC for the tenant"*, *"who has Owner?"*,
*"any expiring secrets?"*, *"find stale access in subscription X"*.

Or run the script directly (from a clone, at the repo root):

```powershell
pwsh -NoProfile -File .claude/skills/rbac-auditor/scripts/Invoke-RbacAudit.ps1 -Scope tenant
pwsh -NoProfile -File .claude/skills/rbac-auditor/scripts/Invoke-RbacAudit.ps1 -Scope mg:<mgId>
pwsh -NoProfile -File .claude/skills/rbac-auditor/scripts/Invoke-RbacAudit.ps1 -Scope subs:<id1>,<id2> -Checks 1,5,9
```

**Multiple tenants:** the audit covers the signed-in tenant only, and leaves subscriptions in
other tenants out of the report (`-ShowOtherTenants` lists them as "not covered"). To audit
another tenant, run `az login --tenant <id>` yourself and re-run; the agent never switches tenants.

## Exclusions

Approved exceptions (break-glass accounts, known pipeline identities) go in
[`exclusions.yaml`](exclusions.yaml) (examples only) or `./exclusions.local.yaml` in the
folder you run from (real IDs; keep it out of git). Each needs `principalId`, `reason`,
`approvedBy`, `reviewDate`, and optionally `checks: [..]`. Excluded findings are still
listed in their own section, and entries past their review date stop applying and are
flagged.

## Safety model

| Layer | What it does |
|---|---|
| `SKILL.md` rules | Read-only, reports stay local, no secrets, skip on missing permission, remediation is text only |
| `scripts/AzReadOnly.ps1` | The script's own allowlist: Graph calls are GET-only, and `hint`, `secretText` and `key` are stripped from responses |
| Repo guard hook (in a clone only) | `.claude/hooks/readonly_guard.py` denies shell commands outside the read-only allowlist, for Claude Code and Copilot. An installed plugin doesn't bring it along |

The Azure CLI's default Graph token carries broad *ReadWrite* scopes, so read-only is
enforced by these layers, not by the token.

## Layout

```
SKILL.md                     skill definition (Claude Code + Copilot)
.claude-plugin/plugin.json   plugin manifest (this folder is also the installable plugin)
exclusions.yaml              allowlist template
queries/*.kql                Resource Graph queries, one per check
scripts/Invoke-RbacAudit.ps1 orchestrator
scripts/AzReadOnly.ps1       read-only az / Graph helpers
tests/Test-RbacAudit.ps1     offline tests on synthetic tenants (no Azure calls)
```

Run the tests with `pwsh ./.claude/skills/rbac-auditor/tests/Test-RbacAudit.ps1` (about 15 seconds).

## Known limits

- Resource Graph doesn't return tenant-root or management-group assignments, so the
  script adds them with `az role assignment list --scope` (using `--fill-principal-name false`).
- Check 8's PIM branch (P2 tenants) is covered by the offline tests but hasn't run against a real P2 tenant yet.
  Check its first results by hand.
- Check 9 "no sign-in recorded" is a weaker signal than "last sign-in N days ago".
  Managed identity sign-ins in particular may not appear in the service principal
  sign-in activity report.
- Principal lookups are one Graph GET per unique principal (cached), which is fine for
  hundreds of principals. Very large tenants take a while.

## License

MIT, see [LICENSE](LICENSE).
