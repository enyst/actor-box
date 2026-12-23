"""settings.json cases from the Python server, for ActorBox.Settings' tests.

Each case is a settings.json document and what the Python server makes of
it: PersistedSettings.from_persisted under a cipher context (the fixed key,
the key with a previous one, a wrong key, or none; strict or not), then
model_dump(mode="json") in each secret mode, or pydantic's errors, or the
exception Python raises. Plus FileSettingsStore's verdicts and the bytes it
writes for a plaintext save.

Run with the agent-server's venv:
  cd /tmp
  OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_settings.py > $ACTOR_BOX/test/fixtures/settings_pydantic.json
"""

import copy
import datetime
import json
import os
import sys
import tempfile
from pathlib import Path

from pydantic import SecretStr, ValidationError

from openhands.agent_server.persistence.models import PersistedSettings
from openhands.agent_server.persistence.store import (
    FileSettingsStore,
    SettingsFileUnreadableError,
)
from openhands.sdk.utils.cipher import Cipher
from openhands.sdk.utils.pydantic_secrets import (
    SecretDecryptionError,
    cipher_context,
    client_context,
)

KEY = "actor-box test key: not a secret"
OLD = "an older key"
WRONG = "some other key"

CIPHERS = {
    None: None,
    "current": Cipher(KEY),
    "both": Cipher(KEY, [OLD]),
    "old": Cipher(OLD),
    "wrong": Cipher(WRONG),
}

NOW = datetime.datetime.now(datetime.UTC)


def scrub(value):
    """current_datetime values made from the clock at load become "<now>"."""
    if isinstance(value, dict):
        out = {}
        for key, item in value.items():
            if key == "current_datetime" and isinstance(item, str):
                try:
                    when = datetime.datetime.fromisoformat(item.replace("Z", "+00:00"))
                    if abs((when - NOW).total_seconds()) < 86400:
                        item = "<now>"
                except ValueError:
                    pass
            out[key] = scrub(item)
        return out
    if isinstance(value, list):
        return [scrub(item) for item in value]
    return value


def errors_json(exc):
    return json.loads(json.dumps(exc.errors(include_url=False), default=repr))


def dumps(settings):
    """The dump in each secret mode; redact and encrypted only when they
    differ from plaintext (the settings have a secret)."""
    plaintext = scrub(settings.model_dump(mode="json", context=client_context("plaintext")))
    out = {"plaintext": plaintext}
    redact = scrub(settings.model_dump(mode="json"))
    if redact != plaintext:
        out["redact"] = redact
        out["encrypted"] = scrub(settings.model_dump(mode="json", context=cipher_context(CIPHERS["current"])))
    return out


def load_case(name, document, cipher=None, strict=False):
    context = cipher_context(CIPHERS[cipher], strict=strict)
    case = {"name": name, "file": document, "cipher": cipher, "strict": strict}
    try:
        settings = PersistedSettings.from_persisted(copy.deepcopy(document), context=context)
        case["dumps"] = dumps(settings)
    except ValidationError as e:
        case["errors"] = errors_json(e)
    except SecretDecryptionError as e:
        case["exception"] = {"type": "SecretDecryptionError", "message": str(e)}
    except Exception as e:  # noqa: BLE001 - what Python raises is the expectation
        case["exception"] = {"type": type(e).__name__, "message": str(e)}
    return case


