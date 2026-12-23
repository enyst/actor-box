"""Record the Python server's conversation read routes, for actor-box tests.

Each scenario builds a conversations directory the way it exists on disk
after a real Python server used it, then starts a fresh server on it (the
startup scan) and records the read routes' answers.

1. Setup: an in-process server (`create_app`, FastAPI's TestClient) creates
   conversations through `POST /api/conversations` with a placeholder model
   and no initial message, so no LLM is called; some are renamed, tagged or
   archived through the API. Then the files are changed the ways a later
   run (statuses, metrics) or damage (broken metadata, broken state, stray
   entries) changes them. Every entry's mtime is then set to a whole second.
2. The directory is recorded: each file's bytes (as text), mode and mtime,
   each folder's mtime, each symlink's target.
3. A second server starts on that directory and the steps are sent in
   order. Each answer is recorded: status, content type and body.

A step's path may hold `{name}`, the id (hex) of a conversation the setup
created, `{dashed:name}` its dashed form, `{upper:name}` that in upper
case, or `{next}`, the `next_page_id`
of the previous answer; the recorded path is the resolved one.

Steps authenticate with `auth`: "key" (the session key, the default),
"none", or "write" / "read" (a signed token with the `api` or `api:read`
scope; each side signs its own).

Run with the agent-server's venv:
  cd /tmp
  OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_conversations_http.py > $ACTOR_BOX/test/fixtures/conversations_http.json
"""

import json
import os
import shutil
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
from openhands.sdk.llm.utils.metrics import Metrics
from openhands.sdk.skills import KeywordTrigger, Skill

SESSION_KEY = "qa-conv-session-key"
SECRET_KEY = "qa-conv-secret-key"
MTIME = 1_766_000_000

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
    try:
        value = json.loads(text)
    except ValueError:
        return {"text": text}
    if isinstance(value, dict) and "error_id" in value:
        value["error_id"] = "<error_id>"
    return {"json": value}


def make_config(root, config):
    kwargs = {
        "session_api_keys": [SESSION_KEY] if config.get("session_key", True) else [],
        "conversations_path": root / "conversations",
        "preload_tools": False,
    }
    if config.get("secret_key"):
        kwargs["secret_key"] = SECRET_KEY
    if config.get("jwt"):
        kwargs["auth_public_keys"] = [
            {
                "kid": "qa-kid",
                "public_key": signing_key.as_pem(private=False).decode(),
                "issuer": "https://canvas.test",
                "audience": "agent-server",
            }
        ]
        kwargs["session_api_keys"] = []
        kwargs["secret_key"] = SECRET_KEY
    return Config(**kwargs)


def headers_for(auth):
    if auth == "key":
        return {"X-Session-API-Key": SESSION_KEY}
    if auth in ("write", "read"):
        return {"Authorization": "Bearer " + token("api" if auth == "write" else "api:read")}
    return {}


# ---------------------------------------------------------------- setup


def create(client, name, ids, root, *, model="placeholder/model", ws=None, **extra):
    llm = {"model": model, "api_key": "sk-qa-" + name}
    llm.update(extra.pop("llm", {}))
    body = {
        "agent_settings": {"llm": llm},
        "workspace": {"working_dir": str(root / "ws" / (ws or name))},
        **extra,
    }
    response = client.post("/api/conversations", headers=headers_for("key"), json=body)
    if response.status_code != 201:
        raise SystemExit(f"create {name}: {response.status_code} {response.text}")
    ids[name] = response.json()["id"].replace("-", "")
    # Distinct creation times, in creation order.
    time.sleep(0.002)


def patch(client, ids, name, body):
    response = client.patch(f"/api/conversations/{ids[name]}", headers=headers_for("key"), json=body)
    if response.status_code != 200:
        raise SystemExit(f"patch {name}: {response.status_code} {response.text}")


def archive(client, ids, name):
    response = client.post(f"/api/conversations/{ids[name]}/archive", headers=headers_for("key"))
    if response.status_code != 200:
        raise SystemExit(f"archive {name}: {response.status_code} {response.text}")


def edit_json(path, change):
    data = json.loads(path.read_text())
    change(data)
    path.write_text(json.dumps(data, separators=(",", ":")))


