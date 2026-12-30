"""Record the Python server's conversation lifecycle routes, for actor-box tests.

`POST /api/conversations` (without an initial message, so nothing runs and
no LLM is called), `PATCH`, `DELETE`, `POST .../archive` and
`GET .../agent_final_response`, sent in order to an in-process server
(`create_app`, FastAPI's TestClient). After each step the conversations
directory is compared with the one before it and the changes are recorded:
each changed or new file's text and mode, `null` for a removed one.

Conversation ids are chosen by the steps (`conversation_id`), so they are
the same on every run. What is still random or clock-bound is normalized,
in the answers and in the files alike (`normalize`):

- the scenario's temporary root directory becomes `{root}`;
- a date and time (`YYYY-MM-DDTHH:MM:SS` with any fraction) becomes
  `{time}`, its zone suffix (`Z`, `+00:00` or none) kept;
- a random UUID (an event id) becomes `{uuid}`;
- a Fernet token becomes `{fernet}`.

`owner_lease.json` is not recorded: it names the owning process (random
instance id, pid, host, expiry), and Python keeps it while a conversation
is loaded, which actor-box never does (see docs/conformance.md).

A scenario may first set up a directory with one server (`setup` steps,
not recorded) and record the steps of a second server started on it: the
directory as the setup left it is recorded as `store` for actor-box to lay
down, its files as written (only the root directory becomes `{root}`, so the
times, event ids and tokens still read as they did).

A step's path and body may hold `{root}` and `{name}` (a conversation's
hex id), `{dashed:name}`; auth is "key" (default), "none", "write" or
"read" (signed tokens).
A `write` step lays a file down under the root (`persist/...`: an LLM,
agent or meta-profile, a provider connection) with fixed ids; it is
recorded as given and answers nothing. Profile launches add the public
skill catalog, so it is turned off (`OH_PUBLIC_SKILLS_ENABLED=false`).

Run with the agent-server's venv:
  cd /tmp
  OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_conversations_lifecycle_http.py > $ACTOR_BOX/test/fixtures/conversations_lifecycle_http.json
"""

import json
import os
import re
import stat
import sys
import tempfile
import time
from importlib.metadata import version
from pathlib import Path

from fastapi.testclient import TestClient
from joserfc import jwk, jwt

# A profile launch adds the discovered skill catalog: user skills (none
# under the scenario's persistence directory) and the public ones, which
# would be fetched from GitHub. Keep the catalog empty and offline.
os.environ["OH_PUBLIC_SKILLS_ENABLED"] = "false"

from openhands.agent_server.api import create_app
from openhands.agent_server.config import Config

SESSION_KEY = "qa-life-session-key"
SECRET_KEY = "qa-life-secret-key"

signing_key = jwk.ECKey.generate_key("P-384")

# Fixed conversation ids, by name.
NAMES = [
    "plain", "rich", "agent", "tools", "child", "orphan", "tagged",
    "archived", "secret", "fresh", "other",
    # Conversations launched from agent profiles, and the profiles' ids.
    "basic", "scoped", "picked", "uipick", "linked", "meta", "canvas",
    "pbasic", "prich", "pavail", "pdangling", "pnometa", "pmeta", "pacp",
    "plinked", "pgone", "pcorrupt", "pbroken", "pmetabad", "canvas2",
]
IDS = {name: f"c0ffee{i:02d}-0000-4000-8000-{i:012d}" for i, name in enumerate(NAMES, 1)}
HEX = {name: value.replace("-", "") for name, value in IDS.items()}

TIME = re.compile(r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,6})?")
UUID = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")
FERNET = re.compile(r"gAAAAA[A-Za-z0-9_\-]+=*")


def normalize(text, root):
    text = text.replace(str(root), "{root}")
    text = TIME.sub("{time}", text)
    text = UUID.sub(lambda m: m.group(0) if m.group(0) in IDS.values() else "{uuid}", text)
    return FERNET.sub("{fernet}", text)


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


def resolve(text, root):
    text = text.replace("{root}", str(root))
    for name in NAMES:
        text = text.replace("{dashed:" + name + "}", IDS[name])
        text = text.replace("{" + name + "}", HEX[name])
    return text