# A realistic settings file, written by the Python server under the fixed key.
PLAIN = {
    "agent_settings": {
        "agent_kind": "openhands",
        "llm": {
            "model": "anthropic/claude-sonnet-4-5",
            "api_key": "sk-ant-ä-secret",
            "base_url": "https://example.invalid/v1",
            "aws_access_key_id": "AKIA-test",
            "temperature": 0.2,
            "max_output_tokens": 4096,
            "extra_headers": {"X-Team": "café ✅"},
            "litellm_extra_body": {"tags": ["a", "b"], "n": 1.5},
            "capability_overrides": {"vision": True, "mode": "x"},
            "is_subscription": True,
        },
        "tools": [{"name": "terminal"}, {"name": "file_editor", "params": {"x": 1}}],
        "meta_profile_llms": {"fast": {"model": "gpt-5-mini", "api_key": "sk-fast"}},
        "mcp_config": {
            "fetch": {"command": "uvx", "args": ["mcp-server-fetch"], "env": {"TOKEN": "tok-1", "EMPTY": ""}},
            "remote": {
                "url": "https://mcp.example.invalid/mcp",
                "transport": "http",
                "headers": {"X-Key": "hdr-secret"},
                "auth": {"strategy": "bearer", "value": "bearer-secret"},
                "enabled": False,
            },
            "oauth": {
                "url": "https://oauth.example.invalid/mcp",
                "auth": {
                    "strategy": "oauth2",
                    "authentication": {"type": "oauth", "client_id": "cid", "client_secret": "csecret", "scopes": ["a", "b"]},
                    "state": {
                        "tokens": {"access_token": "at", "refresh_token": "rt", "token_type": "Bearer", "expires_in": 3600},
                        "client_info": {"client_secret": "cs2", "client_id": "cid2"},
                        "token_expires_at": 1700000000.5,
                    },
                },
            },
            "basic": {"url": "https://basic.example.invalid", "auth": {"strategy": "basic", "username": "u", "password": "p"}},
            "hdr": {"url": "https://hdr.example.invalid", "auth": {"strategy": "header", "headers": {"X-A": "1", "X-B": "2"}}},
        },
        "agent_context": {
            "system_message_suffix": "Be brief. 日本語",
            "load_memory": True,
            "disabled_skills": ["gone"],
            "skills": [
                {"name": "kept", "content": "Do the thing."},
                {"name": "gone", "content": "Disabled."},
            ],
            "secrets": {
                "PLAIN": "plain-secret",
                "BLANK": "",
                "STATIC": {"kind": "StaticSecret", "value": "static-secret", "description": "d"},
                "LOOKUP": {
                    "kind": "LookupSecret",
                    "url": "https://secrets.example.invalid/x",
                    "headers": {"Authorization": "Bearer lookup", "X-Trace": "t"},
                },
            },
            "current_datetime": "2026-01-01T00:00:00Z",
        },
        "condenser": {"condenser_kind": "agent_reset", "warning_thresholds": [0.5, 0.9]},
        "verification": {"critic_enabled": True, "critic_api_key": "critic-secret"},
    },
    "conversation_settings": {"max_iterations": 120, "confirmation_mode": True, "worktree_base": "ref", "worktree_base_ref": "main"},
    "active_profile": "work",
    "experimental_features": {"intelligent_ui": True},
    "intelligent_ui": {"helper_profile": "fast", "daily_limit": 1},
    "misc_settings": {"git": {"name": "Ann", "email": "ann@example.invalid"}, "list": [1, 2.5, None, 1e100, -0.0], "text": "🙂 tab\t ctl\u0001 del\x7f quote\" back\\\\"},
    "marketplaces": [{"name": "m", "source": "github:o/r", "repo_path": "sub/dir", "trusted": True}],
}


def saved_file(plain, cipher_name):
    with tempfile.TemporaryDirectory() as tmp:
        store = FileSettingsStore(tmp, cipher=CIPHERS[cipher_name])
        store.save(PersistedSettings.from_persisted(copy.deepcopy(plain)))
        text = (Path(tmp) / "settings.json").read_text(encoding="utf-8")
        mode = oct((Path(tmp) / "settings.json").stat().st_mode & 0o777)
        dir_mode = oct(Path(tmp).stat().st_mode & 0o777)
    return text, mode, dir_mode


encrypted_text, file_mode, dir_mode = saved_file(PLAIN, "current")
encrypted_doc = json.loads(encrypted_text)
old_text, _, _ = saved_file(PLAIN, "old")
old_doc = json.loads(old_text)
plain_text, _, _ = saved_file(PLAIN, None)

ACP = {
    "schema_version": 8,
    "agent_settings": {
        "schema_version": 11,
        "agent_kind": "acp",
        "acp_server": "codex",
        "acp_model": "gpt-5",
        "acp_args": ["--x"],
        "mcp_config": {"s": {"command": "run", "env": {"K": "v"}}},
        "agent_context": {"secrets": {"OPENAI_API_KEY": "sk-acp"}, "current_datetime": "2026-01-01T00:00:00Z"},
        "verification": {"critic_api_key": "ck"},
    },
}

