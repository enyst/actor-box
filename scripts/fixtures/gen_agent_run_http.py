"""Record the Python server running an agent turn against a scripted fake LLM.

No model key exists here, so the LLM is a fake OpenAI-compatible Chat
Completions server (`FakeLLM`, below) on 127.0.0.1 that answers each
`POST /v1/chat/completions` with the next response of the scenario's
script, as JSON or as a server-sent event stream, and records every request
it gets: method, path, the headers that matter (`HEADERS`) and the body text
exactly as sent. A scripted response may be gated: the server then holds it
until a `release` step, so a pause or an interrupt lands while the LLM call
is in flight.

A conversation's LLM points at it with `base_url` and the model
`openai/fake-model` (LiteLLM's OpenAI provider, which sends the request
to `<base_url>/chat/completions` with no lookups elsewhere).

Each scenario starts a fresh in-process server (`create_app`, FastAPI's
TestClient) on a fresh directory, always the same one (`ROOT`,
`/tmp/actor-box-qa-run`, removed and made again before each scenario and
removed after the last; not under TMPDIR), so outputs, the points where a
long one is cut and the hash names of saved outputs are the same on every
machine. The recorder holds an flock on `/tmp/actor-box-qa-run.lock`
for its whole run, and the replay holds it while a scenario runs, so runs
on one machine wait for each other instead of sharing the directory. It
sends the steps in order:

- `http`: a request; its status, content type and body are recorded;
- `wait`: poll the conversation until its run is over (the status is not
  `running` and no run task is left), then record nothing but the files;
- `ws_open` / `ws_send` / `ws_recv` / `ws_close`: a socket; `ws_recv`
  records every frame until the socket is quiet for `QUIET` seconds;
- `release`: let the gated LLM response go.

A scenario may name workspace `files` (written before the server starts,
under `{root}/ws/<name>`, with modes), agent `tools`, and a config flag
`terminal_without_executor` (the terminal registered with no executor, as
a Python tool that is unavailable). Its LLM script may name `{root}`.

After every step the conversations directory and the workspaces under
`ws/` are compared with the ones before and the changes recorded (text and
mode, base64 for bytes that are not UTF-8, size and SHA-256 over 1 MiB;
`null` for a removed file; the `.git` the server makes is left out).
A snapshot is taken once no event append is half done (`settled`: each
events directory has one `.eventlog-len-N.marker`, N its event count), so a
stats update landing during the snapshot cannot leave a passing marker in
the recording; the replay waits the same way.
At the end the LLM requests of the whole scenario are recorded in order.

Normalized in answers, frames, files and LLM requests alike (`Norm`):

- the scenario's root directory becomes `{root}` (only whole: a piece of
  it a truncation leaves is kept as it is, the same on every machine) and
  the fake LLM's `http://127.0.0.1:<port>` becomes `{llm}`;
- a date and time (`YYYY-MM-DDTHH:MM` with optional seconds and fraction)
  becomes `{time}`, its zone suffix kept;
- every UUID that is not a fixed conversation id becomes `{uuid:N}`, N
  counting distinct UUIDs in the order they first show up in the recording
  (so an event id and the `parent_id`, `leaf_event_id` or
  `last_user_message_id` that name it read the same); 32-hex ids that are
  not conversation ids (`attempt_id`) become `{hex:N}` likewise;
- a response latency or a cost's timestamp (`"latency": <float>`,
  `"timestamp": <float>`) becomes `"{latency}"` / `"{timestamp}"`;
- the host name and user a terminal's prompt reports (`"hostname"`,
  `"username"`) become `{hostname}` and `{username}`; changed files are
  sorted by their normalized names;
- a file's mode is `"{0o666-umask}"` when it is the default mode (0o666
  less the umask, which the recorder pins to 022): the replay's umask may
  differ.

Each scenario runs with an environment that is the same everywhere
(`pinned_env`): `{root}/bin` (an empty executable `python`) first on PATH,
so the interpreter a terminal's prompt reports, and with it where a long
output is cut and the hash a saved output is named by, is
`{root}/bin/python` on every machine (a saved output's
`terminal_output_<sha8>.txt` name is so recorded as it is); HOME an empty
`{root}/home` (no ~/.bashrc); LANG and LC_ALL `C.UTF-8`; no TMUX or
CDPATH. No terminal command prints a host's own text (a command-not-found
message, a tool version, a listing of system files).

The `stats` state update is racy in Python: the LLM layer's stats callback
hands it to a worker thread that appends it once it gets the state lock,
usually right before the agent's reply, sometimes after `finished`. A
recording where it landed anywhere but right before the agent's
`MessageEvent` is made again (`ordered`), up to `ATTEMPTS` times, so the
fixture pins the usual order, the one actor-box always writes. A failed
call's stats come right before the error status instead; in a scenario
marked `retried` (two metered attempts in one call) the call's two stats
updates come in a row, the first attempt's first. In a scenario marked
`paused_in_wait` (a pause or an interrupt during the retry wait) the first
attempt's stats update comes right before the `paused` status: it is
written when the answer comes, before the wait. A reply with tool calls
gets its stats update after its `ActionEvent`s (and the errors of refused
calls) and before the first result, when the batch releases the state
lock; that is the order kept for them.

`owner_lease.json` is not recorded (its owner, pid and expiry differ per
process); the lease is checked by its own tests.

Run with the agent-server's venv:
  cd /tmp
  OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_agent_run_http.py > $ACTOR_BOX/test/fixtures/agent_run_http.json
"""

import base64
import hashlib
import json
import types
import itertools
import uuid
import urllib.parse
import os
import re
import stat
import tempfile
import sys
import fcntl
import shutil
import signal
import subprocess
import threading
import time
import socketserver
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from importlib.metadata import version
from pathlib import Path

import anyio
from fastapi.testclient import TestClient

import openhands.sdk.llm.llm_profile_store as llm_profile_store
import openhands.sdk.skills.skill as skill_module
from openhands.agent_server.api import create_app
import openhands.agent_server.projects_router as projects_router
import openhands.agent_server.project_comments as project_comments
import openhands.agent_server.project_profiles as project_profiles
import openhands.agent_server.project_service as project_service
import httpx
import openhands.tools.project.impl as project_impl
import openhands.tools.child_conversation.impl as child_impl
import openhands.agent_server.conversation_service as conversation_service_module
import openhands.tools.conversation_mentions.impl as mentions_impl
from openhands.agent_server.config import Config

SESSION_KEY = "qa-run-session-key"
# A test-only P-384 key (never used anywhere else): scenarios with
# `"auth": True` in their config trust it, and a step's `token` claims are
# signed with it at run time (a token lives an hour at most, so tokens are
# not recorded; the replay signs the same claims with this key).
AUTH_JWK = {
    "kty": "EC",
    "crv": "P-384",
    "x": "nCLQIhHUKcY7yw7wkPjcopGrFBaG1PKM1pRWaPS0exBVLtfdTL3lpAY1gLD1LKKL",
    "y": "yeeU_1X1KMfxr8OFMmuNO0A0inw_k0qeYT0WK_Qxvxk2jnEN0OQIiHWQANDIbFo4",
    "d": "P0b_EvA-FnHjormOxazW4AxH9PPwKOsZT7YbffxqYuplqxDNDHQ-o9ur82pqIACD",
}
AUTH_KID = "qa-run"


def auth_token(claims):
    from joserfc import jwk, jwt

    now = int(time.time())
    full = {"iss": "https://canvas.test", "aud": "agent-server", "sub": "github:1", "scope": "api", "nbf": now - 5, "exp": now + 600}
    full.update(claims)
    return jwt.encode({"alg": "ES384", "kid": AUTH_KID}, full, jwk.ECKey.import_key(AUTH_JWK), algorithms=["ES384"])


def auth_public_keys():
    from joserfc import jwk

    public = jwk.ECKey.import_key(AUTH_JWK).as_pem(private=False).decode()
    return [{"kid": AUTH_KID, "public_key": public, "issuer": "https://canvas.test", "audience": "agent-server"}]


def step_headers(step, headers):
    """A step's request headers: its `token`'s bearer in place of the
    session key, then its own `headers`."""
    out = dict(headers)
    if "token" in step:
        out.pop("X-Session-API-Key", None)
        out["Authorization"] = "Bearer " + auth_token(step["token"])
    out.update(step.get("headers", {}))
    return out

QUIET = 1.0
MODEL = "openai/fake-model"
API_KEY = "sk-fake-key"

# The request headers that say something about the call (the rest are the
# OpenAI client's own: user agent, retry counters, runtime versions).
HEADERS = [
    "content-type",
    "accept",
    "authorization",
    "http-referer",
    "x-title",
    "x-litellm-session-id",
]

NAMES = [
    "first",
    "second",
    "third",
    "fourth",
    "fifth",
    "sixth",
    "seventh",
    "eighth",
    "empty",
    "once",
    "retried",
    "denied",
    "nochoices",
    "capped",
    "reasoning",
    "streamreason",
    "nochoice",
    "retrywait",
    "pausewait",
    "thinking",
    "streamthink",
    "streamcap",
    "finish",
    "think",
    "tracker",
    "editor",
    "editerr",
    "badcall",
    "parallel",
    "noterm",
    "streamtools",
    "terminal",
    "termwait",
    "termsecret",
    "termfn",
    "gateok",
    "gatetools",
    "gatemint",
    "gatechat",
    "gatelease",
    "gatedown",
    "gatestream",
    "gatemodel",
    "gatenosock",
    "gaterelative",
    "gateauto",
    "gateprofile",
    "pgate",
    "termlookup",
    "termlease",
    "sockinbox",
    "authors",
    "authpark",
    "confirm",
    "reject",
    "risky",
    "obo",
    "obomsg",
    "restart",
    "capwait",
    "capbusy",
    "capnone",
    "caprerun",
    "analyzer",
    "actfirst",
    "actsecond",
    "switch",
    "switchearly",
    "switchrun",
    "switchplain",
    "switchsame",
    "switchmid",
    "switchlate",
    "router",
    "routerread",
    "composer",
    "composer2",
    "mcpadd",
    "mcppre",
    "mcpdup",
    "condense",
    "compact",
    "nocond",
    "noopcond",
    "overflow",
    "condlimit",
    "condretry",
    "condfail",
    "nocondwin",
]
IDS = {name: f"c0ffee{i:02d}-0000-4000-8000-{i:012d}" for i, name in enumerate(NAMES, 1)}
# A conversation launched from an agent profile, and the profile.
IDS.update(canvas="c0ffee90-0000-4000-8000-000000000090", pcanvas="c0ffee91-0000-4000-8000-000000000091")
# The projects router's uuid4, fixed: each scenario's projects get these ids
# in order.
# hold_lease: another (live, never expiring) server's lease.
FOREIGN_LEASE = {"owner_instance_id": "another-server", "generation": 7, "expires_at": 4102444800.0}
PROJECT_IDS = [f"facade{i:02d}-0000-4000-8000-{i:012d}" for i in range(1, 10)]
# The same with delegation: the profile's task tool is scoped to its tools.
# A project's coordinator, and the predefined coordinator profile.
IDS.update(coord="c00d0001-0000-4000-8000-000000000001", pcoord="babe0001-0000-4000-8000-000000000001")
IDS.update(coord2="c00d0002-0000-4000-8000-000000000002")
# Forks, and the message a fork branches at.
IDS.update(fork1="f0f0f001-0000-4000-8000-000000000001", fork2="f0f0f002-0000-4000-8000-000000000002")
IDS.update(forkmsg="f0f0f0aa-0000-4000-8000-0000000000aa")
IDS.update(worker="c00d0003-0000-4000-8000-000000000003", pworker="babe0002-0000-4000-8000-000000000002")
IDS.update(delegate="c0ffee92-0000-4000-8000-000000000092", pdelegate="c0ffee93-0000-4000-8000-000000000093")
# Skills: a profile launch's catalog, the workspace's, keywords, invoke_skill.
IDS.update(skills="c0ffee94-0000-4000-8000-000000000094", pskills="c0ffee95-0000-4000-8000-000000000095")
# Automatic titles.
IDS.update(
    titled="c0ffee96-0000-4000-8000-000000000096",
    untitled="c0ffee97-0000-4000-8000-000000000097",
    titlelater="c0ffee98-0000-4000-8000-000000000098",
    titleprofile="c0ffee99-0000-4000-8000-000000000099",
    titleusage="c0ffee9b-0000-4000-8000-00000000009b",
)
# Client tools (run by the client, acknowledged by the server).
IDS.update(clienttools="c0ffee9a-0000-4000-8000-00000000009a", clientsummary="c0ffee9c-0000-4000-8000-00000000009c")
# MCP servers (a small stdio server in Elixir, written into the root).
IDS.update(
    mcp="c0ffee9d-0000-4000-8000-00000000009d",
    mcptwo="c0ffee9e-0000-4000-8000-00000000009e",
    mcpoff="c0ffee9f-0000-4000-8000-00000000009f",
)
# A message sent again under its message_id, and the ids it is sent under.
IDS.update(
    resend="c0ffeea0-0000-4000-8000-0000000000a0",
    resendinit="c0ffeea1-0000-4000-8000-0000000000a1",
    msgone="c0ffeea2-0000-4000-8000-0000000000a2",
    msgtwo="c0ffeea3-0000-4000-8000-0000000000a3",
    msgthree="c0ffeea4-0000-4000-8000-0000000000a4",
    resendrun="c0ffeea5-0000-4000-8000-0000000000a5",
    msgfour="c0ffeea6-0000-4000-8000-0000000000a6",
    msgfive="c0ffeea7-0000-4000-8000-0000000000a7",
)
# MCP servers over HTTP (the same Elixir server, serving HTTP).
IDS.update(mcphttp="c0ffeeb0-0000-4000-8000-0000000000b0", mcpsse="c0ffeeb1-0000-4000-8000-0000000000b1")
HEX = {name: value.replace("-", "") for name, value in IDS.items()}
UNKNOWN = "ffffffff-ffff-ffff-ffff-ffffffffffff"
FIXED = set(IDS.values()) | {UNKNOWN}

TIME = re.compile(r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}(?::\d{2}(?:\.\d{1,6})?)?")
# find_conversations' "last active YYYY-MM-DD HH:MM UTC".
LAST_ACTIVE = re.compile(r"last active \d{4}-\d{2}-\d{2} \d{2}:\d{2} UTC")
UUID = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")
HEX32 = re.compile(r"(?<![0-9a-f])[0-9a-f]{32}(?![0-9a-f])")
# The SDK puts LiteLLM's ModelResponse repr in an LLMNoResponseError's
# detail; actor-box has no such object, so the repr is not compared.
NO_RESPONSE = re.compile(r'((?:or reasoning|is less than 1)\. Response: )[^"\\]*')
LATENCY = re.compile(r'"(latency|timestamp)": ?[0-9][0-9.e\-]*')
# The machine's host name and Python, as a terminal's prompt reports them.
HOSTNAME = re.compile(r'("hostname": ?")[^"\\]*(")')
USERNAME = re.compile(r'("username": ?")[^"\\]*(")')
# Every scenario runs in this directory, on the recorder and on the replay:
# a fixed path (not under TMPDIR) keeps outputs, where a long one is cut and
# saved outputs' hash names the same on every machine. The lock beside it
# keeps two runs on one machine from sharing it.
ROOT = Path("/tmp/actor-box-qa-run")
LOCK = Path("/tmp/actor-box-qa-run.lock")
# The umask the recorder runs under, and the mode recorded for a file created
# with the default mode (0o666 less the umask): the replay's umask may differ.
UMASK = 0o022
DEFAULT_MODE = "{0o666-umask}"


FERNET = re.compile(r"gAAAAA[A-Za-z0-9_\-]+=*")


FORGOTTEN = re.compile(r'("forgotten_event_ids":\s*\[)([^\]]*)(\])')


def _sorted_ids(m):
    inner = m.group(2)
    sep = ", " if ", " in inner else ","
    items = sorted(x.strip() for x in inner.split(",")) if inner.strip() else []
    return m.group(1) + sep.join(items) + m.group(3)


class Norm:
    def __init__(self, root, llm_url):
        self.root = str(root)
        self.llm_url = llm_url
        self.uuids = {}
        self.hexes = {}

    def __call__(self, text):
        text = NO_RESPONSE.sub(r"\1{response}", text)
        text = text.replace(self.root, "{root}").replace(self.llm_url, "{llm}")
        # Fernet tokens (a cipher's saved secrets) differ at each write.
        text = FERNET.sub("{fernet}", text)
        text = UUID.sub(self._uuid, text)
        text = HEX32.sub(self._hex, text)
        text = TIME.sub("{time}", text)
        text = LAST_ACTIVE.sub("last active {time} UTC", text)
        text = HOSTNAME.sub(r"\1{hostname}\2", text)
        text = USERNAME.sub(r"\1{username}\2", text)
        text = LATENCY.sub(lambda m: m.group(0).split(":")[0] + ': "{' + m.group(1) + '}"', text)
        # A Condensation's forgotten ids are a set, written in hash order.
        return FORGOTTEN.sub(_sorted_ids, text)

    def _uuid(self, m):
        value = m.group(0)
        if value in FIXED:
            return value
        return "{uuid:%d}" % self.uuids.setdefault(value, len(self.uuids) + 1)

    def _hex(self, m):
        value = m.group(0)
        if value in HEX.values() or value == UNKNOWN.replace("-", ""):
            return value
        return "{hex:%d}" % self.hexes.setdefault(value, len(self.hexes) + 1)


## The fake LLM


# Title requests (the server's automatic title) are told apart by their
# system prompt and answered from their own script, so they cannot take an
# agent reply whichever comes first. A reply with `"after_agent": true` is
# held until the agent's first request has come (the run has started).
TITLE_MARK = "generates concise, descriptive titles"


# What the fake model's server answers to a GET (a LookupSecret's URL):
# text, or (content type, bytes) for an answer in another charset.
LOOKUPS = {
    "/secret/remote": "tok-remote-888",
    "/secret/latin": ("text/plain; charset=iso-8859-1", b"caf\xe9-latin"),
    "/secret/euro": ("text/plain; charset=windows-1252", b"\x80-euro-\x93q\x94"),
    "/secret/bad": ("text/plain", b"bad-\xff-utf8-\xe2\x82"),
}


class FakeLLM:
    def __init__(self):
        self.script = []
        self.requests = []
        self.title_script = []
        self.title_requests = []
        self.worker_script = []
        self.worker_requests = []
        self.gate = threading.Event()
        self.lock = threading.Lock()
        fake = self

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def do_POST(self):
                n = int(self.headers.get("content-length", 0))
                body = self.rfile.read(n).decode()
                headers = {k.lower(): v for k, v in self.headers.items()}
                title = TITLE_MARK in body
                # A worker's model (base URL `{llm}/worker/v1`) has a script
                # of its own, so a worker and its coordinator running at
                # once never take each other's replies.
                worker = self.path.startswith("/worker/")
                with fake.lock:
                    (fake.title_requests if title else fake.worker_requests if worker else fake.requests).append(
                        {
                            "method": "POST",
                            "path": self.path,
                            "headers": {h: headers[h] for h in HEADERS if h in headers},
                            "body": body,
                        }
                    )
                    script = fake.title_script if title else fake.worker_script if worker else fake.script
                    reply = script.pop(0) if script else {"status": 500, "json": {"error": "script exhausted"}}
                if reply.get("after_agent"):
                    deadline = time.time() + 30
                    while not fake.requests and time.time() < deadline:
                        time.sleep(0.01)
                if reply.get("gate"):
                    fake.gate.wait(30)
                fake.answer(self, reply)

            def do_GET(self):
                # A LookupSecret's URL: `LOOKUPS` by path, else 404.
                headers = {k.lower(): v for k, v in self.headers.items()}
                with fake.lock:
                    fake.requests.append(
                        {
                            "method": "GET",
                            "path": self.path,
                            "headers": {h: headers[h] for h in HEADERS + ["x-api-key"] if h in headers},
                            "body": "",
                        }
                    )
                found = LOOKUPS.get(self.path)
                if isinstance(found, tuple):
                    content_type, data = found
                    self.send_response(200)
                    self.send_header("content-type", content_type)
                    self.send_header("content-length", str(len(data)))
                    self.end_headers()
                    self.wfile.write(data)
                elif found is not None:
                    fake.answer(self, {"text": found})
                else:
                    fake.answer(self, {"status": 404, "text": "no such secret"})

            def log_message(self, *args):
                pass

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.url = f"http://127.0.0.1:{self.server.server_address[1]}"
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def reset(self, script, title_script=(), worker_script=()):
        self.script = [dict(r) for r in script]
        self.requests = []
        self.title_script = [dict(r) for r in title_script]
        self.title_requests = []
        self.worker_script = [dict(r) for r in worker_script]
        self.worker_requests = []
        self.gate = threading.Event()

    @staticmethod
    def answer(handler, reply, gate=False):
        if "text" in reply:
            data = reply["text"].encode()
            handler.send_response(reply.get("status", 200))
            handler.send_header("content-type", "text/plain")
        elif "sse" in reply:
            payload = "".join(f"data: {json.dumps(c)}\n\n" for c in reply["sse"]) + "data: [DONE]\n\n"
            data = payload.encode()
            handler.send_response(reply.get("status", 200))
            handler.send_header("content-type", "text/event-stream")
        else:
            data = json.dumps(reply["json"]).encode()
            handler.send_response(reply.get("status", 200))
            handler.send_header("content-type", "application/json")
        if gate:
            handler.send_header("x-openhands-gate", "1")
        handler.send_header("content-length", str(len(data)))
        handler.end_headers()
        try:
            handler.wfile.write(data)
        except (BrokenPipeError, ConnectionResetError):
            pass


# The front's credential gate (egress.py's peer), on a Unix socket outside
# `ROOT` (so not in the file snapshots): `POST /mint` answers a lease for
# the bearer reference, `POST /openai/v1/chat/completions` the next reply
# of the fake model's script. Both are recorded with the model's requests,
# their paths marked `gate:`. Every answer carries `X-OpenHands-Gate: 1`
# unless the reply says `"no_gate_header": true`; a scenario's
# `gate_mint` lists the mint replies (`{"text": ...}` by default the lease,
# with an optional `status`).
GATE_SOCKET = Path("/tmp/actor-box-qa-gate.sock")
LEASE = "ohs1_" + "LeaseLeaseLeaseLeaseLeaseLeaseLeaseLeaseLea"


class FakeGate:
    def __init__(self, fake, mint):
        self.mint = [dict(r) for r in mint]
        gate = self

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def address_string(self):
                return "gate"

            def do_POST(self):
                n = int(self.headers.get("content-length", 0))
                body = self.rfile.read(n).decode()
                headers = {k.lower(): v for k, v in self.headers.items()}
                with fake.lock:
                    fake.requests.append(
                        {
                            "method": "POST",
                            "path": "gate:" + self.path,
                            "headers": {h: headers[h] for h in HEADERS if h in headers},
                            "body": body,
                        }
                    )
                    if self.path == "/mint":
                        reply = gate.mint.pop(0) if gate.mint else {"text": LEASE}
                    else:
                        reply = fake.script.pop(0) if fake.script else {"status": 500, "json": {"error": "script exhausted"}}
                FakeLLM.answer(self, reply, gate=not reply.get("no_gate_header"))

            def log_message(self, *args):
                pass

        class Server(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
            daemon_threads = True

        GATE_SOCKET.unlink(missing_ok=True)
        self.server = Server(str(GATE_SOCKET), Handler)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def stop(self):
        self.server.shutdown()
        self.server.server_close()
        GATE_SOCKET.unlink(missing_ok=True)


def completion(text, n=1, prompt=1000, completion_tokens=20, finish="stop", reasoning=None, choices=True, thinking_blocks=None):
    message = {"role": "assistant", "content": text}
    if reasoning is not None:
        message["reasoning_content"] = reasoning
    if thinking_blocks is not None:
        message["thinking_blocks"] = thinking_blocks
    return {
        "json": {
            "id": f"chatcmpl-fake-{n}",
            "object": "chat.completion",
            "created": 1700000000 + n,
            "model": "fake-model",
            "choices": [{"index": 0, "message": message, "finish_reason": finish}] if choices else [],
            "usage": {
                "prompt_tokens": prompt,
                "completion_tokens": completion_tokens,
                "total_tokens": prompt + completion_tokens,
            },
        }
    }


def streamed(
    pieces,
    n=1,
    prompt=1000,
    completion_tokens=20,
    reasoning=(),
    reasoning_tokens=None,
    finish="stop",
    role_content=True,
    thinking_blocks=(),
):
    base = {"id": f"chatcmpl-fake-{n}", "object": "chat.completion.chunk", "created": 1700000000 + n, "model": "fake-model"}
    # `role_content=False`: the role delta has no `content` key at all.
    role = {"role": "assistant", "content": ""} if role_content else {"role": "assistant"}
    chunks = [{**base, "choices": [{"index": 0, "delta": role, "finish_reason": None}]}]
    for block in thinking_blocks:
        chunks.append({**base, "choices": [{"index": 0, "delta": {"thinking_blocks": [block]}, "finish_reason": None}]})
    for piece in reasoning:
        chunks.append({**base, "choices": [{"index": 0, "delta": {"reasoning_content": piece}, "finish_reason": None}]})
    for piece in pieces:
        chunks.append({**base, "choices": [{"index": 0, "delta": {"content": piece}, "finish_reason": None}]})
    chunks.append({**base, "choices": [{"index": 0, "delta": {}, "finish_reason": finish}]})
    usage = {"prompt_tokens": prompt, "completion_tokens": completion_tokens, "total_tokens": prompt + completion_tokens}
    # Without it LiteLLM counts the streamed reasoning with tiktoken, which
    # actor-box does not (it records the provider's count only).
    if reasoning_tokens is not None:
        usage["completion_tokens_details"] = {"reasoning_tokens": reasoning_tokens}
    chunks.append(
        {
            **base,
            "choices": [],
            "usage": usage,
        }
    )
    return {"sse": chunks}


def streamed_tool_calls(deltas, n=1, prompt=1000, completion_tokens=20):
    """A streamed reply of tool-call deltas only, each item one chunk's
    `tool_calls` list, finishing with `tool_calls`."""
    base = {"id": f"chatcmpl-fake-{n}", "object": "chat.completion.chunk", "created": 1700000000 + n, "model": "fake-model"}
    chunks = [{**base, "choices": [{"index": 0, "delta": {"role": "assistant", "content": None}, "finish_reason": None}]}]
    for calls in deltas:
        chunks.append({**base, "choices": [{"index": 0, "delta": {"tool_calls": calls}, "finish_reason": None}]})
    chunks.append({**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]})
    usage = {"prompt_tokens": prompt, "completion_tokens": completion_tokens, "total_tokens": prompt + completion_tokens}
    chunks.append({**base, "choices": [], "usage": usage})
    return {"sse": chunks}


## Steps


def make_config(root, config):
    return Config(
        session_api_keys=[SESSION_KEY],
        conversations_path=root / "conversations",
        # A project's own coordinator folder goes under it.
        workspace_path=root / "workspace",
        # Under ws/, so the worktrees' files are in the tree snapshot.
        conversation_worktree_root=root / "ws" / "worktrees",
        preload_tools=False,
        enable_browser=config.get("enable_browser", False),
        auth_public_keys=auth_public_keys() if config.get("auth") else [],
        # A cipher, so that the LLM key is saved and a cold wake can run.
        **({"secret_key": config["secret_key"]} if config.get("secret_key") else {}),
        **({"max_concurrent_runs": config["max_concurrent_runs"]} if config.get("max_concurrent_runs") else {}),
    )


ASK_REF = re.compile(r"\{ask:(\w+)\}")


def latest_ask(root, name):
    """The id of the latest `ask_user` call saved in conversation `name`."""
    events = Path(root) / "conversations" / HEX[name] / "events"
    found = None
    for path in sorted(events.glob("event-*.json")):
        event = json.loads(path.read_text())
        if event.get("kind") == "ActionEvent" and event.get("tool_name") == "ask_user":
            found = event["id"]
    return found


def resolve(text, root, llm_url):
    text = text.replace("{root}", str(root)).replace("{llm}", llm_url)
    text = ASK_REF.sub(lambda m: latest_ask(root, m.group(1)) or "", text)
    for name in IDS:
        text = text.replace("{dashed:" + name + "}", IDS[name])
        text = text.replace("{" + name + "}", HEX[name])
    return text


MARKER = re.compile(r"(?:^|/)events/\.eventlog-len-(\d+)\.marker$")
EVENT_FILE = re.compile(r"(?:^|/)events/event-\d+-[^/]+\.json$")


def settled(snapshot):
    """Whether no event append is half done: each events directory has one
    length marker naming its event count (none when it has no events).

    An append removes the old marker, writes the event, then writes the new
    marker; a snapshot taken in between (a stats update landing late) would
    record a passing state that the other side may not hit.
    """
    counts, markers = {}, {}
    for name in snapshot:
        if m := MARKER.search(name):
            markers.setdefault(name[: m.start()], []).append(int(m.group(1)))
        elif EVENT_FILE.search(name):
            prefix = name[: EVENT_FILE.search(name).start()]
            counts[prefix] = counts.get(prefix, 0) + 1
    for prefix in set(counts) | set(markers):
        n = counts.get(prefix, 0)
        if markers.get(prefix, []) != ([n] if n else []):
            return False
    return True


def files(root):
    """The conversations directory, once no event append is half done (up to 3 s)."""
    deadline = time.time() + 3
    while True:
        snapshot = _files(root)
        if settled(snapshot) or time.time() > deadline:
            return snapshot
        time.sleep(0.05)


BIG = 1024 * 1024


def _files(root):
    """The conversations directory (names relative to it) and the
    workspaces under `ws/` (names absolute, so `{root}/ws/...` once
    normalized; the `.git` the server makes in each is left out). A file is its text when it is UTF-8, else its bytes in
    base64; one over 1 MiB is its size and SHA-256."""
    conversations = root / "conversations"
    out = {}
    for base, relative in ((conversations, True), (root / "ws", False)):
        for path in sorted(base.rglob("*")):
            if path.is_dir() or path.name == "owner_lease.json" or ".git" in path.relative_to(base).parts:
                continue
            try:
                data = path.read_bytes()
                mode = stat.S_IMODE(path.lstat().st_mode)
                mode = DEFAULT_MODE if mode == 0o666 & ~UMASK else oct(mode)
            except FileNotFoundError:
                continue
            if len(data) > BIG:
                entry = {"size": len(data), "sha256": hashlib.sha256(data).hexdigest(), "mode": mode}
            else:
                try:
                    entry = {"text": data.decode("utf-8"), "mode": mode}
                except UnicodeDecodeError:
                    entry = {"base64": base64.b64encode(data).decode(), "mode": mode}
            out[str(path.relative_to(conversations)) if relative else str(path)] = entry
    return out


def changes(before, after, norm):
    out = {}
    names = sorted(set(before) | set(after))
    for name in names:
        if name not in after:
            out[norm(name)] = None
        elif before.get(name) != after[name]:
            entry = dict(after[name])
            if "text" in entry:
                entry["text"] = norm(entry["text"])
            out[norm(name)] = entry
    # Sorted again once normalized ({root} sorts unlike the path).
    return dict(sorted(out.items()))


# The environment of a scenario's setup git commands: no user or system
# config, pinned names and dates (never UTC: newer git prints it as Z).
SETUP_GIT_ENV = {
    "GIT_CONFIG_NOSYSTEM": "1",
    "GIT_CONFIG_GLOBAL": "/dev/null",
    "GIT_AUTHOR_NAME": "Ada Tester",
    "GIT_AUTHOR_EMAIL": "ada@example.com",
    "GIT_COMMITTER_NAME": "Ada Tester",
    "GIT_COMMITTER_EMAIL": "ada@example.com",
    "GIT_AUTHOR_DATE": "2026-12-01T10:00:00+02:00",
    "GIT_COMMITTER_DATE": "2026-12-01T10:00:00+02:00",
}


def setup_git(root, commands):
    """Run a scenario's setup shell commands (`{root}` resolved) in the root,
    before the server starts: repositories with commits, origins, branches."""
    for command in commands:
        subprocess.run(resolve(command, root, ""), shell=True, cwd=root, env={**os.environ, **SETUP_GIT_ENV}, check=True, capture_output=True)


def setup_files(root, files):
    """Write a scenario's workspace files before the server starts:
    `{"text": ...}`, `{"base64": ...}` or `{"repeat": text, "times": n}`,
    with an optional octal `mode`."""
    for name, spec in files.items():
        path = Path(resolve(name, root, ""))
        path.parent.mkdir(parents=True, exist_ok=True)
        if "text" in spec:
            path.write_bytes(spec["text"].encode())
        elif "base64" in spec:
            path.write_bytes(base64.b64decode(spec["base64"]))
        else:
            path.write_bytes((spec["repeat"] * spec["times"]).encode())
        if "mode" in spec:
            path.chmod(int(spec["mode"], 8))


def body_json(text, norm):
    try:
        value = json.loads(norm(text))
    except ValueError:
        return {"text": norm(text)}
    return {"json": value}


async def _receive(rx, timeout):
    with anyio.move_on_after(timeout):
        return await rx.receive()
    return None


def frames(ws, norm):
    out = []
    while True:
        message = ws.portal.call(_receive, ws._send_rx, QUIET)
        if message is None:
            return out
        if message["type"] == "websocket.send":
            out.append({"text": norm(message["text"])})
        elif message["type"] == "websocket.close":
            out.append({"close": message.get("code", 1000), "reason": message.get("reason") or ""})
            return out


def wait_title(client, conv):
    """Until the conversation has a title (the automatic one is saved in the
    background)."""
    deadline = time.time() + 60
    while time.time() < deadline:
        response = client.get(f"/api/conversations/{conv}", headers={"X-Session-API-Key": SESSION_KEY})
        if response.json().get("title") is not None:
            time.sleep(0.3)
            return
        time.sleep(0.05)
    raise SystemExit(f"{conv} got no title")


def wait_run(client, conv):
    """Until the conversation's run task is gone and it is not running."""
    service = client.app.state.conversation_service if hasattr(client.app.state, "conversation_service") else None
    deadline = time.time() + 60
    while time.time() < deadline:
        response = client.get(f"/api/conversations/{conv}", headers={"X-Session-API-Key": SESSION_KEY})
        status = response.json().get("execution_status")
        busy = False
        if service is not None:
            event_service = (service._event_services or {}).get(_uuid(conv))
            busy = event_service is not None and event_service._run_task is not None
        if status != "running" and not busy:
            time.sleep(0.3)
            return
        time.sleep(0.05)
    raise SystemExit(f"run of {conv} did not end")


