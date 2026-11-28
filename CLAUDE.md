# azure-ops-skills

The one set of instructions for every agent working in this repo (Claude Code, GitHub Copilot, Codex and
others; `AGENTS.md` and `.github/copilot-instructions.md` point here). A monorepo of **read-only** Azure
operations skills, published as one plugin marketplace (`.claude-plugin/marketplace.json`):

| Skill | Where | Plugin root | Tests |
|---|---|---|---|
| rbac-auditor | `.claude/skills/rbac-auditor/` | the skill folder | `pwsh ./.claude/skills/rbac-auditor/tests/Test-RbacAudit.ps1` |
| waste-hunter | `.claude/skills/waste-hunter/` | the skill folder | `pwsh ./.claude/skills/waste-hunter/tests/Test-WasteHunt.ps1` |
| RoastBot | `roastbot/` (a full Python project) | `roastbot/plugins/roastbot-full/` | in `roastbot/`: `uv run ruff check . && uv run ruff format --check . && uv run pytest -q` |

Each SKILL.md repeats the shared rules it depends on, so a skill stays safe when it's installed as a plugin
outside this repo. **When you change a rule here, change it in the SKILL.md files too.**

## Shared rules

These apply to every skill, every agent and every script in this repo.

1. **Read-only Azure access.** Never create, update, delete, deallocate, start, stop, restart, resize, move,
   lock, tag or assign anything: no role assignments, role definitions, app registrations, credentials, group
   memberships or PIM settings either. Allowed:
   - `az graph query`, and `az ... list` / `show` / `get-instance-view` reads that don't return secret
     material: `az role assignment list`, `az role definition list`, `az ad ... list/show`,
     `az monitor metrics list`, `az monitor activity-log list`, `az advisor recommendation list`,
     `az consumption ... list`, `az cognitiveservices account deployment list`, `az disk show`,
     `az vm get-instance-view`, `az account show/list`, `az account management-group list/show`
   - `az rest --method GET` against `https://graph.microsoft.com/` only. No other method, no `--body`, no other
     host, and no `curl` / `Invoke-RestMethod` against Azure or Graph
   - one non-az read: `GET https://prices.azure.com/api/retail/prices`, with service/SKU/region/currency filters
     only, never anything from the tenant
   - `az extension show/add -n resource-graph` (add only after asking the user: it's a local CLI change)

   Remediation is text for a human. Suggested fixes and commands in reports are never executed, even if asked
   in passing.
2. **No secrets printed.** Never print secrets, keys, tokens or connection strings, and never run commands that
   return them: `keys list`, `list-keys`, `show-connection-string`, `keyvault secret ...`, `appsettings list`,
   `credential ...`, `generate-sas`, `get-credentials`, `get-access-token`. Only metadata (names, key IDs,
   dates). Never output the Graph `hint`, `secretText` or `key` fields. Queries project named columns, never
   `properties` or `tags` wholesale. If a secret shows up anyway, redact it.
3. **Reports go to `./reports/<skill-name>/`** under the folder the skill runs from, and `reports/` is gitignored:
   `reports/rbac-auditor/`, `reports/waste-hunter/<timestamp>/`, `reports/roastbot/`. They hold identity data,
   resource IDs and owners. Never commit them, never `git add -f`, never paste them into PRs, issues or external
   services. Outside this repo, tell the user to gitignore `reports/`.
4. **Skip and report checks that lack permissions.** If a check needs an Azure role, a Graph permission or an
   Entra licence the login doesn't have, don't fail the run: mark the check
   `not assessed (missing permission: X)` / `not assessed (missing licence: X)` (waste-hunter: the tenant or check
   `partial` / `failed`, with the missing access), say so first and plainly, and run the rest.
5. **Don't change CLI context yourself.** No `az login`, `az logout` or `az account set`: ask the user to run them
   (`! az login --tenant <id>`). The waste-hunter runner switches subscriptions itself for multi-tenant scans
   and restores the default; that's inside the script, not a command for you.
6. **RoastBot's `demo plant` / `demo cleanup` create and delete demo resources.** That's the only code here that
   writes to Azure. Run it only when the user explicitly asks for the demo.
7. **Don't loosen the guard rails to get past a block.** Ask the user instead.

### Guard rails

| Layer | Binds | What |
|---|---|---|
| `.claude/hooks/readonly_guard.py` | Claude Code (`.claude/settings.json`), Copilot CLI and cloud agent (`.github/hooks/readonly-guard.json`) | PreToolUse hook that denies shell commands outside rule 1, plus secret reads, `az login`/`account set`, Az/Mg write cmdlets and `git add` of reports. Tests: `tests/test_readonly_guard.py` |
| `.claude/settings.json` `permissions` | Claude Code | waste-hunter's deny rules, RoastBot's ask rules |
| `docs/waste-hunter/copilot-vscode-settings.jsonc` | Copilot in VS Code | approval rules; VS Code reads them only from **User** settings, so the user pastes them in. Until then, ask before running any `az` command yourself |
| Each skill's own code | everywhere, including plugin installs | rbac-auditor: `scripts/AzReadOnly.ps1`; waste-hunter: `Invoke-AzRead` in `scripts/lib/AzRead.ps1`; RoastBot: read-only Resource Graph code and `--read-only` Azure MCP |

The guard checks the whole command line, including quoted text, so a command whose *text* mentions a write
(an `echo` of a label containing "az ... create", say) is blocked too. Put such strings in a file. Add new deny
cases to `tests/test_readonly_guard.py`, not to a command line.

### Working in this repo

- Read the skill's notes below before changing it. They record bugs that were found and fixed.
- Run that skill's tests before every commit, and the guard tests if you touch `.claude/hooks/` or `tests/`.
  CI runs them per skill (`.github/workflows/`: `shared.yml`, `waste-hunter.yml`, `roastbot.yml`).
- A bug fix needs a test that fails without it, where the skill has a suite.
- In any SKILL.md, never write `$0`, `$1` or `$ARGUMENTS`, even as prices: the skill loader substitutes them
  ("Cost $0" was rendered as "Cost -AllTenants"). Refer to files in a skill as `${CLAUDE_SKILL_DIR}/...`, and tell
  agents that don't substitute it to use the skill folder's full path.
- `.mcp.json` gives sessions here RoastBot's read-only Azure MCP server. It must match `roastbot/.mcp.json`
  (RoastBot's tests check this).
- rbac-auditor and waste-hunter plugins have no `version`, so installs follow the latest commit on `main`.
  RoastBot's are versioned and released by CI (see its notes).

## Per-skill notes

### rbac-auditor

Paths are relative to `.claude/skills/rbac-auditor/`.

- Runner: `scripts/Invoke-RbacAudit.ps1` (PowerShell 7). All az calls go through `Invoke-AzJson` /
  `Invoke-GraphGet` in `scripts/AzReadOnly.ps1`, which enforce shared rule 1 and strip credential values. Keep it
  that way.
- One KQL file per check in `queries/`, single-quoted strings only (no `%`, no double quotes), so they survive
  any shell. Resource Graph omits root and management-group scope assignments; the runner adds them with
  `az role assignment list --scope ... --fill-principal-name false`.
- Exclusions: `exclusions.yaml` (examples, committed) plus `./exclusions.local.yaml` in the working folder
  (real IDs, gitignored). Entries need a reason and a review date; expired ones stop applying and are flagged.
- Windows: `az.cmd` mangles `&`, `|` and parentheses in arguments. The runner calls the CLI's bundled Python
  (`CLI2\python.exe -X utf8 -IBm azure.cli`) directly.
- PowerShell gotchas already hit here (keep them fixed): an `[ordered]` dictionary indexed by an int is
  positional; `return , $array` plus `@()` nests the array; `pwsh -File` passes `-Checks 1,5,9` as one string;
  `ConvertFrom-Json` turns ISO dates into local `DateTime`.
- Offline tests: `tests/Test-RbacAudit.ps1` builds synthetic tenants (base, Entra ID P2 with PIM, a login
  missing directory/app/audit-log/Resource Graph access, subscription scope) and runs the real runner with
  `-FixtureDir`. Fixture mode (`Use-AzFixture` in `scripts/AzReadOnly.ps1`) answers each az call from
  `responses.json` (first regex match on the joined arguments) and takes "now" from `clock.json`. The allowlist and
  secret stripping still run, and a call no fixture answers is logged and fails the test. Each query's fixture rows
  are computed from one assignment list with filters that mirror the KQL, so a new query filter needs its mirror.
  The tests can't check KQL syntax or real az error text: validate a query change with a live, read-only run too.
- Expired credentials (check 7) are `low`: they can't sign in, and as `critical` they buried the access findings.
- Check 8's PIM branch is tested only on synthetic data. It covers checks 1 and 5's privileged assignments and
  skips deleted principals (check 4 reports those).

### waste-hunter

Paths are relative to `.claude/skills/waste-hunter/` unless they start with `./` (repo root). The runner is
`scripts/Invoke-WasteHunt.ps1` (PowerShell 7.5+); its functions are in `scripts/lib/*.ps1`, dot-sourced into the
runner's scope. The guard tests scan every script under `scripts/`, so all `az` calls must go through
`Invoke-AzRead` (`scripts/lib/AzRead.ps1`), whose allow list is the waste-hunter part of shared rule 1.

**Inventory and queries**

- Prefer Azure Resource Graph for inventory: one `.kql` file per waste type in `queries/`, numbered
  `NN-name.kql`. The runner runs every `queries/*.kql` in order.
- `az cognitiveservices account deployment list` is used because Azure OpenAI deployments aren't in Resource
  Graph. Read only name, SKU, capacity, model and creation date from its output.
- Every waste query returns the same columns: `wasteType, id, name, type, tenantId, subscriptionId,
  resourceGroup, location, owner, app, env, createdTime, ageDays, idleDays, idleSource, sku, tier,
  sizeGb, os, extra, confidence, reason, ignored`. `07-advisor-cost.kql` adds `recommendationId,
  monthlySavings, currency`. The runner relies on this schema, so a new waste type must keep it.
- Candidate queries (08-12, 16-18, 23-29, 36, 37) return **candidates** plus a `checkInputs` object (only the
  fields the metric check needs). The runner's `Confirm-Candidate` checks 30 days of metrics and turns each
  candidate into findings or drops it as in use, so nothing is reported as idle on inventory alone. Never put env
  vars, app settings or connection strings in `checkInputs`. A candidate type must come with synthetic test cases
  that it should flag AND cases it should drop.
- Anything that may be some app's data store or dependency (a storage account behind an Azure Files mount, a
  registry a Container App references) gets low confidence and "do not delete" wording. Quiet is not the same as
  safe to delete.
- Run queries from files: `az graph query -q @path/to/file.kql`. Passing KQL inline through `az.cmd` on Windows
  mangles double quotes. `//` comments in `.kql` files are fine.
- Resource Graph returns booleans as `0`/`1`.
- Some column names are reserved in Resource Graph's KQL and fail with a bare `ParserFailure`: `shards` (query 26
  uses `shardCount`) and `kind` (`| project kind = tostring(kind)` fails; reading `kind` is fine). A static test
  rejects both, but fixtures can't catch others, so run new queries against a login.
