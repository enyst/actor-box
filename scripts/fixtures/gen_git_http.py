"""Record the Python server's git routes, for actor-box tests.

`git_router.py`'s display routes: `GET /api/git/changes`, `/api/git/diff`,
`/api/git/commits` and `/api/git/commits/{sha}/changes`.

Each scenario builds its repositories under a fresh temporary directory,
`{root}`, with the shell commands of its `setup` (run in `{root}` with a
pinned git environment, so commit ids are the same on every machine), then
starts an in-process server (`create_app`, FastAPI's TestClient) and
records each step's status and JSON body, `{root}` standing for the
directory. The replay runs the same setup.

Run with the agent-server's venv:
  cd /tmp
  OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_git_http.py > $ACTOR_BOX/test/fixtures/git_http.json
"""

import json
import os
import subprocess
import sys
import tempfile
from importlib.metadata import version
from pathlib import Path

from fastapi.testclient import TestClient

from openhands.agent_server.api import create_app
from openhands.agent_server.config import Config

SESSION_KEY = "qa-git-session-key"

# The environment of the setup commands and of the server's git.
GIT_ENV = {
    "GIT_CONFIG_NOSYSTEM": "1",
    "GIT_AUTHOR_NAME": "Ada Tester",
    "GIT_AUTHOR_EMAIL": "ada@example.com",
    "GIT_COMMITTER_NAME": "Ada Tester",
    "GIT_COMMITTER_EMAIL": "ada@example.com",
    "GIT_AUTHOR_DATE": "2026-12-01T10:00:00+02:00",
    "GIT_COMMITTER_DATE": "2026-12-01T10:00:00+02:00",
    "TZ": "UTC",
}

COMMIT = 'git -c commit.gpgsign=false commit -q -m'

LOCAL = [
    "mkdir home",
    "git -c init.defaultBranch=main init -q repo",
    "cd repo && printf 'one\\ntwo\\nthree\\n' > a.txt && printf 'keep\\n' > keep.txt && printf 'gone\\n' > gone.txt && printf 'old name\\n' > old.txt && git add . && " + COMMIT + " 'First commit'",
    "cd repo && printf 'one\\n2\\nthree\\n' > a.txt && mkdir -p sub && printf '  indented\\r\\nline two\\n' > sub/b.txt && git add . && GIT_AUTHOR_DATE=2026-12-02T09:30:00-05:00 " + COMMIT + " 'Second: edit a, add sub/b'",
    "cd repo && git rm -q keep.txt && GIT_AUTHOR_DATE=2026-12-03T12:00:00+01:00 " + COMMIT + " 'Third: drop keep.txt'",
    # The working tree: an edit, a deletion, a staged rename, a staged
    # addition, untracked files (one with a space and non-ASCII).
    "cd repo && printf 'ONE\\n2\\nthree\\nfour' > a.txt && rm gone.txt && git mv old.txt new.txt && printf 'staged\\n' > staged.txt && git add staged.txt && printf 'scratch\\n' > 'scr atch é.txt' && printf '\\377\\376 not utf-8\\n' > binary.dat",
    "mkdir plain && printf 'x\\n' > plain/file.txt",
    "git -c init.defaultBranch=main init -q empty && printf 'new\\n' > empty/untracked.txt",
]

BRANCHED = [
    "mkdir home",
    "git -c init.defaultBranch=main init -q repo",
    "cd repo && printf 'base\\n' > base.txt && git add . && " + COMMIT + " 'Base'",
    "cd repo && git checkout -q -b openhands/work && printf 'work\\n' > work.txt && git add . && " + COMMIT + " 'Work on a branch'",
    "cd repo && git checkout -q main && printf 'later\\n' > later.txt && git add . && " + COMMIT + " 'Later on main' && git checkout -q openhands/work",
    # A backslash is an ordinary character in a POSIX file name; the SDK's
    # GitChange still serializes it as "/" (to_posix_path).
    "cd repo && printf 'b\\n' > 'back\\slash.txt' && git add . && " + COMMIT + " 'A backslash' && printf 'u\\n' > 'un\\tracked.txt'",
    # A folder of repositories: two nested ones and a loose file.
    "mkdir multi && printf 'loose\\n' > multi/loose.txt",
    "git -c init.defaultBranch=main init -q multi/foo && cd multi/foo && printf 'f\\n' > f.txt && git add . && " + COMMIT + " 'foo' && printf 'g\\n' > g.txt",
    "git -c init.defaultBranch=main init -q multi/bar && printf 'b\\n' > multi/bar/b.txt",
]

