"""Record the Python server's event routes and event sockets, for actor-box tests.

A store of conversations with real events on disk is set up first and
recorded byte for byte (`store`): conversations created through
`POST /api/conversations` (no initial message, so nothing runs), patched to
log `ConversationStateUpdateEvent`s, one archived; then the SDK's own event
classes, appended with the SDK's `EventLog`, give the main conversation a
system prompt, user and agent messages (text, images, reasoning), tool
calls with their observations (terminal, file editor, think, finish), an
agent error, a conversation error and a pause, at fixed times. Another
conversation gets damaged event files (empty, not JSON, an unknown kind),
a lost file (a hole in the indexes) and a stray name.

A second server started on the store then answers the scenario's steps, in
order:

- HTTP: `GET .../events/search` (every filter, both orders, paging, every
  refusal), `/events/count`, `/events/{event_id}`, the batch get (`GET` with
  a JSON body, and `POST .../events/batch`), as a writer (which wakes the
  conversation), as a reader (which reads the saved log), and on an archived
  one. After each step the conversations directory is compared with the one
  before, and the changes recorded, as in gen_conversations_lifecycle_http.py.
- WebSocket sessions (`/sockets/events/{id}` and `/sockets/session/{id}`):
  a list of operations (`auth`, `send`, `http`, `recv`), each `recv`
  recording every frame the server sent until it has been quiet for a
  while, and the close code and reason when it closes.

Normalized in answers, frames and files alike: the scenario's root becomes
`{root}`; a time or a UUID that is not in the store (a new event's) becomes
`{time}` or `{uuid}`; a Fernet token `{fernet}`. Times and ids from the store
are kept, so a replay must return the stored events exactly.

Run with the agent-server's venv:
  cd /tmp
  OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_conversation_events_http.py > $ACTOR_BOX/test/fixtures/conversation_events_http.json
"""

import json
import os
import re
import stat
import sys
import tempfile
import time
from importlib.metadata import version
from pathlib import Path

# The fixture's event times are naive local times; record in UTC.
os.environ["TZ"] = "UTC"
time.tzset()

import anyio
from fastapi.testclient import TestClient
from joserfc import jwk, jwt
from starlette.websockets import WebSocketDisconnect

from openhands.agent_server.api import create_app
from openhands.agent_server.config import Config
from openhands.sdk.conversation.event_store import EventLog
from openhands.sdk.event import (
    ActionEvent,
    AgentErrorEvent,
    MessageEvent,
    ObservationEvent,
    PauseEvent,
    SystemPromptEvent,
)
from openhands.sdk.event.conversation_error import ConversationErrorEvent
from openhands.sdk.event.types import MessageAuthor
from openhands.sdk.io import LocalFileStore
from openhands.sdk.llm import ImageContent, Message, MessageToolCall, TextContent
from openhands.sdk.tool.builtins import FinishAction, FinishObservation, FinishTool, ThinkAction, ThinkObservation, ThinkTool
from openhands.tools.file_editor.definition import FileEditorAction, FileEditorObservation
from openhands.tools.terminal.definition import TerminalAction, TerminalObservation
from openhands.tools.terminal.metadata import CmdOutputMetadata

SESSION_KEY = "qa-events-session-key"
SECRET_KEY = "qa-events-secret-key"
QUIET = 1.0  # seconds without a frame before a `recv` ends

signing_key = jwk.ECKey.generate_key("P-384")

NAMES = ["main", "quiet", "archived", "damaged", "live", "gone", "shelf"]
IDS = {name: f"e7e7e7{i:02d}-0000-4000-8000-{i:012d}" for i, name in enumerate(NAMES, 1)}
HEX = {name: value.replace("-", "") for name, value in IDS.items()}

TIME = re.compile(r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,6})?")
UUID = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")
FERNET = re.compile(r"gAAAAA[A-Za-z0-9_\-]+=*")


def eid(n):
    """The fixed id of the n-th event written with the SDK."""
    return f"ee000000-0000-4000-8000-{n:012d}"


def at(seconds):
    return f"2026-01-02T10:00:{seconds:02d}.{seconds * 1000:06d}"


class Normalizer:
    def __init__(self, root, store_text):
        self.root = str(root)
        self.times = set(TIME.findall(store_text))
        self.uuids = set(UUID.findall(store_text)) | set(IDS.values())

    def __call__(self, text):
        text = text.replace(self.root, "{root}")
        text = TIME.sub(lambda m: m.group(0) if m.group(0) in self.times else "{time}", text)
        text = UUID.sub(lambda m: m.group(0) if m.group(0) in self.uuids else "{uuid}", text)
        return FERNET.sub("{fernet}", text)