def files(root):
    conversations = root / "conversations"
    out = {}
    for path in sorted(conversations.rglob("*")):
        if path.is_dir() or path.name == "owner_lease.json":
            continue
        rel = str(path.relative_to(conversations))
        out[rel] = {
            "text": path.read_text(encoding="utf-8"),
            "mode": oct(stat.S_IMODE(path.lstat().st_mode)),
        }
    return out


def changes(before, after, root):
    out = {}
    for name in sorted(set(before) | set(after)):
        if name not in after:
            out[normalize(name, root)] = None
        elif before.get(name) != after[name]:
            entry = after[name]
            out[normalize(name, root)] = {"text": normalize(entry["text"], root), "mode": entry["mode"]}
    return out


def send(client, step, root):
    path = resolve(step["path"], root)
    headers = headers_for(step.get("auth", "key"))
    method = step.get("method", "GET")
    if "body" in step:
        content = resolve(json.dumps(step["body"], ensure_ascii=False), root)
        headers = {**headers, "Content-Type": "application/json"}
        return path, client.request(method, path, headers=headers, content=content.encode())
    return path, client.request(method, path, headers=headers)


def body_json(text, root):
    try:
        value = json.loads(normalize(text, root))
    except ValueError:
        return {"text": normalize(text, root)}
    if isinstance(value, dict) and "error_id" in value:
        value["error_id"] = "<error_id>"
    return {"json": value}


def run(scenario):
    root = Path(tempfile.mkdtemp(prefix="qa-life-"))
    os.environ["OH_PERSISTENCE_DIR"] = str(root / "persist")
    config = scenario["config"]
    (root / "conversations").mkdir()
    store = None
    if scenario.get("setup"):
        setup_config = make_config(root, {"secret_key": config.get("secret_key") or config.get("jwt")})
        with TestClient(create_app(setup_config), raise_server_exceptions=False) as client:
            for step in scenario["setup"]:
                path, response = send(client, step, root)
                if response.status_code >= 300:
                    raise SystemExit(f"setup {step['name']}: {response.status_code} {response.text}")
        store = {
            name: {"text": entry["text"].replace(str(root), "{root}"), "mode": entry["mode"]}
            for name, entry in files(root).items()
        }

    steps = []
    with TestClient(create_app(make_config(root, config)), raise_server_exceptions=False) as client:
        before = files(root)
        for step in scenario["steps"]:
            if "write" in step:
                # A file laid down under the root (a store the API cannot
                # write as needed); nothing is answered.
                target = root / step["write"]
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_text(resolve(step["text"], root), encoding="utf-8")
                steps.append(step)
                continue
            path, response = send(client, step, root)
            after = files(root)
            out = {"name": step["name"], "method": step.get("method", "GET"), "path": step["path"]}
            if "body" in step:
                out["body"] = step["body"]
            if "auth" in step:
                out["auth"] = step["auth"]
            out["status"] = response.status_code
            out["content_type"] = response.headers.get("content-type")
            out["response"] = body_json(response.text, root)
            out["changes"] = changes(before, after, root)
            before = after
            steps.append(out)

    result = {"name": scenario["name"], "config": config, "steps": steps}
    if store is not None:
        result["store"] = store
    return result


def step(name, path, method="GET", body=None, **extra):
    out = {"name": name, "method": method, "path": path, **extra}
    if body is not None:
        out["body"] = body
    return out


def llm(model="placeholder/model", **extra):
    return {"model": model, "api_key": "sk-qa-key", **extra}


def create(name, conv, ws=None, **extra):
    body = {
        "conversation_id": "{dashed:" + conv + "}",
        "workspace": {"working_dir": "{root}/ws/" + (ws or conv)},
    }
    if not any(k in extra for k in ("agent", "agent_settings", "agent_profile_id")):
        body["agent_settings"] = {"llm": llm()}
    body.update(extra)
    return step(name, "/api/conversations", "POST", body)


A = "/api/conversations"