CLONED = [
    "mkdir home",
    "git -c init.defaultBranch=main init -q --bare origin.git",
    "git -c init.defaultBranch=main clone -q origin.git seed 2>/dev/null && cd seed && printf 'shared\\n' > shared.txt && git add . && " + COMMIT + " 'Shared' && git push -q origin main",
    "git clone -q origin.git clone && cd clone && git checkout -q -b feature && printf 'feature\\n' > feature.txt && git add . && " + COMMIT + " 'Feature' && git push -q -u origin feature",
    "cd seed && printf 'upstream\\n' > upstream.txt && git add . && " + COMMIT + " 'Upstream moves' && git push -q origin main && cd ../clone && git fetch -q origin",
    "git clone -q origin.git dirty && cd dirty && git checkout -q -b feature origin/feature && printf 'edited\\n' > feature.txt",
]


def get(path):
    return {"path": path}


SCENARIOS = [
    {
        "name": "a repository with local changes",
        "setup": LOCAL,
        "steps": [
            get("/api/git/changes?path={root}/repo"),
            get("/api/git/changes?path={root}/repo&ref=HEAD"),
            get("/api/git/changes?path={root}/repo&ref=HEAD~1"),
            get("/api/git/changes?path={root}/repo/sub&ref=HEAD~2"),
            get("/api/git/changes?path={root}/repo&ref=nope"),
            get("/api/git/changes?path={root}/plain"),
            get("/api/git/changes?path={root}/missing"),
            get("/api/git/changes?path={root}/empty"),
            get("/api/git/changes?path={root}/empty&ref=HEAD"),
            get("/api/git/changes"),
            get("/api/git/changes?path="),
            get("/api/git/diff?path={root}/repo/a.txt"),
            get("/api/git/diff?path={root}/repo/a.txt&ref=HEAD~2"),
            get("/api/git/diff?path={root}/repo/gone.txt"),
            get("/api/git/diff?path={root}/repo/old.txt"),
            get("/api/git/diff?path={root}/repo/new.txt"),
            get("/api/git/diff?path={root}/repo/sub/b.txt"),
            get("/api/git/diff?path={root}/repo/scr%20atch%20%C3%A9.txt"),
            get("/api/git/diff?path={root}/repo/binary.dat"),
            get("/api/git/diff?path={root}/repo/never.txt"),
            get("/api/git/diff?path={root}/plain/file.txt"),
            get("/api/git/diff?path={root}/plain/never.txt"),
            get("/api/git/diff?path={root}/empty/untracked.txt"),
            get("/api/git/diff?path={root}/repo/a.txt&ref=nope"),
            get("/api/git/diff?path={root}/repo/a.txt&ref=HEAD&commit=abcd"),
            get("/api/git/diff?path={root}/repo/a.txt&commit=xyz"),
            get("/api/git/diff?path={root}/repo/a.txt&commit=abcdef0"),
            get("/api/git/diff?path={root}/repo/a.txt&commit={sha:HEAD~1}"),
            get("/api/git/diff?path={root}/repo/keep.txt&commit={sha:HEAD}"),
            get("/api/git/diff?path={root}/repo/sub/b.txt&commit={sha:HEAD~1}"),
            get("/api/git/diff?path={root}/repo/a.txt&commit={sha:HEAD~2}"),
            get("/api/git/commits?path={root}/repo"),
            get("/api/git/commits?path={root}/repo&limit=2"),
            get("/api/git/commits?path={root}/repo&limit=3"),
            get("/api/git/commits?path={root}/repo&limit=0"),
            get("/api/git/commits?path={root}/repo&limit=201"),
            get("/api/git/commits?path={root}/repo&limit=two"),
            get("/api/git/commits?path={root}/plain"),
            get("/api/git/commits?path={root}/empty"),
            get("/api/git/commits/{sha:HEAD~2}/changes?path={root}/repo"),
            get("/api/git/commits/{sha:HEAD~1}/changes?path={root}/repo"),
            get("/api/git/commits/{sha:HEAD}/changes?path={root}/repo"),
            get("/api/git/commits/abcdef0/changes?path={root}/repo"),
            get("/api/git/commits/zz/changes?path={root}/repo"),
            get("/api/git/commits/zz/changes"),
            get("/api/git/commits/{sha:HEAD}/changes?path={root}/plain"),
        ],
    },
    {
        "name": "a branch and a folder of repositories",
        "setup": BRANCHED,
        "steps": [
            get("/api/git/changes?path={root}/repo"),
            get("/api/git/diff?path={root}/repo/work.txt"),
            get("/api/git/commits?path={root}/repo"),
            get("/api/git/changes?path={root}/repo&ref=HEAD"),
            get("/api/git/commits/{sha:HEAD}/changes?path={root}/repo"),
            get("/api/git/changes?path={root}/multi"),
            get("/api/git/changes?path={root}/multi/foo"),
            get("/api/git/changes?path={root}/multi&ref=HEAD"),
        ],
    },
    {
        "name": "clones with a remote",
        "setup": CLONED,
        "steps": [
            get("/api/git/changes?path={root}/clone"),
            get("/api/git/diff?path={root}/clone/feature.txt"),
            get("/api/git/changes?path={root}/dirty"),
            get("/api/git/diff?path={root}/dirty/feature.txt"),
            get("/api/git/commits?path={root}/clone&limit=1"),
        ],
    },
]


