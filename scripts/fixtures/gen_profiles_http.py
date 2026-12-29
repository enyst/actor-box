"""Record the Python server's LLM profile, LLM catalog and provider-connection routes, for actor-box tests.

Same pattern as gen_settings_http.py: each scenario runs a fresh in-process
server (`create_app`, FastAPI's TestClient) on an empty persistence
directory, optionally seeded with files, sends its steps in order and
records each answer: status, content type and body. At the end it records
every file under the persistence directory (mode and content, as JSON when
it parses, else as text) and every entry, folders included.

Nondeterministic parts are normalized here and by the ExUnit replay alike:
every Fernet token becomes `<fernet:PLAINTEXT>` (decrypted with the
scenario's keys, `<fernet:undecryptable>` when none fits; one that
pydantic's report cut short, `<fernet:truncated>`), a provider
connection id the server minted becomes `<conn:N>` (N counts the minted ids
of the scenario from 1, in the order they first appear), a `created_at` or
`updated_at` within a day of now becomes `<now>`, as does the `time` of
an `auth_log.jsonl` line, the clock default
`agent_context.current_datetime` becomes `<now>`, and a 500's random
`error_id` becomes `<error_id>`.

Steps authenticate with `auth`: "key" (the session key, the default), "none",
"bad" (a wrong key), or "write" / "read" (a signed token with the `api` or
`api:read` scope). In a step's path or body, `$CONN(N)` stands for the Nth
minted connection id and `$TOKEN(text)` for `text` encrypted with the
scenario's current key. A step with `summary: true` records, instead of
the body's model list, its length, first entries and the SHA-256 of its
entries joined by newlines, to keep the fixture small; the script also
checks that the list is what the catalog snapshot
(`priv/python/llm_catalog.json`) gives for that filter.

LiteLLM is pinned to its bundled model-cost map (`LITELLM_LOCAL_MODEL_COST_MAP`),
as gen_llm_catalog.py is.

Run with the agent-server's venv:
  cd /tmp
  OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_profiles_http.py $ACTOR_BOX > $ACTOR_BOX/test/fixtures/profiles_http.json
"""

import hashlib
import json
import os
import re
import stat
import sys
import tempfile
import time
import urllib.parse
from importlib.metadata import version
from pathlib import Path

os.environ["LITELLM_LOCAL_MODEL_COST_MAP"] = "True"

from fastapi.testclient import TestClient
from joserfc import jwk, jwt

from openhands.agent_server.api import create_app
from openhands.agent_server.config import Config
from pydantic import SecretStr

from openhands.sdk.utils.cipher import Cipher

ACTOR_BOX = Path(sys.argv[1])
SESSION_KEY = "qa-f20-session-key"
SECRET_KEY = "qa-f20-secret-key"
OTHER_KEY = "qa-f20-other-key"
LLM_KEY = "sk-qa-f20-llm-key"
CONN_KEY = "sk-qa-f23-conn-key"
TOKEN_RE = re.compile(r"gAAAAA[A-Za-z0-9_=-]+")
# A token in pydantic's report, cut to its first and last characters.
TRUNCATED_RE = re.compile(r"gAAAAA[A-Za-z0-9_=-]*\.\.\.[A-Za-z0-9_=-]*")
NOW_RE = re.compile(r'"current_datetime": ?"[0-9T:.-]+Z"')
HEX32_RE = re.compile(r"\b[0-9a-f]{32}\b")
TIME_RE = re.compile(r'"(created_at|updated_at)": ?([0-9]+)')
LOG_TIME_RE = re.compile(r'"time":"[0-9T:.+-]+"')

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
        for match in HEX32_RE.finditer(text):
            if match.group(0) not in self.ids:
                self.ids.append(match.group(0))

    def __call__(self, text):
        def plain(match):
            if self.cipher is None:
                return match.group(0)
            value = self.cipher.decrypt(match.group(0))
            return "<fernet:undecryptable>" if value is None else f"<fernet:{value.get_secret_value()}>"

        def stamp(match):
            value = int(match.group(2))
            if abs(value - time.time()) < 86400:
                return f'"{match.group(1)}": "<now>"'
            return match.group(0)

        text = TRUNCATED_RE.sub("<fernet:truncated>", text)
        text = TOKEN_RE.sub(plain, text)
        text = NOW_RE.sub(lambda m: m.group(0).split(":", 1)[0] + ':"<now>"', text)
        text = TIME_RE.sub(stamp, text)
        text = LOG_TIME_RE.sub('"time":"<now>"', text)
        for n, minted in enumerate(self.ids, 1):
            text = text.replace(minted, f"<conn:{n}>")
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


def record_file(path, normalize):
    mode = stat.S_IMODE(path.stat().st_mode)
    entry = {"mode": oct(mode)}
    entry.update(body_json(path.read_text(encoding="utf-8"), normalize))
    return entry


CATALOG = json.loads((ACTOR_BOX / "priv/python/llm_catalog.json").read_text())


def run(scenario):
    persistence = Path(tempfile.mkdtemp(prefix="qa-f20-"))
    os.environ["OH_PERSISTENCE_DIR"] = str(persistence)
    for name, content in scenario.get("files", {}).items():
        (persistence / name).parent.mkdir(parents=True, exist_ok=True)
        (persistence / name).write_text(content, encoding="utf-8")
        (persistence / name).chmod(0o600)

    config = scenario["config"]
    kwargs = {"session_api_keys": [SESSION_KEY] if config.get("session_key") else []}
    kwargs["secret_key"] = config.get("secret_key")
    kwargs["previous_secret_keys"] = config.get("previous_secret_keys", [])
    if config.get("jwt"):
        kwargs["auth_public_keys"] = [
            {
                "kid": "qa-kid",
                "public_key": signing_key.as_pem(private=False).decode(),
                "issuer": "https://canvas.test",
                "audience": "agent-server",
            }
        ]
    cipher = (
        Cipher(config["secret_key"], config.get("previous_secret_keys", []))
        if config.get("secret_key")
        else None
    )
    normalize = Normalizer(cipher)

    steps = []
    with TestClient(create_app(Config(**kwargs)), raise_server_exceptions=False) as client:
        for step in scenario["steps"]:
            headers = dict(step.get("headers", {}))
            auth = step.get("auth", "key")
            if auth == "key":
                headers["X-Session-API-Key"] = SESSION_KEY
            elif auth == "bad":
                headers["X-Session-API-Key"] = "qa-f20-wrong-key"
            elif auth in ("write", "read"):
                headers["Authorization"] = "Bearer " + token("api" if auth == "write" else "api:read")
            path = step["path"]
            body = step.get("body")
            for n, minted in enumerate(normalize.ids, 1):
                path = path.replace(f"$CONN({n})", minted)
                if body is not None:
                    body = body.replace(f"$CONN({n})", minted)
            if body is not None:
                body = re.sub(
                    r"\$TOKEN\(([^)]*)\)", lambda m: cipher.encrypt(SecretStr(m.group(1))), body
                )
                headers.setdefault("Content-Type", "application/json")
            response = client.request(step["method"], path, headers=headers, content=body)
            out = {k: v for k, v in step.items()}
            out["status"] = response.status_code
            out["content_type"] = response.headers.get("content-type")
            if step.get("summary"):
                value = response.json()
                out["response"] = {"summary": summarize(step, value)}
            else:
                if step["method"] == "POST" and step["path"] == "/api/llm/provider-connections":
                    normalize.learn(response.text)
                out["response"] = body_json(response.text, normalize)
            steps.append(out)

    files = {}
    for p in sorted(persistence.rglob("*")):
        if p.is_file():
            files[str(p.relative_to(persistence))] = record_file(p, normalize)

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


