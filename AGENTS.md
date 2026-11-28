# AGENTS.md

All instructions for coding agents working in this repo (GitHub Copilot, Codex and others) are in
[`CLAUDE.md`](CLAUDE.md). Read it in full before doing anything. It isn't Claude-specific: its "Shared rules"
bind every agent, and its "Per-skill notes" cover each skill.

The short version, which never overrides `CLAUDE.md`:

- Azure access is read-only: `az graph query`, `az ... list/show` reads that don't return secrets, and
  `az rest --method GET` against `https://graph.microsoft.com/`. Never create, update, delete or assign anything.
- Never print secrets, keys, tokens or connection strings.
- Reports go to `./reports/<skill-name>/` (gitignored). Never commit them.
- A check that lacks a permission is skipped and reported as `not assessed (missing permission: X)`.
