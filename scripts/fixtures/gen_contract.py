"""Print the /openapi.json a fully loaded Python agent server serves."""
import json, os, sys, tempfile, threading, time
os.environ.setdefault("OH_PERSISTENCE_DIR", tempfile.mkdtemp(prefix="qa-contract-"))
from fastapi.testclient import TestClient
from openhands.agent_server.api import create_app
from openhands.agent_server.config import Config

app = create_app(Config(session_api_keys=["k"]))
with TestClient(app) as client:
    main = threading.main_thread()
    deadline = time.time() + 120
    for t in threading.enumerate():
        if t is not main and not t.daemon:
            t.join(max(0, deadline - time.time()))
    time.sleep(2)
    r = client.get("/openapi.json")
    doc = r.json()
    doc.pop("servers", None)
    print(len(doc["paths"]), len(doc["components"]["schemas"]), file=sys.stderr)
    sys.stdout.write(json.dumps(doc, separators=(",", ":"), ensure_ascii=False))
    sys.stdout.flush()
os._exit(0)