def expected_models(provider):
    """What the catalog snapshot says /api/llm/models answers (checked here
    against the live answer, so the snapshot and the routes agree)."""
    from openhands.sdk.llm.utils.unverified_models import _extract_model_and_provider

    if provider is None:
        return CATALOG["models"]
    verified = set(CATALOG["verified"].get(provider, ()))
    out = []
    for model in CATALOG["models"]:
        model_provider, _, _ = _extract_model_and_provider(model)
        if model_provider == provider or (
            model in verified and not ("/" in model and model_provider and model_provider != provider)
        ):
            out.append(model)
    return sorted(set(out))


def summarize(step, value):
    models = value["models"]
    query = urllib.parse.parse_qsl(step["path"].partition("?")[2], keep_blank_values=True)
    provider = None
    for key, value in query:
        if key == "provider":
            provider = value  # the last one wins, as in Starlette
    assert models == expected_models(provider), f"{step['name']}: differs from the catalog snapshot"
    digest = hashlib.sha256("\n".join(models).encode()).hexdigest()
    return {"count": len(models), "first": models[:3], "sha256": digest}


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


def expose(mode):
    return {"headers": {"X-Expose-Secrets": mode}}


P = "/api/profiles"
C = "/api/llm/provider-connections"
S = "/api/settings"
SUB = "/api/llm/subscription/openai"
LONG = "qa-" + "x" * 61

# ── Catalog ───────────────────────────────────────────────────────────────

providers = CATALOG["providers"]
catalog = [
    get("providers", "/api/llm/providers"),
    get("models", "/api/llm/models", summary=True),
    get("verified", "/api/llm/models/verified"),
    get("subscription models", f"{SUB}/models"),
    get("models, empty provider", "/api/llm/models?provider=", summary=True),
    get("models, unknown provider", "/api/llm/models?provider=qa-unknown"),
    get("models, provider case", "/api/llm/models?provider=OpenAI"),
    get("models, provider twice", "/api/llm/models?provider=openhands&provider=deepseek", summary=True),
    get("models, deepseek", "/api/llm/models?provider=deepseek"),
    get("models, openhands", "/api/llm/models?provider=openhands"),
    get("models, glm (verified only)", "/api/llm/models?provider=glm"),
    get("models, other", "/api/llm/models?provider=other"),
    get("models, encoded provider", "/api/llm/models?provider=open%61i", summary=True),
] + [
    get(f"models, provider {p}", f"/api/llm/models?provider={p}", summary=True)
    for p in sorted(set(providers) | set(CATALOG["verified"]))
] + [
    get("subscription status, no login", f"{SUB}/status"),
    post("subscription logout, no login", f"{SUB}/logout"),
    post("device poll unknown", f"{SUB}/device/poll", {"device_code": "qa-unknown"}),
    post("device poll no code", f"{SUB}/device/poll", {}),
    post("device poll code not a string", f"{SUB}/device/poll", {"device_code": 7}),
    post("device poll no body", f"{SUB}/device/poll"),
    post("device poll bad json", f"{SUB}/device/poll", "{bad"),
    get("providers, no key", "/api/llm/providers", auth="none"),
    get("models, wrong key", "/api/llm/models", auth="bad"),
    get("verified, no key", "/api/llm/models/verified", auth="none"),
    get("subscription models, no key", f"{SUB}/models", auth="none"),
    get("subscription status, no key", f"{SUB}/status", auth="none"),
    post("logout, no key", f"{SUB}/logout", auth="none"),
    post("device poll, no key", f"{SUB}/device/poll", {"device_code": "x"}, auth="none"),
    get("connections, no key", C, auth="none"),
    post("connection create, no key", C, {"display_name": "x", "api_key": "k"}, auth="none"),
    step("connection patch, no key", "PATCH", f"{C}/x", {"display_name": "y"}, auth="none"),
    step("connection delete, no key", "DELETE", f"{C}/x", auth="bad"),
    get("profiles, no key", P, auth="none"),
    get("profile, wrong key", f"{P}/qa", auth="bad"),
    post("profile save, no key", f"{P}/qa", {"llm": {"model": "openai/qa"}}, auth="none"),
    post("profile validate, no key", f"{P}/qa/validate", {"llm": {"model": "openai/qa"}}, auth="none"),
    post("profile activate, no key", f"{P}/qa/activate", auth="none"),
    post("profile rename, no key", f"{P}/qa/rename", {"new_name": "qb"}, auth="none"),
    step("profile delete, no key", "DELETE", f"{P}/qa", auth="none"),
]

FAR = 4102444800000  # 2100-01-01, in milliseconds
subscription_files = {
    "auth/openai_oauth.json": json.dumps(
        {"type": "oauth", "vendor": "openai", "access_token": "qa-access", "refresh_token": "qa-refresh", "expires_at": FAR}
    )
}
subscription = [
    get("status with a login", f"{SUB}/status"),
    post("logout", f"{SUB}/logout"),
    get("status after logout", f"{SUB}/status"),
    post("logout again", f"{SUB}/logout"),
]
corrupt_subscription = [get("status with a corrupt login", f"{SUB}/status")]

# ── Provider connections ─────────────────────────────────────────────────

