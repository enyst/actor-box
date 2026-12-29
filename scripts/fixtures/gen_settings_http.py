"""Record the Python server's settings, secrets and experimental-feature routes, for actor-box tests.

Each scenario runs a fresh in-process server (`create_app`, FastAPI's
TestClient) on an empty persistence directory, optionally seeded with files,
sends its steps in order and records each answer: status, content type and
body. At the end it records `settings.json` and `secrets.json` as JSON (or
raw text when they do not parse), with their file modes, and every entry
of the persistence directory.

Nondeterministic parts are normalized here and by the ExUnit replay alike:
every Fernet token becomes `<fernet:PLAINTEXT>` (decrypted with the
scenario's key), the clock default `agent_context.current_datetime` becomes
`<now>`, and a 500's random `error_id` becomes `<error_id>`.

Steps authenticate with `auth`: "key" (the session key, the default), "none",
"bad" (a wrong key), or "write" / "read" (a signed token with the `api` or
`api:read` scope; each side signs its own, the token itself never shows in an
answer). A step whose `body_file` is set must answer exactly the bytes of that
file (priv/python/...), and records no body.

Run with the agent-server's venv:
  cd /tmp
  OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_settings_http.py $ACTOR_BOX > $ACTOR_BOX/test/fixtures/settings_http.json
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

ACTOR_BOX = Path(sys.argv[1])
SESSION_KEY = "qa-f18-session-key"
SECRET_KEY = "qa-f18-secret-key"
LLM_KEY = "qa-f18-llm-key-5b1e7d"
TOKEN_RE = re.compile(r"gAAAAA[A-Za-z0-9_=-]+")
NOW_RE = re.compile(r'"current_datetime": ?"[0-9T:.-]+Z"')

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


def normalize(text, cipher):
    def plain(match):
        if cipher is None:
            return match.group(0)
        value = cipher.decrypt(match.group(0))
        return "<fernet:undecryptable>" if value is None else f"<fernet:{value.get_secret_value()}>"

    text = TOKEN_RE.sub(plain, text)
    text = NOW_RE.sub(lambda m: m.group(0).split(":", 1)[0] + ':"<now>"', text)
    return text


def body_json(text, cipher):
    """The normalized body, as JSON when it parses, else as text."""
    text = normalize(text, cipher)
    try:
        value = json.loads(text)
    except ValueError:
        return {"text": text}
    if isinstance(value, dict) and "error_id" in value:
        value["error_id"] = "<error_id>"
    return {"json": value}


def record_file(path, cipher):
    if not path.exists():
        return None
    mode = stat.S_IMODE(path.stat().st_mode)
    entry = {"mode": oct(mode)}
    entry.update(body_json(path.read_text(encoding="utf-8"), cipher))
    return entry


def run(scenario):
    persistence = Path(tempfile.mkdtemp(prefix="qa-f18-"))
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
    if config.get("egress_socket"):
        os.environ["OH_EGRESS_SOCKET"] = config["egress_socket"]
    else:
        os.environ.pop("OH_EGRESS_SOCKET", None)

    steps = []
    with TestClient(create_app(Config(**kwargs)), raise_server_exceptions=False) as client:
        for step in scenario["steps"]:
            headers = dict(step.get("headers", {}))
            auth = step.get("auth", "key")
            if auth == "key":
                headers["X-Session-API-Key"] = SESSION_KEY
            elif auth == "bad":
                headers["X-Session-API-Key"] = "qa-f18-wrong-key"
            elif auth in ("write", "read"):
                headers["Authorization"] = "Bearer " + token("api" if auth == "write" else "api:read")
            body = step.get("body")
            if body is not None:
                body = body.replace("$TOKEN(", "\0").split("\0")
                body = body[0] + "".join(
                    cipher.encrypt(SecretStr(part.split(")", 1)[0])) + part.split(")", 1)[1] for part in body[1:]
                )
                headers.setdefault("Content-Type", "application/json")
            response = client.request(step["method"], step["path"], headers=headers, content=body)
            out = {k: v for k, v in step.items()}
            out["status"] = response.status_code
            out["content_type"] = response.headers.get("content-type")
            if "body_file" in step:
                expected = (ACTOR_BOX / step["body_file"]).read_bytes()
                assert response.content == expected, f"{step['name']}: differs from {step['body_file']}"
            else:
                out.update({"response": body_json(response.text, cipher)})
            steps.append(out)

    return {
        "name": scenario["name"],
        "config": config,
        "files": scenario.get("files", {}),
        "steps": steps,
        "after": {
            name: record_file(persistence / name, cipher)
            for name in ("settings.json", "secrets.json")
        },
        # What the routes created in the persistence directory, folders too.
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


def patch(name, body, **extra):
    return step(name, "PATCH", "/api/settings", body, **extra)


def get(name, **extra):
    return step(name, "GET", "/api/settings", **extra)


def expose(mode):
    return {"headers": {"X-Expose-Secrets": mode}}


MCP = "/api/settings/mcp"
EXPERIMENTAL = "/api/settings/experimental"
SECRETS = "/api/settings/secrets"
UUID = "0b0e1c4e-6d55-4a0f-9a59-3c7a4c1f2b10"

with_cipher = [
    get("defaults"),
    step("agent schema", "GET", "/api/settings/agent-schema", body_file="priv/python/agent_settings_schema.json"),
    step(
        "conversation schema",
        "GET",
        "/api/settings/conversation-schema",
        body_file="priv/python/conversation_settings_schema.json",
    ),
    get("no key", auth="none"),
    get("wrong key with plaintext", auth="bad", **expose("plaintext")),
    patch("empty diff", {}),
    patch("unknown keys only", {"qa_unknown": 1}),
    patch("only nulls", {"agent_settings_diff": None, "misc_settings_diff": None}),
    patch("not an object", []),
    patch("diff not a dict", {"agent_settings_diff": 5, "misc_settings_diff": "x"}),
    patch("bad profile name", {"active_profile": "bad name!"}),
    patch("bad agent profile id", {"active_agent_profile_id": "not-a-uuid"}),
    patch("bad meta profile type", {"active_meta_profile": 7}),
    patch("invalid json", "{bad"),
    patch(
        "set llm",
        {"agent_settings_diff": {"llm": {"model": "openai/qa-f18-model", "api_key": LLM_KEY}}},
        **expose("plaintext"),
    ),
    get("redacted"),
    get("plaintext", **expose("plaintext")),
    get("encrypted", **expose("encrypted")),
    get("legacy true", **expose("true")),
    get("mixed case padded", **expose("  PlainText ")),
    get("invalid expose", **expose("yes please")),
    get("blank expose", **expose("   ")),
    patch("round trip encrypted", {"agent_settings_diff": {"llm": {"api_key": f"$TOKEN({LLM_KEY}-2)"}}}),
    get("after round trip", **expose("plaintext")),
    patch("sparse temperature", {"agent_settings_diff": {"llm": {"temperature": 0.4}}}),
    patch("unset temperature", {"agent_settings_diff": {"llm": {"temperature": None}}}),
    patch("invalid temperature", {"agent_settings_diff": {"llm": {"temperature": "hot", "api_key": "leak-me"}}}),
    patch("invalid agent kind", {"agent_settings_diff": {"agent_kind": "robot"}}),
    get("after invalid", **expose("plaintext")),
    patch("conversation max iterations", {"conversation_settings_diff": {"max_iterations": 42}}),
    patch("conversation null", {"conversation_settings_diff": {"max_iterations": None}}),
    patch("conversation out of range", {"conversation_settings_diff": {"max_iterations": 0}}),
    patch("conversation confirmation", {"conversation_settings_diff": {"confirmation_mode": True}}),
    patch("misc set", {"misc_settings_diff": {"ui": {"theme": "dark", "tabs": [1, 2], "keep": True}, "top": 1}}),
    patch("misc merge", {"misc_settings_diff": {"ui": {"theme": None, "tabs": [3]}, "top": None, "new": {"a": None}}}),
    patch(
        "mcp via diff",
        {
            "agent_settings_diff": {
                "mcp_config": {
                    "svc": {"url": "https://mcp.example/x", "headers": {"X-A": "1", "X-Old": "2"}}
                }
            }
        },
    ),
    patch("mcp header delete", {"agent_settings_diff": {"mcp_config": {"svc": {"headers": {"X-Old": None}}}}}),
    get("mcp plaintext", **expose("plaintext")),
    step("mcp create", "POST", f"{MCP}/fs", {"command": "npx", "args": ["-y", "qa-fs"], "env": {"QA_TOKEN": "t1"}}),
    step("mcp create again", "POST", f"{MCP}/fs", {"command": "other"}),
    step("mcp create invalid", "POST", f"{MCP}/bad", {"transport": "carrier-pigeon", "timeout": "x"}),
    step("mcp create not object", "POST", f"{MCP}/bad", "[1]"),
    step("mcp patch", "PATCH", f"{MCP}/fs", {"enabled": False, "env": {"QA_TOKEN": None, "QA_NEW": "n1"}}),
    step("mcp patch missing", "PATCH", f"{MCP}/nope", {"enabled": False}),
    step("mcp patch extra key", "PATCH", f"{MCP}/fs", {"bogus": 1}),
    step("mcp patch empty url", "PATCH", f"{MCP}/fs", {"url": ""}),
    get("mcp after patch", **expose("plaintext")),
    step("mcp delete", "DELETE", f"{MCP}/fs"),
    step("mcp delete again", "DELETE", f"{MCP}/fs"),
    patch("unknown llm profile", {"active_profile": "qa-missing"}),
    patch("unknown llm profile with llm diff", {"active_profile": "qa-missing", "agent_settings_diff": {"llm": {"temperature": 0.2}}}),
    patch("unknown agent profile", {"active_agent_profile_id": UUID}),
    patch("unknown meta profile", {"active_meta_profile": "qa-missing"}),
    patch("clear pointers", {"active_profile": None, "active_agent_profile_id": None, "active_meta_profile": None}),
    patch("switch to acp", {"agent_settings_diff": {"agent_kind": "acp", "agent_context": {"load_memory": True}}}),
    get("acp plaintext", **expose("plaintext")),
    patch("switch back", {"agent_settings_diff": {"agent_kind": "openhands"}}),
    patch("clear key with placeholder", {"agent_settings_diff": {"llm": {"api_key": "**********"}}}),
    get("after clear", **expose("plaintext")),
    step("secrets empty", "GET", SECRETS),
    step("secret put", "PUT", SECRETS, {"name": "QA_F18_TOKEN", "value": "qa-f18-secret-value", "description": "qa token"}),
    step("secret put no description", "PUT", SECRETS, {"name": "QA_F18_OTHER", "value": "other"}),
    step("secrets list", "GET", SECRETS),
    step("secret value", "GET", f"{SECRETS}/QA_F18_TOKEN"),
    step("secret overwrite", "PUT", SECRETS, {"name": "QA_F18_TOKEN", "value": "qa-f18-second", "description": None}),
    step("secret value after overwrite", "GET", f"{SECRETS}/QA_F18_TOKEN"),
    step("secret bad name get", "GET", f"{SECRETS}/1bad"),
    step("secret 64 chars", "GET", f"{SECRETS}/{'A' * 64}"),
    step("secret 65 chars", "GET", f"{SECRETS}/{'A' * 65}"),
    step("secret bad name put", "PUT", SECRETS, {"name": "bad-name", "value": "x"}),
    step("secret bad name delete", "DELETE", f"{SECRETS}/bad-name"),
    step("secret put no value", "PUT", SECRETS, {"name": "QA_F18_X"}),
    step("secret put empty value", "PUT", SECRETS, {"name": "QA_F18_TOKEN", "value": ""}),
    step("secret put blank value", "PUT", SECRETS, {"name": "QA_F18_TOKEN", "value": "   "}),
    step("secret put placeholder", "PUT", SECRETS, {"name": "QA_F18_TOKEN", "value": "**********"}),
    step("secret put wrong types", "PUT", SECRETS, {"name": 5, "value": 6, "description": 7}),
    step("secret put bad name and empty value", "PUT", SECRETS, {"name": "9", "value": ""}),
    step("secret value unchanged", "GET", f"{SECRETS}/QA_F18_TOKEN"),
    step("secrets list by unknown profile", "GET", f"{SECRETS}?agent_profile_id={UUID}"),
    step("secret delete", "DELETE", f"{SECRETS}/QA_F18_OTHER"),
    step("secret get deleted", "GET", f"{SECRETS}/QA_F18_OTHER"),
    step("secret delete again", "DELETE", f"{SECRETS}/QA_F18_OTHER"),
    step("secret unknown", "GET", f"{SECRETS}/QA_F18_NEVER"),
    step("secrets no key", "GET", SECRETS, auth="none"),
    step("secret value wrong key", "GET", f"{SECRETS}/QA_F18_TOKEN", auth="bad"),
    step("experimental list", "GET", EXPERIMENTAL),
    step("experimental on", "PATCH", f"{EXPERIMENTAL}/factories", {"enabled": True}),
    step("experimental lax bool", "PATCH", f"{EXPERIMENTAL}/inbox", {"enabled": "yes"}),
    step("experimental off", "PATCH", f"{EXPERIMENTAL}/inbox", {"enabled": 0}),
    step("experimental unknown", "PATCH", f"{EXPERIMENTAL}/qa_unknown", {"enabled": True}),
    step("experimental retired", "PATCH", f"{EXPERIMENTAL}/conversation_reactions", {"enabled": True}),
    step("experimental bad body", "PATCH", f"{EXPERIMENTAL}/qa_unknown", {"enabled": "maybe"}),
    step("experimental no body", "PATCH", f"{EXPERIMENTAL}/factories"),
    step("experimental list after", "GET", EXPERIMENTAL),
    get("final", **expose("plaintext")),
]

no_cipher = [
    get("defaults"),
    get("encrypted without cipher", **expose("encrypted")),
    get("legacy true without cipher", **expose("true")),
    patch("set llm", {"agent_settings_diff": {"llm": {"model": "openai/qa-f18-model", "api_key": LLM_KEY}}}),
    get("encrypted with a key set", **expose("encrypted")),
    get("plaintext", **expose("plaintext")),
    get("redacted"),
    patch("token-looking key", {"agent_settings_diff": {"llm": {"api_key": "gAAAAAnot-a-token"}}}),
    get("token-looking plaintext", **expose("plaintext")),
    step("secret put", "PUT", SECRETS, {"name": "QA_F18_TOKEN", "value": "qa-f18-secret-value"}),
    step("secret value", "GET", f"{SECRETS}/QA_F18_TOKEN"),
]

jwt_roles = [
    patch(
        "write token sets headers",
        {
            "agent_settings_diff": {
                "llm": {"model": "openai/qa-f18-model", "api_key": LLM_KEY, "extra_headers": {"chatgpt-account-id": "acct-1"}},
                "mcp_config": {"svc": {"url": "https://mcp.example/x", "headers": {"X-A": "1"}}},
            }
        },
        auth="write",
    ),
    get("write token reads headers", auth="write"),
    get("read token loses llm headers", auth="read"),
    get("read token with expose", auth="read", **expose("plaintext")),
    get("read token with blank expose", auth="read", **expose(" ")),
    patch("read token cannot patch", {"misc_settings_diff": {"a": 1}}, auth="read"),
    step("read token experimental list", "GET", EXPERIMENTAL, auth="read"),
    step("read token experimental switch", "PATCH", f"{EXPERIMENTAL}/inbox", {"enabled": True}, auth="read"),
    step("read token agent schema", "GET", "/api/settings/agent-schema", auth="read", body_file="priv/python/agent_settings_schema.json"),
    step("read token lists secrets", "GET", SECRETS, auth="read"),
    step("read token secret value", "GET", f"{SECRETS}/QA_F18_TOKEN", auth="read"),
    step("read token mcp create", "POST", f"{MCP}/x", {"url": "https://mcp.example/y"}, auth="read"),
    step("write token secret put", "PUT", SECRETS, {"name": "QA_F18_TOKEN", "value": "v"}, auth="write"),
    step("write token secret value", "GET", f"{SECRETS}/QA_F18_TOKEN", auth="write"),
]

corrupted = [
    get("corrupted settings"),
    patch("patch corrupted settings", {"misc_settings_diff": {"a": 1}}),
    step("mcp create on corrupted", "POST", f"{MCP}/x", {"url": "https://mcp.example/y"}),
    step("secrets list corrupted", "GET", SECRETS),
    step("secret get corrupted", "GET", f"{SECRETS}/QA_F18_TOKEN"),
    step("secret put corrupted", "PUT", SECRETS, {"name": "QA_F18_TOKEN", "value": "v"}),
    step("secret delete corrupted", "DELETE", f"{SECRETS}/QA_F18_TOKEN"),
    step("experimental list corrupted", "GET", EXPERIMENTAL),
    step("experimental switch corrupted", "PATCH", f"{EXPERIMENTAL}/projects", {"enabled": True}),
    step("retired switch on corrupted", "PATCH", f"{EXPERIMENTAL}/conversation_reactions", {"enabled": True}),
]

wrong_shape = [
    get("settings of the wrong shape"),
    patch("patch settings of the wrong shape", {"misc_settings_diff": {"a": 1}}),
    step("secrets of the wrong shape", "GET", SECRETS),
    step("secret put on wrong shape", "PUT", SECRETS, {"name": "QA_F18_TOKEN", "value": "v"}),
    step("experimental list on wrong shape", "GET", EXPERIMENTAL),
]

other_key = Cipher("qa-f18-other-key")
other_key_settings = json.dumps(
    {
        "schema_version": 8,
        "agent_settings": {
            "schema_version": 11,
            "agent_kind": "openhands",
            "llm": {"model": "openai/qa", "api_key": other_key.encrypt(SecretStr("old-key"))},
        },
        "misc_settings": {"kept": True},
    }
)
other_key_secrets = json.dumps(
    {
        "custom_secrets": {
            "QA_F18_TOKEN": {"name": "QA_F18_TOKEN", "secret": other_key.encrypt(SecretStr("old")), "description": "d"},
            "QA_F18_PLAIN": {"name": "QA_F18_PLAIN", "secret": "plain-value", "description": None},
            "QA_F18_STR": "bare-string",
        }
    }
)
lost_key = [
    get("settings under a lost key", **expose("plaintext")),
    patch("patch under a lost key", {"misc_settings_diff": {"a": 1}}),
    step("secrets under a lost key", "GET", SECRETS),
    step("undecryptable secret", "GET", f"{SECRETS}/QA_F18_TOKEN"),
    step("plain secret", "GET", f"{SECRETS}/QA_F18_PLAIN"),
    step("bare string secret", "GET", f"{SECRETS}/QA_F18_STR"),
    step("secret put under a lost key", "PUT", SECRETS, {"name": "QA_F18_NEW", "value": "v"}),
]

plain_files = [
    get("plaintext file read", **expose("plaintext")),
    step("secrets list from a plaintext file", "GET", SECRETS),
    step("secret from a plaintext file", "GET", f"{SECRETS}/QA_F18_PLAIN"),
    step("secret put re-encrypts the file", "PUT", SECRETS, {"name": "QA_F18_NEW", "value": "v"}),
    patch("patch re-encrypts settings", {"misc_settings_diff": {"b": 2}}),
]
plain_settings = json.dumps(
    {"agent_settings": {"llm": {"model": "openai/qa", "api_key": "plain-llm-key"}}, "misc_settings": {"kept": True}}
)
plain_secrets = json.dumps(
    {"custom_secrets": {"QA_F18_PLAIN": {"secret": "plain-value", "description": "kept"}, "QA_F18_EMPTY": {"secret": ""}}}
)

# Stored agent profiles the id lookup must skip or pass over: name_for_id
# answers None unless a well-named, readable JSON object carries the id.
OTHER_UUID = "5d1f0b7e-2c3a-4e8b-9f6d-7a1b2c3d4e5f"
stored_profiles = {
    "agent-profiles/qa-other.json": json.dumps({"id": OTHER_UUID, "name": "qa-other", "agent_kind": "openhands"}),
    "agent-profiles/-bad-name.json": json.dumps({"id": UUID}),
    "agent-profiles/qa-corrupt.json": "{not json",
    "agent-profiles/qa-list.json": json.dumps([UUID]),
    "agent-profiles/qa-bom.json": "\ufeff" + json.dumps({"id": UUID}),
    "agent-profiles/qa-upper.json": json.dumps({"id": UUID.upper()}),
    "agent-profiles/qa-number.json": json.dumps({"id": 7}),
}
stored_profile_steps = [
    patch("unknown agent profile among stored ones", {"active_agent_profile_id": UUID}),
    step("secrets list by an unknown profile among stored ones", "GET", f"{SECRETS}?agent_profile_id={UUID}"),
    step("a secret", "PUT", SECRETS, {"name": "QA_F18_SCOPED", "value": "v"}),
    patch("a stored agent profile", {"active_agent_profile_id": OTHER_UUID}),
    get("the pointer is set"),
    step("secrets list by a profile that does not load", "GET", f"{SECRETS}?agent_profile_id={OTHER_UUID}"),
    step("secrets list by a number id", "GET", f"{SECRETS}?agent_profile_id=7"),
    patch("an upper-case id", {"active_agent_profile_id": UUID.upper()}),
    patch("clear the pointer", {"active_agent_profile_id": None}),
]

# A stored LLM profile that PATCH /api/settings activates (`active_profile`):
# its LLM becomes agent_settings.llm unless the diff carries an llm, or the
# agent settings are ACP; a profile under a lost key is refused (409).
stored_llm_profiles = {
    "profiles/qa-stored.json": json.dumps(
        {"model": "openai/qa-stored", "api_key": "qa-stored-key", "temperature": 0.3, "schema_version": 1}
    ),
    "profiles/qa-lost.json": json.dumps(
        {"model": "openai/qa-lost", "api_key": other_key.encrypt(SecretStr("lost")), "schema_version": 1}
    ),
}
stored_llm_profile_steps = [
    patch("activate a stored llm profile", {"active_profile": "qa-stored"}),
    get("stored profile applied", **expose("plaintext")),
    patch("an llm diff wins over the profile", {"active_profile": "qa-stored", "agent_settings_diff": {"llm": {"model": "openai/qa-diff"}}}),
    patch("activate through the alias", {"active_profile": "qa-stored.json"}),
    get("alias applied", **expose("plaintext")),
    patch("a profile under a lost key", {"active_profile": "qa-lost"}),
    patch("switch to acp", {"agent_settings_diff": {"agent_kind": "acp"}}),
    patch("activate under acp", {"active_profile": "qa-stored"}),
    get("acp keeps no llm", **expose("plaintext")),
]

# The opt-in credential gate (99d282b): references to a gate slot, never
# handed to a direct reader, never mixed with ordinary values.
REF = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQ"  # 43 base64url characters
GH = "gate:v1:GITHUB_TOKEN:" + REF
GH2 = "gate:v1:GITHUB_TOKEN:" + REF[::-1]
protected_steps = [
    step("a GitHub reference", "PUT", SECRETS, {"name": "GITHUB_TOKEN", "value": GH, "description": "gate"}),
    step("an ordinary secret", "PUT", SECRETS, {"name": "QA_PLAIN", "value": "plain"}),
    step("a host grant reference", "PUT", SECRETS, {"name": "OH_HOST_REPORTS", "value": "gate:v1:OH_HOST_REPORTS:" + REF}),
    step("listed with its scope", "GET", SECRETS),
    step("its value is refused", "GET", f"{SECRETS}/GITHUB_TOKEN"),
    step("the ordinary value is read", "GET", f"{SECRETS}/QA_PLAIN"),
    step("keep: a new description", "PUT", SECRETS, {"name": "GITHUB_TOKEN", "value": "gate:v1:keep", "description": "renamed"}),
    step("keep: a missing entry", "PUT", SECRETS, {"name": "OPENAI_API_KEY", "value": "gate:v1:keep"}),
    step("keep: an ordinary entry", "PUT", SECRETS, {"name": "QA_PLAIN", "value": "gate:v1:keep"}),
    step("a reference to another slot", "PUT", SECRETS, {"name": "GITHUB_TOKEN", "value": "gate:v1:OPENAI_API_KEY:" + REF}),
    step("a reference under an ordinary name", "PUT", SECRETS, {"name": "QA_OTHER", "value": "gate:v1:QA_OTHER:" + REF}),
    step("a short reference", "PUT", SECRETS, {"name": "OPENAI_API_KEY", "value": "gate:v1:OPENAI_API_KEY:short"}),
    step("a reference over an ordinary value", "PUT", SECRETS, {"name": "QA_PLAIN", "value": "gate:v1:QA_PLAIN:" + REF}),
    step("an ordinary value over a reference", "PUT", SECRETS, {"name": "GITHUB_TOKEN", "value": "plain-token"}),
    step("an ordinary value in a slot", "PUT", SECRETS, {"name": "OPENAI_API_KEY", "value": "sk-plain"}),
    step("a slot's ordinary value is read", "GET", f"{SECRETS}/OPENAI_API_KEY"),
    step("a rotated reference", "PUT", SECRETS, {"name": "GITHUB_TOKEN", "value": GH2}),
    step("listed again", "GET", SECRETS),
    step("deleted", "DELETE", f"{SECRETS}/GITHUB_TOKEN"),
    step("gone", "GET", f"{SECRETS}/GITHUB_TOKEN"),
    step("keep after the delete", "PUT", SECRETS, {"name": "GITHUB_TOKEN", "value": "gate:v1:keep"}),
]
# Unreadable gate state: a slot is refused, not missing; the listing is
# refused only on an opted-in server (OH_EGRESS_SOCKET).
unreadable_gate_steps = [
    step("a slot in an unreadable file", "GET", f"{SECRETS}/GITHUB_TOKEN"),
    step("an ordinary name in an unreadable file", "GET", f"{SECRETS}/QA_PLAIN"),
    step("the listing", "GET", SECRETS),
]
lost_slot_secrets = json.dumps(
    {
        "custom_secrets": {
            "GITHUB_TOKEN": {"name": "GITHUB_TOKEN", "secret": other_key.encrypt(SecretStr(GH)), "description": None},
            "QA_LOST": {"name": "QA_LOST", "secret": other_key.encrypt(SecretStr("old")), "description": None},
        }
    }
)
lost_slot_steps = [
    step("a slot under a lost key", "GET", f"{SECRETS}/GITHUB_TOKEN"),
    step("an ordinary name under a lost key", "GET", f"{SECRETS}/QA_LOST"),
    step("the listing", "GET", SECRETS),
]

scenarios = [
    {"name": "with cipher", "config": {"session_key": True, "secret_key": SECRET_KEY}, "steps": with_cipher},
    {"name": "no cipher, open", "config": {"session_key": False, "secret_key": None}, "steps": no_cipher},
    {"name": "signed tokens", "config": {"jwt": True, "secret_key": SECRET_KEY}, "steps": jwt_roles},
    {
        "name": "corrupted files",
        "config": {"session_key": True, "secret_key": SECRET_KEY},
        "files": {"settings.json": "{not json", "secrets.json": "{not json"},
        "steps": corrupted,
    },
    {
        "name": "files of the wrong shape",
        "config": {"session_key": True, "secret_key": SECRET_KEY},
        "files": {"settings.json": "[]", "secrets.json": "[]"},
        "steps": wrong_shape,
    },
    {
        "name": "empty settings file",
        "config": {"session_key": True, "secret_key": SECRET_KEY},
        "files": {"settings.json": ""},
        "steps": [get("empty settings file")],
    },
    {
        "name": "files under a lost key",
        "config": {"session_key": True, "secret_key": SECRET_KEY},
        "files": {"settings.json": other_key_settings, "secrets.json": other_key_secrets},
        "steps": lost_key,
    },
    {
        "name": "plaintext files, then a cipher",
        "config": {"session_key": True, "secret_key": SECRET_KEY},
        "files": {"settings.json": plain_settings, "secrets.json": plain_secrets},
        "steps": plain_files,
    },
    {
        "name": "stored agent profiles",
        "config": {"session_key": True, "secret_key": SECRET_KEY},
        "files": stored_profiles,
        "steps": stored_profile_steps,
    },
    {"name": "protected references", "config": {"session_key": True, "secret_key": SECRET_KEY}, "steps": protected_steps},
    {
        "name": "protected references, unreadable file",
        "config": {"session_key": True, "secret_key": SECRET_KEY},
        "files": {"secrets.json": "{not json"},
        "steps": unreadable_gate_steps,
    },
    {
        "name": "protected references, unreadable file, opted in",
        "config": {"session_key": True, "secret_key": SECRET_KEY, "egress_socket": "/run/oh-egress/gate.sock"},
        "files": {"secrets.json": "{not json"},
        "steps": unreadable_gate_steps,
    },
    {
        "name": "protected references, opted in",
        "config": {"session_key": True, "secret_key": SECRET_KEY, "egress_socket": "/run/oh-egress/gate.sock"},
        "steps": [protected_steps[0], step("listed", "GET", SECRETS)],
    },
    {
        "name": "protected references under a lost key",
        "config": {"session_key": True, "secret_key": SECRET_KEY},
        "files": {"secrets.json": lost_slot_secrets},
        "steps": lost_slot_steps,
    },
    {
        "name": "stored LLM profiles",
        "config": {"session_key": True, "secret_key": SECRET_KEY},
        "files": stored_llm_profiles,
        "steps": stored_llm_profile_steps,
    },
]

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