lifecycle = [
    create("create plain", "plain"),
    create("create plain again: reused", "plain", agent_settings={"llm": llm("other/model")}),
    create(
        "create rich",
        "rich",
        agent_settings={
            "llm": llm(
                "anthropic/claude-sonnet-4-5-20250929",
                extra_headers={"chatgpt-account-id": "acct-qa"},
                temperature=0.2,
            )
        },
        tags={"env": "qa", "team": "core"},
        max_iterations=50,
        max_budget_per_run=5.0,
        confirmation_policy={"kind": "ConfirmRisky", "threshold": "MEDIUM"},
        security_analyzer={"kind": "LLMSecurityAnalyzer"},
        secrets={"GITHUB_TOKEN": {"kind": "StaticSecret", "value": "ghp-qa-secret"}},
        stuck_detection=False,
        autotitle=False,
        user_id="qa-user",
        observability_metadata={"team": "core", "n": 3},
        observability_tags=["qa"],
        observability_span_name="qa.span",
    ),
    create(
        "create from an agent",
        "agent",
        agent={"llm": llm("openai/gpt-4o"), "tools": [{"name": "terminal"}]},
    ),
    create(
        "create with tools, context and no condenser",
        "tools",
        agent_settings={
            "llm": llm("openai/gpt-4o", usage_id="main"),
            "tools": [{"name": "file_editor"}, {"name": "task_tracker"}, {"name": "terminal"}],
            "condenser": {"enabled": False},
            "agent_context": {"system_message_suffix": "Be brief.", "load_memory": True},
            "mcp_config": {"fetch": {"command": "uvx", "args": ["mcp-server-fetch"]}},
            "tool_concurrency_limit": 2,
        },
        tool_module_qualnames={"terminal": "openhands.tools.terminal.definition"},
    ),
    create("create a child", "child", ws="plain", parent_conversation_id="{dashed:plain}"),
    step("get the parent", A + "/{plain}"),
    create("child in another workspace", "orphan", parent_conversation_id="{dashed:plain}"),
    create("child of an unknown parent", "orphan", ws="plain", parent_conversation_id="ffffffff-ffff-4fff-bfff-ffffffffffff"),
    create("its own parent", "orphan", parent_conversation_id="{dashed:orphan}"),
    step("create, empty body", A, "POST", {}),
    step("create, not an object", A, "POST", [1]),
    step("create, no agent", A, "POST", {"workspace": {"working_dir": "{root}/ws/x"}}),
    step(
        "create, two agent sources",
        A,
        "POST",
        {
            "workspace": {"working_dir": "{root}/ws/x"},
            "agent_settings": {"llm": llm()},
            "agent_profile_id": "ffffffff-ffff-4fff-bfff-ffffffffffff",
        },
    ),
    create("create, bad tags", "orphan", tags={"Env": "x"}),
    create("create, long tag value", "orphan", tags={"env": "x" * 257}),
    create("create, docker runtime", "orphan", conversation_runtime="docker"),
    create("create, zero iterations", "orphan", max_iterations=0),
    create("create, LLM without a model", "orphan", agent_settings={"llm": {"api_key": "x"}}),
    create("create, unknown agent kind", "orphan", agent_settings={"agent_kind": "nope", "llm": llm()}),
    create("create, bad span name", "orphan", observability_span_name="a b"),
    create(
        "create, launch additions without a profile",
        "orphan",
        agent_launch_additions={"selected_reasoning_effort": "low"},
    ),
    step("patch title", A + "/{plain}", "PATCH", {"title": "  Hello there  "}),
    step("patch tags", A + "/{plain}", "PATCH", {"tags": {"env": "qa", "n1": "x"}}),
    step("patch same tags", A + "/{plain}", "PATCH", {"tags": {"env": "qa", "n1": "x"}}),
    step("patch budget", A + "/{plain}", "PATCH", {"max_budget_per_run": 2.5}),
    step("patch budget off", A + "/{plain}", "PATCH", {"max_budget_per_run": None}),
    step("patch budget off again", A + "/{plain}", "PATCH", {"max_budget_per_run": None}),
    step("patch nothing", A + "/{plain}", "PATCH", {}),
    step("patch, nulls", A + "/{plain}", "PATCH", {"title": None, "tags": None}),
    step("patch, unknown field", A + "/{plain}", "PATCH", {"bogus": 1}),
    step("patch all", A + "/{dashed:child}", "PATCH", {"title": "Child", "tags": {"k": "v"}, "max_budget_per_run": 1}),
    step("patch, empty title", A + "/{plain}", "PATCH", {"title": ""}),
    step("patch, blank title", A + "/{plain}", "PATCH", {"title": "   "}),
    step("patch, long title", A + "/{plain}", "PATCH", {"title": "x" * 201}),
    step("patch, bad tag", A + "/{plain}", "PATCH", {"tags": {"A": "b"}}),
    step("patch, zero budget", A + "/{plain}", "PATCH", {"max_budget_per_run": 0}),
    step("patch, not an object", A + "/{plain}", "PATCH", [1]),
    step("patch unknown", A + "/ffffffffffffffffffffffffffffffff", "PATCH", {"title": "x"}),
    step("patch, bad id", A + "/not-a-uuid", "PATCH", {"title": ""}),
    step("get patched", A + "/{plain}"),
    step("final response", A + "/{plain}/agent_final_response"),
    step("final response, unknown", A + "/ffffffffffffffffffffffffffffffff/agent_final_response"),
    step("archive", A + "/{rich}/archive", "POST"),
    step("archive again", A + "/{rich}/archive", "POST"),
    step("get archived", A + "/{rich}"),
    step("patch archived", A + "/{rich}", "PATCH", {"title": "x"}),
    step("final response, archived", A + "/{rich}/agent_final_response"),
    create("create archived id", "rich"),
    step("archive unknown", A + "/ffffffffffffffffffffffffffffffff/archive", "POST"),
    step("archive, bad id", A + "/x/archive", "POST"),
    step("delete", A + "/{agent}", "DELETE"),
    step("delete again", A + "/{agent}", "DELETE"),
    step("delete archived", A + "/{rich}", "DELETE"),
    step("delete parent", A + "/{plain}", "DELETE"),
    step("get orphaned child", A + "/{child}"),
    step("delete unknown", A + "/ffffffffffffffffffffffffffffffff", "DELETE"),
    step("delete, bad id", A + "/x", "DELETE"),
    step("count", A + "/count"),
    step("search", A + "/search?sort_order=CREATED_AT"),
]