conn = [
    get("list empty", C),
    post("create", C, {"display_name": "QA DeepSeek", "provider": "deepseek", "api_key": CONN_KEY, "base_url": "https://api.qa.test/v1"}),
    post("create minimal", C, {"display_name": "QA Custom", "api_key": f"{CONN_KEY}-2"}),
    get("list", C),
    post("create no key", C, {"display_name": "x"}),
    post("create empty key", C, {"display_name": "x", "api_key": ""}),
    post("create blank key", C, {"display_name": "x", "api_key": "   "}),
    post("create redacted key", C, {"display_name": "x", "api_key": "**********"}),
    post("create key not a string", C, {"display_name": "x", "api_key": 5}),
    post("create key null", C, {"display_name": "x", "api_key": None}),
    post("create no name", C, {"api_key": "k"}),
    post("create empty name", C, {"display_name": "", "api_key": "k"}),
    post("create name 128", C, {"display_name": "n" * 128, "api_key": "k", "provider": "p" * 128}),
    post("create name 129", C, {"display_name": "n" * 129, "api_key": "k"}),
    post("create empty provider", C, {"display_name": "x", "api_key": "k", "provider": ""}),
    post("create null provider", C, {"display_name": "x", "api_key": "k", "provider": None}),
    post("create long base_url", C, {"display_name": "x", "api_key": "k", "base_url": "u" * 2049}),
    post("create extra headers", C, {"display_name": "x", "api_key": "k", "extra_headers": {"a": "b"}}),
    post("create with id", C, {"display_name": "x", "api_key": "k", "id": "qa-chosen"}),
    post("create many errors", C, {"display_name": "", "provider": "", "api_key": "", "base_url": 7, "zz": 1}),
    post("create not an object", C, "[1]"),
    post("create no body", C),
    post("create bad json", C, "{bad"),
    step("patch rename", "PATCH", f"{C}/$CONN(1)", {"display_name": "QA DeepSeek 2"}),
    step("patch base_url null", "PATCH", f"{C}/$CONN(1)", {"base_url": None}),
    step("patch base_url set", "PATCH", f"{C}/$CONN(1)", {"base_url": "https://api.qa.test/v2", "provider": "deepseek2"}),
    step("patch rotate key", "PATCH", f"{C}/$CONN(2)", {"api_key": f"{CONN_KEY}-3"}),
    step("patch empty body", "PATCH", f"{C}/$CONN(1)", {}),
    step("patch key null", "PATCH", f"{C}/$CONN(1)", {"api_key": None}),
    step("patch name null", "PATCH", f"{C}/$CONN(1)", {"display_name": None}),
    step("patch provider null", "PATCH", f"{C}/$CONN(1)", {"provider": None}),
    step("patch both null", "PATCH", f"{C}/$CONN(1)", {"provider": None, "display_name": None}),
    step("patch empty name", "PATCH", f"{C}/$CONN(1)", {"display_name": ""}),
    step("patch empty key", "PATCH", f"{C}/$CONN(1)", {"api_key": ""}),
    step("patch blank key", "PATCH", f"{C}/$CONN(1)", {"api_key": "  "}),
    step("patch redacted key", "PATCH", f"{C}/$CONN(1)", {"api_key": "**********"}),
    step("patch extra field", "PATCH", f"{C}/$CONN(1)", {"extra_headers": {}}),
    step("patch unknown id", "PATCH", f"{C}/qa-unknown", {"display_name": "x"}),
    step("patch unknown id, empty body", "PATCH", f"{C}/qa-unknown", {}),
    step("patch unknown id, bad body", "PATCH", f"{C}/qa-unknown", {"display_name": ""}),
    step("patch not an object", "PATCH", f"{C}/$CONN(1)", "[]"),
    step("patch no body", "PATCH", f"{C}/$CONN(1)"),
    get("list after patches", C),
    # Profiles linked to a connection.
    post("save linked", f"{P}/qa-linked", {"llm": {"model": "deepseek/deepseek-flash", "api_key": "sk-inline", "base_url": "https://inline.test", "provider_connection_id": "$CONN(1)"}}),
    get("list linked", P),
    get("get linked", f"{P}/qa-linked"),
    get("get linked plaintext", f"{P}/qa-linked", **expose("plaintext")),
    get("get linked encrypted", f"{P}/qa-linked", **expose("encrypted")),
    post("activate linked", f"{P}/qa-linked/activate"),
    get("settings after activation", S, **expose("plaintext")),
    step("delete referenced", "DELETE", f"{C}/$CONN(1)"),
    step("delete profile", "DELETE", f"{P}/qa-linked"),
    step("delete referenced by settings", "DELETE", f"{C}/$CONN(1)"),
    step("rotate linked key", "PATCH", f"{C}/$CONN(1)", {"api_key": f"{CONN_KEY}-rotated"}),
    get("settings keep the old key", S, **expose("plaintext")),
    step("settings unlink", "PATCH", S, {"agent_settings_diff": {"llm": {"provider_connection_id": None}}}),
    step("delete", "DELETE", f"{C}/$CONN(1)"),
    step("delete again", "DELETE", f"{C}/$CONN(1)"),
    step("patch deleted", "PATCH", f"{C}/$CONN(1)", {"display_name": "x"}),
    get("list after delete", C),
    # Dangling references.
    post("save dangling", f"{P}/qa-dangling", {"llm": {"model": "openai/qa", "api_key": "sk-inline", "provider_connection_id": "qa-missing-conn"}}),
    get("list dangling", P),
    get("get dangling", f"{P}/qa-dangling"),
    get("get dangling plaintext", f"{P}/qa-dangling", **expose("plaintext")),
    get("get dangling encrypted", f"{P}/qa-dangling", **expose("encrypted")),
    post("activate dangling", f"{P}/qa-dangling/activate"),
    step("settings activate dangling", "PATCH", S, {"active_profile": "qa-dangling"}),
    post("validate dangling", f"{P}/qa-dangling/validate", {"llm": {"model": "openai/qa", "provider_connection_id": "qa-missing-conn"}}),
    get("settings after dangling", S),
    # A second link, and a draft through it.
    post("save second linked", f"{P}/qa-linked2", {"llm": {"model": "openai/qa", "provider_connection_id": "$CONN(2)"}}),
    post("activate second linked", f"{P}/qa-linked2/activate"),
    step("settings activate second linked", "PATCH", S, {"active_profile": "qa-linked2"}),
    get("settings, second linked", S, **expose("plaintext")),
    get("list, second linked", P),
]

