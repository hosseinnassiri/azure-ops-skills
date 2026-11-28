# azure-ops-skills

Read-only Azure operations skills for Claude Code and GitHub Copilot: audit access, find wasted spend, and roast the waste, without ever changing anything in Azure.

Each skill writes its report to `./reports/<skill-name>/` in the folder you run it from, and a check it lacks
permission for is skipped and marked "not assessed" instead of failing the run.

## rbac-auditor

Audits Azure RBAC and Entra ID app credentials and ranks risky or stale access: privileged roles at broad scope,
direct and guest assignments, orphaned assignments, over-privileged service principals and managed identities,
wildcard custom roles, expired or expiring secrets and certificates, permanent (non-PIM) and stale access.
Output: `reports/rbac-auditor/` (markdown report + CSV). [Details](.claude/skills/rbac-auditor/README.md).

**Trigger phrases:** "audit RBAC", "who has Owner", "who can grant access", "review role assignments",
"stale access", "orphaned assignments", "guest access in Azure", "expiring secrets", "expiring certificates",
"app registration credentials", "least privilege review".

**Required permissions**

| Permission | Needed for |
|---|---|
| Azure **Reader** on the audited scope (tenant root group, management group or subscriptions) | role assignments, custom roles, Resource Graph queries (checks 1-6, 8) |
| Graph `Directory.Read.All` (or `User.Read.All` + `Application.Read.All`) | resolving names, guests, orphaned assignments (checks 1-5) |
| Graph `Application.Read.All` | expiring app secrets and certificates (check 7) |
| Graph `AuditLog.Read.All`, plus **Entra ID P1** for users | stale sign-ins (check 9) |
| **Entra ID P2** (PIM) | permanent vs. eligible privileged assignments (check 8) |

**Example prompt:** *"Audit RBAC across my tenant and tell me who has Owner or User Access Administrator at
subscription scope or above, plus any app secrets expiring in the next 30 days."*

## waste-hunter

Scans a tenant, management group or subscriptions for wasted spend across 40 waste types (unattached disks,
idle gateways, stopped-but-billing VMs, oversized VMs, underused reservations and more), confirms idle resources
with 30 days of metrics, and ranks findings by estimated monthly savings with quick wins.
Output: `reports/waste-hunter/<timestamp>/` (markdown, HTML, CSV, per-owner lists, trends).
[Details](.claude/skills/waste-hunter/README.md).

**Trigger phrases:** "find waste", "find wasted spend", "cleanup candidates", "orphaned resources",
"unused resources", "Azure cost savings", "right-size", "reservation utilization", "what can we delete in Azure".

**Required permissions**

| Permission | Needed for |
|---|---|
| Azure **Reader** on the subscriptions to scan | inventory through Resource Graph, Advisor recommendations |
| **Monitoring Reader** (optional) | idle time from 30 days of metrics |
| **Cost Management Reader** (optional) | billed cost instead of list-price estimates |
| **Reservations Reader** (optional) | reservation utilization |
| No Graph permissions | |

**Example prompt:** *"Find wasted spend in subscription Prod-Apps, in CAD, and give me the quick wins first."*

## roastbot

RoastBot, a rude FinOps auditor: sweeps Resource Graph for waste (idle and stopped-but-billing VMs, unattached
disks, orphaned IPs and NICs, old snapshots, empty App Service plans), verifies it with read-only tools, and
renders an HTML report with a Wall of Shame. Also runs as a standalone Python agent.
Output: `reports/roastbot/` (findings, roasts, report.html, history). [Details](roastbot/README.md).

**Trigger phrases:** "roast my Azure subscription", "run RoastBot", "find Azure waste", "cloud cost waste",
`/roastbot:roast`.

**Required permissions**

| Permission | Needed for |
|---|---|
| Azure **Reader** on the subscriptions to roast | Resource Graph sweep, VM metrics, disk and VM state, activity log, Advisor |
| No Graph permissions | |

**Example prompt:** *"Roast my Azure subscription, and go easy on nothing."* (Add `--demo` for short idle
thresholds on a fresh test subscription.)

## Install

| | Claude Code | GitHub Copilot CLI |
|---|---|---|
| Add the marketplace | `/plugin marketplace add hosseinnassiri/azure-ops-skills` | `copilot plugin marketplace add hosseinnassiri/azure-ops-skills` |
| Install a skill | `/plugin install <skill>@azure-ops-skills` | `copilot plugin install <skill>@azure-ops-skills` |

`<skill>` is `rbac-auditor`, `waste-hunter` or `roastbot`. In a clone of this repo you don't need to install
anything: both agents read `.claude/skills/`, and the repo's read-only guard hook applies.

Prerequisites: Azure CLI with the `resource-graph` extension and `az login`; PowerShell 7 (7.5+ for waste-hunter)
for rbac-auditor and waste-hunter; [uv](https://docs.astral.sh/uv/) for RoastBot.

waste-hunter moved here from `hosseinnassiri/azure-waste-hunter` and RoastBot from
`hosseinnassiri/azure-finops-agent`. Installs from those marketplaces keep working but get no updates.

## Safety and contributing

Every skill is read-only by design. Each SKILL.md carries its own safety rules, so a skill stays read-only when
installed anywhere. In a clone, a guard hook shared by Claude Code and Copilot (`.claude/hooks/readonly_guard.py`)
and Claude Code deny rules (`.claude/settings.json`) also block anything outside those rules. Reports contain
identity data and resource IDs, so `reports/` is gitignored.

All agent and contributor instructions, the shared rules and each skill's development notes, are in
[CLAUDE.md](CLAUDE.md). Licenses: rbac-auditor and waste-hunter are MIT, RoastBot is Apache-2.0.