# Older schema versions, to run the migrations.
MIGRATIONS = {
    "v0 file, legacy agent": {
        "agent_settings": {
            "llm": {"model": "gpt-4o", "api_key": "k0", "log_completions": True, "modify_params": False},
            "verification": {"confirmation_mode": True, "security_analyzer": "llm", "critic_enabled": False},
            "enable_sub_agents": True,
            "enable_switch_llm_tool": False,
        },
        "conversation_settings": {"max_iterations": 7},
    },
    "v1 agent_kind llm": {
        "schema_version": 1,
        "agent_settings": {"schema_version": 1, "agent_kind": "llm", "llm": {"model": "gpt-4o"}},
        "misc_settings": {"a": 1},
    },
    "v3 litellm proxy model": {
        "schema_version": 2,
        "agent_settings": {
            "schema_version": 3,
            "llm": {"model": "litellm_proxy/claude-sonnet-4-5-20250929", "base_url": "https://llm-proxy.app.all-hands.dev/"},
            "meta_profile_llms": {"p": {"model": "m", "log_completions": False}},
        },
    },
    "v3 openhands model with proxy url": {
        "agent_settings": {"schema_version": 3, "llm": {"model": "openhands/x", "base_url": "https://llm-proxy.app.all-hands.dev/v1?q=1"}},
    },
    "v4 mcp config shapes": {
        "schema_version": 3,
        "agent_settings": {
            "schema_version": 4,
            "mcp_config": {
                "mcpServers": {
                    "a": {"url": "https://a.invalid", "auth": "bearer-token", "type": "shttp", "extra": 1},
                    "b": {"url": "https://b.invalid", "api_key": "ak", "transport": "sse"},
                    "c": {"url": "https://c.invalid", "headers": {"Authorization": "Bearer hdr", "X-Y": "z"}},
                    "d": {"url": "https://d.invalid", "headers": {"authorization": "Token abc"}},
                    "e": {
                        "url": "https://e.invalid",
                        "auth": "oauth",
                        "authentication": {"client_id": "x"},
                        "oauth_credentials": {
                            "mcp-oauth-token": {"k/tokens": {"value": {"access_token": "AT", "token_type": "Bearer"}}},
                            "mcp-oauth-client-info": {"other": {"client_id": "ci", "client_secret": "cs"}},
                            "mcp-oauth-token-expiry": {"k/token_expiry": {"expires_at": 12.5}},
                        },
                    },
                    "sse": {"url": "https://mcp.linear.app/sse", "transport": "sse"},
                    "stdio": {"command": "npx", "args": ["-y", "x"], "env": {"A": "1"}},
                    "f": {"url": "https://f.invalid", "auth": {"strategy": "oauth2", "credentials": {"mcp-oauth-token": {"t": {"access_token": "AT2"}}}}},
                }
            },
        },
    },
    "v4 bare server map": {
        "agent_settings": {"schema_version": 4, "mcp_config": {"x": {"url": "https://x.invalid", "auth": "tok", "unknown": 1}}},
    },
    "v6 acp with llm": {
        "schema_version": 4,
        "agent_settings": {"schema_version": 6, "agent_kind": "acp", "llm": {"model": "m"}, "acp_server": "claude-code"},
    },
    "v7 tool switches with tools": {
        "schema_version": 5,
        "agent_settings": {
            "schema_version": 7,
            "tools": [{"name": "terminal"}, {"name": "SwitchLLMTool"}],
            "enable_switch_llm_tool": "no",
            "enable_sub_agents": 1,
        },
    },
    "v7 empty tools": {"agent_settings": {"schema_version": 7, "tools": [], "enable_switch_llm_tool": True}},
    "v7 sub agents only": {"agent_settings": {"schema_version": 7, "enable_sub_agents": True}},
    "v9 mcp server without endpoint": {
        "schema_version": 6,
        "agent_settings": {"schema_version": 9, "mcp_config": {"empty": {"enabled": True}, "ok": {"command": "c"}}},
    },
    "v10 log_completions": {
        "schema_version": 7,
        "agent_settings": {"schema_version": 10, "llm": {"model": "m", "log_completions": True}},
        "conversation_settings": {"schema_version": 0, "worktree_base": "current_branch"},
    },
    "schema_version falsy": {"schema_version": False, "agent_settings": {"schema_version": None}},
}