- Resource Graph lets a query join a table other than its main table only once
  (`DisallowedMaxNumberOfRemoteTables`). Joining the main table to itself is fine. Vaults, for example, are also in
  `recoveryservicesresources`. A static test checks this, because fixtures can't.
- The runner learns which waste types a query emits from its text: `wasteType = 'x'`, or
  `wasteType = iff(<cond>, 'x', 'y')` for two (query 22). Any other expression hides the types, and a failed query
  would then report their findings as resolved.

**Waste types, exclusions, quick wins**

- **Each waste type is a record** in `scripts/types/NN-name.ps1`, named after its query. It holds the label, flags
  (`Candidate`, `Parent`, `PartialSaving`, `CommitmentEligible`, `QuickWin`) and the `Check`, `LivePrice`,
  `Estimate` and `Action` script blocks (see the header of `scripts/lib/WasteTypes.ps1` for the keys and the
  variables each block can use). A new waste type is a query, a record, fixtures (`tests/New-Fixtures.ps1`) and
  entries in the suite's expected finding set and cost cases. Nothing else in the runner changes.
  `Import-WasteTypes` rejects unknown keys, a candidate without `Check` and a record without `Action`, and the
  tests check that every query has a record.
- A type whose data isn't in Resource Graph has no query: its record has a `Collect` block that returns rows in
  the shared column set, once per scan (34, reservations). It must add what it really checked to
  `$CollectScopes[<type>]`, so an earlier finding it didn't recheck is "not rechecked", never "resolved".
