# azure-ops-skills

@AGENTS.md

## Claude Code notes

- `roastbot/CLAUDE.md` loads when you work in `roastbot/`. For waste-hunter, read
  `docs/waste-hunter/DEVELOPING.md` before changing anything under `.claude/skills/waste-hunter/`.
- The read-only guard runs as a PreToolUse hook on every Bash and PowerShell call (`.claude/settings.json`).
  If it blocks something legitimate, tell the user; don't rephrase the command to slip past it.
- `.mcp.json` gives sessions here RoastBot's read-only Azure MCP server. It must stay byte-identical to
  `roastbot/.mcp.json` (RoastBot's tests check this).
- In SKILL.md files, never write `$0`, `$1` or `$ARGUMENTS`, even as prices: the skill loader substitutes them.
