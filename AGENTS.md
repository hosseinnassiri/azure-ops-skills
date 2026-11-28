# AGENTS.md

Instructions for every coding agent working in this repo (Claude Code, GitHub Copilot, Codex and others).
`CLAUDE.md` imports this file. Each skill also has its own authoritative development guide, listed below:
read it before changing that skill.

## What this is

A monorepo of **read-only** Azure operations skills, published as one plugin marketplace
(`.claude-plugin/marketplace.json`) for Claude Code and GitHub Copilot CLI:

| Skill | Where | Dev guide | Tests |
|---|---|---|---|
| rbac-auditor | `.claude/skills/rbac-auditor/` | this file ("rbac-auditor") | `python tests/test_readonly_guard.py`, plus a live run |
| waste-hunter | `.claude/skills/waste-hunter/` | `docs/waste-hunter/DEVELOPING.md` | `pwsh ./.claude/skills/waste-hunter/tests/Test-WasteHunt.ps1` |
| RoastBot | `roastbot/` (a full Python project) | `roastbot/CLAUDE.md` | in `roastbot/`: `uv run ruff check . && uv run ruff format --check . && uv run pytest -q` |

rbac-auditor and waste-hunter live in `.claude/skills/`, so both agents pick them up when working in this
repo, and each skill folder is also its plugin root (`.claude-plugin/plugin.json` beside `SKILL.md`).
RoastBot's plugin is `roastbot/plugins/roastbot-full/`.

## Hard rules (every skill, every agent)

1. **All Azure access is READ-ONLY.** Never create, update, delete, deallocate, start, stop, restart,
   resize, move, lock, tag or assign anything: no role assignments, role definitions, app registrations,
   credentials or PIM settings either. Allowed:
   - `az graph query`, and `az ... list` / `show` / `get-instance-view` reads that don't return secret
     material, e.g. `az role assignment list`, `az role definition list`, `az ad ... list/show`,
     `az monitor metrics list`, `az advisor recommendation list`, `az consumption ... list`,
     `az cognitiveservices account deployment list`, `az disk show`, `az vm get-instance-view`,
     `az account show/list`, `az account management-group list/show`
   - `az rest --method GET` against `https://graph.microsoft.com/` only. No other method, no `--body`,
     no other host
   - one non-az read: `GET https://prices.azure.com/api/retail/prices`, with service/SKU/region/currency
     filters only, never anything from the tenant
   - `az extension add -n resource-graph`, after asking the user (a local CLI change)
2. **Don't change CLI context yourself.** No `az login`, `az logout` or `az account set`. Ask the user to run
   them (`! az login --tenant <id>`). The waste-hunter runner switches subscriptions itself for multi-tenant
   scans and restores the default afterwards; that's inside the script, not a command for you.
3. **Remediation is text for a human.** Suggested fixes and commands in reports are never executed, even if
   asked in passing. Tell the user to run them.
4. **Never print secrets, keys, tokens or connection strings**: no `keys list`, `list-keys`,
   `show-connection-string`, `keyvault secret ...`, `appsettings list`, `credential ...`, `generate-sas`,
   `get-credentials`, `get-access-token`. Only metadata (names, key IDs, dates). Never output the Graph
   `hint`, `secretText` or `key` fields. Queries project named columns, never `properties` or `tags`
   wholesale. If a secret shows up anyway, redact it.
5. **Reports stay local.** `reports/`, `roastbot-out/` and `out/` hold identity data, resource IDs and owners.
   They're gitignored. Never commit them, never `git add -f`, never paste them into PRs, issues or external
   services.
6. **Missing permission or licence: skip, mark, continue.** Report the check as
   `not assessed (missing permission: X)` or `not assessed (missing licence: X)` and run the rest.
7. **RoastBot's `demo plant` / `demo cleanup` create and delete demo resources.** That's the only code here
   that writes to Azure. Run it only when the user explicitly asks for the demo.
8. **Don't loosen the guard rails to get past a block.** Ask the user instead.

## Guard rails

| Layer | Binds | What |
|---|---|---|
| `.claude/hooks/readonly_guard.py` | Claude Code (`.claude/settings.json`), Copilot CLI and cloud agent (`.github/hooks/readonly-guard.json`) | PreToolUse hook that denies shell commands outside rule 1, plus token printing, `az login`/`account set`, Az/Mg write cmdlets and `git add` of reports. Tests: `tests/test_readonly_guard.py` |
| `.claude/settings.json` `permissions` | Claude Code | waste-hunter's deny rules, RoastBot's ask rules |
| `docs/waste-hunter/copilot-vscode-settings.jsonc` | Copilot in VS Code | approval rules; VS Code reads them only from **User** settings, so the user pastes them in. Until then, ask before running any `az` command yourself |
| Each skill's script | everywhere, including plugin installs | rbac-auditor: `scripts/AzReadOnly.ps1`; waste-hunter: `Invoke-AzRead` in `scripts/lib/AzRead.ps1`; RoastBot: read-only Resource Graph code and `--read-only` Azure MCP |

The guard checks the whole command line, including quoted text, so a command whose *text* mentions a write
(for example an `echo` of a label containing "az ... create") is blocked too. Put such strings in a file.
Add new deny cases to `tests/test_readonly_guard.py`, not to a command line.

## rbac-auditor

- Runner: `.claude/skills/rbac-auditor/scripts/Invoke-RbacAudit.ps1` (PowerShell 7). All az calls go through
  `Invoke-AzJson` / `Invoke-GraphGet` in `scripts/AzReadOnly.ps1`, which enforce rule 1 and strip credential
  values. Keep it that way.
- One KQL file per check in `queries/`, single-quoted strings only (no `%`, no double quotes), so they survive
  any shell. Resource Graph omits root and management-group scope assignments; the runner adds them with
  `az role assignment list --scope ... --fill-principal-name false`.
- Windows: `az.cmd` mangles `&`, `|` and parentheses in arguments. The runner calls the CLI's bundled Python
  (`CLI2\python.exe -X utf8 -IBm azure.cli`) directly.
- PowerShell gotchas already hit here (keep them fixed): an `[ordered]` dictionary indexed by an int is
  positional; `return , $array` plus `@()` nests the array; `pwsh -File` passes `-Checks 1,5,9` as one string;
  `ConvertFrom-Json` turns ISO dates into local `DateTime`.
- Validate a change with a live run against the user's login (read-only) and read the report. There is no
  offline fixture suite yet.

## Changing code

- Read the skill's dev guide first. They record bugs that were found and fixed.
- Run that skill's tests before every commit, and the guard tests if you touch `.claude/hooks/` or
  `tests/`. CI runs them per skill (`.github/workflows/`).
- A bug fix needs a test that fails without it, where the skill has a suite.
- RoastBot releases on every push to `main` that changes its shipped files (see `roastbot/CLAUDE.md`
  "Releases"): `git pull` after pushing, and never write GitHub's skip-ci marker in a commit message.