def token(scope):
    now = int(time.time())
    claims = {
        "iss": "https://canvas.test",
        "aud": "agent-server",
        "sub": "github:1",
        "name": "QA Member",
        "scope": scope,
        "nbf": now - 5,
        "iat": now - 5,
        "exp": now + 600,
    }
    return jwt.encode({"alg": "ES384", "kid": "qa-kid"}, claims, signing_key, algorithms=["ES384"])


def make_config(root, config):
    kwargs = {
        "session_api_keys": [SESSION_KEY] if config.get("session_key", True) else [],
        "conversations_path": root / "conversations",
        "preload_tools": False,
    }
    if config.get("secret_key"):
        kwargs["secret_key"] = SECRET_KEY
    if config.get("jwt"):
        kwargs["auth_public_keys"] = [
            {
                "kid": "qa-kid",
                "public_key": signing_key.as_pem(private=False).decode(),
                "issuer": "https://canvas.test",
                "audience": "agent-server",
            }
        ]
        kwargs["session_api_keys"] = []
        kwargs["secret_key"] = SECRET_KEY
    return Config(**kwargs)


def headers_for(auth):
    if auth == "key":
        return {"X-Session-API-Key": SESSION_KEY}
    if auth in ("write", "read"):
        return {"Authorization": "Bearer " + token("api" if auth == "write" else "api:read")}
    return {}


def resolve(text, root):
    text = text.replace("{root}", str(root))
    for name in NAMES:
        text = text.replace("{dashed:" + name + "}", IDS[name])
        text = text.replace("{" + name + "}", HEX[name])
    return text


def files(root):
    conversations = root / "conversations"
    out = {}
    for path in sorted(conversations.rglob("*")):
        if path.is_dir() or path.name == "owner_lease.json":
            continue
        rel = str(path.relative_to(conversations))
        try:
            text = path.read_text(encoding="utf-8")
        except UnicodeDecodeError:
            text = path.read_bytes().decode("latin-1")
        out[rel] = {"text": text, "mode": oct(stat.S_IMODE(path.lstat().st_mode))}
    return out


def changes(before, after, norm):
    out = {}
    for name in sorted(set(before) | set(after)):
        if name not in after:
            out[norm(name)] = None
        elif before.get(name) != after[name]:
            entry = after[name]
            out[norm(name)] = {"text": norm(entry["text"]), "mode": entry["mode"]}
    return out


def send(client, step, root):
    path = resolve(step["path"], root)
    headers = headers_for(step.get("auth", "key"))
    method = step.get("method", "GET")
    if "body" in step:
        content = resolve(json.dumps(step["body"], ensure_ascii=False), root)
        headers = {**headers, "Content-Type": "application/json"}
        return client.request(method, path, headers=headers, content=content.encode())
    if "raw" in step:
        headers = {**headers, "Content-Type": "application/json"}
        return client.request(method, path, headers=headers, content=step["raw"].encode())
    return client.request(method, path, headers=headers)


def body_json(text, norm):
    try:
        value = json.loads(norm(text))
    except ValueError:
        return {"text": norm(text)}
    if isinstance(value, dict) and "error_id" in value:
        value["error_id"] = "<error_id>"
    return {"json": value}


async def _receive(rx, timeout):
    with anyio.move_on_after(timeout):
        return await rx.receive()
    return None


def frames(ws, norm):
    """Every frame until the server is quiet for QUIET seconds or closes."""
    out = []
    while True:
        message = ws.portal.call(_receive, ws._send_rx, QUIET)
        if message is None:
            return out, False
        if message["type"] == "websocket.send":
            out.append({"text": norm(message["text"])})
        elif message["type"] == "websocket.close":
            out.append({"close": message.get("code", 1000), "reason": message.get("reason") or ""})
            return out, True
        else:
            out.append({"other": message["type"]})