def sha_of(root, spec):
    repo, _, rev = spec.partition("@")
    return subprocess.run(
        ["git", "rev-parse", rev], cwd=root / repo, env=os.environ, capture_output=True, text=True, check=True
    ).stdout.strip()


def resolve(text, root):
    import re

    text = text.replace("{root}", str(root))
    return re.sub(r"\{sha:([^}]*)\}", lambda m: sha_of(root, "repo@" + m.group(1)), text)


def run(scenario):
    root = Path(tempfile.mkdtemp(prefix="qa-git-")).resolve()
    saved = {k: os.environ.get(k) for k in [*GIT_ENV, "HOME"]}
    os.environ.update(GIT_ENV)
    os.environ["HOME"] = str(root / "home")
    os.environ["OH_PERSISTENCE_DIR"] = str(root / ".openhands")
    os.environ["OPENHANDS_AGENT_SERVER_CONFIG_PATH"] = str(root / "config.json")
    try:
        for command in scenario["setup"]:
            subprocess.run(["sh", "-c", command], cwd=root, env=os.environ, check=True)
        config = Config(
            session_api_keys=[SESSION_KEY],
            conversations_path=root / "conversations",
            workspace_root=root,
        )
        steps = []
        with TestClient(create_app(config), raise_server_exceptions=False) as client:
            for step in scenario["steps"]:
                path = resolve(step["path"], root)
                response = client.get(path, headers={"X-Session-API-Key": SESSION_KEY})
                steps.append(
                    {
                        **step,
                        "status": response.status_code,
                        "response": json.loads(response.text.replace(str(root), "{root}")),
                    }
                )
    finally:
        for k, v in saved.items():
            if v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = v
    return {"name": scenario["name"], "setup": scenario["setup"], "steps": steps}


def main():
    names = sys.argv[1:]
    json.dump(
        {
            "generated_from": {
                "openhands-agent-server": version("openhands-agent-server"),
                "openhands-sdk": version("openhands-sdk"),
                "git": subprocess.run(["git", "--version"], capture_output=True, text=True).stdout.strip(),
            },
            "session_key": SESSION_KEY,
            "git_env": GIT_ENV,
            "scenarios": [run(s) for s in SCENARIOS if not names or s["name"] in names],
        },
        sys.stdout,
        indent=1,
        ensure_ascii=False,
    )
    sys.stdout.write("\n")


if __name__ == "__main__":
    main()
