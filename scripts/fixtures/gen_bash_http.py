"""Record the Python server's bash routes and bash socket, for actor-box tests.

`bash_router.py` at `/api/bash/...` (the server's own service) and at
`/api/conversations/{id}/bash/...` (a conversation's, with its workspace as
the default `cwd`), and `/sockets/bash-events`.

Each scenario starts an in-process server (`create_app`, FastAPI's
TestClient) on a fresh temporary directory, `{root}`, which becomes
`{root}` in every recorded string. Steps run in order. Each records the
status and the JSON body, normalized the same way on both sides:

- an id (32 hex digits, or dashed) becomes `<id:N>`, N counting the ids in
  the order the scenario's answers first show them;
- a `timestamp` value becomes `<ts>`, and the time prefix of a bash event
  file name (`next_page_id`) `<tsname>`;
- a long string that is one unit repeated is stored as
  `{"prefix", "unit", "count", "suffix"}` under `<key>_repeat`.

A step's path and body may name an earlier id as `{id:N}`; `page_from: i`
sends step i's `next_page_id` as `page_id`. A `wait` step polls until the
command `{id:N}` has its final output (an exit code) and records nothing.
A `socket` step opens `/sockets/bash-events`, sends its frames and records
the frames that come back (`expect` of them; then nothing else within a
second).

`files_after` records the bash events folder at the end: each file's
normalized name and whether it is encrypted (a Fernet token) or JSON.

Run with the agent-server's venv:
  cd /tmp
  OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_bash_http.py > $ACTOR_BOX/test/fixtures/bash_http.json
"""

import json
import os
import re
import sys
import tempfile
import time

os.environ["TZ"] = "UTC"
time.tzset()

from importlib.metadata import version  # noqa: E402
from pathlib import Path  # noqa: E402

from fastapi.testclient import TestClient  # noqa: E402

from openhands.agent_server.api import create_app  # noqa: E402
from openhands.agent_server.config import Config  # noqa: E402

SESSION_KEY = "qa-bash-session-key"
SECRET_KEY = "qa-bash-secret-key"
CONV = "c0ffee0b000040008000000000000001"
ARCHIVED = "c0ffee0b000040008000000000000002"
W = "srv/workspace"
PROJECT = "{root}/" + W + "/project"
JSON_CT = {"Content-Type": "application/json"}

ID_RE = re.compile(r"(?<![0-9a-f])[0-9a-f]{8}-?[0-9a-f]{4}-?[0-9a-f]{4}-?[0-9a-f]{4}-?[0-9a-f]{12}(?![0-9a-f])")
NAME_RE = re.compile(r"^\d{20}_")


def dashed(h):
    return f"{h[:8]}-{h[8:12]}-{h[12:16]}-{h[16:20]}-{h[20:]}"


class Ids:
    def __init__(self):
        self.seen = {}
        self.real = {}
        self.last = ""

    def norm(self, text):
        def one(m):
            hex_ = m.group(0).replace("-", "")
            if hex_ in (CONV, ARCHIVED):
                return m.group(0)
            if hex_ not in self.seen:
                n = len(self.seen) + 1
                self.seen[hex_] = n
                self.real[n] = hex_
            return f"<id:{self.seen[hex_]}>"

        return ID_RE.sub(one, text)


def normalize(value, ids, root, key=None):
    if isinstance(value, dict):
        return {k: normalize(v, ids, root, k) for k, v in value.items()}
    if isinstance(value, list):
        return [normalize(v, ids, root) for v in value]
    if isinstance(value, str):
        if key == "timestamp":
            return "<ts>"
        text = value.replace(str(root), "{root}")
        if key == "next_page_id":
            text = NAME_RE.sub("<tsname>_", text)
        return ids.norm(text)
    return value