restart_setup = [
    create("plain", "plain"),
    create("tagged", "tagged", tags={"env": "qa"}),
    create("archived", "archived"),
    step("archive", A + "/{archived}/archive", "POST"),
    create("child", "child", ws="plain", parent_conversation_id="{dashed:plain}"),
    create("other", "other"),
]

restart = [
    step("final response", A + "/{plain}/agent_final_response"),
    step("patch title", A + "/{plain}", "PATCH", {"title": "Renamed"}),
    step("patch tags", A + "/{tagged}", "PATCH", {"tags": {"env": "prod"}}),
    step("patch budget", A + "/{tagged}", "PATCH", {"max_budget_per_run": 3}),
    create("create existing", "tagged", agent_settings={"llm": llm("other/model")}),
    create("create archived id", "archived"),
    create("a new child", "fresh", ws="plain", parent_conversation_id="{dashed:plain}"),
    step("patch archived", A + "/{archived}", "PATCH", {"title": "x"}),
    step("final response, archived", A + "/{archived}/agent_final_response"),
    step("archive child", A + "/{child}/archive", "POST"),
    step("delete archived", A + "/{archived}", "DELETE"),
    step("delete untouched", A + "/{other}", "DELETE"),
    step("delete plain", A + "/{plain}", "DELETE"),
    step("search", A + "/search?sort_order=CREATED_AT"),
]

encrypted = [
    create(
        "create with secrets",
        "secret",
        agent_settings={
            "llm": llm(),
            "agent_context": {"secrets": {"CTX_TOKEN": "ctx-value"}},
        },
        secrets={
            "GITHUB_TOKEN": {"kind": "StaticSecret", "value": "ghp-qa-secret"},
            "LOOKUP": {"kind": "LookupSecret", "url": "https://secrets.example.test/x", "headers": {"Authorization": "Bearer q"}},
        },
    ),
    step("get", A + "/{secret}"),
    step("patch tags", A + "/{secret}", "PATCH", {"tags": {"k": "v"}}),
]

auth_setup = [create("plain", "plain")]

no_key = [
    step("create, no key", A, "POST", {"workspace": {"working_dir": "x"}}, auth="none"),
    step("patch, no key", A + "/{plain}", "PATCH", {"title": "x"}, auth="none"),
    step("delete, no key", A + "/{plain}", "DELETE", auth="none"),
    step("archive, no key", A + "/{plain}/archive", "POST", auth="none"),
    step("final response, no key", A + "/{plain}/agent_final_response", auth="none"),
    step("patch, bad id, no key", A + "/x", "PATCH", {"title": ""}, auth="none"),
]

