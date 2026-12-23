"""Read a conversations directory's events with the Python server, for a live check.

Starts an in-process server (`create_app`, FastAPI's TestClient) on the
conversations directory given as the first argument and runs each step of
the JSON list in the file given second with the session key given third:

- `{"method", "path", "body"?}`: an HTTP request; answered as
  `{"status": ..., "body": ...}`, the body as text;
- `{"ws": path}`: a WebSocket (the key in the `X-Session-API-Key` header);
  answered as `{"frames": [...]}`, every text frame until the server has
  been quiet for a second, then `{"close": code, "reason": ...}` if it
  closed.

Prints the answers as one JSON list on the last line. Leaving the client
stops the service, which closes the conversations it loaded and releases
their leases, as a server shutting down does.

Used by test/actor_box/conversation_events_http_test.exs (tagged :python):
  ACTOR_BOX_PYTHON=$AGENT_SERVER/.venv/bin/python mix test --only python
"""

import json
import os
import sys
from pathlib import Path

import anyio
from fastapi.testclient import TestClient

from openhands.agent_server.api import create_app
from openhands.agent_server.config import Config

QUIET = 1.0

conversations = Path(sys.argv[1])
steps = json.loads(Path(sys.argv[2]).read_text())
key = sys.argv[3]


async def _receive(rx, timeout):
    with anyio.move_on_after(timeout):
        return await rx.receive()
    return None


def frames(ws):
    out = []
    while True:
        message = ws.portal.call(_receive, ws._send_rx, QUIET)
        if message is None:
            return out
        if message["type"] == "websocket.send":
            out.append(message["text"])
        elif message["type"] == "websocket.close":
            out.append({"close": message.get("code", 1000), "reason": message.get("reason") or ""})
            return out


config = Config(session_api_keys=[key], conversations_path=conversations, preload_tools=False)
answers = []
with TestClient(create_app(config), raise_server_exceptions=False) as client:
    for step in steps:
        headers = {"X-Session-API-Key": key}
        if "ws" in step:
            ws = client.websocket_connect(step["ws"], headers=headers)
            ws.__enter__()
            answers.append({"frames": frames(ws)})
            try:
                ws.__exit__(None, None, None)
            except Exception:
                pass
            continue
        kwargs = {"headers": headers}
        if "body" in step:
            kwargs["json"] = step["body"]
        response = client.request(step["method"], step["path"], **kwargs)
        answers.append({"status": response.status_code, "body": response.text})
json.dump(answers, sys.stdout, ensure_ascii=False)
print()
sys.stdout.flush()
os._exit(0)
