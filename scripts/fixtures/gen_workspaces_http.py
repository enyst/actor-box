"""Record the Python server's workspaces routes, for actor-box tests.

Same pattern as gen_settings_http.py: each scenario runs a fresh in-process
server (`create_app`, FastAPI's TestClient) on an empty persistence
directory (`OH_PERSISTENCE_DIR`), optionally seeded with files and folders,
sends its steps in order and records each answer: status, content type and
body. At the end it records `workspaces.json` (mode, and its exact text) and
every entry of the persistence directory, folders included.

A 500's random `error_id` becomes `<error_id>`; nothing else varies.

Steps authenticate with `auth`: "key" (the session key, the default), "none",
or "write" / "read" (a signed token with the `api` or `api:read` scope; each
side signs its own).

Run with the agent-server's venv:
  cd /tmp
  OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_workspaces_http.py > $ACTOR_BOX/test/fixtures/workspaces_http.json
"""

import json
import os
import stat
import sys
import tempfile
import time
from importlib.metadata import version
from pathlib import Path

from fastapi.testclient import TestClient
from joserfc import jwk, jwt

from openhands.agent_server.api import create_app
from openhands.agent_server.config import Config

SESSION_KEY = "qa-ws-session-key"

signing_key = jwk.ECKey.generate_key("P-384")


def token(scope):
    now = int(time.time())
    claims = {
        "iss": "https://canvas.test",
        "aud": "agent-server",
        "sub": "github:1",
        "name": "QA Member",
        "scope": scope,
        "nbf": now - 5,
        "iat": now - 5,
        "exp": now + 600,
    }
    return jwt.encode({"alg": "ES384", "kid": "qa-kid"}, claims, signing_key, algorithms=["ES384"])


def body_json(text):
    """The body, as JSON when it parses, else as text."""
    try:
        value = json.loads(text)
    except ValueError:
        return {"text": text}
    if isinstance(value, dict) and "error_id" in value:
        value["error_id"] = "<error_id>"
    return {"json": value}


def run(scenario):
    persistence = Path(tempfile.mkdtemp(prefix="qa-ws-"))
    os.environ["OH_PERSISTENCE_DIR"] = str(persistence)
    for name in scenario.get("dirs", []):
        (persistence / name).mkdir(parents=True)
    for name, content in scenario.get("files", {}).items():
        (persistence / name).parent.mkdir(parents=True, exist_ok=True)
        (persistence / name).write_text(content, encoding="utf-8")
        (persistence / name).chmod(0o600)

    config = scenario["config"]
    kwargs = {"session_api_keys": [SESSION_KEY] if config.get("session_key") else []}
    if config.get("jwt"):
        kwargs["auth_public_keys"] = [
            {
                "kid": "qa-kid",
                "public_key": signing_key.as_pem(private=False).decode(),
                "issuer": "https://canvas.test",
                "audience": "agent-server",
            }
        ]

    steps = []
    with TestClient(create_app(Config(**kwargs)), raise_server_exceptions=False) as client:
        for step in scenario["steps"]:
            headers = dict(step.get("headers", {}))
            auth = step.get("auth", "key")
            if auth == "key":
                headers["X-Session-API-Key"] = SESSION_KEY
            elif auth in ("write", "read"):
                headers["Authorization"] = "Bearer " + token("api" if auth == "write" else "api:read")
            body = step.get("body")
            if body is not None:
                headers.setdefault("Content-Type", "application/json")
            response = client.request(step["method"], step["path"], headers=headers, content=body)
            out = dict(step)
            out["status"] = response.status_code
            out["content_type"] = response.headers.get("content-type")
            out["response"] = body_json(response.text)
            steps.append(out)

    target = persistence / "workspaces.json"
    after = None
    if target.is_file():
        after = {"mode": oct(stat.S_IMODE(target.stat().st_mode)), "text": target.read_text(encoding="utf-8")}

    return {
        "name": scenario["name"],
        "config": config,
        "dirs": scenario.get("dirs", []),
        "files": scenario.get("files", {}),
        "steps": steps,
        "after": after,
        "entries": sorted(
            str(p.relative_to(persistence)) + ("/" if p.is_dir() else "") for p in persistence.rglob("*")
        ),
    }


def step(name, method, path, body=None, **extra):
    out = {"name": name, "method": method, "path": path}
    if body is not None:
        out["body"] = body if isinstance(body, str) else json.dumps(body, ensure_ascii=False)
    out.update(extra)
    return out


W = "/api/workspaces"
WP = "/api/workspaces/parents"


def get(name, **extra):
    return step(name, "GET", W, **extra)


def add(name, body, **extra):
    return step(name, "POST", W, body, **extra)


def add_parents(name, body, **extra):
    return step(name, "POST", WP, body, **extra)


def delete(name, query, **extra):
    return step(name, "DELETE", W + query, **extra)


def delete_parent(name, query, **extra):
    return step(name, "DELETE", WP + query, **extra)


def ws(path, name=None, **extra):
    return {"id": path, "name": name or path.rsplit("/", 1)[-1], "path": path, **extra}