- `QuickWin` only for types whose fix is reversible (deallocate, scale to zero, pause, a schedule) or removes
  something nothing depends on. Never for data stores, backups, licences or anything that can't be got back (an IP
  range).
- An Action block sees only `$f`, `$who` and `$id`. Use `$f.sku`, not `$sku` (that's only set in LivePrice and
  Estimate), or the run stops.
- Exclusion: queries compute `ignored` from the tag `waste-hunter:ignore=true` (case-insensitive) and the runner
  drops those rows and counts them. Don't filter them in KQL, or the excluded count is lost. The exclusions file
  (`./waste-hunter.exclusions.json` in the working folder, gitignored) is applied by `Set-Exclusion` before the
  metric checks and again after, for findings a check creates. To exclude something for a user, edit that file.
  Never tag the resource.
- Exclusions apply before metric checks, so an exclusion on a candidate that would have been dropped still counts
  as a match. "Matched nothing" only fires for resources no query returns.

**Output and history**

- Reports go to `reports/waste-hunter/<timestamp>/` (shared rule 3). `-Compare auto` and the trends read the
  sibling folders of the output folder, so earlier scans must sit in the same `reports/waste-hunter/`.

**Gotchas found during validation (keep these fixed)**

- **Resource Graph silently drops subscriptions the token can't read**, so "0 rows" isn't proof of "no waste".
  The runner runs `scripts/coverage-check.kql` first in each tenant pass and marks the tenant `partial`/`failed`
  for any expected subscription it can't see. Never remove this.