conn_lost_key = Cipher(OTHER_KEY)
lost_connections = json.dumps(
    {
        "schema_version": 1,
        "connections": [
            {"id": "qa-conn-a", "display_name": "A", "provider": "custom", "api_key": conn_lost_key.encrypt(SecretStr("old-a")), "base_url": None, "created_at": 1700000000, "updated_at": 1700000001},
            {"id": "qa-conn-b", "display_name": "B", "provider": "custom", "api_key": conn_lost_key.encrypt(SecretStr("old-b")), "base_url": "https://b.test", "created_at": 1700000000, "updated_at": 1700000000},
        ],
    },
    indent=2,
)
linked_profile = json.dumps({"model": "openai/qa", "provider_connection_id": "qa-conn-a", "schema_version": 1}, indent=2)
conn_lost = [
    get("list under a lost key", C),
    post("create under a lost key", C, {"display_name": "x", "api_key": "k"}),
    step("patch under a lost key", "PATCH", f"{C}/qa-conn-a", {"display_name": "y"}),
    step("delete under a lost key", "DELETE", f"{C}/qa-conn-a"),
    get("profiles list, connection under a lost key", P),
    get("linked profile under a lost key", f"{P}/qa-linked"),
    get("linked profile plaintext under a lost key", f"{P}/qa-linked", **expose("plaintext")),
    post("activate linked under a lost key", f"{P}/qa-linked/activate"),
]
conn_previous = [
    get("list under a previous key", C),
    get("linked plaintext under a previous key", f"{P}/qa-linked", **expose("plaintext")),
    step("patch re-encrypts", "PATCH", f"{C}/qa-conn-b", {"display_name": "B2"}),
]

plain_connections = json.dumps(
    {"connections": [{"id": "qa-conn-a", "display_name": "A", "api_key": "plain-a", "created_at": 1700000000, "updated_at": 1700000000}, {"id": "qa-conn-blank", "display_name": "Blank", "api_key": "  ", "created_at": 1, "updated_at": 2}]}
)
conn_plain = [
    get("list plaintext file", C),
    get("linked plaintext from a plaintext file", f"{P}/qa-linked", **expose("plaintext")),
    get("profiles list, plaintext file", P),
    post("create re-encrypts the file", C, {"display_name": "N", "api_key": "k-new"}),
]

def corrupt_conn_steps(label):
    return [
        get(f"list, {label}", C),
        post(f"create, {label}", C, {"display_name": "x", "api_key": "k"}),
        step(f"patch, {label}", "PATCH", f"{C}/qa-conn-a", {"display_name": "y"}),
        step(f"delete, {label}", "DELETE", f"{C}/qa-conn-a"),
        get(f"profiles list, {label}", P),
        get(f"linked profile, {label}", f"{P}/qa-linked"),
        get(f"linked profile plaintext, {label}", f"{P}/qa-linked", **expose("plaintext")),
        post(f"save linked, {label}", f"{P}/qa-linked2", {"llm": {"model": "openai/qa", "provider_connection_id": "qa-conn-a"}}),
    ]


many_connections = json.dumps(
    {
        "schema_version": 1,
        "connections": [
            {"id": f"qa-conn-{i:02d}", "display_name": f"C{i}", "provider": "custom", "api_key": f"k{i}", "base_url": None, "created_at": 1700000000, "updated_at": 1700000000}
            for i in range(64)
        ],
    }
)

# ── Profiles ──────────────────────────────────────────────────────────────

agent_profile = json.dumps(
    {
        "id": "0b0e1c4e-6d55-4a0f-9a59-3c7a4c1f2b10",
        "name": "qa-agent",
        "agent_kind": "openhands",
        "revision": 1,
        "llm_profile_ref": "qa-flash",
        "available_llm_profile_refs": ["qa-other", "qa-flash.json", "qa-flash", 7],
        "extra_field": {"kept": True},
    },
    indent=2,
)
acp_agent_profile = json.dumps({"id": "5d1f0b7e-2c3a-4e8b-9f6d-7a1b2c3d4e5f", "name": "qa-acp", "agent_kind": "acp", "llm_profile_ref": "qa-flash"})
second_referrer = json.dumps({"name": "qa-agent2", "available_llm_profile_refs": ["qa-keep.json"]})

