"""Record the Python server's `POST /api/mcp/test`, for actor-box tests.

The probe the UI's "Add custom server" dialog runs (`mcp_router.py`):
connect to one MCP server, list its tools, optionally call one, and
report `ok` with the tools or `ok: false` with an error and its kind.

Each scenario starts an in-process server (`create_app`, FastAPI's
TestClient) on a fresh temporary directory. The MCP server is the test
server `test/support/mcp/stdio_server.exs`, named `{server}` in the
recorded bodies, over stdio or, with `http`, over HTTP on port 47813
(started by the scenario with `MCP_TOKEN` set to its `token`). Steps run in
order: `put_secret` saves a secret first, every other step POSTs its
`body` (a JSON text, or `raw` bytes) and records the status and the JSON
answer. `env` is set in the server's environment for the scenario.

With `secret_key`, the server has a cipher; `{encrypt:TEXT}` in a body is
TEXT encrypted with it (the token is recorded as sent, so the replay
decrypts the same bytes).

Run with the agent-server's venv, Elixir on PATH:
  cd /tmp
  OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_mcp_test_http.py > $ACTOR_BOX/test/fixtures/mcp_test_http.json
"""

import json
import os
import re
import signal
import subprocess
import sys
import tempfile
import time
from importlib.metadata import version
from pathlib import Path

from fastapi.testclient import TestClient

from openhands.agent_server.api import create_app
from openhands.agent_server.config import Config
from openhands.sdk.utils.cipher import Cipher
from pydantic import SecretStr

SESSION_KEY = "qa-mcp-test-session-key"
SECRET_KEY = "qa-mcp-test-secret-key"
SERVER = str(Path(__file__).resolve().parents[2] / "test/support/mcp/stdio_server.exs")
PORT = 47813
TOKEN = "secret-token-value"
URL = f"http://127.0.0.1:{PORT}"


def stdio(**extra):
    return {"command": "elixir", "args": ["{server}"], **extra}


def body(server, **extra):
    return json.dumps({"server": server, **extra})


