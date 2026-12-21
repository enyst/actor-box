"""Record FastAPI's answer (status and body) to request bodies sent to a
route that takes a pydantic model, with the agent server's own 422 handler.

Usage: python -I gen_validation.py CASES.json > OUT.json
CASES.json: {"model": "openhands.agent_server.init_router:InitRequest",
             "cases": {"name": <raw body string, null for no body, or
                                {"body": ..., "content_type": ... | null}>}}
The content type is application/json unless a case names another (null
sends none).
"""
import importlib, json, sys

from fastapi import FastAPI
from fastapi.exceptions import RequestValidationError
from fastapi.responses import JSONResponse
from fastapi.testclient import TestClient

from openhands.agent_server.api import _sanitize_validation_errors

spec = json.load(open(sys.argv[1]))
module, name = spec["model"].split(":")
Model = getattr(importlib.import_module(module), name)

app = FastAPI()


@app.exception_handler(RequestValidationError)
async def _422(_request, exc):
    return JSONResponse(status_code=422, content={"detail": _sanitize_validation_errors(exc.errors())})


@app.exception_handler(Exception)
async def _500(_request, exc):
    # The server's handler, minus its random error_id.
    return JSONResponse(status_code=500, content={"detail": "Internal Server Error", "exception": str(exc)})


@app.post("/x")
def take(req: Model):  # type: ignore[valid-type]
    return {"fields_set": sorted(req.model_fields_set),
            "value": json.loads(req.model_dump_json(include=req.model_fields_set,
                                                   context={"expose_secrets": True}))}


client = TestClient(app, raise_server_exceptions=False)
out = {"model": spec["model"], "cases": {}}
for case, body in spec["cases"].items():
    content_type = "application/json"
    if isinstance(body, dict):
        body, content_type = body["body"], body["content_type"]
    headers = {} if content_type is None else {"content-type": content_type}
    if body is None:
        r = client.post("/x", headers=headers)
    else:
        r = client.post("/x", content=body.encode(), headers=headers)
    out["cases"][case] = {"body": body, "content_type": content_type,
                          "status": r.status_code, "response": r.json()}
json.dump(out, sys.stdout, indent=1, ensure_ascii=False)
print()