OK = {
    "empty object": {},
    "unknown top-level keys": {"bogus": 1, "active_profile": None},
    "llm coercions": {
        "agent_settings": {
            "llm": {
                "model": "azure/gpt",
                "num_retries": "3",
                "timeout": 12,
                "temperature": "0.5",
                "stream": "yes",
                "top_k": 4,
                "seed": 7.0,
                "unknown": "ignored",
                "log_completions_to_file": 1,
                "api_key": "**********",
                "aws_secret_access_key": "  ",
                "is_subscription": "false",
            }
        }
    },
    "openai base url": {"agent_settings": {"llm": {"model": "openai/gpt-4o", "base_url": "https://api.openai.com/", "timeout": None}}},
    "condensers": {"agent_settings": {"condenser": {"condenser_kind": "no_op", "enabled": False, "max_size": 5}}},
    "default condenser kind": {"agent_settings": {"condenser": {"max_size": 100}}},
    "meta profile": {
        "agent_settings": {
            "meta_profile": {"classifier_model": "c", "prompt_template": "{{ instance_text }}", "model_table": "t"},
            "active_meta_profile": "mp",
        }
    },
    "oauth state dropped when empty": {
        "agent_settings": {"mcp_config": {"o": {"url": "https://o.invalid", "auth": {"strategy": "oauth2", "state": {"tokens": {"refresh_token": "r"}}}}}}
    },
    "acp file": ACP,
    "float specials": {"intelligent_ui": {"daily_limit": "inf"}, "misc_settings": {"x": float("nan")}},
}