profiles = [
    get("list empty", P),
    get("get missing", f"{P}/qa-missing"),
    post("save", f"{P}/qa-flash", {"llm": {"model": "deepseek/deepseek-flash", "api_key": LLM_KEY, "num_retries": 0, "extra_headers": {"chatgpt-account-id": "acct-1"}, "aws_secret_access_key": "aws-secret"}}),
    get("list", P),
    get("get", f"{P}/qa-flash"),
    get("get plaintext", f"{P}/qa-flash", **expose("plaintext")),
    get("get encrypted", f"{P}/qa-flash", **expose("encrypted")),
    get("get legacy true", f"{P}/qa-flash", **expose("true")),
    get("get padded mixed case", f"{P}/qa-flash", **expose("  PLAINTEXT ")),
    get("get blank expose", f"{P}/qa-flash", **expose("  ")),
    get("get invalid expose", f"{P}/qa-flash", **expose("yes")),
    get("get invalid expose, missing profile", f"{P}/qa-missing", **expose("yes")),
    get("get through the alias", f"{P}/qa-flash.json"),
    post("save round trip", f"{P}/qa-copy", f'{{"llm": {{"model": "deepseek/deepseek-flash", "api_key": "$TOKEN({LLM_KEY})"}}}}'),
    get("round trip plaintext", f"{P}/qa-copy", **expose("plaintext")),
    post("save foreign token", f"{P}/qa-foreign", {"llm": {"model": "openai/qa", "api_key": "gAAAAAnot-a-token"}}),
    get("foreign token plaintext", f"{P}/qa-foreign", **expose("plaintext")),
    post("save without secrets", f"{P}/qa-nokey", {"llm": {"model": "openai/qa-nokey", "api_key": "sk-not-stored"}, "include_secrets": False}),
    get("no key plaintext", f"{P}/qa-nokey", **expose("plaintext")),
    post("save placeholder key", f"{P}/qa-placeholder", {"llm": {"model": "openai/qa", "api_key": "**********"}}),
    post("save blank key", f"{P}/qa-blank", {"llm": {"model": "openai/qa", "api_key": "   "}}),
    post("save options", f"{P}/qa-options", {"llm": {"model": "azure/qa", "temperature": 0.25, "timeout": 30, "log_completions": True, "reasoning_effort": None, "unknown_field": 1}, "include_secrets": "yes"}),
    get("options", f"{P}/qa-options"),
    post("save nulls", f"{P}/qa-nulls", {"llm": {"model": "openai/qa", "reasoning_effort": None, "litellm_extra_body": {"a": None, "b": {"c": None}, "d": [None]}, "extra_headers": {"x": "1"}, "temperature": None}}),
    post("save auth subscription", f"{P}/qa-sub", {"llm": {"model": "openai/gpt-5.5", "auth_type": "subscription", "api_key": "sk-x", "base_url": "https://x.test", "extra_headers": {"a": "b"}}}),
    get("subscription profile without login", f"{P}/qa-sub"),
    post("save openai base", f"{P}/qa-openai", {"llm": {"model": "openai/gpt-x", "base_url": "https://api.openai.com/"}}),
    post("save openhands proxy", f"{P}/qa-proxy", {"llm": {"model": "litellm_proxy/claude-opus-5-5", "base_url": "https://llm-proxy.app.all-hands.dev/"}}),
    get("list all", P),
    post("save over", f"{P}/qa-copy", {"llm": {"model": "openai/qa-over"}}),
    post("save through the alias", f"{P}/qa-alias.json", {"llm": {"model": "openai/qa-alias"}}),
    get("alias saved under its key", f"{P}/qa-alias"),
    # Name rules.
    get("get bad name", f"{P}/-qa-bad"),
    post("save bad name", f"{P}/-qa-bad", {"llm": {"model": "openai/qa"}}),
    post("save bad name and body", f"{P}/-qa-bad", {"llm": {}}),
    post("validate bad name", f"{P}/-qa-bad/validate", {"llm": {"model": "openai/qa"}}),
    post("activate bad name", f"{P}/-qa-bad/activate"),
    post("rename bad name", f"{P}/-qa-bad/rename", {"new_name": "qa-ok"}),
    step("delete bad name", "DELETE", f"{P}/-qa-bad"),
    post("save 64", f"{P}/{LONG}", {"llm": {"model": "openai/qa"}}),
    get("get 64", f"{P}/{LONG}"),
    get("get 65", f"{P}/{LONG}x"),
    get("get 65 bad pattern", f"{P}/-{LONG}"),
    get("get dot name", f"{P}/.hidden"),
    get("get encoded name", f"{P}/qa%20space"),
    get("get unicode name", f"{P}/qa-%C3%A9"),
    step("delete 64", "DELETE", f"{P}/{LONG}"),
    post("save no llm", f"{P}/qa-bad-body", {}),
    post("save no model", f"{P}/qa-bad-body", {"llm": {"api_key": "sk-qa-f20"}}),
    post("save empty model", f"{P}/qa-bad-body", {"llm": {"model": ""}}),
    post("save llm not an object", f"{P}/qa-bad-body", {"llm": "openai/qa"}),
    post("save llm null", f"{P}/qa-bad-body", {"llm": None}),
    post("save bad include_secrets", f"{P}/qa-bad-body", {"llm": {"model": "openai/qa"}, "include_secrets": "maybe"}),
    post("save bad temperature", f"{P}/qa-bad-body", {"llm": {"model": "openai/qa", "temperature": "hot", "api_key": "sk-leak"}}),
    post("save bad fields", f"{P}/qa-bad-body", {"llm": {"model": "openai/qa", "num_retries": -1, "top_p": 2, "api_mode": "bogus", "extra_headers": 5}}),
    post("save conflicting log flags", f"{P}/qa-bad-body", {"llm": {"model": "openai/qa", "log_completions": True, "log_completions_to_file": False}}),
    post("save not an object", f"{P}/qa-bad-body", "[]"),
    post("save no body", f"{P}/qa-bad-body"),
    post("save bad json", f"{P}/qa-bad-body", "{bad"),
    post("validate no llm", f"{P}/qa-bad-body/validate", {}),
    post("validate no model", f"{P}/qa-bad-body/validate", {"llm": {"api_key": "x"}}),
    post("validate no body", f"{P}/qa-bad-body/validate"),
    get("bad bodies saved nothing", f"{P}/qa-bad-body"),
    post("validate subscription without login", f"{P}/qa-sub/validate", {"llm": {"model": "openai/gpt-5.5", "auth_type": "subscription"}}),
    # Rename.
    post("rename", f"{P}/qa-copy/rename", {"new_name": "qa-copy2"}),
    get("renamed away", f"{P}/qa-copy"),
    get("renamed", f"{P}/qa-copy2"),
    post("rename onto existing", f"{P}/qa-copy2/rename", {"new_name": "qa-flash"}),
    post("rename same name", f"{P}/qa-copy2/rename", {"new_name": "qa-copy2"}),
    post("rename alias to its key", f"{P}/qa-copy2.json/rename", {"new_name": "qa-copy2"}),
    post("rename missing", f"{P}/qa-missing/rename", {"new_name": "qa-other"}),
    post("rename missing same name", f"{P}/qa-missing/rename", {"new_name": "qa-missing"}),
    post("rename invalid new name", f"{P}/qa-copy2/rename", {"new_name": "-bad"}),
    post("rename new name too long", f"{P}/qa-copy2/rename", {"new_name": LONG + "x"}),
    post("rename no new name", f"{P}/qa-copy2/rename", {}),
    post("rename new name not a string", f"{P}/qa-copy2/rename", {"new_name": 5}),
    post("rename no body", f"{P}/qa-copy2/rename"),
    post("rename to an alias", f"{P}/qa-copy2/rename", {"new_name": "qa-copy3.json"}),
    get("renamed to an alias", f"{P}/qa-copy3"),
    # Activate.
    post("activate missing", f"{P}/qa-missing/activate"),
    post("activate", f"{P}/qa-flash/activate"),
    get("settings after activate", S, **expose("plaintext")),
    get("list after activate", P),
    post("activate through the alias", f"{P}/qa-flash.json/activate"),
    get("active pointer is the key", P),
    post("rename the active profile", f"{P}/qa-flash/rename", {"new_name": "qa-flash2"}),
    get("list after renaming the active profile", P),
    get("settings after renaming the active profile", S),
    post("rename back", f"{P}/qa-flash2/rename", {"new_name": "qa-flash"}),
    step("settings activate", "PATCH", S, {"active_profile": "qa-nokey"}),
    get("settings after settings activate", S, **expose("plaintext")),
    step("settings activate with an llm diff", "PATCH", S, {"active_profile": "qa-flash", "agent_settings_diff": {"llm": {"model": "openai/qa-explicit"}}}),
    get("explicit llm wins", S, **expose("plaintext")),
    step("settings activate with other diffs", "PATCH", S, {"active_profile": "qa-options", "agent_settings_diff": {"agent_context": {"load_memory": True}}, "misc_settings_diff": {"a": 1}}),
    get("profile llm with other diffs", S, **expose("plaintext")),
    step("settings activate alias", "PATCH", S, {"active_profile": "qa-flash.json"}),
    get("settings alias pointer", S),
    step("settings activate missing", "PATCH", S, {"active_profile": "qa-missing"}),
    step("switch to acp", "PATCH", S, {"agent_settings_diff": {"agent_kind": "acp"}}),
    post("activate under acp", f"{P}/qa-nokey/activate"),
    get("settings under acp", S),
    step("settings activate under acp", "PATCH", S, {"active_profile": "qa-flash"}),
    step("settings activate while switching to openhands", "PATCH", S, {"active_profile": "qa-nokey", "agent_settings_diff": {"agent_kind": "openhands"}}),
    get("settings after switching back", S, **expose("plaintext")),
    step("settings activate while switching to acp", "PATCH", S, {"active_profile": "qa-flash", "agent_settings_diff": {"agent_kind": "acp"}}),
    get("settings after switching to acp", S),
    step("switch back", "PATCH", S, {"agent_settings_diff": {"agent_kind": "openhands"}}),
    post("activate again", f"{P}/qa-flash/activate"),
    # Delete, guarded by agent profiles.
    step("delete referenced", "DELETE", f"{P}/qa-flash"),
    step("delete referenced through the alias", "DELETE", f"{P}/qa-flash.json"),
    step("delete referenced only by a list", "DELETE", f"{P}/qa-keep"),
    post("rename referenced", f"{P}/qa-flash/rename", {"new_name": "qa-renamed"}),
    get("list after renaming a referenced profile", P),
    step("delete referenced after rename", "DELETE", f"{P}/qa-renamed"),
    post("rename back referenced", f"{P}/qa-renamed/rename", {"new_name": "qa-flash"}),
    step("delete the active profile", "DELETE", f"{P}/qa-nokey"),
    post("activate an unreferenced profile", f"{P}/qa-options/activate"),
    step("delete the active profile through the alias", "DELETE", f"{P}/qa-options.json"),
    get("list after delete", P),
    get("settings keep the applied llm", S, **expose("plaintext")),
    step("delete again", "DELETE", f"{P}/qa-options"),
    step("delete never saved", "DELETE", f"{P}/qa-never"),
    get("final list", P),
]

