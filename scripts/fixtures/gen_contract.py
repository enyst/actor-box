"""Print the /openapi.json a fully loaded Python agent server serves."""
import json, os, sys, tempfile, threading, time
os.environ.setdefault("OH_PERSISTENCE_DIR", tempfile.mkdtemp(prefix="qa-contract-"))
from fastapi.testclient import TestClient
from openhands.agent_server import tool_preload_service
from openhands.agent_server.api import create_app
from openhands.agent_server.config import Config

# The document lists the tool schemas loaded by the time it is first built.
# The server goes on when the tool preload fails (no Chromium, say), and its
# document then lacks every tool the preload makes (579 schemas instead of
# 636 at 325dc3d), so refuse to print one unless the preload succeeded.
preloads = []
_start = tool_preload_service.ToolPreloadService.start


async def _recorded_start(self):
    result = await _start(self)
    preloads.append(result)
    return result


tool_preload_service.ToolPreloadService.start = _recorded_start

app = create_app(Config(session_api_keys=["k"]))
with TestClient(app) as client:
    main = threading.main_thread()
    deadline = time.time() + 120
    for t in threading.enumerate():
        if t is not main and not t.daemon:
            t.join(max(0, deadline - time.time()))
    time.sleep(2)
    if preloads != [True]:
        print(f"tool preload did not succeed ({preloads}); is Chromium installed?", file=sys.stderr)
        sys.stderr.flush()
        os._exit(1)
    r = client.get("/openapi.json")
    doc = r.json()
    doc.pop("servers", None)
    print(len(doc["paths"]), len(doc["components"]["schemas"]), file=sys.stderr)
    sys.stdout.write(json.dumps(doc, separators=(",", ":"), ensure_ascii=False))
    sys.stdout.flush()
os._exit(0)