def run_ws(client, step, root, norm, before):
    path = resolve(step["ws"], root)
    headers = headers_for(step.get("auth", "none"))
    record = {"name": step["name"], "ws": step["ws"], "auth": step.get("auth", "none"), "ops": []}
    try:
        ws = client.websocket_connect(path, headers=headers)
        ws.__enter__()
    except WebSocketDisconnect as exc:
        record["refused"] = {"close": exc.code, "reason": exc.reason or ""}
        after = files(root)
        record["changes"] = changes(before, after, norm)
        return record, after
    closed = False
    try:
        for op in step["ops"]:
            out = {"op": op["op"]}
            if op["op"] == "auth":
                frame = {"type": "auth"}
                if op.get("as") in ("write", "read"):
                    frame["token"] = token("api" if op["as"] == "write" else "api:read")
                else:
                    frame["session_api_key"] = op.get("key", SESSION_KEY)
                out["as"] = op.get("as", "key")
                if "key" in op:
                    out["key"] = op["key"]
                ws.send_text(json.dumps(frame))
            elif op["op"] == "send":
                out["text"] = op["text"]
                ws.send_text(resolve(op["text"], root))
            elif op["op"] == "http":
                response = send(client, op["step"], root)
                after = files(root)
                out["step"] = op["step"]
                out["status"] = response.status_code
                out["response"] = body_json(response.text, norm)
                out["changes"] = changes(before, after, norm)
                before = after
            elif op["op"] == "recv":
                out["frames"], closed = frames(ws, norm)
            record["ops"].append(out)
            if closed:
                break
    finally:
        try:
            ws.__exit__(None, None, None)
        except Exception:
            pass
    after = files(root)
    record["changes"] = changes(before, after, norm)
    return record, after


## The store

def write_events(conv_dir, events):
    log = EventLog(LocalFileStore(str(conv_dir)), dir_path="events")
    for event in events:
        log.append(event)


def tool_call(n, name, arguments):
    return MessageToolCall(
        id=f"call_{n:03d}", name=name, arguments=json.dumps(arguments), origin="completion"
    )


def main_events(parent):
    """A conversation's worth of events, as the agent would have logged them."""
    tools = [*FinishTool.create(), *ThinkTool.create()]
    events = [
        SystemPromptEvent(
            id=eid(1), timestamp=at(1), parent_id=parent,
            system_prompt=TextContent(text="You are OpenHands agent, a helpful AI assistant."),
            tools=tools,
            dynamic_context=TextContent(text="Today is 2026-01-02."),
        ),
        MessageEvent(
            id=eid(2), timestamp=at(2), source="user", parent_id=eid(1),
            llm_message=Message(role="user", content=[TextContent(text="Hello there! List the files, please.")]),
            author=MessageAuthor(id="github:1", name="QA Member"),
        ),
        ActionEvent(
            id=eid(3), timestamp=at(3), parent_id=eid(2),
            thought=[TextContent(text="I will list the files.")],
            reasoning_content="The user wants a listing.",
            action=TerminalAction(command="ls -la", timeout=30.0),
            tool_name="terminal", tool_call_id="call_001",
            tool_call=tool_call(1, "terminal", {"command": "ls -la", "timeout": 30}),
            llm_response_id="resp-001",
            summary="listing files",
        ),
        ObservationEvent(
            id=eid(4), timestamp=at(4), source="environment", parent_id=eid(3),
            tool_name="terminal", tool_call_id="call_001", action_id=eid(3),
            observation=TerminalObservation(
                content=[TextContent(text="total 0\ndrwxr-xr-x 2 qa qa 40 . \nünïcode ✓")],
                command="ls -la", exit_code=0,
                metadata=CmdOutputMetadata(exit_code=0, pid=42, username="qa", hostname="box", working_dir="/workspace"),
            ),
        ),
        ActionEvent(
            id=eid(5), timestamp=at(5), parent_id=eid(4),
            thought=[],
            action=FileEditorAction(command="create", path="/workspace/notes.md", file_text="# Notes\n"),
            tool_name="file_editor", tool_call_id="call_002",
            tool_call=tool_call(2, "file_editor", {"command": "create", "path": "/workspace/notes.md", "file_text": "# Notes\n"}),
            llm_response_id="resp-002",
        ),
        ObservationEvent(
            id=eid(6), timestamp=at(6), source="environment", parent_id=eid(5),
            tool_name="file_editor", tool_call_id="call_002", action_id=eid(5),
            observation=FileEditorObservation(
                content=[TextContent(text="File created successfully at: /workspace/notes.md")],
                command="create", path="/workspace/notes.md", prev_exist=False, new_content="# Notes\n",
            ),
        ),
        ActionEvent(
            id=eid(7), timestamp=at(7), parent_id=eid(6),
            thought=[TextContent(text="Let me think.")],
            action=ThinkAction(thought="The notes file exists now."),
            tool_name="think", tool_call_id="call_003",
            tool_call=tool_call(3, "think", {"thought": "The notes file exists now."}),
            llm_response_id="resp-003",
        ),
        ObservationEvent(
            id=eid(8), timestamp=at(8), source="environment", parent_id=eid(7),
            tool_name="think", tool_call_id="call_003", action_id=eid(7),
            observation=ThinkObservation(content=[TextContent(text="Your thought has been logged.")]),
        ),
        AgentErrorEvent(
            id=eid(9), timestamp=at(9), parent_id=eid(8),
            tool_name="terminal", tool_call_id="call_004",
            error="Tool 'terminal' failed: missing required argument 'command'",
        ),
        MessageEvent(
            id=eid(10), timestamp=at(10), source="user", parent_id=eid(9),
            llm_message=Message(
                role="user",
                content=[TextContent(text="Here is a screenshot, what is WRONG?"), ImageContent(image_urls=["data:image/png;base64,iVBORw0KGgo="])],
            ),
            extended_content=[TextContent(text="<EXTRA_INFO>secret sauce</EXTRA_INFO>")],
            activated_skills=["github"],
        ),
        MessageEvent(
            id=eid(11), timestamp=at(11), source="agent", parent_id=eid(10),
            llm_message=Message(
                role="assistant",
                content=[TextContent(text="Nothing is wrong; the listing worked.")],
                reasoning_content="Checking the image: a PNG header only.",
            ),
            llm_response_id="resp-004",
        ),
        ConversationErrorEvent(
            id=eid(12), timestamp=at(12), source="environment", parent_id=eid(11),
            code="LLMRateLimitError", detail="Rate limited; retry later",
        ),
        ActionEvent(
            id=eid(13), timestamp=at(13), parent_id=eid(12),
            thought=[TextContent(text="Done.")],
            action=FinishAction(message="All files are listed."),
            tool_name="finish", tool_call_id="call_005",
            tool_call=tool_call(5, "finish", {"message": "All files are listed."}),
            llm_response_id="resp-005",
        ),
        ObservationEvent(
            id=eid(14), timestamp=at(14), source="environment", parent_id=eid(13),
            tool_name="finish", tool_call_id="call_005", action_id=eid(13),
            observation=FinishObservation(content=[TextContent(text="All files are listed.")]),
        ),
        PauseEvent(id=eid(15), timestamp=at(15), parent_id=eid(14)),
    ]
    return events