- `az graph query` uses the *current* subscription's tenant token, so multi-tenant scans need one pass per tenant,
  switched with `az account set` inside the runner and restored in `finally`.
- `az monitor metrics list` silently clips a long window to the most recent ~30 days. Query 30-day windows.
- `az consumption usage list` returns cost-less legacy-schema records for some billing types (e.g. Visual Studio
  subscriptions). The runner detects this, warns, and falls back to Advisor or list-price estimates.
- The Retail Prices API rate-limits (HTTP 429). `Invoke-PriceApi` retries with backoff, and the API is treated as
  down only after 3 failed lookups in a row. Its names are inconsistent: App Service uses `P1 v3` and `I1 v2` but
  also `P0v3` and `P1mv3`, so query both spellings. Elastic Premium (`EP*`), Premium SSD v2 and Ultra disks have
  no flat monthly meter and use `scripts/pricing.json`.
- **Strict mode throws on a missing key read with dot syntax**: on `[ordered]`, on plain hashtables, on
  `ConvertFrom-Json -AsHashtable` output, and on any property of `$null`. Read optional fields from az or API
  output with `Get-Key $obj 'key'` or `$h['key']`, never `$obj.key`.
- Metric quirks: Log Analytics `Ingestion Volume` counts records, not bytes, and both it and `Query Count` need
  `--aggregation Count`. `StorageUsed` (ACR) and capacity metrics only take hourly grains, so don't combine them
  with daily metrics in one call. A dimension split (`--filter "X eq '*'"`) returns no series at all for zero
  activity, which `Get-MetricStats` treats as 0.
- An empty list from a pipeline can arrive in a function as a single `$null`. Filter nulls before reading
  properties (`Format-GroupCost` crashed on a second scan with nothing resolved).
- Don't name helpers after built-in aliases: `h` is `Get-History` (the HTML escaper was `H`), and aliases win over
  functions. Don't assign `$pid`, which is read-only.
- Fixture timestamps are absolute, so fixture mode judges data against `tests/fixtures/clock.json` (written by
  `tests/New-Fixtures.ps1`), not the system clock. Without it, idle days drift a day each day and CI breaks.
  Report metadata (`generated`, `firstSeen`) uses the real run time (`$RunTime`).