KEYED = {"session_key": True}

basic = [
    get("empty list"),
    add("add one, no parentPath", {"workspaces": [ws("/qa/a")]}),
    add("add one under a parent", {"workspaces": [ws("/qa/p/b", parentPath="/qa/p")]}),
    add("re-add a saved path (other id and name)", {"workspaces": [ws("/qa/a", name="other", id="x")]}),
    add(
        "duplicates within one body, and a saved one",
        {"workspaces": [ws("/qa/c"), ws("/qa/c", name="second"), ws("/qa/a"), ws("/qa/d", parentPath=None)]},
    ),
    add("parentPath empty string", {"workspaces": [ws("/qa/e", parentPath="")]}),
    add("parent_path by its name", {"workspaces": [ws("/qa/f", parent_path="/qa/by-name")]}),
    add(
        "parentPath and parent_path both (the alias wins)",
        {"workspaces": [ws("/qa/g", parentPath="/qa/alias", parent_path="/qa/name")]},
    ),
    add("unknown keys are ignored", {"workspaces": [ws("/qa/h", extra=1)], "other": True}),
    add("non-ASCII", {"workspaces": [ws("/qa/ünï/😀", name="ünï 😀 \"q\" \\ \n")]}),
    add("empty list", {"workspaces": []}),
    get("list after adds"),
    add_parents("add parents", {"parents": [ws("/qa/p"), ws("/qa/p", name="dup"), ws("/qa/r")]}),
    add_parents("re-add a parent", {"parents": [ws("/qa/r", id="other")]}),
    add_parents("parent with parentPath (ignored)", {"parents": [ws("/qa/s", parentPath="/qa")]}),
    delete_parent("delete a parent", "?path=/qa/p"),
    delete_parent("delete a parent again", "?path=/qa/p"),
    delete_parent("delete a parent: no path", ""),
    delete("delete a workspace", "?path=/qa/a"),
    delete("delete it again", "?path=/qa/a"),
    delete("delete: no path", ""),
    delete("delete: other parameter only", "?paths=/qa/c"),
    delete("delete: empty path", "?path="),
    delete("delete: bare path", "?path"),
    delete("delete: encoded path", "?path=%2Fqa%2F%C3%BCn%C3%AF%2F%F0%9F%98%80"),
    delete("delete: path twice, the last wins", "?path=/qa/nope&path=/qa/c"),
    delete("delete: path twice, the first unused", "?path=/qa/d&path=/qa/nope"),
    delete("delete: plus is a space", "?path=/qa/x+y"),
    delete("delete: a parent's path among workspaces", "?path=/qa/r"),
    delete_parent("delete a workspace's path among parents", "?path=/qa/e"),
    get("list at the end"),
]

TOO_LONG = "/" + "x" * 4096
validation = [
    add("empty strings", {"workspaces": [{"id": "", "name": "", "path": ""}]}),
    add("too long", {"workspaces": [{"id": TOO_LONG, "name": "n" * 257, "path": TOO_LONG, "parentPath": TOO_LONG}]}),
    add("wrong types", {"workspaces": [{"id": 1, "name": True, "path": None, "parentPath": 5}]}),
    add("parent_path wrong type by name", {"workspaces": [ws("/qa/t", parent_path=5)]}),
    add("missing fields", {"workspaces": [{}]}),
    add("second item bad", {"workspaces": [ws("/qa/ok"), {"id": "x", "path": "/qa/y"}]}),
    add("workspaces missing", {}),
    add("workspaces not a list", {"workspaces": {"id": "x"}}),
    add("workspaces null", {"workspaces": None}),
    add("item not an object", {"workspaces": ["/qa/a", 3]}),
    add("body a list", [ws("/qa/a")]),
    add("body a string", '"x"'),
    add("body null", "null"),
    add("no body", None),
    add("bad JSON", "{bad"),
    add("text/plain body", json.dumps({"workspaces": [ws("/qa/a")]}), headers={"Content-Type": "text/plain"}),
    add_parents("parents: empty strings", {"parents": [{"id": "", "name": "", "path": ""}]}),
    add_parents("parents: missing", {}),
    add_parents("parents: wrong types", {"parents": [{"id": [], "name": {}, "path": 1.5}]}),
    add_parents("parents: too long name", {"parents": [{"id": "a", "name": "n" * 257, "path": "/a"}]}),
    get("nothing was saved"),
]

no_op = [
    add("empty add", {"workspaces": []}),
    add_parents("empty parents add", {"parents": []}),
    delete("delete nothing", "?path=/qa/a"),
    delete_parent("delete no parent", "?path=/qa/a"),
    get("still empty"),
]

all_routes = [
    get("list"),
    add("add", {"workspaces": [ws("/qa/new")]}),
    add_parents("add parents", {"parents": [ws("/qa/new-parent")]}),
    delete("delete", "?path=/qa/a"),
    delete_parent("delete parent", "?path=/qa/p"),
]

