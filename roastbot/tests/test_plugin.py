"""The Claude Code plugin must stay in sync with the agent it mirrors.

plugins/roastbot-full is the marketplace plugin: bundled code, a read-only Azure MCP server, pre-approved tools.
"""

import json
import os
import re
import runpy
from pathlib import Path

import pytest

from roastbot import agent, style

ROOT = Path(__file__).parent.parent
PLUGIN = ROOT / "plugins" / "roastbot-full"
SKILL = PLUGIN / "skills" / "roast" / "SKILL.md"
RUN = "uv run --locked --no-editable --isolated --project ${CLAUDE_PLUGIN_ROOT}/app roastbot"


def test_skill_persona_matches_agent():
	persona = re.search(r"```persona\n(.*?)```", SKILL.read_text(encoding="utf-8"), re.S).group(1)
	assert persona == agent.PERSONA


def test_skill_style_guide_matches_agent():
	guide = re.search(r"```style\n(.*?)```", SKILL.read_text(encoding="utf-8"), re.S).group(1)
	assert guide == style.render()  # every example; the agent rotates them


def test_plugin_mcp_server_matches_agent():
	server = agent.azure_mcp_server()
	assert json.loads((ROOT / ".mcp.json").read_text(encoding="utf-8"))["mcpServers"]["azure"] == server
	# In the azure-ops-skills monorepo Claude Code reads .mcp.json only at the repo root: keep that copy identical.
	same = lambda p: p.read_text(encoding="utf-8").replace("\r\n", "\n")  # noqa: E731  (checkouts may differ in EOLs)
	assert same(ROOT.parent / ".mcp.json") == same(ROOT / ".mcp.json")
	assert "--read-only" in server["args"]
	assert server["env"]["AZURE_MCP_COLLECT_TELEMETRY"] == "false"  # the plugin README promises no telemetry
	# The plugin starts the same azmcp command from a locked uv project, so the pin covers every dependency.
	plugin = json.loads((PLUGIN / ".mcp.json").read_text(encoding="utf-8"))["mcpServers"]["azure"]
	azmcp = server["args"][server["args"].index("azmcp") :]
	assert plugin["command"] == "uv"
	assert plugin["args"] == ["run", "--locked", "--isolated", "--project", "${CLAUDE_PLUGIN_ROOT}/mcp", *azmcp]
	assert plugin["env"] == server["env"]
	pinned = (PLUGIN / "mcp" / "pyproject.toml").read_text(encoding="utf-8")
	assert f'dependencies = ["{agent.AZMCP_VERSION}"]' in pinned
	lock = (PLUGIN / "mcp" / "uv.lock").read_text(encoding="utf-8")
	assert f'name = "msmcp-azure"\nversion = "{agent.AZMCP_VERSION.split("==")[1]}"' in lock


def test_versions_match():
	version = re.search(r'^version = "(.+)"', (ROOT / "pyproject.toml").read_text(encoding="utf-8"), re.M).group(1)
	plugin = json.loads((PLUGIN / ".claude-plugin" / "plugin.json").read_text(encoding="utf-8"))
	app = (PLUGIN / "app" / "pyproject.toml").read_text(encoding="utf-8")
	assert plugin["version"] == version
	assert f'version = "{version}"' in app


def test_skill_runs_only_the_bundled_scan_and_report():
	skill = SKILL.read_text(encoding="utf-8")
	assert "uvx" not in skill and "git+" not in skill  # the code ships inside the plugin
	allowed = re.search(r"^allowed-tools: (.*)$", skill, re.M).group(1)
	shell_rules = re.findall(r"(?:Bash|PowerShell)\(([^)]*)\)", allowed)
	assert len(shell_rules) == 4
	for rule in shell_rules:
		assert re.fullmatch(re.escape(RUN) + r" --out reports/roastbot (scan|report) \*", rule), rule
	mcp = re.findall(r"mcp__plugin_roastbot_azure\w*", allowed)
	assert "mcp__plugin_roastbot_azure" not in mcp  # exact tools, never the whole server
	named = {
		f"mcp__plugin_roastbot_azure__{t}" for t in re.findall(r"`((?:monitor|compute|advisor|pricing)_\w+)`", skill)
	}
	assert set(mcp) == named  # every tool the steps call, and nothing else
	assert re.findall(r"\b(Read|Edit|Write)\(([^)]*)\)", allowed) == [
		("Read", "./reports/roastbot/**"),
		("Edit", "./reports/roastbot/**"),
	]


def test_bundle_is_the_read_only_slice():
	bump = runpy.run_path(str(ROOT / "scripts" / "bump_version.py"))
	bundled = sorted(p.stem for p in (PLUGIN / "app" / "roastbot").glob("*.py"))
	assert bundled == sorted(bump["BUNDLE"])
	assert not {"agent", "demo", "openai_agent"} & set(bundled)  # no SDK engines, nothing that writes to Azure
	for path in (PLUGIN / "app" / "roastbot").glob("*.py"):
		assert "subprocess" not in path.read_text(encoding="utf-8"), path
	names = lambda text: set(re.findall(r'^\s+"([a-z0-9-]+)[<>=~!]', text, re.M))  # noqa: E731
	app_deps = names((PLUGIN / "app" / "pyproject.toml").read_text(encoding="utf-8"))
	assert app_deps and app_deps <= names((ROOT / "pyproject.toml").read_text(encoding="utf-8"))


@pytest.mark.skipif(not os.environ.get("ROASTBOT_RELEASE"), reason="the release job syncs the bundle, then checks it")
def test_bundle_matches_the_source():
	for path in (PLUGIN / "app" / "roastbot").glob("*.py"):
		source = (ROOT / "roastbot" / path.name).read_text(encoding="utf-8")
		assert path.read_text(encoding="utf-8") == source, path


def test_plugin_ships_the_license():
	# Installs copy only the plugin folder.
	assert (PLUGIN / "LICENSE").read_bytes() == (ROOT / "LICENSE").read_bytes()
	plugin = json.loads((PLUGIN / ".claude-plugin" / "plugin.json").read_text(encoding="utf-8"))
	assert plugin["license"] == "Apache-2.0"
	assert 'license = "Apache-2.0"' in (ROOT / "pyproject.toml").read_text(encoding="utf-8")


def test_plugin_readme_images_ship_with_the_plugin():
	# Installs see only the plugin folder, so README images live inside it: copies of docs/.
	readme = (PLUGIN / "README.md").read_text(encoding="utf-8")
	images = re.findall(r"!\[[^\]]*\]\(([^)]+)\)", readme)
	assert images
	for image in images:
		assert not image.startswith(("http", "/", "..")), image
		assert (PLUGIN / image).read_bytes() == (ROOT / image).read_bytes(), image


def test_plugin_ships_a_privacy_policy():
	# One policy covers the plugin and the CLI, including the CLI's optional data flows.
	policy = (PLUGIN / "PRIVACY.md").read_text(encoding="utf-8")
	for must in (
		"prices.azure.com",
		"Google Fonts",
		"AZURE_MCP_COLLECT_TELEMETRY=false",
		"reports/roastbot",
		"github.com",
	):
		assert must in policy, must
	assert "PRIVACY.md" in (PLUGIN / "README.md").read_text(encoding="utf-8")