SCENARIOS = [
    {
        "name": "a server over stdio",
        "steps": [
            {"body": body(stdio())},
            {"body": body({"type": "stdio", **stdio()}, tool_call={"name": "echo", "arguments": {"text": "hi"}})},
            {"body": body(stdio(), tool_call={"name": "nope"})},
            {"body": body(stdio(), tool_call={"name": "fail", "arguments": {"why": "on purpose"}})},
            {"body": body(stdio(), tool_call={"name": "picture"})},
            {"body": body(stdio(), name="  ", tool_call={"name": "add", "arguments": {"a": 1}})},
            {"body": body(stdio(env={"MCP_EXTRA_TOOLS": "1"}), timeout=1, tool_call={"name": "sleep", "arguments": {"ms": 3000}})},
            {"body": body({"transport": "stdio", "command": "/nonexistent/mcp-server", "args": []})},
            {"body": body({"command": "false"})},
            {"body": body(stdio(cwd="/nonexistent/workdir"))},
            {"body": body(stdio(cwd="/etc/hostname"))},
            {"body": body({"command": "sleep", "args": ["30"]}, name="slow one", timeout=1)},
            {"body": body({"command": "sleep", "args": ["30"]}, name="  ", timeout=1)},
            {"body": body({"command": "/nonexistent/ghp_abcdefghijklmnopqrstuvwxyz", "args": ["api_key='x'"]})},
            {"body": body({"command": "sh", "args": ["-c", "echo not json; sleep 30"]}, timeout=1.5)},
        ],
    },
    {
        "name": "secret references",
        "env": {"QA_PROBE_LONG": "long-env-value", "QA_PROBE_SHORT": "short"},
        "steps": [
            {"put_secret": {"name": "MY_TOKEN", "value": TOKEN}},
            {"put_secret": {"name": "MY_UNICODE", "value": "pässwörd \"quoted\" 😀"}},
            {"body": body(stdio(env={"MCP_EXTRA_TOOLS": "1", "PROBE_TOKEN": "${MY_TOKEN}"}), tool_call={"name": "getenv", "arguments": {"name": "PROBE_TOKEN"}})},
            {"body": body(stdio(), tool_call={"name": "echo", "arguments": {"text": f"plain {TOKEN}, json \\\"{TOKEN}\\\", encoded secret%2dtoken%2Dvalue, plus secret-token-value"}})},
            {"body": body(stdio(env={"X": "${MY_TOKEN}"}), tool_call={"name": "echo", "arguments": {"text": f"plain {TOKEN}"}})},
            {"body": body(stdio(env={"U": "${MY_UNICODE}"}), tool_call={"name": "echo", "arguments": {"text": "p\\u00e4ssw\\u00f6rd \\\"quoted\\\" \\ud83d\\ude00 and p%C3%A4ssw%C3%B6rd+%22quoted%22+%F0%9F%98%80 and pässwörd \"quoted\" 😀"}})},
            {"body": body(stdio(env={"A": "${MISSING_B}", "B": "${MISSING_A} ${MISSING_B}"}))},
            {"body": body(stdio(env={"MCP_EXTRA_TOOLS": "1", "PROBE_D": "${QA_PROBE_UNSET:-fallback}"}), tool_call={"name": "getenv", "arguments": {"name": "PROBE_D"}})},
            {"body": body(stdio(env={"MCP_EXTRA_TOOLS": "1", "PROBE_L": "${QA_PROBE_LONG}"}), tool_call={"name": "getenv", "arguments": {"name": "PROBE_L"}})},
            {"body": body(stdio(env={"MCP_EXTRA_TOOLS": "1", "PROBE_S": "${QA_PROBE_SHORT}"}), tool_call={"name": "getenv", "arguments": {"name": "PROBE_S"}})},
            {"body": body({"command": "/nonexistent/${MY_TOKEN}"})},
            {"body": body({"type": "http", "url": "${QA_PROBE_UNSET:-}"})},
            {"body": body({"command": "${QA_PROBE_UNSET:-}"})},
        ],
    },
    {
        "name": "a server over HTTP",
        "http": {"token": TOKEN},
        "steps": [
            {"put_secret": {"name": "MY_TOKEN", "value": TOKEN}},
            {"body": body({"url": URL + "/mcp", "auth": {"strategy": "bearer", "value": "${MY_TOKEN}"}}, tool_call={"name": "echo", "arguments": {"text": f"the token is {TOKEN}"}})},
            {"body": body({"type": "shttp", "url": URL + "/mcp", "headers": {"Authorization": "Bearer ${MY_TOKEN}"}})},
            {"body": body({"url": URL + "/mcp"})},
            {"body": body({"url": URL + "/mcp", "headers": {"Authorization": "Bearer wrong"}})},
            {"body": body({"url": URL + "/nothere", "headers": {"Authorization": f"Bearer {TOKEN}"}})},
            {"body": body({"type": "sse", "url": URL + "/sse", "headers": {"Authorization": "Bearer ${MY_TOKEN}"}}, tool_call={"name": "add", "arguments": {"a": 2, "b": 3}})},
            {"body": body({"type": "sse", "url": URL + "/sse", "headers": {"Authorization": "Bearer wrong"}})},
            {"body": body({"url": URL + "/mcp", "auth": {"strategy": "basic", "username": "u", "password": "${MY_TOKEN}"}})},
            {"body": body({"url": "http://127.0.0.1:1/mcp"}, timeout=5)},
            {"body": body({"type": "sse", "url": "http://127.0.0.1:1/sse"}, timeout=5)},
            {"body": body({"type": "http", "url": "ftp://example.com/mcp"})},
            {"body": body({"type": "sse", "url": "ftp://example.com/sse"})},
        ],
    },
    {
        "name": "encrypted values",
        "secret_key": True,
        "steps": [
            {"body": body(stdio(env={"MCP_EXTRA_TOOLS": "1", "PROBE_E": "{encrypt:decrypted-value}"}), tool_call={"name": "getenv", "arguments": {"name": "PROBE_E"}})},
        ],
    },
    {
        "name": "requests refused",
        "steps": [
            {"body": "{}"},
            {"body": body({"command": ""})},
            {"body": body({"type": "ws", "url": "x"})},
            {"body": body({"url": "http://x", "headers": {"authorization": "a"}, "auth": {"strategy": "bearer", "value": "t"}})},
            {"body": body({"command": "x", "authentication": {}})},
            {"body": body({"command": "x"}, timeout=0)},
            {"body": body({"command": "x"}, timeout=121)},
            {"body": body({"command": "x"}, name="n" * 129)},
            {"body": body({"command": "x"}, name="")},
            {"body": body({"url": "http://x", "auth": "token"})},
            {"body": body({"url": "http://x", "auth": {"strategy": "nope"}})},
            {"body": body({"command": "x"}, tool_call={"arguments": {}})},
            {"body": body({"command": "x", "args": "not a list", "env": {"K": 1}})},
            {"body": body({"type": "sse"})},
            {"body": "[1]"},
            {"raw": "not json"},
        ],
    },
]