INVALID = {
    "root list": [],
    "root string": "x",
    "schema_version string": {"schema_version": "3"},
    "schema_version float": {"schema_version": 2.0},
    "schema_version true": {"schema_version": True},
    "schema_version newer": {"schema_version": 99},
    "agent_settings int": {"agent_settings": 5},
    "agent kind bogus": {"agent_settings": {"agent_kind": "bogus"}},
    "agent schema newer": {"agent_settings": {"schema_version": 12}},
    "agent schema negative": {"agent_settings": {"schema_version": -1}},
    "agent schema string": {"agent_settings": {"schema_version": "x"}},
    "llm empty model": {"agent_settings": {"llm": {"model": ""}}},
    "llm int model": {"agent_settings": {"llm": {"model": 5}}},
    "llm field errors": {
        "agent_settings": {
            "llm": {"model": "m", "num_retries": "abc", "temperature": -1, "top_p": 2, "reasoning_effort": "max", "max_input_tokens": 0}
        }
    },
    "llm api_key int": {"agent_settings": {"llm": {"model": "m", "api_key": 5}}},
    "llm log_completions conflict": {"agent_settings": {"llm": {"model": "m", "log_completions": True, "log_completions_to_file": False}}},
    "llm log_completions not bool": {"agent_settings": {"llm": {"model": "m", "log_completions": "maybe"}}},
    "llm not a dict": {"agent_settings": {"llm": "gpt"}},
    "thresholds descending": {"agent_settings": {"condenser": {"condenser_kind": "agent_reset", "warning_thresholds": [0.9, 0.5]}}},
    "thresholds out of range": {"agent_settings": {"condenser": {"condenser_kind": "agent_reset", "warning_thresholds": [0, 0.5]}}},
    "condenser kind bogus": {"agent_settings": {"condenser": {"condenser_kind": "nope"}}},
    "condenser bounds": {"agent_settings": {"condenser": {"max_size": 3, "minimum_progress": 1.0, "keep_first": -1}}},
    "mcp no endpoint": {"agent_settings": {"mcp_config": {"x": {"enabled": True}}}},
    "mcp stdio without command": {"agent_settings": {"mcp_config": {"x": {"transport": "stdio", "url": "https://x.invalid"}}}},
    "mcp extra field": {"agent_settings": {"mcp_config": {"x": {"command": "a", "bogus": 1}}}},
    "mcp auth strategy bogus": {"agent_settings": {"mcp_config": {"x": {"url": "https://x.invalid", "auth": {"strategy": "magic"}}}}},
    "mcp auth no strategy": {"agent_settings": {"mcp_config": {"x": {"url": "https://x.invalid", "auth": {"value": "v"}}}}},
    "mcp auth not a dict": {"agent_settings": {"mcp_config": {"x": {"url": "https://x.invalid", "auth": "tok"}}}},
    "mcp empty url": {"agent_settings": {"mcp_config": {"x": {"url": "", "command": "c"}}}},
    "mcp auth with authorization header": {
        "agent_settings": {"mcp_config": {"x": {"url": "https://x.invalid", "headers": {"Authorization": "a"}, "auth": {"strategy": "none"}}}}
    },
    "mcp transport bogus": {"agent_settings": {"mcp_config": {"x": {"url": "https://x.invalid", "transport": "ws"}}}},
    "tool blank name": {"agent_settings": {"tools": [{"name": " "}]}},
    "tool missing name": {"agent_settings": {"tools": [{"params": {}}]}},
    "tools not a list": {"agent_settings": {"tools": {"name": "x"}}},
    "persona empty": {"agent_settings": {"persona": ""}},
    "removed tool switch": {"agent_settings": {"enable_sub_agents": True}},
    "duplicate skills": {"agent_settings": {"agent_context": {"skills": [{"name": "a", "content": "x"}, {"name": "a", "content": "y"}]}}},
    "meta profile without var": {"agent_settings": {"meta_profile": {"classifier_model": "c", "prompt_template": "no var"}}},
    "meta profile template and classes": {
        "agent_settings": {"meta_profile": {"classifier_model": "c", "prompt_template": "{{instance_text}}", "classes": [{"name": "n", "description": "d", "profile": "p"}]}}
    },
    "acp with llm": {"agent_settings": {"schema_version": 11, "agent_kind": "acp", "llm": {"model": "m"}}},
    "acp server bogus": {"agent_settings": {"agent_kind": "acp", "acp_server": "bogus", "acp_prompt_timeout": 0}},
    "conversation max_iterations": {"conversation_settings": {"max_iterations": 0}},
    "conversation ref without ref": {"conversation_settings": {"worktree_base": "ref"}},
    "conversation patterns": {"conversation_settings": {"worktree_branch_prefix": "-bad", "container_memory": "lots", "worktree_base_ref": "ok/ref"}},
    "conversation literal": {"conversation_settings": {"security_analyzer": "x", "default_runtime": 3}},
    "conversation newer": {"conversation_settings": {"schema_version": 5}},
    "conversation not a dict": {"conversation_settings": 5},
    "intelligent ui limit": {"intelligent_ui": {"daily_limit": -1}},
    "experimental not bool": {"experimental_features": {"a": "maybe", "b": "on"}},
    "misc not a dict": {"misc_settings": []},
    "marketplace repo path": {"marketplaces": [{"name": "m", "source": "s", "repo_path": "../x"}]},
    "marketplace missing source": {"marketplaces": [{"name": "m"}]},
    "marketplace absolute": {"marketplaces": [{"name": "m", "source": "s", "repo_path": "/abs"}]},
    "active profile int": {"active_profile": 5},
    "v11 removed tool switch": {"agent_settings": {"schema_version": 11, "enable_sub_agents": True, "enable_switch_llm_tool": False}},
    "v11 mcp no endpoint": {"agent_settings": {"schema_version": 11, "mcp_config": {"x": {"enabled": True}}}},
    "v11 mcp auth string": {"agent_settings": {"schema_version": 11, "mcp_config": {"x": {"url": "https://x.invalid", "auth": "tok"}}}},
    "v11 log_completions conflict": {
        "agent_settings": {"schema_version": 11, "llm": {"model": "m", "log_completions": True, "log_completions_to_file": False}}
    },
    "v11 log_completions not bool": {"agent_settings": {"schema_version": 11, "llm": {"model": "m", "log_completions": "maybe"}}},
    "secret source without kind": {"agent_settings": {"agent_context": {"secrets": {"A": {"value": "x"}}}}},
    "secret source bogus kind": {"agent_settings": {"agent_context": {"secrets": {"A": {"kind": "Nope", "value": "x"}}}}},
    "secret value int": {"agent_settings": {"agent_context": {"secrets": {"A": 5}}}},
    "capability override int": {"agent_settings": {"llm": {"model": "m", "capability_overrides": {"a": 2.5}}}},
}

