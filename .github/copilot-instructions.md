# Copilot instructions for azure-ops-skills

Read `CLAUDE.md` at the repo root before doing anything. Despite the name, it's the single instruction file for
every agent: "Shared rules" bind all skills and agents, "Per-skill notes" cover each skill. The rules that matter
most:

1. **Read-only Azure access.** Only `az graph query`, `az ... list/show` reads that don't return secrets, and
   `az rest --method GET` against `https://graph.microsoft.com/`. Never create, update, delete, deallocate, tag or
   assign anything. Remediation in reports is text for a human; never execute it.
2. **No secrets printed**: no keys, tokens or connection strings, and no Graph `hint` / `secretText` / `key` fields.
3. **Reports go to `./reports/<skill-name>/`** (gitignored). Never commit them.
4. **Skip and report checks that lack permissions**: mark them `not assessed (missing permission: X)` and continue.
5. **Don't change CLI context.** No `az login`, `az logout`, `az account set`: ask the user to run them.
6. **Don't loosen the guard rails.** `.github/hooks/readonly-guard.json` runs `.claude/hooks/readonly_guard.py`
   before every shell command. If it blocks something legitimate, tell the user.