def damage(conv_dir):
    events_dir = conv_dir / "events"
    write_events(conv_dir, [
        MessageEvent(
            id=eid(21), timestamp=at(21), source="user",
            llm_message=Message(role="user", content=[TextContent(text="first, readable")]),
        ),
        MessageEvent(
            id=eid(22), timestamp=at(22), source="user", parent_id=eid(21),
            llm_message=Message(role="user", content=[TextContent(text="second, to be emptied")]),
        ),
        MessageEvent(
            id=eid(23), timestamp=at(23), source="user", parent_id=eid(22),
            llm_message=Message(role="user", content=[TextContent(text="third, to be lost")]),
        ),
        MessageEvent(
            id=eid(24), timestamp=at(24), source="user", parent_id=eid(23),
            llm_message=Message(role="user", content=[TextContent(text="fourth, to be broken")]),
        ),
        MessageEvent(
            id=eid(25), timestamp=at(25), source="agent", parent_id=eid(24),
            llm_message=Message(role="assistant", content=[TextContent(text="fifth, an unknown kind")]),
        ),
        MessageEvent(
            id=eid(26), timestamp=at(26), source="agent", parent_id=eid(25),
            llm_message=Message(role="assistant", content=[TextContent(text="sixth, readable")]),
        ),
    ])
    by_index = {int(p.name.split("-")[1]): p for p in events_dir.glob("event-*.json")}
    by_index[1].write_text("")
    by_index[2].unlink()
    by_index[3].write_text('{"id": "' + eid(24) + '", "timestamp": "' + at(24) + '", "source": "user", "kind": "MessageEvent", "llm_message": ')
    text = by_index[4].read_text().replace('"kind":"MessageEvent"', '"kind":"NoSuchEvent"')
    by_index[4].write_text(text)
    (events_dir / "notes.txt").write_text("not an event\n")


