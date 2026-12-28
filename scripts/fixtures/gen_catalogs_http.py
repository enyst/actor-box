"""Record the Python server's two public marketplace catalogs, for actor-box tests.

`GET /api/skills/marketplace` and `GET /api/plugins/marketplace` with the
public catalog on, read from a local git repository standing in for the
public extensions repository (`PUBLIC_SKILLS_REPO` patched to
`file://{root}/extensions`, as actor-box's `:public_skills_repo`): the
manifest or the fallback `marketplaces/default.json`, the 300 s caches and
`POST /api/skills/sync` clearing them, `installed` flags after installs,
an unreachable repository and a source the catalogs cannot resolve.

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
  OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_catalogs_http.py > $ACTOR_BOX/test/fixtures/catalogs_http.json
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
os.environ["OH_PUBLIC_CATALOG_ENABLED"] = "true"

from fastapi.testclient import TestClient  # noqa: E402

import openhands.sdk.extensions.installation.manager as manager_module  # noqa: E402
import openhands.sdk.plugin.discovery as discovery_module  # noqa: E402
import openhands.sdk.plugin.format.agent_plugins_mcp as mcp_module  # noqa: E402
import openhands.sdk.plugin.installed as installed_module  # noqa: E402
import openhands.sdk.skills.skill as skill_module  # noqa: E402
import openhands.agent_server.plugins_service as plugins_service  # noqa: E402
import openhands.agent_server.skills_service as skills_service  # noqa: E402
import openhands.sdk.skills.installed as skills_installed_module  # noqa: E402
from openhands.sdk.extensions.fetch import get_cache_path  # noqa: E402
from openhands.agent_server.api import create_app  # noqa: E402
from openhands.agent_server.config import Config  # noqa: E402

SESSION_KEY = "qa-catalogs-session-key"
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
    root = Path(tempfile.mkdtemp(prefix="qa-catalogs-")).resolve()
    persist = root / "persist"
    os.environ["HOME"] = str(root / "home")
    os.environ["OH_PERSISTENCE_DIR"] = str(persist)
    os.environ["OPENHANDS_AGENT_SERVER_CONFIG_PATH"] = str(root / "config.json")
    skill_module.USER_SKILLS_DIRS = [root / "home" / ".agents" / "skills", persist / "skills", persist / "microagents"]
    discovery_module.USER_PLUGINS_DIRS = [root / "home" / ".agents" / "plugins", persist / "plugins"]
    installed_module.DEFAULT_INSTALLED_PLUGINS_DIR = persist / "plugins" / "installed"
    mcp_module.DEFAULT_PLUGIN_DATA_DIR = persist / "plugin-data"
    manager_module.DEFAULT_CACHE_DIR = persist / "cache" / "extensions"
    skills_installed_module.DEFAULT_INSTALLED_SKILLS_DIR = persist / "skills" / "installed"
    skills_service.PUBLIC_SKILLS_REPO = plugins_service.PUBLIC_SKILLS_REPO = f"file://{root}/extensions"
    skills_service._invalidate_catalog_cache()
    plugins_service.invalidate_plugin_catalog_cache()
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


def market(**fields):
    return json.dumps({"name": "ext", "owner": {"name": "OpenHands"}, **fields})


M = ".plugin/marketplace.json"
X = "extensions/"
SM = "/api/skills/marketplace"
PM = "/api/plugins/marketplace"
PLUGINS = [
    {"name": "city-weather", "source": "./plugins/city-weather", "description": "Weather."},
    {"name": "remote", "source": {"source": "github", "repo": "acme/remote", "ref": "v1", "path": "plugins/remote"}, "description": "Remote."},
    {"name": "remote-url", "source": {"source": "url", "url": "https://example.invalid/x.git"}},
    {"name": "not-a-plugin-dir", "source": "./skills/thing"},
    {"name": "absolute", "source": "/abs/plugins/x"},
    {"name": "broken-plugin", "source": "./plugins/broken"},
    {"name": "missing-plugin", "source": "./plugins/missing"},
    {"name": "dup", "source": "./plugins/dup", "description": "Plugin dup.", "strict": "yes", "keywords": ["k"]},
]
SKILLS = [
    {"name": "github", "source": "./skills/github", "description": "GitHub."},
    {"name": "dup", "source": "./skills/dup", "description": "Skill dup."},
    {"name": "authored", "source": "./skills/a", "author": "Ann <ann@example.invalid>", "extra": 1},
]
PLUGIN_FILES = {
    X + "plugins/city-weather/.plugin/plugin.json": manifest(name="city-weather", version="1.2.0", description="Weather now."),
    X + "plugins/city-weather/commands/now.md": "---\ndescription: The weather now.\n---\nCheck.\n",
    X + "plugins/city-weather/skills/forecast/SKILL.md": skill_md("forecast", "A forecast."),
    X + "plugins/broken/.plugin/plugin.json": "{",
    X + "plugins/dup/.plugin/plugin.json": manifest(name="dup"),
    X + "skills/github/SKILL.md": skill_md("github", "GitHub."),
}

SCENARIOS = [
    {
        "name": "catalogs from the manifest",
        "files": {X + M: market(plugins=PLUGINS, skills=SKILLS), **PLUGIN_FILES},
        "repos": ["extensions"],
        "steps": [
            req("the skills catalog", "GET", SM),
            req("the plugins catalog", "GET", PM),
            req("install a catalog plugin", "POST", P + "/install", {"source": "{root}/persist/cache/skills/public-skills/plugins/city-weather"}),
            req("install a catalog skill", "POST", "/api/skills/install", {"source": "{root}/persist/cache/skills/public-skills/skills/github"}),
            req("the plugins catalog marks it installed", "GET", PM),
            req("the skills catalog marks both installed", "GET", SM),
            {"name": "change the manifest upstream", "write": {X + M: market(plugins=PLUGINS[:1], skills=[])}},
            {"name": "commit it", "commit": "extensions"},
            req("the skills catalog is cached", "GET", SM),
            req("the plugins catalog is cached", "GET", PM),
            req("sync", "POST", "/api/skills/sync"),
            req("the skills catalog after sync", "GET", SM),
            req("the plugins catalog after sync", "GET", PM),
            req("uninstall the plugin", "DELETE", I + "/city-weather"),
            req("the plugins catalog after the uninstall", "GET", PM),
        ],
    },
    {
        "name": "catalogs from the fallback file",
        "files": {X + "marketplaces/default.json": market(plugins=PLUGINS[:2], skills=SKILLS[:1]), **PLUGIN_FILES},
        "repos": ["extensions"],
        "steps": [
            req("the skills catalog", "GET", SM),
            req("the plugins catalog", "GET", PM),
        ],
    },
    {
        "name": "a manifest that does not validate",
        "files": {X + M: json.dumps({"name": "ext", "plugins": []}), X + "README.md": "x\n"},
        "repos": ["extensions"],
        "steps": [
            req("the skills catalog is empty", "GET", SM),
            req("the plugins catalog is empty", "GET", PM),
            {"name": "add a fallback file upstream", "write": {X + "marketplaces/default.json": market(plugins=PLUGINS[:1]), **PLUGIN_FILES}},
            {"name": "commit it", "commit": "extensions"},
            req("an empty catalog was not cached", "GET", SM),
            req("nor the plugins one", "GET", PM),
        ],
    },
    {
        "name": "fallback files that do not validate",
        "files": {X + "marketplaces/default.json": json.dumps({"name": "ext", "owner": {"name": 1}})},
        "repos": ["extensions"],
        "steps": [
            req("the skills catalog", "GET", SM),
            req("the plugins catalog", "GET", PM),
            {"name": "a list instead", "write": {X + "marketplaces/default.json": "[]"}},
            {"name": "commit it", "commit": "extensions"},
            req("the skills catalog with a list", "GET", SM),
        ],
    },
    {
        "name": "a manifest that is a list",
        "files": {X + M: "[]", X + "marketplaces/default.json": market(plugins=PLUGINS[:1]), **PLUGIN_FILES},
        "repos": ["extensions"],
        "steps": [
            req("the skills catalog", "GET", SM),
            req("the plugins catalog", "GET", PM),
        ],
    },
    {
        "name": "an unreachable repository",
        "steps": [
            req("the skills catalog", "GET", SM),
            req("the plugins catalog", "GET", PM),
        ],
    },
    {
        "name": "a source the catalogs cannot resolve",
        "files": {X + M: market(plugins=[{"name": "odd", "source": {"source": "npm", "package": "x", "path": "plugins/odd"}}])},
        "repos": ["extensions"],
        "steps": [
            req("the skills catalog", "GET", SM),
            req("the plugins catalog", "GET", PM),
        ],
    },
]

only = os.environ.get("QA_ONLY")
result = {
    "generated_from": {"openhands-agent-server": version("openhands-agent-server"), "pydantic": version("pydantic")},
    "session_key": SESSION_KEY,
    "git_env": GIT_ENV,
    "scenarios": [run(s) for s in SCENARIOS if not only or s["name"] == only],
}
json.dump(result, sys.stdout, indent=1, ensure_ascii=False)
sys.stdout.write("\n")