def wait_goal(client, conv):
    """Until the conversation's /goal loop is gone, then its run."""
    from openhands.agent_server.server_context import server_context_of

    service = server_context_of(client.app).conversation_service
    deadline = time.time() + 60
    while time.time() < deadline:
        event_service = (service._event_services or {}).get(_uuid(conv))
        if event_service is None or event_service._goal_loop_task is None:
            return wait_run(client, conv)
        time.sleep(0.05)
    raise SystemExit(f"goal loop of {conv} did not end")


def _uuid(hex_id):
    from uuid import UUID as U

    return U(hex_id)


ATTEMPTS = 8


def _prompt_tokens(event):
    usage = event["value"]["usage_to_metrics"]["default"]["accumulated_token_usage"]
    return usage["prompt_tokens"] if usage else 0


def _refused_call(log, error):
    """Whether an AgentErrorEvent answers a call refused before it ran (its
    action is None)."""
    return any(
        (e.get("id") == error.get("action_id") or e.get("tool_call_id") == error.get("tool_call_id")) and e.get("action") is None
        for e in log
        if e.get("kind") == "ActionEvent"
    )


def ordered(root, retried=False, paused_in_wait=False, titled=False, judge_turns=frozenset(), goal=False):
    """Whether every stats update comes right before the agent's reply (or a failed call's error status).

    For a reply that calls tools Python writes the action events first (and
    the errors of calls refused before they run): the stats update lands
    when the step lets go of the state lock to run the tools, so it comes
    right after them and before the first result.

    In a scenario whose call takes two metered attempts (`retried`: an empty
    reply retried), the call writes one stats update per attempt: they come
    in a row, in the order of the attempts (their token totals growing),
    before the reply or the error. In a scenario paused or interrupted
    during the retry wait (`paused_in_wait`), the first attempt's stats
    update comes right before the `paused` status instead (it is written
    when the answer comes, before the wait).

    In a scenario with an automatic title (`titled`), the title call's stats
    update comes right before the agent call's.
    """
    for events in (root / "conversations").glob("*/events"):
        log = [json.loads(p.read_text()) for p in sorted(events.glob("event-*.json"))]
        last_metrics = {}
        for i, event in enumerate(log):
            if event.get("key") == "stats":
                after = log[i + 1] if i + 1 < len(log) else {}
                reply = after.get("kind") == "MessageEvent" and after.get("source") == "agent"
                # A reply that calls tools: its actions (and the errors of the
                # calls that could not be made actions) come first, then the
                # stats, then the results.
                before = log[i - 1] if i else {}
                calls = before.get("kind") == "ActionEvent" or (
                    before.get("kind") == "AgentErrorEvent" and _refused_call(log, before)
                )
                actions = calls and after.get("kind") != "ActionEvent"
                # A failed call (no reply) records its stats, then the error status.
                failed = after.get("key") == "execution_status" and after.get("value") == "error"
                again = retried and after.get("key") == "stats" and _prompt_tokens(after) > _prompt_tokens(event)
                paused = (
                    paused_in_wait
                    and after.get("key") == "execution_status"
                    and after.get("value") == "paused"
                    and _prompt_tokens(event) > 0
                )
                title = titled and after.get("key") == "stats"
                # Confirmation mode: with an analyzer, the stats land while
                # the verdict's secrets are masked (the lock let go), so
                # right before the SecurityAnalysisEvent; without one, the
                # step keeps the lock to its end, so right after the
                # waiting status that follows the actions.
                analysis = calls and after.get("kind") == "SecurityAnalysisEvent"
                waited = (
                    before.get("key") == "execution_status"
                    and before.get("value") == "waiting_for_confirmation"
                    and i >= 2
                    and log[i - 2].get("kind") == "ActionEvent"
                )
                # A reply whose every call was refused runs nothing: the
                # stats land as the step ends, before the next step.
                refused = calls and before.get("kind") == "AgentErrorEvent"
                # A condenser's summary call lands its stats right after
                # the Condensation; an overflowing call before the request.
                # The condenser's LLM, registered as the run starts, writes
                # its zero usage right after the running status.
                # At the iteration limit the summary's stats land after the
                # run's failure (the error status and event that follow the
                # Condensation).
                condensed = (
                    before.get("kind") == "Condensation"
                    or (after.get("kind") == "CondensationRequest" and before.get("value") != "finished")
                    or (before.get("kind") == "ConversationErrorEvent" and i >= 3 and log[i - 3].get("kind") == "Condensation")
                    # A retried summary call: one update per attempt, in a
                    # row after the Condensation.
                    or (retried and before.get("key") == "stats" and i >= 2 and log[i - 2].get("kind") == "Condensation")
                )
                # Only the registration itself: a condenser entry with no
                # usage, and no new usage anywhere (an agent call's late
                # update carries the condenser's zero entry too).
                metrics = (event.get("value") or {}).get("usage_to_metrics") or {}
                registered = (
                    before.get("key") == "execution_status"
                    and before.get("value") == "running"
                    and "condenser" in metrics
                    and _usage_total(metrics.get("condenser")) == 0
                    and _usage_total(metrics.get("default")) == _usage_total(last_metrics.get("default"))
                )
                # A /goal round's judge (the agent's own LLM) is metered
                # after the run has finished, before the goal's status.
                # A judge whose loop was stopped meanwhile lands after the
                # interrupted status.
                # Told from an ordinary turn's late stats by the call's size
                # (`per_turn_token`): a judge's verdict reply has its own.
                per_turn = (
                    ((event.get("value") or {}).get("usage_to_metrics") or {}).get("default", {})
                    .get("accumulated_token_usage", {})
                    .get("per_turn_token")
                )
                # A judge on a route the stats do not meter writes an update
                # with no usage at all: nothing to tell it by, but an
                # ordinary turn's late update (metered) is still told apart,
                # and only one update can follow `finished`.
                unmetered = not ((event.get("value") or {}).get("usage_to_metrics") or {})
                judged = goal and (per_turn in judge_turns or unmetered) and (
                    (before.get("key") == "execution_status" and before.get("value") == "finished")
                    or (before.get("key") == "goal" and (before.get("value") or {}).get("status") == "interrupted")
                )
                last_metrics = metrics
                if not (reply or actions or failed or again or paused or title or analysis or waited or refused or condensed or registered or judged):
                    if os.environ.get("QA_DEBUG"):
                        print("unordered:", [(e.get("kind"), e.get("key") or e.get("tool_name")) for e in log[max(0, i - 2) : i + 2]], file=sys.stderr)
                    return False
    return True


def run_ordered(fake, scenario):
    for _ in range(scenario.get("attempts", ATTEMPTS)):
        result, root = run(fake, scenario)
        if ordered(
            root,
            scenario.get("retried", False),
            scenario.get("paused_in_wait", False),
            "title_llm" in scenario,
            judge_turns(scenario) if scenario in GOAL_SCENARIOS or scenario.get("goal") else frozenset(),
            scenario in GOAL_SCENARIOS or scenario.get("goal", False),
        ):
            return result
    raise SystemExit(f"{scenario['name']}: the stats update never came right before the reply")


# A judge's reply is recorded with this usage (`verdict`, and the judge
# answers that are not a verdict), which no ordinary turn of a goal
# scenario has: its stats update is told from a late ordinary turn's by
# the call's size.
JUDGE_USAGE = (500, 30)


def _usage_total(entry):
    usage = (entry or {}).get("accumulated_token_usage") or {}
    return (usage.get("prompt_tokens") or 0) + (usage.get("completion_tokens") or 0)


def _ordering_cases():
    """Orders `ordered` must reject, checked on synthetic logs before recording."""

    def stats(default):
        zero = {"accumulated_token_usage": {"prompt_tokens": 0, "completion_tokens": 0}}
        used = {"accumulated_token_usage": {"prompt_tokens": default, "completion_tokens": 20 if default else 0}}
        return {"kind": "ConversationStateUpdateEvent", "key": "stats", "value": {"usage_to_metrics": {"default": used, "condenser": zero}}}

    def status(value):
        return {"kind": "ConversationStateUpdateEvent", "key": "execution_status", "value": value}

    user = {"kind": "MessageEvent", "source": "user"}
    agent = {"kind": "MessageEvent", "source": "agent"}
    # Two turns: the first reply's update lands after the second turn's
    # running status (the condenser's zero entry rides along).
    late = [user, status("running"), stats(0), stats(1000), agent, status("finished"),
            user, status("running"), stats(2000), agent, status("finished")]
    late_first = [user, status("running"), stats(0), agent, status("finished"),
                  user, status("running"), stats(1000), stats(2000), agent, status("finished")]
    with tempfile.TemporaryDirectory() as tmp:
        for name, log, want in [("in order", late, True), ("a late first reply", late_first, False)]:
            events = Path(tmp) / name / "conversations" / "c" / "events"
            events.mkdir(parents=True)
            for n, event in enumerate(log):
                (events / f"event-{n:05d}-x.json").write_text(json.dumps(event))
            got = ordered(Path(tmp) / name, goal=True, judge_turns=frozenset({530}))
            assert got == want, f"ordered() on {name}: {got}, expected {want}"


def judge_turns(scenario):
    """The call sizes (total tokens) of a goal scenario's judge replies."""
    sizes = set()
    for reply in scenario.get("llm", []):
        usage = (reply.get("json") or {}).get("usage", {})
        if (usage.get("prompt_tokens"), usage.get("completion_tokens")) == JUDGE_USAGE:
            sizes.add(usage.get("total_tokens"))
    return frozenset(sizes)


def fresh_root():
    """`ROOT`, empty: whatever an earlier run left there is removed."""
    shutil.rmtree(ROOT, ignore_errors=True)
    if ROOT.exists():
        raise SystemExit(f"{ROOT}: cannot be removed")
    ROOT.mkdir()
    return ROOT


def run(fake, scenario):
    root = fresh_root()
    project_ids = iter(PROJECT_IDS)
    projects_router.uuid4 = lambda: uuid.UUID(next(project_ids))
    # Comment ids (and the comments file's temporary names) in order.
    comment_ids = (uuid.UUID(f"beef{n:04d}" + "0" * 24) for n in itertools.count(1))
    project_comments.uuid = types.SimpleNamespace(uuid4=lambda: next(comment_ids))
    # A coordinator's id and a predefined project profile's: the scenario's
    # `coordinator_ids` and `profile_ids` (names in IDS), in order.
    config = scenario.get("config", {})
    coordinators = iter(config.get("coordinator_ids", []))
    profiles = iter(config.get("profile_ids", []))
    project_service.uuid4 = lambda: uuid.UUID(IDS[next(coordinators)])
    project_profiles.uuid4 = lambda: uuid.UUID(IDS[next(profiles)])
    # An ordinary child's id: the scenario's `child_ids`, in order. The
    # service draws other ids from the same uuid4 (its instance id, a create
    # without an id), which stay random.
    children = iter(config.get("child_ids", []))

    def child_uuid4():
        if sys._getframe(1).f_code.co_name == "start_child_conversation":
            return uuid.UUID(IDS[next(children)])
        return uuid.uuid4()

    conversation_service_module.uuid4 = child_uuid4
    os.environ["OH_PERSISTENCE_DIR"] = str(root / "persist")
    # A profile launch adds the skill catalog; keep the public one out.
    os.environ["OH_PUBLIC_SKILLS_ENABLED"] = "false"
    # The SDK fixes the user skill directories when it is imported (HOME and
    # OH_PERSISTENCE_DIR then); a server started for this scenario would
    # have them under its root, as the replay reads them.
    skill_module.USER_SKILLS_DIRS = [root / "home" / ".agents" / "skills", root / "persist" / "skills", root / "persist" / "microagents"]
    # Likewise the default LLM profile store (switch_llm's list of profiles):
    # a server started with OH_PERSISTENCE_DIR set lists the profiles saved
    # through its API.
    llm_profile_store._DEFAULT_PROFILE_DIR = root / "persist" / "profiles"
    (root / "conversations").mkdir()
    # `{root}` in the script (paths in tool calls) is the scenario's root.
    fake.reset(
        json.loads(resolve(json.dumps(scenario["llm"]), root, fake.url)),
        json.loads(resolve(json.dumps(scenario.get("title_llm", [])), root, fake.url)),
        json.loads(resolve(json.dumps(scenario.get("worker_llm", [])), root, fake.url)),
    )
    norm = Norm(root, fake.url)
    setup_files(root, scenario.get("files", {}))
    setup_git(root, scenario.get("git", []))
    steps = []
    sockets = {}
    headers = {"X-Session-API-Key": SESSION_KEY}
    config = scenario.get("config", {})
    restore = without_terminal_executor() if config.get("terminal_without_executor") else None
    restore_env = pinned_env(root)
    gate = FakeGate(fake, scenario.get("gate_mint", [])) if config.get("gate") else None
    if "egress_socket" in config:
        os.environ["OH_EGRESS_SOCKET"] = config["egress_socket"]
    else:
        os.environ.pop("OH_EGRESS_SOCKET", None)
    mcp_http = MCPHttp(root, config) if config.get("mcp_http") else None
    try:
        result = _run_steps(scenario, root, fake, norm, steps, sockets, headers, config)
        if mcp_http:
            result["mcp_http_log"] = mcp_http.posts(norm)
    finally:
        if mcp_http:
            mcp_http.stop()
        if gate:
            gate.stop()
        restore_env()
        if restore:
            restore()
    return result, root