def conv_dir(root, ids, name):
    return root / "conversations" / ids[name]


def metrics(model):
    m = Metrics(model_name=model)
    m.add_cost(0.0125)
    m.add_cost(0.004)
    m.add_response_latency(1.5, "resp-1")
    m.add_token_usage(
        prompt_tokens=1200,
        completion_tokens=300,
        cache_read_tokens=800,
        cache_write_tokens=100,
        context_window=200000,
        response_id="resp-1",
    )
    return m


def set_status(root, ids, name, status):
    edit_json(conv_dir(root, ids, name) / "base_state.json", lambda d: d.update(execution_status=status))


def setup_store(client, root, ids):
    create(client, "plain", ids, root)
    create(
        client,
        "rich",
        ids,
        root,
        model="anthropic/claude-sonnet-4-5-20250929",
        llm={"extra_headers": {"chatgpt-account-id": "acct-qa"}, "temperature": 0.2},
        tags={"env": "qa", "team": "core"},
        max_iterations=50,
        confirmation_policy={"kind": "ConfirmRisky", "threshold": "MEDIUM"},
        security_analyzer={"kind": "LLMSecurityAnalyzer"},
        secrets={"GITHUB_TOKEN": {"kind": "StaticSecret", "value": "ghp-qa-secret"}},
    )
    patch(client, ids, "rich", {"title": "Rich conversation ünï 😀"})
    create(client, "archived", ids, root, model="openai/gpt-4o")
    patch(client, ids, "archived", {"title": "Old work"})
    archive(client, ids, "archived")
    create(client, "child", ids, root, ws="plain", parent_conversation_id=ids["plain"])
    create(client, "finished", ids, root)
    create(client, "paused", ids, root, model="o3")
    create(client, "stuck", ids, root)


def damage_store(root, ids):
    set_status(root, ids, "finished", "finished")
    set_status(root, ids, "paused", "paused")
    set_status(root, ids, "stuck", "stuck")

    # A run's usage, in the state and as the metadata's snapshot.
    def add_stats(d):
        d["stats"] = {"usage_to_metrics": {"default": metrics(d["agent"]["llm"]["model"]).model_dump(mode="json")}}

    edit_json(conv_dir(root, ids, "finished") / "base_state.json", add_stats)
    edit_json(
        conv_dir(root, ids, "finished") / "meta.json",
        lambda d: d.update(metrics=metrics("placeholder/model").get_snapshot().model_dump(mode="json")),
    )
    # A skill (trimmed unless include_skills) and MCP servers, one without
    # an endpoint (dropped on load).
    def add_skills(d):
        d["agent"]["agent_context"]["skills"] = [
            Skill(name="qa-skill", content="Check twice.", trigger=KeywordTrigger(keywords=["qa"])).model_dump(
                mode="json"
            )
        ]
        d["agent"]["mcp_config"] = {
            "fetch": {"command": "uvx", "args": ["mcp-server-fetch"]},
            "docs": {"url": "https://mcp.example.test/mcp", "transport": "http"},
            "empty": {"args": ["x"]},
        }

    edit_json(conv_dir(root, ids, "stuck") / "base_state.json", add_skills)
    # Updated out of creation order, one naive and one with an offset.
    edit_json(conv_dir(root, ids, "plain") / "meta.json", lambda d: d.update(updated_at="2027-01-02T03:04:05"))
    edit_json(
        conv_dir(root, ids, "paused") / "meta.json", lambda d: d.update(updated_at="2026-06-01T12:00:00+02:00")
    )


def setup_damaged(client, root, ids):
    setup_store(client, root, ids)
    for name in ("bad-meta-json", "bad-meta-field", "no-meta", "id-mismatch", "bad-state", "no-state", "bad-status"):
        create(client, name, ids, root)