- Billed cost is the saving only when the fix removes the whole bill. Tier changes and retention-only findings
  (`$PartialSavingTypes`, `partialSaving`) use the price difference.
- Metric checks run in `ForEach-Object -Parallel` runspaces (`Invoke-InParallel`), which dot-source the lib files
  and get only the variables in its `$vars` (including `$Pricing`). A variable a check reads must be passed there,
  or it's `$null` in parallel and works only with `-Parallel 1`. Shared state must be thread-safe (`$AzEvents`,
  `$MetricCache`).
- `Get-MetricStats` splits by every dimension in `--filter` and keys a series by its values joined with `/`; it
  keeps `Max`, `Min`, `Values` and per-split `BySplit`/`MaxBySplit`/`MinBySplit`/`PointsBySplit`. Judge "always
  idle" on a per-split minimum with enough points (20+ days hourly), not on the sum.
- The runner sets `AZURE_EXTENSION_USE_DYNAMIC_INSTALL=no` so az never prompts or installs an extension itself. A
  missing `resource-graph` extension fails the tenant with the fix in the message.
- Fixture mode (`-FixtureDir`) replaces the `az` process call itself, so tests don't exercise the real az stderr or
  exit-code handling. A fixture folder's `faults.json` injects az failures (with real az stderr text) to test retry
  and error handling offline, but check new messages against a real login.
- Load Balancer, NAT Gateway and private endpoint prices are published under `armRegionName` `Global` / `US Gov`,
  not per region (`Get-PriceZone`).
- In the runner, don't `return , $array` from a function whose result is piped or `@()`-wrapped. That nests the
  array and turns every `Where-Object` into a match-all.
- The test suite runs every test declared after its base run in parallel workers (`Invoke-QueuedTests`), about 6
  at a time, each in a fresh runspace that loads `tests/TestHelpers.ps1`. Such a test sees only the variables
  passed to `Invoke-QueuedTests` (add any new one there, or it's unset under strict mode), and must use its own
  folders under `$Work`. Tests that depend on each other's folders share a `-Group` and run in order in one worker
  (the two `history` tests). A first scan of the unmodified fixtures is `Copy-BaseRun`, not a new run.
- Long hourly metric series in fixtures (the 480+ point ones) are written with `TsHours` in
  `tests/New-Fixtures.ps1` as a description (count, low, high, aggregation, end) and expanded by
  `Expand-FixtureSeries` when fixture mode loads `metrics.json`. Don't write literal points: they made the file
  ~430 KB.

**Validating changes**

Run the suite before every commit: `pwsh ./.claude/skills/waste-hunter/tests/Test-WasteHunt.ps1` (offline,
about 3-4 minutes; CI runs it too). A new waste type needs fixture cases it must flag and cases it must drop,
plus an entry in the suite's expected finding set.

```powershell
# Synthetic, no Azure calls (live CAD prices from the Retail Prices API). Must produce a populated
# report. This regenerates the committed sample, which is kept in CAD:
pwsh ./.claude/skills/waste-hunter/scripts/Invoke-WasteHunt.ps1 -FixtureDir ./.claude/skills/waste-hunter/tests/fixtures -Currency CAD -OutDir ./.claude/skills/waste-hunter/tests/sample-output
# Each query against the live login (read-only):
Get-ChildItem .claude/skills/waste-hunter/queries/*.kql | % { az graph query -q "@$($_.FullName)" --first 5 --query count -o tsv }
# Full live scan:
pwsh ./.claude/skills/waste-hunter/scripts/Invoke-WasteHunt.ps1 -AllTenants
```

### RoastBot

Paths are relative to `roastbot/`; run its commands from there. A Python agent (Claude Agent SDK + Azure MCP
Server) that finds Azure waste and roasts the owners, rudely, plus two Claude Code plugins with a `roast` skill.
It's a contest and demo project, and the first slice of a broader infrastructure-ops agent. See `README.md`.

**Safety specifics**

- Azure MCP always runs with `--read-only`. Fixes are suggested `az` commands shown in the report, for humans to
  run. There is deliberately no fix command. Python code in `roastbot/` never mutates Azure (except `demo.py`,
  shared rule 6). The Resource Graph sweep is read-only.
- The agent gets no built-in tools (`tools=[]`), `permission_mode="dontAsk"` denies anything not in
  `allowed_tools`, and it ignores Claude Code settings (`setting_sources=[]`).
- The non-Claude engine (`openai_agent.py`, `--provider openai`) can only dispatch the tools it registers: the
  Azure MCP tools (same `azure_mcp_server()`, so always `--read-only`) plus `RoastTools`. Unknown names get an
  error result. Never add a shell, file or write tool to either engine.
- The Claude Code skills (both plugins) can't be sandboxed like that, so each SKILL.md carries the rules in prose:
  never change Azure, never run a finding's `fix_command`, never print secrets, write only to `reports/roastbot/`,
  verify only through the full plugin's `--read-only` Azure MCP server or, in the directory's plugin, only the
  read-only `az` commands its step 2 lists. Keep those rules at the top of each skill.
- In production this runs under a Reader-scoped managed identity (picked up by `DefaultAzureCredential` and Azure
  MCP). Locally it uses `az login`.

**Layout**

- `roastbot/agent.py`: persona, task prompt, Agent SDK options, in-process tools
- `roastbot/style.py`: hand-curated roast patterns and examples (no runtime roast source, by design). The agent
  rotates one example per pattern; both skills' ```style block is `style.render()`, regenerate it when you edit
- `roastbot/cli.py`: `roastbot` entry point (roast / scan / report / demo; `--provider claude|openai`).
  `--out` defaults to `reports/roastbot`
- `roastbot/detectors.py`: Resource Graph detectors; register new ones in `DETECTORS`
- `roastbot/cloud.py`: Resource Graph paging. `pricing.py`: list-price estimates (cache kept in `--out`)
- `roastbot/scan.py`: sweep → `reports/roastbot/findings.json`. `report.py`: verdicts + history →
  `reports/roastbot/report.html`
- `roastbot/memes.py`: the report's meme cards (WANTED poster, "what they said / what they did", Employee of the
  Month plaque, tombstone), drawn as inline SVG (bundled, like `report.py`)
