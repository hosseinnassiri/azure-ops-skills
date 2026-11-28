# Copilot instructions for azure-ops-skills

Read `AGENTS.md` at the repo root before doing anything: it holds the hard rules for every agent and points
to each skill's development guide. The rules that matter most:

1. **All Azure access is read-only.** Only `az graph query`, `az ... list/show` reads that don't return
   secrets, and `az rest --method GET` against `https://graph.microsoft.com/`. Never create, update,
   delete, deallocate, tag or assign anything.
2. **Don't change CLI context.** No `az login`, `az logout`, `az account set`: ask the user to run them.
3. **Remediation in reports is text for a human.** Never execute it.
4. **Never print secrets, keys, tokens or connection strings**, or the Graph `hint` / `secretText` / `key` fields.
5. **Reports stay local** (`reports/`, `roastbot-out/`, `out/` are gitignored). Never commit them.
6. **Missing permission or licence:** mark the check `not assessed (...)` and continue.
7. **Don't loosen the guard rails.** `.github/hooks/readonly-guard.json` runs `.claude/hooks/readonly_guard.py`
   before every shell command. If it blocks something legitimate, tell the user.
