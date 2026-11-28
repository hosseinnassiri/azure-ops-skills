# azure-ops-skills

**Read-only** Azure operations skills for **Claude Code** and **GitHub Copilot**, in one repo and one plugin
marketplace. None of them change anything in Azure. They read, rank and report, and suggest fixes as text for
a human to run.

| Skill | What it does | Docs | License |
|---|---|---|---|
| **rbac-auditor** | Audits Azure RBAC and Entra ID app credentials: privileged roles at broad scope, direct and guest assignments, orphaned assignments, over-privileged service principals, wildcard custom roles, expiring secrets, permanent and stale access | [README](.claude/skills/rbac-auditor/README.md) | MIT |
| **waste-hunter** | Finds wasted spend (40 waste types) with a ranked report, estimated monthly savings and quick wins | [README](.claude/skills/waste-hunter/README.md) | MIT |
| **roastbot** | Finds Azure waste and roasts whoever owns it, with a Wall of Shame HTML report. Also a standalone Python agent | [README](roastbot/README.md) | Apache-2.0 |

## Install

Add the marketplace once, then install the skills you want:

| | Claude Code | GitHub Copilot CLI |
|---|---|---|
| Add the marketplace | `/plugin marketplace add hosseinnassiri/azure-ops-skills` | `copilot plugin marketplace add hosseinnassiri/azure-ops-skills` |
| Install | `/plugin install rbac-auditor@azure-ops-skills`<br>`/plugin install waste-hunter@azure-ops-skills`<br>`/plugin install roastbot@azure-ops-skills` | `copilot plugin install rbac-auditor@azure-ops-skills`<br>`copilot plugin install waste-hunter@azure-ops-skills`<br>`copilot plugin install roastbot@azure-ops-skills` |

Then ask, e.g. *"audit RBAC for the tenant"*, *"find wasted spend in subscription X"*, or *"roast my Azure
subscription"*. rbac-auditor and waste-hunter installs follow the latest commit on `main`. RoastBot is
versioned and updates when its version changes.

Working in a clone of this repo, you don't need to install anything. Claude Code and Copilot both read the
skills from `.claude/skills/`, and the repo's read-only guard hook applies.

**Moved here:** waste-hunter came from `hosseinnassiri/azure-waste-hunter` and RoastBot from
`hosseinnassiri/azure-finops-agent`. Existing installs from those marketplaces keep working but get no new
updates. Reinstall from `azure-ops-skills`.

## Prerequisites

- Azure CLI with the `resource-graph` extension, and `az login`
- PowerShell 7 (`pwsh`; 7.5+ for waste-hunter) for rbac-auditor and waste-hunter
- [uv](https://docs.astral.sh/uv/) for RoastBot
- Python 3 for the guard hook (only when working in a clone)

## Safety

Every skill is read-only by design, and in a clone that's enforced at several layers: a PreToolUse guard
hook shared by Claude Code and Copilot (`.claude/hooks/readonly_guard.py`), Claude Code deny/ask rules
(`.claude/settings.json`), and each skill's own allowlist inside its scripts. Reports land in `reports/` or
`roastbot-out/` under the folder you run from. They contain identity data and resource IDs, so gitignore
them there. See [AGENTS.md](AGENTS.md) for the full rules.

## Layout

```
.claude-plugin/marketplace.json     the marketplace: rbac-auditor, waste-hunter, roastbot
.claude/skills/rbac-auditor/        skill + plugin root (SKILL.md, queries, scripts, .claude-plugin/plugin.json)
.claude/skills/waste-hunter/        skill + plugin root (SKILL.md, queries, scripts, tests)
.claude/hooks/readonly_guard.py     read-only guard (Claude Code + Copilot)
.claude/settings.json               guard hook, deny and ask rules
.github/hooks/readonly-guard.json   the same guard for Copilot
.github/workflows/                  shared.yml (guard, manifests), waste-hunter.yml, roastbot.yml (tests + releases)
roastbot/                           RoastBot: Python project, its two plugins, tests, release tooling
docs/waste-hunter/                  waste-hunter development guide, roadmap, Copilot VS Code settings
tests/test_readonly_guard.py        guard tests
AGENTS.md, CLAUDE.md                rules for every agent
```

## Contributing

Each skill has its own dev guide and tests (see the table in [AGENTS.md](AGENTS.md)). CI runs only the
workflows whose paths changed.