def build_store(root):
    setup = make_config(root, {"session_key": True})
    A = "/api/conversations"
    with TestClient(create_app(setup), raise_server_exceptions=False) as client:
        def call(method, path, body=None):
            response = send(client, step("setup", path, method, body), root)
            if response.status_code >= 300:
                raise SystemExit(f"setup {method} {path}: {response.status_code} {response.text}")

        for name in NAMES:
            call("POST", A, create_body(name))
        call("PATCH", A + "/{main}", {"tags": {"env": "qa"}})
        call("PATCH", A + "/{main}", {"max_budget_per_run": 2.5})
        call("PATCH", A + "/{archived}", {"tags": {"k": "v"}})
        call("POST", A + "/{archived}/archive")
        call("PATCH", A + "/{live}", {"tags": {"team": "core"}})
        call("PATCH", A + "/{shelf}", {"title": "On the shelf"})

    conversations = root / "conversations"
    main_dir = conversations / HEX["main"]
    existing = sorted((main_dir / "events").glob("event-*.json"))
    last = json.loads(existing[-1].read_text())["id"]
    write_events(main_dir, main_events(last))
    damage(conversations / HEX["damaged"])


def create_body(name):
    return {
        "conversation_id": "{dashed:" + name + "}",
        "workspace": {"working_dir": "{root}/ws/" + name},
        "agent_settings": {
            "llm": {
                "model": "placeholder/model",
                "api_key": "sk-qa-key",
                "extra_headers": {"chatgpt-account-id": "acct-qa"},
            }
        },
    }


## Scenarios

def run(scenario):
    root = Path(tempfile.mkdtemp(prefix="qa-events-"))
    os.environ["OH_PERSISTENCE_DIR"] = str(root / "persist")
    (root / "conversations").mkdir()
    build_store(root)
    stored = files(root)
    store = {
        name: {"text": entry["text"].replace(str(root), "{root}"), "mode": entry["mode"]}
        for name, entry in stored.items()
    }
    # File names too: an emptied event file's id is only in its name.
    norm = Normalizer(root, "".join(stored) + "".join(e["text"] for e in stored.values()))

    steps = []
    config = scenario["config"]
    with TestClient(create_app(make_config(root, config)), raise_server_exceptions=False) as client:
        before = files(root)
        for item in scenario["steps"]:
            if "ws" in item:
                record, before = run_ws(client, item, root, norm, before)
                steps.append(record)
                continue
            response = send(client, item, root)
            after = files(root)
            out = {"name": item["name"], "method": item.get("method", "GET"), "path": item["path"]}
            for key in ("body", "raw", "auth"):
                if key in item:
                    out[key] = item[key]
            out["status"] = response.status_code
            out["content_type"] = response.headers.get("content-type")
            out["response"] = body_json(response.text, norm)
            out["changes"] = changes(before, after, norm)
            before = after
            steps.append(out)
    return {"name": scenario["name"], "config": config, "store": store, "steps": steps}


def step(name, path, method="GET", body=None, **extra):
    out = {"name": name, "method": method, "path": path, **extra}
    if body is not None:
        out["body"] = body
    return out


def ws(name, path, ops, auth="none"):
    return {"name": name, "ws": path, "auth": auth, "ops": ops}


def recv():
    return {"op": "recv"}


def auth(**extra):
    return {"op": "auth", **extra}


def http(s):
    return {"op": "http", "step": s}


E = "/api/conversations/{main}/events"
S = E + "/search"

