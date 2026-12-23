"""Record the Python server's agent-profile and meta-profile routes, for actor-box tests.

Same pattern as gen_profiles_http.py: each scenario runs a fresh in-process
server (`create_app`, FastAPI's TestClient) on an empty persistence
directory, optionally seeded with files, sends its steps in order and
records each answer: status, content type and body. At the end it records
every file under the persistence directory (mode and content, as JSON when
it parses, else as text) and every entry, folders included.

Nondeterministic parts are normalized here and by the ExUnit replay alike:
every UUID becomes `<id:N>` (N counts the distinct UUIDs of the scenario
from 1, in the order they first appear in an answer, then in the files
afterwards, in path order), every Fernet token `<fernet:PLAINTEXT>`
(decrypted with the scenario's keys), the clock default
`agent_context.current_datetime` `<now>`, as is the `time` of an
auth_log.jsonl line, and a 500's random `error_id`
`<error_id>`.

Steps authenticate with `auth`: "key" (the session key, the default), "none",
"bad" (a wrong key), or "write" / "read" (a signed token with the `api` or
`api:read` scope). In a step's path or body, `$PROFILE_ID(name)` stands for
the `id` stored in `agent-profiles/<name>.json` at the time of the step.

Materializing a profile that loads (the launch preview) is not recorded:
actor-box defers it (see docs/conformance.md); its refusals are.

Run with the agent-server's venv:
  cd /tmp
  OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_agent_profiles_http.py > $ACTOR_BOX/test/fixtures/agent_profiles_http.json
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

from openhands.agent_server.api import create_app
from openhands.agent_server.config import Config
from pydantic import SecretStr

from openhands.sdk.utils.cipher import Cipher

SESSION_KEY = "qa-f21-session-key"
SECRET_KEY = "qa-f21-secret-key"
TOKEN_RE = re.compile(r"gAAAAA[A-Za-z0-9_=-]+")
NOW_RE = re.compile(r'"current_datetime": ?"[0-9T:.+-]+(Z)?"')
LOG_TIME_RE = re.compile(r'"time":"[0-9T:.+-]+"')
UUID_RE = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")
PROFILE_ID_RE = re.compile(r"\$PROFILE_ID\(([^)]*)\)")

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


class Normalizer:
    def __init__(self, cipher):
        self.cipher = cipher
        self.ids = []

    def learn(self, text):
        for match in UUID_RE.finditer(text):
            if match.group(0) not in self.ids:
                self.ids.append(match.group(0))

    def __call__(self, text):
        def plain(match):
            if self.cipher is None:
                return match.group(0)
            value = self.cipher.decrypt(match.group(0))
            return "<fernet:undecryptable>" if value is None else f"<fernet:{value.get_secret_value()}>"

        text = TOKEN_RE.sub(plain, text)
        text = NOW_RE.sub(lambda m: m.group(0).split(":", 1)[0] + ':"<now>"', text)
        text = LOG_TIME_RE.sub('"time":"<now>"', text)
        for n, known in enumerate(self.ids, 1):
            text = text.replace(known, f"<id:{n}>")
        return text


def body_json(text, normalize):
    """The normalized body, as JSON when it parses, else as text."""
    text = normalize(text)
    try:
        value = json.loads(text)
    except ValueError:
        return {"text": text}
    if isinstance(value, dict) and "error_id" in value:
        value["error_id"] = "<error_id>"
    return {"json": value}


def profile_id(persistence, name):
    return json.loads((persistence / "agent-profiles" / f"{name}.json").read_text())["id"]


def run(scenario):
    persistence = Path(tempfile.mkdtemp(prefix="qa-f21-"))
    os.environ["OH_PERSISTENCE_DIR"] = str(persistence)
    for name, content in scenario.get("files", {}).items():
        (persistence / name).parent.mkdir(parents=True, exist_ok=True)
        (persistence / name).write_text(content, encoding="utf-8")
        (persistence / name).chmod(0o600)

    config = scenario["config"]
    kwargs = {"session_api_keys": [SESSION_KEY] if config.get("session_key") else []}
    kwargs["secret_key"] = config.get("secret_key")
    if config.get("jwt"):
        kwargs["auth_public_keys"] = [
            {
                "kid": "qa-kid",
                "public_key": signing_key.as_pem(private=False).decode(),
                "issuer": "https://canvas.test",
                "audience": "agent-server",
            }
        ]
    cipher = Cipher(config["secret_key"]) if config.get("secret_key") else None
    normalize = Normalizer(cipher)

    steps = []
    with TestClient(create_app(Config(**kwargs)), raise_server_exceptions=False) as client:
        for step in scenario["steps"]:
            headers = dict(step.get("headers", {}))
            auth = step.get("auth", "key")
            if auth == "key":
                headers["X-Session-API-Key"] = SESSION_KEY
            elif auth == "bad":
                headers["X-Session-API-Key"] = "qa-f21-wrong-key"
            elif auth in ("write", "read"):
                headers["Authorization"] = "Bearer " + token("api" if auth == "write" else "api:read")
            path = PROFILE_ID_RE.sub(lambda m: profile_id(persistence, m.group(1)), step["path"])
            body = step.get("body")
            if body is not None:
                body = PROFILE_ID_RE.sub(lambda m: profile_id(persistence, m.group(1)), body)
                body = re.sub(r"\$TOKEN\(([^)]*)\)", lambda m: cipher.encrypt(SecretStr(m.group(1))), body)
                headers.setdefault("Content-Type", "application/json")
            response = client.request(step["method"], path, headers=headers, content=body)
            out = dict(step)
            out["status"] = response.status_code
            out["content_type"] = response.headers.get("content-type")
            normalize.learn(response.text)
            out["response"] = body_json(response.text, normalize)
            steps.append(out)

    paths = [p for p in sorted(persistence.rglob("*")) if p.is_file()]
    for p in paths:
        normalize.learn(p.read_text(encoding="utf-8", errors="replace"))
    files = {}
    for p in paths:
        entry = {"mode": oct(stat.S_IMODE(p.stat().st_mode))}
        entry.update(body_json(p.read_text(encoding="utf-8"), normalize))
        files[str(p.relative_to(persistence))] = entry

    return {
        "name": scenario["name"],
        "config": config,
        "files": scenario.get("files", {}),
        "steps": steps,
        "after": files,
        "entries": sorted(
            str(p.relative_to(persistence)) + ("/" if p.is_dir() else "") for p in persistence.rglob("*")
        ),
    }


def step(name, method, path, body=None, **extra):
    out = {"name": name, "method": method, "path": path}
    if body is not None:
        out["body"] = body if isinstance(body, str) else json.dumps(body)
    out.update(extra)
    return out


def get(name, path, **extra):
    return step(name, "GET", path, **extra)


def post(name, path, body=None, **extra):
    return step(name, "POST", path, body, **extra)


def delete(name, path, **extra):
    return step(name, "DELETE", path, **extra)


def patch(name, path, body=None, **extra):
    return step(name, "PATCH", path, body, **extra)


A = "/api/agent-profiles"
M = "/api/meta-profiles"
S = "/api/settings"
SECRETS = "/api/settings/secrets"
KEYED = {"session_key": True, "secret_key": SECRET_KEY}
CLIENT_ID = "0b0e5a1c-1d2e-4f3a-8b4c-5d6e7f8a9b0c"
FIXED = ["11111111-1111-4111-8111-%012d" % i for i in range(60)]
LONG = "q" + "x" * 63


def oh(name, n, **fields):
    return json.dumps({"schema_version": 4, "agent_kind": "openhands", "id": FIXED[n], "name": name, "revision": 0, "llm_profile_ref": "qa-llm", **fields})


# ── Lazy seed, save, overwrite, read, activate, rename, delete ───────────

basics = [
    get("first list seeds default", A),
    get("second list reuses it", A),
    get("the seeded default", f"{A}/default"),
    get("settings point at it", S),
    post("create", f"{A}/qa-coder", {"id": CLIENT_ID, "name": "qa-ignored", "revision": 9, "llm_profile_ref": "qa-llm", "tools": [], "mcp_server_refs": ["qa-mcp"], "secret_refs": ["QA_ALLOWED"], "system_message_suffix": "QA suffix"}),
    get("created", f"{A}/qa-coder"),
    get("list with it", A),
    post("overwrite", f"{A}/qa-coder", {"llm_profile_ref": "qa-llm-2", "revision": 0, "available_llm_profile_refs": ["qa-llm-3", "qa-llm-2", "qa-llm-3"]}),
    get("overwritten", f"{A}/qa-coder"),
    post("acp", f"{A}/qa-acp", {"agent_kind": "acp", "acp_server": "codex", "secret_refs": []}),
    get("acp read back", f"{A}/qa-acp"),
    post("all llm profiles", f"{A}/qa-all", {"llm_profile_ref": "qa-llm", "available_llm_profile_refs": "all", "sandbox": {"spec_id": "qa-spec"}, "sandbox_grouping_strategy": "qa-group", "integration_refs": ["github"], "public_skills": [], "disabled_skills": ["qa-skill"], "persona": "QA persona", "meta_profile_ref": "qa-meta", "enable_classify_and_switch_llm_tool": True, "tool_concurrency_limit": 3}),
    get("all fields read back", f"{A}/qa-all"),
    post("tools canonicalized", f"{A}/qa-tools", {"llm_profile_ref": "qa-llm", "tools": [{"name": "terminal"}, {"name": "terminal", "params": {"x": 1}}, {"name": "FinishTool"}, {"name": "finish"}, {"name": "ClassifyAndSwitchLLMTool", "params": {"a": 1}}, {"name": "finish", "params": {"response_schema": {}}}]}),
    get("tools read back", f"{A}/qa-tools"),
    post("condenser and verification", f"{A}/qa-cond", {"llm_profile_ref": "qa-llm", "condenser": {"condenser_kind": "no_op"}, "verification": {"critic_enabled": True, "critic_api_key": "ignored", "critic_threshold": 0.5}}),
    get("condenser read back", f"{A}/qa-cond"),
    post("an older schema", f"{A}/qa-v1", {"schema_version": 1, "skills": [{"name": "x"}], "llm_profile_ref": "qa-llm", "enable_sub_agents": True}),
    get("older schema read back", f"{A}/qa-v1"),
    post("v3 switches dropped", f"{A}/qa-v3", {"schema_version": 3, "llm_profile_ref": "qa-llm", "enable_switch_llm_tool": False}),
    post("a 64-character name", f"{A}/{LONG}", {"llm_profile_ref": "qa-llm"}),
    post("a .json name", f"{A}/qa-alias.json", {"name": "x", "llm_profile_ref": "qa-llm"}),
    post("a .json name again", f"{A}/qa-alias.json", {"llm_profile_ref": "qa-llm"}),
    get("alias read through its stem", f"{A}/qa-alias"),
    get("alias read through .json", f"{A}/qa-alias.json"),
    get("list everything", A),
    # Activation (pointer only) and the settings pointer.
    post("activate by id", f"{A}/$PROFILE_ID(qa-coder)/activate"),
    get("list shows the pointer", A),
    get("settings unchanged but the pointer", S),
    post("activate by name", f"{A}/qa-coder/activate"),
    post("activate unknown id", f"{A}/{FIXED[59]}/activate"),
    post("activate a 128-character id", f"{A}/{'i' * 128}/activate"),
    post("activate a 129-character id", f"{A}/{'i' * 129}/activate"),
    patch("settings pointer to a stored profile", S, {"active_agent_profile_id": "$PROFILE_ID(qa-acp)"}),
    patch("settings pointer, unknown", S, {"active_agent_profile_id": FIXED[58]}),
    patch("settings pointer cleared", S, {"active_agent_profile_id": None}),
    get("list repairs a cleared pointer", A),
    # Secrets scoped by a profile's secret_refs.
    step("secret allowed", "PUT", SECRETS, {"name": "QA_ALLOWED", "value": "a"}),
    step("secret other", "PUT", SECRETS, {"name": "QA_OTHER", "value": "b"}),
    get("secrets of qa-coder", f"{SECRETS}?agent_profile_id=$PROFILE_ID(qa-coder)"),
    get("secrets of qa-acp (none)", f"{SECRETS}?agent_profile_id=$PROFILE_ID(qa-acp)"),
    get("secrets of qa-all (all)", f"{SECRETS}?agent_profile_id=$PROFILE_ID(qa-all)"),
    get("secrets of an unknown profile", f"{SECRETS}?agent_profile_id={FIXED[57]}"),
    # Rename.
    post("activate qa-coder again", f"{A}/$PROFILE_ID(qa-coder)/activate"),
    post("rename the active profile", f"{A}/qa-coder/rename", {"new_name": "qa-coder-2"}),
    get("renamed", f"{A}/qa-coder-2"),
    get("old name gone", f"{A}/qa-coder"),
    get("pointer kept", A),
    post("rename to the same name", f"{A}/qa-coder-2/rename", {"new_name": "qa-coder-2"}),
    post("rename onto another", f"{A}/qa-coder-2/rename", {"new_name": "qa-acp"}),
    post("rename unknown", f"{A}/qa-nothing/rename", {"new_name": "qa-other"}),
    post("rename to a .json name", f"{A}/qa-all/rename", {"new_name": "qa-all-2.json"}),
    get("renamed through .json", f"{A}/qa-all-2"),
    post("rename alias to its stem", f"{A}/qa-alias.json/rename", {"new_name": "qa-alias"}),
    post("rename with a bad new name", f"{A}/qa-acp/rename", {"new_name": ".hidden"}),
    post("rename with a 65-character new name", f"{A}/qa-acp/rename", {"new_name": LONG + "x"}),
    post("rename without new_name", f"{A}/qa-acp/rename", {}),
    post("rename with a number", f"{A}/qa-acp/rename", {"new_name": 7}),
    post("rename with no body", f"{A}/qa-acp/rename"),
    post("rename with bad json", f"{A}/qa-acp/rename", "{bad"),
    post("rename a bad name", f"{A}/-bad/rename", {"new_name": "-worse"}),
    # Delete.
    delete("delete another profile", f"{A}/qa-tools"),
    get("pointer untouched", A),
    delete("delete the active profile", f"{A}/qa-coder-2"),
    get("pointer moved to default", A),
    delete("delete unknown", f"{A}/qa-nothing"),
    delete("delete a bad name", f"{A}/-bad"),
    delete("delete through .json", f"{A}/qa-alias.json"),
    delete("delete the active default", f"{A}/default"),
    get("default reseeded", A),
    get("reseeded default", f"{A}/default"),
    get("settings afterwards", S),
]

# ── Refusals ─────────────────────────────────────────────────────────────

invalid_bodies = [
    ("missing llm_profile_ref", {}),
    ("cross-kind field", {"agent_kind": "acp", "llm_profile_ref": "qa-llm"}),
    ("unknown field", {"llm_profile_ref": "qa-llm", "qa_extra": 1}),
    ("skills removed", {"llm_profile_ref": "qa-llm", "skills": []}),
    ("invalid acp_server", {"agent_kind": "acp", "acp_server": "qa-nothing"}),
    ("invalid agent_kind", {"agent_kind": "qa", "llm_profile_ref": "qa-llm"}),
    ("agent_kind null", {"agent_kind": None}),
    ("agent_kind a number", {"agent_kind": 7}),
    ("schema too new", {"schema_version": 9, "llm_profile_ref": "qa-llm"}),
    ("schema a string", {"schema_version": "4", "llm_profile_ref": "qa-llm"}),
    ("schema a bool", {"schema_version": True, "llm_profile_ref": "qa-llm"}),
    ("schema zero", {"schema_version": 0, "llm_profile_ref": "qa-llm"}),
    ("schema negative", {"schema_version": -1, "llm_profile_ref": "qa-llm"}),
    ("retired switch", {"llm_profile_ref": "qa-llm", "enable_sub_agents": True}),
    ("retired switch on acp", {"agent_kind": "acp", "enable_switch_llm_tool": True}),
    ("builtin with params", {"llm_profile_ref": "qa-llm", "tools": [{"name": "FinishTool", "params": {"a": 1}}]}),
    ("empty tool name", {"llm_profile_ref": "qa-llm", "tools": [{"name": " "}]}),
    ("tools not a list", {"llm_profile_ref": "qa-llm", "tools": "terminal"}),
    ("empty llm list", {"llm_profile_ref": "qa-llm", "available_llm_profile_refs": []}),
    ("llm list a string", {"llm_profile_ref": "qa-llm", "available_llm_profile_refs": "al"}),
    ("empty llm ref", {"llm_profile_ref": ""}),
    ("llm ref a number", {"llm_profile_ref": 5}),
    ("client id not a uuid", {"llm_profile_ref": "qa-llm", "id": "not-a-uuid"}),
    ("client id short", {"llm_profile_ref": "qa-llm", "id": "1234"}),
    ("client id bad group", {"llm_profile_ref": "qa-llm", "id": "1234567-81234-1234-1234-123456789012"}),
    ("client id a number", {"llm_profile_ref": "qa-llm", "id": 7}),
    ("negative revision", {"llm_profile_ref": "qa-llm", "revision": -1}),
    ("empty sandbox", {"llm_profile_ref": "qa-llm", "sandbox": {}}),
    ("sandbox empty spec", {"llm_profile_ref": "qa-llm", "sandbox": {"spec_id": ""}}),
    ("sandbox extra key", {"agent_kind": "acp", "sandbox": {"spec_id": "s", "x": 1}}),
    ("sandbox a string", {"llm_profile_ref": "qa-llm", "sandbox": "s"}),
    ("empty grouping strategy", {"llm_profile_ref": "qa-llm", "sandbox_grouping_strategy": ""}),
    ("grouping strategy a number", {"agent_kind": "acp", "sandbox_grouping_strategy": 1}),
    ("empty persona", {"llm_profile_ref": "qa-llm", "persona": ""}),
    ("zero concurrency", {"llm_profile_ref": "qa-llm", "tool_concurrency_limit": 0}),
    ("unknown condenser", {"llm_profile_ref": "qa-llm", "condenser": {"condenser_kind": "noop"}}),
    ("critic threshold", {"llm_profile_ref": "qa-llm", "verification": {"critic_threshold": 2}}),
    ("acp timeout zero", {"agent_kind": "acp", "acp_prompt_timeout": 0}),
    ("acp args not strings", {"agent_kind": "acp", "acp_args": [1]}),
    ("empty meta ref", {"llm_profile_ref": "qa-llm", "meta_profile_ref": ""}),
    ("many errors", {"llm_profile_ref": "", "revision": -2, "tools": 5, "qa": 1}),
]
refusals = [post(f"save: {label}", f"{A}/qa-bad", body) for label, body in invalid_bodies] + [
    post("save: a list", f"{A}/qa-bad", "[1]"),
    post("save: a string", f"{A}/qa-bad", '"x"'),
    post("save: null", f"{A}/qa-bad", "null"),
    post("save: no body", f"{A}/qa-bad"),
    post("save: bad json", f"{A}/qa-bad", "{bad"),
    post("save: a 65-character name", f"{A}/{LONG}x", {"llm_profile_ref": "qa-llm"}),
    post("save: a leading dot", f"{A}/.qa", {"llm_profile_ref": "qa-llm"}),
    post("save: a leading dash", f"{A}/-qa", {"llm_profile_ref": "qa-llm"}),
    post("save: a space", f"{A}/qa%20x", {"llm_profile_ref": "qa-llm"}),
    post("save: bad name and body", f"{A}/-qa", "[]"),
    post("save: bad name, no body", f"{A}/-qa"),
    get("get: a bad name", f"{A}/-qa"),
    get("get: unknown", f"{A}/qa-nothing"),
    get("get: unknown alias", f"{A}/qa-nothing.json"),
    post("materialize: unknown", f"{A}/qa-nothing/materialize"),
    post("materialize: unknown, empty body", f"{A}/qa-nothing/materialize", {}),
    post("materialize: unknown, null profile", f"{A}/qa-nothing/materialize", {"profile": None}),
    post("materialize: a bad name", f"{A}/-qa/materialize"),
    post("materialize: profile not an object", f"{A}/qa-nothing/materialize", {"profile": "qa"}),
    post("materialize: profile a list", f"{A}/qa-nothing/materialize", {"profile": [1]}),
    post("materialize: extra key", f"{A}/qa-nothing/materialize", {"qa_extra": 1}),
    post("materialize: body a list", f"{A}/qa-nothing/materialize", "[]"),
    post("materialize: bad json", f"{A}/qa-nothing/materialize", "{bad"),
    post("materialize: invalid draft", f"{A}/qa-nothing/materialize", {"profile": {"agent_kind": "acp", "llm_profile_ref": "qa-llm"}}),
    post("materialize: empty draft", f"{A}/qa-nothing/materialize", {"profile": {}}),
    post("materialize: draft too new", f"{A}/qa-nothing/materialize", {"profile": {"schema_version": 5}}),
    post("materialize: bad name and draft", f"{A}/-qa/materialize", {"profile": "qa"}),
    delete("delete: a 65-character name", f"{A}/{LONG}x"),
    get("nothing was stored", A),
]

# ── Seeds from the live settings ─────────────────────────────────────────

seed_from_settings = [
    patch("rich agent settings", S, {"agent_settings_diff": {
        "agent": "QAAgent",
        "tools": [{"name": "terminal"}, {"name": "file_editor"}],
        "persona": "QA persona",
        "agent_context": {"system_message_suffix": "QA suffix", "disabled_skills": ["qa-skill"]},
        "condenser": {"condenser_kind": "no_op"},
        "verification": {"critic_enabled": True, "critic_api_key": "qa-critic-key", "critic_threshold": 0.4, "critic_model_name": "qa-critic"},
        "tool_concurrency_limit": 2,
        "llm": {"model": "openai/qa-model", "api_key": "sk-qa-live"},
    }}),
    get("seed mirrors the settings and the LLM", A),
    get("the seeded profile", f"{A}/default"),
    get("the mirrored LLM profile", "/api/profiles/default", headers={"X-Expose-Secrets": "plaintext"}),
]

seed_active_llm = [
    post("an LLM profile", "/api/profiles/qa-llm", {"llm": {"model": "openai/qa", "api_key": "sk-qa"}, "include_secrets": True}),
    post("activate it", "/api/profiles/qa-llm/activate"),
    get("seed names the active LLM profile", A),
    get("the seeded profile", f"{A}/default"),
    get("no default LLM profile", "/api/profiles"),
]

seed_base_url = [
    patch("a custom endpoint", S, {"agent_settings_diff": {"llm": {"model": "openai/qa", "base_url": "http://qa.test/v1"}}}),
    get("seed mirrors a keyless custom endpoint", A),
    get("the mirrored LLM profile", "/api/profiles/default", headers={"X-Expose-Secrets": "plaintext"}),
]

# A null effort stored in settings.json stays null in the seeded LLM profile,
# and so in the live settings once that profile is activated ("low" is the
# control). A PATCH cannot store one: a null in a diff deletes the key.
def effort_settings(effort):
    llm = {"model": "openai/qa", "base_url": "http://qa.test/v1", "reasoning_effort": effort}
    return {"settings.json": json.dumps({"schema_version": 8, "agent_settings": {"schema_version": 11, "agent_kind": "openhands", "llm": llm}})}


seed_effort = [
    get("settings with a null effort", S),
    get("seed with a null effort", A),
    get("the seeded profile keeps the null", "/api/profiles/default", headers={"X-Expose-Secrets": "plaintext"}),
    step("activate the seeded profile", "POST", "/api/profiles/default/activate"),
    get("settings keep the null", S),
]
seed_effort_low = [
    get("seed with a low effort", A),
    get("the seeded profile keeps low", "/api/profiles/default", headers={"X-Expose-Secrets": "plaintext"}),
]

seed_blank_key = [
    patch("a blank key", S, {"agent_settings_diff": {"llm": {"api_key": "   "}}}),
    get("a blank key is no config", A),
    get("no LLM profile", "/api/profiles"),
]

seed_acp = [
    patch("acp settings", S, {"agent_settings_diff": {"agent_kind": "acp", "acp_server": "codex", "acp_model": "gpt-qa", "acp_command": ["npx", "-y", "qa tool"], "acp_args": ["--qa"]}}),
    get("acp seed", A),
    get("the seeded acp profile", f"{A}/default"),
    get("no LLM profile", "/api/profiles"),
]

seed_meta = [
    post("a meta-profile", f"{M}/qa-route", {"classifier_model": "qa-llm", "classes": [{"description": "ui", "model": "qa-vision"}]}),
    post("activate it", f"{M}/qa-route/activate"),
    get("seed names the meta-profile", A),
    get("the seeded profile", f"{A}/default"),
]

existing_llm_default = {
    "profiles/default.json": json.dumps({"model": "openai/qa-existing", "schema_version": 1}),
    "settings.json": json.dumps({"agent_settings": {"llm": {"model": "openai/qa", "api_key": "sk-live"}}}),
}
corrupt_llm_default = {
    "profiles/default.json": "{not json",
    "settings.json": json.dumps({"agent_settings": {"llm": {"model": "openai/qa", "api_key": "sk-live"}}}),
}

# ── The pointer repair ───────────────────────────────────────────────────

repair_files = {
    "settings.json": json.dumps({"active_agent_profile_id": FIXED[50]}),
    "agent-profiles/qa-a.json": oh("qa-a", 1),
    "agent-profiles/default.json": oh("default", 2),
}
repair = [
    get("a dangling pointer moves to default", A),
    get("settings", S),
]

repair_corrupt_default_files = {
    "settings.json": json.dumps({"active_agent_profile_id": FIXED[50]}),
    "agent-profiles/default.json": "{not json",
    "agent-profiles/qa-noid.json": json.dumps({"name": "qa-noid", "llm_profile_ref": "qa-llm"}),
    "agent-profiles/qa-b.json": oh("qa-b", 3),
    "agent-profiles/qa-c.json": oh("qa-c", 4),
}
repair_corrupt_default = [
    get("an unreadable default: the first other profile with an id", A),
    get("settings", S),
    delete("delete the active one", f"{A}/qa-b"),
    get("moves on", A),
]

# ── Broken profile files ─────────────────────────────────────────────────

broken_files = {
    "agent-profiles/qa-ok.json": oh("qa-ok", 5),
    "agent-profiles/qa-corrupt.json": "{not json",
    "agent-profiles/qa-list.json": "[1, 2]",
    "agent-profiles/qa-invalid.json": json.dumps({"id": 7, "agent_kind": "openhands", "llm_profile_ref": ""}),
    "agent-profiles/qa-newer.json": json.dumps({"schema_version": 7, "name": "qa-newer", "llm_profile_ref": "qa-llm"}),
    "agent-profiles/qa-noid.json": json.dumps({"name": "qa-noid", "llm_profile_ref": "qa-llm", "revision": "x"}),
    "agent-profiles/qa-v1.json": json.dumps({"schema_version": 1, "id": FIXED[6], "name": "default", "llm_profile_ref": "qa-llm", "tools": [], "skills": [{"name": "s"}]}),
    "agent-profiles/qa-bom.json": "\ufeff" + oh("qa-bom", 7),
    "agent-profiles/-bad-name.json": oh("-bad-name", 8),
    "agent-profiles/qa-upper.JSON": oh("qa-upper", 9),
    "agent-profiles/qa-acp.json": json.dumps({"id": FIXED[10], "agent_kind": "acp", "name": "qa-acp", "llm_profile_ref": "stray", "available_llm_profile_refs": ["x"], "mcp_server_refs": ["m"]}),
    "agent-profiles/qa-odd.json": json.dumps({"id": FIXED[11], "agent_kind": "qa-kind", "revision": "r", "llm_profile_ref": 5, "mcp_server_refs": "m"}),
    "settings.json": json.dumps({"active_agent_profile_id": FIXED[5]}),
}
broken = [
    get("list skips what it cannot read", A),
    get("a readable profile", f"{A}/qa-ok"),
    get("corrupt JSON", f"{A}/qa-corrupt"),
    get("a list", f"{A}/qa-list"),
    get("invalid", f"{A}/qa-invalid"),
    get("a newer schema", f"{A}/qa-newer"),
    get("no id", f"{A}/qa-noid"),
    get("a v1 default", f"{A}/qa-v1"),
    get("a byte-order mark", f"{A}/qa-bom"),
    get("upper-case suffix", f"{A}/qa-upper"),
    get("acp with stray refs", f"{A}/qa-acp"),
    post("rename corrupt", f"{A}/qa-corrupt/rename", {"new_name": "qa-corrupt-2"}),
    post("rename a list", f"{A}/qa-list/rename", {"new_name": "qa-list-2"}),
    post("rename invalid", f"{A}/qa-invalid/rename", {"new_name": "qa-invalid-2"}),
    post("materialize corrupt", f"{A}/qa-corrupt/materialize"),
    post("materialize invalid", f"{A}/qa-invalid-2/materialize"),
    step("a secret", "PUT", SECRETS, {"name": "QA_SECRET", "value": "s"}),
    post("activate a profile that does not load", f"{A}/{FIXED[11]}/activate"),
    get("secrets of a profile that does not load", f"{SECRETS}?agent_profile_id={FIXED[11]}"),
    get("secrets of a v1 default", f"{SECRETS}?agent_profile_id={FIXED[6]}"),
    get("secrets of an acp profile that does not load", f"{SECRETS}?agent_profile_id={FIXED[10]}"),
    post("save over corrupt", f"{A}/qa-corrupt", {"llm_profile_ref": "qa-llm"}),
    post("save over no id", f"{A}/qa-noid", {"llm_profile_ref": "qa-llm"}),
    post("save over the odd one", f"{A}/qa-odd", {"agent_kind": "acp", "secret_refs": ["QA_SECRET", "QA_NONE"]}),
    get("secrets of the saved one", f"{SECRETS}?agent_profile_id={FIXED[11]}"),
    delete("delete a list", f"{A}/qa-list-2"),
    delete("delete invalid", f"{A}/qa-invalid-2"),
    get("list afterwards", A),
]

# ── Settings that cannot be read ─────────────────────────────────────────

corrupt_settings_files = {
    "settings.json": "{not json",
    "agent-profiles/qa-ok.json": oh("qa-ok", 12),
    "meta-profiles/qa-route.json": json.dumps({"classifier_model": "qa-llm", "classes": []}),
}
corrupt_settings = [
    get("list", A),
    get("get by name reads only the profile", f"{A}/qa-ok"),
    post("activate", f"{A}/{FIXED[12]}/activate"),
    post("activate unknown", f"{A}/{FIXED[50]}/activate"),
    post("materialize stored", f"{A}/qa-ok/materialize"),
    delete("delete stored", f"{A}/qa-ok"),
    delete("delete unknown", f"{A}/qa-nothing"),
    post("save", f"{A}/qa-new", {"llm_profile_ref": "qa-llm"}),
    post("rename", f"{A}/qa-new/rename", {"new_name": "qa-new-2"}),
    get("meta list", M),
    get("meta get", f"{M}/qa-route"),
    post("meta activate", f"{M}/qa-route/activate"),
    delete("meta delete stored", f"{M}/qa-route"),
    delete("meta delete unknown", f"{M}/qa-nothing"),
]

# ── The store limit ──────────────────────────────────────────────────────

limit_files = {f"agent-profiles/qa-{i:02d}.json": oh(f"qa-{i:02d}", i) for i in range(50)}
limit_files["agent-profiles/-bad-name.json"] = oh("-bad-name", 55)
limit_files["agent-profiles/qa-upper.JSON"] = oh("qa-upper", 56)
limit = [
    get("a full store: no default seeded, the first is activated", A),
    post("a 51st", f"{A}/qa-new", {"llm_profile_ref": "qa-llm"}),
    post("overwrite at the cap", f"{A}/qa-00", {"llm_profile_ref": "qa-llm-2"}),
    delete("make room", f"{A}/qa-49"),
    post("a 50th", f"{A}/qa-new", {"llm_profile_ref": "qa-llm"}),
]

# ── ACP settings reset on deleting the active profile ───────────────────

acp_reset = [
    step("an mcp server", "POST", "/api/settings/mcp/qa-mcp", {"transport": "http", "url": "https://example.invalid/mcp"}),
    post("an acp profile", f"{A}/qa-acp", {"agent_kind": "acp", "acp_server": "codex"}),
    patch("acp settings", S, {"agent_settings_diff": {"agent_kind": "acp", "acp_server": "codex"}, "active_agent_profile_id": "$PROFILE_ID(qa-acp)"}),
    get("settings before", S),
    delete("delete the active acp profile", f"{A}/qa-acp"),
    get("settings reset to openhands, mcp kept", S),
    get("default seeded", A),
]

# ── Signed tokens ────────────────────────────────────────────────────────

readers = [
    get("reader list: nothing seeded", A, auth="read"),
    get("reader get", f"{A}/qa-nothing", auth="read"),
    post("reader save", f"{A}/qa", {"llm_profile_ref": "qa-llm"}, auth="read"),
    post("reader rename", f"{A}/qa/rename", {"new_name": "qb"}, auth="read"),
    post("reader activate", f"{A}/{FIXED[1]}/activate", auth="read"),
    post("reader materialize", f"{A}/qa/materialize", auth="read"),
    delete("reader delete", f"{A}/qa", auth="read"),
    get("reader meta list", M, auth="read"),
    get("reader meta get", f"{M}/qa", auth="read"),
    post("reader meta save", f"{M}/qa", {"classifier_model": "x", "prompt_template": "{{instance_text}}"}, auth="read"),
    post("reader meta activate", f"{M}/qa/activate", auth="read"),
    delete("reader meta delete", f"{M}/qa", auth="read"),
    get("writer list seeds", A, auth="write"),
    post("writer save", f"{A}/qa", {"llm_profile_ref": "qa-llm"}, auth="write"),
    get("reader sees them", A, auth="read"),
]

no_key = [
    get("list", A, auth="none"),
    get("get", f"{A}/qa", auth="bad"),
    post("save", f"{A}/qa", {"llm_profile_ref": "qa-llm"}, auth="none"),
    post("rename", f"{A}/qa/rename", {"new_name": "qb"}, auth="none"),
    post("activate", f"{A}/{FIXED[1]}/activate", auth="none"),
    post("materialize", f"{A}/qa/materialize", auth="none"),
    delete("delete", f"{A}/qa", auth="none"),
    get("meta list", M, auth="none"),
    get("meta get", f"{M}/qa", auth="none"),
    post("meta save", f"{M}/qa", {"classifier_model": "x"}, auth="none"),
    post("meta activate", f"{M}/qa/activate", auth="none"),
    delete("meta delete", f"{M}/qa", auth="bad"),
]

no_cipher = [
    patch("a live key", S, {"agent_settings_diff": {"llm": {"model": "openai/qa", "api_key": "sk-plain"}}}),
    get("seed without a cipher", A),
    get("the mirrored LLM profile", "/api/profiles/default", headers={"X-Expose-Secrets": "plaintext"}),
]

# ── Meta-profiles ────────────────────────────────────────────────────────

ROUTE = {"classifier_model": "qa-llm", "classes": [{"description": "UI work", "model": "qa-vision"}, {"description": "other", "model": "qa-llm"}]}
DIRECT = {"classifier_model": "qa-llm", "prompt_template": "Pick: {{ instance_text }} from {{ model_table }}", "model_table": "a | b"}
meta = [
    get("empty list", M),
    post("save classes", f"{M}/qa-route", ROUTE),
    post("save direct", f"{M}/qa-direct", DIRECT),
    post("save with extra fields", f"{M}/qa-extra", {**ROUTE, "qa": 1, "classes": [{"description": "d", "model": "m", "x": 2}]}),
    get("get classes", f"{M}/qa-route"),
    get("get direct", f"{M}/qa-direct"),
    get("get through .json", f"{M}/qa-route.json"),
    get("get extra", f"{M}/qa-extra"),
    get("list", M),
    post("overwrite", f"{M}/qa-route", {**ROUTE, "classes": ROUTE["classes"][:1]}),
    post("save through .json", f"{M}/qa-alias.json", DIRECT),
    get("list after", M),
    post("nothing to route", f"{M}/qa-bad", {"classifier_model": "qa-llm"}),
    post("empty classes", f"{M}/qa-bad", {"classifier_model": "qa-llm", "classes": []}),
    post("template without instance_text", f"{M}/qa-bad", {"classifier_model": "qa-llm", "prompt_template": "pick"}),
    post("template and classes", f"{M}/qa-bad", {**ROUTE, "prompt_template": "{{instance_text}}"}),
    post("no classifier", f"{M}/qa-bad", {"classes": ROUTE["classes"]}),
    post("class without a model", f"{M}/qa-bad", {"classifier_model": "qa-llm", "classes": [{"description": "d"}]}),
    post("classes not a list", f"{M}/qa-bad", {"classifier_model": "qa-llm", "classes": {"a": 1}}),
    post("classifier a number", f"{M}/qa-bad", {"classifier_model": 3, "prompt_template": "{{instance_text}}"}),
    post("a list body", f"{M}/qa-bad", "[1]"),
    post("no body", f"{M}/qa-bad"),
    post("bad json", f"{M}/qa-bad", "{bad"),
    post("a bad name", f"{M}/-qa", ROUTE),
    post("a 65-character name", f"{M}/{LONG}x", ROUTE),
    post("a 64-character name", f"{M}/{LONG}", DIRECT),
    get("get a bad name", f"{M}/.qa"),
    get("get unknown", f"{M}/qa-nothing"),
    post("activate unknown", f"{M}/qa-nothing/activate"),
    post("activate", f"{M}/qa-route/activate"),
    get("settings show it", S),
    get("list shows it", M),
    patch("settings pointer to another", S, {"active_meta_profile": "qa-direct"}),
    get("settings after the pointer", S),
    patch("settings pointer to a missing one", S, {"active_meta_profile": "qa-nothing"}),
    post("activate through .json", f"{M}/qa-direct.json/activate"),
    get("list after the alias", M),
    delete("delete another", f"{M}/qa-extra"),
    get("pointer kept", M),
    delete("delete the active one", f"{M}/qa-direct"),
    delete("delete unknown", f"{M}/qa-nothing"),
    delete("delete a bad name", f"{M}/-qa"),
    post("activate qa-route again", f"{M}/qa-route/activate"),
    delete("delete through .json", f"{M}/qa-route.json"),
    get("pointer after .json delete", S),
    post("activate the alias", f"{M}/qa-alias/activate"),
    patch("switch to acp", S, {"agent_settings_diff": {"agent_kind": "acp"}}),
    get("acp drops the pointer", M),
    post("activate under acp", f"{M}/qa-alias/activate"),
    get("settings under acp", S),
    get("final list", M),
]

broken_meta_files = {
    "meta-profiles/qa-ok.json": json.dumps(ROUTE),
    "meta-profiles/qa-corrupt.json": "{not json",
    "meta-profiles/qa-list.json": "[]",
    "meta-profiles/qa-invalid.json": json.dumps({"classifier_model": 5, "classes": [{"description": "d"}]}),
    "meta-profiles/qa-template.json": json.dumps({"classifier_model": "x", "prompt_template": "no"}),
    "meta-profiles/qa-empty.json": json.dumps({"classifier_model": "x"}),
    "meta-profiles/qa-odd.json": json.dumps({"classes": "abc", "classifier_model": ["x"]}),
    "meta-profiles/qa-bom.json": "\ufeff" + json.dumps(ROUTE),
    "meta-profiles/-bad.json": json.dumps(ROUTE),
    "meta-profiles/qa-upper.JSON": json.dumps(ROUTE),
}
broken_meta = [
    get("list skips what it cannot read", M),
    get("corrupt", f"{M}/qa-corrupt"),
    get("a list", f"{M}/qa-list"),
    get("invalid", f"{M}/qa-invalid"),
    get("bad template", f"{M}/qa-template"),
    get("nothing to route still loads", f"{M}/qa-empty"),
    get("a byte-order mark", f"{M}/qa-bom"),
    post("activate corrupt", f"{M}/qa-corrupt/activate"),
    post("activate nothing to route", f"{M}/qa-empty/activate"),
    patch("settings pointer to a corrupt one", S, {"active_meta_profile": "qa-corrupt"}),
    patch("settings pointer to an invalid one", S, {"active_meta_profile": "qa-invalid"}),
    delete("delete corrupt", f"{M}/qa-corrupt"),
    get("list after", M),
    delete("delete invalid", f"{M}/qa-invalid"),
    get("list still refused", M),
    delete("delete the odd one", f"{M}/qa-odd"),
    get("list now", M),
]

meta_limit_files = {f"meta-profiles/qa-{i:02d}.json": json.dumps(DIRECT) for i in range(50)}
meta_limit_files["meta-profiles/-bad.json"] = json.dumps(DIRECT)
meta_limit = [
    post("a 51st", f"{M}/qa-new", DIRECT),
    post("overwrite at the cap", f"{M}/qa-00", ROUTE),
    delete("make room", f"{M}/qa-49"),
    post("a 50th", f"{M}/qa-new", DIRECT),
]

scenarios = [
    {"name": "basics", "config": KEYED, "steps": basics},
    {"name": "refusals", "config": KEYED, "steps": refusals},
    {"name": "seed from live settings", "config": KEYED, "steps": seed_from_settings},
    {"name": "seed names the active LLM profile", "config": KEYED, "steps": seed_active_llm},
    {"name": "seed with a custom endpoint", "config": KEYED, "steps": seed_base_url},
    {"name": "seed keeps a null effort", "config": KEYED, "files": effort_settings(None), "steps": seed_effort},
    {"name": "seed keeps a low effort", "config": KEYED, "files": effort_settings("low"), "steps": seed_effort_low},
    {"name": "seed with a blank key", "config": KEYED, "steps": seed_blank_key},
    {"name": "seed from ACP settings", "config": KEYED, "steps": seed_acp},
    {"name": "seed with a meta-profile", "config": KEYED, "steps": seed_meta},
    {"name": "seed keeps an existing default LLM profile", "config": KEYED, "files": existing_llm_default, "steps": [get("list", A), get("default", f"{A}/default")]},
    {"name": "seed keeps a corrupt default LLM profile", "config": KEYED, "files": corrupt_llm_default, "steps": [get("list", A), get("default", f"{A}/default")]},
    {"name": "pointer repair", "config": KEYED, "files": repair_files, "steps": repair},
    {"name": "pointer repair, unreadable default", "config": KEYED, "files": repair_corrupt_default_files, "steps": repair_corrupt_default},
    {"name": "broken profile files", "config": KEYED, "files": broken_files, "steps": broken},
    {"name": "unreadable settings", "config": KEYED, "files": corrupt_settings_files, "steps": corrupt_settings},
    {
        "name": "unreadable settings, signed tokens",
        "config": {"jwt": True, "secret_key": SECRET_KEY},
        "files": corrupt_settings_files,
        "steps": [get("reader list", A, auth="read"), get("reader meta list", M, auth="read"), get("writer list", A, auth="write")],
    },
    {"name": "limit", "config": KEYED, "files": limit_files, "steps": limit},
    {"name": "acp reset on delete", "config": KEYED, "steps": acp_reset},
    {"name": "signed tokens", "config": {"jwt": True, "secret_key": SECRET_KEY}, "steps": readers},
    {"name": "no key", "config": KEYED, "steps": no_key},
    {"name": "no cipher, open", "config": {"session_key": False, "secret_key": None}, "steps": no_cipher},
    {"name": "meta-profiles", "config": KEYED, "steps": meta},
    {"name": "broken meta-profile files", "config": KEYED, "files": broken_meta_files, "steps": broken_meta},
    {"name": "meta-profile limit", "config": KEYED, "files": meta_limit_files, "steps": meta_limit},
]

only = os.environ.get("QA_ONLY")
result = {
    "generated_from": {
        "openhands-sdk": version("openhands-sdk"),
        "openhands-agent-server": version("openhands-agent-server"),
    },
    "session_key": SESSION_KEY,
    "scenarios": [run(s) for s in scenarios if not only or only in s["name"]],
}
json.dump(result, sys.stdout, ensure_ascii=False, indent=1)
print()
sys.stdout.flush()
# The server leaves non-daemon threads (tool preload) behind; do not wait.
os._exit(0)