def profile_file(data):
    return json.dumps(data, indent=2)


other = Cipher(OTHER_KEY)
corrupt_profiles = {
    "profiles/qa-corrupt.json": '{"model": "openai/qa-corrupt", ',
    "profiles/qa-notdict.json": '["not", "an", "object"]',
    "profiles/qa-string.json": '"just a string"',
    "profiles/qa-empty.json": "",
    "profiles/qa-bom.json": "\ufeff" + json.dumps({"model": "openai/qa-bom"}),
    "profiles/qa-newer.json": json.dumps({"model": "openai/qa", "schema_version": 2}),
    "profiles/qa-strversion.json": json.dumps({"model": "openai/qa", "schema_version": "1"}),
    "profiles/qa-zeroversion.json": json.dumps({"model": "openai/qa", "schema_version": 0, "api_key": "plain-zero"}),
    "profiles/qa-nomodel.json": json.dumps({"api_key": "sk-in-file", "temperature": 0.5}),
    "profiles/qa-badtemp.json": json.dumps({"model": "openai/qa", "temperature": "hot", "api_key": "sk-in-file"}),
    "profiles/qa-badfields.json": json.dumps({"model": "openai/qa", "num_retries": -1, "top_p": "x", "extra_headers": [1], "api_key": "a-rather-long-plaintext-key-that-pydantic-truncates-in-its-report"}),
    "profiles/qa-sub.json": json.dumps({"model": "openai/gpt-5.5", "auth_type": "subscription"}),
    "profiles/-bad-name.json": json.dumps({"model": "openai/qa"}),
    "profiles/UPPER.json": json.dumps({"model": "openai/qa-upper", "api_key": "  "}),
    "profiles/qa-proxy.json": json.dumps({"model": "litellm_proxy/claude-opus-5-5", "base_url": "https://llm-proxy.app.all-hands.dev", "api_key": "**********"}),
    "profiles/notes.txt": "not a profile",
    "settings.json": "{not json",
}
corrupt = [
    get("list skips what it cannot read", P),
] + [
    get(f"get {name}", f"{P}/{name}")
    for name in ["qa-corrupt", "qa-notdict", "qa-string", "qa-empty", "qa-bom", "qa-newer", "qa-strversion", "qa-zeroversion", "qa-nomodel", "qa-badtemp", "qa-badfields", "qa-sub", "UPPER", "upper", "qa-proxy", "notes"]
] + [
    get("get zero version plaintext", f"{P}/qa-zeroversion", **expose("plaintext")),
    post("activate corrupt", f"{P}/qa-corrupt/activate"),
    post("activate on corrupt settings", f"{P}/UPPER/activate"),
    step("settings activate corrupt profile", "PATCH", S, {"active_profile": "qa-corrupt"}),
    step("settings activate on corrupt settings", "PATCH", S, {"active_profile": "UPPER"}),
    post("save over corrupt", f"{P}/qa-corrupt", {"llm": {"model": "openai/qa-repaired", "api_key": "sk-repaired"}}),
    get("repaired", f"{P}/qa-corrupt", **expose("plaintext")),
    post("rename notdict", f"{P}/qa-notdict/rename", {"new_name": "qa-notdict2"}),
    step("delete corrupt", "DELETE", f"{P}/qa-empty"),
    get("final list", P),
]

limit_files = {f"profiles/qa-{i:02d}.json": json.dumps({"model": f"openai/qa-{i}"}) for i in range(49)}
limit_files["profiles/-invalid.json"] = json.dumps({"model": "openai/qa"})
limit_files["provider-connections/provider_connections.json"] = many_connections
limits = [
    post("fiftieth profile", f"{P}/qa-49", {"llm": {"model": "openai/qa-49"}}),
    post("fifty-first profile", f"{P}/qa-50", {"llm": {"model": "openai/qa-50"}}),
    post("fifty-first through an alias", f"{P}/qa-50.json", {"llm": {"model": "openai/qa-50"}}),
    post("overwrite at the limit", f"{P}/qa-00", {"llm": {"model": "openai/qa-0b"}}),
    post("sixty-fifth connection", C, {"display_name": "x", "api_key": "k"}),
    step("delete a connection", "DELETE", f"{C}/qa-conn-63"),
    post("sixty-fourth connection", C, {"display_name": "x", "api_key": "k"}),
]