cases = []
cases.append(load_case("saved file, current key", encrypted_doc, "current"))
cases.append(load_case("saved file, current key, strict", encrypted_doc, "current", strict=True))
cases.append(load_case("saved file, key and previous key", encrypted_doc, "both"))
cases.append(load_case("saved file, wrong key", encrypted_doc, "wrong"))
cases.append(load_case("saved file, wrong key, strict", encrypted_doc, "wrong", strict=True))
cases.append(load_case("saved file, no cipher", encrypted_doc, None))
cases.append(load_case("saved under the previous key, both keys", old_doc, "both"))
cases.append(load_case("plaintext file", json.loads(plain_text), None))
cases.append(load_case("plaintext file, with a cipher", json.loads(plain_text), "current"))
for name, document in MIGRATIONS.items():
    cases.append(load_case("migration: " + name, document, "current"))
for name, document in OK.items():
    cases.append(load_case(name, document, "current"))
for name, document in INVALID.items():
    cases.append(load_case("invalid: " + name, document, "current"))


# FileSettingsStore's verdicts on files.
def store_verdicts(text, cipher):
    with tempfile.TemporaryDirectory() as tmp:
        (Path(tmp) / "settings.json").write_bytes(text)
        store = FileSettingsStore(tmp, cipher=CIPHERS[cipher])
        out = {}
        for strict in (False, True):
            loaded = store.load(strict=strict)
            out[f"load_strict_{strict}".lower()] = "none" if loaded is None else "settings"
            try:
                loaded = store.load_existing(strict=strict)
                out[f"load_existing_strict_{strict}".lower()] = "none" if loaded is None else "settings"
            except SettingsFileUnreadableError as e:
                out[f"load_existing_strict_{strict}".lower()] = e.reason
    return out


store_cases = [
    {"name": "encrypted, current key", "bytes": encrypted_text, "cipher": "current"},
    {"name": "encrypted, wrong key", "bytes": encrypted_text, "cipher": "wrong"},
    {"name": "encrypted, no cipher", "bytes": encrypted_text, "cipher": None},
    {"name": "not JSON", "bytes": "{not json", "cipher": "current"},
    {"name": "BOM", "bytes": "\ufeff{}", "cipher": "current"},
    {"name": "invalid UTF-8", "bytes_latin1": "{\"a\": \"\xff\"}", "cipher": "current"},
    {"name": "invalid settings", "bytes": json.dumps({"conversation_settings": {"max_iterations": 0}}), "cipher": None},
    {"name": "newer schema", "bytes": json.dumps({"schema_version": 99}), "cipher": None},
    {"name": "empty object", "bytes": "{}", "cipher": None},
    {"name": "NaN literal", "bytes": "{\"misc_settings\": {\"x\": NaN}}", "cipher": None},
]
for case in store_cases:
    raw = case["bytes"].encode("utf-8") if "bytes" in case else case["bytes_latin1"].encode("latin-1")
    case["verdicts"] = store_verdicts(raw, case["cipher"])


# A plaintext file saved by Python from a file it loaded (byte comparison),
# and the rotation of tokens kept as given: a file loaded without a cipher
# keeps its tokens as plaintext, and an encrypted dump keeps a token under
# the current key and re-encrypts one under a previous key.
rotation_doc = {
    "agent_settings": {
        "llm": {"model": "m", "api_key": CIPHERS["current"].encrypt(SecretStr("current-token"))},
        "verification": {"critic_api_key": CIPHERS["old"].encrypt(SecretStr("old-token"))},
    }
}
rotated = PersistedSettings.from_persisted(copy.deepcopy(rotation_doc))
rotation = {
    "file": rotation_doc,
    "dump_both": scrub(rotated.model_dump(mode="json", context=cipher_context(CIPHERS["both"]))),
}

try:
    PersistedSettings.from_persisted(copy.deepcopy(PLAIN)).model_dump(mode="json", context=client_context("encrypted"))
    missing_cipher = None
except Exception as e:  # noqa: BLE001 - pydantic wraps it in a PydanticSerializationError
    missing_cipher = {"type": type(e).__name__, "is_missing_cipher": "MissingCipherError" in str(e)}

json.dump(
    {
        "key": KEY,
        "previous": OLD,
        "wrong": WRONG,
        "plain_settings": PLAIN,
        "plaintext_save": plain_text,
        "encrypted_save": encrypted_text,
        "file_mode": file_mode,
        "dir_mode": dir_mode,
        "cases": cases,
        "store": store_cases,
        "rotation": rotation,
        "missing_cipher": missing_cipher,
    },
    sys.stdout,
    ensure_ascii=False,
    indent=1,
    allow_nan=True,
)
print()
