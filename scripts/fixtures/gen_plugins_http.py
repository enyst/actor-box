"""Record the Python server's /api/plugins routes, for actor-box tests.

`plugins_router.py`: the locally available plugins (`POST /api/plugins`:
user, project and enabled installed plugins, in both plugin formats), the
installed plugins (install from local paths and local git repositories,
list, get, enable and disable, uninstall, refresh), and the marketplace
with the public extensions off.

Each scenario starts an in-process server (`create_app`, FastAPI's
TestClient) on a fresh temporary directory, `{root}`, with HOME at
`{root}/home` and OH_PERSISTENCE_DIR at `{root}/persist`. The SDK fixes some
of those directories when it is imported, so the recorder points them at
the scenario's root, as a server started there would have them.

A scenario's `files` are written first, then its `symlinks` (link to
target, both under `{root}`), and each of its `repos` becomes a
git repository (branch `main`, one commit of everything in it). Steps run
in order: a request (status and JSON body recorded), `write` (files),
`rm` (a path), `commit` (a repository's changes) or `on_branch` (files
committed on another branch of `repo`, main checked out again). Answers are normalized
the same way on both sides: `{root}` for the root, `<ts>` for an
`installed_at`, `<sha>` for a 40-digit commit id, and an organization
`installed_after` is the installed plugins folder at the end: each file's
path and text, the same way normalized (a copied `.git` folder only by
its path, text null). `plugin_data_after` names the `PLUGIN_DATA` folders
made, each as `<name>-<hash>` of its plugin's resolved root: the hash is
the root's (which holds `{root}`), so only the name is kept, and
`cache_path_samples` pins the naming itself on fixed paths.

Run with the agent-server's venv:
  cd /tmp
  OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_plugins_http.py > $ACTOR_BOX/test/fixtures/plugins_http.json
"""

import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from importlib.metadata import version
from pathlib import Path

os.environ["OH_PUBLIC_SKILLS_ENABLED"] = "false"
os.environ["OH_PUBLIC_CATALOG_ENABLED"] = "false"

from fastapi.testclient import TestClient  # noqa: E402

import openhands.sdk.extensions.installation.manager as manager_module  # noqa: E402
import openhands.sdk.plugin.discovery as discovery_module  # noqa: E402
import openhands.sdk.plugin.format.agent_plugins_mcp as mcp_module  # noqa: E402
import openhands.sdk.plugin.installed as installed_module  # noqa: E402
import openhands.sdk.skills.skill as skill_module  # noqa: E402
from openhands.sdk.extensions.fetch import get_cache_path  # noqa: E402
from openhands.agent_server.api import create_app  # noqa: E402
from openhands.agent_server.config import Config  # noqa: E402

SESSION_KEY = "qa-plugins-session-key"
JSON_CT = {"Content-Type": "application/json"}
SHA_RE = re.compile(r"(?<![0-9a-f])[0-9a-f]{40}(?![0-9a-f])")
HASH_RE = re.compile(r"-[0-9a-f]{16}$")
GIT_ENV = {
    "GIT_AUTHOR_NAME": "qa",
    "GIT_AUTHOR_EMAIL": "qa@example.invalid",
    "GIT_COMMITTER_NAME": "qa",
    "GIT_COMMITTER_EMAIL": "qa@example.invalid",
    "GIT_AUTHOR_DATE": "2020-01-01T00:00:00Z",
    "GIT_COMMITTER_DATE": "2020-01-01T00:00:00Z",
    "GIT_CONFIG_GLOBAL": "/dev/null",
    "GIT_CONFIG_NOSYSTEM": "1",
}


def normalize(value, root, key=None):
    if isinstance(value, dict):
        return {k: normalize(v, root, k) for k, v in value.items()}
    if isinstance(value, list):
        return [normalize(v, root) for v in value]
    if isinstance(value, str):
        if key == "installed_at":
            return "<ts>"
        return SHA_RE.sub("<sha>", value.replace(str(root), "{root}"))
    return value