lost_key_profiles = {
    "profiles/qa-lost.json": profile_file({"model": "openai/qa-lost", "api_key": other.encrypt(SecretStr("old-key")), "temperature": 0.3, "schema_version": 1}),
    "profiles/qa-plain.json": profile_file({"model": "openai/qa-plain", "api_key": "plain-key", "schema_version": 1}),
    "profiles/qa-nonsecret-token.json": profile_file({"model": "openai/qa", "base_url": other.encrypt(SecretStr("x")), "schema_version": 1}),
}
lost_key = [
    get("list", P),
    get("get lost", f"{P}/qa-lost"),
    get("get lost plaintext", f"{P}/qa-lost", **expose("plaintext")),
    get("get lost encrypted", f"{P}/qa-lost", **expose("encrypted")),
    post("activate lost", f"{P}/qa-lost/activate"),
    step("settings activate lost", "PATCH", S, {"active_profile": "qa-lost"}),
    post("save over lost", f"{P}/qa-lost", {"llm": {"model": "openai/qa-new", "api_key": "new"}}),
    post("save over a token in another field", f"{P}/qa-nonsecret-token", {"llm": {"model": "openai/qa"}}),
    post("rename lost", f"{P}/qa-lost/rename", {"new_name": "qa-lost2"}),
    get("plain file plaintext", f"{P}/qa-plain", **expose("plaintext")),
    post("activate plain", f"{P}/qa-plain/activate"),
    post("save re-encrypts", f"{P}/qa-plain", {"llm": {"model": "openai/qa-plain", "api_key": "plain-key"}}),
    get("settings", S, **expose("plaintext")),
]
previous_key = [
    get("get under a previous key", f"{P}/qa-lost", **expose("plaintext")),
    post("activate under a previous key", f"{P}/qa-lost/activate"),
    post("save over under a previous key", f"{P}/qa-lost", {"llm": {"model": "openai/qa-lost", "api_key": "old-key"}}),
]

no_cipher = [
    post("save", f"{P}/qa-plain", {"llm": {"model": "openai/qa", "api_key": LLM_KEY}}),
    get("get plaintext", f"{P}/qa-plain", **expose("plaintext")),
    get("get encrypted", f"{P}/qa-plain", **expose("encrypted")),
    get("get legacy true", f"{P}/qa-plain", **expose("true")),
    get("get", f"{P}/qa-plain"),
    post("save token-looking key", f"{P}/qa-token", {"llm": {"model": "openai/qa", "api_key": "gAAAAAnot-a-token"}}),
    post("activate", f"{P}/qa-plain/activate"),
    get("settings", S, **expose("plaintext")),
    post("connection", C, {"display_name": "N", "api_key": CONN_KEY}),
    post("save linked", f"{P}/qa-linked", {"llm": {"model": "openai/qa", "provider_connection_id": "$CONN(1)"}}),
    get("linked plaintext", f"{P}/qa-linked", **expose("plaintext")),
    get("linked encrypted", f"{P}/qa-linked", **expose("encrypted")),
    post("activate linked", f"{P}/qa-linked/activate"),
    get("settings linked", S, **expose("plaintext")),
]

readers = [
    post("write token saves", f"{P}/qa-headers", {"llm": {"model": "openai/qa", "api_key": LLM_KEY, "extra_headers": {"chatgpt-account-id": "acct-1"}}}, auth="write"),
    get("write token reads headers", f"{P}/qa-headers", auth="write"),
    get("read token lists", P, auth="read"),
    get("read token loses headers", f"{P}/qa-headers", auth="read"),
    get("read token with expose", f"{P}/qa-headers", auth="read", **expose("plaintext")),
    get("read token with blank expose", f"{P}/qa-headers", auth="read", **expose(" ")),
    post("read token cannot save", f"{P}/qa-r", {"llm": {"model": "openai/qa"}}, auth="read"),
    post("read token cannot validate", f"{P}/qa-r/validate", {"llm": {"model": "openai/qa"}}, auth="read"),
    post("read token cannot activate", f"{P}/qa-headers/activate", auth="read"),
    post("read token cannot rename", f"{P}/qa-headers/rename", {"new_name": "x"}, auth="read"),
    step("read token cannot delete", "DELETE", f"{P}/qa-headers", auth="read"),
    get("read token providers", "/api/llm/providers", auth="read"),
    get("read token verified", "/api/llm/models/verified", auth="read"),
    get("read token subscription models", f"{SUB}/models", auth="read"),
    get("read token subscription status", f"{SUB}/status", auth="read"),
    post("read token logout", f"{SUB}/logout", auth="read"),
    get("read token connections", C, auth="read"),
    post("read token cannot create a connection", C, {"display_name": "x", "api_key": "k"}, auth="read"),
    post("write token creates a connection", C, {"display_name": "x", "api_key": "k"}, auth="write"),
    step("read token cannot patch a connection", "PATCH", f"{C}/$CONN(1)", {"display_name": "y"}, auth="read"),
    step("read token cannot delete a connection", "DELETE", f"{C}/$CONN(1)", auth="read"),
]

