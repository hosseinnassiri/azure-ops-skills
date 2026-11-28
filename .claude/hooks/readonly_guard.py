#!/usr/bin/env python3
"""Read-only guard for shell tool calls (Claude Code and GitHub Copilot).

Reads the hook payload on stdin, extracts the shell command, and denies it
when it could change Azure / Entra state, leak a token, or commit reports.

Payload shapes handled:
  Claude Code / VS Code: {"tool_name": "Bash"|"PowerShell", "tool_input": {"command": "..."}}
  Copilot (camelCase):   {"toolName": "bash"|"powershell", "toolArgs": "{\"command\": \"...\"}"} (string or object)

Deny protocol (works for both hosts): print a Copilot-style JSON decision on
stdout, the reason on stderr, and exit 2. Allow: no output, exit 0.
"""
import json
import re
import shlex
import sys

# ---------------------------------------------------------------- az allowlist
# Matched against the positional sub-command words (flags excluded), lowercase.
# Shared by every skill in this repo: rbac-auditor, waste-hunter and RoastBot all only read.
AZ_ALLOWED_EXACT = {
    ("graph", "query"),
    ("version",),
    (),  # bare `az --version` / `az -h`
}
# Any `az ... <verb>` whose last positional word is a read verb is allowed, unless a word
# in the command names something that returns secret material.
READ_VERBS = {"list", "show", "get-instance-view", "list-definitions", "list-owned-objects"}
# Checked against each positional word (so `keyvault list` is fine, `storage account keys list` is not).
SECRET_WORD = re.compile(
    r"^(list-)?keys?$|-keys?$|^secrets?$|credential|connection-string|appsettings|publishing"
    r"|^(generate-)?sas$|password|token",
    re.I,
)
# Local CLI changes that are allowed: installing the Resource Graph extension (after asking).
EXTENSION_ADD_OK = {"resource-graph"}

GRAPH_HOST = re.compile(r"^https://graph\.microsoft\.com/", re.I)

OTHER_DENY = [
    (re.compile(r"\b(New|Set|Update|Remove|Add|Grant|Revoke|Reset|Enable|Disable|Invoke)-(Az|Mg|Entra|AzureAD)\w*", re.I),
     "Az/Graph/Entra PowerShell write cmdlets are not allowed; use the read-only az commands listed in CLAUDE.md."),
    (re.compile(r"\b(curl|wget|Invoke-RestMethod|Invoke-WebRequest|irm|iwr)\b[^\n]*(graph\.microsoft\.com|management\.azure\.com|login\.microsoftonline\.com)", re.I),
     "Direct HTTP calls to Azure/Graph are not allowed; use `az rest --method GET` against Microsoft Graph."),
    (re.compile(r"\bgit\s+add\b[^\n;&|]*(\breports\b|\s-f\b|\s--force\b|\s-A\b.*reports)", re.I),
     "Reports contain identity data and must never be committed (reports/ is gitignored)."),
]

AZ_INVOCATION = re.compile(r"(?:^|[\s;&|(`'\"])az(?:\.cmd)?(?=\s|$)([^\n;&|`]*)", re.I)


def extract_command(payload):
    tool_input = payload.get("tool_input")
    if tool_input is None:
        tool_input = payload.get("toolArgs")
    if isinstance(tool_input, str):
        try:
            tool_input = json.loads(tool_input)
        except ValueError:
            return tool_input
    if isinstance(tool_input, dict):
        return tool_input.get("command") or ""
    return ""


def tokenize(text):
    try:
        return shlex.split(text, posix=True)
    except ValueError:
        return text.split()


def flag_value(tokens, *names):
    for i, tok in enumerate(tokens):
        low = tok.lower()
        for name in names:
            if low == name and i + 1 < len(tokens):
                return tokens[i + 1]
            if low.startswith(name + "="):
                return tok.split("=", 1)[1]
    return None


def check_az(args_text):
    tokens = tokenize(args_text)
    if any(t in ("-h", "--help") for t in tokens):
        return None
    positional = []
    for tok in tokens:
        if tok.startswith("-"):
            break
        positional.append(tok.lower())
    pos = tuple(positional)

    if pos == ("rest",):
        method = flag_value(tokens, "--method", "-m")
        if not method or method.strip("'\"").upper() != "GET":
            return "az rest is only allowed with an explicit `--method GET`."
        if flag_value(tokens, "--body", "-b") is not None:
            return "az rest with --body is not allowed (read-only)."
        url = flag_value(tokens, "--url", "--uri", "-u") or ""
        if not GRAPH_HOST.match(url.strip("'\"")):
            return "az rest is only allowed against https://graph.microsoft.com/ (literal URL required)."
        return None

    secret = next((w for w in pos if SECRET_WORD.search(w)), None)
    if secret:
        return f"`az {' '.join(pos)}` can return secret material ({secret}); not allowed (secrets rule)."

    if pos in AZ_ALLOWED_EXACT:
        return None

    if pos and pos[-1] in READ_VERBS:
        return None

    if pos == ("extension", "add"):
        name = (flag_value(tokens, "--name", "-n") or "").strip("'\"").lower()
        if name in EXTENSION_ADD_OK:
            return None
        return "Only `az extension add -n resource-graph` is allowed (ask the user first)."

    return f"`az {' '.join(pos)}` is not a read-only command (see CLAUDE.md 'Shared rules': list/show reads only)."


def evaluate(command):
    for pattern, reason in OTHER_DENY:
        if pattern.search(command):
            return reason
    for match in AZ_INVOCATION.finditer(command):
        reason = check_az(match.group(1))
        if reason:
            return reason
    return None


def main():
    raw = sys.stdin.read()
    try:
        payload = json.loads(raw) if raw.strip() else {}
    except ValueError:
        payload = {}
    try:
        command = extract_command(payload)
        if not command:
            return 0
        reason = evaluate(command)
    except Exception as exc:  # fail closed: Claude Code treats a crashed hook (exit 1) as "allow"
        reason = f"the guard hit an unexpected error ({type(exc).__name__}), so the command was blocked"
    if reason:
        reason = "azure-ops-skills read-only guard: " + reason
        print(json.dumps({"permissionDecision": "deny", "permissionDecisionReason": reason}))
        print(reason, file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