def damage_damaged(root, ids):
    damage_store(root, ids)
    conversations = root / "conversations"
    (conv_dir(root, ids, "bad-meta-json") / "meta.json").write_text('{"title": "half')
    edit_json(
        conv_dir(root, ids, "bad-meta-field") / "meta.json",
        lambda d: d.update(title="Kept title", max_iterations=0),
    )
    (conv_dir(root, ids, "no-meta") / "meta.json").unlink()
    edit_json(conv_dir(root, ids, "id-mismatch") / "meta.json", lambda d: d.update(id=ids["plain"]))
    (conv_dir(root, ids, "bad-state") / "base_state.json").write_text("{not json")
    (conv_dir(root, ids, "no-state") / "base_state.json").unlink()
    set_status(root, ids, "bad-status", "bogus")
    # Entries the scan skips.
    (conversations / "notes").mkdir()
    (conversations / "notes" / "meta.json").write_text("{}")
    plain = conv_dir(root, ids, "plain")
    dashed = conversations / "0b0b0b0b-0000-4000-8000-000000000001"
    shutil.copytree(plain, dashed)
    upper = conversations / "0B0B0B0B000040008000000000000002"
    shutil.copytree(plain, upper)
    (conversations / "0b0b0b0b000040008000000000000003").write_text("a file")
    (conversations / "0b0b0b0b000040008000000000000004").mkdir()
    (conversations / "0b0b0b0b000040008000000000000005").symlink_to(plain.name)


def touch_all(root):
    """Every entry's mtime a distinct whole second (so no two broken
    entries tie), deepest first."""
    conversations = root / "conversations"
    entries = sorted(conversations.rglob("*"), key=lambda p: (-len(p.parts), str(p)))
    for i, path in enumerate(entries + [conversations]):
        os.utime(path, ns=(MTIME * 10**9, (MTIME + 37 * i) * 10**9), follow_symlinks=False)


