"""Record the Python server's VS Code routes, for actor-box tests.

`GET /api/vscode/url` and `/api/vscode/status` (`vscode_router.py`), and
their per-conversation forms under `/api/conversations/{id}/` (the runtime
router: the URL's folder defaults to the conversation's working dir).

Each scenario starts an in-process server (`create_app`, FastAPI's
TestClient, so its lifespan starts and stops the VS Code service) on a
fresh temporary directory. `CODE_SERVER_ROOT` points at a stand-in
code-server: `bin/code-server` exists, and `lib/node` is a shell script
that saves the JSON config it reads on stdin as `received.json`, says
"OpenHands editor ready" and waits. The service's random connection token
is recorded as `{token}`, the root as `{root}`. With `busy`, the port is
taken before the server starts.

Run with the agent-server's venv:
  cd /tmp
  OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_vscode_http.py > $ACTOR_BOX/test/fixtures/vscode_http.json
"""

import json
import os
import re
import socket
import sys
import tempfile
import time
from importlib.metadata import version
from pathlib import Path

from fastapi.testclient import TestClient

from openhands.agent_server.api import create_app
from openhands.agent_server.config import Config

SESSION_KEY = "qa-vscode-session-key"
PORT = 47815
CONVERSATION = "c0ffee01-0000-4000-8000-000000000001"

NODE = """#!/bin/sh
cat > "$(dirname "$0")/../received.json"
echo "OpenHands editor ready"
exec sleep 600
"""

URLS = [
    "/api/vscode/status",
    "/api/vscode/url",
    "/api/vscode/url?base_url=https://example.com/editor/",
    "/api/vscode/url?base_url=http://h:1&workspace_dir=/w s/a&b#c?d",
    "/api/vscode/url?workspace_dir=",
]

RUNTIME = [
    "/api/conversations/{conversation}/vscode/status",
    "/api/conversations/{conversation}/vscode/url",
    "/api/conversations/{conversation}/vscode/url?workspace_dir=/elsewhere",
    "/api/conversations/{conversation}/vscode/url?base_url=https://example.com",
    "/api/conversations/c0ffee02-0000-4000-8000-000000000002/vscode/url",
    "/api/conversations/c0ffee02-0000-4000-8000-000000000002/vscode/status",
    "/api/conversations/not-a-uuid/vscode/url",
]

SCENARIOS = [
    {"name": "disabled", "config": {"enable_vscode": False}, "paths": URLS + RUNTIME},
    {"name": "no code-server", "code_server": False, "paths": URLS},
    {"name": "running", "paths": URLS + RUNTIME},
    {"name": "running under a base path", "config": {"vscode_base_path": "/rt/vscode/"}, "paths": URLS},
    {"name": "port taken", "busy": True, "paths": URLS},
    {"name": "disabled by a string", "config": {"enable_vscode": "false"}, "paths": URLS[:2]},
    {"name": "a quoted port", "config": {"vscode_port": str(PORT)}, "paths": URLS[:2]},
]


def code_server(root):
    (root / "bin").mkdir(parents=True)
    (root / "bin" / "code-server").write_text("")
    (root / "lib").mkdir()
    node = root / "lib" / "node"
    node.write_text(NODE)
    node.chmod(0o755)


def norm(text, root, token):
    if token:
        text = text.replace(token, "{token}")
    text = text.replace(str(root), "{root}")
    return text


def run(scenario):
    with tempfile.TemporaryDirectory(prefix="actor-box-vscode-") as tmp:
        root = Path(tmp).resolve()
        cs = root / "code-server"
        if scenario.get("code_server", True):
            code_server(cs)
        os.environ["CODE_SERVER_ROOT"] = str(cs)
        busy = None
        if scenario.get("busy"):
            busy = socket.socket()
            busy.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            busy.bind(("localhost", PORT))
            busy.listen()
        config = Config(
            session_api_keys=[SESSION_KEY],
            conversations_path=root / "conversations",
            bash_events_dir=root / "bash_events",
            **{"vscode_port": PORT, **scenario.get("config", {})},
        )
        headers = {"X-Session-API-Key": SESSION_KEY}
        steps = []
        try:
            with TestClient(create_app(config)) as client:
                if any("{conversation}" in p for p in scenario["paths"]):
                    (root / "ws").mkdir()
                    created = client.post(
                        "/api/conversations",
                        headers=headers,
                        json={
                            "conversation_id": CONVERSATION,
                            "workspace": {"working_dir": str(root / "ws")},
                            "agent_settings": {"llm": {"model": "placeholder/model", "api_key": "k"}},
                        },
                    )
                    assert created.status_code in (200, 201), created.text
                token = None
                for path in scenario["paths"]:
                    answer = client.get(path.replace("{conversation}", CONVERSATION), headers=headers)
                    text = answer.text
                    if token is None:
                        found = re.search(r"tkn=([0-9a-f]{64})", text)
                        token = found and found.group(1)
                    steps.append({"path": path, "status": answer.status_code, "body": json.loads(norm(text, root, token))})
                received = cs / "received.json"
                got = json.loads(norm(received.read_text(), root, token)) if received.exists() else None
        finally:
            if busy:
                busy.close()
        return {"name": scenario["name"], "config": scenario.get("config", {}), "code_server": scenario.get("code_server", True), "busy": scenario.get("busy", False), "steps": steps, "received": got}


def main():
    names = sys.argv[1:]
    out = {
        "generator": "scripts/fixtures/gen_vscode_http.py",
        "openhands_agent_server": version("openhands-agent-server"),
        "session_key": SESSION_KEY,
        "port": PORT,
        "conversation": CONVERSATION,
        "scenarios": [],
    }
    for scenario in SCENARIOS:
        if names and scenario["name"] not in names:
            continue
        out["scenarios"].append(run(scenario))
        # The service's node waits on the port to go; give it a moment.
        time.sleep(0.5)
    print(json.dumps(out, indent=1, ensure_ascii=False))


if __name__ == "__main__":
    main()