tokens = [
    step("final response, reader, not loaded", A + "/{plain}/agent_final_response", auth="read"),
    step("model router, reader, not loaded", A + "/{plain}/model_router", auth="read"),
    step("model router, reader, unknown", A + "/ffffffffffffffffffffffffffffffff/model_router", auth="read"),
    step("create, reader", A, "POST", {"workspace": {"working_dir": "x"}}, auth="read"),
    step("patch, reader", A + "/{plain}", "PATCH", {"title": "x"}, auth="read"),
    step("delete, reader", A + "/{plain}", "DELETE", auth="read"),
    step("archive, reader", A + "/{plain}/archive", "POST", auth="read"),
    {**create("create, writer", "fresh"), "auth": "write"},
    step("final response, reader, loaded", A + "/{fresh}/agent_final_response", auth="read"),
    step("model router, reader, loaded", A + "/{fresh}/model_router", auth="read"),
    step("final response, writer", A + "/{plain}/agent_final_response", auth="write"),
    step("final response, reader, now loaded", A + "/{plain}/agent_final_response", auth="read"),
    step("patch, writer", A + "/{fresh}", "PATCH", {"title": "Mine"}, auth="write"),
    step("archive, writer", A + "/{fresh}/archive", "POST", auth="write"),
    step("final response, reader, archived", A + "/{fresh}/agent_final_response", auth="read"),
    step("model router, reader, archived", A + "/{fresh}/model_router", auth="read"),
    step("model router, writer, archived", A + "/{fresh}/model_router", auth="write"),
]

# ── Launching agent profiles (`agent_profile_id`) ─────────────────────────


def write(name, target, text):
    return {"name": name, "write": target, "text": text}


def profile(name, key, **fields):
    # Written as the store saves it, so the id is fixed (a save through the
    # API mints one).
    data = {"schema_version": 4, "agent_kind": "openhands", "id": IDS[key], "name": name, "revision": 0, **fields}
    return write(f"agent profile {name}", f"persist/agent-profiles/{name}.json", json.dumps(data, indent=2))


def launch(name, conv, key, **extra):
    return create(name, conv, agent_profile_id="{dashed:" + key + "}", **extra)


P = "/api/profiles"
CONNECTIONS = json.dumps(
    {
        "schema_version": 1,
        "connections": [
            {"id": "qa-conn", "display_name": "QA", "provider": "custom", "api_key": None, "base_url": "https://conn.example.test/v1", "created_at": 1700000000, "updated_at": 1700000000},
        ],
    },
    indent=2,
)
META = {"classifier_model": "qa-llm", "classes": [{"description": "UI work", "model": "qa-llm-2"}, {"description": "other", "model": "qa-llm"}]}
CANVAS_TOOLS = [
    {
        "name": "canvas_ui",
        "description": "Show something in the Canvas UI.",
        "parameters": {"type": "object", "properties": {"view": {"type": "string", "enum": ["files", "browser"]}}, "required": ["view"], "additionalProperties": False},
    },
    {
        "name": "launch_child_conversation",
        "description": "Start a child conversation.",
        "parameters": {"type": "object", "properties": {"task": {"type": "string"}}},
        "annotations": {"readOnlyHint": False, "destructiveHint": False},
    },
    {"name": "request_secret", "description": "Ask the user for a secret."},
]