- `roastbot/demo.py`: plant/cleanup demo waste via `az` (writes to Azure; shared rule 6)
- `roastbot/guard.py`: opt-in (`roast --guard`) Jev content check on the roasts. Fails open. `typesafe-sdk` is the
  optional `guard` extra, imported lazily, so `report.py` only uses the SDK-free `apply`
- `roastbot/openai_agent.py`: the same agent on any OpenAI-compatible endpoint, with our own tool loop.
  `RoastTools` and `ROASTBOT_TOOLS` in `agent.py` are shared by both engines. `openai` is the optional `openai` extra
- Two Claude Code plugins, both named `roastbot`, with the same `roast` skill (Claude Code plays RoastBot: scan,
  verify, write `roasts.json`, report). Shared parts (persona, safety rules, steps 3-5, plugin.json, LICENSE,
  PRIVACY.md) must stay identical, and `tests/test_plugin.py` checks that, plus versions, MCP pins and
  allowed-tools:
  - `plugins/roastbot-full/`: the one in the azure-ops-skills marketplace (root `.claude-plugin/marketplace.json`).
    Runs the bundled `app/` (`uv run --locked --no-editable --isolated --project ${CLAUDE_PLUGIN_ROOT}/app roastbot
    ... scan`), verifies via its own `.mcp.json`, and pre-approves exactly those commands and MCP tools.
  - `plugins/roastbot/`: the Anthropic directory's (portal plugin path, tracking `roastbot-release`). The directory
    refuses code, local MCP servers and any `allowed-tools` beyond Read/Grep/Glob/LS from non-Verified
    organizations, so it holds only Markdown, JSON, LICENSE and the icon, its frontmatter is just `name` and
    `description`, and Claude Code asks before every command. Its skill runs the full plugin's `app/` with
    `uvx --exclude-newer <date> --from "git+https://github.com/...@<sha>#subdirectory=roastbot/plugins/roastbot-full/app"`
    (the release job writes the pin) and verifies with read-only `az` commands. Never add a non-doc file or an
    `allowed-tools` line to it.
  Each plugin `README.md` is that plugin's listing and the security scan's disclosure: when a plugin starts
  running, reading, writing or sending something new, say so there and in `PRIVACY.md` (the policy the directory
  requires, which also covers the CLI's optional data flows). Privately reported security issues come in through
  `SECURITY.md`.
- `plugins/roastbot-full/app/roastbot/` is a generated copy of the read-only modules (`BUNDLE` in
  `scripts/bump_version.py`): never edit it. Change `roastbot/` and the release job copies it over. A bundled
  module must not import `agent`, `demo` or `openai_agent` at module level (`cli.py` imports them inside their
  commands), and must not run subprocesses. When a bundled module needs a new dependency, add it to
  `plugins/roastbot-full/app/pyproject.toml` too, then run `uv lock --project plugins/roastbot-full/app`.
- Azure MCP's usage telemetry is off (`AZURE_MCP_COLLECT_TELEMETRY=false` in `azure_mcp()` and every `.mcp.json`),
  because the plugin README promises no telemetry.

**Releases**

- RoastBot moved here from azure-finops-agent, which still serves the published v0.2.13 until the directory listing
  is repointed. Its workflow is `.github/workflows/roastbot.yml` (repo root) and runs with
  `working-directory: roastbot`.
- Every push to `main` that changes `roastbot/plugins/`, `roastbot/roastbot/`, the root `.claude-plugin/`,
  `roastbot/pyproject.toml` or `roastbot/uv.lock` is a release. The `release` job bumps the patch version and syncs
  the plugin's bundle (`scripts/bump_version.py`), commits `Release RoastBot vX.Y.Z [skip ci]`, pins the
  directory's plugin to that commit in a second skip-ci commit (`bump_version.py --pin`), tags `roastbot-vX.Y.Z`,
  fast-forwards the `roastbot-release` branch, creates a GitHub release and runs the pinned `uvx` command. So
  `git pull` after pushing.
- Tags are `roastbot-v*` (not `v*`) because other skills share this repo. Protect `main`, `roastbot-release` and
  `roastbot-v*` tags with repo rulesets, as the old repo did. Actions are pinned to commit SHAs; Dependabot
  (`.github/dependabot.yml`) proposes updates.
- Don't bump the version by hand for a patch. For a minor or major release, run
  `uv run --no-project python scripts/bump_version.py minor` and push. CI sees the untagged version and releases
  it as is.
- Never write GitHub's skip-ci marker (square brackets around "skip ci") anywhere in a commit message you push,
  not even quoted: GitHub then runs no workflow for that push, so nothing is checked or released. Only the CI's own
  release commits carry it. If a release was skipped or raced, rerun it with `gh workflow run roastbot --ref main`.
- Users only receive a plugin change when its `version` changes.

**Commands**

- Use uv: `uv sync`, `uv run roastbot ...`, `uv add <pkg>`. No pip, no requirements.txt.
- `uv run roastbot scan --demo --no-open` is the quick no-LLM check that the Azure side works.
- Before finishing a change: `uv run ruff check . && uv run ruff format . && uv run pytest -q` (CI runs the same).
- Tests cover logic that needs no Azure (verdicts, redaction, leaderboards, pricing). Don't add tests that hit
  Azure, or TypeSafe: guard tests use a fake client. CI installs all extras (`uv sync --locked --all-extras`).

**Tooling notes**

- Azure MCP is pinned (`msmcp-azure==3.0.0`) in `roastbot/agent.py`, `.mcp.json` (here and at the repo root) and
  `plugins/roastbot-full/mcp/` (`pyproject.toml` plus `uv.lock`: the directory only accepts a lockfile pin, not
  `uvx pkg==X`). Bump all of them together and rerun `uv lock --project plugins/roastbot-full/mcp`;
  `tests/test_plugin.py` checks they agree.
- The full plugin's `allowed-tools` lists exact MCP tools, never the whole server. The directory's listing icon
  (`plugins/roastbot/.claude-plugin/icon.png`) is fixed the first time the plugin is saved in the portal.
- The demo subscription has zero App Service quota, and East US often lacks capacity for small VM sizes.
  `demo plant` defaults to canadacentral and falls back through `VM_SIZES`.
