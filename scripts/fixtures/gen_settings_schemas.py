"""The two settings form schemas, as the Python server serves them.

Writes the bytes of `GET /api/settings/agent-schema` and
`GET /api/settings/conversation-schema` from an in-process server
(`export_agent_settings_schema()` and `ConversationSettings.export_schema()`
through FastAPI's response model), after checking that a second export gives
the same bytes. actor-box serves the files as they are.

Run with the agent-server's venv:
  cd /tmp
  OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_settings_schemas.py $ACTOR_BOX/priv/python
"""

import os
import sys
import tempfile
from pathlib import Path

os.environ["OH_PERSISTENCE_DIR"] = tempfile.mkdtemp()

from fastapi.testclient import TestClient  # noqa: E402

from openhands.agent_server.api import create_app  # noqa: E402
from openhands.agent_server.config import Config  # noqa: E402
from openhands.sdk.settings import (  # noqa: E402
    ConversationSettings,
    SettingsSchema,
    export_agent_settings_schema,
)

out = Path(sys.argv[1])
routes = {
    "agent_settings_schema.json": ("/api/settings/agent-schema", export_agent_settings_schema),
    "conversation_settings_schema.json": (
        "/api/settings/conversation-schema",
        ConversationSettings.export_schema,
    ),
}

with TestClient(create_app(Config(session_api_keys=["k"]))) as client:
    for filename, (path, export) in routes.items():
        response = client.get(path, headers={"X-Session-API-Key": "k"})
        assert response.status_code == 200, (path, response.status_code)
        assert response.headers["content-type"] == "application/json", path
        # The served bytes are the export dumped as JSON, and the export does
        # not change from one call to the next.
        first = SettingsSchema.model_validate_json(response.content)
        assert first == export() == export(), f"{path}: the export is not deterministic"
        again = client.get(path, headers={"X-Session-API-Key": "k"}).content
        assert again == response.content, f"{path}: two reads differ"
        (out / filename).write_bytes(response.content)
        print(f"{filename}: {len(response.content)} bytes", file=sys.stderr)

# The server leaves non-daemon threads (tool preload) behind; do not wait.
sys.stderr.flush()
os._exit(0)
