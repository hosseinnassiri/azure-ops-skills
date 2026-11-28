---
name: rbac-auditor
description: Read-only audit of Azure RBAC and Entra ID app credentials across a tenant, management group, or subscriptions. Flags privileged roles at broad scope, direct user assignments, guest access, orphaned assignments, over-privileged service principals and managed identities, wildcard custom roles, expired or expiring app secrets and certificates, permanent (non-PIM) privileged access, and stale principals. Use when the user asks to "audit RBAC", "who has Owner", "who can grant access", "review role assignments", "stale access", "orphaned assignments", "guest access in Azure", "expiring secrets", "expiring certificates", "app registration credentials", or "least privilege review".
---

# Azure RBAC auditor

Produces a markdown report and a CSV of risky or stale access. **It never changes
anything.** Every remediation is advisory text for a human to carry out.

## Hard rules

1. **Read-only.** Use only `az graph query`, `az role assignment list`,
   `az role definition list`, `az ad ... list/show`, `az account show/list`,
   `az account management-group list/show`, and `az rest --method GET` against
   `https://graph.microsoft.com/`. No other HTTP method, no `--body`, no other host.
   Never create, update or delete role assignments, role definitions, app
   registrations, credentials or PIM settings, even if the user asks mid-audit.
   Explain that this skill is read-only and give the remediation as text.
2. **Never run remediation**, including when a remediation is phrased as a command.
3. **No secrets.** Never print secret values, keys, tokens, or the Graph `hint`,
   `secretText` or `key` fields. Only names, key IDs and dates.
4. **Reports stay local.** Write only to `./reports/` (gitignored). Never commit,
   upload, or paste a full report into a PR, issue, chat service or ticket.
5. **Missing permission or licence: skip and continue.** Mark the check
   `not assessed (missing permission: X)` or `not assessed (missing licence: X)`.
6. **Don't change CLI context.** Never run `az login`, `az logout` or
   `az account set`. If another tenant is needed, ask the user to run
   `az login --tenant <id>` themselves.

Inside the azure-ops-skills repo, a pre-tool hook (`.claude/hooks/readonly_guard.py`) enforces
rules 1, 3 and 4 for Claude Code and GitHub Copilot. If it blocks a command, do not try to work
around it. When this skill is installed as a plugin elsewhere, that hook isn't there: the rules
above still apply, and the audit script refuses non-read `az` calls on its own.

## Inputs

| Input | Values | Default |
|---|---|---|
| Scope | `tenant` (tenant root management group), `mg:<managementGroupId>`, `subs:<subId>,<subId>` | `tenant` |
| Checks | any of `1..9` | all |
| Thresholds | `-ExpiryDays` (credentials), `-StaleDays` (sign-in) | 30, 90 |

If the user doesn't name a scope, use `tenant` and say so. All targets must be in
the signed-in tenant (`az account show`). Subscriptions in other tenants are listed
in the report as "not covered".

## Procedure

1. **Context.** Run `az account show -o json` and tell the user which tenant and
   account the audit will run as.
2. **Run the audit** with the script in this skill's own folder (the folder holding this
   SKILL.md; it may be a plugin install, not the current repo). Run it from the user's working
   folder, because the report goes to `./reports/` there:

   ```
   pwsh -NoProfile -File "${CLAUDE_SKILL_DIR}/scripts/Invoke-RbacAudit.ps1" -Scope tenant
   ```

   If `CLAUDE_SKILL_DIR` in that line wasn't replaced with a path (other agents don't fill it
   in), use the full path of this skill's folder instead. If the working folder is a git repo,
   remind the user to gitignore `reports/`.

   Options: `-Scope mg:<id>`, `-Scope subs:<id1>,<id2>`, `-Checks 1,5,7`,
   `-ExpiryDays 30`, `-StaleDays 90`, `-ExclusionsPath <file>`.
   The script prints per-check status and the report paths.
3. **Read the generated report** (`reports/rbac-audit-<tenant>-<timestamp>.md`) and
   give the user:
   - the summary-by-risk counts,
   - which checks ran, which ran partially, and which were not assessed and why,
   - the critical and high findings (principal, role, scope, reason) in a short table,
   - the paths of the `.md` and `.csv` files.
   Do not paste the whole report into chat if it is long. Point to the file.