profiles = [
    step("an LLM profile", P + "/qa-llm", "POST", {"llm": {"model": "openai/gpt-4o", "api_key": "sk-qa", "temperature": 0.2}, "include_secrets": True}),
    step("another LLM profile", P + "/qa-llm-2", "POST", {"llm": {"model": "anthropic/claude-sonnet-4-5-20250929", "api_key": "sk-qa-2"}, "include_secrets": True}),
    step("an MCP server", "/api/settings/mcp/qa-mcp", "POST", {"transport": "http", "url": "https://example.invalid/mcp"}),
    step("another MCP server", "/api/settings/mcp/qa-mcp-2", "POST", {"transport": "http", "url": "https://example.invalid/mcp2"}),
    write("a provider connection", "persist/provider-connections/provider_connections.json", CONNECTIONS),
    write("an LLM profile on the connection", "persist/profiles/qa-linked.json", json.dumps({"model": "openai/qa-linked", "provider_connection_id": "qa-conn", "schema_version": 1}, indent=2)),
    write("an LLM profile on a lost connection", "persist/profiles/qa-gone.json", json.dumps({"model": "openai/qa-gone", "provider_connection_id": "qa-lost", "schema_version": 1}, indent=2)),
    write("a corrupt LLM profile", "persist/profiles/qa-corrupt.json", "{not json"),
    write("a meta-profile file", "persist/meta-profiles/qa-meta.json", json.dumps(META)),
    profile("qa-basic", "pbasic", llm_profile_ref="qa-llm"),
    profile(
        "qa-rich",
        "prich",
        llm_profile_ref="qa-llm",
        tools=[{"name": "terminal"}, {"name": "file_editor"}, {"name": "task_tool_set"}],
        mcp_server_refs=["qa-mcp"],
        secret_refs=["ALLOWED"],
        integration_refs=["github"],
        system_message_suffix="Profile suffix.",
        persona="You are the QA persona.",
        disabled_skills=["qa-skill"],
        public_skills=[],
        condenser={"condenser_kind": "no_op"},
        verification={"critic_enabled": True, "critic_threshold": 0.5},
        tool_concurrency_limit=2,
    ),
    profile("qa-avail", "pavail", llm_profile_ref="qa-llm", available_llm_profile_refs=["qa-llm-2"]),
    profile("qa-dangling", "pdangling", llm_profile_ref="qa-missing", mcp_server_refs=["qa-mcp", "qa-nope"]),
    profile("qa-nometa", "pnometa", llm_profile_ref="qa-llm", enable_classify_and_switch_llm_tool=True, meta_profile_ref="qa-meta-missing"),
    profile(
        "qa-meta",
        "pmeta",
        llm_profile_ref="qa-llm",
        enable_classify_and_switch_llm_tool=True,
        meta_profile_ref="qa-meta",
        tools=[],
        condenser={"enabled": True, "condenser_kind": "llm_summarizing", "max_size": 100, "max_tokens": None},
    ),
    write("a meta-profile routing to a missing LLM profile", "persist/meta-profiles/qa-meta-bad.json", json.dumps({"classifier_model": "qa-llm", "classes": [{"description": "x", "model": "qa-missing-2"}]})),
    profile("qa-meta-bad", "pmetabad", llm_profile_ref="qa-llm", enable_classify_and_switch_llm_tool=True, meta_profile_ref="qa-meta-bad"),
    write("agent profile qa-acp", "persist/agent-profiles/qa-acp.json", json.dumps({"schema_version": 4, "agent_kind": "acp", "id": IDS["pacp"], "name": "qa-acp", "revision": 0, "acp_server": "codex"}, indent=2)),
    profile("qa-linked", "plinked", llm_profile_ref="qa-linked", tools=[{"name": "file_editor"}]),
    profile("qa-gone", "pgone", llm_profile_ref="qa-gone"),
    profile("qa-corrupt", "pcorrupt", llm_profile_ref="qa-corrupt"),
    profile("qa-broken", "pbroken", llm_profile_ref="qa-llm", tool_concurrency_limit=0),
    # Launches.
    launch("an unknown profile", "basic", "basic"),
    launch("the basic profile", "basic", "pbasic"),
    launch("the basic profile again: reused", "basic", "pbasic"),
    step("get it", A + "/{basic}"),
    launch(
        "a profile scoping secrets, tools, MCP servers",
        "scoped",
        "prich",
        secrets={
            "ALLOWED": {"kind": "StaticSecret", "value": "yes"},
            "DENIED": {"kind": "StaticSecret", "value": "no"},
        },
    ),
    launch(
        "an LLM, an effort, a suffix and skills picked at launch",
        "picked",
        "pbasic",
        agent_launch_additions={
            "selected_llm_profile_ref": "qa-llm-2",
            "selected_reasoning_effort": "low",
            "system_message_suffix_append": "  Launch suffix.  ",
            "skills": [{"name": "launch-skill", "content": "Use the launch skill."}],
        },
    ),
    launch("the UI's llm_profile_ref", "uipick", "pbasic", agent_launch_additions={"llm_profile_ref": "qa-llm-2"}),
    launch(
        "selected and llm_profile_ref disagree",
        "orphan",
        "pbasic",
        agent_launch_additions={"selected_llm_profile_ref": "qa-llm", "llm_profile_ref": "qa-llm-2"},
    ),
    launch("an ACP profile with an LLM picked", "orphan", "pacp", agent_launch_additions={"selected_llm_profile_ref": "qa-llm"}),
    launch("an ACP profile with an effort picked", "orphan", "pacp", agent_launch_additions={"selected_reasoning_effort": "low"}),
    launch("an LLM the profile does not offer", "orphan", "pavail", agent_launch_additions={"selected_llm_profile_ref": "qa-linked"}),
    launch("dangling LLM profile and MCP server", "orphan", "pdangling"),
    launch("a dangling meta-profile", "orphan", "pnometa"),
    launch("a meta-profile", "meta", "pmeta"),
    launch("a meta-profile routing to a missing LLM profile", "orphan", "pmetabad"),
    launch("an LLM profile on a provider connection", "linked", "plinked"),
    launch("an LLM profile on a lost connection", "orphan", "pgone"),
    launch("a corrupt LLM profile", "orphan", "pcorrupt"),
    launch("an agent profile that does not load", "orphan", "pbroken"),
    launch("a profile and an agent", "orphan", "pbasic", agent={"llm": llm()}),
    launch(
        "as the UI sends it",
        "canvas",
        "pbasic",
        agent_launch_additions={"system_message_suffix_append": "Runtime services: none.", "llm_profile_ref": "qa-llm-2"},
        client_tools=CANVAS_TOOLS,
        confirmation_policy={"kind": "NeverConfirm"},
        max_iterations=500,
        stuck_detection=True,
        autotitle=True,
        title_llm_profile="qa-llm-2",
        worktree=True,
        tags={"clientsource": "canvas"},
        secrets={"GITHUB_TOKEN": {"kind": "LookupSecret", "url": "/api/settings/secrets/GITHUB_TOKEN", "description": "GitHub"}},
        user_id="qa-telemetry",
    ),
    launch("a worktree in a repository with no commit", "canvas2", "pbasic", ws="canvas", worktree=True),
    launch("a client tool named like a built-in", "orphan", "pbasic", client_tools=[{"name": "terminal", "description": "x"}]),
    launch("the same client tool twice", "orphan", "pbasic", client_tools=[{"name": "qa_tool", "description": "x"}, {"name": "qa_tool", "description": "y"}]),
    launch(
        "a client tool with another schema",
        "orphan",
        "pbasic",
        client_tools=[{"name": "canvas_ui", "description": "x", "parameters": {"type": "object", "properties": {}}}],
    ),
    launch("client tool parameters not an object", "orphan", "pbasic", client_tools=[{"name": "qa_tool", "description": "x", "parameters": {"type": "string"}}]),
    step("search", A + "/search?sort_order=CREATED_AT"),
]

KEYED = {"session_key": True}

scenarios = [
    {"name": "lifecycle", "config": KEYED, "steps": lifecycle},
    {"name": "after a restart", "config": KEYED, "setup": restart_setup, "steps": restart},
    {"name": "encrypted secrets", "config": {"session_key": True, "secret_key": True}, "steps": encrypted},
    {"name": "no key", "config": KEYED, "setup": auth_setup, "steps": no_key},
    {"name": "signed tokens", "config": {"jwt": True}, "setup": auth_setup, "steps": tokens},
    {"name": "agent profiles", "config": {"session_key": True, "secret_key": True}, "steps": profiles},
]

result = {
    "generated_from": {
        "openhands-sdk": version("openhands-sdk"),
        "openhands-agent-server": version("openhands-agent-server"),
    },
    "session_key": SESSION_KEY,
    "secret_key": SECRET_KEY,
    "ids": IDS,
    "scenarios": [run(s) for s in scenarios],
}
json.dump(result, sys.stdout, ensure_ascii=False, indent=1)
print()
sys.stdout.flush()
# The server leaves non-daemon threads behind; do not wait.
os._exit(0)