def run(scenario):
    root = Path(tempfile.mkdtemp(prefix="qa-bash-")).resolve()
    workspace = root / W
    (workspace / "project" / "sub").mkdir(parents=True)
    (workspace / "project" / "file.txt").write_text("not a folder\n")
    os.environ["OH_PERSISTENCE_DIR"] = str(workspace / ".openhands")
    os.environ["OPENHANDS_AGENT_SERVER_CONFIG_PATH"] = str(workspace / "config.json")
    bash_dir = workspace / "bash_events"
    for name, text in scenario.get("legacy_files", {}).items():
        bash_dir.mkdir(parents=True, exist_ok=True)
        (bash_dir / name).write_text(text)

    def sub(s):
        return s.replace("{root}", str(root))

    kwargs = {
        "session_api_keys": [SESSION_KEY],
        "conversations_path": workspace / "conversations",
        "bash_events_dir": bash_dir,
        "workspace_root": workspace,
        "conversation_worktree_root": workspace / "worktrees",
    }
    if scenario.get("encrypted"):
        kwargs["secret_key"] = SECRET_KEY

    ids = Ids()
    steps = []
    responses = []

    def resolve(text):
        text = sub(text)
        text = text.replace("{last}", ids.last)
        text = re.sub(r"\{dashed:(\d+)\}", lambda m: dashed(ids.real[int(m.group(1))]), text)
        return re.sub(r"\{id:(\d+)\}", lambda m: ids.real[int(m.group(1))], text)

    with TestClient(create_app(Config(**kwargs)), raise_server_exceptions=False) as client:
        headers = {"X-Session-API-Key": SESSION_KEY}
        for step in scenario["steps"]:
            out = dict(step)
            if step.get("wait"):
                command = resolve(step["wait"])
                base = resolve(step.get("base", "/api/bash"))
                for _ in range(200):
                    page = client.get(
                        base + "/bash_events/search",
                        params={"kind__eq": "BashOutput", "command_id__eq": command},
                        headers=headers,
                    ).json()
                    if any(item.get("exit_code") is not None for item in page["items"]):
                        break
                    time.sleep(0.05)
                else:
                    raise RuntimeError("command did not finish: " + step["wait"])
                steps.append(out)
                responses.append(None)
                continue
            if step.get("socket") is not None:
                out["frames_out"] = socket_frames(client, step, resolve, ids, root)
                steps.append(out)
                responses.append(None)
                continue
            path = resolve(step["path"])
            if "page_from" in step:
                page_id = responses[step["page_from"]]["next_page_id"]
                path += ("&" if "?" in path else "?") + "page_id=" + page_id
            body = resolve(step["body"]).encode() if "body" in step else None
            response = client.request(
                step["method"],
                path,
                headers={**headers, **step.get("headers", {})},
                content=body,
            )
            out["status"] = response.status_code
            try:
                data = response.json()
            except ValueError:
                data = {"text": response.text}
            responses.append(data)
            if isinstance(data, dict) and data.get("kind") == "BashCommand":
                ids.last = data["id"]
            if not step.get("setup"):
                out["response"] = normalize(data, ids, root)
            steps.append(out)
            if step.get("pause"):
                time.sleep(step["pause"])

    files = []
    if bash_dir.exists():
        for name in sorted(os.listdir(bash_dir)):
            data = (bash_dir / name).read_text()
            files.append(
                {
                    "name": ids.norm(NAME_RE.sub("<tsname>_", name)),
                    "encrypted": data.startswith("gAAAAA"),
                }
            )

    return {
        "name": scenario["name"],
        "encrypted": scenario.get("encrypted", False),
        "legacy_files": scenario.get("legacy_files", {}),
        "steps": steps,
        "files_after": files,
    }


def socket_frames(client, step, resolve, ids, root):
    query = step["socket"]
    frames = []
    with client.websocket_connect(
        "/sockets/bash-events" + query, headers={"X-Session-API-Key": SESSION_KEY}
    ) as ws:
        for frame in step.get("send", []):
            if isinstance(frame, dict) and "bytes" in frame:
                ws.send_bytes(frame["bytes"].encode())
            else:
                ws.send_text(resolve(frame))
        for _ in range(step.get("expect", 0)):
            frames.append(normalize(ws.receive_json(), ids, root))
    return frames