def write(root, files):
    for name, text in files.items():
        path = root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text.replace("{root}", str(root)))


def git(repo, *args):
    subprocess.run(["git", *args], cwd=repo, check=True, capture_output=True, env={**os.environ, **GIT_ENV})


def commit(repo):
    git(repo, "add", "-A")
    git(repo, "commit", "-q", "-m", "qa", "--allow-empty")


def on_branch(root, step):
    """Commit `files` on branch `on_branch` of `repo` (created from main if
    new), then check main out again."""
    repo = root / step["repo"]
    exists = subprocess.run(["git", "rev-parse", "--verify", "-q", "refs/heads/" + step["on_branch"]], cwd=repo, capture_output=True).returncode == 0
    git(repo, "checkout", "-q", *([] if exists else ["-b"]), step["on_branch"])
    write(root, step["files"])
    commit(repo)
    git(repo, "checkout", "-q", "main")


def run(scenario):
    root = Path(tempfile.mkdtemp(prefix="qa-plugins-")).resolve()
    persist = root / "persist"
    os.environ["HOME"] = str(root / "home")
    os.environ["OH_PERSISTENCE_DIR"] = str(persist)
    os.environ["OPENHANDS_AGENT_SERVER_CONFIG_PATH"] = str(root / "config.json")
    skill_module.USER_SKILLS_DIRS = [root / "home" / ".agents" / "skills", persist / "skills", persist / "microagents"]
    discovery_module.USER_PLUGINS_DIRS = [root / "home" / ".agents" / "plugins", persist / "plugins"]
    installed_module.DEFAULT_INSTALLED_PLUGINS_DIR = persist / "plugins" / "installed"
    mcp_module.DEFAULT_PLUGIN_DATA_DIR = persist / "plugin-data"
    manager_module.DEFAULT_CACHE_DIR = persist / "cache" / "extensions"
    write(root, scenario.get("files", {}))
    for link, target in scenario.get("symlinks", {}).items():
        (root / link).parent.mkdir(parents=True, exist_ok=True)
        (root / link).symlink_to(root / target)
    for repo in scenario.get("repos", []):
        (root / repo).mkdir(parents=True, exist_ok=True)
        git(root / repo, "init", "-q", "-b", "main")
        commit(root / repo)

    def sub(text):
        return text.replace("{root}", str(root))

    steps = []
    with TestClient(create_app(Config(session_api_keys=[SESSION_KEY])), raise_server_exceptions=False) as client:
        for step in scenario["steps"]:
            out = dict(step)
            if "write" in step:
                write(root, step["write"])
            elif "rm" in step:
                shutil.rmtree(root / step["rm"])
            elif "commit" in step:
                commit(root / step["commit"])
            elif "on_branch" in step:
                on_branch(root, step)
            else:
                body = sub(step["body"]).encode() if "body" in step else None
                response = client.request(
                    step["method"],
                    sub(step["path"]),
                    headers={"X-Session-API-Key": SESSION_KEY, **step.get("headers", {})},
                    content=body,
                )
                out["status"] = response.status_code
                data = response.json()
                if response.status_code == 500:
                    data = {k: v for k, v in data.items() if k != "error_id"}
                out["response"] = normalize(data, root)
            steps.append(out)

    installed = []
    base = persist / "plugins" / "installed"
    if base.exists():
        # A repository root is copied with its .git; only its presence is kept.
        for path in sorted(p for p in base.rglob("*") if p.is_file() and ".git" not in p.relative_to(base).parts):
            text = path.read_text()
            if path.name == ".installed.json":
                text = json.dumps(normalize(json.loads(text), root), indent=2)
            else:
                text = normalize(text, root)
            installed.append({"path": str(path.relative_to(base)), "text": text})
        for path in sorted(base.glob("*/.git")):
            installed.append({"path": str(path.relative_to(base)), "text": None})

    data_dir = persist / "plugin-data"
    plugin_data = sorted(HASH_RE.sub("-<hash>", p.name) for p in data_dir.iterdir()) if data_dir.exists() else []

    shutil.rmtree(root)
    return {
        "name": scenario["name"],
        "files": scenario.get("files", {}),
        "symlinks": scenario.get("symlinks", {}),
        "repos": scenario.get("repos", []),
        "steps": steps,
        "installed_after": installed,
        "plugin_data_after": plugin_data,
    }


