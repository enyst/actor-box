"""Answer conversation read requests with the Python server, for a live check.

Starts an in-process server (`create_app`, FastAPI's TestClient) on the
conversations directory given as the first argument (the startup scan
reads it as it is), sends each path read from stdin (a JSON list) as a GET
with the session key, and prints the answers as a JSON list of
`{"status": ..., "body": ...}`, the body as text.

Used by test/actor_box/conversations_http_test.exs (tagged :python):
  ACTOR_BOX_PYTHON=$AGENT_SERVER/.venv/bin/python mix test --only python
"""

import json
import os
import sys
import tempfile
from pathlib import Path

conversations = Path(sys.argv[1])
os.environ["OH_PERSISTENCE_DIR"] = tempfile.mkdtemp(prefix="qa-conv-check-")

from fastapi.testclient import TestClient  # noqa: E402

from openhands.agent_server.api import create_app  # noqa: E402
from openhands.agent_server.config import Config  # noqa: E402

KEY = "qa-check-key"
paths = json.load(sys.stdin)
config = Config(session_api_keys=[KEY], conversations_path=conversations, preload_tools=False)
answers = []
with TestClient(create_app(config), raise_server_exceptions=False) as client:
    for path in paths:
        response = client.get(path, headers={"X-Session-API-Key": KEY})
        answers.append({"status": response.status_code, "body": response.text})
json.dump(answers, sys.stdout, ensure_ascii=False)
print()
sys.stdout.flush()
os._exit(0)