reads = [
    step("search", S),
    step("search, desc", S + "?sort_order=TIMESTAMP_DESC"),
    step("search, limit 3", S + "?limit=3"),
    step("search, page 2", S + "?limit=3&page_id=" + eid(2)),
    step("search, desc page", S + "?limit=4&sort_order=TIMESTAMP_DESC&page_id=" + eid(10)),
    step("search, unknown page", S + "?limit=2&page_id=nope"),
    step("search, empty page", S + "?limit=2&page_id="),
    step("search, kind", S + "?kind=MessageEvent"),
    step("search, qualified kind", S + "?kind=openhands.sdk.event.llm_convertible.action.ActionEvent"),
    step("search, unknown kind", S + "?kind=Nope"),
    step("search, state updates", S + "?kind=ConversationStateUpdateEvent"),
    step("search, source user", S + "?source=user"),
    step("search, source agent desc", S + "?source=agent&sort_order=TIMESTAMP_DESC&limit=2"),
    step("search, body", S + "?body=wrong"),
    step("search, body in extended content", S + "?body=SECRET%20SAUCE"),
    step("search, body in reasoning", S + "?body=png%20header"),
    step("search, body nowhere", S + "?body=zebra"),
    step("search, since", S + "?timestamp__gte=2026-01-02T10:00:10"),
    step("search, before", S + "?timestamp__lt=2026-01-02T10:00:03.003"),
    step("search, window", S + "?timestamp__gte=2026-01-02T10:00:04&timestamp__lt=2026-01-02T10:00:06"),
    step("search, aware since (UTC offset)", S + "?timestamp__gte=2026-01-02T12:00:10%2B02:00"),
    step("search, Z", S + "?timestamp__gte=2026-01-02T10:00:14Z"),
    step("search, date only", S + "?timestamp__lt=2026-01-03"),
    step("search, epoch number", S + "?timestamp__gte=1767348010"),
    step("search, all filters", S + "?kind=MessageEvent&source=user&body=hello&timestamp__gte=2026-01-02T10:00:00&limit=5"),
    step("search, limit 0", S + "?limit=0"),
    step("search, limit 101", S + "?limit=101"),
    step("search, limit x", S + "?limit=x"),
    step("search, bad order", S + "?sort_order=NEWEST"),
    step("search, bad time", S + "?timestamp__gte=yesterday"),
    step("search, many errors", S + "?limit=-1&sort_order=x&timestamp__lt=nope&timestamp__gte=2026-13-01"),
    step("search, repeated limit", S + "?limit=50&limit=2"),
    step("search, bad id", "/api/conversations/nope/events/search"),
    step("search, unknown conversation", "/api/conversations/ffffffffffffffffffffffffffffffff/events/search"),
    step("search, quiet", "/api/conversations/{quiet}/events/search"),
    step("search, dashed id", "/api/conversations/{dashed:main}/events/search?limit=1"),
    step("count", E + "/count"),
    step("count, kind", E + "/count?kind=ObservationEvent"),
    step("count, qualified kind", E + "/count?kind=openhands.sdk.event.llm_convertible.message.MessageEvent"),
    step("count, source", E + "/count?source=environment"),
    step("count, body", E + "/count?body=THERE"),
    step("count, window", E + "/count?timestamp__gte=2026-01-02T10:00:05&timestamp__lt=2026-01-02T10:00:09"),
    step("count, bad time", E + "/count?timestamp__lt=x"),
    step("count, limit ignored", E + "/count?limit=0"),
    step("count, unknown conversation", "/api/conversations/ffffffffffffffffffffffffffffffff/events/count"),
    step("count, quiet", "/api/conversations/{quiet}/events/count"),
    step("get system prompt", E + "/" + eid(1)),
    step("get message", E + "/" + eid(2)),
    step("get action", E + "/" + eid(3)),
    step("get observation", E + "/" + eid(4)),
    step("get file editor action", E + "/" + eid(5)),
    step("get file editor observation", E + "/" + eid(6)),
    step("get think", E + "/" + eid(7)),
    step("get agent error", E + "/" + eid(9)),
    step("get image message", E + "/" + eid(10)),
    step("get agent message", E + "/" + eid(11)),
    step("get conversation error", E + "/" + eid(12)),
    step("get finish", E + "/" + eid(13)),
    step("get pause", E + "/" + eid(15)),
    step("get unknown event", E + "/nope"),
    step("get, unknown conversation", "/api/conversations/ffffffffffffffffffffffffffffffff/events/" + eid(1)),
    step("batch", E, "GET", [eid(2), "nope", eid(13), eid(2)]),
    step("batch, empty", E, "GET", []),
    step("batch, no body", E),
    step("batch, not a list", E, "GET", {"ids": [eid(2)]}),
    step("batch, numbers", E, "GET", [1, eid(2)]),
    step("batch, bad JSON", E, "GET", raw="[1,"),
    step("batch via POST", E + "/batch", "POST", [eid(15), eid(1), "nope"]),
    step("batch via POST, empty body", E + "/batch", "POST"),
    step("search, after waking", S + "?kind=ConversationStateUpdateEvent&sort_order=TIMESTAMP_DESC"),
    step("count, after waking", E + "/count"),
]