class HTTPServer:
    def __init__(self, token):
        env = dict(os.environ, MCP_TOKEN=token)
        self.proc = subprocess.Popen(
            ["elixir", SERVER, "--http", str(PORT)],
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
        )
        if self.proc.stdout.readline().strip() != b"listening":
            raise SystemExit("the MCP test server did not start")

    def stop(self):
        try:
            os.killpg(self.proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        self.proc.wait(timeout=10)


def run(scenario):
    root = Path(tempfile.mkdtemp(prefix="qa-mcp-test-")).resolve()
    os.environ["OH_PERSISTENCE_DIR"] = str(root / ".openhands")
    os.environ["OPENHANDS_AGENT_SERVER_CONFIG_PATH"] = str(root / "config.json")
    saved_env = {k: os.environ.get(k) for k in scenario.get("env", {})}
    os.environ.update(scenario.get("env", {}))
    kwargs = {
        "session_api_keys": [SESSION_KEY],
        "conversations_path": root / "conversations",
        "workspace_root": root / "workspace",
    }
    cipher = None
    if scenario.get("secret_key"):
        kwargs["secret_key"] = SECRET_KEY
        cipher = Cipher(SECRET_KEY)

    http = HTTPServer(scenario["http"]["token"]) if scenario.get("http") else None
    steps = []
    try:
        with TestClient(create_app(Config(**kwargs)), raise_server_exceptions=False) as client:
            headers = {"X-Session-API-Key": SESSION_KEY}
            for step in scenario["steps"]:
                out = dict(step)
                if "put_secret" in step:
                    response = client.put("/api/settings/secrets", json=step["put_secret"], headers=headers)
                    assert response.status_code == 200, response.text
                    steps.append(out)
                    continue
                if "raw" in step:
                    sent = step["raw"]
                else:
                    sent = re.sub(r"\{encrypt:([^}]*)\}", lambda m: cipher.encrypt(SecretStr(m.group(1))), step["body"])
                    out["body"] = sent
                started = time.monotonic()
                response = client.post(
                    "/api/mcp/test",
                    content=sent.replace("{server}", SERVER).encode(),
                    headers={**headers, "Content-Type": "application/json"},
                )
                out["status"] = response.status_code
                out["response"] = json.loads(response.text.replace(SERVER, "{server}"))
                out["seconds"] = round(time.monotonic() - started, 1)
                steps.append(out)
    finally:
        if http:
            http.stop()
        for k, v in saved_env.items():
            if v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = v
    return {"name": scenario["name"], **{k: v for k, v in scenario.items() if k in ("env", "http", "secret_key")}, "steps": steps}


def main():
    names = sys.argv[1:]
    scenarios = [run(s) for s in SCENARIOS if not names or s["name"] in names]
    json.dump(
        {
            "generated_from": {
                "openhands-agent-server": version("openhands-agent-server"),
                "openhands-sdk": version("openhands-sdk"),
                "fastmcp": version("fastmcp"),
                "mcp": version("mcp"),
            },
            "session_key": SESSION_KEY,
            "secret_key": SECRET_KEY,
            "port": PORT,
            "scenarios": scenarios,
        },
        sys.stdout,
        indent=1,
        ensure_ascii=False,
    )
    sys.stdout.write("\n")


if __name__ == "__main__":
    main()