def snapshot(root):
    conversations = root / "conversations"
    files, dirs, links = {}, {}, {}
    for path in sorted(conversations.rglob("*")):
        rel = str(path.relative_to(conversations))
        info = path.lstat()
        if path.is_symlink():
            links[rel] = os.readlink(path)
        elif path.is_dir():
            dirs[rel] = info.st_mtime_ns // 10**9
        else:
            files[rel] = {
                "text": path.read_text(encoding="utf-8"),
                "mode": oct(stat.S_IMODE(info.st_mode)),
                "mtime": info.st_mtime_ns // 10**9,
            }
    return {"files": files, "dirs": dirs, "links": links, "root_mtime": conversations.stat().st_mtime_ns // 10**9}


# ---------------------------------------------------------------- steps


def resolve(path, ids, previous):
    for name, hex_id in ids.items():
        path = path.replace("{" + name + "}", hex_id)
        dashed = f"{hex_id[:8]}-{hex_id[8:12]}-{hex_id[12:16]}-{hex_id[16:20]}-{hex_id[20:]}"
        path = path.replace("{dashed:" + name + "}", dashed)
        path = path.replace("{upper:" + name + "}", dashed.upper())
    if "{next}" in path:
        path = path.replace("{next}", previous["json"]["next_page_id"])
    return path


def run(scenario):
    root = Path(tempfile.mkdtemp(prefix="qa-conv-"))
    os.environ["OH_PERSISTENCE_DIR"] = str(root / "persist")
    ids = {}
    config = scenario["config"]
    setup_config = make_config(root, {"secret_key": config.get("secret_key") or config.get("jwt")})
    if scenario.get("setup"):
        with TestClient(create_app(setup_config), raise_server_exceptions=False) as client:
            scenario["setup"](client, root, ids)
    (root / "conversations").mkdir(exist_ok=True)
    if scenario.get("damage"):
        scenario["damage"](root, ids)
    touch_all(root)
    store = snapshot(root)

    steps = []
    previous = None
    with TestClient(create_app(make_config(root, config)), raise_server_exceptions=False) as client:
        for step in scenario["steps"]:
            path = resolve(step["path"], ids, previous)
            headers = headers_for(step.get("auth", "key"))
            response = client.request(step.get("method", "GET"), path, headers=headers)
            out = {"name": step["name"], "method": step.get("method", "GET"), "path": path}
            if "auth" in step:
                out["auth"] = step["auth"]
            out["status"] = response.status_code
            out["content_type"] = response.headers.get("content-type")
            out["response"] = body_json(response.text)
            previous = out["response"]
            steps.append(out)

    return {
        "name": scenario["name"],
        "config": config,
        "ids": ids,
        "store": store,
        "steps": steps,
    }


def get(name, path, **extra):
    return {"name": name, "path": path, **extra}


S = "/api/conversations/search"
C = "/api/conversations/count"

reads = [
    get("count", C),
    get("count idle", C + "?status=idle"),
    get("count finished", C + "?status=finished"),
    get("count running", C + "?status=running"),
    get("count archived", C + "?archived=true"),
    get("count not archived", C + "?archived=false"),
    get("count idle, not archived", C + "?status=idle&archived=false"),
    get("search", S),
    get("search with skills", S + "?include_skills=true"),
    get("search, oldest first", S + "?sort_order=CREATED_AT"),
    get("search, updated first", S + "?sort_order=UPDATED_AT_DESC"),
    get("search, updated last", S + "?sort_order=UPDATED_AT"),
    get("search, page 1", S + "?limit=3"),
    get("search, page 2", S + "?limit=3&page_id={next}"),
    get("search, page 3", S + "?limit=3&page_id={next}"),
    get("search, unknown page id", S + "?limit=2&page_id=ffffffffffffffffffffffffffffffff"),
    get("search, dashed page id", S + "?limit=2&page_id={dashed:paused}"),
    get("search, empty page id", S + "?limit=2&page_id="),
    get("search, page id and order", S + "?limit=2&sort_order=CREATED_AT&page_id={finished}"),
    get("search finished", S + "?status=finished"),
    get("search paused", S + "?status=paused"),
    get("search idle", S + "?status=idle"),
    get("search archived", S + "?archived=true"),
    get("search not archived, limit 1", S + "?archived=false&limit=1"),
    get("search limit 100", S + "?limit=100"),
    get("search, archived=1", S + "?archived=1"),
    get("search, include_skills=yes", S + "?include_skills=yes&limit=1"),
    get("search, repeated limit (last wins)", S + "?limit=50&limit=1"),
    get("get plain", "/api/conversations/{plain}"),
    get("get rich, dashed", "/api/conversations/{dashed:rich}"),
    get("get archived", "/api/conversations/{archived}"),
    get("get finished", "/api/conversations/{finished}"),
    get("get child's parent", "/api/conversations/{plain}?include_skills=true"),
    get("get unknown", "/api/conversations/ffffffffffffffffffffffffffffffff"),
    get("get uppercase id", "/api/conversations/{upper:plain}"),
    get("get braced id", "/api/conversations/%7B{dashed:plain}%7D"),
    get("get urn id", "/api/conversations/urn:uuid:{dashed:plain}"),
    get("batch", "/api/conversations?ids={plain}&ids=ffffffffffffffffffffffffffffffff&ids={dashed:rich}&ids={plain}"),
    get("batch with skills", "/api/conversations?ids={finished}&include_skills=1"),
]

invalid = [
    get("limit 0", S + "?limit=0"),
    get("limit 101", S + "?limit=101"),
    get("limit text", S + "?limit=ten"),
    get("limit float", S + "?limit=2.0"),
    get("limit empty", S + "?limit="),
    get("unknown status", S + "?status=bogus"),
    get("status uppercase", S + "?status=IDLE"),
    get("unknown sort order", S + "?sort_order=created_at"),
    get("archived not a bool", S + "?archived=maybe"),
    get("include_skills not a bool", S + "?include_skills=2"),
    get("several invalid", S + "?archived=x&limit=-1&status=nope&sort_order=x&include_skills=x"),
    get("count, unknown status", C + "?status=bogus&archived=nah"),
    get("get, not a UUID", "/api/conversations/not-a-uuid"),
    get("get, short hex", "/api/conversations/abc123"),
    get("get, bad character", "/api/conversations/0b0b0b0b-0000-4000-8000-00000000000g"),
    get("get, bad group", "/api/conversations/0b0b0b0b0-000-4000-8000-000000000001"),
    get("get, not a UUID, bad include_skills", "/api/conversations/x?include_skills=x"),
    get("batch without ids", "/api/conversations"),
    get("batch, empty id", "/api/conversations?ids="),
    get("batch, bad ids", "/api/conversations?ids=x&ids=ffffffffffffffffffffffffffffffff&ids=y"),
    get("batch, 99 ids", "/api/conversations?" + "&".join(["ids=ffffffffffffffffffffffffffffffff"] * 99)),
    get("batch, 100 ids", "/api/conversations?" + "&".join(["ids=ffffffffffffffffffffffffffffffff"] * 100)),
    get("batch, 100 bad ids", "/api/conversations?" + "&".join(["ids=x"] * 100)),
]

auth_steps = [
    get("search, no key", S, auth="none"),
    get("count, no key", C, auth="none"),
    get("get, no key", "/api/conversations/{plain}", auth="none"),
    get("get, bad id, no key", "/api/conversations/x", auth="none"),
    get("batch, no key", "/api/conversations", auth="none"),
]

token_steps = [
    get("search, read token", S, auth="read"),
    get("get, read token", "/api/conversations/{rich}", auth="read"),
    get("batch, read token", "/api/conversations?ids={rich}&ids={plain}", auth="read"),
    get("count, read token", C, auth="read"),
    get("get, write token", "/api/conversations/{rich}", auth="write"),
    get("search, no token", S, auth="none"),
]

damaged_reads = [
    get("count", C),
    get("count idle", C + "?status=idle"),
    get("search", S),
    get("search, oldest first", S + "?sort_order=CREATED_AT"),
    get("search, updated first", S + "?sort_order=UPDATED_AT_DESC"),
    get("search idle", S + "?status=idle"),
    get("search not archived", S + "?archived=false"),
    get("search, page 1", S + "?limit=4"),
    get("search, page 2", S + "?limit=4&page_id={next}"),
    get("search, page 3", S + "?limit=4&page_id={next}"),
    get("search, page 4", S + "?limit=4&page_id={next}"),
    get("get bad state", "/api/conversations/{bad-state}"),
    get("get no state", "/api/conversations/{no-state}"),
    get("get bad status", "/api/conversations/{bad-status}"),
    get("get bad metadata", "/api/conversations/{bad-meta-json}"),
    get("get dashed folder's id", "/api/conversations/0b0b0b0b000040008000000000000001"),
    get("get symlinked id", "/api/conversations/0b0b0b0b000040008000000000000005"),
    get(
        "batch",
        "/api/conversations?ids={bad-state}&ids={no-meta}&ids={plain}&ids={bad-meta-field}&ids={id-mismatch}",
    ),
]

KEYED = {"session_key": True}

scenarios = [
    {"name": "empty store", "config": KEYED, "steps": [get("count", C), get("search", S), get("search idle", S + "?status=idle"), get("get", "/api/conversations/ffffffffffffffffffffffffffffffff"), get("batch", "/api/conversations?ids=ffffffffffffffffffffffffffffffff")]},
    {"name": "a stored catalog", "config": KEYED, "setup": setup_store, "damage": damage_store, "steps": reads},
    {"name": "invalid parameters", "config": KEYED, "setup": setup_store, "damage": damage_store, "steps": invalid},
    {"name": "damaged entries", "config": KEYED, "setup": setup_damaged, "damage": damage_damaged, "steps": damaged_reads},
    {"name": "encrypted secrets", "config": {"session_key": True, "secret_key": True}, "setup": setup_store, "damage": damage_store, "steps": [get("get rich", "/api/conversations/{rich}"), get("search", S + "?limit=2&sort_order=CREATED_AT")]},
    {"name": "authentication", "config": KEYED, "setup": setup_store, "steps": auth_steps},
    {"name": "signed tokens", "config": {"jwt": True}, "setup": setup_store, "steps": token_steps},
    {"name": "open server", "config": {"session_key": False}, "setup": setup_store, "steps": [get("count", C, auth="none"), get("search", S + "?limit=1", auth="none")]},
]

result = {
    "generated_from": {
        "openhands-sdk": version("openhands-sdk"),
        "openhands-agent-server": version("openhands-agent-server"),
    },
    "session_key": SESSION_KEY,
    "secret_key": SECRET_KEY,
    "scenarios": [run(s) for s in scenarios],
}
json.dump(result, sys.stdout, ensure_ascii=False, indent=1)
print()
sys.stdout.flush()
# The server leaves non-daemon threads behind; do not wait.
os._exit(0)