damaged = [
    step("search", "/api/conversations/{damaged}/events/search"),
    step("search, desc", "/api/conversations/{damaged}/events/search?sort_order=TIMESTAMP_DESC"),
    step("count", "/api/conversations/{damaged}/events/count"),
    step("count, kind", "/api/conversations/{damaged}/events/count?kind=MessageEvent"),
    step("get readable", "/api/conversations/{damaged}/events/" + eid(21)),
    step("get the emptied one", "/api/conversations/{damaged}/events/" + eid(22)),
    step("get the lost one", "/api/conversations/{damaged}/events/" + eid(23)),
    step("get the broken one", "/api/conversations/{damaged}/events/" + eid(24)),
    step("get the unknown kind", "/api/conversations/{damaged}/events/" + eid(25)),
    step("batch, damaged", "/api/conversations/{damaged}/events/batch", "POST", [eid(25), eid(23), eid(21)]),
    step("get the last", "/api/conversations/{damaged}/events/" + eid(26)),
]

archived = [
    step("search archived", "/api/conversations/{archived}/events/search"),
    step("count archived", "/api/conversations/{archived}/events/count"),
    step("batch archived", "/api/conversations/{archived}/events/batch", "POST", ["nope"]),
    step("get archived, unknown event", "/api/conversations/{archived}/events/nope"),
]

tokens = [
    step("search, reader, not loaded", S + "?kind=ConversationStateUpdateEvent", auth="read"),
    step("count, reader, not loaded", E + "/count", auth="read"),
    step("get, reader, not loaded", E + "/" + eid(2), auth="read"),
    step("search, reader, unknown", "/api/conversations/ffffffffffffffffffffffffffffffff/events/search", auth="read"),
    step("search, writer", S + "?limit=2", auth="write"),
    step("search, reader, loaded", S + "?limit=2", auth="read"),
    step("batch via POST, reader", E + "/batch", "POST", [eid(1)], auth="read"),
    step("search archived, reader", "/api/conversations/{archived}/events/search?limit=1", auth="read"),
    step("search, no credential", S, auth="none"),
    step("count, no credential", E + "/count", auth="none"),
    step("search, bad limit, no credential", S + "?limit=0", auth="none"),
]

MESSAGE = {"role": "user", "content": [{"type": "text", "text": "Hello from a reader"}]}

SE = "/sockets/events/{main}"
SS = "/sockets/session/{main}"

sockets = [
    ws("events, live only", SE, [auth(), recv()]),
    ws("events, resend all", SE + "?resend_mode=all", [auth(), recv()]),
    ws("events, resend_all (deprecated)", SE + "?resend_all=true", [auth(), recv()]),
    ws("events, since", SE + "?resend_mode=since&after_timestamp=2026-01-02T10:00:13", [auth(), recv()]),
    ws("events, since without a time", SE + "?resend_mode=since", [auth(), recv()]),
    ws("events, since, aware time", SE + "?resend_mode=since&after_timestamp=2026-01-02T11:00:14%2B01:00", [auth(), recv()]),
    ws("events, bad resend mode", SE + "?resend_mode=some", [auth(), recv()]),
    ws("events, header key", SE + "?resend_mode=since&after_timestamp=2026-01-02T10:00:15", [recv()], auth="key"),
    ws("events, wrong key", SE, [auth(key="nope"), recv()]),
    ws("events, unknown conversation", "/sockets/events/ffffffffffffffffffffffffffffffff", [auth(), recv()]),
    ws("events, archived", "/sockets/events/{archived}", [auth(), recv()]),
    ws("events, quiet", "/sockets/events/{quiet}?resend_mode=all", [auth(), recv()]),
    ws("events, damaged", "/sockets/events/{damaged}?resend_mode=all", [auth(), recv()]),
    ws("events, redundant auth frame", SE, [auth(), recv(), {"op": "send", "text": json.dumps({"type": "auth", "session_api_key": SESSION_KEY})}, recv()]),
    ws(
        "events, live state updates",
        "/sockets/events/{live}",
        [
            auth(), recv(),
            http(step("patch tags", "/api/conversations/{live}", "PATCH", {"tags": {"team": "ops"}})),
            recv(),
            http(step("patch budget and title", "/api/conversations/{live}", "PATCH", {"title": "Live", "max_budget_per_run": 1.5})),
            recv(),
            http(step("patch nothing new", "/api/conversations/{live}", "PATCH", {"tags": {"team": "ops"}})),
            recv(),
            http(step("archive while subscribed", "/api/conversations/{live}/archive", "POST")),
            recv(),
        ],
    ),
    ws(
        "events, delete while subscribed",
        "/sockets/events/{gone}?resend_mode=all",
        [auth(), recv(), http(step("delete", "/api/conversations/{gone}", "DELETE")), recv()],
    ),
    ws("session, live only", SS, [auth(), recv()]),
    ws("session, full history", SS + "?after_seq=-1", [auth(), recv()]),
    ws("session, after seq", SS + "?after_seq=14", [auth(), recv()]),
    ws("session, at the end", SS + "?after_seq=17", [auth(), recv()]),
    ws("session, past the end", SS + "?after_seq=99", [auth(), recv()]),
    ws("session, bad after_seq", SS + "?after_seq=x", [auth(), recv()]),
    ws("session, wrong key", SS, [auth(key="nope"), recv()]),
    ws("session, unknown conversation", "/sockets/session/ffffffffffffffffffffffffffffffff", [auth(), recv()]),
    ws("session, archived", "/sockets/session/{archived}?after_seq=-1", [auth(), recv()]),
    ws("session, quiet", "/sockets/session/{quiet}?after_seq=-1", [auth(), recv()]),
    ws("session, damaged", "/sockets/session/{damaged}?after_seq=-1", [auth(), recv()]),
    ws(
        "session, live",
        "/sockets/session/{shelf}?after_seq=-1",
        [
            auth(), recv(),
            http(step("patch tags", "/api/conversations/{shelf}", "PATCH", {"tags": {"a": "b"}})),
            recv(),
            http(step("archive", "/api/conversations/{shelf}/archive", "POST")),
            recv(),
        ],
    ),
]