# The opt-in credential gate (99d282b): a connection created with a
# reference to the OPENAI_API_KEY slot gets the `ohgate1-` id prefix, and
# such a connection stays a plain OpenAI one with a reference; a profile
# linked to a missing protected connection never falls back to its own key.
GATE_REF = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQ"
OAI = "gate:v1:OPENAI_API_KEY:" + GATE_REF
OAI2 = "gate:v1:OPENAI_API_KEY:" + GATE_REF[::-1]
G = "ohgate1-$CONN(1)"
gate = [
    post("a protected connection", C, {"display_name": "Gate", "provider": "openai", "api_key": OAI}),
    post("protected with a base_url", C, {"display_name": "Gate", "provider": "openai", "api_key": OAI, "base_url": "https://gate.test/v1"}),
    post("protected for another provider", C, {"display_name": "Gate", "provider": "deepseek", "api_key": OAI}),
    post("a reference to another slot", C, {"display_name": "Gate", "provider": "openai", "api_key": "gate:v1:GITHUB_TOKEN:" + GATE_REF}),
    post("a short reference", C, {"display_name": "Gate", "provider": "openai", "api_key": "gate:v1:OPENAI_API_KEY:x"}),
    post("an ordinary connection", C, {"display_name": "Plain", "provider": "openai", "api_key": CONN_KEY}),
    get("listed", C),
    step("rotate the reference", "PATCH", f"{C}/{G}", {"api_key": OAI2}),
    step("an ordinary key in the protected one", "PATCH", f"{C}/{G}", {"api_key": CONN_KEY}),
    step("a base_url in the protected one", "PATCH", f"{C}/{G}", {"base_url": "https://gate.test/v1"}),
    step("another provider for the protected one", "PATCH", f"{C}/{G}", {"provider": "deepseek"}),
    step("a rename of the protected one", "PATCH", f"{C}/{G}", {"display_name": "Gate 2"}),
    step("a reference in the ordinary one", "PATCH", f"{C}/$CONN(2)", {"api_key": OAI}),
    post("a profile on the protected one", f"{P}/qa-gate", {"llm": {"model": "openai/gpt-4o-mini", "provider_connection_id": G, "api_mode": "chat", "stream": False}}),
    get("the profile", f"{P}/qa-gate"),
    post("activate it", f"{P}/qa-gate/activate"),
    step("delete it while referenced", "DELETE", f"{C}/{G}"),
]
MISSING_GATE = "ohgate1-" + "0" * 32
gate_missing_files = {
    "profiles/qa-gone-gate.json": json.dumps({"model": "openai/gpt-4o-mini", "api_key": "sk-inline", "provider_connection_id": MISSING_GATE, "schema_version": 1}),
    "profiles/qa-gone-plain.json": json.dumps({"model": "openai/gpt-4o-mini", "api_key": "sk-inline", "provider_connection_id": "0" * 32, "schema_version": 1}),
}
gate_missing = [
    post("activate a profile on a missing protected connection", f"{P}/qa-gone-gate/activate"),
    step("settings unchanged", "GET", S),
    post("activate a profile on a missing ordinary connection", f"{P}/qa-gone-plain/activate"),
    step("settings take its own key", "GET", S),
]

KEYED = {"session_key": True, "secret_key": SECRET_KEY}
scenarios = [
    {"name": "catalog", "config": KEYED, "steps": catalog},
    {"name": "subscription login", "config": KEYED, "files": subscription_files, "steps": subscription},
    {"name": "corrupt subscription login", "config": KEYED, "files": {"auth/openai_oauth.json": "{not json"}, "steps": corrupt_subscription},
    {"name": "provider connections", "config": KEYED, "steps": conn},
    {"name": "protected connections", "config": KEYED, "steps": gate},
    {"name": "profiles on missing protected connections", "config": KEYED, "files": gate_missing_files, "steps": gate_missing},
    {
        "name": "connections under a lost key",
        "config": KEYED,
        "files": {"provider-connections/provider_connections.json": lost_connections, "profiles/qa-linked.json": linked_profile},
        "steps": conn_lost,
    },
    {
        "name": "connections under a previous key",
        "config": {"session_key": True, "secret_key": SECRET_KEY, "previous_secret_keys": [OTHER_KEY]},
        "files": {"provider-connections/provider_connections.json": lost_connections, "profiles/qa-linked.json": linked_profile},
        "steps": conn_previous,
    },
    {
        "name": "plaintext connections, then a cipher",
        "config": KEYED,
        "files": {"provider-connections/provider_connections.json": plain_connections, "profiles/qa-linked.json": linked_profile},
        "steps": conn_plain,
    },
] + [
    {
        "name": f"connections file: {label}",
        "config": KEYED,
        "files": {"provider-connections/provider_connections.json": content, "profiles/qa-linked.json": linked_profile},
        "steps": corrupt_conn_steps(label),
    }
    for label, content in [
        ("not JSON", "{not json"),
        ("a list", "[]"),
        ("newer schema", json.dumps({"schema_version": 2, "connections": []})),
        ("string schema", json.dumps({"schema_version": "1", "connections": []})),
        ("invalid entries", json.dumps({"connections": [{"id": "qa-conn-a", "display_name": "", "created_at": "x"}, {"id": "qa-conn-b"}]})),
        ("connections not a list", json.dumps({"connections": {"a": 1}})),
        ("empty", ""),
    ]
] + [
    {"name": "profiles", "config": KEYED, "files": {"agent-profiles/qa-agent.json": agent_profile, "agent-profiles/qa-acp.json": acp_agent_profile, "agent-profiles/qa-agent2.json": second_referrer, "profiles/qa-keep.json": json.dumps({"model": "openai/qa-keep"})}, "steps": profiles},
    {"name": "corrupt profiles", "config": KEYED, "files": corrupt_profiles, "steps": corrupt},
    {
        "name": "a profile whose connection id is a number",
        "config": KEYED,
        "files": {"profiles/qa-linked-number.json": json.dumps({"model": "openai/qa", "provider_connection_id": 7})},
        "steps": [get("list", P), get("get", f"{P}/qa-linked-number"), post("save over", f"{P}/qa-linked-number", {"llm": {"model": "openai/qa"}}), get("list after", P)],
    },
    {"name": "limits", "config": KEYED, "files": limit_files, "steps": limits},
    {"name": "profiles under a lost key", "config": KEYED, "files": lost_key_profiles, "steps": lost_key},
    {
        "name": "profiles under a previous key",
        "config": {"session_key": True, "secret_key": SECRET_KEY, "previous_secret_keys": [OTHER_KEY]},
        "files": lost_key_profiles,
        "steps": previous_key,
    },
    {"name": "no cipher, open", "config": {"session_key": False, "secret_key": None}, "steps": no_cipher},
    {"name": "signed tokens", "config": {"jwt": True, "secret_key": SECRET_KEY}, "steps": readers},
]

only = os.environ.get("QA_ONLY")
result = {
    "generated_from": {
        "openhands-sdk": version("openhands-sdk"),
        "openhands-agent-server": version("openhands-agent-server"),
        "litellm": version("litellm"),
    },
    "session_key": SESSION_KEY,
    "scenarios": [run(s) for s in scenarios if not only or only in s["name"]],
}
json.dump(result, sys.stdout, ensure_ascii=False, indent=1)
print()
sys.stdout.flush()
# The server leaves non-daemon threads (tool preload) behind; do not wait.
os._exit(0)
