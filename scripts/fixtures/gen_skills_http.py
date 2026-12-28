"""Record the Python server's /api/skills routes, for actor-box tests.

`skills_router.py`: the merged skills (`POST /api/skills`, with user,
project, sandbox and organization skills), the profile catalog, sync and
the marketplace with the public extensions off, and the installed skills
(install from local paths and local git repositories, list, get, enable
and disable, uninstall, refresh).

Each scenario starts an in-process server (`create_app`, FastAPI's
TestClient) on a fresh temporary directory, `{root}`, with HOME at
`{root}/home` and OH_PERSISTENCE_DIR at `{root}/persist`. The SDK fixes some
of those directories when it is imported, so the recorder points them at
the scenario's root, as a server started there would have them.

A scenario's `files` are written first, and each of its `repos` becomes a
git repository (branch `main`, one commit of everything in it). Steps run
in order: a request (status and JSON body recorded), `write` (files),
`rm` (a path), `commit` (a repository's changes) or `on_branch` (files
committed on another branch of `repo`, main checked out again). Answers are normalized
the same way on both sides: `{root}` for the root, `<ts>` for an
`installed_at`, `<sha>` for a 40-digit commit id, and an organization
clone's temporary folder as `openhands_org_skills_<tmp>`. `installed_after` is the
installed skills folder at the end: each file's path and text, the same
way normalized (a copied `.git` folder only by its path, text null).

Run with the agent-server's venv:
  cd /tmp
  OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_skills_http.py > $ACTOR_BOX/test/fixtures/skills_http.json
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
import openhands.sdk.skills.installed as installed_module  # noqa: E402
import openhands.sdk.skills.skill as skill_module  # noqa: E402
from openhands.agent_server.api import create_app  # noqa: E402
from openhands.agent_server.config import Config  # noqa: E402

SESSION_KEY = "qa-skills-session-key"
JSON_CT = {"Content-Type": "application/json"}
SHA_RE = re.compile(r"(?<![0-9a-f])[0-9a-f]{40}(?![0-9a-f])")
ORG_TMP_RE = re.compile(r"/openhands_org_skills_[^/]*/")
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
        text = ORG_TMP_RE.sub("/openhands_org_skills_<tmp>/", value.replace(str(root), "{root}"))
        return SHA_RE.sub("<sha>", text)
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
    root = Path(tempfile.mkdtemp(prefix="qa-skills-")).resolve()
    persist = root / "persist"
    os.environ["HOME"] = str(root / "home")
    os.environ["OH_PERSISTENCE_DIR"] = str(persist)
    os.environ["OPENHANDS_AGENT_SERVER_CONFIG_PATH"] = str(root / "config.json")
    skill_module.USER_SKILLS_DIRS = [root / "home" / ".agents" / "skills", persist / "skills", persist / "microagents"]
    installed_module.DEFAULT_INSTALLED_SKILLS_DIR = persist / "skills" / "installed"
    manager_module.DEFAULT_CACHE_DIR = persist / "cache" / "extensions"
    write(root, scenario.get("files", {}))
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
    base = persist / "skills" / "installed"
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

    shutil.rmtree(root)
    return {
        "name": scenario["name"],
        "files": scenario.get("files", {}),
        "repos": scenario.get("repos", []),
        "steps": steps,
        "installed_after": installed,
    }


def req(name, method, path, body=None, **extra):
    out = {"name": name, "method": method, "path": path, **extra}
    if body is not None:
        out["body"] = body if isinstance(body, str) else json.dumps(body)
        out["headers"] = JSON_CT
    return out


def skill_md(name, description, body="Use it well.\n", extra=""):
    return f"---\nname: {name}\ndescription: {description}\n{extra}---\n{body}"


S = "/api/skills"
I = S + "/installed"

SCENARIOS = [
    {
        "name": "merged skills and the catalog",
        "files": {
            "home/.agents/skills/home-skill/SKILL.md": skill_md("home-skill", "From the home folder."),
            "persist/skills/legacy.md": "---\ntriggers:\n- legacy\n- old\n---\nA keyword skill.\n",
            "persist/microagents/repo-note.md": "Always on.\n",
            "persist/skills/installed/kept/SKILL.md": skill_md("kept", "Copied by hand."),
            "work/AGENTS.md": "Project rules.\n",
            "work/.agents/skills/proj/SKILL.md": skill_md("proj", "A project skill.", extra="disable-model-invocation: true\n"),
            "work/.openhands/skills/paths.md": "---\npaths:\n- '*.py'\n---\nPython files.\n",
            "work/.openhands/skills/home-skill.md": "The project's own home-skill.\n",
            "org/skills/org-rule.md": "Org rule.\n",
            "org/microagents/org-rule.md": "Older org rule.\n",
            "org/microagents/org-extra.md": "---\ntriggers:\n- org\n---\nOrg keyword.\n",
            "org2/skills/org-rule.md": "Second org's rule.\n",
        },
        "repos": ["org", "org2"],
        "steps": [
            req("load with the defaults", "POST", S, {"project_dir": "{root}/work"}),
            req("load user skills only", "POST", S, {"load_project": False, "load_org": False}),
            req("load nothing", "POST", S, {"load_public": False, "load_user": False, "load_project": False}),
            req("load the project of a missing folder", "POST", S, {"load_user": False, "project_dir": "{root}/missing"}),
            req("load sandbox skills", "POST", S, {"load_user": False, "sandbox_config": {"exposed_urls": [
                {"name": "WORKER_1", "url": "http://localhost:12000", "port": 12000},
                {"name": "VSCODE", "url": "http://localhost:8001", "port": 8001},
                {"name": "WORKER_2", "url": "http://localhost:12001", "port": 12001}]}}),
            req("load sandbox skills with no worker", "POST", S, {"load_user": False, "sandbox_config": {"exposed_urls": [
                {"name": "VSCODE", "url": "http://localhost:8001", "port": 8001}]}}),
            req("load organization skills", "POST", S, {"load_user": False, "org_configs": [
                {"repository": "acme/app", "provider": "github", "org_repo_url": "file://{root}/org", "org_name": "acme"},
                {"repository": "acme/app", "provider": "github", "org_repo_url": "file://{root}/missing-org", "org_name": "gone"},
                {"repository": "acme/app", "provider": "github", "org_repo_url": "file://{root}/org2", "org_name": "acme2"}]}),
            req("organization skills when load_org is off", "POST", S, {"load_user": False, "load_org": False, "org_configs": [
                {"repository": "acme/app", "provider": "github", "org_repo_url": "file://{root}/org", "org_name": "acme"}]}),
            req("a registration without auto_load", "POST", S, {"load_user": False, "registered_marketplaces": [
                {"name": "m", "source": "github:acme/market"}]}),
            req("auto_load with registered marketplaces off", "POST", S, {"load_user": False, "load_registered_marketplaces": False,
                "registered_marketplaces": [{"name": "m", "source": "github:acme/market", "auto_load": True}]}),
            req("wrong types", "POST", S, {"load_public": "maybe", "project_dir": 3, "sandbox_config": {"exposed_urls": [{"name": "x"}]}}),
            req("not an object", "POST", S, "[1]"),
            req("no body", "POST", S),
            req("the catalog", "GET", S + "/catalog"),
        ],
    },
    {
        "name": "installed skills from local folders",
        "files": {
            "src/alpha/SKILL.md": skill_md("alpha", "First version."),
            "src/alpha/scripts/run.sh": "echo alpha\n",
            "src/beta/SKILL.md": skill_md("beta", "Beta skill.", extra="version: 2.0.0\n"),
            "src/empty/README.md": "No skill here.\n",
            "src/misnamed/SKILL.md": skill_md("other-name", "Name and folder differ."),
            "src/nodesc/SKILL.md": "---\nname: nodesc\n---\nNo description.\n",
            "src/pack/skills/gamma/SKILL.md": skill_md("gamma", "In a pack."),
        },
        "steps": [
            req("list before anything", "GET", I),
            req("install alpha", "POST", S + "/install", {"source": "{root}/src/alpha"}),
            req("install alpha again", "POST", S + "/install", {"source": "{root}/src/alpha"}),
            req("install beta with a ref", "POST", S + "/install", {"source": "{root}/src/beta", "ref": "v1"}),
            req("install from a subfolder", "POST", S + "/install", {"source": "{root}/src/pack", "repo_path": "skills/gamma"}),
            req("install a subfolder that escapes", "POST", S + "/install", {"source": "{root}/src/pack", "repo_path": "../alpha"}),
            req("install a missing subfolder", "POST", S + "/install", {"source": "{root}/src/pack", "repo_path": "skills/none"}),
            req("install a missing folder", "POST", S + "/install", {"source": "{root}/src/none"}),
            req("install a folder with no SKILL.md", "POST", S + "/install", {"source": "{root}/src/empty"}),
            req("install a skill named unlike its folder", "POST", S + "/install", {"source": "{root}/src/misnamed"}),
            req("install a skill with no description", "POST", S + "/install", {"source": "{root}/src/nodesc"}),
            req("install an unparseable source", "POST", S + "/install", {"source": "nothing"}),
            req("install a bad github shorthand", "POST", S + "/install", {"source": "github:acme"}),
            req("install a shorthand path and repo_path", "POST", S + "/install", {"source": "github:acme/repo/skills/x", "repo_path": "skills/y"}),
            req("install without a source", "POST", S + "/install", {"force": "yes"}),
            req("install an empty source", "POST", S + "/install", {"source": ""}),
            req("list", "GET", I),
            req("get alpha", "GET", I + "/alpha"),
            req("get an unknown skill", "GET", I + "/zeta"),
            req("get a bad name", "GET", I + "/Bad_Name"),
            req("disable alpha", "PATCH", I + "/alpha", {"enabled": False}),
            req("disable alpha again", "PATCH", I + "/alpha", {"enabled": False}),
            req("disable an unknown skill", "PATCH", I + "/zeta", {"enabled": False}),
            req("a bad name and a bad body", "PATCH", I + "/Bad_Name", {"enabled": "perhaps"}),
            req("no body", "PATCH", I + "/alpha"),
            {"name": "change alpha's source", "write": {"src/alpha/SKILL.md": skill_md("alpha", "Second version.")}},
            req("force install alpha", "POST", S + "/install", {"source": "{root}/src/alpha", "force": True}),
            req("alpha stays disabled", "GET", I + "/alpha"),
            {"name": "change alpha's source again", "write": {"src/alpha/SKILL.md": skill_md("alpha", "Third version.")}},
            req("refresh alpha", "POST", I + "/alpha/refresh"),
            req("refresh an unknown skill", "POST", I + "/zeta/refresh"),
            {"name": "break gamma's source", "rm": "src/pack/skills/gamma"},
            req("refresh gamma with its source gone", "POST", I + "/gamma/refresh"),
            {"name": "copy a skill in by hand", "write": {"persist/skills/installed/hand/SKILL.md": skill_md("hand", "Copied by hand.")}},
            {"name": "copy a misnamed skill in by hand", "write": {"persist/skills/installed/wrong/SKILL.md": skill_md("right", "Misnamed.")}},
            {"name": "remove beta's folder", "rm": "persist/skills/installed/beta"},
            req("get beta with its folder gone", "GET", I + "/beta"),
            req("list reconciles", "GET", I),
            req("enable hand", "PATCH", I + "/hand", {"enabled": True}),
            req("skills see the enabled installs", "POST", S, {"load_project": False}),
            req("uninstall alpha", "DELETE", I + "/alpha"),
            req("uninstall alpha again", "DELETE", I + "/alpha"),
            req("uninstall a bad name", "DELETE", I + "/Bad_Name"),
            req("the catalog", "GET", S + "/catalog"),
        ],
    },
    {
        "name": "installed skills from git repositories",
        "files": {
            "repos/pack/skills/delta/SKILL.md": skill_md("delta", "From git."),
            "repos/pack/skills/epsilon/SKILL.md": skill_md("epsilon", "Also from git."),
            "repos/root-skill/SKILL.md": skill_md("root-skill", "The repository is the skill."),
        },
        "repos": ["repos/pack", "repos/root-skill"],
        "steps": [
            req("install a subfolder of a repository", "POST", S + "/install",
                {"source": "file://{root}/repos/pack", "repo_path": "skills/delta"}),
            req("install its sibling from the cached clone", "POST", S + "/install",
                {"source": "file://{root}/repos/pack", "repo_path": "skills/epsilon"}),
            req("install the first again", "POST", S + "/install",
                {"source": "file://{root}/repos/pack", "repo_path": "skills/delta"}),
            {"name": "change delta upstream", "write": {"repos/pack/skills/delta/SKILL.md": skill_md("delta", "From git, updated.")}},
            {"name": "commit it", "commit": "repos/pack"},
            req("refresh delta", "POST", I + "/delta/refresh"),
            req("install a subfolder at a branch", "POST", S + "/install",
                {"source": "file://{root}/repos/pack", "ref": "main", "repo_path": "skills/epsilon", "force": True}),
            {"name": "change epsilon upstream", "write": {"repos/pack/skills/epsilon/SKILL.md": skill_md("epsilon", "Also from git, updated.")}},
            {"name": "commit that", "commit": "repos/pack"},
            req("refresh epsilon on its requested branch", "POST", I + "/epsilon/refresh"),
            {"name": "start a branch that differs from main", "on_branch": "next", "repo": "repos/pack",
             "files": {"repos/pack/skills/epsilon/SKILL.md": skill_md("epsilon", "On the next branch.")}},
            req("install epsilon at that branch", "POST", S + "/install",
                {"source": "file://{root}/repos/pack", "ref": "next", "repo_path": "skills/epsilon", "force": True}),
            {"name": "move the branch on", "on_branch": "next", "repo": "repos/pack",
             "files": {"repos/pack/skills/epsilon/SKILL.md": skill_md("epsilon", "On the next branch, later.")}},
            {"name": "and main too", "write": {"repos/pack/skills/epsilon/SKILL.md": skill_md("epsilon", "On main, later.")}},
            {"name": "commit main", "commit": "repos/pack"},
            req("refresh epsilon follows its branch", "POST", I + "/epsilon/refresh"),
            req("install at a tag-like missing ref", "POST", S + "/install",
                {"source": "file://{root}/repos/pack", "ref": "v9", "repo_path": "skills/delta", "force": True}),
            req("refresh delta after the failed ref", "POST", I + "/delta/refresh"),
            req("install a repository root", "POST", S + "/install", {"source": "file://{root}/repos/root-skill"}),
            req("install at a missing branch", "POST", S + "/install",
                {"source": "file://{root}/repos/pack", "ref": "nope", "repo_path": "skills/delta", "force": True}),
            req("install from a missing repository", "POST", S + "/install", {"source": "file://{root}/repos/none"}),
            req("install a missing subfolder of a repository", "POST", S + "/install",
                {"source": "file://{root}/repos/pack", "ref": "main", "repo_path": "skills/none"}),
            req("list", "GET", I),
        ],
    },
    {
        "name": "sync and the marketplace with public extensions off",
        "steps": [
            req("sync", "POST", S + "/sync"),
            req("the marketplace", "GET", S + "/marketplace"),
            req("list with no installed folder", "GET", I),
            req("enable with no installed folder", "PATCH", I + "/alpha", {"enabled": True}),
            req("uninstall with no installed folder", "DELETE", I + "/alpha"),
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