reader_sockets = [
    ws("events, reader, not loaded", "/sockets/events/{main}?resend_mode=all", [auth(**{"as": "read"}), recv()]),
    ws("session, reader, not loaded", "/sockets/session/{main}?after_seq=-1", [auth(**{"as": "read"}), recv()]),
    ws("events, writer wakes it", "/sockets/events/{main}?resend_mode=since&after_timestamp=2026-01-02T10:00:15", [auth(**{"as": "write"}), recv()]),
    ws("events, reader, loaded", "/sockets/events/{main}?resend_mode=since&after_timestamp=2026-01-02T10:00:15", [auth(**{"as": "read"}), recv()]),
    ws("session, reader, loaded", "/sockets/session/{main}?after_seq=16", [auth(**{"as": "read"}), recv()]),
    ws("events, reader, archived", "/sockets/events/{archived}", [auth(**{"as": "read"}), recv()]),
    ws("session, reader, unknown", "/sockets/session/ffffffffffffffffffffffffffffffff", [auth(**{"as": "read"}), recv()]),
    ws(
        "events, reader sends",
        "/sockets/events/{main}",
        [
            auth(**{"as": "read"}), recv(),
            {"op": "send", "text": "nope"}, recv(),
            {"op": "send", "text": json.dumps(MESSAGE)}, recv(),
            {"op": "send", "text": json.dumps({"type": "auth", "session_api_key": "ignored"})}, recv(),
        ],
    ),
    ws(
        "session, reader sends, then archived",
        "/sockets/session/{main}?after_seq=16",
        [
            auth(**{"as": "read"}), recv(),
            {"op": "send", "text": "nope"}, recv(),
            {"op": "send", "text": json.dumps(MESSAGE)}, recv(),
            http(step("patch budget", "/api/conversations/{main}", "PATCH", {"max_budget_per_run": 3.0}, auth="write")),
            recv(),
            http(step("archive", "/api/conversations/{main}/archive", "POST", auth="write")),
            recv(),
        ],
    ),
]

KEYED = {"session_key": True}

scenarios = [
    {"name": "reads", "config": KEYED, "steps": reads},
    {"name": "damaged files", "config": KEYED, "steps": damaged},
    {"name": "archived", "config": KEYED, "steps": archived},
    {"name": "signed tokens", "config": {"jwt": True}, "steps": tokens},
    {"name": "sockets", "config": KEYED, "steps": sockets},
    {"name": "reader sockets", "config": {"jwt": True}, "steps": reader_sockets},
]

only = sys.argv[1:]
result = {
    "generated_from": {
        "openhands-sdk": version("openhands-sdk"),
        "openhands-agent-server": version("openhands-agent-server"),
    },
    "session_key": SESSION_KEY,
    "secret_key": SECRET_KEY,
    "ids": IDS,
    "scenarios": [run(s) for s in scenarios if not only or s["name"] in only],
}
json.dump(result, sys.stdout, ensure_ascii=False, indent=1)
print()
sys.stdout.flush()
# The server leaves non-daemon threads behind; do not wait.
os._exit(0)