no_change = [
    add("re-add", {"workspaces": [ws("/qa/a")]}),
    add_parents("re-add parent", {"parents": [ws("/qa/p")]}),
    delete("delete missing", "?path=/qa/none"),
    get("list"),
]

SAVED = json.dumps(
    {
        "schema_version": 1,
        "workspaces": [ws("/qa/a", parentPath="/qa"), ws("/qa/b", parentPath=None), {**ws("/qa/c"), "extra": [1]}],
        "workspaceParents": [ws("/qa/p")],
        "unknown": {"kept": False},
    },
    indent=4,
)


def saved(**changes):
    data = {"workspaces": [ws("/qa/a")], "workspaceParents": [ws("/qa/p")]}
    data.update(changes)
    return json.dumps(data)


file_cases = [
    ("corrupted JSON", "{bad"),
    ("empty file", ""),
    ("not an object", "[]"),
    ("null", "null"),
    ("future schema_version", saved(schema_version=2)),
    ("schema_version a string", saved(schema_version="1")),
    ("schema_version a float", saved(schema_version=1.0)),
    ("schema_version null", saved(schema_version=None)),
    ("an invalid item", saved(workspaces=[{"id": "", "name": "a", "path": "/a"}])),
    ("workspaces not a list", saved(workspaces={"a": 1})),
    ("a byte-order mark", "\ufeff" + saved()),
]

valid_file_cases = [
    ("a saved file, extra keys", SAVED),
    ("schema_version true", saved(schema_version=True)),
    ("schema_version 0", saved(schema_version=0)),
    ("schema_version negative", saved(schema_version=-3)),
    ("no schema_version", saved()),
    ("workspace_parents by its name", json.dumps({"workspaces": [], "workspace_parents": [ws("/qa/p")]})),
    ("both parent spellings (the alias wins)", json.dumps({"workspaceParents": [ws("/qa/p")], "workspace_parents": [ws("/qa/q")]})),
    ("parent_path by its name", json.dumps({"workspaces": [ws("/qa/a", parent_path="/qa")]})),
    ("an empty object", "{}"),
    ("non-ASCII and escapes", json.dumps({"workspaces": [ws("/qa/ü", name="😀\u2028\t")]}, ensure_ascii=False)),
]

scenarios = (
    [
        {"name": "add, dedupe and delete", "config": KEYED, "steps": basic},
        {"name": "validation errors", "config": KEYED, "steps": validation},
        {"name": "a no-op writes no file", "config": KEYED, "steps": no_op},
        {
            "name": "lengths at the limits, in characters",
            "config": KEYED,
            "steps": [add("at the limits", {"workspaces": [{"id": "😀" * 4096, "name": "é" * 256, "path": "/" + "p" * 4095, "parentPath": "q" * 4096}]})],
        },
    ]
    + [
        {"name": f"file: {name}", "config": KEYED, "files": {"workspaces.json": content}, "steps": all_routes}
        for name, content in file_cases
    ]
    + [
        {"name": f"valid file: {name}", "config": KEYED, "files": {"workspaces.json": content}, "steps": no_change + all_routes}
        for name, content in valid_file_cases
    ]
    + [
        {"name": "workspaces.json is a folder", "config": KEYED, "dirs": ["workspaces.json"], "steps": all_routes},
        {
            "name": "authentication",
            "config": KEYED,
            "steps": [
                get("list, no key", auth="none"),
                add("add, no key", {"workspaces": [ws("/qa/a")]}, auth="none"),
                add("add, bad JSON, no key", "{bad", auth="none"),
                delete("delete, no key", "", auth="none"),
                add_parents("add parents, no key", {"parents": []}, auth="none"),
                delete_parent("delete parent, no key", "?path=/x", auth="none"),
            ],
        },
        {
            "name": "signed tokens",
            "config": {"jwt": True},
            "steps": [
                add("write adds", {"workspaces": [ws("/qa/a")]}, auth="write"),
                get("read lists", auth="read"),
                add("read cannot add", {"workspaces": [ws("/qa/b")]}, auth="read"),
                add("read cannot add, invalid body", {"workspaces": 1}, auth="read"),
                add_parents("read cannot add parents", {"parents": []}, auth="read"),
                delete("read cannot delete", "?path=/qa/a", auth="read"),
                delete("read cannot delete, no path", "", auth="read"),
                delete_parent("read cannot delete parents", "?path=/qa/a", auth="read"),
                get("list after", auth="write"),
            ],
        },
        {"name": "open server", "config": {"session_key": False}, "steps": [add("add", {"workspaces": [ws("/qa/a")]}, auth="none"), get("list", auth="none")]},
    ]
)

result = {
    "generated_from": {
        "openhands-sdk": version("openhands-sdk"),
        "openhands-agent-server": version("openhands-agent-server"),
    },
    "session_key": SESSION_KEY,
    "scenarios": [run(s) for s in scenarios],
}
json.dump(result, sys.stdout, ensure_ascii=False, indent=1)
print()
sys.stdout.flush()
# The server leaves non-daemon threads (tool preload) behind; do not wait.
os._exit(0)
