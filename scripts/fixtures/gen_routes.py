"""Print the route table of a local-mode Python agent server, in order."""
import json, os, sys, tempfile
os.environ.setdefault("OH_PERSISTENCE_DIR", tempfile.mkdtemp(prefix="qa-contract-"))
from starlette.routing import Route, WebSocketRoute, Mount
from openhands.agent_server.api import create_app
from openhands.agent_server.config import Config

app = create_app(Config(session_api_keys=["k"]))
out = []
def walk(routes, prefix=""):
    for r in routes:
        if isinstance(r, WebSocketRoute):
            out.append({"method": "WS", "path": prefix + r.path, "name": r.name})
        elif isinstance(r, Mount):
            out.append({"method": "MOUNT", "path": prefix + r.path, "name": r.name})
        elif isinstance(r, Route):
            for m in sorted(r.methods or []):
                out.append({"method": m, "path": prefix + r.path, "name": r.name})
walk(app.routes)
# A later route with the same method and path is never reached: keep the first.
seen = set()
out = [r for r in out if (r["method"], r["path"]) not in seen and not seen.add((r["method"], r["path"]))]
json.dump(out, sys.stdout, indent=1)
sys.stdout.write("\n")
sys.stdout.flush()
os._exit(0)