def req(name, method, path, **extra):
    return {"name": name, "method": method, "path": path, **extra}


def get(name, path, **extra):
    return req(name, "GET", path, **extra)


def post(name, path, body=None, **extra):
    out = req(name, "POST", path, **extra)
    if body is not None:
        out["body"] = body if isinstance(body, str) else json.dumps(body)
        out["headers"] = JSON_CT
    return out


B = "/api/bash"
RT = "/api/conversations/" + CONV + "/bash"

SCENARIOS = [
    {
        "name": "execute, then search and read",
        "steps": [
            post("execute with stdout, stderr and an exit code", B + "/execute_bash_command",
                 {"command": "echo hi; echo err >&2; exit 3"}),
            post("execute in a folder", B + "/execute_bash_command",
                 {"command": "pwd; echo $0", "cwd": PROJECT + "/sub", "timeout": 20}),
            post("execute bytes that are not UTF-8", B + "/execute_bash_command",
                 {"command": "printf 'a\\377b\\n'; printf '\\303\\251' >&2"}),
            post("execute with nothing to say", B + "/execute_bash_command", {"command": "true"}),
            get("search everything", B + "/bash_events/search"),
            get("search outputs", B + "/bash_events/search?kind__eq=BashOutput"),
            get("search commands, newest first", B + "/bash_events/search?kind__eq=BashCommand&sort_order=TIMESTAMP_DESC"),
            get("search one command's outputs", B + "/bash_events/search?command_id__eq={id:2}"),
            get("search one command's outputs, dashed id", B + "/bash_events/search?command_id__eq={dashed:2}"),
            get("search a command id that is not an output's", B + "/bash_events/search?command_id__eq=00000000000040008000000000000000"),
            get("search order > 0", B + "/bash_events/search?order__gt=0"),
            get("search order > -1", B + "/bash_events/search?kind__eq=BashOutput&order__gt=-1&limit=2"),
            get("search a page of 3", B + "/bash_events/search?limit=3"),
            get("search the next page", B + "/bash_events/search?limit=3", page_from=12),
            get("search an unknown page id", B + "/bash_events/search?limit=2&page_id=nope"),
            get("search after the epoch", B + "/bash_events/search?timestamp__gte=2000-01-01T00:00:00Z&kind__eq=BashCommand"),
            get("search before the epoch", B + "/bash_events/search?timestamp__lt=2000-01-01T00:00:00%2B02:00"),
            get("search with naive times", B + "/bash_events/search?timestamp__gte=2000-01-01T00:00:00&timestamp__lt=2100-01-01&kind__eq=BashCommand"),
            get("search with every parameter wrong", B + "/bash_events/search?kind__eq=BashError&command_id__eq=nope&timestamp__gte=x&timestamp__lt=2020-13-01&order__gt=1.5&sort_order=up&limit=0"),
            get("search with a limit over 100", B + "/bash_events/search?limit=101"),
            get("get a command", B + "/bash_events/{id:2}"),
            get("get an output", B + "/bash_events/{id:1}"),
            get("get an unknown id", B + "/bash_events/nope"),
            req("batch get", "GET", B + "/bash_events/", body='["{id:1}", "nope", "{id:2}"]', headers=JSON_CT),
            req("batch get with no body", "GET", B + "/bash_events/"),
            req("batch get, not a list", "GET", B + "/bash_events/", body='{"a": 1}', headers=JSON_CT),
            req("batch get, not strings", "GET", B + "/bash_events/", body='["a", 1, null]', headers=JSON_CT),
        ],
    },
    {
        "name": "start, stop and time out",
        "steps": [
            post("start a long command", B + "/start_bash_command", {"command": "echo started; sleep 30", "timeout": 60}, pause=0.5),
            post("stop it", B + "/bash_commands/{id:1}/stop"),
            {"name": "wait for its output", "wait": "{id:1}"},
            get("its outputs", B + "/bash_events/search?kind__eq=BashOutput&command_id__eq={id:1}"),
            post("stop it again", B + "/bash_commands/{id:1}/stop"),
            post("stop an unknown command", B + "/bash_commands/00000000-0000-4000-8000-000000000000/stop"),
            post("stop a bad id", B + "/bash_commands/nope/stop"),
            post("execute past its timeout", B + "/execute_bash_command", {"command": "echo before; sleep 10; echo after", "timeout": 1}),
            post("execute a trap on SIGTERM", B + "/execute_bash_command",
                 {"command": "trap 'echo caught; exit 7' TERM; echo ready; sleep 10 & wait", "timeout": 1}),
            post("start and wait", B + "/start_bash_command", {"command": "echo quick"}),
            {"name": "wait for the quick one", "wait": "{last}"},
            req("clear the events", "DELETE", B + "/bash_events"),
            get("search after clearing", B + "/bash_events/search"),
            req("clear nothing", "DELETE", B + "/bash_events"),
        ],
    },
    {
        "name": "request bodies and folders",
        "steps": [
            post("start without a command", B + "/start_bash_command", {"cwd": "/tmp"}),
            post("start with wrong types", B + "/start_bash_command", {"command": 1, "cwd": 2, "timeout": "soon"}),
            post("start with a timeout as text", B + "/start_bash_command", {"command": "true", "timeout": "5", "extra": 1}),
            {"name": "wait for it", "wait": "{last}"},
            post("start with a list", B + "/start_bash_command", "[1]"),
            post("start with invalid JSON", B + "/start_bash_command", "{"),
            post("start with no body", B + "/start_bash_command"),
            post("execute in a missing folder", B + "/execute_bash_command", {"command": "pwd", "cwd": "{root}/missing"}),
            post("execute in a file", B + "/execute_bash_command", {"command": "pwd", "cwd": PROJECT + "/file.txt"}),
            post("execute a missing program", B + "/execute_bash_command", {"command": "no-such-program-qa"}),
        ],
    },
    {
        "name": "large output in chunks",
        "steps": [
            post("execute 2.5 MiB of output", B + "/execute_bash_command",
                 {"command": "head -c 2621440 /dev/zero | tr '\\0' a; head -c 1048577 /dev/zero | tr '\\0' b >&2"}),
            get("its outputs", B + "/bash_events/search?kind__eq=BashOutput"),
        ],
    },
    {
        "name": "encrypted events and legacy files",
        "encrypted": True,
        "legacy_files": {
            "20200101000000000000_BashCommand_0123456789abcdef0123456789abcdef": json.dumps(
                {"command": "legacy", "cwd": None, "timeout": 300, "id": "0123456789abcdef0123456789abcdef",
                 "timestamp": "2020-01-01T00:00:00Z", "kind": "BashCommand"}, indent=2),
            "20200101000000000001_BashOutput_0123456789abcdef0123456789abcdef_fedcba9876543210fedcba9876543210": json.dumps(
                {"id": "fedcba98-7654-3210-fedc-ba9876543210", "timestamp": "2020-01-01T00:00:00.000001+00:00",
                 "command_id": "0123456789abcdef0123456789abcdef", "order": 0, "exit_code": 0,
                 "stdout": "old\n", "kind": "BashOutput", "extra": True}),
            "20200101000000000002_BashOutput_0123456789abcdef0123456789abcdef_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa": "not json",
            "20200101000000000003_BashOutput_0123456789abcdef0123456789abcdef_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb": "gAAAAAnot-a-token",
            "20200101000000000004_BashThing_cccccccccccccccccccccccccccccccc": '{"kind": "BashThing"}',
            ".hidden": "x",
        },
        "steps": [
            post("execute", B + "/execute_bash_command", {"command": "echo secret"}),
            get("search everything", B + "/bash_events/search"),
            get("get the legacy output", B + "/bash_events/fedcba9876543210fedcba9876543210"),
            get("get the broken one", B + "/bash_events/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"),
        ],
    },
    {
        "name": "a conversation's bash service",
        "steps": [
            post("create the conversation", "/api/conversations",
                 {"conversation_id": CONV, "workspace": {"working_dir": PROJECT},
                  "agent_settings": {"llm": {"model": "placeholder/model", "api_key": "sk-qa-key"}}},
                 setup=True),
            post("create one to archive", "/api/conversations",
                 {"conversation_id": ARCHIVED, "workspace": {"working_dir": PROJECT},
                  "agent_settings": {"llm": {"model": "placeholder/model", "api_key": "sk-qa-key"}}},
                 setup=True),
            post("archive it", "/api/conversations/" + ARCHIVED + "/archive", setup=True),
            post("execute in the workspace", RT + "/execute_bash_command", {"command": "pwd"}),
            post("execute in a folder inside", RT + "/execute_bash_command", {"command": "pwd", "cwd": PROJECT + "/sub"}),
            post("execute outside the workspace", RT + "/execute_bash_command", {"command": "pwd", "cwd": "/tmp"}),
            post("execute in a relative folder", RT + "/execute_bash_command", {"command": "pwd", "cwd": "sub"}),
            get("its search", RT + "/bash_events/search?kind__eq=BashCommand"),
            get("the server's search", B + "/bash_events/search"),
            get("its event by id", RT + "/bash_events/{id:1}"),
            post("an unknown conversation", "/api/conversations/00000000000040008000000000000000/bash/execute_bash_command", {"command": "pwd"}),
            post("an archived conversation", "/api/conversations/" + ARCHIVED + "/bash/execute_bash_command", {"command": "pwd"}),
            post("a bad conversation id and a bad body", "/api/conversations/nope/bash/start_bash_command", {"cwd": 1}),
            post("a bad conversation id and a bad command id", "/api/conversations/nope/bash/bash_commands/nope/stop"),
            get("a bad conversation id and bad search parameters", "/api/conversations/nope/bash/bash_events/search?limit=0"),
            req("clear its events", "DELETE", RT + "/bash_events"),
        ],
    },
    {
        "name": "the bash socket",
        "steps": [
            post("execute first", B + "/execute_bash_command", {"command": "echo before"}),
            {"name": "resend everything", "socket": "?resend_mode=all", "expect": 2},
            {"name": "resend everything, the old way", "socket": "?resend_all=true", "expect": 2},
            {"name": "run a command on the socket", "socket": "",
             "send": ['{"command": "echo from-socket"}'], "expect": 2},
            {"name": "frames the socket refuses", "socket": "",
             "send": ["not json", '{"cwd": 1}', "[1]", {"bytes": "x"},
                      '{"type": "auth", "session_api_key": "' + SESSION_KEY + '"}'],
             "expect": 4},
        ],
    },
]


result = {
    "generated_from": {"openhands-agent-server": version("openhands-agent-server"), "pydantic": version("pydantic")},
    "session_key": SESSION_KEY,
    "secret_key": SECRET_KEY,
    "scenarios": [run(s) for s in SCENARIOS if not os.environ.get("QA_ONLY") or s["name"] == os.environ["QA_ONLY"]],
}


def repeated(v):
    mid = len(v) // 2
    for size in range(1, 4097):
        unit = v[mid : mid + size]
        start = mid
        while start >= size and v[start - size : start] == unit:
            start -= size
        end = mid + size
        while v[end : end + size] == unit:
            end += size
        if end - start > 65536:
            return {"prefix": v[:start], "unit": unit, "count": (end - start) // size, "suffix": v[end:]}
    return None


def compact(value):
    if isinstance(value, list):
        return [compact(v) for v in value]
    if not isinstance(value, dict):
        return value
    out = {}
    for key, v in value.items():
        rep = repeated(v) if isinstance(v, str) and len(v) > 65536 else None
        if rep:
            out[key + "_repeat"] = rep
        else:
            out[key] = compact(v)
    return out


json.dump(compact(result), sys.stdout, ensure_ascii=False, indent=1)
print()
sys.stdout.flush()
os._exit(0)