class MCPHttp:
    """The test MCP server (`{root}/mcp/server.exs`) serving HTTP on the
    scenario's `mcp_http` port, its requests logged to `{root}/mcp/http.log`;
    with `mcp_token`, it answers 401 without that bearer token."""

    def __init__(self, root, config):
        self.log = root / "mcp" / "http.log"
        env = dict(os.environ, MCP_LOG=str(self.log))
        if config.get("mcp_token"):
            env["MCP_TOKEN"] = config["mcp_token"]
        self.proc = subprocess.Popen(
            ["elixir", str(root / "mcp" / "server.exs"), "--http", str(config["mcp_http"])],
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
        )
        if self.proc.stdout.readline().strip() != b"listening":
            raise SystemExit("the MCP test server did not start")

    def posts(self, norm):
        """The POSTs it received, in order (the GET stream's retries and the
        closing DELETE depend on timing and on when the server stops)."""
        lines = self.log.read_text().splitlines() if self.log.exists() else []
        return [json.loads(norm(line)) for line in lines if json.loads(line)["method"] == "POST"]

    def stop(self):
        try:
            os.killpg(self.proc.pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
        self.proc.wait(timeout=10)


def pinned_env(root):
    """The environment the server (and so its terminals' tmux and bash) gets,
    made the same on every machine; returns the undo.

    The prompt reports `command -v python`, and that path is part of a long
    output's text, so of where its truncation cuts and of the hash a saved
    output is named by: an empty executable `{root}/bin/python` (the same
    `ROOT` on the replay) comes first on PATH. HOME is `{root}/home` (with no ~/.bashrc; a scenario may put user skills there); the locale is
    C.UTF-8; TMUX and CDPATH are unset."""
    (root / "bin").mkdir()
    python = root / "bin" / "python"
    python.write_bytes(b"")
    python.chmod(0o755)
    (root / "home").mkdir(exist_ok=True)
    saved = dict(os.environ)
    os.environ.update(PATH=f"{root}/bin:{os.environ['PATH']}", HOME=str(root / "home"), LANG="C.UTF-8", LC_ALL="C.UTF-8")
    for name in ("TMUX", "CDPATH"):
        os.environ.pop(name, None)

    def undo():
        os.environ.clear()
        os.environ.update(saved)

    return undo


def without_terminal_executor():
    """The registered `terminal` resolver made to give a tool with no
    executor (the state of an agent whose terminal cannot run); returns the
    undo."""
    from openhands.sdk.tool import registry

    original = registry._REG["terminal"]

    def resolver(params, conv_state):
        return [tool.model_copy(update={"executor": None}) for tool in original(params, conv_state)]

    registry._REG["terminal"] = resolver
    return lambda: registry._REG.__setitem__("terminal", original)


# The project tools call the server they run in (OH_INTERNAL_SERVER_URL,
# by default http://127.0.0.1:8000) with httpx; here that server is the
# scenario's TestClient, so their client is it. Its answers are rebuilt as
# httpx responses: the TestClient's are another package's (httpx2), whose
# errors the tools would not catch.
APP_CLIENT = []


class _AppClient:
    def __init__(self, base_url=None, headers=None, timeout=None, transport=None):
        # The mention tools give their credential here, not per request.
        self.headers = dict(headers or {})

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        return False

    def request(self, method, url, **kwargs):
        if self.headers:
            kwargs["headers"] = {**self.headers, **(kwargs.get("headers") or {})}
        answer = APP_CLIENT[0].request(method, url, **kwargs)
        return httpx.Response(
            answer.status_code,
            headers=list(answer.headers.multi_items()),
            content=answer.content,
            request=httpx.Request(method, url),
        )

    def post(self, url, **kwargs):
        return self.request("POST", url, **kwargs)

    def get(self, url, **kwargs):
        return self.request("GET", url, **kwargs)


project_impl.httpx = types.SimpleNamespace(**{n: getattr(httpx, n) for n in dir(httpx) if not n.startswith("_")})
project_impl.httpx.Client = _AppClient
# start_child_conversation posts to the same server.
child_impl.httpx = types.SimpleNamespace(**{n: getattr(httpx, n) for n in dir(httpx) if not n.startswith("_")})
child_impl.httpx.Client = _AppClient
# find_conversations and read_conversation read it too.
mentions_impl.httpx = types.SimpleNamespace(**{n: getattr(httpx, n) for n in dir(httpx) if not n.startswith("_")})
mentions_impl.httpx.Client = _AppClient


def _run_steps(scenario, root, fake, norm, steps, sockets, headers, config):
    # A list so that a "restart" step can swap in a fresh server process
    # state (a new app over the same files: conversations wake cold).
    clients = [TestClient(create_app(make_config(root, config)), raise_server_exceptions=False)]
    clients[0].__enter__()
    APP_CLIENT[:] = [clients[0]]
    try:
        _steps(scenario, root, fake, norm, steps, sockets, headers, config, clients)
    finally:
        clients[0].__exit__(None, None, None)
    return _scenario_out(scenario, fake, steps, norm)


def _steps(scenario, root, fake, norm, steps, sockets, headers, config, clients):
    if True:
        client = clients[0]
        before = files(root)
        background = []
        for step in scenario["steps"]:
            out = dict(step)
            kind = step["op"]
            if kind == "restart":
                for ws in sockets.values():
                    try:
                        ws.__exit__(None, None, None)
                    except Exception:
                        pass
                sockets.clear()
                clients[0].__exit__(None, None, None)
                clients[0] = TestClient(create_app(make_config(root, config)), raise_server_exceptions=False)
                clients[0].__enter__()
                APP_CLIENT[:] = [clients[0]]
                client = clients[0]
            elif kind == "http":
                path = resolve(step["path"], root, fake.url)
                kwargs = {"headers": {k: resolve(v, root, fake.url) for k, v in step_headers(step, headers).items()}}
                if "body" in step:
                    kwargs["content"] = resolve(json.dumps(step["body"], ensure_ascii=False), root, fake.url).encode()
                    kwargs["headers"]["Content-Type"] = "application/json"
                if "multipart" in step:
                    # A form: text fields, then files (name, text) as httpx sends them.
                    form = step["multipart"]
                    kwargs["data"] = form.get("fields", {})
                    kwargs["files"] = {k: (fn, text.encode()) for k, (fn, text) in form.get("files", {}).items()}
                def send(step=step, out=out, path=path, kwargs=kwargs, client=client):
                    started = time.monotonic()
                    response = client.request(step.get("method", "GET"), path, **kwargs)
                    if step.get("quick") and time.monotonic() - started > QUICK:
                        raise SystemExit(f"{scenario['name']}: {step['name']} took over {QUICK} s")
                    out["status"] = response.status_code
                    out["content_type"] = response.headers.get("content-type")
                    out["response"] = body_json(response.text, norm)
                    if "resp_headers" in step:
                        out["response_headers"] = {h: response.headers.get(h) for h in step["resp_headers"]}

                if step.get("background"):
                    # Sent while the later steps run; its answer is
                    # waited for at the end of the scenario.
                    def guarded(send=send, out=out):
                        try:
                            send()
                        except BaseException as error:  # reported at join
                            out["_error"] = error

                    thread = threading.Thread(target=guarded, daemon=True)
                    thread.start()
                    background.append((step, thread))
                else:
                    send()
                    if step.get("quick") and background and not all(t.is_alive() for _, t in background):
                        # A quick step after a background one claims to
                        # overlap it: the background answer must still wait.
                        raise SystemExit(f"{scenario['name']}: {step['name']} ran after the background step answered")
            elif kind == "tag_history":
                # Every `tags` state update, in order: one chain writes them,
                # though they interleave with a run's events.
                base = A + "/" + resolve("{" + step["conv"] + "}", root, fake.url) + "/events"
                items = client.get(base + "/search?limit=100&kind=ConversationStateUpdateEvent", headers=headers).json()["items"]
                out["tags"] = [item.get("value") for item in items if item.get("key") == "tags"]
            elif kind == "http_next_page":
                # The page after `path`'s: its next_page_id (a timestamp,
                # normalized in a recorded answer) read from a fresh GET.
                path = resolve(step["path"], root, fake.url)
                first = client.get(path, headers=step_headers(step, headers)).json()
                response = client.get(path + "&page_id=" + urllib.parse.quote(first["next_page_id"]), headers=step_headers(step, headers))
                out["status"] = response.status_code
                out["content_type"] = response.headers.get("content-type")
                out["response"] = body_json(response.text, norm)
            elif kind == "wait":
                wait_run(client, resolve("{" + step["conv"] + "}", root, fake.url))
            elif kind == "wait_goal":
                wait_goal(client, resolve("{" + step["conv"] + "}", root, fake.url))
            elif kind == "event_gets":
                # GET /events/{id} for each event of a kind, by the ids the
                # search gives (random, so not in the step).
                base = A + "/" + resolve("{" + step["conv"] + "}", root, fake.url) + "/events"
                items = client.get(base + "/search?limit=100", headers=headers).json()["items"]
                out["responses"] = []
                for item in items:
                    if item.get("kind") == step["kind"]:
                        response = client.get(base + "/" + item["id"], headers=headers)
                        out["responses"].append(
                            {"status": response.status_code, "response": body_json(response.text, norm)}
                        )
            elif kind == "wait_title":
                wait_title(client, resolve("{" + step["conv"] + "}", root, fake.url))
            elif kind == "release":
                fake.gate.set()
                time.sleep(step.get("sleep", 0.5))
            elif kind == "sleep":
                time.sleep(step["seconds"])
            elif kind == "hold_lease":
                # Another server's live lease on a conversation (not loaded
                # here), or none.
                lease = root / "conversations" / IDS[step["conv"]].replace("-", "") / "owner_lease.json"
                if step.get("held", True):
                    lease.write_text(json.dumps(FOREIGN_LEASE))
                else:
                    lease.unlink(missing_ok=True)
            elif kind == "llm_requests":
                # Until the fake model has received this many requests.
                deadline = time.monotonic() + 10
                while len(fake.requests) < step["count"]:
                    if time.monotonic() > deadline:
                        raise SystemExit(f"{scenario['name']}: {step['name']}: never received")
                    time.sleep(0.02)
            elif kind == "ws_open":
                ws = client.websocket_connect(resolve(step["path"], root, fake.url))
                ws.__enter__()
                if "token" in step:
                    ws.send_text(json.dumps({"type": "auth", "token": auth_token(step["token"])}))
                else:
                    ws.send_text(json.dumps({"type": "auth", "session_api_key": SESSION_KEY}))
                sockets[step["socket"]] = ws
            elif kind == "auth_log":
                # The write log's lines, the time normalized.
                log = root / "persist" / "auth_log.jsonl"
                lines = log.read_text().splitlines() if log.exists() else []
                out["lines"] = [json.loads(norm(re.sub(r'^\{"time":"[^"]+"', '{"time":"{time}"', line))) for line in lines]
            elif kind == "ws_send":
                sockets[step["socket"]].send_text(resolve(step["text"], root, fake.url))
            elif kind == "ws_recv":
                out["frames"] = frames(sockets[step["socket"]], norm)
            elif kind == "ws_close":
                ws = sockets.pop(step["socket"])
                try:
                    ws.__exit__(None, None, None)
                except Exception:
                    pass
            # A step that starts a run races with it: its files are
            # recorded with the next step that waits.
            # A scenario whose background tag writes race with its runs
            # (the inbox) records no files: their order is not fixed.
            if not step.get("async") and not scenario.get("no_files"):
                after = files(root)
                out["changes"] = changes(before, after, norm)
                before = after
            steps.append(out)
        for step, thread in background:
            thread.join(60)
            if thread.is_alive():
                raise SystemExit(f"{scenario['name']}: {step['name']} never answered")
        for out in steps:
            if "_error" in out:
                raise SystemExit(f"{scenario['name']}: {out['name']} failed: {out.pop('_error')!r}")
        for ws in sockets.values():
            try:
                ws.__exit__(None, None, None)
            except Exception:
                pass


def _scenario_out(scenario, fake, steps, norm):
    requests = [
        {**r, "path": r["path"], "headers": {k: norm(v) for k, v in r["headers"].items()}, "body": norm(r["body"])}
        for r in fake.requests
    ]
    out = {
        "name": scenario["name"],
        "config": scenario.get("config", {}),
        "llm": scenario["llm"],
        "steps": steps,
        "llm_requests": requests,
    }
    if "title_llm" in scenario:
        out["title_llm"] = scenario["title_llm"]
        out["title_requests"] = [
            {**r, "headers": {k: norm(v) for k, v in r["headers"].items()}, "body": norm(r["body"])}
            for r in fake.title_requests
        ]
    if "worker_llm" in scenario:
        out["worker_llm"] = scenario["worker_llm"]
        out["worker_requests"] = [
            {**r, "headers": {k: norm(v) for k, v in r["headers"].items()}, "body": norm(r["body"])}
            for r in fake.worker_requests
        ]
    if "files" in scenario:
        out["files"] = scenario["files"]
    if "git" in scenario:
        out["git"] = scenario["git"]
    if "gate_mint" in scenario:
        out["gate_mint"] = scenario["gate_mint"]
    if scenario.get("no_files"):
        out["no_files"] = True
    return out


## Scenarios

A = "/api/conversations"


# A `quick` step is answered within this many seconds (on the replay too):
# it must not wait for a running step.
QUICK = 1.0


def http(name, path, method="GET", body=None, async_=False, quick=False):
    out = {"op": "http", "name": name, "method": method, "path": path}
    if async_:
        out["async"] = True
    if quick:
        out["quick"] = True
    if body is not None:
        out["body"] = body
    return out


def wait(conv):
    return {"op": "wait", "name": f"wait for {conv}", "conv": conv}


def llm(**extra):
    return {"model": MODEL, "base_url": "{llm}/v1", "api_key": API_KEY, **extra}


def create(name, conv, message=None, llm_extra=None, tools=None, **extra):
    body = {
        "conversation_id": "{dashed:" + conv + "}",
        "workspace": {"working_dir": "{root}/ws/" + conv},
        "agent_settings": {"llm": llm(**(llm_extra or {}))},
        "autotitle": False,
    }
    if tools is not None:
        body["agent_settings"]["tools"] = [{"name": t} for t in tools]
    if message is not None:
        body["initial_message"] = {"role": "user", "content": [{"type": "text", "text": message}]}
    body.update(extra)
    return http(name, A, "POST", body, async_=message is not None)


def message(text, run=True):
    return {"role": "user", "content": [{"type": "text", "text": text}], "run": run}


# Two attempts, a second apart (the first attempt's stats update lands before
# the second's).
RETRY = {"num_retries": 2, "retry_min_wait": 1, "retry_max_wait": 1, "retry_multiplier": 0}


# A retry wait long enough to land a pause or an interrupt in (the first,
# empty answer is held until a `release` step; the step after comes 0.5 s
# after it).
WAIT = {"num_retries": 2, "retry_min_wait": 3, "retry_max_wait": 3, "retry_multiplier": 0, "temperature": 0}

THINKING = [
    {"type": "thinking", "thinking": "Weighing the request.", "signature": "sig-abc", "index": 0},
    {"type": "redacted_thinking", "data": "cmVkYWN0ZWQ="},
    {"type": "thinking", "thinking": "An unsigned thought."},
]


def call(id, name, args):
    """A tool call; `args` a dict (sent as JSON) or the raw argument text."""
    text = args if isinstance(args, str) else json.dumps(args, ensure_ascii=False)
    return {"id": id, "type": "function", "function": {"name": name, "arguments": text}}


def tool_reply(calls, n, content=None, prompt=1000, completion_tokens=20, reasoning=None):
    reply = completion(content, n, prompt, completion_tokens, finish="tool_calls", reasoning=reasoning)
    reply["json"]["choices"][0]["message"]["tool_calls"] = calls
    return reply


def editor(id, command, path, **args):
    return call(id, "file_editor", {"command": command, "path": path, **args})


E = "{root}/ws/editor"
APP = "def main():\n    print('hello')\n    return 0\n\n\nif __name__ == '__main__':\n    main()\n"
X = "{root}/ws/editerr"
MANY = {X + f"/many/file_{i:03d}_with_a_rather_long_name_for_listing.txt": {"text": ""} for i in range(300)}


TOOL_SCENARIOS = [
    {
        "name": "the finish tool ends the run, then another turn",
        "llm": [
            tool_reply(
                [call("call_fin_1", "finish", {"message": "All done ✓.", "summary": "finish the task", "security_risk": "LOW"})],
                1,
                "Wrapping up.",
            ),
            completion("Still here.", 2, 1500, 10),
        ],
        "steps": [
            create("create with an initial message", "finish", "Finish up."),
            wait("finish"),
            http("get it", A + "/{finish}"),
            http("final response", A + "/{finish}/agent_final_response"),
            http("second message", A + "/{finish}/events", "POST", message("Anything else?"), True),
            wait("finish"),
        ],
    },
    {
        "name": "the think tool, then text",
        "llm": [
            tool_reply([call("call_think_1", "think", {"thought": "Plan: look first.\nThen act."})], 1),
            completion("Thought it through.", 2, 1200, 10),
        ],
        "steps": [
            create("create with think", "think", "Think, then answer.", tools=["file_editor", "think"]),
            wait("think"),
        ],
    },
    {
        # One reply of calls, run in order (one at a time, as the default
        # tool_concurrency_limit of 1 runs them): each step after the first
        # can see its stats update land late in Python, so fewer steps make a
        # recording whose order is the usual one likelier.
        "name": "the task tracker: view, plan, view, a refused plan, persisted, then finish",
        "llm": [
            tool_reply(
                [
                    call("call_tt_1", "task_tracker", {}),
                    call(
                        "call_tt_2",
                        "task_tracker",
                        {
                            "command": "plan",
                            "task_list": [
                                {"title": "Write ünïcode docs", "notes": "Two\nlines", "status": "in-progress"},
                                {"title": "Ship", "status": "completed"},
                                {"title": "Celebrate"},
                            ],
                            "summary": "plan three tasks",
                        },
                    ),
                    call("call_tt_3", "task_tracker", {"command": "view"}),
                    call("call_tt_4", "task_tracker", {"command": "plan", "task_list": [{"status": "bogus"}]}),
                    call("call_tt_5", "finish", {"message": "Planned."}),
                ],
                1,
            ),
        ],
        "steps": [
            create("create with an initial message", "tracker", "Plan the work."),
            wait("tracker"),
        ],
    },
    {
        "name": "the file editor: view, create, str_replace, insert, undo, paths",
        "files": {
            E + "/src/app.py": {"text": APP},
            E + "/src/util/helpers.py": {"text": "x = 1\n"},
            E + "/src/util/deep/far.txt": {"text": "far\n"},
            E + "/src/.cache/x": {"text": "x"},
            E + "/.env": {"text": "SECRET=1\n"},
            E + "/README.md": {"text": "# Demo\n"},
        },
        "llm": [
            tool_reply(
                [
                    editor("call_ed_1", "view", E),
                    editor("call_ed_2", "view", E + "/src/app.py"),
                    editor("call_ed_3", "view", E + "/src/app.py", view_range=[2, 3]),
                    editor("call_ed_4", "view", E + "/src/app.py", view_range=[2, -1]),
                    editor("call_ed_5", "view", E + "/src/app.py", view_range=[5, 100]),
                    editor("call_ed_6", "create", E + "/new.txt", file_text="hello\nwörld\n"),
                    editor(
                        "call_ed_7",
                        "str_replace",
                        E + "/src/app.py",
                        old_str="    print('hello')",
                        new_str="    print('hello, world')\n    print('again')",
                        summary="greet the world",
                    ),
                    editor("call_ed_8", "insert", E + "/src/app.py", insert_line=0, new_str="#!/usr/bin/env python3"),
                    editor("call_ed_9", "undo_edit", E + "/src/app.py"),
                    editor("call_ed_10", "view", "README.md"),
                    editor("call_ed_11", "view", "nope.md"),
                    editor("call_ed_12", "view", E + "/src/"),
                    editor("call_ed_13", "view", E + "//src/./app.py", view_range=[1, 1]),
                ],
                1,
                "Looking around.",
            ),
            completion("Edited.", 2, 1500, 10),
        ],
        "steps": [
            create("create with an initial message", "editor", "Edit the app."),
            wait("editor"),
        ],
    },
    {
        "name": "the file editor's errors, encodings, line endings and limits",
        "files": {
            X + "/a.txt": {"text": "one\ntwo\ntwo\nthree"},
            X + "/crlf.txt": {"text": "alpha\r\nbeta\r\n"},
            X + "/latin.txt": {"base64": base64.b64encode("café crème\n".encode("cp1252")).decode()},
            X + "/bin.dat": {"base64": base64.b64encode(bytes(range(256)) * 4).decode()},
            X + "/big.txt": {"repeat": "0123456789abcdef\n", "times": 700000},
            X + "/long.txt": {"repeat": "a line of text\n", "times": 2000},
            X + "/ro.txt": {"text": "read only\n", "mode": "0o444"},
            **MANY,
        },
        "llm": [
            tool_reply(
                [
                    editor("call_er_1", "create", X + "/a.txt", file_text="again"),
                    editor("call_er_2", "view", X + "/missing.txt"),
                    editor("call_er_3", "str_replace", X + "/a.txt", old_str="four", new_str="4"),
                    editor("call_er_4", "str_replace", X + "/a.txt", old_str="two", new_str="2"),
                    editor("call_er_5", "str_replace", X + "/a.txt", old_str="one", new_str="one"),
                    editor("call_er_6", "str_replace", X + "/a.txt", new_str="x"),
                    editor("call_er_7", "insert", X + "/a.txt", insert_line=9, new_str="x"),
                    editor("call_er_8", "insert", X + "/a.txt", insert_line=1),
                    editor("call_er_9", "undo_edit", X + "/a.txt"),
                    editor("call_er_10", "view", X + "/many", view_range=[1, 2]),
                    editor("call_er_11", "view", X + "/a.txt", view_range=[0, 2]),
                    editor("call_er_12", "view", X + "/a.txt", view_range=[3, 2]),
                    editor("call_er_13", "view", X + "/a.txt", view_range=[1, 2, 3]),
                    editor("call_er_14", "create", X + "/b.txt"),
                    editor("call_er_15", "str_replace", X + "/many", old_str="a", new_str="b"),
                    editor("call_er_16", "view", X + "/bin.dat"),
                    editor("call_er_17", "view", X + "/big.txt"),
                    editor("call_er_18", "view", X + "/long.txt"),
                    editor("call_er_19", "view", X + "/many"),
                    editor("call_er_20", "view", X + "/latin.txt"),
                ],
                1,
            ),
            tool_reply(
                [
                    editor("call_er_21", "str_replace", X + "/crlf.txt", old_str="beta", new_str="gamma\ndelta"),
                    editor("call_er_22", "insert", X + "/a.txt", insert_line=4, new_str="four"),
                    editor("call_er_23", "str_replace", X + "/latin.txt", old_str="crème", new_str="crème brûlée →"),
                    editor("call_er_24", "str_replace", X + "/a.txt", old_str="  four  ", new_str="FOUR"),
                    editor("call_er_25", "view", X + "/a.txt"),
                    editor("call_er_26", "str_replace", X + "/ro.txt", old_str="read", new_str="write"),
                    editor("call_er_27", "view", X + "/ro.txt"),
                ],
                2,
            ),
            completion("Checked.", 3, 1500, 10),
        ],
        "steps": [
            create("create with an initial message", "editerr", "Try the edge cases."),
            wait("editerr"),
        ],
    },
    {
        "name": "malformed calls: bad JSON, unknown tool, aliases, inference, validation",
        "files": {"{root}/ws/badcall/hello.txt": {"text": "hi\n"}},
        "llm": [
            tool_reply(
                [
                    call("call_bad_1", "file_editor", "{not json"),
                    call("call_bad_2", "frobnicate", {"x": 1}),
                    call("call_bad_3", "str_replace_editor", {"command": "view", "path": "{root}/ws/badcall"}),
                    call("call_bad_4", "file_editor", {}),
                    call("call_bad_5", "file_editor", {"path": "{root}/ws/badcall/hello.txt"}),
                    call("call_bad_6", "finish", {}),
                    call("call_bad_7", "file_editor", {"command": "delete", "path": "/x", "insert_line": -1}),
                    call("call_bad_8", "task_tracker", "[1, 2]"),
                    call(
                        "call_bad_9",
                        "file_editor",
                        '{"command": "create", "path": "{root}/ws/badcall/ctl.txt", "file_text": "a\tb\n"}',
                    ),
                    call(
                        "call_bad_10",
                        "file_editor",
                        {"command": "view", "path": "{root}/ws/badcall/hello.txt", "security_risk": "HIGH", "summary": "  "},
                    ),
                    call("call_bad_11", "task_tracker", {"command": "plan", "task_list": '[{"title": "From a string"}]'}),
                ],
                1,
            ),
            completion("Recovered.", 2, 1500, 10),
        ],
        "steps": [
            create("create with an initial message", "badcall", "Call things badly."),
            wait("badcall"),
        ],
    },
    {
        "name": "two calls in one reply, then finish with a call after it",
        "files": {"{root}/ws/parallel/a.txt": {"text": "a\n"}},
        "llm": [
            tool_reply(
                [
                    call("call_par_1", "task_tracker", {"command": "plan", "task_list": [{"title": "Look around"}]}),
                    editor("call_par_2", "view", "{root}/ws/parallel"),
                ],
                1,
                "Two things at once.",
                reasoning="Doing both.",
            ),
            tool_reply(
                [
                    call("call_par_3", "finish", {"message": "Done."}),
                    editor("call_par_4", "create", "{root}/ws/parallel/never.txt", file_text="no"),
                ],
                2,
            ),
            completion("Back again.", 3, 1500, 10),
        ],
        "steps": [
            create("create with an initial message", "parallel", "Do two things."),
            wait("parallel"),
            http("final response", A + "/{parallel}/agent_final_response"),
            http("second message", A + "/{parallel}/events", "POST", message("Once more."), True),
            wait("parallel"),
        ],
    },
    {
        "name": "a tool with no executor (the terminal) is an agent error",
        "config": {"terminal_without_executor": True},
        "llm": [
            tool_reply([call("call_term_1", "terminal", {"command": "ls -la", "summary": "list files"})], 1),
            completion("No terminal here.", 2, 1500, 10),
        ],
        "steps": [
            create("create with an initial message", "noterm", "List the files."),
            wait("noterm"),
        ],
    },
]


def terminal(id, command, **args):
    return call(id, "terminal", {"command": command, **args})


T = "{root}/ws/terminal"

# The terminal as Python's default local setup runs it: tmux is installed, so
# a pane pool on a per-server TMUX_TMPDIR, one persistent bash per pane. The
# calls of a reply run one at a time, in one pane. Every output here is
# settled when Python reads it; a heredoc is left out: where the typed-ahead
# echo of its completion boundary lands among the output (a blank line once
# the echo is stripped) depends on timing, in Python's own runs too.
TERMINAL_SCENARIOS = [
    {
        "name": "the terminal: output, cwd and env kept, exit codes, refusals, long output, reset",
        "files": {T + "/sub/inside.txt": {"text": "inside\n"}},
        "llm": [
            tool_reply(
                [
                    terminal("call_term_a1", "echo hello && pwd", summary="say hello"),
                    terminal("call_term_a2", "cd sub && export GREETING='hi there'"),
                    terminal("call_term_a3", "pwd; ls; echo \"$GREETING\""),
                    terminal("call_term_a4", "(echo 'missing-file: not here' >&2; exit 2)"),
                    terminal("call_term_a5", "printf '\\033[31mred\\033[0m plain \\303\\251\\342\\234\\223\\n'"),
                    terminal("call_term_a6", "echo one\necho two"),
                    terminal("call_term_a7", '["ls", "-la"]'),
                    terminal("call_term_a8", ""),
                    terminal("call_term_a9", "C-c", is_input=True),
                    terminal("call_term_a10", "echo x; echo y\\;echo z", security_risk="LOW"),
                ],
                1,
                "Exploring the shell.",
            ),
            tool_reply(
                [
                    # From /: the text saved for the model ends with the
                    # working directory (and the Python interpreter, which
                    # `pinned_env` puts under the root, as long on the replay).
                    terminal("call_term_b1", "cd / && seq 100001 106000"),
                    terminal("call_term_b2", "seq 1 15000"),
                ],
                2,
            ),
            tool_reply(
                [
                    terminal("call_term_c1", "pwd && echo \"[$GREETING]\"", reset=True),
                    terminal("call_term_c2", "", reset=True),
                    terminal("call_term_c3", "ls", reset=True, is_input=True),
                    terminal("call_term_c4", "pwd"),
                ],
                3,
            ),
            completion("The shell works.", 4, 1500, 10),
        ],
        "steps": [
            create("create with an initial message", "terminal", "Try the shell."),
            wait("terminal"),
        ],
    },
    {
        "name": "the terminal: soft and hard timeouts, input to a running command, Ctrl+C",
        "llm": [
            tool_reply([terminal("call_wait_1", "read -p 'Name? ' name && echo \"Hello, $name\"")], 1),
            tool_reply(
                [
                    terminal("call_wait_2", "Ada", is_input=True),
                    terminal("call_wait_3", "echo started && sleep 3 && echo slept", timeout=1),
                    terminal("call_wait_4", "echo too soon"),
                    terminal("call_wait_5", "sleep 2 && echo again", timeout=1),
                    terminal("call_wait_6", ""),
                    terminal("call_wait_7", "sleep 60", timeout=1.5),
                    terminal("call_wait_8", "C-c", is_input=True),
                    terminal("call_wait_9", "echo still here"),
                ],
                2,
            ),
            completion("Waited.", 3, 1500, 10),
        ],
        "steps": [
            create("create with an initial message", "termwait", "Wait for things."),
            wait("termwait"),
        ],
    },
    {
        "name": "the terminal: a secret exported for the command and masked in its output",
        "llm": [
            tool_reply(
                [
                    terminal("call_sec_1", "echo \"token=$API_TOKEN\" && echo ${#API_TOKEN}"),
                    terminal("call_sec_2", "echo tok-12345-secret; echo $API_TOKEN | rev"),
                ],
                1,
            ),
            completion("Kept it secret.", 2, 1500, 10),
        ],
        "steps": [
            create(
                "create with a secret",
                "termsecret",
                "Use the token.",
                secrets={"API_TOKEN": {"kind": "StaticSecret", "value": "tok-12345-secret"}},
            ),
            wait("termsecret"),
        ],
    },
    {
        # The step holds the state lock while the command runs; the history
        # is read without it, so the count is the one before the command's
        # result. A pause lands when the step ends.
        "name": "the terminal: a function defined over two lines, the history read during a command",
        "llm": [
            tool_reply(
                [
                    terminal("call_fn_1", "say_hello()\n{ echo hello; }"),
                    terminal("call_fn_2", "say_hello"),
                ],
                1,
            ),
            tool_reply([terminal("call_fn_3", "sleep 6 && echo slept")], 2),
            completion("Defined, slept and paused.", 3, 1500, 10),
        ],
        "steps": [
            create("create with an initial message", "termfn", "Define a function."),
            {"op": "sleep", "name": "the command is running", "seconds": 3.0, "async": True},
            http("the first event, during the command", A + "/{termfn}/events/search?limit=1", async_=True),
            http("the count, during the command", A + "/{termfn}/events/count", async_=True),
            http(
                "the actions, during the command",
                A + "/{termfn}/events/search?kind=ActionEvent&sort_order=TIMESTAMP_DESC&limit=1",
                async_=True,
            ),
            # A pause during the command is answered at once and waits for
            # the step to end: the PauseEvent after the command's result,
            # no further model call.
            http("pause during the command", A + "/{termfn}/pause", "POST", async_=True),
            http("still running", A + "/{termfn}", async_=True),
            wait("termfn"),
            http("paused after the command", A + "/{termfn}"),
            http("resume", A + "/{termfn}/events", "POST", message("Go on."), True),
            wait("termfn"),
        ],
    },
]


SCENARIOS = [
    {
        "name": "initial message, a text reply, then a second turn",
        "llm": [completion("Hello from the fake model.", 1), completion("Second answer, still text.", 2, 1500, 30)],
        "steps": [
            create("create with an initial message", "first", "Say hello."),
            wait("first"),
            http("get it", A + "/{first}"),
            http("final response", A + "/{first}/agent_final_response"),
            http("second message", A + "/{first}/events", "POST", message("And again, with ünïcode ✓."), True),
            wait("first"),
            http("final response again", A + "/{first}/agent_final_response"),
            http("run when finished", A + "/{first}/run", "POST", async_=True),
            wait("first"),
        ],
    },
    {
        "name": "an empty reply is no response",
        "llm": [completion("", 1, 900, 0)],
        "steps": [
            create("create with an initial message", "empty", "Say nothing.", llm_extra={"num_retries": 0}),
            wait("empty"),
            http("get it", A + "/{empty}"),
        ],
    },
    {
        "name": "num_retries 1 is one attempt",
        "llm": [completion("", 1, 900, 0), completion("Never asked for.", 2, 700, 10)],
        "steps": [
            create("create with an initial message", "once", "Say nothing.", llm_extra={"num_retries": 1, "temperature": 0}),
            wait("once"),
        ],
    },
    {
        "name": "an empty reply retried at temperature 1, both metered",
        "retried": True,
        "llm": [completion("", 1, 900, 0), completion("Recovered on the retry.", 2, 700, 10)],
        "steps": [
            create("create with an initial message", "retried", "Say something.", llm_extra={**RETRY, "temperature": 0}),
            wait("retried"),
            http("final response", A + "/{retried}/agent_final_response"),
        ],
    },
    {
        "name": "an empty reply, then a rejected key: the empty one is metered",
        "llm": [
            completion("", 1, 900, 0),
            {"status": 401, "json": {"error": {"message": "Incorrect API key provided", "type": "invalid_request_error", "code": "invalid_api_key"}}},
        ],
        "steps": [
            create("create with an initial message", "denied", "Say something.", llm_extra=RETRY),
            wait("denied"),
        ],
    },
    {
        "name": "a reply with no choices is no response, retried",
        "retried": True,
        "llm": [completion("", 1, 900, 0, choices=False), completion("Recovered after no choices.", 2, 700, 10)],
        "steps": [
            create("create with an initial message", "nochoices", "Say something.", llm_extra=RETRY),
            wait("nochoices"),
            http("final response", A + "/{nochoices}/agent_final_response"),
        ],
    },
    {
        "name": "a reply with no choices, not retried",
        "llm": [completion("", 1, 900, 0, choices=False)],
        "steps": [
            create("create with an initial message", "nochoice", "Say something.", llm_extra={"num_retries": 1}),
            wait("nochoice"),
        ],
    },
    {
        "name": "an empty reply cut off by the token cap, then text",
        "llm": [completion("", 1, 900, 50, finish="length"), completion("Text after the cap.", 2, 1100, 10)],
        "steps": [
            create("create with an initial message", "capped", "Say something.", llm_extra=RETRY),
            wait("capped"),
            http("final response", A + "/{capped}/agent_final_response"),
        ],
    },
    {
        "name": "a reasoning-only reply, then text",
        "llm": [completion(None, 1, 900, 40, reasoning="Thinking it over."), completion("Text after thinking.", 2, 1100, 10)],
        "steps": [
            create("create with an initial message", "reasoning", "Think first.", llm_extra=RETRY),
            wait("reasoning"),
            http("final response", A + "/{reasoning}/agent_final_response"),
        ],
    },
    {
        "name": "a streamed reasoning-only reply, then streamed text",
        "llm": [
            streamed([], 1, 900, 40, reasoning=["Thinking ", "it over."], reasoning_tokens=30),
            streamed(["Streamed ", "after thinking."], 2, 1100, 10),
        ],
        "steps": [
            create("create streaming", "streamreason", "Think first.", llm_extra={**RETRY, "stream": True}),
            wait("streamreason"),
            http("final response", A + "/{streamreason}/agent_final_response"),
        ],
    },
    {
        "name": "interrupt during the retry wait",
        "paused_in_wait": True,
        "llm": [{**completion("", 1, 900, 0), "gate": True}, completion("Never asked for.", 2, 700, 10)],
        "steps": [
            create("create with an initial message", "retrywait", "Say something.", llm_extra=WAIT),
            {"op": "sleep", "name": "the call is in flight", "seconds": 1.0, "async": True},
            {"op": "release", "name": "the empty answer comes; the retry wait starts", "async": True},
            http("interrupt", A + "/{retrywait}/interrupt", "POST", async_=True),
            wait("retrywait"),
            http("get interrupted", A + "/{retrywait}"),
            {"op": "sleep", "name": "past the retry wait: no second attempt", "seconds": 3.5},
        ],
    },
    {
        "name": "pause during the retry wait",
        "retried": True,
        "paused_in_wait": True,
        "llm": [{**completion("", 1, 900, 0), "gate": True}, completion("Answered after the pause.", 2, 700, 10)],
        "steps": [
            create("create with an initial message", "pausewait", "Say something.", llm_extra=WAIT),
            {"op": "sleep", "name": "the call is in flight", "seconds": 1.0, "async": True},
            {"op": "release", "name": "the empty answer comes; the retry wait starts", "async": True},
            http("pause", A + "/{pausewait}/pause", "POST", async_=True),
            # Python's run task looks over once the status is paused, so the
            # step is awaited by time: the retry goes on after the wait.
            {"op": "sleep", "name": "past the retry wait: the step finishes", "seconds": 4.0},
            wait("pausewait"),
            http("get it", A + "/{pausewait}"),
            http("final response", A + "/{pausewait}/agent_final_response"),
        ],
    },
    {
        "name": "a reply of thinking blocks only, then text",
        "llm": [
            completion(None, 1, 900, 40, thinking_blocks=THINKING),
            completion("Text after the thinking blocks.", 2, 1100, 10),
        ],
        "steps": [
            create("create with an initial message", "thinking", "Think first.", llm_extra={"num_retries": 1}),
            wait("thinking"),
            http("final response", A + "/{thinking}/agent_final_response"),
        ],
    },
    {
        "name": "streamed thinking blocks are dropped: no response",
        "llm": [streamed([], 1, 900, 40, thinking_blocks=THINKING[:1])],
        "steps": [
            create("create streaming", "streamthink", "Think first.", llm_extra={"num_retries": 1, "stream": True}),
            wait("streamthink"),
        ],
    },
    {
        "name": "a streamed reply cut off by the token cap, no content delta, then text",
        "llm": [
            streamed([], 1, 900, 50, finish="length", role_content=False),
            streamed(["Streamed ", "after the cap."], 2, 1100, 10),
        ],
        "steps": [
            create("create streaming", "streamcap", "Say something.", llm_extra={"num_retries": 1, "stream": True}),
            wait("streamcap"),
            http("final response", A + "/{streamcap}/agent_final_response"),
        ],
    },
    {
        "name": "a message without running, then run, with a socket listening",
        "config": {"enable_browser": True},
        "llm": [completion("Ran after /run.", 1, 800, 12)],
        "steps": [
            create("create", "second", llm_extra={"temperature": 0.3, "top_p": 0.9, "seed": 42}),
            {"op": "ws_open", "name": "events socket", "socket": "events", "path": "/sockets/events/{second}"},
            {"op": "ws_open", "name": "session socket", "socket": "session", "path": "/sockets/session/{second}?after_seq=-1"},
            {"op": "ws_recv", "name": "events snapshot", "socket": "events"},
            {"op": "ws_recv", "name": "session snapshot", "socket": "session"},
            http("send, no run", A + "/{second}/events", "POST", message("Queued, not run.", run=False)),
            {"op": "ws_recv", "name": "events after send", "socket": "events"},
            http("run", A + "/{second}/run", "POST", async_=True),
            wait("second"),
            {"op": "ws_recv", "name": "events during the run", "socket": "events"},
            {"op": "ws_recv", "name": "session during the run", "socket": "session"},
            {"op": "ws_close", "name": "close events", "socket": "events"},
            {"op": "ws_close", "name": "close session", "socket": "session"},
        ],
    },
    {
        # LiteLLM's stream_chunk_builder keeps the last nonempty id and name
        # of each index and makes missing arguments "{}": the think call's
        # name comes only in a later delta, the task tracker's call carries
        # no argument text at all (its default is the list view).
        "name": "streamed tool calls: a late name, and no arguments",
        "llm": [
            streamed_tool_calls(
                [
                    [{"index": 0, "id": "call_st_1", "type": "function", "function": {"name": "", "arguments": ""}}],
                    [{"index": 0, "function": {"name": "think", "arguments": '{"thought": '}}],
                    [{"index": 0, "function": {"arguments": '"Name came late."}'}}],
                    [{"index": 1, "id": "call_st_2", "type": "function", "function": {"name": "task_tracker"}}],
                ],
                1,
            ),
            streamed(["Both ran."], 2, 1200, 4),
        ],
        "steps": [
            create(
                "create streaming with think and the task tracker",
                "streamtools",
                "Think, then look at the tasks.",
                tools=["think", "task_tracker"],
                llm_extra={"stream": True},
            ),
            wait("streamtools"),
        ],
    },
    {
        "name": "a streamed reply",
        "llm": [streamed(["Streamed ", "hello", "."], 1, 900, 3)],
        "steps": [
            create(
                "create streaming, priced per token",
                "third",
                "Stream please.",
                llm_extra={"stream": True, "input_cost_per_token": 0.000001, "output_cost_per_token": 0.000002},
            ),
            wait("third"),
            http("final response", A + "/{third}/agent_final_response"),
        ],
    },
    {
        "name": "messages sent on the sockets",
        "llm": [completion("Answer to the events socket.", 1), completion("Answer to the session socket.", 2)],
        "steps": [
            create("create", "fourth"),
            {"op": "ws_open", "name": "events socket", "socket": "events", "path": "/sockets/events/{fourth}"},
            {"op": "ws_recv", "name": "snapshot", "socket": "events"},
            {
                "op": "ws_send",
                "name": "message on the events socket",
                "socket": "events",
                "async": True,
                "text": json.dumps({"role": "user", "content": [{"type": "text", "text": "From the events socket."}], "run": True}),
            },
            wait("fourth"),
            {"op": "ws_recv", "name": "the run on the events socket", "socket": "events"},
            {"op": "ws_close", "name": "close events", "socket": "events"},
            {"op": "ws_open", "name": "session socket", "socket": "session", "path": "/sockets/session/{fourth}"},
            {"op": "ws_recv", "name": "session sync", "socket": "session"},
            {
                "op": "ws_send",
                "name": "message on the session socket",
                "socket": "session",
                "async": True,
                "text": json.dumps({"role": "user", "content": [{"type": "text", "text": "From the session socket."}]}),
            },
            wait("fourth"),
            {"op": "ws_recv", "name": "the run on the session socket", "socket": "session"},
            {"op": "ws_close", "name": "close session", "socket": "session"},
        ],
    },
    {
        "name": "pause during the LLM call",
        "llm": [{**completion("Finished the step before pausing.", 1), "gate": True}],
        "steps": [
            create("create", "fifth", "Take your time."),
            {"op": "sleep", "name": "the call is in flight", "seconds": 1.0, "async": True},
            http("pause", A + "/{fifth}/pause", "POST", async_=True),
            {"op": "release", "name": "the LLM answers", "async": True},
            wait("fifth"),
            http("get paused", A + "/{fifth}"),
        ],
    },
    {
        "name": "interrupt during the LLM call",
        "llm": [{**completion("Never seen.", 1), "gate": True}],
        "steps": [
            create("create", "sixth", "Take your time."),
            {"op": "sleep", "name": "the call is in flight", "seconds": 1.0, "async": True},
            http("interrupt", A + "/{sixth}/interrupt", "POST", async_=True),
            wait("sixth"),
            http("get interrupted", A + "/{sixth}"),
            {"op": "release", "name": "the held answer is dropped"},
            http("pause when paused", A + "/{sixth}/pause", "POST"),
            http("run unknown", A + "/ffffffffffffffffffffffffffffffff/run", "POST"),
            http("pause unknown", A + "/ffffffffffffffffffffffffffffffff/pause", "POST"),
            http("message unknown", A + "/ffffffffffffffffffffffffffffffff/events", "POST", message("x")),
            http("message, bad body", A + "/{sixth}/events", "POST", {"role": "user"}),
        ],
    },
    {
        # The first message as OpenHands Experimental (Canvas) sends it: an
        # agent profile, its client tools, a worktree asked for, the launch
        # additions, a LookupSecret. Title generation is off: not ported.
        "name": "launched from an agent profile, as the UI sends it",
        "files": {
            "{root}/persist/agent-profiles/qa-canvas.json": {
                "text": json.dumps(
                    {"schema_version": 4, "agent_kind": "openhands", "id": IDS["pcanvas"], "name": "qa-canvas", "revision": 3, "llm_profile_ref": "qa-run", "system_message_suffix": "Profile suffix.",
                     # Without switch_llm: the recorder's SDK lists the LLM profiles of the
                     # directory it was imported with, not the scenario's.
                     "tools": [{"name": "terminal"}, {"name": "file_editor"}, {"name": "task_tracker"}]}
                )
            }
        },
        "llm": [streamed(["Hello from ", "the profile."], 1)],
        "steps": [
            http("an LLM profile", "/api/profiles/qa-run", "POST", {"llm": llm(), "include_secrets": True}),
            http(
                "create from the profile with a first message",
                A,
                "POST",
                {
                    "conversation_id": "{dashed:canvas}",
                    "workspace": {"working_dir": "{root}/ws/canvas"},
                    "agent_profile_id": "{dashed:pcanvas}",
                    "agent_launch_additions": {"system_message_suffix_append": "Runtime services: none."},
                    "client_tools": [
                        {
                            "name": "canvas_ui",
                            "description": "Show something in the Canvas UI.",
                            "parameters": {"type": "object", "properties": {"view": {"type": "string", "enum": ["files", "browser"]}}, "required": ["view"]},
                        },
                        {"name": "request_secret", "description": "Ask the user for a secret.", "annotations": {"readOnlyHint": True}},
                    ],
                    "confirmation_policy": {"kind": "NeverConfirm"},
                    "max_iterations": 500,
                    "stuck_detection": True,
                    "autotitle": False,
                    "worktree": True,
                    "tags": {"clientsource": "canvas"},
                    "secrets": {"GITHUB_TOKEN": {"kind": "LookupSecret", "url": "/api/settings/secrets/GITHUB_TOKEN"}},
                    "initial_message": {"role": "user", "content": [{"type": "text", "text": "Hello?"}]},
                },
                async_=True,
            ),
            wait("canvas"),
            http("get it", A + "/{canvas}"),
            http("its events", A + "/{canvas}/events/search"),
        ],
    },
    {
        # A profile with delegation: the launch scopes `task_tool_set` to the
        # profile's tools (`sub_agent_scope`), so the tool offers only the
        # sub-agents those tools cover (not web-researcher: no browser).
        "name": "launched from an agent profile with delegation",
        "files": {
            "{root}/persist/agent-profiles/qa-delegate.json": {
                "text": json.dumps(
                    {"schema_version": 4, "agent_kind": "openhands", "id": IDS["pdelegate"], "name": "qa-delegate", "revision": 1, "llm_profile_ref": "qa-run",
                     "tools": [{"name": "terminal"}, {"name": "file_editor"}, {"name": "task_tool_set"}]}
                )
            }
        },
        "llm": [streamed(["Delegation ", "is ready."], 1)],
        "steps": [
            http("an LLM profile", "/api/profiles/qa-run", "POST", {"llm": llm(), "include_secrets": True}),
            http(
                "create from the profile with a first message",
                A,
                "POST",
                {
                    "conversation_id": "{dashed:delegate}",
                    "workspace": {"working_dir": "{root}/ws/delegate"},
                    "agent_profile_id": "{dashed:pdelegate}",
                    "confirmation_policy": {"kind": "NeverConfirm"},
                    "autotitle": False,
                    "initial_message": {"role": "user", "content": [{"type": "text", "text": "Hello?"}]},
                },
                async_=True,
            ),
            wait("delegate"),
            http("get it", A + "/{delegate}"),
            http("its events", A + "/{delegate}/events/search"),
        ],
    },
    {
        # Skills: the profile's catalog (a user AgentSkills skill, a legacy
        # knowledge skill, one the profile disables), the workspace's
        # (AGENTS.md as repository context, a project skill), keywords that
        # add knowledge to a message (once), invoke_skill rendering inline
        # commands, and an unknown skill; then a path rule added to the first
        # observation of a file it matches (once).
        "name": "skills from a profile, the workspace and keywords",
        "files": {
            "{root}/persist/agent-profiles/qa-skills.json": {
                "text": json.dumps(
                    {"schema_version": 4, "agent_kind": "openhands", "id": IDS["pskills"], "name": "qa-skills", "revision": 1, "llm_profile_ref": "qa-run",
                     "tools": [{"name": "file_editor"}], "disabled_skills": ["qa-off"]}
                )
            },
            "{root}/home/.agents/skills/qa-review/SKILL.md": {"text": '---\nname: qa-review\ndescription: Review checklist for the QA scenario.\ntriggers:\n  - review\n---\n# Review\nRun `make check` first.\nStatus: !`echo rendered-$((1+1))`\nLiteral: \\!`echo kept`\nFailing: !`exit 3`\n'},
            "{root}/persist/skills/qa-legacy.md": {"text": "---\ntriggers:\n- deploy\n---\nDeploy steps: check the plan.\n"},
            "{root}/persist/skills/qa-off.md": {"text": "---\ntriggers:\n- review\n---\nNever shown.\n"},
            "{root}/ws/skills/AGENTS.md": {"text": "# Conventions\nUse tabs.\n"},
            "{root}/ws/skills/.agents/skills/qa-project/SKILL.md": {"text": "---\nname: qa-project\ndescription: Project helper.\n---\nProject steps: !`pwd`\n"},
            "{root}/ws/skills/.agents/skills/qa-rule.md": {"text": "---\npaths:\n- \"*.txt\"\n---\nKeep text files short.\n"},
        },
        # A profile's LLM streams.
        "llm": [
            streamed_tool_calls(
                [
                    [{"index": i, "id": f"call_skill_{i + 1}", "type": "function", "function": {"name": "invoke_skill", "arguments": json.dumps({"name": name})}}]
                    for i, name in enumerate(["qa-review", "qa-project", "qa-missing"])
                ],
                1,
            ),
            streamed(["Reviewed."], 2, 1200, 10),
            streamed_tool_calls(
                [
                    [{"index": i, "id": f"call_rule_{i + 1}", "type": "function", "function": {"name": "file_editor", "arguments": json.dumps({"command": "create", "path": path, "file_text": "short\n"})}}]
                    for i, path in enumerate(["{root}/ws/skills/notes.txt", "more.txt"])
                ],
                3,
                1300,
            ),
            streamed(["Again."], 4, 1400, 10),
        ],
        "steps": [
            http("an LLM profile", "/api/profiles/qa-run", "POST", {"llm": llm(), "include_secrets": True}),
            http(
                "create from the profile with a first message",
                A,
                "POST",
                {
                    "conversation_id": "{dashed:skills}",
                    "workspace": {"working_dir": "{root}/ws/skills"},
                    "agent_profile_id": "{dashed:pskills}",
                    "confirmation_policy": {"kind": "NeverConfirm"},
                    "autotitle": False,
                    "initial_message": {"role": "user", "content": [{"type": "text", "text": "Please review the deploy plan."}]},
                },
                async_=True,
            ),
            wait("skills"),
            http("another review", A + "/{skills}/events", "POST", message("One more review, please."), True),
            wait("skills"),
            http("get it", A + "/{skills}"),
            http("its events", A + "/{skills}/events/search"),
        ],
    },
]


def gated(reply):
    return {**reply, "gate": True}


def after_agent(reply):
    return {**reply, "after_agent": True}


def titled(conv):
    return {"op": "wait_title", "name": f"wait for the title of {conv}", "conv": conv}


def release(name):
    return {"op": "release", "name": name}


# The automatic title (`autotitle`): asked of the agent's LLM in the
# background after the first user message. The title's answer waits for the
# agent's request (the run is going) and the agent's answer is held
# (`gated`) until the title is saved, so the two cannot interleave.
LONG = "Please look into why the nightly export job sometimes writes an empty CSV file."
TITLE_SCENARIOS = [
    {
        "name": "an automatic title from the first message",
        "title_llm": [after_agent(completion("<think>Login, then a bug.</think>  Fix the login bug  ", 1, 120, 8))],
        "llm": [gated(completion("Looking into it.", 1)), completion("Still on it.", 2, 1500, 10)],
        "steps": [
            create("create with an initial message", "titled", "The login page throws an error.", autotitle=True),
            titled("titled"),
            release("the agent's answer comes"),
            wait("titled"),
            http("get it", A + "/{titled}"),
            http("second message: no new title", A + "/{titled}/events", "POST", message("Any news?"), True),
            wait("titled"),
            http("search", A + "/search"),
        ],
    },
    {
        "name": "an automatic title falls back to the message when the model fails",
        "title_llm": [after_agent({"status": 500, "json": {"error": {"message": "title model down", "type": "server_error"}}})],
        "llm": [gated(completion("On it.", 1))],
        "steps": [
            create(
                "create with a long initial message",
                "untitled",
                LONG,
                llm_extra={"num_retries": 1},
                autotitle=True,
            ),
            titled("untitled"),
            release("the agent's answer comes"),
            wait("untitled"),
            http("get it", A + "/{untitled}"),
        ],
    },
    {
        # The stored `prompt` is the title request's template.
        "name": "an automatic title for a message sent after creation, cut to fit",
        "title_llm": [after_agent(completion("A very long title that the model wrote, well past fifty characters", 1, 90, 12))],
        "llm": [gated(completion("Sure.", 1))],
        "steps": [
            create(
                "create without a message",
                "titlelater",
                autotitle=True,
                prompt="  Title this ({max_length} characters at most): {conversation_content}  ",
            ),
            http("get it untitled", A + "/{titlelater}"),
            http("send a message", A + "/{titlelater}/events", "POST", message("Rename the module."), True),
            titled("titlelater"),
            release("the agent's answer comes"),
            wait("titlelater"),
            http("get it", A + "/{titlelater}"),
        ],
    },
    {
        # The profile's LLM answers (metered by its usage id, as the
        # agent's would be); a template without the message gets it appended.
        "name": "an automatic title from the title LLM profile",
        "title_llm": [after_agent(completion("Profile title", 1, 70, 3))],
        "llm": [gated(completion("Fine.", 1))],
        "steps": [
            http("a title LLM profile", "/api/profiles/qa-title", "POST", {"llm": llm(temperature=0.2, max_output_tokens=64), "include_secrets": True}),
            create(
                "create with a title profile",
                "titleprofile",
                "Tidy the docs.",
                autotitle=True,
                title_llm_profile="qa-title",
                prompt="Name this conversation.",
            ),
            titled("titleprofile"),
            release("the agent's answer comes"),
            wait("titleprofile"),
            http("get it", A + "/{titleprofile}"),
        ],
    },
    {
        # A title profile with a usage id of its own: the conversation never
        # registered it, so its answer is not metered.
        "name": "an automatic title from a profile with its own usage id",
        "title_llm": [after_agent(completion("Own usage", 1, 11, 3))],
        "llm": [gated(completion("Ok.", 1, 17, 7))],
        "steps": [
            http("a title LLM profile", "/api/profiles/qa-titler", "POST", {"llm": llm(usage_id="titler"), "include_secrets": True}),
            create("create with the profile", "titleusage", "Count the tokens.", autotitle=True, title_llm_profile="qa-titler"),
            titled("titleusage"),
            release("the agent's answer comes"),
            wait("titleusage"),
            http("get it", A + "/{titleusage}"),
        ],
    },
]


# Client tools: the server acknowledges a call ("dispatched to client") and
# the client runs it. Their names are unique to this scenario: Python keeps
# one schema per client tool name for the life of the process.
QA_PANEL = {
    "name": "qa_panel",
    "description": "Show a panel in the client.",
    "parameters": {
        "type": "object",
        "properties": {
            "view": {"type": "string", "enum": ["files", "browser"], "description": "Which panel."},
            "count": {"type": "integer"},
            "ratio": {"type": "number"},
            "pinned": {"type": "boolean"},
            "tags": {"type": "array", "items": {"type": "string"}},
            "options": {"type": "object", "properties": {"wide": {"type": "boolean"}}},
            "note": {"type": ["string", "null"]},
            "anything": {},
        },
        "required": ["view"],
    },
}
QA_COUNT = {
    "name": "qa_count",
    "description": "Count in the client.",
    "parameters": {
        "type": "object",
        "properties": {"summary": {"type": "integer", "description": "How many.", "minimum": 0}},
        "required": ["summary"],
    },
}
QA_TITLE = {
    "name": "qa_title",
    "description": "Title a panel.",
    "parameters": {
        "type": "object",
        "properties": {
            "summary": {"type": "string", "description": "The title.", "maxLength": 40},
            "tags": {"type": "array", "items": {"type": "object", "properties": {"a": {}}}},
        },
    },
}
QA_PING = {"name": "qa_ping", "description": "Ping the client.", "annotations": {"readOnlyHint": True}}
CLIENT_SCENARIOS = [
    {
        "name": "client tools dispatched to the client",
        # A reply whose calls are all refused lands its stats update before
        # or after its events, about half the time each.
        "attempts": 24,
        "llm": [
            tool_reply(
                [
                    call(
                        "call_panel_1",
                        "qa_panel",
                        {"view": "files", "count": "3", "ratio": 2, "pinned": "yes", "tags": ["a", "b"], "options": {"wide": True}, "anything": [1, {"x": None}], "summary": "show files", "security_risk": "LOW"},
                    ),
                    call("call_ping_1", "qa_ping", {}),
                ],
                1,
                "Showing.",
            ),
            tool_reply(
                [
                    call("call_panel_2", "qa_panel", {"count": 1.5, "extra": True}),
                    call("call_panel_3", "qa_panel", {"view": "browser", "note": None, "tags": "nope"}),
                ],
                2,
                prompt=1200,
            ),
            completion("Shown.", 3, 1400, 10),
        ],
        "steps": [
            create("create with client tools", "clienttools", "Show me the files.", client_tools=[QA_PANEL, QA_PING]),
            wait("clienttools"),
            http("its events", A + "/{clienttools}/events/search?limit=100"),
            {"op": "event_gets", "name": "each action by id", "conv": "clienttools", "kind": "ActionEvent"},
        ],
    },
    {
        "name": "client tools that declare their own summary",
        "llm": [
            tool_reply(
                [
                    call("call_count_1", "qa_count", {"summary": 7}),
                    call("call_title_1", "qa_title", {"summary": "  a padded title  ", "security_risk": "LOW"}),
                    call("call_title_2", "qa_title", {"summary": "   "}),
                ],
                1,
            ),
            completion("Done.", 2, 1200, 10),
        ],
        "steps": [
            create("create with summary-owning tools", "clientsummary", "Count and title.", client_tools=[QA_COUNT, QA_TITLE]),
            wait("clientsummary"),
            http("its events", A + "/{clientsummary}/events/search?limit=100"),
            {"op": "event_gets", "name": "each action by id", "conv": "clientsummary", "kind": "ActionEvent"},
        ],
    },
]


MCP_SERVER = {"{root}/mcp/server.exs": {"text": (Path(__file__).resolve().parents[2] / "test/support/mcp/stdio_server.exs").read_text()}}
MCP_TST = {"command": "elixir", "args": ["{root}/mcp/server.exs"]}
MCP_SCENARIOS = [
    {
        "name": "an MCP server's tools",
        "files": MCP_SERVER,
        "llm": [
            tool_reply(
                [
                    call("call_echo_1", "echo", {"text": "hello", "summary": "echo hello", "security_risk": "LOW"}),
                    call("call_add_1", "add", {"a": 2, "b": "3"}),
                    call("call_picture_1", "picture", {}),
                    call("call_fail_1", "fail", {"why": "testing", "extra": None}),
                    call("call_fruit_1", "fruit", {"kind": "apple", "_count": "3"}),
                ],
                1,
            ),
            tool_reply([call("call_echo_2", "echo", {"wrong": 1})], 2, prompt=1200),
            completion("Done.", 3, 1400, 10),
        ],
        "steps": [
            create("create with an MCP server", "mcp", "Use the tools.", agent_settings={"llm": llm(), "mcp_config": {"tst": MCP_TST}}),
            wait("mcp"),
            http("its events", A + "/{mcp}/events/search?limit=100"),
            {"op": "event_gets", "name": "each action by id", "conv": "mcp", "kind": "ActionEvent"},
        ],
    },
    {
        "name": "two MCP servers, one that does not start",
        "files": MCP_SERVER,
        "llm": [
            tool_reply([call("call_echo_1", "tst_echo", {"text": "prefixed"})], 1),
            completion("Done.", 2, 1200, 10),
        ],
        "steps": [
            create(
                "create with two MCP servers",
                "mcptwo",
                "Echo.",
                agent_settings={"llm": llm(), "mcp_config": {"tst": MCP_TST, "broken": {"command": "{root}/mcp/missing"}}},
            ),
            wait("mcptwo"),
            http("its events", A + "/{mcptwo}/events/search?limit=100"),
        ],
    },
    {
        "name": "an MCP server beside a disabled one",
        "files": MCP_SERVER,
        "llm": [
            tool_reply([call("call_echo_1", "echo", {"text": "alone"})], 1),
            completion("Done.", 2, 1200, 10),
        ],
        "steps": [
            create(
                "create with a disabled MCP server",
                "mcpoff",
                "Echo.",
                agent_settings={
                    "llm": llm(),
                    "mcp_config": {"tst": MCP_TST, "off": {**MCP_TST, "enabled": False}},
                },
            ),
            wait("mcpoff"),
            http("its events", A + "/{mcpoff}/events/search?limit=100"),
        ],
    },
]


MCP_HTTP_PORT = 47811
MCP_HTTP_SCENARIOS = [
    {
        "name": "an MCP server over Streamable HTTP",
        "files": MCP_SERVER,
        "config": {"mcp_http": MCP_HTTP_PORT, "mcp_token": "secret-token"},
        "llm": [
            tool_reply([call("call_echo_1", "echo", {"text": "over http"})], 1),
            tool_reply([call("call_add_1", "add", {"a": 2, "b": 3})], 2, prompt=1200),
            completion("Done.", 3, 1400, 10),
        ],
        "steps": [
            create(
                "create with an HTTP MCP server",
                "mcphttp",
                "Use the tools.",
                agent_settings={
                    "llm": llm(),
                    "mcp_config": {
                        "web": {
                            "url": f"http://127.0.0.1:{MCP_HTTP_PORT}/mcp",
                            "headers": {"X-Test": "yes"},
                            "auth": {"strategy": "bearer", "value": "secret-token"},
                        }
                    },
                },
            ),
            wait("mcphttp"),
            http("its events", A + "/{mcphttp}/events/search?limit=100"),
        ],
    },
    {
        "name": "an MCP server over SSE",
        "files": MCP_SERVER,
        "config": {"mcp_http": MCP_HTTP_PORT},
        "llm": [
            tool_reply([call("call_echo_1", "echo", {"text": "over sse"})], 1),
            completion("Done.", 2, 1200, 10),
        ],
        "steps": [
            create(
                "create with an SSE MCP server",
                "mcpsse",
                "Echo.",
                agent_settings={
                    "llm": llm(),
                    "mcp_config": {"old": {"url": f"http://127.0.0.1:{MCP_HTTP_PORT}/sse", "headers": {"X-Test": "sse"}}},
                },
            ),
            wait("mcpsse"),
            http("its events", A + "/{mcpsse}/events/search?limit=100"),
        ],
    },
]


# A resend under the same message_id (99d282b).
RESEND_SCENARIOS = [
    {
        "name": "a message sent again under its message_id is saved once",
        "llm": [completion("First answer.", 1), completion("Second answer.", 2, 1500, 30)],
        "steps": [
            create("create without a message", "resend"),
            http("a message with an id, no run", A + "/{resend}/events", "POST", {**message("Hello once.", run=False), "message_id": "{dashed:msgone}"}),
            http("the same again, no run", A + "/{resend}/events", "POST", {**message("Hello once.", run=False), "message_id": "{dashed:msgone}"}),
            http("its events", A + "/{resend}/events/search"),
            http("the same again with run: unread, so it runs", A + "/{resend}/events", "POST", {**message("Hello once.", run=True), "message_id": "{dashed:msgone}"}, True),
            wait("resend"),
            http("the same again with run: read, so no run", A + "/{resend}/events", "POST", {**message("Hello once.", run=True), "message_id": "{dashed:msgone}"}),
            http("other content under the same id", A + "/{resend}/events", "POST", {**message("Something else.", run=False), "message_id": "{msgone}"}),
            http("an id that is no UUID", A + "/{resend}/events", "POST", {**message("Bad id.", run=False), "message_id": "not-a-uuid"}),
            http("a new id, no run: idle again", A + "/{resend}/events", "POST", {**message("Hello twice.", run=False), "message_id": "{dashed:msgtwo}"}),
            http("the first again with run: idle, but not the latest, so no run", A + "/{resend}/events", "POST", {**message("Hello once.", run=True), "message_id": "{dashed:msgone}"}),
            wait("resend"),
            http("still idle", A + "/{resend}"),
            http("the new one again with run: the latest, so it runs", A + "/{resend}/events", "POST", {**message("Hello twice.", run=True), "message_id": "{dashed:msgtwo}"}, True),
            wait("resend"),
            http("its events at the end", A + "/{resend}/events/search"),
            http("get it", A + "/{resend}"),
        ],
    },
    {
        "name": "an initial message's message_id is the saved event's id",
        "llm": [completion("Initial answer.", 1)],
        "steps": [
            create(
                "create with an initial message and an id",
                "resendinit",
                "Start here.",
                initial_message={"role": "user", "content": [{"type": "text", "text": "Start here."}], "message_id": "{dashed:msgthree}"},
            ),
            wait("resendinit"),
            http("the initial message sent again with run", A + "/{resendinit}/events", "POST", {**message("Start here.", run=True), "message_id": "{dashed:msgthree}"}),
            http("its events", A + "/{resendinit}/events/search"),
        ],
    },
    {
        "name": "a saved message sent again while a tool runs, and with other content",
        "llm": [
            tool_reply([terminal("call_resend_1", "sleep 4 && echo slept", timeout=10)], 1),
            completion("Slept.", 2, 1500, 10),
        ],
        "steps": [
            create("create without a message", "resendrun"),
            http("a message with an id and run", A + "/{resendrun}/events", "POST", {**message("Sleep a bit."), "message_id": "{dashed:msgfour}"}, True),
            {"op": "sleep", "name": "the command is running", "seconds": 2},
            http(
                "the same again with run while the command runs: answered at once",
                A + "/{resendrun}/events",
                "POST",
                {**message("Sleep a bit."), "message_id": "{dashed:msgfour}"},
                True,
                quick=True,
            ),
            http(
                "a refused body while the command runs: answered at once",
                A + "/{resendrun}/events",
                "POST",
                {"role": "user", "content": [{"type": "text"}], "run": True, "message_id": "{dashed:msgfour}"},
                quick=True,
            ),
            http(
                "an id that is no UUID while the command runs: answered at once",
                A + "/{resendrun}/events",
                "POST",
                {**message("Sleep a bit."), "message_id": "not-a-uuid"},
                quick=True,
            ),
            http(
                "a new message while the command runs: parked, answered at once",
                A + "/{resendrun}/events",
                "POST",
                {**message("Also this.", run=False), "message_id": "{dashed:msgfive}"},
                quick=True,
            ),
            http(
                "the parked one sent again: parked again, saved once",
                A + "/{resendrun}/events",
                "POST",
                {**message("Also this.", run=True), "message_id": "{dashed:msgfive}"},
                quick=True,
            ),
            wait("resendrun"),
            http(
                "the same id with an image, no run: saved already, so not read",
                A + "/{resendrun}/events",
                "POST",
                {"role": "user", "content": [{"type": "image", "image_urls": ["data:image/png;base64,iVBORw0KGgo="]}], "run": False, "message_id": "{dashed:msgfour}"},
            ),
            http("its events", A + "/{resendrun}/events/search"),
        ],
    },
]


# The opt-in credential gate (egress.py): a conversation's LLM on a
# reserved `ohgate1-` connection with a `gate:v1:OPENAI_API_KEY:` reference
# calls the front's gate over its Unix socket (a lease minted for the
# reference, then the chat call with the lease), never the provider; and
# every way the call cannot go through the gate fails the run with a
# GateError, with no retry and no fallback.
GATE_REF = "gate:v1:OPENAI_API_KEY:" + "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQ"
GATE_ON = {"gate": True, "egress_socket": str(GATE_SOCKET)}


def gate_llm(**extra):
    return {
        "model": "openai/gpt-4o-mini",
        "api_key": GATE_REF,
        "provider_connection_id": "ohgate1-" + "a" * 32,
        "api_mode": "chat",
        "stream": False,
        **extra,
    }


def gate_create(name, conv, text, llm_extra=None, tools=None):
    body = {
        "conversation_id": "{dashed:" + conv + "}",
        "workspace": {"working_dir": "{root}/ws/" + conv},
        "agent_settings": {"llm": gate_llm(**(llm_extra or {}))},
        "autotitle": False,
        "initial_message": {"role": "user", "content": [{"type": "text", "text": text}]},
    }
    if tools is not None:
        body["agent_settings"]["tools"] = [{"name": t} for t in tools]
    return http(name, A, "POST", body, async_=True)


def cached(reply, tokens):
    """`reply` with `tokens` of its prompt read from the provider's cache."""
    reply["json"]["usage"]["prompt_tokens_details"] = {"cached_tokens": tokens}
    return reply


# A saved connection (no cipher configured: the key is stored as given).
GATE_CONNECTION = "ohgate1-" + "b" * 32
GATE_CONNECTIONS = json.dumps(
    {
        "schema_version": 1,
        "connections": [
            {"id": GATE_CONNECTION, "display_name": "Gate", "provider": "openai", "api_key": GATE_REF, "base_url": None, "created_at": 1798523986, "updated_at": 1798523986}
        ],
    },
    indent=2,
)


def lookup(url, **extra):
    return {"kind": "LookupSecret", "url": url, **extra}


GATE_SCENARIOS = [
    {
        # LookupSecrets at run time: this server's own secret URL answered
        # from its store (no request), another server's fetched with the
        # source's headers, a failed one left out and not asked again
        # within a minute. Every resolved value is masked, in tool output
        # and in the agent's reply, named by the command or not.
        "name": "the terminal: lookup secrets from this server and another",
        "llm": [
            tool_reply(
                [
                    terminal("call_lk_1", "echo $QA_LOCAL | rev; echo ${#QA_REMOTE} $QA_REMOTE"),
                    terminal("call_lk_2", "echo tok-remote-888 and [$QA_GONE]"),
                    # One remote lookup per command: Python resolves a
                    # command's names in set order (hash-seeded).
                    terminal("call_lk_3", "printf %s \"$QA_LATIN\" | od -An -tx1"),
                    terminal("call_lk_4", "printf %s \"$QA_EURO\" | od -An -tx1"),
                    terminal("call_lk_5", "printf %s \"$QA_BAD\" | od -An -tx1"),
                ],
                1,
            ),
            completion("The local one is tok-local-777, the other tok-remote-888.", 2, 1500, 10),
        ],
        "steps": [
            http("a stored secret", "/api/settings/secrets", "PUT", {"name": "QA_LOCAL", "value": "tok-local-777"}),
            create(
                "create with lookup secrets",
                "termlookup",
                "Use the tokens.",
                secrets={
                    "QA_LOCAL": lookup("/api/settings/secrets/QA_LOCAL"),
                    "QA_REMOTE": lookup("{llm}/secret/remote", headers={"X-Api-Key": "hdr-1"}),
                    "QA_GONE": lookup("{llm}/secret/gone"),
                    # httpx's response.text: the declared charset, else
                    # UTF-8, undecodable bytes replaced.
                    "QA_LATIN": lookup("{llm}/secret/latin"),
                    "QA_EURO": lookup("{llm}/secret/euro"),
                    "QA_BAD": lookup("{llm}/secret/bad"),
                },
            ),
            wait("termlookup"),
            http("its events", A + "/{termlookup}/events/search"),
        ],
    },
    {
        # A stored gate reference: the lookup mints a lease through the
        # gate, exported for the command and masked. A gate slot with
        # nothing stored on an opted-in server, and a gate-scoped lookup
        # that is no lease, refuse their commands.
        "name": "the terminal: a gate lease for a protected secret",
        "config": GATE_ON,
        "llm": [
            tool_reply(
                [
                    terminal("call_gl_1", "echo ${#GITHUB_TOKEN}; echo $GITHUB_TOKEN | rev"),
                    terminal("call_gl_2", "echo [$OH_HOST_QA]"),
                    terminal("call_gl_3", "echo [$QA_SCOPED]"),
                ],
                1,
            ),
            completion("Done with the lease.", 2, 1500, 10),
        ],
        "steps": [
            http("a gate reference", "/api/settings/secrets", "PUT", {"name": "GITHUB_TOKEN", "value": "gate:v1:GITHUB_TOKEN:" + "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQ"}),
            create(
                "create with gated lookups",
                "termlease",
                "Use the lease.",
                secrets={
                    "GITHUB_TOKEN": lookup("/api/settings/secrets/GITHUB_TOKEN"),
                    "OH_HOST_QA": lookup("/api/settings/secrets/OH_HOST_QA"),
                    "QA_SCOPED": lookup("{llm}/secret/remote", scope="gate:v1"),
                },
            ),
            wait("termlease"),
            http("its events", A + "/{termlease}/events/search"),
        ],
    },
    {
        # The UI's path: an LLM profile linked to the saved protected
        # connection (its inline key stripped), an agent profile on it, a
        # launch by profile id (streaming turned off), then a second turn
        # whose request carries the first exchange. The cached prompt
        # tokens are priced at the cache-read rate.
        "name": "the gate: two turns launched from a saved agent profile",
        "config": GATE_ON,
        "files": {
            "{root}/persist/provider-connections/provider_connections.json": {"text": GATE_CONNECTIONS},
            "{root}/persist/agent-profiles/qa-gate.json": {
                "text": json.dumps(
                    {"schema_version": 4, "agent_kind": "openhands", "id": IDS["pgate"], "name": "qa-gate", "revision": 1, "llm_profile_ref": "qa-gate", "tools": [{"name": "task_tracker"}]}
                )
            },
        },
        "llm": [
            cached(completion("First answer through the gate.", 1, 1000, 20), 0),
            cached(completion("Second answer through the gate.", 2, 1200, 30), 128),
        ],
        "steps": [
            http(
                "an LLM profile on the protected connection",
                "/api/profiles/qa-gate",
                "POST",
                {"llm": {"model": "openai/gpt-4o-mini", "provider_connection_id": GATE_CONNECTION, "api_mode": "chat"}},
            ),
            http("the profile", "/api/profiles/qa-gate"),
            http(
                "launch from the agent profile",
                A,
                "POST",
                {
                    "conversation_id": "{dashed:gateprofile}",
                    "workspace": {"working_dir": "{root}/ws/gateprofile"},
                    "agent_profile_id": "{dashed:pgate}",
                    "autotitle": False,
                    "initial_message": {"role": "user", "content": [{"type": "text", "text": "First question."}]},
                },
                async_=True,
            ),
            wait("gateprofile"),
            http("second message", A + "/{gateprofile}/events", "POST", message("Second question."), True),
            wait("gateprofile"),
            http("get it", A + "/{gateprofile}"),
            http("its events", A + "/{gateprofile}/events/search"),
        ],
    },
    {
        "name": "the gate: a reply through the socket",
        "config": GATE_ON,
        "llm": [completion("Hello through the gate.", 1)],
        "steps": [
            gate_create("create on a gate connection", "gateok", "Say hello.", {"temperature": 0.3, "max_output_tokens": 500}),
            wait("gateok"),
            http("get it", A + "/{gateok}"),
            http("its events", A + "/{gateok}/events/search"),
        ],
    },
    {
        "name": "the gate: tool calls through the socket",
        "config": GATE_ON,
        "llm": [
            tool_reply([call("call_g1", "think", {"thought": "Gate first."})], 1),
            completion("Done through the gate.", 2),
        ],
        "steps": [
            gate_create("create with tools", "gatetools", "Think, then answer.", tools=["think"]),
            wait("gatetools"),
            http("its events", A + "/{gatetools}/events/search"),
        ],
    },
    {
        "name": "the gate refuses the mint",
        "config": GATE_ON,
        "gate_mint": [{"status": 403, "text": "nope"}],
        "llm": [],
        "steps": [
            gate_create("create", "gatemint", "Say hello."),
            wait("gatemint"),
            http("its events", A + "/{gatemint}/events/search"),
        ],
    },
    {
        "name": "the gate refuses the chat call",
        "config": GATE_ON,
        "llm": [{"status": 429, "json": {"error": {"message": "slow down"}}}],
        "steps": [
            gate_create("create", "gatechat", "Say hello.", {"num_retries": 3, "retry_min_wait": 1, "retry_max_wait": 1}),
            wait("gatechat"),
            http("its events", A + "/{gatechat}/events/search"),
        ],
    },
    {
        "name": "the gate answers no lease",
        "config": GATE_ON,
        "gate_mint": [{"text": "sk-real-key"}],
        "llm": [],
        "steps": [
            gate_create("create", "gatelease", "Say hello."),
            wait("gatelease"),
            http("its events", A + "/{gatelease}/events/search"),
        ],
    },
    {
        "name": "the gate socket is not there",
        "config": {"egress_socket": "/tmp/actor-box-qa-no-gate.sock"},
        "llm": [],
        "steps": [
            gate_create("create", "gatedown", "Say hello."),
            wait("gatedown"),
            http("its events", A + "/{gatedown}/events/search"),
        ],
    },
    {
        "name": "the gate does not stream",
        "config": GATE_ON,
        "llm": [],
        "steps": [
            gate_create("create", "gatestream", "Say hello.", {"stream": True}),
            wait("gatestream"),
            http("its events", A + "/{gatestream}/events/search"),
        ],
    },
    {
        "name": "the gate takes gpt-4o-mini only",
        "config": GATE_ON,
        "llm": [],
        "steps": [
            # disable_vision: actor-box records no features for gpt-4o.
            gate_create("create", "gatemodel", "Say hello.", {"model": "openai/gpt-4o", "disable_vision": True}),
            wait("gatemodel"),
            http("its events", A + "/{gatemodel}/events/search"),
        ],
    },
    {
        "name": "the gate takes chat mode only",
        "config": GATE_ON,
        "llm": [],
        "steps": [
            gate_create("create", "gateauto", "Say hello.", {"api_mode": "auto"}),
            wait("gateauto"),
            http("its events", A + "/{gateauto}/events/search"),
        ],
    },
    {
        "name": "a gate reference without the gate",
        "config": {},
        "llm": [],
        "steps": [
            gate_create("create", "gatenosock", "Say hello."),
            wait("gatenosock"),
            http("its events", A + "/{gatenosock}/events/search"),
        ],
    },
    {
        "name": "a relative gate socket",
        "config": {"egress_socket": "gate.sock"},
        "llm": [],
        "steps": [
            gate_create("create", "gaterelative", "Say hello."),
            wait("gaterelative"),
            http("its events", A + "/{gaterelative}/events/search"),
        ],
    },
    {
        # LocalConversation.send_message on the session socket while the
        # step's command holds the state lock: the message is parked, the
        # socket reads on (a refused frame is answered at once), and the
        # step saves the message when it ends, so the next call reads it.
        "name": "a message on the session socket while a tool runs",
        "llm": [
            tool_reply([terminal("call_sockinbox_1", "sleep 6 && echo slept", timeout=12)], 1),
            completion("Slept, and read the socket's message.", 2, 1500, 10),
        ],
        "steps": [
            create("create", "sockinbox", "Sleep a bit."),
            {"op": "sleep", "name": "the command is running", "seconds": 1.5},
            {"op": "ws_open", "name": "session socket", "socket": "session", "path": "/sockets/session/{sockinbox}?after_seq=-1"},
            {"op": "ws_recv", "name": "session snapshot", "socket": "session"},
            {
                "op": "ws_send",
                "name": "a message while the command runs",
                "socket": "session",
                "text": json.dumps({"role": "user", "content": [{"type": "text", "text": "Also this, from the socket."}]}),
            },
            {
                "op": "ws_send",
                "name": "a refused frame while the command runs",
                "socket": "session",
                "text": json.dumps({"role": "user", "content": [{"type": "text"}]}),
            },
            {"op": "ws_recv", "name": "the refusal comes before the command ends", "socket": "session"},
            wait("sockinbox"),
            {"op": "ws_recv", "name": "the rest of the run", "socket": "session"},
            {"op": "ws_close", "name": "close session", "socket": "session"},
            http("its events", A + "/{sockinbox}/events/search"),
        ],
    },
    {
        # Message authors (MessageEvent.author): the signed-in member who
        # sends a message, from their token, or the outside person an agent
        # (subject member:agent:...) names in X-OpenHands-On-Behalf-Of
        # (access.with_on_behalf_of, on every /api route). Each write is
        # logged with the person it was for.
        "name": "message authors: members, and an agent posting for an outside person",
        "config": {"auth": True},
        "llm": [
            completion("Hello, QA Member.", 1),
            completion("Hello, Dana.", 2),
            completion("Hello from the socket.", 3),
        ],
        "steps": [
            {**create("a member creates it with a message", "authors", "Hi there."), "token": {"name": "QA Member"}},
            wait("authors"),
            {**http("a member without a name, no run", A + "/{authors}/events", "POST", message("No name on my token.", run=False)), "token": {"sub": "github:2"}},
            {
                **http("an agent for an outside person, with run", A + "/{authors}/events", "POST", message("Hi from Slack."), async_=True),
                "token": {"sub": "member:agent:bridge", "name": "Slack bridge"},
                "headers": {"X-OpenHands-On-Behalf-Of": "id=slack%3AU123&name=Dana"},
            },
            wait("authors"),
            {
                **http("a member may not post for someone", A + "/{authors}/events", "POST", message("Not mine to send.", run=False)),
                "token": {"name": "QA Member"},
                "headers": {"X-OpenHands-On-Behalf-Of": "id=slack%3AU123&name=Dana"},
            },
            {
                **http("nor a reader, even on a read route", A + "/{authors}/events/count"),
                "token": {"scope": "api:read"},
                "headers": {"X-OpenHands-On-Behalf-Of": "id=slack%3AU123&name=Dana"},
            },
            {
                **http("nor the session key", A + "/count"),
                "headers": {"X-OpenHands-On-Behalf-Of": "id=slack%3AU123&name=Dana"},
            },
            {
                **http("an agent naming a member: 422", A + "/{authors}/events", "POST", message("x", run=False)),
                "token": {"sub": "member:agent:bridge"},
                "headers": {"X-OpenHands-On-Behalf-Of": "id=member%3Agithub%3A1&name=Dana"},
            },
            {
                **http("an agent naming no one: 422", A + "/{authors}/events", "POST", message("x", run=False)),
                "token": {"sub": "member:agent:bridge"},
                "headers": {"X-OpenHands-On-Behalf-Of": "name=Dana"},
            },
            {
                **http("an agent with a blank name: 422", A + "/{authors}/events", "POST", message("x", run=False)),
                "token": {"sub": "member:agent:bridge"},
                "headers": {"X-OpenHands-On-Behalf-Of": "id=slack%3AU123&name=%20%20"},
            },
            {
                **http("an agent on a read route, for a person", A + "/{authors}/events/count"),
                "token": {"sub": "member:agent:bridge"},
                "headers": {"X-OpenHands-On-Behalf-Of": "id=slack%3AU123&name=Dana%20%C3%85."},
            },
            {"op": "ws_open", "name": "a member's session socket", "socket": "session", "path": "/sockets/session/{authors}", "token": {"name": "QA Member"}},
            {"op": "ws_recv", "name": "session sync", "socket": "session"},
            {
                "op": "ws_send",
                "name": "a message on it",
                "socket": "session",
                "async": True,
                "text": json.dumps({"role": "user", "content": [{"type": "text", "text": "From my socket."}]}),
            },
            wait("authors"),
            {"op": "ws_recv", "name": "the run on the socket", "socket": "session"},
            {"op": "ws_close", "name": "close session", "socket": "session"},
            http("its events", A + "/{authors}/events/search"),
            {"op": "auth_log", "name": "the write log"},
        ],
    },
    {
        # Messages parked while the step's command holds the state lock keep
        # their authors when the step saves them: a member's on the session
        # socket, and an agent's for an outside person over HTTP.
        "name": "authored messages parked while a tool runs",
        "config": {"auth": True},
        "llm": [
            tool_reply([terminal("call_authpark_1", "sleep 5 && echo slept", timeout=12)], 1),
            completion("Read both notes.", 2, 1500, 10),
        ],
        "steps": [
            {**create("a member creates it with a message", "authpark", "Sleep a bit."), "token": {"name": "QA Member"}},
            {"op": "sleep", "name": "the command is running", "seconds": 1.5},
            {"op": "ws_open", "name": "another member's session socket", "socket": "session", "path": "/sockets/session/{authpark}?after_seq=-1", "token": {"sub": "github:3", "name": "Socket Member"}},
            {
                "op": "ws_send",
                "name": "a note on the socket while the command runs",
                "socket": "session",
                "text": json.dumps({"role": "user", "content": [{"type": "text", "text": "A note from the socket."}]}),
            },
            {"op": "sleep", "name": "the socket's note is parked first", "seconds": 0.5},
            {
                **http("a note for an outside person while the command runs: parked", A + "/{authpark}/events", "POST", message("A note from Slack.", run=False), quick=True),
                "token": {"sub": "member:agent:bridge", "name": "Slack bridge"},
                "headers": {"X-OpenHands-On-Behalf-Of": "id=slack%3AU123&name=Dana"},
            },
            wait("authpark"),
            {"op": "ws_close", "name": "close the socket", "socket": "session"},
            {"op": "ws_open", "name": "reconnect from the start", "socket": "again", "path": "/sockets/session/{authpark}?after_seq=-1"},
            {"op": "ws_recv", "name": "the replay, with both authors", "socket": "again"},
            {"op": "ws_close", "name": "close it", "socket": "again"},
            http("its events", A + "/{authpark}/events/search"),
        ],
    },
    {
        # Confirmation mode (AlwaysConfirm): the step's actions wait for the
        # user (waiting_for_confirmation, the run ends); accepting runs them,
        # then the run goes on. A single finish never waits.
        "name": "confirmation: always confirm, then accept",
        "llm": [
            tool_reply([editor("call_conf_1", "view", "{root}/ws/confirm")], 1),
            tool_reply([call("call_conf_2", "finish", {"message": "Viewed it."})], 2),
        ],
        "steps": [
            create("create, always confirm", "confirm", "Look at the folder.", tools=["file_editor"], confirmation_policy={"kind": "AlwaysConfirm"}),
            wait("confirm"),
            http("waiting for confirmation", A + "/{confirm}"),
            http("the actions wait", A + "/{confirm}/events/search"),
            http("accept", A + "/{confirm}/events/respond_to_confirmation", "POST", {"accept": True}, async_=True),
            wait("confirm"),
            http("accept again: nothing waits, a success", A + "/{confirm}/events/respond_to_confirmation", "POST", {"accept": True}, async_=True),
            wait("confirm"),
            http("its events", A + "/{confirm}/events/search"),
        ],
    },
    {
        # The run capacity (max_concurrent_runs 1): while one conversation's
        # run holds the slot, accepting a waiting step, /run, a message with
        # run (saved, then 429), a socket message and a create are refused;
        # once the slot is free, accepting runs.
        "name": "run capacity: a full server refuses new runs",
        "config": {"max_concurrent_runs": 1},
        "llm": [
            tool_reply([editor("call_cap_1", "view", "{root}/ws/capwait")], 1),
            gated(completion("Done here.", 2)),
            completion("Seen it.", 3),
        ],
        "steps": [
            create("create, always confirm", "capwait", "Look at the folder.", tools=["file_editor"], confirmation_policy={"kind": "AlwaysConfirm"}),
            wait("capwait"),
            create("create another, its run holds the slot", "capbusy", "Say done."),
            {"op": "sleep", "name": "the call is in flight", "seconds": 1.0, "async": True},
            http("accept: no free slot", A + "/{capwait}/events/respond_to_confirmation", "POST", {"accept": True}, async_=True),
            http("run: no free slot", A + "/{capwait}/run", "POST", async_=True),
            http("a message, run: saved, no free slot", A + "/{capwait}/events", "POST", message("Any news?"), async_=True),
            {"op": "ws_open", "name": "events socket", "socket": "events", "path": "/sockets/events/{capwait}", "async": True},
            {"op": "ws_recv", "name": "snapshot", "socket": "events", "async": True},
            {"op": "ws_send", "name": "a socket message", "socket": "events", "text": json.dumps({"role": "user", "content": [{"type": "text", "text": "Hello?"}]}), "async": True},
            {"op": "ws_recv", "name": "the refusal", "socket": "events", "async": True},
            {"op": "ws_close", "name": "close events", "socket": "events", "async": True},
            http("a third conversation: no free slot", A, "POST", {"conversation_id": "{dashed:capnone}", "workspace": {"working_dir": "{root}/ws/capnone"}, "agent_settings": {"llm": llm()}, "autotitle": False}, async_=True),
            {"op": "release", "name": "the busy run's answer comes", "async": True},
            wait("capbusy"),
            http("accept: the slot is free", A + "/{capwait}/events/respond_to_confirmation", "POST", {"accept": True}, async_=True),
            wait("capwait"),
            http("its events", A + "/{capwait}/events/search"),
            http("no third conversation", A + "/{capnone}"),
        ],
    },
    {
        # A message with run during a run, on a full server (capacity 1):
        # the finishing run hands its slot to the run it starts for the
        # message, which makes the second model call.
        "name": "run capacity: a follow-up run takes the slot over",
        "config": {"max_concurrent_runs": 1},
        "llm": [gated(completion("First answer.", 1)), completion("Second answer.", 2)],
        "steps": [
            create("create, one iteration a run", "caprerun", "First question.", max_iterations=1),
            {"op": "sleep", "name": "the call is in flight", "seconds": 1.0, "async": True},
            http("a second message, run", A + "/{caprerun}/events", "POST", message("Second question."), async_=True),
            {"op": "release", "name": "the first answer comes", "async": True},
            {"op": "sleep", "name": "the follow-up run", "seconds": 2.0, "async": True},
            wait("caprerun"),
            http("its events", A + "/{caprerun}/events/search"),
        ],
    },
    {
        # POST security_analyzer: set, cleared (null), refused bodies; each
        # change a state update. A run under the LLM analyzer reads it.
        "name": "confirmation: setting the security analyzer",
        "llm": [
            tool_reply([editor("call_san_1", "view", "{root}/ws/analyzer", security_risk="HIGH")], 1),
        ],
        "steps": [
            create("create, confirm risky", "analyzer", None, tools=["file_editor"], confirmation_policy={"kind": "ConfirmRisky"}),
            http("the LLM analyzer", A + "/{analyzer}/security_analyzer", "POST", {"security_analyzer": {"kind": "LLMSecurityAnalyzer"}}),
            http("the same again", A + "/{analyzer}/security_analyzer", "POST", {"security_analyzer": {"kind": "LLMSecurityAnalyzer"}}),
            http("set", A + "/{analyzer}"),
            http("none", A + "/{analyzer}/security_analyzer", "POST", {"security_analyzer": None}),
            http("cleared", A + "/{analyzer}"),
            http("an unknown kind", A + "/{analyzer}/security_analyzer", "POST", {"security_analyzer": {"kind": "Nope"}}),
            http("no field", A + "/{analyzer}/security_analyzer", "POST", {}),
            http("an unknown conversation", A + "/0b3c4d5e-6f70-4192-a3b4-c5d6e7f80910/security_analyzer", "POST", {"security_analyzer": None}),
            http("a bad id and body", A + "/nope/security_analyzer", "POST", {"security_analyzer": 3}),
            http("the LLM analyzer again", A + "/{analyzer}/security_analyzer", "POST", {"security_analyzer": {"kind": "LLMSecurityAnalyzer"}}),
            http("a message, run: a HIGH risk waits", A + "/{analyzer}/events", "POST", message("Look at the folder."), async_=True),
            wait("analyzer"),
            http("waiting", A + "/{analyzer}"),
            http("its events", A + "/{analyzer}/events/search"),
            {"op": "restart", "name": "a restart"},
            http("its events, read from disk", A + "/{analyzer}/events/search"),
        ],
    },
    {
        # _EventSubscriber: an event (not a state update) moves the loaded
        # conversation's updated_at in memory, which detail, batch and
        # search read; meta.json gets it when the conversation closes.
        "name": "updated_at follows a conversation's events",
        "llm": [],
        "steps": [
            create("create the first", "actfirst", None),
            {"op": "sleep", "name": "a moment", "seconds": 0.2},
            create("create the second", "actsecond", None),
            {"op": "sleep", "name": "a moment", "seconds": 0.2},
            http("a message to the first, no run", A + "/{actfirst}/events", "POST", message("Just a note.", run=False)),
            http("newest first: the first", A + "/search?sort_order=UPDATED_AT_DESC"),
            http("oldest first", A + "/search?sort_order=UPDATED_AT"),
            {"op": "restart", "name": "a restart"},
            http("after a restart: still the first", A + "/search?sort_order=UPDATED_AT_DESC"),
        ],
    },
    {
        # EventService.start reapplies the stored (meta.json) policy: a
        # policy set over the API lasts until the conversation wakes cold.
        "name": "confirmation: the policy after a restart",
        "config": {"secret_key": "actor-box-qa-restart-key"},
        "llm": [
            tool_reply([editor("call_rst_1", "view", "{root}/ws/restart")], 1),
        ],
        "steps": [
            create("create, always confirm", "restart", None, tools=["file_editor"], confirmation_policy={"kind": "AlwaysConfirm"}),
            http("never confirm", A + "/{restart}/confirmation_policy", "POST", {"policy": {"kind": "NeverConfirm"}}),
            http("the policy set", A + "/{restart}"),
            {"op": "restart", "name": "a restart"},
            http("a message, run: the stored policy is back", A + "/{restart}/events", "POST", message("Look at the folder."), async_=True),
            wait("restart"),
            http("waiting again", A + "/{restart}"),
            http("its events", A + "/{restart}/events/search"),
            http("a refused body for an unknown conversation: 404 first", A + "/0b3c4d5e-6f70-4192-a3b4-c5d6e7f80910/events/respond_to_confirmation", "POST", {"reason": "no accept"}),
            http("a refused policy for an unknown conversation: 422 first", A + "/0b3c4d5e-6f70-4192-a3b4-c5d6e7f80910/confirmation_policy", "POST", {"policy": {"kind": "Nope"}}),
        ],
    },
    {
        # Rejecting: each pending action gets a UserRejectObservation with the
        # reason, the conversation is idle; the next message's run reads it.
        "name": "confirmation: reject, then a message",
        "llm": [
            tool_reply([editor("call_rej_1", "view", "{root}/ws/reject"), editor("call_rej_2", "view", "{root}/ws")], 1),
            completion("Understood, I will not look.", 2),
        ],
        "steps": [
            create("create, always confirm", "reject", "Look at the folders.", tools=["file_editor"], confirmation_policy={"kind": "AlwaysConfirm"}),
            wait("reject"),
            http("reject with a reason", A + "/{reject}/events/respond_to_confirmation", "POST", {"accept": False, "reason": "Not now."}),
            http("idle", A + "/{reject}"),
            http("reject again: nothing pending", A + "/{reject}/events/respond_to_confirmation", "POST", {"accept": False}),
            http("a refused body", A + "/{reject}/events/respond_to_confirmation", "POST", {"reason": "no accept"}),
            http("an unknown conversation", A + "/0b3c4d5e-6f70-4192-a3b4-c5d6e7f80910/events/respond_to_confirmation", "POST", {"accept": True}),
            http("the policy of an unknown conversation", A + "/0b3c4d5e-6f70-4192-a3b4-c5d6e7f80910/confirmation_policy", "POST", {"policy": {"kind": "NeverConfirm"}}),
            http("a policy and a bad id", A + "/not-a-uuid/confirmation_policy", "POST", {"policy": {"kind": "Nope"}}),
            http("a message, run", A + "/{reject}/events", "POST", message("Fine, carry on."), async_=True),
            wait("reject"),
            http("its events", A + "/{reject}/events/search"),
        ],
    },
    {
        # ConfirmRisky with the LLM analyzer: the model's security_risk is
        # the action's risk (read-only tools stay UNKNOWN), a
        # SecurityAnalysisEvent records the verdict, and only a HIGH (or
        # UNKNOWN) risk waits. An invalid risk is the call's error.
        "name": "confirmation: risky actions, the LLM analyzer",
        # Five calls, each stats update racing the step for the lock.
        "attempts": int(os.environ.get("QA_ATTEMPTS", 60)),
        "llm": [
            tool_reply([editor("call_risk_1", "view", "{root}/ws/risky", security_risk="LOW")], 1),
            tool_reply([editor("call_risk_2", "view", "{root}/ws/risky", security_risk="EXTREME")], 2),
            tool_reply([call("call_risk_3", "think", {"thought": "Read-only.", "security_risk": "HIGH"}), editor("call_risk_4", "view", "{root}/ws", security_risk="MEDIUM")], 3),
            tool_reply([editor("call_risk_5", "view", "{root}/ws", security_risk="HIGH")], 4),
            completion("Done.", 5),
        ],
        "steps": [
            create(
                "create, confirm risky",
                "risky",
                "Look around.",
                tools=["file_editor", "think"],
                confirmation_policy={"kind": "ConfirmRisky", "threshold": "HIGH", "confirm_unknown": True},
                security_analyzer={"kind": "LLMSecurityAnalyzer"},
            ),
            wait("risky"),
            http("waiting on the HIGH risk", A + "/{risky}"),
            http("never confirm from now on", A + "/{risky}/confirmation_policy", "POST", {"policy": {"kind": "NeverConfirm"}}),
            http("a refused policy", A + "/{risky}/confirmation_policy", "POST", {"policy": {"kind": "ConfirmRisky", "threshold": "UNKNOWN"}}),
            http("still waiting", A + "/{risky}"),
            http("accept", A + "/{risky}/events/respond_to_confirmation", "POST", {"accept": True}, async_=True),
            wait("risky"),
            http("its events", A + "/{risky}/events/search"),
        ],
    },
    {
        # An outside person's message (X-OpenHands-On-Behalf-Of) never
        # approves a waiting step: with run it is saved and answered 409.
        # A member's message with run approves it.
        "name": "confirmation: an outside person's message does not approve",
        "config": {"auth": True},
        "llm": [
            tool_reply([editor("call_obo_1", "view", "{root}/ws/obo")], 1),
            completion("Looked, and read both messages.", 2),
        ],
        "steps": [
            {**create("a member creates it, always confirm", "obo", "Look at the folder.", tools=["file_editor"], confirmation_policy={"kind": "AlwaysConfirm"}), "token": {"name": "QA Member"}},
            wait("obo"),
            {
                **http("an outside person's message with run: saved, 409", A + "/{obo}/events", "POST", {**message("Go ahead from Slack."), "message_id": "{dashed:obomsg}"}),
                "token": {"sub": "member:agent:bridge", "name": "Slack bridge"},
                "headers": {"X-OpenHands-On-Behalf-Of": "id=slack%3AU123&name=Dana"},
            },
            {
                **http("sent again: still 409", A + "/{obo}/events", "POST", {**message("Go ahead from Slack."), "message_id": "{dashed:obomsg}"}),
                "token": {"sub": "member:agent:bridge", "name": "Slack bridge"},
                "headers": {"X-OpenHands-On-Behalf-Of": "id=slack%3AU123&name=Dana"},
            },
            {
                **http("without run: saved, a success", A + "/{obo}/events", "POST", message("Just a note.", run=False)),
                "token": {"sub": "member:agent:bridge", "name": "Slack bridge"},
                "headers": {"X-OpenHands-On-Behalf-Of": "id=slack%3AU123&name=Dana"},
            },
            http("still waiting", A + "/{obo}"),
            {**http("the member's message with run approves", A + "/{obo}/events", "POST", message("Yes, go ahead."), async_=True), "token": {"name": "QA Member"}},
            wait("obo"),
            http("its events", A + "/{obo}/events/search"),
        ],
    },
]


# F09: switching a conversation's model. switch_llm with a new usage id, a
# saved profile (and the same profile after an edit), the reasoning effort,
# and the refusals; a switch before the first run and one while a turn is
# in flight.
def plain_create():
    """A conversation whose agent has no condenser."""
    step = create("create with a first message", "switchplain", "A question.")
    step["body"]["agent_settings"]["condenser"] = {"enabled": False}
    return step


SWITCH_SCENARIOS = [
    {
        "name": "switching the model of a conversation",
        "files": {
            "{root}/persist/profiles/broken.json": {"text": "{not json"},
        },
        "llm": [
            completion("First answer.", 1),
            completion("Second answer.", 2),
            completion("From the profile.", 3),
            completion("From the edited profile.", 4),
            completion("With effort.", 5),
        ],
        "steps": [
            create("create with a first message", "switch", "First question."),
            wait("switch"),
            http("switch_llm, a new usage id", A + "/{switch}/switch_llm", "POST", {"llm": llm(usage_id="alt", temperature=0.3)}),
            http("the conversation", A + "/{switch}"),
            http("the state update", A + "/{switch}/events/search?kind=ConversationStateUpdateEvent"),
            http("a message, run", A + "/{switch}/events", "POST", message("Second question."), async_=True),
            wait("switch"),
            http("after the second turn", A + "/{switch}"),
            http("no llm", A + "/{switch}/switch_llm", "POST", {}),
            http("no model", A + "/{switch}/switch_llm", "POST", {"llm": {"usage_id": "x"}}),
            http("a dangling connection", A + "/{switch}/switch_llm", "POST", {"llm": {"model": MODEL, "provider_connection_id": "nope"}}),
            http("an unknown conversation", A + "/0b3c4d5e-6f70-4192-a3b4-c5d6e7f80910/switch_llm", "POST", {"llm": llm()}),
            http("a bad id", A + "/nope/switch_llm", "POST", {"llm": 3}),
            http("still the switched LLM", A + "/{switch}"),
            http("an LLM profile", "/api/profiles/qa-switch", "POST", {"llm": llm(temperature=0.5), "include_secrets": True}),
            http("switch_profile", A + "/{switch}/switch_profile", "POST", {"profile_name": "qa-switch"}),
            http("on the profile", A + "/{switch}"),
            http("a message, run", A + "/{switch}/events", "POST", message("Third question."), async_=True),
            wait("switch"),
            http("the profile edited", "/api/profiles/qa-switch", "POST", {"llm": llm(temperature=0.7), "include_secrets": True}),
            http("switch_profile again", A + "/{switch}/switch_profile", "POST", {"profile_name": "qa-switch"}),
            http("on the edited profile", A + "/{switch}"),
            http("a message, run", A + "/{switch}/events", "POST", message("Fourth question."), async_=True),
            wait("switch"),
            http("an unknown profile", A + "/{switch}/switch_profile", "POST", {"profile_name": "nope"}),
            http("an invalid name", A + "/{switch}/switch_profile", "POST", {"profile_name": "../x"}),
            http("a corrupted profile", A + "/{switch}/switch_profile", "POST", {"profile_name": "broken"}),
            http("no profile_name", A + "/{switch}/switch_profile", "POST", {}),
            http("switch_profile, unknown conversation", A + "/0b3c4d5e-6f70-4192-a3b4-c5d6e7f80910/switch_profile", "POST", {"profile_name": "qa-switch"}),
            http("effort, not supported", A + "/{switch}/switch_reasoning_effort", "POST", {"effort": "high"}),
            http("an LLM that has efforts", A + "/{switch}/switch_llm", "POST", {"llm": llm(usage_id="effort", capability_overrides={"supports_reasoning_effort": True})}),
            http("effort high", A + "/{switch}/switch_reasoning_effort", "POST", {"effort": "high"}),
            http("with the effort", A + "/{switch}"),
            http("an unknown effort", A + "/{switch}/switch_reasoning_effort", "POST", {"effort": "extreme"}),
            http("effort cleared", A + "/{switch}/switch_reasoning_effort", "POST", {"effort": None}),
            http("cleared", A + "/{switch}"),
            http("effort low", A + "/{switch}/switch_reasoning_effort", "POST", {"effort": "low"}),
            http("a message, run", A + "/{switch}/events", "POST", message("Fifth question."), async_=True),
            wait("switch"),
            http("effort, unknown conversation", A + "/0b3c4d5e-6f70-4192-a3b4-c5d6e7f80910/switch_reasoning_effort", "POST", {"effort": "low"}),
            http("its events", A + "/{switch}/events/search"),
            {"op": "restart", "name": "a restart"},
            http("after a restart", A + "/{switch}"),
        ],
    },
    {
        "name": "switching the model before the first run",
        "llm": [completion("Early answer.", 1), completion("Later answer.", 2)],
        "steps": [
            create("create, no message", "switchearly", None),
            http("switch_llm", A + "/{switchearly}/switch_llm", "POST", {"llm": llm(usage_id="early", temperature=0.2)}),
            http("switched", A + "/{switchearly}"),
            http("a message, run", A + "/{switchearly}/events", "POST", message("A question."), async_=True),
            wait("switchearly"),
            http("after the run", A + "/{switchearly}"),
            http("the same LLM again", A + "/{switchearly}/switch_llm", "POST", {"llm": llm(usage_id="early", temperature=0.2)}),
            http("no new state update", A + "/{switchearly}/events/search?kind=ConversationStateUpdateEvent"),
            http("the early usage id, another config", A + "/{switchearly}/switch_llm", "POST", {"llm": llm(usage_id="early", temperature=0.6)}),
            http("its usage shows", A + "/{switchearly}"),
            http("a message, run", A + "/{switchearly}/events", "POST", message("Another question."), async_=True),
            wait("switchearly"),
            http("after the second run", A + "/{switchearly}"),
            http("a null llm", A + "/{switchearly}/switch_llm", "POST", {"llm": None}),
            http("a null profile_name", A + "/{switchearly}/switch_profile", "POST", {"profile_name": None}),
            http("its events", A + "/{switchearly}/events/search"),
        ],
    },
    {
        "name": "switching the model while a turn is in flight",
        "llm": [
            gated(tool_reply([call("call_sw_1", "think", {"thought": "Considering."})], 1)),
            completion("After the switch.", 2),
        ],
        "steps": [
            create("create with a first message", "switchrun", "Think first.", tools=["think"]),
            {"op": "sleep", "name": "the call is in flight", "seconds": 1.0, "async": True},
            http("switch_llm during the call", A + "/{switchrun}/switch_llm", "POST", {"llm": llm(usage_id="mid", temperature=0.4)}, async_=True),
            {"op": "sleep", "name": "a moment", "seconds": 0.5, "async": True},
            {"op": "release", "name": "the first answer comes", "async": True},
            wait("switchrun"),
            http("after the run", A + "/{switchrun}"),
            http("its events", A + "/{switchrun}/events/search"),
        ],
    },
    {
        "name": "reposting the model of a conversation without a condenser",
        "llm": [completion("An answer.", 1)],
        "steps": [
            plain_create(),
            wait("switchplain"),
            http("the same LLM", A + "/{switchplain}/switch_llm", "POST", {"llm": llm()}),
            http("no state update", A + "/{switchplain}/events/search?kind=ConversationStateUpdateEvent"),
            http("unchanged", A + "/{switchplain}"),
        ],
    },
    {
        "name": "reposting the model between turns, then another model under its usage id",
        "llm": [completion("One.", 1), completion("Two.", 2), completion("Three.", 3)],
        "steps": [
            create("create with a first message", "switchsame", "First."),
            wait("switchsame"),
            http("the same LLM after a turn", A + "/{switchsame}/switch_llm", "POST", {"llm": llm()}),
            http("one state update", A + "/{switchsame}/events/search?kind=ConversationStateUpdateEvent"),
            http("a message, run", A + "/{switchsame}/events", "POST", message("Second."), async_=True),
            wait("switchsame"),
            http("the same LLM after another turn", A + "/{switchsame}/switch_llm", "POST", {"llm": llm()}),
            http("no further agent update", A + "/{switchsame}/events/search?kind=ConversationStateUpdateEvent"),
            http("another model, the same usage id", A + "/{switchsame}/switch_llm", "POST", {"llm": llm(model="openai/fake-model-b")}),
            http("a message, run", A + "/{switchsame}/events", "POST", message("Third."), async_=True),
            wait("switchsame"),
            http("each call under its model", A + "/{switchsame}"),
        ],
    },
    {
        "name": "switching to another model under its usage id while a turn is in flight",
        "llm": [
            gated(tool_reply([call("call_sm_1", "think", {"thought": "Considering."})], 1)),
            completion("From B.", 2),
            completion("B again.", 3),
        ],
        "steps": [
            create("create with a first message", "switchmid", "Think first.", tools=["think"]),
            {"op": "sleep", "name": "the call is in flight", "seconds": 1.0, "async": True},
            http("model B during the call", A + "/{switchmid}/switch_llm", "POST", {"llm": llm(model="openai/fake-model-b")}, async_=True),
            {"op": "sleep", "name": "a moment", "seconds": 0.5, "async": True},
            {"op": "release", "name": "the first answer comes", "async": True},
            wait("switchmid"),
            http("after the run", A + "/{switchmid}"),
            http("model B again", A + "/{switchmid}/switch_llm", "POST", {"llm": llm(model="openai/fake-model-b")}),
            http("its state updates", A + "/{switchmid}/events/search?kind=ConversationStateUpdateEvent"),
            http("a message, run", A + "/{switchmid}/events", "POST", message("Again."), async_=True),
            wait("switchmid"),
            http("after the second run", A + "/{switchmid}"),
        ],
    },
    {
        "name": "reposting a model switched in mid-call before its first call",
        "llm": [gated(completion("From A.", 1)), completion("From B.", 2)],
        "steps": [
            create("create with a first message", "switchlate", "A question."),
            {"op": "sleep", "name": "the call is in flight", "seconds": 1.0, "async": True},
            http("model B during the call", A + "/{switchlate}/switch_llm", "POST", {"llm": llm(model="openai/fake-model-b")}, async_=True),
            {"op": "sleep", "name": "a moment", "seconds": 0.5, "async": True},
            {"op": "release", "name": "A answers", "async": True},
            wait("switchlate"),
            http("model B again", A + "/{switchlate}/switch_llm", "POST", {"llm": llm(model="openai/fake-model-b")}),
            http("its state updates", A + "/{switchlate}/events/search?kind=ConversationStateUpdateEvent"),
            http("a message, run", A + "/{switchlate}/events", "POST", message("Again."), async_=True),
            wait("switchlate"),
            http("after the second run", A + "/{switchlate}"),
        ],
    },
]


R = A + "/{router}/model_router"

ROUTER_SCENARIOS = [
    {
        "name": "the model router of a conversation",
        "files": {
            "{root}/persist/profiles/broken.json": {"text": "{not json"},
        },
        "llm": [
            completion("First answer.", 1),
            completion("From the route.", 2),
            completion("Back to the first route.", 3),
            completion("With effort.", 4),
        ],
        "steps": [
            create("create with a first message", "router", "First question."),
            wait("router"),
            http("no router yet", R),
            http("selection, no router", R, "PATCH", {"selection": {"mode": "auto"}}),
            http("a route profile", "/api/profiles/qa-route", "POST", {"llm": llm(model="openai/fake-model-b", temperature=0.5), "include_secrets": True}),
            http("add the profile as a route", R + "/routes", "POST", {"profile_name": "qa-route"}),
            http("the conversation", A + "/{router}"),
            http("its state updates", A + "/{router}/events/search?kind=ConversationStateUpdateEvent"),
            http("the route again", R + "/routes", "POST", {"profile_name": "qa-route"}),
            http("an empty route name", R + "/routes", "POST", {"profile_name": "qa-route", "route_name": ""}),
            http("an unknown profile", R + "/routes", "POST", {"profile_name": "nope"}),
            http("an invalid profile name", R + "/routes", "POST", {"profile_name": "../x"}),
            http("a corrupted profile", R + "/routes", "POST", {"profile_name": "broken"}),
            http("no profile_name", R + "/routes", "POST", {}),
            http("pin the route", R, "PATCH", {"selection": {"mode": "manual", "manual_route_name": "qa-route"}}),
            http("pinned", R),
            http("a message, run", A + "/{router}/events", "POST", message("Second question."), async_=True),
            wait("router"),
            http("after the routed turn", A + "/{router}"),
            http("an unknown route", R, "PATCH", {"selection": {"mode": "manual", "manual_route_name": "nope"}}),
            http("manual without a route", R, "PATCH", {"selection": {"mode": "manual"}}),
            http("auto with a route", R, "PATCH", {"selection": {"mode": "auto", "manual_route_name": "default"}}),
            http("no selection", R, "PATCH", {}),
            http("back to auto", R, "PATCH", {"selection": {"mode": "auto"}}),
            http("auto again", R, "PATCH", {"selection": {"mode": "auto"}}),
            http("effort, not pinned", A + "/{router}/switch_reasoning_effort", "POST", {"effort": "high"}),
            http("a message, run", A + "/{router}/events", "POST", message("Third question."), async_=True),
            wait("router"),
            http("after the auto turn", R),
            http("a route with efforts", "/api/profiles/qa-effort", "POST", {"llm": llm(model="openai/fake-model-c", capability_overrides={"supports_reasoning_effort": True}), "include_secrets": True}),
            http("add it under another name", R + "/routes", "POST", {"profile_name": "qa-effort", "route_name": "thinker"}),
            http("pin it", R, "PATCH", {"selection": {"mode": "manual", "manual_route_name": "thinker"}}),
            http("effort high", A + "/{router}/switch_reasoning_effort", "POST", {"effort": "high"}),
            http("an unknown effort", A + "/{router}/switch_reasoning_effort", "POST", {"effort": "extreme"}),
            http("with the effort", A + "/{router}"),
            http("a message, run", A + "/{router}/events", "POST", message("Fourth question."), async_=True),
            wait("router"),
            http("unknown conversation", A + "/0b3c4d5e-6f70-4192-a3b4-c5d6e7f80910/model_router"),
            http("unknown conversation, a route", A + "/0b3c4d5e-6f70-4192-a3b4-c5d6e7f80910/model_router/routes", "POST", {"profile_name": "qa-route"}),
            http("unknown conversation, selection", A + "/0b3c4d5e-6f70-4192-a3b4-c5d6e7f80910/model_router", "PATCH", {"selection": {"mode": "auto"}}),
            http("a bad id", A + "/nope/model_router"),
            http("its events", A + "/{router}/events/search"),
            {"op": "restart", "name": "a restart"},
            http("after a restart", R),
            http("the conversation after a restart", A + "/{router}"),
        ],
    },
    {
        "name": "the model router when switching the model",
        "llm": [completion("Plain again.", 1)],
        "steps": [
            create("create, no message", "routerread", None),
            http("a route profile", "/api/profiles/qa-route2", "POST", {"llm": llm(model="openai/fake-model-b"), "include_secrets": True}),
            http("add it", A + "/{routerread}/model_router/routes", "POST", {"profile_name": "qa-route2", "base_route_name": "main"}),
            http("routed", A + "/{routerread}/model_router"),
            http("switch_llm replaces the router", A + "/{routerread}/switch_llm", "POST", {"llm": llm(usage_id="plain", temperature=0.3)}),
            http("no router", A + "/{routerread}/model_router"),
            http("a message, run", A + "/{routerread}/events", "POST", message("A question."), async_=True),
            wait("routerread"),
            http("after the run", A + "/{routerread}"),
        ],
    },
    {
        # Canvas's composer: "Add LLM Profile" saves a profile, adds it as a
        # route and pins it; "Add secret" posts LookupSecrets by name.
        "name": "adding a profile and secrets from the composer",
        "llm": [completion("First answer.", 1), completion("From the added profile.", 2)],
        "steps": [
            create("create with a first message", "composer", "First question."),
            wait("composer"),
            http("save a profile", "/api/profiles/qa-composer", "POST", {"llm": llm(model="openai/fake-model-b"), "include_secrets": True}),
            http("the router", A + "/{composer}/model_router"),
            http("add it as a route", A + "/{composer}/model_router/routes", "POST", {"profile_name": "qa-composer", "route_name": "qa-composer"}),
            http("pin it", A + "/{composer}/model_router", "PATCH", {"selection": {"mode": "manual", "manual_route_name": "qa-composer"}}),
            http("a saved secret", "/api/settings/secrets", "PUT", {"name": "QA_TOKEN", "value": "qa-token-value", "description": "A QA token"}),
            http("add secrets", A + "/{composer}/secrets", "POST", {"secrets": {
                "QA_TOKEN": {"kind": "LookupSecret", "url": "/api/settings/secrets/QA_TOKEN", "description": "A QA token"},
                "PLAIN": "plain-value",
                "WRAPPED": {"value": "wrapped-value"},
            }}),
            http("the conversation", A + "/{composer}"),
            http("its state updates", A + "/{composer}/events/search?kind=ConversationStateUpdateEvent"),
            http("a message, run", A + "/{composer}/events", "POST", message("Second question."), async_=True),
            wait("composer"),
            http("after the turn", A + "/{composer}"),
            http("secrets not an object", A + "/{composer}/secrets", "POST", {"secrets": 3}),
            http("a bad secret", A + "/{composer}/secrets", "POST", {"secrets": {"X": 3}}),
            http("no secrets", A + "/{composer}/secrets", "POST", {}),
            http("secrets, unknown conversation", A + "/0b3c4d5e-6f70-4192-a3b4-c5d6e7f80910/secrets", "POST", {"secrets": {}}),
            http("an empty router table", A, "POST", {"conversation_id": "{dashed:composer2}", "workspace": {"working_dir": "{root}/ws/composer2"}, "agent": {"kind": "Agent", "llm": {"router_name": "base_router", "llms_for_routing": {}}}}),
            {"op": "restart", "name": "a restart"},
            http("after a restart", A + "/{composer}"),
        ],
    },
]


MCP_ADD_SCENARIOS = [
    {
        # Canvas's composer "Add MCP" on a started conversation.
        "name": "adding an MCP server to a started conversation",
        "files": MCP_SERVER,
        "config": {"secret_key": "actor-box-qa-restart-key"},
        "llm": [
            completion("Hello.", 1),
            tool_reply([call("call_echo_1", "qa-add_echo", {"text": "added"})], 2),
            completion("Done.", 3, 1200, 10),
            tool_reply([call("call_echo_2", "qa-add_echo", {"text": "again"})], 4, prompt=1300),
            completion("Done again.", 5, 1400, 10),
        ],
        "steps": [
            create("create with a first message", "mcpadd", "First."),
            wait("mcpadd"),
            http("add a server", A + "/{mcpadd}/mcp", "POST", {"mcp_servers": {"qa-add": MCP_TST}}),
            http("the conversation", A + "/{mcpadd}"),
            http("its state updates", A + "/{mcpadd}/events/search?kind=ConversationStateUpdateEvent"),
            http("the same name", A + "/{mcpadd}/mcp", "POST", {"mcp_servers": {"qa-add": MCP_TST}}),
            http("an SSE server", A + "/{mcpadd}/mcp", "POST", {"mcp_servers": {"old": {"url": "http://127.0.0.1:9/sse", "transport": "sse"}}}),
            http("no command or url", A + "/{mcpadd}/mcp", "POST", {"mcp_servers": {"x": {}}}),
            http("an unknown field", A + "/{mcpadd}/mcp", "POST", {"mcp_servers": {"x": {**MCP_TST, "nope": 1}}}),
            http("servers not an object", A + "/{mcpadd}/mcp", "POST", {"mcp_servers": 3}),
            http("a missing command", A + "/{mcpadd}/mcp", "POST", {"mcp_servers": {"bad": {"command": "{root}/mcp/missing"}}}),
            http("a command that exits", A + "/{mcpadd}/mcp", "POST", {"mcp_servers": {"gone": {"command": "true"}}}),
            http("a disabled server", A + "/{mcpadd}/mcp", "POST", {"mcp_servers": {"off": {**MCP_TST, "enabled": False}}}),
            http("no servers", A + "/{mcpadd}/mcp", "POST", {}),
            http("after the refusals", A + "/{mcpadd}"),
            http("a message, run", A + "/{mcpadd}/events", "POST", message("Echo."), async_=True),
            wait("mcpadd"),
            http("unknown conversation", A + "/0b3c4d5e-6f70-4192-a3b4-c5d6e7f80910/mcp", "POST", {"mcp_servers": {}}),
            http("a bad id", A + "/nope/mcp", "POST", {"mcp_servers": {}}),
            http("its events", A + "/{mcpadd}/events/search?limit=100"),
            {"op": "restart", "name": "a restart"},
            http("after a restart", A + "/{mcpadd}"),
            http("a message after the restart", A + "/{mcpadd}/events", "POST", message("Echo again."), async_=True),
            wait("mcpadd"),
            http("its events after the restart", A + "/{mcpadd}/events/search?limit=100&sort_order=TIMESTAMP_DESC"),
        ],
    },
    {
        "name": "an added MCP server whose tool name is taken",
        "files": MCP_SERVER,
        "llm": [completion("Hello.", 1), completion("Still here.", 2)],
        "steps": [
            create(
                "create with a client tool",
                "mcpdup",
                "First.",
                client_tools=[{"name": "qa-dup_echo", "description": "Echo on the client."}],
            ),
            wait("mcpdup"),
            http("a server with that tool", A + "/{mcpdup}/mcp", "POST", {"mcp_servers": {"qa-dup": MCP_TST}}),
            http("the conversation", A + "/{mcpdup}"),
            http("a message, run", A + "/{mcpdup}/events", "POST", message("Again."), async_=True),
            wait("mcpdup"),
            http("its events", A + "/{mcpdup}/events/search?limit=100"),
        ],
    },
    {
        "name": "adding an MCP server before the first message",
        "files": MCP_SERVER,
        "llm": [
            tool_reply([call("call_echo_1", "tst_echo", {"text": "configured"})], 1),
            completion("Done.", 2, 1200, 10),
            tool_reply([call("call_echo_2", "broken_echo", {"text": "retried"})], 3, prompt=1300),
            completion("Done again.", 4, 1400, 10),
        ],
        "steps": [
            create(
                "create with a server that does not start",
                "mcppre",
                None,
                agent_settings={"llm": llm(), "mcp_config": {"broken": {"command": "{root}/mcp/missing"}}},
            ),
            http("the configured name", A + "/{mcppre}/mcp", "POST", {"mcp_servers": {"broken": MCP_TST}}),
            http("add a server", A + "/{mcppre}/mcp", "POST", {"mcp_servers": {"tst": MCP_TST}}),
            http("the conversation", A + "/{mcppre}"),
            http("its events", A + "/{mcppre}/events/search"),
            http("a message, run", A + "/{mcppre}/events", "POST", message("Echo."), async_=True),
            wait("mcppre"),
            http("retry the failed server", A + "/{mcppre}/mcp", "POST", {"mcp_servers": {"broken": MCP_TST}}),
            http("after the retry", A + "/{mcppre}"),
            http("a message, run", A + "/{mcppre}/events", "POST", message("Echo the retried one."), async_=True),
            wait("mcppre"),
            http("its events after the turns", A + "/{mcppre}/events/search?limit=100"),
        ],
    },
]


def cond_agent(conv, condenser, message=None, **extra):
    """A create with an agent body (its condenser smaller than the settings allow)."""
    body = {
        "conversation_id": "{dashed:" + conv + "}",
        "workspace": {"working_dir": "{root}/ws/" + conv},
        "agent": {"kind": "Agent", "llm": llm(), "tools": [], "condenser": condenser},
        "autotitle": False,
        **extra,
    }
    if message is not None:
        body["initial_message"] = {"role": "user", "content": [{"type": "text", "text": message}]}
    return http("create " + conv, A, "POST", body, async_=message is not None)


SUMMARIZING = {"kind": "LLMSummarizingCondenser", "llm": llm(usage_id="condenser"), "max_size": 6, "keep_first": 1}
OVERFLOW = {
    "status": 400,
    "json": {
        "error": {
            "message": "This model's maximum context length is 8192 tokens. However, your messages resulted in 9100 tokens. Please reduce the length of the messages.",
            "type": "invalid_request_error",
            "param": "messages",
            "code": "context_length_exceeded",
        }
    },
}
CONDENSER_SCENARIOS = [
    {
        "name": "a condenser summarizing the oldest turns",
        "llm": [
            completion("One.", 1),
            completion("Two.", 2),
            completion("Three.", 3),
            completion("Summary of the first turns.", 4),
            completion("Four.", 5),
            completion("Five.", 6),
        ],
        "steps": [
            cond_agent("condense", SUMMARIZING, "First."),
            wait("condense"),
            http("a message, run", A + "/{condense}/events", "POST", message("Second."), async_=True),
            wait("condense"),
            http("a message, run", A + "/{condense}/events", "POST", message("Third."), async_=True),
            wait("condense"),
            http("a message, run", A + "/{condense}/events", "POST", message("Fourth."), async_=True),
            wait("condense"),
            http("a message, run", A + "/{condense}/events", "POST", message("Fifth."), async_=True),
            wait("condense"),
            http("its events", A + "/{condense}/events/search?limit=100"),
            http("the conversation", A + "/{condense}"),
        ],
    },
    {
        "name": "compacting a conversation on request",
        "config": {"secret_key": "actor-box-qa-restart-key"},
        "llm": [
            completion("One.", 1),
            completion("Two.", 2),
            completion("Three.", 3),
            completion("A summary on request.", 4),
            completion("Four.", 5),
            completion("A summary after the restart.", 6),
        ],
        "steps": [
            cond_agent("compact", {**SUMMARIZING, "max_size": 240}, "First."),
            wait("compact"),
            http("a message, run", A + "/{compact}/events", "POST", message("Second."), async_=True),
            wait("compact"),
            http("a message, run", A + "/{compact}/events", "POST", message("Third."), async_=True),
            wait("compact"),
            http("condense", A + "/{compact}/condense", "POST", {}),
            http("its events", A + "/{compact}/events/search?limit=100"),
            http("a message, run", A + "/{compact}/events", "POST", message("Fourth."), async_=True),
            wait("compact"),
            http("its events after the turn", A + "/{compact}/events/search?limit=100&sort_order=TIMESTAMP_DESC"),
            cond_agent("nocond", None),
            http("no condenser", A + "/{nocond}/condense", "POST", {}),
            cond_agent("noopcond", {"kind": "NoOpCondenser"}),
            http("a no-op condenser", A + "/{noopcond}/condense", "POST", {}),
            http("unknown conversation", A + "/0b3c4d5e-6f70-4192-a3b4-c5d6e7f80910/condense", "POST", {}),
            http("a bad id", A + "/nope/condense", "POST", {}),
            {"op": "restart", "name": "a restart"},
            http("condense after a restart", A + "/{compact}/condense", "POST", {}),
            http("its events after the restart", A + "/{compact}/events/search?limit=100&sort_order=TIMESTAMP_DESC"),
        ],
    },
    {
        "name": "a condensation after the context window overflows",
        "llm": [
            completion("One.", 1),
            completion("Two.", 2),
            OVERFLOW,
            completion("A summary after the overflow.", 3),
            completion("Three.", 4),
        ],
        "steps": [
            cond_agent("overflow", {**SUMMARIZING, "max_size": 240}, "First."),
            wait("overflow"),
            http("a message, run", A + "/{overflow}/events", "POST", message("Second."), async_=True),
            wait("overflow"),
            http("a message, run", A + "/{overflow}/events", "POST", message("Third."), async_=True),
            wait("overflow"),
            http("its events", A + "/{overflow}/events/search?limit=100"),
        ],
    },
    {
        # max_iterations 1: the fourth turn's step is the condensation, and
        # the run ends there (MaxIterationsReached), without a model call.
        "name": "a condensation at the iteration limit",
        "llm": [
            completion("One.", 1),
            completion("Two.", 2),
            completion("Three.", 3),
            completion("Summary at the limit.", 4),
            completion("Four.", 5),
        ],
        "steps": [
            cond_agent("condlimit", SUMMARIZING, "First.", max_iterations=1),
            wait("condlimit"),
            http("a message, run", A + "/{condlimit}/events", "POST", message("Second."), async_=True),
            wait("condlimit"),
            http("a message, run", A + "/{condlimit}/events", "POST", message("Third."), async_=True),
            wait("condlimit"),
            http("a message, run", A + "/{condlimit}/events", "POST", message("Fourth."), async_=True),
            wait("condlimit"),
            http("its events", A + "/{condlimit}/events/search?limit=100"),
            http("the conversation", A + "/{condlimit}"),
        ],
    },
    {
        # The summary call's first answer has no choices and is retried:
        # both attempts are billed to the condenser.
        "name": "compacting after an empty summary answer",
        "retried": True,
        "llm": [
            completion("One.", 1),
            completion("Two.", 2),
            completion("", 3, 83, 2, choices=False),
            completion("A summary after a retry.", 4, 97, 9),
        ],
        "steps": [
            cond_agent("condretry", {**SUMMARIZING, "max_size": 240}, "First."),
            wait("condretry"),
            http("a message, run", A + "/{condretry}/events", "POST", message("Second."), async_=True),
            wait("condretry"),
            http("condense", A + "/{condretry}/condense", "POST", {}),
            http("its events", A + "/{condretry}/events/search?limit=100"),
            http("the conversation", A + "/{condretry}"),
        ],
    },
    {
        # The summary fails, then the hard reset's one attempt fails another
        # way: the 500 names the first failure (RollingCondenser.condense's
        # `raise e`), with a fresh error id.
        "name": "a manual compaction whose summary and hard reset fail",
        "llm": [
            completion("One.", 1),
            completion("Two.", 2),
            {"status": 400, "json": {"error": {"message": "The first summary failed.", "type": "invalid_request_error"}}},
            {"status": 400, "json": {"error": {"message": "The reset summary failed.", "type": "invalid_request_error"}}},
        ],
        "steps": [
            cond_agent("condfail", {**SUMMARIZING, "max_size": 240, "hard_context_reset_max_retries": 1}, "First."),
            wait("condfail"),
            http("a message, run", A + "/{condfail}/events", "POST", message("Second."), async_=True),
            wait("condfail"),
            http("condense", A + "/{condfail}/condense", "POST", {}),
            http("its events", A + "/{condfail}/events/search?limit=100"),
        ],
    },
    {
        # Without a condenser a context-window error ends the run; its
        # detail keeps LiteLLM's ContextWindowExceededError.
        "name": "a context window overflow without a condenser",
        "llm": [OVERFLOW],
        "steps": [
            cond_agent("nocondwin", None, "First."),
            wait("nocondwin"),
            http("its events", A + "/{nocondwin}/events/search?limit=100"),
            http("the conversation", A + "/{nocondwin}"),
        ],
    },
    {
        # A 400 whose text reads as a rate limit (and as a request to shorten
        # it) is LiteLLM's RateLimitError: retried, then the reply. (The
        # conversation names are reused: NAMES ids stop below c0ffee90.)
        "name": "a rate limit worded as a request to shorten",
        "retried": True,
        "llm": [
            {
                "status": 400,
                "json": {
                    "error": {
                        "message": "Rate limit exceeded for tokens per minute. Please reduce the length of your request or retry later.",
                        "type": "rate_limit_error",
                    }
                },
            },
            completion("After the rate limit.", 1),
        ],
        "steps": [
            cond_agent("nocondwin", None, "First."),
            wait("nocondwin"),
            http("its events", A + "/{nocondwin}/events/search?limit=100"),
        ],
    },
    {
        # Before the first message the view is empty: the hard reset's
        # max() over no events escapes as the 500's exception.
        "name": "compacting before the first message",
        "llm": [],
        "steps": [
            cond_agent("condfail", {**SUMMARIZING, "max_size": 240}),
            http("condense", A + "/{condfail}/condense", "POST", {}),
            http("its events", A + "/{condfail}/events/search?limit=100"),
        ],
    },
    {
        # The same rate limit as a top-level `detail` (no error message):
        # still LiteLLM's RateLimitError, retried; the condenser is not asked.
        "name": "a rate limit in a top-level detail",
        "retried": True,
        "llm": [
            completion("One.", 1),
            completion("Two.", 2),
            {"status": 400, "json": {"detail": "Rate limit exceeded for tokens per minute. Please reduce the length of your request or retry later."}},
            completion("After the rate limit.", 3),
        ],
        "steps": [
            cond_agent("condretry", {**SUMMARIZING, "max_size": 240}, "First."),
            wait("condretry"),
            http("a message, run", A + "/{condretry}/events", "POST", message("Second."), async_=True),
            wait("condretry"),
            http("a message, run", A + "/{condretry}/events", "POST", message("Third."), async_=True),
            wait("condretry"),
            http("its events", A + "/{condretry}/events/search?limit=100"),
        ],
    },
]


# The intelligent interface (experimental `intelligent_ui`): the helper model's
# settings, its test call and suggested replies. The conversations reuse names
# (NAMES ids stop below c0ffee90).
IUI = "/api/settings/intelligent-ui"
HELPER_ERROR = {"status": 400, "json": {"error": {"message": "The helper refused. (request_id: abc123)", "type": "invalid_request_error"}}}

def wait_goal_step(conv):
    return {"op": "wait_goal", "name": f"wait for the goal of {conv}", "conv": conv}


def verdict(score, complete, missing, n):
    return completion(json.dumps({"score": score, "complete": complete, "missing": missing}), n, 500, 30)


# The /goal loop (EventService.start_goal_loop): the objective sent, a run,
# the agent's own LLM judging the transcript, a followup per round.

# The SDK's StuckDetector (stuck_detection on, as every create has it by
# default): the run loop stops a conversation that repeats itself.
STUCK_SCENARIOS = [
    {
        "name": "stuck: the same action and observation four times",
        "llm": [tool_reply([call(f"s0{i}", "think", {"thought": "Check the plan again."})], i) for i in range(1, 5)]
        + [completion("Done.", 5)],
        "steps": [
            create("create", "first", "Plan it.", tools=["think"]),
            wait("first"),
            http("stuck", A + "/{first}"),
            http("resumed: a fresh window", A + "/{first}/run", "POST"),
            wait("first"),
            http("the events", A + "/{first}/events/search?limit=100"),
        ],
    },
    {
        "name": "stuck: a failing call is nudged, then stops the run",
        "llm": [tool_reply([call(f"e0{i}", "think", {"idea": "x"})], i) for i in range(1, 6)],
        "steps": [
            create("create", "first", "Think.", tools=["think"]),
            wait("first"),
            http("the events", A + "/{first}/events/search?limit=100"),
        ],
    },
    {
        "name": "stuck: two actions alternating",
        "llm": [
            tool_reply([call(f"a0{i}", "think", {"thought": "Left." if i % 2 else "Right."})], i)
            for i in range(1, 7)
        ],
        "steps": [
            create("create", "first", "Decide.", tools=["think"]),
            wait("first"),
            http("the events", A + "/{first}/events/search?limit=100"),
        ],
    },
    {
        # Arguments compare as dicts: the key order the model wrote does not
        # make two calls differ.
        "name": "stuck: reordered arguments are the same call",
        "llm": [
            tool_reply([call(f"r0{i}", "nope", '{"a": 1, "b": {"x": 1, "y": 2}}' if i % 2 else '{"b": {"y": 2, "x": 1}, "a": 1}')], i)
            for i in range(1, 6)
        ],
        "steps": [
            create("create", "first", "Try.", tools=["think"]),
            wait("first"),
            http("the events", A + "/{first}/events/search?limit=100"),
        ],
    },
    {
        # True == 1 in Python: a client tool's calls that differ only so are
        # the same action, four times.
        "name": "stuck: true and 1 are the same value",
        "llm": [
            tool_reply([call(f"b0{i}", "qa_panel", {"view": "files", "anything": [True] if i % 2 else [1], "ratio": 1 if i % 2 else 1.0})], i)
            for i in range(1, 5)
        ]
        + [completion("Done.", 5)],
        "steps": [
            create("create", "first", "Show files.", tools=["think"], client_tools=[QA_PANEL]),
            wait("first"),
            http("the events", A + "/{first}/events/search?limit=100"),
        ],
    },
    {
        # The same for a failing call: False == 0.
        "name": "stuck: false and 0 are the same failing call",
        "llm": [tool_reply([call(f"z0{i}", "nope", {"on": False} if i % 2 else {"on": 0})], i) for i in range(1, 6)],
        "steps": [
            create("create", "first", "Try.", tools=["think"]),
            wait("first"),
            http("the events", A + "/{first}/events/search?limit=100"),
        ],
    },
    {
        # A client tool's own `summary` stays in the compared arguments.
        "name": "stuck: a client tool's own summary",
        "llm": [
            tool_reply(
                [call(f"p0{i}", "panel", {"summary": f"Panel {i}", "width": "wide", "height": 1} if i % 2 else {"summary": f"Panel {i}", "width": 1, "height": "tall"})],
                i,
            )
            for i in range(1, 7)
        ]
        + [completion("Done.", 7)],
        "steps": [
            create(
                "create",
                "first",
                "Show panels.",
                tools=["think"],
                client_tools=[
                    {
                        "name": "panel",
                        "description": "Show a panel.",
                        "parameters": {
                            "type": "object",
                            "properties": {"summary": {"type": "string"}, "width": {"type": "integer"}, "height": {"type": "integer"}},
                            "required": ["summary", "width", "height"],
                        },
                    }
                ],
            ),
            wait("first"),
            http("the events", A + "/{first}/events/search?limit=100"),
        ],
    },
    {
        "name": "stuck: detection off",
        "llm": [tool_reply([call(f"o0{i}", "think", {"thought": "Again."})], i) for i in range(1, 6)]
        + [completion("Done.", 6)],
        "steps": [
            create("create", "first", "Loop.", tools=["think"], stuck_detection=False),
            wait("first"),
            http("finished", A + "/{first}"),
        ],
    },
]


# Decision cards (experimental `ask_user`): the agent's `ask_user` call ends
# its turn; POST ask_user/answer saves the tap and runs the agent.
ASK_ON = http("turn decision cards on", "/api/settings/experimental/ask_user", "PATCH", {"enabled": True})
ASK_OFF = http("turn decision cards off", "/api/settings/experimental/ask_user", "PATCH", {"enabled": False})
ASK_ARGS = {
    "summary": "Ask which colour",
    "question": "Pick a colour for the logo?",
    "options": [{"label": "Red", "consequence": "The logo turns red."}, {"label": "Blue"}],
    "recommended": 1,
}
ANSWER = A + "/{first}/ask_user/answer"

ASK_SCENARIOS = [
    {
        "name": "ask_user: a card, then a tap",
        "llm": [tool_reply([call("q01", "ask_user", ASK_ARGS)], 1), completion("Blue it is.", 2)],
        "steps": [
            ASK_ON,
            create("create", "first", "Make a logo.", tools=["think"]),
            wait("first"),
            http("finished, waiting for the answer", A + "/{first}"),
            http("another question's id", ANSWER, "POST", {"ask_id": "not-the-question", "option_index": 0}),
            http("no such option", ANSWER, "POST", {"ask_id": "{ask:first}", "option_index": 2}),
            # Neither option nor text: pydantic's error quotes the random
            # ask id, so ask_user_test.exs checks its wording instead.
            http("a refused body", ANSWER, "POST", {"ask_id": "{ask:first}", "option_index": -1}),
            http("no ask_id", ANSWER, "POST", {"option_index": 0}),
            http("an unknown conversation", A + "/0b3c4d5e-6f70-4192-a3b4-c5d6e7f80910/ask_user/answer", "POST", {"ask_id": "x", "option_index": 0}),
            http("an unknown conversation, a refused body", A + "/0b3c4d5e-6f70-4192-a3b4-c5d6e7f80910/ask_user/answer", "POST", {"option_index": -1}),
            http("not a conversation id", A + "/nope/ask_user/answer", "POST", {"ask_id": "x"}),
            http("tap the second option, with words", ANSWER, "POST", {"ask_id": "{ask:first}", "option_index": 1, "text": "  and make it bold  "}, async_=True),
            wait("first"),
            http("answered: not waiting any more", ANSWER, "POST", {"ask_id": "{ask:first}", "option_index": 0}),
            http("the events", A + "/{first}/events/search?limit=100"),
        ],
    },
    {
        "name": "ask_user: one question per response, and a blank label",
        "llm": [
            tool_reply([call("q02", "ask_user", {**ASK_ARGS, "options": [{"label": " "}, {"label": "Blue"}]})], 1),
            tool_reply(
                [
                    call("q03", "ask_user", ASK_ARGS),
                    call("q04", "ask_user", {**ASK_ARGS, "question": "Pick a font?", "recommended": None}),
                ],
                2,
            ),
            completion("Going with my own pick.", 3),
        ],
        "steps": [
            ASK_ON,
            create("create", "first", "Make a logo.", tools=["think"]),
            wait("first"),
            http("the first question stands", A + "/{first}/events/search?limit=100"),
            http("the user writes instead", A + "/{first}/events", "POST", {"role": "user", "content": [{"type": "text", "text": "Your pick."}], "run": True}, async_=True),
            wait("first"),
            http("the chat answered it", ANSWER, "POST", {"ask_id": "{ask:first}", "text": "Red"}),
            http("the events", A + "/{first}/events/search?limit=100"),
        ],
    },
    {
        # Refused calls (five options; a recommendation past the last
        # option) are validation errors: no card, the agent goes on.
        "name": "ask_user: too many options, a recommendation out of range",
        "llm": [
            tool_reply([call("q10", "ask_user", {**ASK_ARGS, "options": [{"label": l} for l in "ABCDE"]})], 1),
            tool_reply([call("q11", "ask_user", {**ASK_ARGS, "recommended": 2})], 2),
            completion("I will pick myself.", 3),
        ],
        "steps": [
            ASK_ON,
            create("create", "first", "Make a logo.", tools=["think"]),
            wait("first"),
            http("no question waits", ANSWER, "POST", {"ask_id": "{ask:first}", "option_index": 0}),
            http("the events", A + "/{first}/events/search?limit=100"),
        ],
    },
    {
        # A lone question is not held for confirmation (read-only, ends the
        # turn); with another call beside it, the batch waits.
        "name": "ask_user: a lone question skips confirmation",
        "llm": [
            tool_reply([call("q06", "ask_user", ASK_ARGS)], 1),
            tool_reply([call("q07", "ask_user", ASK_ARGS), call("q08", "think", {"thought": "Hm."})], 2),
        ],
        "steps": [
            ASK_ON,
            create("create, always confirm", "first", "Make a logo.", tools=["think"], confirmation_policy={"kind": "AlwaysConfirm"}),
            wait("first"),
            http("asked, not waiting for confirmation", A + "/{first}"),
            http("answer", ANSWER, "POST", {"ask_id": "{ask:first}", "option_index": 0}, async_=True),
            wait("first"),
            http("two calls wait", A + "/{first}"),
            http("the events", A + "/{first}/events/search?limit=100"),
        ],
    },
    {
        # GoalAsked: a round that ends on a question stops the loop before
        # the judge; the user answers, then resumes.
        "name": "ask_user: a goal stopped by a question, then resumed",
        "goal": True,
        "llm": [
            tool_reply([call("q09", "ask_user", ASK_ARGS)], 1),
            completion("Blue chosen.", 2),
            completion("Logo done.", 3),
            verdict(1.0, True, "", 4),
        ],
        "steps": [
            ASK_ON,
            create("create", "first", tools=["think"]),
            http("start a goal", A + "/{first}/goal", "POST", {"objective": "Make a logo.", "max_iterations": 3}, async_=True),
            wait_goal_step("first"),
            http("stopped on the question", A + "/{first}/events/search?limit=100"),
            http("answer", ANSWER, "POST", {"ask_id": "{ask:first}", "option_index": 1}, async_=True),
            wait("first"),
            http("resume", A + "/{first}/goal/resume", "POST", async_=True),
            wait_goal_step("first"),
            http("the events", A + "/{first}/events/search?limit=100"),
        ],
    },
    {
        "name": "ask_user: cards off, then an archived conversation",
        "llm": [tool_reply([call("q05", "ask_user", ASK_ARGS)], 1)],
        "steps": [
            ASK_ON,
            create("create", "first", "Make a logo.", tools=["think"]),
            wait("first"),
            ASK_OFF,
            http("cards off", ANSWER, "POST", {"ask_id": "{ask:first}", "option_index": 0}),
            http("cards off, a refused body", ANSWER, "POST", {"option_index": -1}),
            ASK_ON,
            http("archive", A + "/{first}/archive", "POST"),
            http("archived", ANSWER, "POST", {"ask_id": "{ask:first}", "option_index": 0}),
            http("archived, a refused body", ANSWER, "POST", {"option_index": -1}),
        ],
    },
]


# Reactions: POST reactions saves the user's ReactionEvent (held back while
# calls wait for their results); the agent reads it on its next turn; the
# react/unreact tools record the agent's own, which it does not see.
REACT = A + "/{first}/reactions"
LONG_REPLY = "Plan: " + "step " * 120 + "done."

REACTION_SCENARIOS = [
    {
        "name": "reactions: the user reacts, the agent reads it",
        "llm": [completion(LONG_REPLY, 1), completion("Glad you like it.", 2)],
        "steps": [
            create("create", "first", "Plan it."),
            wait("first"),
            create("create, nothing said yet", "second"),
            http("the agent's latest message", REACT, "POST", {"emoji": "+1"}),
            http("taken back", REACT, "POST", {"emoji": "+1", "removed": True}),
            http("hearts", REACT, "POST", {"emoji": "heart"}),
            http("an emoji not allowed", REACT, "POST", {"emoji": "smile"}),
            http("no body", REACT, "POST"),
            http("no such message", REACT, "POST", {"emoji": "eyes", "target_event_id": "not-an-event"}),
            http("no agent message yet", A + "/{second}/reactions", "POST", {"emoji": "eyes"}),
            http("an unknown conversation", A + "/0b3c4d5e-6f70-4192-a3b4-c5d6e7f80910/reactions", "POST", {"emoji": "eyes"}),
            http("an unknown conversation, a refused body", A + "/0b3c4d5e-6f70-4192-a3b4-c5d6e7f80910/reactions", "POST", {"emoji": "smile"}),
            http("not a conversation id", A + "/nope/reactions", "POST", {"emoji": "smile"}),
            http("archive the second", A + "/{second}/archive", "POST"),
            http("archived", A + "/{second}/reactions", "POST", {"emoji": "smile"}),
            http("the user writes", A + "/{first}/events", "POST", {"role": "user", "content": [{"type": "text", "text": "Go on."}], "run": True}, async_=True),
            wait("first"),
            http("the events", A + "/{first}/events/search?limit=100"),
        ],
    },
    {
        "name": "reactions: held back while a call waits for confirmation",
        "llm": [
            completion("Sure.", 1),
            tool_reply([editor("r01", "view", "{root}/ws/first")], 2),
            completion("Looked at it.", 3),
        ],
        "steps": [
            create("create, always confirm", "first", "Hello.", tools=["file_editor"], confirmation_policy={"kind": "AlwaysConfirm"}),
            wait("first"),
            http("look", A + "/{first}/events", "POST", {"role": "user", "content": [{"type": "text", "text": "Now look at the folder."}], "run": True}, async_=True),
            wait("first"),
            http("held back: no parent yet", REACT, "POST", {"emoji": "eyes"}),
            http("not in the events yet", A + "/{first}/events/search?limit=100"),
            http("accept", A + "/{first}/events/respond_to_confirmation", "POST", {"accept": True}, async_=True),
            wait("first"),
            http("the events", A + "/{first}/events/search?limit=100"),
        ],
    },
    {
        "name": "reactions: the agent reacts",
        "llm": [
            tool_reply([call("r02", "react", {"emoji": "eyes"})], 1),
            tool_reply([call("r03", "unreact", {"emoji": "eyes", "message_id": "  "}), call("r04", "react", {"emoji": "+1", "message_id": "nope"})], 2),
            completion("Done.", 3),
        ],
        "steps": [
            create("create", "first", "Look into it.", tools=["react", "unreact"]),
            wait("first"),
            http("the events", A + "/{first}/events/search?limit=100"),
        ],
    },
]


MENTION_TOOLS = ["find_conversations", "read_conversation"]

MENTION_SCENARIOS = [
    {
        # Three other conversations: one the agent finished, one with a long
        # message and no run, one with nothing in it.
        "name": "conversation mentions: find and read",
        "llm": [
            tool_reply([call("f01", "finish", {"message": "Fixed the export button."})], 1),
            tool_reply([call("m01", "find_conversations", {"query": "  BUTTON export "})], 2),
            tool_reply([call("m02", "find_conversations", {"limit": 2})], 3),
            tool_reply([call("m03", "find_conversations", {"query": "nothing like it"})], 4),
            tool_reply([call("m04", "read_conversation", {"conversation": "See [Fix it](conversation:" + HEX["second"] + ") please"})], 5),
            tool_reply([call("m05", "read_conversation", {"conversation": IDS["third"].upper(), "limit": 3})], 6),
            tool_reply([call("m06", "read_conversation", {"conversation": IDS["fourth"]})], 7),
            tool_reply([call("m07", "read_conversation", {"conversation": UNKNOWN})], 8),
            tool_reply([call("m08", "read_conversation", {"conversation": "the export one"})], 9),
            tool_reply([call("m09", "find_conversations", {"limit": 0})], 10),
            # str.lower() ends a word with a final sigma.
            tool_reply([call("m10", "find_conversations", {"query": "ος"})], 11),
            completion("Done.", 12),
        ],
        "steps": [
            create("second", "second", "Please fix the export button.", tools=["finish"]),
            wait("second"),
            http("its title", A + "/{second}", "PATCH", {"title": "Fix the [export] button (Safari)"}),
            create("third", "third"),
            http("a long message", A + "/{third}/events", "POST", message("Notes on export. " * 150, run=False)),
            # 1001 decomposed é: 2002 code points, cut at 2000.
            http("a decomposed message", A + "/{third}/events", "POST", message("e\u0301" * 1001, run=False)),
            http("the note", A + "/{third}/events", "POST", message("  Short export note.  ", run=False)),
            http("its title", A + "/{third}", "PATCH", {"title": "Export button notes"}),
            create("fourth", "fourth"),
            http("its title", A + "/{fourth}", "PATCH", {"title": "Unrelated ΛΟΓΟΣ"}),
            create("first", "first", "Which conversation fixed the export button?", tools=MENTION_TOOLS),
            wait("first"),
            http("the events", A + "/{first}/events/search?limit=100"),
        ],
    },
]


CHILD_SCENARIOS = [
    {
        # A parent outside a project: its tool starts a child with a copy of
        # its agent and configuration (finish in the same reply, so only the
        # child asks the model next); then a child through the route, shared.
        "name": "children: an ordinary child conversation",
        "config": {"child_ids": ["second", "third"]},
        "llm": [
            tool_reply(
                [
                    call("c01", "start_child_conversation", {"task": "Write the release notes.", "title": "Release notes"}),
                    call("c02", "finish", {"message": "Started it."}),
                ],
                1,
            ),
            completion("Notes written.", 2),
            completion("Checked.", 3),
        ],
        "steps": [
            create(
                "create",
                "first",
                "Split the work.",
                tools=["start_child_conversation", "finish"],
                tags={"team": "docs"},
                max_iterations=42,
                secrets={"NOTES_TOKEN": {"kind": "StaticSecret", "value": "abc123"}},
            ),
            wait("first"),
            wait("second"),
            http("the parent", A + "/{first}"),
            http("the parent's events", A + "/{first}/events/search?limit=100"),
            http("the child", A + "/{second}"),
            http("the child's events", A + "/{second}/events/search?limit=100"),
            http("a child through the route", A + "/{first}/children", "POST", {"task": "Check the notes.", "isolation": "shared"}, async_=True),
            wait("third"),
            http("that child", A + "/{third}"),
            http("its events", A + "/{third}/events/search?limit=100"),
            http("an unknown parent", A + "/" + UNKNOWN + "/children", "POST", {"task": "Nothing."}),
            http("no task", A + "/{first}/children", "POST", {}),
        ],
    },
    {
        # A worktree asked for (the default) in a clone of an empty origin:
        # no base commit (the fetch fails, no ref resolves), so the child
        # shares the parent's folder.
        "name": "children: no base commit, the child shares the folder",
        "config": {"child_ids": ["second"]},
        "files": {
            "{root}/ws/first/.git/HEAD": {"text": "ref: refs/heads/main\n"},
            "{root}/ws/first/.git/config": {
                "text": "[core]\n\trepositoryformatversion = 0\n\tfilemode = true\n\tbare = false\n"
                '[remote "origin"]\n\turl = {root}/no-such-origin.git\n\tfetch = +refs/heads/*:refs/remotes/origin/*\n'
            },
        },
        "llm": [completion("Done.", 1)],
        "steps": [
            create("create", "first"),
            http("a child", A + "/{first}/children", "POST", {"task": "Look around."}, async_=True),
            wait("second"),
            http("the child", A + "/{second}"),
        ],
    },
]

COMMIT = "git -c commit.gpgsign=false commit -q -m"

# A repository at ws/first: main with sub/a.txt and top.txt, then a topic
# branch (sub/t.txt) that stays checked out.
FIRST_REPO = [
    "git -c init.defaultBranch=main init -q ws/first",
    "cd ws/first && mkdir sub && printf 'one\\n' > sub/a.txt && printf 'top\\n' > top.txt && git add . && " + COMMIT + " First",
    "cd ws/first && git checkout -q -b topic && printf 'topic\\n' > sub/t.txt && git add . && " + COMMIT + " Topic",
]

WORKTREE_SCENARIOS = [
    {
        # Canvas's "new worktree": the conversation works in its own
        # checkout of main (the guidance in its system prompt); archived,
        # the worktree goes (twice is fine). Another on HEAD with its own
        # branch prefix, deleted while loaded.
        "name": "worktrees: a conversation in its own worktree, archived; another deleted",
        "git": FIRST_REPO,
        "llm": [completion("Ready.", 1)],
        "steps": [
            create("create", "first", "Look around.", workspace={"working_dir": "{root}/ws/first/sub"}, worktree=True),
            wait("first"),
            http("the conversation", A + "/{first}"),
            create("on HEAD", "second", workspace={"working_dir": "{root}/ws/first/sub"}, worktree=True, worktree_options={"base": "head", "branch_prefix": "qa/"}),
            http("archive it", A + "/{first}/archive", "POST"),
            http("archive again", A + "/{first}/archive", "POST"),
            http("delete the other", A + "/{second}", "DELETE"),
        ],
    },
    {
        # A clone whose origin moved on: the default base is origin's
        # default branch after a fetch; a `ref` base, fetched too.
        "name": "worktrees: from origin's default branch, and from a ref",
        "git": [
            "git -c init.defaultBranch=main init -q origin",
            "cd origin && printf 'o\\n' > o.txt && git add . && " + COMMIT + " O && git checkout -q -b release && printf 'r\\n' > r.txt && git add . && " + COMMIT + " R && git checkout -q main",
            "git clone -q origin ws/first",
            "cd origin && printf 'later\\n' > l.txt && git add . && " + COMMIT + " L",
        ],
        "llm": [],
        "steps": [
            create("default base", "first", worktree=True),
            create("a ref", "second", workspace={"working_dir": "{root}/ws/first"}, worktree=True, worktree_options={"base": "ref", "ref": "origin/release"}),
            http("the second", A + "/{second}"),
        ],
    },
    {
        # A child asked for in a worktree: it works in one of its own, and
        # its agent gets the guidance.
        "name": "worktrees: a child in its own worktree",
        "config": {"child_ids": ["second"]},
        "git": FIRST_REPO,
        "llm": [completion("Done.", 1)],
        "steps": [
            create("create", "first"),
            http("a child", A + "/{first}/children", "POST", {"task": "Look around.", "isolation": "worktree"}, async_=True),
            wait("second"),
            http("the child", A + "/{second}"),
        ],
    },
]

# Hook commands: shell, run in the workspace, the event JSON on stdin.
HOOKS_FILE = {
    "hooks": {
        "PreToolUse": [{"matcher": "terminal", "hooks": [{"command": "echo project-pre"}]}],
        "Stop": [{"hooks": [{"command": "true", "timeout": 5}]}],
    }
}

FORK_SCENARIOS = [
    {
        # POST /fork of a whole conversation: its events copied, its HEAD
        # kept, a title and tags of its own, metrics reset; the fork runs on
        # with the source's history. A taken id is 409, an unknown source 404.
        "name": "fork: the whole conversation",
        # A cipher, so the fork's saved agent keeps its API key.
        "config": {"secret_key": "actor-box-qa-restart-key"},
        "llm": [completion("Hi.", 1), completion("Again, hi.", 2)],
        "steps": [
            create("create", "first", "Hello."),
            wait("first"),
            http("fork", A + "/{first}/fork", "POST", {"id": "{dashed:fork1}", "title": "Branch", "tags": {"k": "v"}}),
            http("the fork", A + "/{fork1}"),
            http("the fork's events", A + "/{fork1}/events/search?limit=100"),
            http("a message to the fork", A + "/{fork1}/events", "POST", message("Once more."), True),
            wait("fork1"),
            http("the fork's events after", A + "/{fork1}/events/search?limit=100"),
            http("the source's events", A + "/{first}/events/search?limit=100"),
            http("a taken id", A + "/{first}/fork", "POST", {"id": "{dashed:fork1}"}),
            http("an unknown source", A + "/" + UNKNOWN + "/fork", "POST", {}),
        ],
    },
    {
        # A fork from an event: the branch up to it (path to root), HEAD
        # there, metrics kept; an unknown event is 404. Run, the fork answers
        # the message it branched at again.
        "name": "fork: from an event, keeping metrics",
        # A cipher, so the fork's saved agent keeps its API key.
        "config": {"secret_key": "actor-box-qa-restart-key"},
        "llm": [completion("Hi.", 1), completion("Sure.", 2), completion("Sure, again.", 3)],
        "steps": [
            create("create", "first", "Hello."),
            wait("first"),
            http("a second message", A + "/{first}/events", "POST", {**message("Second."), "message_id": "{dashed:forkmsg}"}, True),
            wait("first"),
            http("an unknown event", A + "/{first}/fork", "POST", {"id": "{dashed:fork2}", "from_event_id": "nope"}),
            http(
                "fork",
                A + "/{first}/fork",
                "POST",
                {"id": "{dashed:fork2}", "from_event_id": "{dashed:forkmsg}", "reset_metrics": False},
            ),
            http("the fork's events", A + "/{fork2}/events/search?limit=100"),
            http("run the fork", A + "/{fork2}/run", "POST", None, True),
            wait("fork2"),
            http("the fork", A + "/{fork2}"),
            http("the fork's events after", A + "/{fork2}/events/search?limit=100"),
        ],
    },
]


HOOK_SCENARIOS = [
    {
        # POST /api/hooks: the project's file (the legacy wrapper and
        # PascalCase keys) merged with the user's ($OH_PERSISTENCE_DIR), the
        # project's first; one or the other off; a file that does not
        # validate, or holds none, is left out.
        "name": "hooks: the route",
        "llm": [],
        "files": {
            "{root}/ws/first/.openhands/hooks.json": {"text": json.dumps(HOOKS_FILE)},
            "{root}/persist/hooks.json": {"text": json.dumps({"session_start": [{"hooks": [{"command": "echo user-start", "async": True}]}]})},
            "{root}/ws/second/.openhands/hooks.json": {"text": json.dumps({"NotAnEvent": []})},
            "{root}/ws/third/.openhands/hooks.json": {"text": json.dumps({"stop": []})},
            "{root}/ws/fourth/.openhands/hooks.json": {"text": json.dumps({"pre_tool_use": [{"hooks": [{"type": "prompt"}]}]})},
        },
        "steps": [
            http("both", "/api/hooks", "POST", {"project_dir": "{root}/ws/first"}),
            http("no user hooks", "/api/hooks", "POST", {"project_dir": "{root}/ws/first", "load_user_hooks": False}),
            http("no project hooks", "/api/hooks", "POST", {"project_dir": "{root}/ws/first", "load_project_hooks": False}),
            http("no project dir", "/api/hooks", "POST", {}),
            http("an unknown event", "/api/hooks", "POST", {"project_dir": "{root}/ws/second", "load_user_hooks": False}),
            http("an empty file", "/api/hooks", "POST", {"project_dir": "{root}/ws/third", "load_user_hooks": False}),
            http("a prompt hook with no prompt", "/api/hooks", "POST", {"project_dir": "{root}/ws/fourth", "load_user_hooks": False}),
            http("nothing anywhere", "/api/hooks", "POST", {"project_dir": "{root}/ws/fifth", "load_user_hooks": False}),
            http("a bad body", "/api/hooks", "POST", {"project_dir": 3}),
        ],
    },
    {
        # SessionStart context (an environment message after the system
        # prompt); UserPromptSubmit adding context to one message and
        # blocking another (exit 2, stderr the reason: no step runs).
        "name": "hooks: session start and user prompt hooks",
        "llm": [completion("Hello there.", 1)],
        "steps": [
            create(
                "create",
                "first",
                "Hello.",
                hook_config={
                    "session_start": [{"hooks": [{"command": "echo '{\"additionalContext\": \"The repo uses tabs.\"}'"}]}],
                    "user_prompt_submit": [
                        {
                            "matcher": "*",
                            "hooks": [
                                {"command": "if grep -q forbidden; then echo 'No forbidden words.' >&2; exit 2; fi; echo '{\"additionalContext\": \"Be brief.\"}'", "name": "guard"}
                            ],
                        }
                    ],
                },
            ),
            wait("first"),
            http("a forbidden message", A + "/{first}/events", "POST", message("Say something forbidden."), True),
            wait("first"),
            http("the conversation", A + "/{first}"),
            http("the events", A + "/{first}/events/search?limit=100"),
        ],
    },
    {
        # A blocked message's step counts toward max_iterations: at the
        # limit the run ends there, and the Stop hook never runs.
        "name": "hooks: a blocked message at the iteration limit",
        "llm": [],
        "steps": [
            create(
                "create",
                "first",
                "Say something forbidden.",
                max_iterations=1,
                hook_config={
                    "user_prompt_submit": [{"hooks": [{"command": "echo 'No.' >&2; exit 2"}]}],
                    "stop": [{"hooks": [{"command": "touch stop-ran"}]}],
                },
            ),
            wait("first"),
            http("the events", A + "/{first}/events/search?limit=100"),
        ],
    },
    {
        # PreToolUse denying one call (the model gets the hook's rejection)
        # and letting another run; PostToolUse seeing the result; a Stop hook
        # that refuses the first finish (its context goes to the model) and
        # lets the second through.
        "name": "hooks: tool hooks and a stop hook",
        "llm": [
            tool_reply(
                [
                    editor("h01", "create", "{root}/ws/first/secret.txt", file_text="s\n"),
                    editor("h02", "create", "{root}/ws/first/notes.txt", file_text="n\n"),
                ],
                1,
            ),
            completion("Done.", 2),
            completion("Tests pass.", 3),
        ],
        "steps": [
            create(
                "create",
                "first",
                "Write the files.",
                tools=["file_editor"],
                hook_config={
                    "pre_tool_use": [
                        {"matcher": "file_editor", "hooks": [{"command": "if grep -q secret; then echo '{\"decision\": \"deny\", \"reason\": \"No secrets.\"}'; fi"}]},
                        {"matcher": "terminal", "hooks": [{"command": "exit 2"}]},
                    ],
                    "post_tool_use": [{"matcher": "/file_.*/", "hooks": [{"command": "echo checked; exit 1"}]}],
                    "stop": [{"hooks": [{"command": "if [ ! -f .stop-once ]; then touch .stop-once; echo '{\"decision\": \"deny\", \"additionalContext\": \"Run the tests first.\"}'; fi"}]}],
                },
            ),
            wait("first"),
            http("the events", A + "/{first}/events/search?limit=100"),
            http("the conversation", A + "/{first}"),
        ],
    },
]

GOAL_SCENARIOS = [
    {
        "name": "a goal met in the second round",
        "llm": [
            completion("I wrote the file.", 1),
            verdict(0.4, False, "The tests were not run.", 2),
            completion("Tests pass now.", 3),
            # Text around the JSON: the first {...} block is read.
            completion('Verdict: {"score": 1, "complete": true}', 4, 500, 30),
        ],
        "steps": [
            create("create", "first"),
            http("no objective", A + "/{first}/goal", "POST", {"objective": "  "}),
            http("no rounds", A + "/{first}/goal", "POST", {"objective": "x", "max_iterations": 0}),
            http("no body", A + "/{first}/goal", "POST"),
            http("an unknown conversation", A + "/{dashed:second}/goal", "POST", {"objective": "x"}),
            http("not a uuid", A + "/nope/goal", "POST", {"objective": "x"}),
            http("stop with no goal", A + "/{first}/goal/stop", "POST"),
            http("resume with no goal", A + "/{first}/goal/resume", "POST"),
            http("start a goal", A + "/{first}/goal", "POST", {"objective": "Make the tests pass.", "max_iterations": 3}, async_=True),
            wait_goal_step("first"),
            http("its events", A + "/{first}/events/search?limit=100"),
            http("nothing to resume once complete", A + "/{first}/goal/resume", "POST"),
            http("the conversation", A + "/{first}"),
        ],
    },
    {
        "name": "a goal capped, then resumed past the cap",
        "llm": [
            completion("Halfway.", 1),
            # Not JSON: a conservative zero.
            completion("I cannot tell.", 2, 500, 30),
            completion("Still going.", 3),
            verdict(0.9, False, "", 4),
        ],
        "steps": [
            create("create", "second"),
            http("a one-round goal", A + "/{second}/goal", "POST", {"objective": "Ship it.", "max_iterations": 1}, async_=True),
            wait_goal_step("second"),
            http("capped: nothing to resume", A + "/{second}/goal/resume", "POST"),
            http("a goal again", A + "/{second}/goal", "POST", {"objective": "Ship it.", "max_iterations": 1}, async_=True),
            wait_goal_step("second"),
            http("its events", A + "/{second}/events/search?limit=100"),
        ],
    },
    {
        "name": "a goal stopped by a message, then resumed",
        "llm": [
            gated(completion("Working on it.", 1)),
            completion("Noted.", 2),
            completion("All done.", 3),
            verdict(1.0, True, "", 4),
        ],
        "steps": [
            create("create", "third"),
            http("start a goal", A + "/{third}/goal", "POST", {"objective": "Paint the fence."}, async_=True),
            {"op": "llm_requests", "name": "the first round runs", "count": 1, "async": True},
            http("a second goal meanwhile", A + "/{third}/goal", "POST", {"objective": "Other."}, async_=True),
            http("resume meanwhile", A + "/{third}/goal/resume", "POST", async_=True),
            http("a message stops the goal", A + "/{third}/events", "POST", message("Use blue.", run=False), async_=True),
            {"op": "release", "name": "the round answers", "async": True},
            wait("third"),
            http("stopped: its events", A + "/{third}/events/search?limit=100"),
            http("a run for the message", A + "/{third}/run", "POST", async_=True),
            wait("third"),
            http("resume", A + "/{third}/goal/resume", "POST", async_=True),
            wait_goal_step("third"),
            http("resumed: its events", A + "/{third}/events/search?limit=100"),
        ],
    },
    {
        # A full server (capacity 1) refuses /goal before anything is
        # logged; once the slot is free the loop holds it, and its rounds'
        # runs share it.
        "name": "a goal on a full server",
        "config": {"max_concurrent_runs": 1},
        "llm": [
            gated(completion("Busy here.", 1)),
            completion("Done.", 2),
            # Nothing named missing: the followup says so in general.
            verdict(0.5, False, "", 3),
            completion("Checked.", 4),
            verdict(1.0, True, "", 5),
        ],
        "steps": [
            create("create", "first"),
            create("create another, its run holds the slot", "second", "Say busy."),
            {"op": "llm_requests", "name": "the call is in flight", "count": 1, "async": True},
            http("a goal: no free slot", A + "/{first}/goal", "POST", {"objective": "Do it."}, async_=True),
            http("resume: nothing yet", A + "/{first}/goal/resume", "POST", async_=True),
            {"op": "release", "name": "the busy run's answer comes", "async": True},
            wait("second"),
            http("a goal: the slot is free", A + "/{first}/goal", "POST", {"objective": "Do it."}, async_=True),
            wait_goal_step("first"),
            http("its events", A + "/{first}/events/search?limit=100"),
        ],
    },
    {
        # A judge call that fails ends the loop as interrupted (no round
        # counted); resume goes on from there.
        "name": "a goal whose judge fails",
        "llm": [
            completion("Done.", 1),
            {"status": 400, "json": {"error": {"message": "judge refused", "type": "invalid_request_error"}}},
            completion("Done again.", 2),
            verdict(1.0, True, "", 3),
        ],
        "steps": [
            create("create", "first", llm_extra={"num_retries": 0}),
            http("a goal", A + "/{first}/goal", "POST", {"objective": "Finish.", "max_iterations": 2}, async_=True),
            wait_goal_step("first"),
            http("the judge failed: its events", A + "/{first}/events/search?limit=100"),
            http("resume", A + "/{first}/goal/resume", "POST", async_=True),
            wait_goal_step("first"),
            http("resumed: its events", A + "/{first}/events/search?limit=100"),
        ],
    },
    {
        # A restart while the judge works: the loop ends without a status
        # (the service is closing), so the status stays active until the
        # conversation wakes again, which marks it interrupted.
        "name": "a goal across a restart",
        "config": {"secret_key": "actor-box-qa-restart-key"},
        "llm": [
            completion("Halfway.", 1),
            gated(verdict(0.3, False, "More.", 2)),
            completion("Resumed.", 3),
            verdict(1.0, True, "", 4),
        ],
        "steps": [
            create("create", "first"),
            http("a goal", A + "/{first}/goal", "POST", {"objective": "Finish.", "max_iterations": 4}, async_=True),
            {"op": "llm_requests", "name": "the judge is asked", "count": 2, "async": True},
            {"op": "restart", "name": "a restart", "async": True},
            {"op": "release", "name": "the old judge answers", "async": True},
            http("after the restart: its events", A + "/{first}/events/search?limit=100"),
            http("resume: it wakes", A + "/{first}/goal/resume", "POST", async_=True),
            wait_goal_step("first"),
            http("resumed: its events", A + "/{first}/events/search?limit=100"),
        ],
    },
    {
        # An interrupted run (paused) halts the loop, before any judge.
        "name": "a goal halted by an interrupt",
        "paused_in_wait": True,
        "llm": [{**completion("", 1, 900, 0), "gate": True}, completion("Never asked for.", 2, 700, 10)],
        "steps": [
            create("create", "first", llm_extra=WAIT),
            http("start a goal", A + "/{first}/goal", "POST", {"objective": "Count to ten."}, async_=True),
            {"op": "llm_requests", "name": "the round runs", "count": 1, "async": True},
            {"op": "release", "name": "the empty answer comes; the retry wait starts", "async": True},
            http("interrupt", A + "/{first}/interrupt", "POST", async_=True),
            wait_goal_step("first"),
            http("its events", A + "/{first}/events/search?limit=100"),
        ],
    },
    {
        # A message on a socket is a user's message too: it ends the loop.
        "name": "a goal stopped by a socket message",
        "llm": [
            gated(completion("Working.", 1)),
            completion("Blue it is.", 2),
        ],
        "steps": [
            create("create", "first"),
            {"op": "ws_open", "name": "events socket", "socket": "events", "path": "/sockets/events/{first}"},
            {"op": "ws_recv", "name": "snapshot", "socket": "events"},
            http("start a goal", A + "/{first}/goal", "POST", {"objective": "Paint the fence."}, async_=True),
            {"op": "llm_requests", "name": "the round runs", "count": 1, "async": True},
            {"op": "ws_send", "name": "a socket message", "socket": "events", "text": json.dumps({"role": "user", "content": [{"type": "text", "text": "Use blue."}]}), "async": True},
            {"op": "sleep", "name": "the message lands", "seconds": 0.5, "async": True},
            {"op": "release", "name": "the round answers", "async": True},
            wait_goal_step("first"),
            {"op": "ws_close", "name": "close events", "socket": "events", "async": True},
            http("its events", A + "/{first}/events/search?limit=100"),
        ],
    },
    {
        # A model router judges with the route it has selected.
        "name": "a goal judged on a pinned route",
        "llm": [
            completion("Done.", 1),
            verdict(1.0, True, "", 2),
        ],
        "steps": [
            create("create", "router"),
            http("a route profile", "/api/profiles/qa-route", "POST", {"llm": llm(model="openai/fake-model-b", temperature=0.5), "include_secrets": True}),
            http("add the profile as a route", A + "/{router}/model_router/routes", "POST", {"profile_name": "qa-route"}),
            http("pin the route", A + "/{router}/model_router", "PATCH", {"selection": {"mode": "manual", "manual_route_name": "qa-route"}}),
            http("a goal", A + "/{router}/goal", "POST", {"objective": "Finish."}, async_=True),
            wait_goal_step("router"),
            http("its events", A + "/{router}/events/search?limit=100"),
        ],
    },
    {
        # Stopped while the judge works: the judge's answer is still metered.
        "name": "a goal stopped while the judge works",
        "llm": [
            completion("Done.", 1),
            gated(verdict(0.2, False, "More.", 2)),
        ],
        "steps": [
            create("create", "first"),
            http("start a goal", A + "/{first}/goal", "POST", {"objective": "Finish."}, async_=True),
            {"op": "llm_requests", "name": "the judge is asked", "count": 2, "async": True},
            http("stop it", A + "/{first}/goal/stop", "POST", async_=True),
            {"op": "release", "name": "the judge answers", "async": True},
            {"op": "sleep", "name": "its stats land", "seconds": 1.0, "async": True},
            wait("first"),
            http("its events", A + "/{first}/events/search?limit=100"),
        ],
    },
    {
        # Two stopped loops' judges still out when the conversation closes:
        # neither answer is metered afterwards.
        "name": "two stopped judges out at a restart",
        "config": {"secret_key": "actor-box-qa-restart-key"},
        "llm": [
            completion("Done.", 1),
            gated(verdict(0.2, False, "More.", 2)),
            completion("Resumed.", 3),
            gated(verdict(0.3, False, "More.", 4)),
        ],
        "steps": [
            create("create", "first"),
            http("start a goal", A + "/{first}/goal", "POST", {"objective": "Finish."}, async_=True),
            {"op": "llm_requests", "name": "the first judge is asked", "count": 2, "async": True},
            http("stop it", A + "/{first}/goal/stop", "POST", async_=True),
            http("resume", A + "/{first}/goal/resume", "POST", async_=True),
            {"op": "llm_requests", "name": "the second judge is asked", "count": 4, "async": True},
            http("stop again", A + "/{first}/goal/stop", "POST", async_=True),
            {"op": "restart", "name": "a restart", "async": True},
            {"op": "release", "name": "both judges answer", "async": True},
            {"op": "sleep", "name": "a late stats update would land", "seconds": 1.0, "async": True},
            http("its events", A + "/{first}/events/search?limit=100"),
        ],
    },
    {
        "name": "a goal stopped by the stop route",
        "llm": [
            gated(completion("Working.", 1)),
        ],
        "steps": [
            create("create", "condretry"),
            http("start a goal", A + "/{condretry}/goal", "POST", {"objective": "Count to ten.", "max_iterations": 5}, async_=True),
            {"op": "llm_requests", "name": "the first round runs", "count": 1, "async": True},
            http("stop it", A + "/{condretry}/goal/stop", "POST", async_=True),
            {"op": "release", "name": "the round answers", "async": True},
            wait("condretry"),
            http("its events", A + "/{condretry}/events/search?limit=100"),
        ],
    },
]


INTELLIGENT_UI_SCENARIOS = [
    {
        "name": "suggested replies from the helper model",
        "llm": [
            completion("Do you want the short fix or the full rewrite?", 1),
            completion("1. The short fix\n- \"The full rewrite\"\n\nThe short fix\nWhat would each change?\nNeither", 2, 300, 20),
            completion("ready", 3, 30, 1),
            completion("Done: the short fix is in.", 4),
            completion("Thanks\nShip it", 5, 100, 5),
        ],
        "steps": [
            http("settings while the feature is off", IUI),
            http("replies while the feature is off", A + "/{first}/suggested-replies", "POST"),
            http("turn the feature on", "/api/settings/experimental/intelligent_ui", "PATCH", {"enabled": True}),
            http("settings without a helper", IUI),
            http("a helper LLM profile", "/api/profiles/qa-helper", "POST", {"llm": llm(), "include_secrets": True}),
            http("an unknown profile", IUI, "PATCH", {"helper_profile": "nope"}),
            http("a negative limit", IUI, "PATCH", {"daily_limit": -1}),
            http("a null limit keeps it", IUI, "PATCH", {"daily_limit": None}),
            http("pick the helper", IUI, "PATCH", {"helper_profile": "qa-helper", "daily_limit": 0.5}),
            create("create", "first", "Fix the bug."),
            wait("first"),
            http("suggested replies", A + "/{first}/suggested-replies", "POST"),
            http("asked again: from memory", A + "/{first}/suggested-replies", "POST"),
            http("test the helper", IUI + "/test", "POST"),
            http("settings after two uses", IUI),
            http("a message, run", A + "/{first}/events", "POST", message("The short fix."), async_=True),
            wait("first"),
            create("create another", "second"),
            http("a message, no run", A + "/{second}/events", "POST", message("Only a note.", run=False)),
            http("the user spoke last: none", A + "/{second}/suggested-replies", "POST"),
            http("replies after the second turn", A + "/{first}/suggested-replies", "POST"),
            http("unknown conversation", A + "/0b3c4d5e-6f70-4192-a3b4-c5d6e7f80910/suggested-replies", "POST"),
            http("a bad id", A + "/nope/suggested-replies", "POST"),
            http("turn the helper off", IUI, "PATCH", {"helper_profile": None}),
            http("replies with the helper off", A + "/{first}/suggested-replies", "POST"),
            http("a message after the reply, no run", A + "/{first}/events", "POST", message("One more thing.", run=False)),
            http("the user spoke after the agent: none", A + "/{first}/suggested-replies", "POST"),
        ],
    },
    {
        # A slow helper call holds no lock: a message to the same
        # conversation is answered at once while the helper works.
        "name": "a message while the helper model works",
        "llm": [
            completion("Which colour?", 1),
            gated(completion("Blue please\nGreen please", 2, 100, 6)),
        ],
        "steps": [
            http("turn the feature on", "/api/settings/experimental/intelligent_ui", "PATCH", {"enabled": True}),
            http("a helper LLM profile", "/api/profiles/qa-helper", "POST", {"llm": llm(), "include_secrets": True}),
            http("pick the helper", IUI, "PATCH", {"helper_profile": "qa-helper"}),
            create("create", "third", "Paint it."),
            wait("third"),
            {**http("suggested replies", A + "/{third}/suggested-replies", "POST", async_=True), "background": True},
            {"op": "llm_requests", "name": "the helper call is in flight", "count": 2, "async": True},
            http("a message meanwhile", A + "/{third}/events", "POST", message("Actually, red.", run=False), quick=True),
            {"op": "release", "name": "the helper answers", "async": True},
            {"op": "sleep", "name": "the replies come", "seconds": 1.0, "async": True},
            http("its events", A + "/{third}/events/search?limit=100"),
        ],
    },
    {
        "name": "a failing helper model",
        "llm": [
            completion("Which file should I open?", 1),
            HELPER_ERROR,
            HELPER_ERROR,
            completion("ready", 2, 30, 1),
            completion("The README\nThe changelog", 3, 200, 8),
        ],
        "steps": [
            http("turn the feature on", "/api/settings/experimental/intelligent_ui", "PATCH", {"enabled": True}),
            http("a helper LLM profile", "/api/profiles/qa-helper", "POST", {"llm": llm(), "include_secrets": True}),
            http("pick the helper", IUI, "PATCH", {"helper_profile": "qa-helper"}),
            create("create", "second", "Open a file."),
            wait("second"),
            http("the first failure", A + "/{second}/suggested-replies", "POST"),
            http("the second failure", A + "/{second}/suggested-replies", "POST"),
            http("failing: held, no call", A + "/{second}/suggested-replies", "POST"),
            http("settings while failing", IUI),
            http("a test call works again", IUI + "/test", "POST"),
            http("replies again", A + "/{second}/suggested-replies", "POST"),
            http("a limit already spent", IUI, "PATCH", {"daily_limit": 0}),
            http("settings while paused", IUI),
        ],
    },
]



# The inbox (experimental `inbox`): after each turn the resolution judge (the
# saved `resolution_judge` profile, a copy of the agent's LLM made on first
# use) answers seven yes/no judgments in JSON, and the server tags the
# conversation (`turn`, `ask`, `resolved`, `resolvenote`). The conversations
# reuse names (NAMES ids stop below c0ffee90).
INBOX = "/api/inbox"


def judged(n, **probabilities):
    """The judge's reply: every judgment at 0.05 unless given."""
    names = ["handled", "task_done", "asks_user", "hands_off_review", "offers_choice", "asks_to_check", "reports_problem"]
    return completion(json.dumps({k: {"probability": probabilities.get(k, 0.05)} for k in names}), n, 600, 60)


def judged_responses(n, **probabilities):
    """The judge's reply in the Responses format, as a model LiteLLM only
    reaches through /responses gives it."""
    names = ["handled", "task_done", "asks_user", "hands_off_review", "offers_choice", "asks_to_check", "reports_problem"]
    text = json.dumps({k: {"probability": probabilities.get(k, 0.05)} for k in names})
    return {
        "json": {
            "id": f"resp_fake_{n}",
            "object": "response",
            "created_at": 1700000000 + n,
            "status": "completed",
            "model": "gpt-5.3-codex",
            "output": [
                {
                    "type": "message",
                    "id": f"msg_fake_{n}",
                    "status": "completed",
                    "role": "assistant",
                    "content": [{"type": "output_text", "text": text, "annotations": []}],
                }
            ],
            "usage": {"input_tokens": 600, "output_tokens": 60, "total_tokens": 660},
        }
    }


DONE = {"handled": 0.95, "task_done": 0.92}


def judged_step(count):
    # The judge answers after the run's `finished`; its tags land just after.
    return [
        {"op": "llm_requests", "name": f"the judge was asked ({count})", "count": count},
        {"op": "sleep", "name": "its tags land", "seconds": 1.0},
    ]


INBOX_SCENARIOS = [
    {
        "name": "the inbox: judged turns, resolve and reopen",
        "no_files": True,
        "llm": [
            completion("Fixed the typo in README.md.", 1),
            judged(2, **DONE),
            completion("Which branch should I push to?\n\nMain or a new one?", 3),
            judged(4, handled=0.6, task_done=0.3, asks_user=0.9, offers_choice=0.7),
            completion("Pushed to main.", 5),
            judged(6, handled=0.9, task_done=0.5),
        ],
        "steps": [
            http("the inbox while it is off", INBOX),
            http("resolve while it is off", INBOX + "/{first}/resolve", "POST"),
            http("turn the inbox on", "/api/settings/experimental/inbox", "PATCH", {"enabled": True}),
            http("an empty inbox", INBOX),
            create("create", "first", "Fix the typo."),
            wait("first"),
            *judged_step(2),
            http("counts", INBOX),
            http("the resolved group", INBOX + "?group=resolved"),
            http("the judge's profile", "/api/profiles"),
            http("a message reopens it", A + "/{first}/events", "POST", message("Now push it."), async_=True),
            wait("first"),
            *judged_step(4),
            http("it asks the user", INBOX + "?group=needs_you"),
            http("the conversation", A + "/{first}"),
            http("resolve it", INBOX + "/{first}/resolve", "POST"),
            http("resolved by the user", INBOX + "?group=resolved"),
            http("resolve again", INBOX + "/{first}/resolve", "POST"),
            http("reopen it", INBOX + "/{first}/reopen", "POST"),
            http("reopened: asking again", INBOX + "?group=needs_you"),
            http("the answer", A + "/{first}/events", "POST", message("Main."), async_=True),
            wait("first"),
            *judged_step(6),
            http("unfinished: idle", INBOX + "?group=idle"),
            http("the conversation after", A + "/{first}"),
            http("an unknown group", INBOX + "?group=nope"),
            http("a zero limit", INBOX + "?limit=0"),
            http("a limit over 100", INBOX + "?limit=101"),
            http("a bad page id", INBOX + "?group=idle&page_id=nope"),
            http("an unknown conversation", INBOX + "/0b3c4d5e-6f70-4192-a3b4-c5d6e7f80910/resolve", "POST"),
            http("a bad id", INBOX + "/nope/reopen", "POST"),
            http("a client's attention tag", A + "/{first}", "PATCH", {"tags": {"turn": "finished"}}),
            {"op": "tag_history", "name": "every tag change", "conv": "first"},
            http("turn the inbox off", "/api/settings/experimental/inbox", "PATCH", {"enabled": False}),
            http("off again", INBOX),
        ],
    },
    {
        "name": "the inbox: a failing judge and pages",
        "no_files": True,
        "llm": [
            completion("I looked at it.\n\nThe config is fine.", 1),
            completion("I cannot judge that.", 2, 600, 10),
            completion("Done.", 3),
            {"status": 400, "json": {"error": {"message": "The judge refused.", "type": "invalid_request_error"}}},
            completion("All set.", 5),
            judged(6, **DONE),
        ],
        "steps": [
            http("turn the inbox on", "/api/settings/experimental/inbox", "PATCH", {"enabled": True}),
            create("create", "second", "Check the config."),
            wait("second"),
            *judged_step(2),
            create("create another", "third", "Clean up."),
            wait("third"),
            *judged_step(4),
            create("and a third", "fourth", "Tidy the docs."),
            wait("fourth"),
            *judged_step(6),
            http("counts", INBOX),
            http("not JSON: it waits on the user", INBOX + "?group=needs_you"),
            http("a page of one", INBOX + "?group=needs_you&limit=1"),
            {"op": "http_next_page", "name": "the next page", "path": INBOX + "?group=needs_you&limit=1"},
            http("resolved", INBOX + "?group=resolved"),
            http("a conversation with no run", A, "POST", {"conversation_id": "{dashed:fifth}", "workspace": {"working_dir": "{root}/ws/fifth"}, "agent_settings": {"llm": llm()}, "autotitle": False}),
            http("idle", INBOX + "?group=idle"),
        ],
    },
    {
        # The judge still reads the first reply when the user writes again:
        # its verdict is dropped, the turn shown finished, then reopened.
        "name": "the inbox: a new message cancels the judge",
        "no_files": True,
        "llm": [
            completion("Wrote the docs.", 1),
            gated(judged(2, **DONE)),
            completion("Added the changelog too.", 3),
            judged(4, **DONE),
        ],
        "steps": [
            http("turn the inbox on", "/api/settings/experimental/inbox", "PATCH", {"enabled": True}),
            create("create", "sixth", "Write the docs."),
            wait("sixth"),
            {"op": "llm_requests", "name": "the judge is reading", "count": 2},
            {"op": "sleep", "name": "the turn shows finished", "seconds": 0.5},
            http("a message meanwhile", A + "/{sixth}/events", "POST", message("Also the changelog."), async_=True),
            wait("sixth"),
            *judged_step(4),
            {"op": "release", "name": "the first judge answers, too late"},
            http("resolved by the second verdict", INBOX + "?group=resolved"),
            {"op": "tag_history", "name": "every tag change", "conv": "sixth"},
        ],
    },
    {
        # A saved judge profile on another model: the judge asks it through
        # chat completions (LLM.acompletion), even for a Responses model.
        "name": "the inbox: a judge on its own model",
        "no_files": True,
        "llm": [
            gated(completion("Renamed the module.", 1)),
            judged(2, **DONE),
        ],
        "steps": [
            http("turn the inbox on", "/api/settings/experimental/inbox", "PATCH", {"enabled": True}),
            # Saved once the agent's call is out: a vision profile would add
            # a tool to the agent's next call, which is not under test here.
            create("create", "seventh"),
            http("a message", A + "/{seventh}/events", "POST", message("Rename the module."), async_=True),
            {"op": "llm_requests", "name": "the agent's call is out", "count": 1, "async": True},
            http("the judge's profile", "/api/profiles/resolution_judge", "POST", {"llm": llm(model="openai/gpt-5.6"), "include_secrets": True}),
            {"op": "release", "name": "the agent answers"},
            wait("seventh"),
            *judged_step(2),
            http("resolved", INBOX + "?group=resolved"),
            http("the profile kept", "/api/profiles"),
        ],
    },
    {
        "name": "the inbox: a judge on a Responses-only model",
        "no_files": True,
        "llm": [
            gated(completion("Renamed the module.", 1)),
            judged_responses(2, **DONE),
        ],
        "steps": [
            http("turn the inbox on", "/api/settings/experimental/inbox", "PATCH", {"enabled": True}),
            create("create", "seventh"),
            http("a message", A + "/{seventh}/events", "POST", message("Rename the module."), async_=True),
            {"op": "llm_requests", "name": "the agent's call is out", "count": 1, "async": True},
            http("the judge's profile", "/api/profiles/resolution_judge", "POST", {"llm": llm(model="openai/gpt-5.3-codex"), "include_secrets": True}),
            {"op": "release", "name": "the agent answers"},
            wait("seventh"),
            *judged_step(2),
            http("resolved", INBOX + "?group=resolved"),
        ],
    },
    {
        "name": "the inbox: a Responses-only judge named without its provider",
        "no_files": True,
        "llm": [
            gated(completion("Renamed the module.", 1)),
            judged_responses(2, **DONE),
        ],
        "steps": [
            http("turn the inbox on", "/api/settings/experimental/inbox", "PATCH", {"enabled": True}),
            create("create", "seventh"),
            http("a message", A + "/{seventh}/events", "POST", message("Rename the module."), async_=True),
            {"op": "llm_requests", "name": "the agent's call is out", "count": 1, "async": True},
            http("the judge's profile", "/api/profiles/resolution_judge", "POST", {"llm": llm(model="gpt-5.3-codex"), "include_secrets": True}),
            {"op": "release", "name": "the agent answers"},
            wait("seventh"),
            *judged_step(2),
            http("resolved", INBOX + "?group=resolved"),
        ],
    },
    {
        "name": "the inbox: a Responses-only judge with a seed and an extra body",
        "no_files": True,
        "llm": [
            gated(completion("Renamed the module.", 1)),
            judged_responses(2, **DONE),
        ],
        "steps": [
            http("turn the inbox on", "/api/settings/experimental/inbox", "PATCH", {"enabled": True}),
            create("create", "seventh"),
            http("a message", A + "/{seventh}/events", "POST", message("Rename the module."), async_=True),
            {"op": "llm_requests", "name": "the agent's call is out", "count": 1, "async": True},
            http("the judge's profile", "/api/profiles/resolution_judge", "POST", {"llm": {**llm(model="openai/gpt-5.3-codex"), "seed": 42, "litellm_extra_body": {"store": False}}, "include_secrets": True}),
            {"op": "release", "name": "the agent answers"},
            wait("seventh"),
            *judged_step(2),
            http("resolved", INBOX + "?group=resolved"),
        ],
    },
    {
        "name": "the inbox: a Pro judge",
        "no_files": True,
        "llm": [
            gated(completion("Renamed the module.", 1)),
            judged_responses(2, **DONE),
        ],
        "steps": [
            http("turn the inbox on", "/api/settings/experimental/inbox", "PATCH", {"enabled": True}),
            create("create", "seventh"),
            http("a message", A + "/{seventh}/events", "POST", message("Rename the module."), async_=True),
            {"op": "llm_requests", "name": "the agent's call is out", "count": 1, "async": True},
            http("the judge's profile", "/api/profiles/resolution_judge", "POST", {"llm": llm(model="openai/gpt-5.4-pro"), "include_secrets": True}),
            {"op": "release", "name": "the agent answers"},
            wait("seventh"),
            *judged_step(2),
            http("resolved", INBOX + "?group=resolved"),
        ],
    },
]



## Projects (records and board)

P = "/api/projects"
P1 = PROJECT_IDS[0].replace("-", "")
P2 = PROJECT_IDS[1].replace("-", "")
# The second project of "records" gets the third id: the refused create
# before it drew the second.
P3 = PROJECT_IDS[2].replace("-", "")
INDEX_V1 = "- Prefer small PRs.\n"
INDEX_V2 = "- Prefer small PRs.\n- [deploy-notes.md](deploy-notes.md): how we deploy\n"
# Past the transcript's 4000 characters, with a space where the cut falls.
LONG_MESSAGE = "é" * 3999 + " " + "tail " * 20


def revision(text):
    """A memory file's revision: the start of its bytes' SHA-256."""
    return hashlib.sha256(text.encode("utf-8")).hexdigest()[:16]


AR = P + "/" + P1 + "/artifacts"
CM = AR + "/plan.md/comments"
DOWNLOAD_HEADERS = ["content-disposition", "content-length", "content-security-policy", "x-content-type-options", "x-artifact-version"]


def upload(label, path, filename, text, **fields):
    return {"op": "http", "name": label, "method": "POST", "path": path, "multipart": {"fields": fields, "files": {"file": [filename, text]}}}


PROJECTS_ON = http("turn projects on", "/api/settings/experimental/projects", "PATCH", {"enabled": True})

PROJECT_SCENARIOS = [
    {
        "name": "projects: records",
        "llm": [],
        "steps": [
            http("off", P),
            PROJECTS_ON,
            http("none yet", P),
            http("no summaries", P + "/summaries"),
            http("a project", P, "POST", {"name": "Alpha", "description": "The first one."}),
            http("a blank name", P, "POST", {"name": ""}),
            http("an unknown worker profile", P, "POST", {"name": "Beta", "worker_agent_profile_id": "ffffffff-ffff-ffff-ffff-ffffffffffff"}),
            http("a second project", P, "POST", {"name": "Beta"}),
            http("listed, oldest first", P),
            http("one", P + "/" + P1),
            http("an unknown one", P + "/" + PROJECT_IDS[5]),
            http("a bad id", P + "/nope"),
            http("renamed", P + "/" + P1, "PATCH", {"name": "Alpha prime"}),
            http("an unknown worker profile set", P + "/" + P1, "PATCH", {"worker_agent_profile_id": "ffffffff-ffff-ffff-ffff-ffffffffffff"}),
            http("a too long description", P + "/" + P1, "PATCH", {"description": "x" * 4097}),
            http("summaries", P + "/summaries"),
            http("its board", P + "/" + P1 + "/conversations"),
            http("its usage", P + "/" + P1 + "/usage"),
            http("archived", P + "/" + P1 + "/archive", "POST"),
            http("archived again", P + "/" + P1 + "/archive", "POST"),
            http("read-only", P + "/" + P1, "PATCH", {"name": "Gamma"}),
            http("a delete not confirmed", P + "/" + P3, "DELETE"),
            http("a bad confirmation", P + "/" + P3 + "?with_conversations=maybe", "DELETE"),
            http("deleted", P + "/" + P3 + "?with_conversations=true", "DELETE"),
            http("deleted twice", P + "/" + P3 + "?with_conversations=true", "DELETE"),
            http("what is left", P),
            {"op": "http", "name": "turn projects off", "method": "PATCH", "path": "/api/settings/experimental/projects", "body": {"enabled": False}},
            http("off again", P + "/" + P1),
        ],
    },
    {
        # A `project` tag that names no project is an ordinary tag: these
        # conversations become members when the project with that id is made.
        "name": "projects: members on the board",
        # The agent's resolve is written after its 202 answer; the GETs show
        # every tag change instead.
        "no_files": True,
        "llm": [],
        "steps": [
            PROJECTS_ON,
            create("a conversation for the project to come", "first", tags={"project": P1, "team": "red"}),
            create("another", "second", tags={"project": P1}),
            create("one outside it", "third"),
            http("the project", P, "POST", {"name": "Alpha"}),
            create("a client cannot start a member", "fourth", tags={"project": P1}),
            http("a client cannot join one", A + "/{third}", "PATCH", {"tags": {"project": P1}}),
            http("a member's own tags change, the project's stay", A + "/{first}", "PATCH", {"tags": {"team": "blue"}}),
            http("its tags", A + "/{first}"),
            http("the board", P + "/" + P1 + "/conversations"),
            http("resolved by the user", P + "/" + P1 + "/conversations/{first}/resolve", "POST"),
            http("resolved by its agent", P + "/" + P1 + "/conversations/{second}/resolve", "POST", {"by": "agent"}),
            {"op": "sleep", "name": "the agent's resolve lands", "seconds": 1.0},
            http("a bad resolver", P + "/" + P1 + "/conversations/{second}/resolve", "POST", {"by": "someone"}),
            http("not a member", P + "/" + P1 + "/conversations/{third}/resolve", "POST"),
            http("the board, resolved", P + "/" + P1 + "/conversations"),
            http("summaries", P + "/summaries"),
            http("reopened", P + "/" + P1 + "/conversations/{first}/reopen", "POST"),
            http("the usage", P + "/" + P1 + "/usage"),
            http("removed from the project", P + "/" + P1 + "/conversations/{second}", "DELETE"),
            http("removed twice", P + "/" + P1 + "/conversations/{second}", "DELETE"),
            http("its tags after", A + "/{second}"),
            http("the board after", P + "/" + P1 + "/conversations"),
            http("the project archived with its members", P + "/" + P1 + "/archive", "POST"),
            http("an archived member", A + "/{first}"),
            http("the project deleted with its members", P + "/" + P1 + "?with_conversations=true", "DELETE"),
            http("the member is gone", A + "/{first}"),
            http("the removed one stays", A + "/{second}"),
        ],
    },
    {
        "name": "projects: usage of members that ran",
        "no_files": True,
        "llm": [completion("Done.", 1), completion("Done too.", 2, prompt=2000, completion_tokens=50)],
        "steps": [
            PROJECTS_ON,
            create("a member that runs", "first", message="Do it.", tags={"project": P1}),
            wait("first"),
            create("another", "second", message="Do that.", tags={"project": P1}),
            wait("second"),
            http("the project", P, "POST", {"name": "Alpha"}),
            http("the usage", P + "/" + P1 + "/usage"),
            http("the board", P + "/" + P1 + "/conversations"),
            http("summaries", P + "/summaries"),
        ],
    },
    {
        # A member another server owns cannot be archived: the project's
        # archive fails and leaves it open, to retry.
        "name": "projects: an archive a member refuses",
        "no_files": True,
        "llm": [],
        "steps": [
            PROJECTS_ON,
            create("a member", "first", tags={"project": P1}),
            http("the project", P, "POST", {"name": "Alpha"}),
            {"op": "restart", "name": "the member is not loaded"},
            {"op": "hold_lease", "name": "another server owns it", "conv": "first"},
            http("the archive fails", P + "/" + P1 + "/archive", "POST"),
            http("the project is still open", P + "/" + P1),
            http("the member is not archived", A + "/{first}"),
            {"op": "hold_lease", "name": "the other server is gone", "conv": "first", "held": False},
            http("the archive, retried", P + "/" + P1 + "/archive", "POST"),
            http("the member is archived", A + "/{first}"),
        ],
    },
    {
        "name": "projects: memory",
        "llm": [],
        "steps": [
            PROJECTS_ON,
            http("the project", P, "POST", {"name": "Alpha"}),
            http("no memory yet", P + "/" + P1 + "/memory"),
            http("no index yet", P + "/" + P1 + "/memory/MEMORY.md"),
            http("an unknown project", P + "/" + PROJECT_IDS[5] + "/memory"),
            http("a bad project id", P + "/nope/memory"),
            http("the index in lowercase", P + "/" + P1 + "/memory/memory.md"),
            http("the index in capitals", P + "/" + P1 + "/memory/MEMORY.MD", "PUT", {"content": "x"}),
            http("not markdown", P + "/" + P1 + "/memory/notes.txt"),
            http("a capital in a topic", P + "/" + P1 + "/memory/Notes.md"),
            http("no content", P + "/" + P1 + "/memory/MEMORY.md", "PUT", {}),
            http("a bad id and no content", P + "/nope/memory/MEMORY.md", "PUT", {}),
            http("the index", P + "/" + P1 + "/memory/MEMORY.md", "PUT", {"content": INDEX_V1}),
            http("the index again, as new", P + "/" + P1 + "/memory/MEMORY.md", "PUT", {"content": "Other."}),
            http("a stale revision", P + "/" + P1 + "/memory/MEMORY.md", "PUT", {"content": "Other.", "base_revision": "0000000000000000"}),
            http("the index, updated", P + "/" + P1 + "/memory/MEMORY.md", "PUT", {"content": INDEX_V2, "base_revision": revision(INDEX_V1)}),
            http("a topic", P + "/" + P1 + "/memory/deploy-notes.md", "PUT", {"content": "Deploy from main.\n🚀 café\n"}),
            http("a topic that sorts first", P + "/" + P1 + "/memory/a.md", "PUT", {"content": ""}),
            http("too large", P + "/" + P1 + "/memory/big.md", "PUT", {"content": "x" * (64 * 1024 + 1)}),
            http("the largest", P + "/" + P1 + "/memory/big.md", "PUT", {"content": "y" * (64 * 1024)}),
            http("listed, the index first", P + "/" + P1 + "/memory"),
            http("the topic", P + "/" + P1 + "/memory/deploy-notes.md"),
            http("a stale delete", P + "/" + P1 + "/memory/deploy-notes.md?base_revision=ffffffffffffffff", "DELETE"),
            http("deleted at its revision", P + "/" + P1 + "/memory/big.md?base_revision=" + revision("y" * (64 * 1024)), "DELETE"),
            http("deleted", P + "/" + P1 + "/memory/a.md", "DELETE"),
            http("deleted twice", P + "/" + P1 + "/memory/a.md", "DELETE"),
            http("a bad name deleted", P + "/" + P1 + "/memory/A.md", "DELETE"),
            http("archived", P + "/" + P1 + "/archive", "POST"),
            http("still readable", P + "/" + P1 + "/memory/MEMORY.md"),
            http("but read-only", P + "/" + P1 + "/memory/MEMORY.md", "PUT", {"content": "Late.", "base_revision": revision(INDEX_V2)}),
            http("no delete either", P + "/" + P1 + "/memory/deploy-notes.md", "DELETE"),
            {"op": "http", "name": "turn projects off", "method": "PATCH", "path": "/api/settings/experimental/projects", "body": {"enabled": False}},
            http("off", P + "/" + P1 + "/memory"),
        ],
    },
    {
        "name": "projects: a member's transcript",
        "no_files": True,
        "llm": [
            tool_reply(
                [call("call_fin_1", "finish", {"message": "  Finished ✓.  ", "summary": "finish", "security_risk": "LOW"})],
                1,
                "Wrapping up.",
            ),
            completion("Still here.", 2, 1500, 10),
        ],
        "steps": [
            PROJECTS_ON,
            create("a member", "first", message=LONG_MESSAGE, tags={"project": P1}),
            wait("first"),
            http("a second message", A + "/{first}/events", "POST", message("Anything else?"), True),
            wait("first"),
            create("one outside", "second"),
            http("the project", P, "POST", {"name": "Alpha"}),
            http("the transcript", P + "/" + P1 + "/conversations/{first}/messages"),
            http("the last two", P + "/" + P1 + "/conversations/{first}/messages?limit=2"),
            http("a zero limit", P + "/" + P1 + "/conversations/{first}/messages?limit=0"),
            http("a limit too high", P + "/" + P1 + "/conversations/{first}/messages?limit=101"),
            http("a limit that is no number", P + "/" + P1 + "/conversations/{first}/messages?limit=many"),
            http("bad ids", P + "/nope/conversations/nope/messages"),
            http("not a member", P + "/" + P1 + "/conversations/{second}/messages"),
            http("an unknown conversation", P + "/" + P1 + "/conversations/" + PROJECT_IDS[5] + "/messages"),
            http("an unknown project", P + "/" + PROJECT_IDS[5] + "/conversations/{first}/messages"),
            {"op": "restart", "name": "the member is not loaded"},
            http("read after a restart", P + "/" + P1 + "/conversations/{first}/messages?limit=3"),
            http("the member archived", A + "/{first}/archive", "POST"),
            http("an archived member's transcript", P + "/" + P1 + "/conversations/{first}/messages?limit=1"),
        ],
    },
    {
        "name": "projects: artifacts and channels",
        "llm": [],
        "files": {
            "{root}/ws/first/report.md": {"text": "# Report\n\nAll good.\n"},
            "{root}/outside.txt": {"text": "not yours\n"},
        },
        "steps": [
            PROJECTS_ON,
            create("a member", "first", tags={"project": P1}),
            create("one outside", "second"),
            http("the project", P, "POST", {"name": "Alpha"}),
            http("no artifacts", AR),
            upload("an upload", AR, "notes.txt", "hello\n"),
            upload("the same name, as new", AR, "notes.txt", "other\n"),
            upload("the next version", AR, "notes.txt", "hello again\n", base_version="1"),
            upload("the same bytes, a stale base", AR, "notes.txt", "hello again\n", base_version="1"),
            upload("named in the form", AR, "draft.bin", "draft\n", name="Report (final).md"),
            upload("a hidden name", AR, "x.txt", "x", name=".hidden"),
            upload("a reserved name", AR, "con.txt", "x"),
            upload("a name differing in case", AR, "NOTES.txt", "x"),
            upload("a bad base version", AR, "notes.txt", "x", base_version="one"),
            {"op": "http", "name": "no file", "method": "POST", "path": AR, "multipart": {"fields": {"name": "a.txt"}}},
            {**upload("acting for a member", AR, "by-agent.txt", "from the agent\n"), "headers": {"X-OpenHands-Conversation": "{first}"}},
            http("listed, newest first", AR),
            {**http("downloaded", AR + "/notes.txt"), "resp_headers": DOWNLOAD_HEADERS},
            http("its versions", AR + "/notes.txt/versions"),
            {**http("version 1", AR + "/notes.txt/versions/1"), "resp_headers": DOWNLOAD_HEADERS},
            http("no version 3", AR + "/notes.txt/versions/3"),
            http("a version that is no number", AR + "/notes.txt/versions/one"),
            http("an unknown artifact", AR + "/missing.txt"),
            http("a bad name", AR + "/.env"),
            http("saved from a member", AR + "/from-conversation", "POST", {"conversation_id": "{dashed:first}", "path": "report.md"}),
            http("a path outside", AR + "/from-conversation", "POST", {"conversation_id": "{dashed:first}", "path": "../../outside.txt"}),
            http("a missing file", AR + "/from-conversation", "POST", {"conversation_id": "{dashed:first}", "path": "nope.md"}),
            http("a folder", AR + "/from-conversation", "POST", {"conversation_id": "{dashed:first}", "path": "."}),
            http("not a member", AR + "/from-conversation", "POST", {"conversation_id": "{dashed:second}", "path": "x"}),
            http("an unknown channel", AR + "/from-conversation", "POST", {"conversation_id": "{dashed:first}", "path": "report.md", "channel": "nowhere"}),
            http("no channels", "/api/channels"),
            http("a channel", "/api/channels", "POST", {"name": "Marketing"}),
            http("a second channel", "/api/channels", "POST", {"name": "docs"}),
            http("the same, in lowercase", "/api/channels", "POST", {"name": "marketing"}),
            http("a blank channel", "/api/channels", "POST", {"name": "   "}),
            http("a bad channel name", "/api/channels", "POST", {"name": "a/b"}),
            http("too long", "/api/channels", "POST", {"name": "x" * 49}),
            http("filed, any case", AR + "/notes.txt/channel", "PUT", {"channel": "marketing"}),
            http("filed in an unknown channel", AR + "/notes.txt/channel", "PUT", {"channel": "sales"}),
            http("an unknown artifact filed", AR + "/missing.txt/channel", "PUT", {"channel": "docs"}),
            http("no channel given", AR + "/notes.txt/channel", "PUT", {}),
            http("saved again, filed", AR + "/from-conversation", "POST", {"conversation_id": "{dashed:first}", "path": "report.md", "channel": "DOCS"}),
            http("channels with counts", "/api/channels"),
            http("a channel's artifacts", "/api/channels/MARKETING/artifacts"),
            http("an unknown channel's artifacts", "/api/channels/sales/artifacts"),
            http("a channel deleted", "/api/channels/marketing", "DELETE"),
            http("deleted twice", "/api/channels/marketing", "DELETE"),
            http("its artifact unfiled", AR + "/notes.txt/versions"),
            http("taken out of a channel", AR + "/report.md/channel", "PUT", {"channel": None}),
            http("an artifact deleted", AR + "/draft.bin", "DELETE"),
            http("one deleted", AR + "/notes.txt", "DELETE"),
            http("deleted twice", AR + "/notes.txt", "DELETE"),
            http("gone", AR + "/notes.txt/versions"),
            http("archived", P + "/" + P1 + "/archive", "POST"),
            upload("no uploads to an archived project", AR, "late.txt", "late\n"),
            http("still listed", AR),
            http("unknown project", P + "/" + PROJECT_IDS[5] + "/artifacts"),
            {"op": "http", "name": "turn projects off", "method": "PATCH", "path": "/api/settings/experimental/projects", "body": {"enabled": False}},
            http("channels are off too", "/api/channels"),
        ],
    },
    {
        "name": "projects: artifact comments",
        "llm": [],
        "steps": [
            PROJECTS_ON,
            create("a member", "first", tags={"project": P1}),
            http("the project", P, "POST", {"name": "Alpha"}),
            upload("a plan", AR, "plan.md", "# Plan\n\nShip **the beta** on Friday.\nKeep `order_id` stable.\n"),
            upload("not markdown", AR, "data.csv", "a,b\n"),
            http("no comments yet", CM),
            http("a thread on a quote", AR + "/plan.md/comments", "POST", {"body": "Which Friday?", "anchor": {"quote": "the beta on Friday", "prefix": "Ship ", "suffix": "."}}),
            {**http("a thread on the whole file", AR + "/plan.md/comments", "POST", {"body": "Looks good.", "version": 0}), "headers": {"X-OpenHands-Conversation": "{first}"}},
            http("a quote on code", AR + "/plan.md/comments", "POST", {"body": "Rename?", "anchor": {"quote": "order_id"}}),
            http("a reply", AR + "/plan.md/comments", "POST", {"body": "The 9th.", "parent_id": "beef00010000"}),
            http("a reply to the reply", AR + "/plan.md/comments", "POST", {"body": "Thanks.", "parent_id": "beef00070000", "anchor": {"quote": "ignored"}}),
            http("an unknown parent", AR + "/plan.md/comments", "POST", {"body": "?", "parent_id": "nope"}),
            http("a future version", AR + "/plan.md/comments", "POST", {"body": "?", "version": 2}),
            http("a negative version", AR + "/plan.md/comments", "POST", {"body": "?", "version": -1}),
            http("an empty body", AR + "/plan.md/comments", "POST", {"body": ""}),
            http("a too long quote", AR + "/plan.md/comments", "POST", {"body": "x", "anchor": {"quote": "q" * 2001}}),
            http("on a csv", AR + "/data.csv/comments", "POST", {"body": "x"}),
            http("on an unknown artifact", AR + "/none.md/comments", "POST", {"body": "x"}),
            http("on a bad name", AR + "/.x.md/comments"),
            http("the threads", CM),
            http("resolved through a reply", AR + "/plan.md/comments" + "/beef00070000/resolve", "POST"),
            http("an unknown comment resolved", AR + "/plan.md/comments" + "/nope/resolve", "POST"),
            upload("the plan rewritten", AR, "plan.md", "# Plan\n\nShip it on Monday.\nKeep `order_id` stable.\n", base_version="1"),
            http("an old quote is outdated", CM),
            http("reopened", AR + "/plan.md/comments" + "/beef00010000/reopen", "POST"),
            http("the threads after", CM),
            http("the plan deleted with its comments", AR + "/plan.md", "DELETE"),
            upload("a new plan", AR, "plan.md", "# Plan\n"),
            http("no comments carried over", CM),
            http("archived", P + "/" + P1 + "/archive", "POST"),
            http("no comments on an archived project", AR + "/plan.md/comments", "POST", {"body": "late"}),
            http("but readable", CM),
        ],
    },
    {
        # A project started with its coordinator, as Canvas creates one: the
        # predefined coordinator profile made from the active profile, the
        # coordinator's prompt preset, its <PROJECT> block and the project
        # tools in its first LLM request.
        "name": "projects: a coordinator",
        "config": {"coordinator_ids": ["coord", "coord2"], "profile_ids": ["pcoord"]},
        "files": {
            "{root}/persist/agent-profiles/qa-canvas.json": {
                "text": json.dumps(
                    {"schema_version": 4, "agent_kind": "openhands", "id": IDS["pcanvas"], "name": "qa-canvas", "revision": 3, "llm_profile_ref": "qa-run", "persona": "A terse helper.",
                     "tools": [{"name": "terminal"}, {"name": "file_editor"}, {"name": "task_tracker"}, {"name": "start_child_conversation"}]}
                )
            },
            # Names an LLM profile that was never saved: its launch fails.
            "{root}/persist/agent-profiles/qa-missing.json": {
                "text": json.dumps(
                    {"schema_version": 4, "agent_kind": "openhands", "id": IDS["pdelegate"], "name": "qa-missing", "revision": 1, "llm_profile_ref": "missing-ordinary-model"}
                )
            },
        },
        "llm": [streamed(["I coordinate ", "this project."], 1)],
        "steps": [
            PROJECTS_ON,
            http("an LLM profile", "/api/profiles/qa-run", "POST", {"llm": llm(), "include_secrets": True}),
            http("an unknown coordinator profile", P, "POST", {"name": "Alpha", "coordinator": {"agent_profile_id": "ffffffff-ffff-ffff-ffff-ffffffffffff"}}),
            http("an unknown source conversation", P, "POST", {"name": "Alpha", "coordinator": {"source_conversation_id": "ffffffff-ffff-ffff-ffff-ffffffffffff"}}),
            http("a blank working dir", P, "POST", {"name": "Alpha", "coordinator": {"working_dir": ""}}),
            http("another runtime", P, "POST", {"name": "Alpha", "coordinator": {"conversation_runtime": "docker"}}),
            http("no profile to run", P, "POST", {"name": "Alpha", "coordinator": {"title": "Alpha"}}),
            http("nothing was kept", P),
            http("the profile is active", "/api/agent-profiles/{dashed:pcanvas}/activate", "POST"),
            http(
                "the project with its coordinator",
                P,
                "POST",
                {
                    "name": "  Beta \n release ",
                    "description": " Ship the beta. ",
                    "coordinator": {"title": "Beta", "tags": {"clientsource": "canvas"}, "confirmation_policy": {"kind": "NeverConfirm"}, "max_iterations": 50},
                },
            ),
            http("a profile whose LLM profile is missing", P, "POST", {"name": "Gamma", "coordinator": {"agent_profile_id": "{dashed:pdelegate}"}}),
            http("only the started project is kept", P),
            http("the predefined profile", "/api/agent-profiles/project-coordinator"),
            http("the coordinator", A + "/{coord}"),
            http("the board", P + "/" + P2 + "/conversations"),
            http("a member's tags stay", A + "/{coord}", "PATCH", {"tags": {"clientsource": "other"}}),
            http("asked", A + "/{coord}/events", "POST", message("What is this project?"), async_=True),
            wait("coord"),
            http("its events", A + "/{coord}/events/search"),
            http("archived with its folder", P + "/" + P2 + "/archive", "POST"),
        ],
    },
    {
        # The coordinator's project tools: each calls the server's own
        # project routes (internal credential, acting conversation header).
        # message_worker's delivery wakes the coordinator when the worker's
        # turn ends (project_wake, not ported yet), so only its refusals run
        # here; a message sent by another conversation is posted directly.
        "name": "projects: the coordinator's tools",
        "config": {"coordinator_ids": ["coord"], "profile_ids": ["pcoord"]},
        "files": {
            "{root}/persist/agent-profiles/qa-canvas.json": {
                "text": json.dumps(
                    {"schema_version": 4, "agent_kind": "openhands", "id": IDS["pcanvas"], "name": "qa-canvas", "revision": 3, "llm_profile_ref": "qa-run",
                     "tools": [{"name": "terminal"}, {"name": "file_editor"}, {"name": "task_tracker"}]}
                )
            },
        },
        "llm": [
            streamed_tool_calls(
                [
                    [{"index": i, **c}]
                    for i, c in enumerate(
                        [
                            call("t01", "list_workers", {}),
                            call("t02", "read_project_memory", {"name": "notes.md"}),
                            call("t03", "update_project_memory", {"name": "notes.md", "content": "# Notes\n\nShip on Friday.\n"}),
                            call("t04", "read_project_memory", {"name": "notes.md"}),
                            call("t05", "update_project_memory", {"name": "notes.md", "content": "stale", "base_revision": "0000000000000000"}),
                            call("t06", "update_project_memory", {"name": "..", "content": "x"}),
                            call("t07", "list_channels", {}),
                            call("t08", "list_artifacts", {}),
                            call("t09", "read_artifact", {"name": "plan.md"}),
                            call("t10", "reply_artifact_comment", {"name": "plan.md", "comment_id": "beef00010000", "body": "Shortened."}),
                            call("t11", "resolve_artifact_comment", {"name": "plan.md", "comment_id": "beef00010000"}),
                            call("t12", "resolve_artifact_comment", {"name": "plan.md", "comment_id": "nope"}),
                            editor("t13", "create", "{root}/workspace/projects/" + P1 + "/report.md", file_text="# Report\n\nAll good.\n"),
                            call("t14", "write_artifact", {"path": "report.md"}),
                            call("t15", "write_artifact", {"path": "report.md", "base_version": 7}),
                            call("t16", "write_artifact", {"path": "report.md", "name": "second.md", "channel": "nope"}),
                            call("t17", "write_artifact", {"path": "../outside.txt"}),
                            call("t18", "read_artifact", {"name": "report.md", "path": "copies/report.md"}),
                            call("t19", "read_artifact", {"name": "report.md"}),
                            call("t20", "read_artifact", {"name": "missing.md"}),
                            call("t21", "list_artifacts", {}),
                            call("t22", "read_worker", {"conversation_id": IDS["first"], "limit": 5}),
                            call("t23", "read_worker", {"conversation_id": IDS["coord"]}),
                            call("t24", "read_worker", {"conversation_id": "nope"}),
                            call("t25", "message_worker", {"conversation_id": "nope", "message": "Hi."}),
                            call("t26", "message_worker", {"conversation_id": IDS["third"], "message": "Hi."}),
                        ]
                    )
                ],
                1,
            ),
            streamed(["All checked."], 2),
        ],
        "steps": [
            PROJECTS_ON,
            http("an LLM profile", "/api/profiles/qa-run", "POST", {"llm": llm(), "include_secrets": True}),
            http("the profile is active", "/api/agent-profiles/{dashed:pcanvas}/activate", "POST"),
            create("a worker", "first", tags={"project": P1}, title="Draft the notes"),
            create("another worker", "second", tags={"project": P1}),
            create("one outside", "third", title="Elsewhere"),
            http("the project", P, "POST", {"name": "Alpha", "coordinator": {"title": "Alpha"}}),
            upload("an artifact", AR, "plan.md", "# Plan\n\nShip it.\n"),
            http("a comment on it", AR + "/plan.md/comments", "POST", {"body": "Please shorten."}),
            http("from the coordinator", A + "/{first}/events", "POST", {**message("Start with the outline.", run=False), "sender_conversation_id": "{dashed:coord}"}),
            http("from another worker", A + "/{first}/events", "POST", {**message("I have the data.", run=False), "sender_conversation_id": "{dashed:second}"}),
            http("from outside the project", A + "/{first}/events", "POST", {**message("Hello.", run=False), "sender_conversation_id": "{dashed:third}"}),
            http("to outside the project", A + "/{third}/events", "POST", {**message("Hello.", run=False), "sender_conversation_id": "{dashed:coord}"}),
            http("to itself", A + "/{first}/events", "POST", {**message("Hello.", run=False), "sender_conversation_id": "{dashed:first}"}),
            http("from nobody", A + "/{first}/events", "POST", {**message("Hello.", run=False), "sender_conversation_id": "ffffffff-ffff-ffff-ffff-ffffffffffff"}),
            http("the worker's events", A + "/{first}/events/search"),
            http("asked", A + "/{coord}/events", "POST", message("Check the project."), async_=True),
            wait("coord"),
            http("its events", A + "/{coord}/events/search"),
            http("the artifacts", AR),
            http("the comments", AR + "/plan.md/comments"),
            http("the memory", P + "/" + P1 + "/memory"),
        ],
    },
    {
        # A member's turn ends: the coordinator hears of it (project_wake).
        # The workers' model is the fake's worker lane, so the coordinator
        # and a worker running at once never take each other's replies.
        "name": "projects: the coordinator hears back",
        "config": {"coordinator_ids": ["coord"], "profile_ids": ["pcoord"], "secret_key": "actor-box-qa-restart-key"},
        "no_files": True,
        "files": {
            "{root}/persist/agent-profiles/qa-canvas.json": {
                "text": json.dumps(
                    {"schema_version": 4, "agent_kind": "openhands", "id": IDS["pcanvas"], "name": "qa-canvas", "revision": 3, "llm_profile_ref": "qa-run",
                     "tools": [{"name": "terminal"}, {"name": "file_editor"}, {"name": "task_tracker"}]}
                )
            },
        },
        "llm": [
            streamed_tool_calls(
                [[{"index": 0, **call("m01", "message_worker", {"conversation_id": IDS["first"], "message": "Draft the outline."})}]],
                1,
            ),
            streamed(["Asked the worker."], 2),
            streamed(["Noted the outline."], 3),
            streamed(["The second worker hit an error."], 4),
        ],
        # A worker's turns are judged (the judge copies the worker's LLM, so
        # it answers on this lane too); a coordinator's are not.
        "worker_llm": [
            gated(completion("Outline drafted.", 1)),
            judged(2),
            completion("Here is the timeline.", 3),
            judged(4),
            {"status": 400, "json": {"error": {"message": "The release plan is too long.", "type": "invalid_request_error"}}},
        ],
        "steps": [
            PROJECTS_ON,
            http("an LLM profile", "/api/profiles/qa-run", "POST", {"llm": llm(), "include_secrets": True}),
            http("the profile is active", "/api/agent-profiles/{dashed:pcanvas}/activate", "POST"),
            create("a worker", "first", llm_extra={"base_url": "{llm}/worker/v1"}, tools=["think"], tags={"project": P1}, title="Outline"),
            create("a second worker", "second", llm_extra={"base_url": "{llm}/worker/v1"}, tools=["think"], tags={"project": P1}),
            http("the project", P, "POST", {"name": "Alpha", "coordinator": {"title": "Alpha"}}),
            # A live conversation is followed from when it goes live, and the
            # workers went live before their project existed: a restart makes
            # them wake as members.
            {"op": "restart", "name": "the workers wake as members"},
            http("asked", A + "/{coord}/events", "POST", message("Get the outline started."), async_=True),
            wait("coord"),
            {"op": "release", "name": "the worker answers"},
            wait("first"),
            {"op": "llm_requests", "name": "the update woke the coordinator", "count": 3},
            wait("coord"),
            http("the coordinator heard back", A + "/{coord}/events/search?limit=100"),
            http("the user writes in the worker", A + "/{first}/events", "POST", message("Add a timeline."), async_=True),
            wait("first"),
            {"op": "sleep", "name": "the copies reach the coordinator", "seconds": 1.5},
            http("copies, without a run", A + "/{coord}/events/search?limit=100"),
            http("the coordinator asks the second worker", A + "/{second}/events", "POST", {**message("Plan the release."), "sender_conversation_id": "{dashed:coord}"}),
            wait("second"),
            {"op": "llm_requests", "name": "the stop woke the coordinator", "count": 4},
            wait("coord"),
            http("the stop", A + "/{coord}/events/search?limit=100"),
            http("the board", P + "/" + P1 + "/conversations"),
        ],
    },
    {
        # The coordinator starts a worker (POST .../children through the
        # start_child_conversation tool). The worker runs the project's
        # worker profile, whose model is the fake's worker lane.
        "name": "projects: the coordinator starts a worker",
        "config": {"coordinator_ids": ["coord", "worker"], "profile_ids": ["pcoord"]},
        "no_files": True,
        "files": {
            "{root}/persist/agent-profiles/qa-canvas.json": {
                "text": json.dumps(
                    {"schema_version": 4, "agent_kind": "openhands", "id": IDS["pcanvas"], "name": "qa-canvas", "revision": 3, "llm_profile_ref": "qa-run",
                     "tools": [{"name": "terminal"}, {"name": "file_editor"}, {"name": "task_tracker"}]}
                )
            },
            "{root}/persist/agent-profiles/qa-worker.json": {
                "text": json.dumps(
                    {"schema_version": 4, "agent_kind": "openhands", "id": IDS["pworker"], "name": "qa-worker", "revision": 1, "llm_profile_ref": "qa-worker",
                     "tools": [{"name": "think"}]}
                )
            },
        },
        "llm": [
            streamed_tool_calls(
                [
                    [{"index": 0, **call("c01", "start_child_conversation", {"task": ""})}],
                    [{"index": 1, **call("c02", "start_child_conversation", {"task": "Draft the outline.", "title": "Outline"})}],
                ],
                1,
            ),
            streamed(["Started the worker."], 2),
            streamed(["Noted the outline."], 3),
        ],
        "worker_llm": [
            gated(streamed(["Outline drafted."], 1)),
            judged(2),
        ],
        "steps": [
            PROJECTS_ON,
            http("an LLM profile", "/api/profiles/qa-run", "POST", {"llm": llm(), "include_secrets": True}),
            http("the worker's LLM profile", "/api/profiles/qa-worker", "POST", {"llm": llm(base_url="{llm}/worker/v1"), "include_secrets": True}),
            http("the profile is active", "/api/agent-profiles/{dashed:pcanvas}/activate", "POST"),
            http("the project", P, "POST", {"name": "Alpha", "worker_agent_profile_id": "{dashed:pworker}", "coordinator": {"title": "Alpha"}}),
            http("no task", A + "/{coord}/children", "POST", {}),
            http("an unknown parent", A + "/{dashed:first}/children", "POST", {"task": "Draft."}),
            http("asked", A + "/{coord}/events", "POST", message("Start a worker on the outline."), async_=True),
            wait("coord"),
            http("the coordinator's tool results", A + "/{coord}/events/search?kind=ObservationEvent"),
            http("the worker", A + "/{worker}"),
            http("a worker cannot start one", A + "/{worker}/children", "POST", {"task": "Draft."}),
            {"op": "release", "name": "the worker answers"},
            wait("worker"),
            {"op": "llm_requests", "name": "the update woke the coordinator", "count": 3},
            wait("coord"),
            http("the worker's events", A + "/{worker}/events/search?limit=100"),
            http("the board", P + "/" + P1 + "/conversations"),
        ],
    },
]

def main():
    _ordering_cases()
    os.umask(UMASK)
    only = sys.argv[1:] or None
    # Held until the process exits: a replay or another recording on this
    # machine waits for it instead of sharing `ROOT`.
    lock = open(LOCK, "a")
    fcntl.flock(lock, fcntl.LOCK_EX)
    fake = FakeLLM()
    out = {
        "generated_from": {
            "openhands-sdk": version("openhands-sdk"),
            "openhands-agent-server": version("openhands-agent-server"),
            "litellm": version("litellm"),
        },
        "session_key": SESSION_KEY,
        "ids": IDS,
        "project_ids": PROJECT_IDS,
        "auth_key": {"kid": AUTH_KID, "jwk": AUTH_JWK},
        "scenarios": [run_ordered(fake, s) for s in SCENARIOS + TOOL_SCENARIOS + TERMINAL_SCENARIOS + TITLE_SCENARIOS + CLIENT_SCENARIOS + MCP_SCENARIOS + RESEND_SCENARIOS + MCP_HTTP_SCENARIOS + GATE_SCENARIOS + SWITCH_SCENARIOS + ROUTER_SCENARIOS + MCP_ADD_SCENARIOS + CONDENSER_SCENARIOS + INTELLIGENT_UI_SCENARIOS + GOAL_SCENARIOS + INBOX_SCENARIOS + PROJECT_SCENARIOS + STUCK_SCENARIOS + MENTION_SCENARIOS + CHILD_SCENARIOS + ASK_SCENARIOS + REACTION_SCENARIOS + WORKTREE_SCENARIOS + HOOK_SCENARIOS + FORK_SCENARIOS if only is None or s["name"] in only],
    }
    shutil.rmtree(ROOT, ignore_errors=True)
    json.dump(out, sys.stdout, indent=1, ensure_ascii=False)
    print()
    sys.stdout.flush()
    os._exit(0)


if __name__ == "__main__":
    main()