4. **Follow-ups.** For quick questions ("who has Owner on sub X?") you can run a
   single query directly instead of the full audit, e.g.

   ```
   az graph query -q "<contents of queries/01-privileged-scope.kql, comments removed>" --subscriptions <id>
   ```

   Then resolve object IDs with `az ad user show --id <id>` / `az ad sp show --id <id>`
   or `az rest --method GET --url https://graph.microsoft.com/v1.0/directoryObjects/<id>`.

## Checks

| # | Check | Data source | Risk rules |
|---:|---|---|---|
| 1 | Owner / Contributor / User Access Administrator / RBAC Administrator at root, MG or subscription scope | `queries/01-privileged-scope.kql` + `az role assignment list --scope /` and each MG (Resource Graph omits root and MG scopes) | critical: Owner/UAA/RBAC Admin at root or MG; high: Contributor at root/MG, or any privileged role at subscription |
| 2 | Roles assigned directly to users (not via group) | `queries/02-direct-user.kql` | medium: privileged role; low: other roles |
| 3 | Guest users / foreign groups with any role | `queries/03-guest-candidates.kql` + Graph `directoryObjects` (userType Guest or `#EXT#`) | critical: Owner/UAA/RBAC Admin; high: Contributor; medium: other |
| 4 | Orphaned assignments | `queries/04-orphan-candidates.kql` + Graph GET `directoryObjects/{id}` (404 means orphaned) | high: privileged role; low: other |
| 5 | Service principals / managed identities with Owner or UAA | `queries/05-sp-mi-privileged.kql` + Graph `servicePrincipalType` | critical: root/MG/subscription scope; high: resource group or resource |
| 6 | Custom roles with wildcard actions | `queries/06-wildcard-custom-roles.kql` | critical: `*`; high: `Microsoft.Authorization/*` or `*/...`; medium: other wildcards |
| 7 | App registration secrets/certificates expired or expiring | Graph GET `applications?$select=...,passwordCredentials,keyCredentials` (metadata only) | critical: expired; high: ≤7 days; medium: ≤30 days |
| 8 | Permanent (non-PIM) privileged assignments | `queries/08-pim-schedules.kql` probe + `subscribedSkus` licence check | high: role-granting roles; medium: Contributor. Not assessed without Entra ID P2 / visible PIM data |
| 9 | No sign-in in 90+ days | Graph `users/{id}?$select=signInActivity` (needs Entra ID P1) and beta `reports/servicePrincipalSignInActivities` | high: stale + privileged; medium: stale, or never signed in + privileged; low: never signed in |

**Assignment type:** `direct` (assigned to the principal itself), `group` (assigned to
a group, so every member inherits it), `inherited` (assigned above the audited scope,
e.g. root or a parent MG when auditing subscriptions).

## Permissions and licences

| Need | For checks | If missing |
|---|---|---|
| Reader (or any read) on the audited scope | 1-6, 8 | check marked not assessed |
| Graph `Directory.Read.All` (or `User.Read.All` + `Application.Read.All`) | 1-5 names, 3, 4 | names unresolved; 3, 4 not assessed |
| Graph `Application.Read.All` | 7 | not assessed |
| Graph `AuditLog.Read.All` + **Entra ID P1** | 9 (users) | users part not assessed |
| Graph `AuditLog.Read.All` | 9 (service principals) | SP part not assessed |
| **Entra ID P2** (PIM) | 8 | not assessed |

## Exclusions

`exclusions.yaml` in this skill's folder (examples only) and `./exclusions.local.yaml` in the
working folder (real IDs; keep it out of git) are both loaded. Each entry needs `principalId`, `reason`,
`approvedBy` and `reviewDate` (yyyy-MM-dd), and may have a `checks` list. Excluded
findings are listed separately in the report, never silently dropped. Entries past
their review date are ignored and flagged.

## Output

- `reports/rbac-audit-<tenant8>-<yyyyMMdd-HHmm>.md` contains: context, summary table
  by risk, check status table, findings grouped by check (principal, type, object ID,
  role, scope, assignment type, risk, reason, suggested remediation), and exclusions.
- `reports/rbac-audit-<tenant8>-<yyyyMMdd-HHmm>.csv` holds every finding (including
  excluded ones, flagged in the `Excluded` column).
- One assignment can appear under several checks (e.g. a guest with direct Owner
  shows up in 1, 2 and 3), because each check is a different lens.