def req(name, method, path, body=None, **extra):
    out = {"name": name, "method": method, "path": path, **extra}
    if body is not None:
        out["body"] = body if isinstance(body, str) else json.dumps(body)
        out["headers"] = JSON_CT
    return out


def skill_md(name, description, body="Use it well.\n", extra=""):
    return f"---\nname: {name}\ndescription: {description}\n{extra}---\n{body}"


def manifest(**fields):
    return json.dumps(fields)


AGENT_SCHEMA = "https://agent-plugins.org/schemas/1.0.0/plugin.schema.json"
MCP_SCHEMA = "https://agent-plugins.org/schemas/1.0.0/mcp.schema.json"
P = "/api/plugins"
I = P + "/installed"

CMD_RUN = "---\ndescription: Run the thing.\nargument-hint: [target]\n---\nRun $ARGUMENTS.\n"
PLAIN = "Just a body, no frontmatter.\n"

SCENARIOS = [
    {
        "name": "available plugins",
        "files": {
            "home/.agents/plugins/alpha/.claude-plugin/plugin.json": manifest(
                name="alpha", version="0.2.0", description="Alpha.", author="Ann <ann@example.invalid>", entry_command="run"),
            "home/.agents/plugins/alpha/skills/one/SKILL.md": skill_md("one", "The first skill."),
            "home/.agents/plugins/alpha/skills/one/scripts/go.sh": "echo go\n",
            "home/.agents/plugins/alpha/skills/notes.md": "---\ntriggers:\n- notes\n---\nTake notes.\n",
            "home/.agents/plugins/alpha/skills/always.md": "Always on.\n",
            "home/.agents/plugins/alpha/skills/README.md": "Not a skill.\n",
            "home/.agents/plugins/alpha/skills/nested/deep.md": "Too deep.\n",
            "home/.agents/plugins/alpha/skills/loose/SKILL.md": "---\nname: Loose_Name\n---\nNo description, odd name.\n",
            "home/.agents/plugins/alpha/skills/broken/SKILL.md": "---\nname: [unclosed\n---\nBad YAML.\n",
            "home/.agents/plugins/alpha/commands/run.md": CMD_RUN,
            "home/.agents/plugins/alpha/commands/plain.md": PLAIN,
            "home/.agents/plugins/alpha/commands/null.md": "---\ndescription:\n---\nNull description.\n",
            "home/.agents/plugins/alpha/commands/number.md": "---\ndescription: 42\n---\nA number.\n",
            "home/.agents/plugins/alpha/commands/README.md": "Skipped.\n",
            "home/.agents/plugins/alpha/commands/Readme.md": "---\ndescription: Kept, the name differs.\n---\nx\n",
            "home/.agents/plugins/alpha/commands/shout.MD": "---\ndescription: Upper-case suffix.\n---\nx\n",
            "home/.agents/plugins/alpha/commands/notes.txt": "Not a command.\n",
            "home/.agents/plugins/alpha/.git/HEAD": "ref: refs/heads/main\n",
            "home/.agents/plugins/alpha/hooks/hooks.json": "{}",
            "home/.agents/plugins/alpha/.mcp.json": json.dumps({"mcpServers": {"x": {"command": "x"}}}),
            "outside/secret.md": "Outside the plugin.\n",
            "outside/dir/file.txt": "Outside.\n",
            "home/.agents/plugins/bare/SKILL.md": skill_md("bare-skill", "A single-skill plugin."),
            "home/.agents/plugins/bare/README.md": "Bare.\n",
            "home/.agents/plugins/zz-file": "A file, not a plugin folder.\n",
            "persist/plugins/alpha/.plugin/plugin.json": manifest(name="alpha", description="A second alpha, skipped."),
            "persist/plugins/both/.plugin/plugin.json": manifest(name="both", description="From .plugin."),
            "persist/plugins/both/.claude-plugin/plugin.json": manifest(name="both-claude", description="Not read."),
            "persist/plugins/broken/.plugin/plugin.json": "{not json",
            "persist/plugins/noname/.plugin/plugin.json": manifest(version="1"),
            "persist/plugins/badtype/.plugin/plugin.json": manifest(name=3),
            "persist/plugins/nullversion/.plugin/plugin.json": json.dumps({"name": "nullversion", "version": None}),
            "persist/plugins/listed/.plugin/plugin.json": "[1, 2]",
            "persist/plugins/authored/.plugin/plugin.json": json.dumps({"name": "authored", "author": {"name": "A", "email": None, "extra": 1}}),
            "persist/plugins/badauthor/.plugin/plugin.json": json.dumps({"name": "badauthor", "author": 5}),
            "persist/plugins/bom/.plugin/plugin.json": "\ufeff" + manifest(name="bom"),
            "persist/plugins/agentp/plugin.json": json.dumps({
                "$schema": AGENT_SCHEMA, "name": "agentp", "version": "2.1.0", "description": "Portable.",
                "keywords": ["a", "b"], "homepage": "https://example.invalid", "unknown": 1,
                "extensions": {"dev.openhands": {"entry_command": "go"}, "other.ns": {"x": 1}}}),
            "persist/plugins/agentp/dev.openhands/commands/go.md": "---\ndescription: Go.\n---\nGo!\n",
            "persist/plugins/agentp/commands/ignored.md": "---\ndescription: Not in this format.\n---\nx\n",
            "persist/plugins/agentp/skills/s1/SKILL.md": skill_md("s1", "Portable skill."),
            "persist/plugins/agentp/mcp.json": json.dumps({"$schema": MCP_SCHEMA, "mcpServers": {
                "local": {"type": "stdio", "command": "node", "args": ["${PLUGIN_ROOT}/x.js"], "cwd": "${PLUGIN_DATA}"},
                "remote": {"type": "streamable-http", "url": "https://example.invalid/mcp"},
                "bad": {"type": "stdio", "command": "../escape"}}}),
            "persist/plugins/agentbom/plugin.json": "\ufeff" + json.dumps({"$schema": AGENT_SCHEMA, "name": "agentbom", "extensions": [1]}),
            "persist/plugins/agentbom/mcp.json": json.dumps({"$schema": MCP_SCHEMA, "mcpServers": {
                "remote": {"type": "streamable-http", "url": "https://example.invalid/mcp"}}}),
            "persist/plugins/agentbad/plugin.json": json.dumps({"$schema": AGENT_SCHEMA, "name": "bad--name"}),
            "persist/plugins/agentlong/plugin.json": json.dumps({"$schema": AGENT_SCHEMA, "name": "a" * 65}),
            "persist/plugins/agentkw/plugin.json": json.dumps({"$schema": AGENT_SCHEMA, "name": "agentkw", "keywords": [1]}),
            "persist/plugins/agentext/plugin.json": json.dumps({"$schema": AGENT_SCHEMA, "name": "agentext", "extensions": {"dev.openhands": {"entry_command": 5}}}),
            "persist/plugins/agentnoschema/plugin.json": manifest(name="not-used"),
            "persist/plugins/agentwrong/plugin.json": json.dumps({"$schema": "https://example.invalid/schema.json", "name": "agentwrong"}),
            "persist/plugins/agentjunk/plugin.json": "not json",
            "persist/plugins/agentarray/plugin.json": "[]",
            "persist/plugins/agentmcpbad/plugin.json": json.dumps({"$schema": AGENT_SCHEMA, "name": "agentmcpbad"}),
            "persist/plugins/agentmcpbad/mcp.json": json.dumps({"$schema": MCP_SCHEMA, "mcpServers": {"x": {"type": "stdio", "command": "node"}}, "extra": 1}),
            "persist/plugins/agentcwd/plugin.json": json.dumps({"$schema": AGENT_SCHEMA, "name": "agentcwd"}),
            "persist/plugins/agentcwd/mcp.json": json.dumps({"$schema": MCP_SCHEMA, "mcpServers": {
                "escapes": {"type": "stdio", "command": "node", "cwd": "./${PLUGIN_DATA}"},
                "env": {"type": "stdio", "command": "node", "env": {"PLUGIN_ROOT": "x"}},
                "dotted": {"type": "stdio", "command": "./bin/../../x"}}}),
            "persist/plugins/agentcmd/plugin.json": json.dumps({"$schema": AGENT_SCHEMA, "name": "agentcmd"}),
            "persist/plugins/agentcmd/bin/server": "#!/bin/sh\n",
            "persist/plugins/agentcmd/mcp.json": json.dumps({"$schema": MCP_SCHEMA, "mcpServers": {
                "packaged": {"type": "stdio", "command": "./bin/server", "cwd": "./bin", "env": {"A": "${PLUGIN_DATA}/a"}}}}),
            "work/.agents/plugins/proj/.claude-plugin/plugin.json": manifest(name="alpha", description="Project alpha."),
            "work/.openhands/plugins/proj2/.claude-plugin/plugin.json": manifest(name="proj2"),
            "work/.openhands/plugins/proj2/commands/hello.md": "---\ndescription: Hello.\n---\nHi.\n",
            "repo/.agents/plugins/rootplug/.plugin/plugin.json": manifest(name="rootplug", description="At the git root."),
            "repo/sub/.openhands/plugins/subplug/.plugin/plugin.json": manifest(name="subplug"),
            "repo/sub/.openhands/plugins/dup/.plugin/plugin.json": manifest(name="rootplug", description="The working folder wins."),
        },
        "symlinks": {
            "home/.agents/plugins/alpha/linked": "outside/dir",
            "home/.agents/plugins/alpha/skills/escape.md": "outside/secret.md",
            "home/.agents/plugins/alpha/link-file.txt": "outside/secret.md",
            "persist/plugins/escaper/.plugin": "outside/dir",
        },
        "repos": ["repo"],
        "steps": [
            req("user plugins", "POST", P, {}),
            req("with a project", "POST", P, {"project_dir": "{root}/work"}),
            req("a project inside a git repository", "POST", P, {"load_user": False, "project_dir": "{root}/repo/sub"}),
            req("project only, no folder", "POST", P, {"load_user": False}),
            req("nothing", "POST", P, {"load_user": False, "load_project": False, "project_dir": "{root}/work"}),
            req("an empty project_dir", "POST", P, {"load_user": False, "project_dir": ""}),
            req("a missing project", "POST", P, {"load_user": False, "project_dir": "{root}/missing"}),
            req("wrong types", "POST", P, {"load_user": "maybe", "project_dir": 3}),
            req("not an object", "POST", P, "[1]"),
            req("no body", "POST", P),
        ],
    },
    {
        "name": "installed plugins from local folders",
        "files": {
            "src/alpha/.plugin/plugin.json": manifest(name="alpha", version="1.0.0", description="First version."),
            "src/alpha/skills/a1/SKILL.md": skill_md("a1", "Alpha's skill."),
            "src/alpha/commands/hi.md": "---\ndescription: Say hi.\n---\nHi.\n",
            "src/beta/.claude-plugin/plugin.json": manifest(name="beta", version="2.0.0"),
            "src/gamma-pack/plugins/gamma/.plugin/plugin.json": manifest(name="gamma", description="In a pack."),
            "src/Bad_Dir/README.md": "No manifest: named after its folder.\n",
            "src/badname/.plugin/plugin.json": manifest(name="Bad Name"),
            "src/broken/.plugin/plugin.json": "{",
            "src/misnamed/.plugin/plugin.json": manifest(name="other-name"),
            "src/portable/plugin.json": json.dumps({"$schema": AGENT_SCHEMA, "name": "portable", "version": "3.0.0"}),
            "src/portable/mcp.json": json.dumps({"$schema": MCP_SCHEMA, "mcpServers": {"s": {"type": "stdio", "command": "node"}}}),
            "src/nomanifest/skills/x/SKILL.md": skill_md("x", "A skill."),
            "persist/plugins/beta/.plugin/plugin.json": manifest(name="beta", description="The user folder's beta wins."),
        },
        "steps": [
            req("list before anything", "GET", I),
            req("install alpha", "POST", P + "/install", {"source": "{root}/src/alpha"}),
            req("install alpha again", "POST", P + "/install", {"source": "{root}/src/alpha"}),
            req("install beta with a ref", "POST", P + "/install", {"source": "{root}/src/beta", "ref": "v1"}),
            req("install from a subfolder", "POST", P + "/install", {"source": "{root}/src/gamma-pack", "repo_path": "plugins/gamma"}),
            req("install a subfolder that escapes", "POST", P + "/install", {"source": "{root}/src/gamma-pack", "repo_path": "../alpha"}),
            req("install a missing folder", "POST", P + "/install", {"source": "{root}/src/none"}),
            req("install a folder named unlike kebab-case", "POST", P + "/install", {"source": "{root}/src/Bad_Dir"}),
            req("install a manifest with a bad name", "POST", P + "/install", {"source": "{root}/src/badname"}),
            req("install a broken manifest", "POST", P + "/install", {"source": "{root}/src/broken"}),
            req("install a portable plugin", "POST", P + "/install", {"source": "{root}/src/portable"}),
            req("install a folder without a manifest", "POST", P + "/install", {"source": "{root}/src/nomanifest"}),
            req("install an unparseable source", "POST", P + "/install", {"source": "nothing"}),
            req("install without a source", "POST", P + "/install", {"force": "yes"}),
            req("install an empty source", "POST", P + "/install", {"source": ""}),
            req("list", "GET", I),
            req("get alpha", "GET", I + "/alpha"),
            req("get an unknown plugin", "GET", I + "/zeta"),
            req("get a bad name", "GET", I + "/Bad_Name"),
            req("disable alpha", "PATCH", I + "/alpha", {"enabled": False}),
            req("disable alpha again", "PATCH", I + "/alpha", {"enabled": False}),
            req("disable an unknown plugin", "PATCH", I + "/zeta", {"enabled": False}),
            req("a bad name and a bad body", "PATCH", I + "/Bad_Name", {"enabled": "perhaps"}),
            req("no body", "PATCH", I + "/alpha"),
            req("available plugins skip disabled installs", "POST", P, {"load_project": False}),
            {"name": "change alpha's source", "write": {"src/alpha/.plugin/plugin.json": manifest(name="alpha", version="1.1.0", description="Second version.")}},
            req("force install alpha", "POST", P + "/install", {"source": "{root}/src/alpha", "force": True}),
            req("alpha stays disabled", "GET", I + "/alpha"),
            {"name": "change alpha's source again", "write": {"src/alpha/.plugin/plugin.json": manifest(name="alpha", version="1.2.0", description="Third version.")}},
            req("refresh alpha", "POST", I + "/alpha/refresh"),
            req("refresh an unknown plugin", "POST", I + "/zeta/refresh"),
            req("refresh a bad name", "POST", I + "/Bad_Name/refresh"),
            {"name": "break beta's source", "write": {"src/beta/.claude-plugin/plugin.json": "{\"name\": 1}"}},
            req("refresh beta with a broken source", "POST", I + "/beta/refresh"),
            {"name": "remove gamma's source", "rm": "src/gamma-pack/plugins/gamma"},
            req("refresh gamma with its source gone", "POST", I + "/gamma/refresh"),
            {"name": "break the installed beta", "write": {"persist/plugins/installed/beta/.claude-plugin/plugin.json": "{"}},
            req("get beta when it does not load", "GET", I + "/beta"),
            {"name": "copy a plugin in by hand", "write": {"persist/plugins/installed/hand/.plugin/plugin.json": manifest(name="hand", description="Copied by hand.")}},
            {"name": "copy a misnamed plugin in by hand", "write": {"persist/plugins/installed/wrong/.plugin/plugin.json": manifest(name="right")}},
            {"name": "copy a manifestless folder in by hand", "write": {"persist/plugins/installed/inferred/README.md": "Named after its folder.\n"}},
            {"name": "remove gamma's folder", "rm": "persist/plugins/installed/gamma"},
            req("get gamma with its folder gone", "GET", I + "/gamma"),
            req("list reconciles", "GET", I),
            req("enable alpha", "PATCH", I + "/alpha", {"enabled": True}),
            req("available plugins with the installs", "POST", P, {"load_project": False}),
            req("uninstall alpha", "DELETE", I + "/alpha"),
            req("uninstall alpha again", "DELETE", I + "/alpha"),
            req("uninstall a bad name", "DELETE", I + "/Bad_Name"),
        ],
    },
    {
        "name": "installed plugins from git repositories",
        "files": {
            "repos/pack/plugins/delta/.plugin/plugin.json": manifest(name="delta", description="From git."),
            "repos/pack/plugins/delta/commands/d.md": "---\ndescription: D.\n---\nd\n",
            "repos/pack/plugins/epsilon/.plugin/plugin.json": manifest(name="epsilon"),
            "repos/root-plugin/skills/r/SKILL.md": skill_md("r", "The repository is the plugin."),
            "repos/root-plugin/nested/.git/config": "a nested .git folder\n",
        },
        "repos": ["repos/pack", "repos/root-plugin"],
        "steps": [
            req("install a subfolder of a repository", "POST", P + "/install",
                {"source": "file://{root}/repos/pack", "repo_path": "plugins/delta"}),
            req("install its sibling from the cached clone", "POST", P + "/install",
                {"source": "file://{root}/repos/pack", "repo_path": "plugins/epsilon"}),
            {"name": "change delta upstream", "write": {"repos/pack/plugins/delta/.plugin/plugin.json": manifest(name="delta", version="1.1.0", description="From git, updated.")}},
            {"name": "commit it", "commit": "repos/pack"},
            req("refresh delta", "POST", I + "/delta/refresh"),
            req("install a repository root without a manifest", "POST", P + "/install", {"source": "file://{root}/repos/root-plugin"}),
            req("refresh the repository root", "POST", I + "/root-plugin/refresh"),
            req("install at a missing branch", "POST", P + "/install",
                {"source": "file://{root}/repos/pack", "ref": "nope", "repo_path": "plugins/delta", "force": True}),
            req("install from a missing repository", "POST", P + "/install", {"source": "file://{root}/repos/none"}),
            req("list", "GET", I),
        ],
    },
    {
        "name": "the marketplace with public extensions off",
        "steps": [
            req("the marketplace", "GET", P + "/marketplace"),
            req("list with no installed folder", "GET", I),
            req("enable with no installed folder", "PATCH", I + "/alpha", {"enabled": True}),
            req("uninstall with no installed folder", "DELETE", I + "/alpha"),
            req("available plugins with no folders", "POST", P, {}),
        ],
    },
]

only = os.environ.get("QA_ONLY")
result = {
    "generated_from": {"openhands-agent-server": version("openhands-agent-server"), "pydantic": version("pydantic")},
    "session_key": SESSION_KEY,
    "git_env": GIT_ENV,
    "cache_path_samples": [
        {"source": s, "path": str(get_cache_path(s, Path("/data")))}
        for s in ["/tmp/x/plugins/alpha", "/a b/Weird_Name.v2", "/", "/srv/" + "n" * 40]
    ],
    "scenarios": [run(s) for s in SCENARIOS if not only or s["name"] == only],
}
json.dump(result, sys.stdout, indent=1, ensure_ascii=False)
sys.stdout.write("\n")
