"""Act on a conversations directory with the Python server, for a live check.

Starts an in-process server (`create_app`, FastAPI's TestClient) on the
conversations directory given as the first argument, sends each request of
the JSON list in the file given second (`{"method", "path", "body"?}`) with
the session key given third, and prints the answers as a JSON list of
`{"status": ..., "body": ...}`, the body as text. Leaving the client stops
the service, which closes the conversations it loaded and releases their
leases, as a server shutting down does.

`OH_PERSISTENCE_DIR` is taken from the environment, so the server reads the
same (empty) settings as actor-box.

Used by test/actor_box/conversations_lifecycle_http_test.exs (tagged :python):
  ACTOR_BOX_PYTHON=$AGENT_SERVER/.venv/bin/python mix test --only python
"""

import json
import os
import sys
from pathlib import Path

from fastapi.testclient import TestClient

from openhands.agent_server.api import create_app
from openhands.agent_server.config import Config

conversations = Path(sys.argv[1])
steps = json.loads(Path(sys.argv[2]).read_text())
key = sys.argv[3]

config = Config(session_api_keys=[key], conversations_path=conversations, preload_tools=False)
answers = []
with TestClient(create_app(config), raise_server_exceptions=False) as client:
    for step in steps:
        kwargs = {"headers": {"X-Session-API-Key": key}}
        if "body" in step:
            kwargs["json"] = step["body"]
        response = client.request(step["method"], step["path"], **kwargs)
        answers.append({"status": response.status_code, "body": response.text})
json.dump(answers, sys.stdout, ensure_ascii=False)
print()
sys.stdout.flush()
os._exit(0)
