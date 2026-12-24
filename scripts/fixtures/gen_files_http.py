"""Record the Python server's file routes, for actor-box tests.

`file_discovery_router` (`GET /api/file/home`, `GET /api/file/search_subdirs`)
and `file_router` (`POST /api/file/upload`, `GET /api/file/download`,
`POST /api/file/create_directory`, `GET /api/file/download-trajectory/{id}`,
`GET /api/file/archive`), with the file access policy they use.

Each scenario lays down a fresh tree in a temporary directory, `{root}`:

- `{root}/home`, the server user's home (`HOME`, so `Path.home()`);
- `{root}/srv/workspace`, the workspace root, holding the conversations
  directory, the bash events directory, the worktree root, the persistence
  directory (`OH_PERSISTENCE_DIR`) and the config file
  (`OPENHANDS_AGENT_SERVER_CONFIG_PATH`), which the policy protects;
- `{root}/outside`, outside the root.

Every entry is described in the fixture (`tree`: folders, files with their
bytes and mtimes, symlinks, FIFOs) so actor-box lays down the same tree. A
scenario's `config` may move the workspace root or the worktree root, and
`immutable` names folders made immutable (`chattr +i`, which refuses even
root) for the permission errors.

Steps are sent in order to an in-process server (`create_app`, FastAPI's
TestClient). Each records the status, the headers (an ETag becomes
`<etag>`, a multipart boundary `<boundary>`) and the body (JSON, text, or
base64 when not UTF-8). A zip answer is recorded as its entries (name,
contents) in archive order. Upload bodies are multipart bytes built here,
with a fixed boundary, so both sides send the same bytes. At the end the
tree under `{root}` is recorded again (`after`), leaving out what the
server's own stores write (the conversations, bash events and persistence
directories' contents, except the conversation folders the trajectory
steps read).

The temporary directory becomes `{root}` everywhere (in a step's path also
URL-encoded, `%7Broot%7D`); a `Last-Modified` other than the tree's fixed
mtime becomes `<now>` and a zip's `Content-Length` `<length>`. Nothing else
varies.

Steps authenticate with `auth`: "key" (the session key, the default),
"none", or "write" / "read" (a signed token with the `api` or `api:read`
scope; each side signs its own).

Run with the agent-server's venv:
  cd /tmp
  OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_files_http.py > $ACTOR_BOX/test/fixtures/files_http.json
"""

import base64
import io
import json
import os
import re
import stat
import subprocess
import sys
import tempfile
import time
import zipfile

os.environ["TZ"] = "UTC"
time.tzset()

from importlib.metadata import version  # noqa: E402
from pathlib import Path  # noqa: E402

from fastapi.testclient import TestClient  # noqa: E402
from joserfc import jwk, jwt  # noqa: E402

from openhands.agent_server.api import create_app  # noqa: E402
from openhands.agent_server.config import Config  # noqa: E402

SESSION_KEY = "qa-files-session-key"
BOUNDARY = "qa-boundary-7MA4YWxkTrZu0gW"
MTIME = 1_700_000_000
CONV = "c0ffee01000040008000000000000001"
CONV_DASHED = "c0ffee01-0000-4000-8000-000000000001"

signing_key = jwk.ECKey.generate_key("P-384")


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


# -- the tree ----------------------------------------------------------------

W = "srv/workspace"
P = W + "/project"

SECRETS_STATE = json.dumps(
    {
        "id": CONV_DASHED,
        "agent": {"llm": {"model": "m", "api_key": "sk-plain", "aws_secret_access_key": "", "base_url": "http://x"}},
        "secret_registry": {"secret_sources": {"TOKEN": {"kind": "StaticSecret", "value": "gAAAAABfernet-token=="}}},
        "list": ["gAAAAAB-in-a-list", "**********", "plain", 1.5, None, True],
        "llm_api_key": "**********",
        "nested": [{"aws_session_token": "tok", "api_key": None, "api_key2": "kept"}],
        "unicode": "\u00fcn\u00ef \U0001f600",
    },
    indent=2,
    ensure_ascii=False,
)


def base_tree():
    """The tree every scenario starts from: (kind, relative path, extra)."""
    entries = [
        ("dir", "home", {}),
        ("dir", "home/Documents", {}),
        ("dir", "home/projects", {}),
        ("dir", "home/Zeta", {}),
        ("dir", "home/alpha", {}),
        ("dir", "home/\u00fcn\u00ef", {}),
        ("dir", "home/.hidden", {}),
        # The browser tool's preload writes ~/.config/browseruse at startup.
        ("dir", "home/.config", {}),
        ("dir", "home/.ssh", {}),
        ("file", "home/.ssh/id_ed25519", {"text": "private key\n"}),
        ("file", "home/notes.txt", {"text": "notes\n"}),
        ("symlink", "home/link-to-projects", {"target": "projects"}),
        ("dir", "outside", {}),
        ("file", "outside/secret.txt", {"text": "outside the root\n"}),
        ("dir", "srv", {}),
        ("dir", W, {}),
        ("dir", W + "/conversations", {}),
        ("dir", W + "/bash_events", {}),
        ("dir", W + "/worktrees", {}),
        ("dir", W + "/.openhands", {}),
        ("file", W + "/config.json", {"text": "{}\n"}),
        ("dir", P, {}),
        ("file", P + "/readme.md", {"text": "# Project\n\nHello, world.\n"}),
        ("file", P + "/a b.txt", {"text": "spaced name\n"}),
        ("file", P + "/\u00fcn\u00ef \U0001f600.txt", {"text": "non-ASCII name\n"}),
        ("file", P + '/quote"d.txt', {"text": "quoted\n"}),
        ("file", P + "/binary.bin", {"b64": base64.b64encode(bytes(range(256))).decode()}),
        ("file", P + "/empty.txt", {"text": ""}),
        ("file", P + "/digits.txt", {"text": "0123456789abcdefghij"}),
        ("symlink", P + "/link-in", {"target": "readme.md"}),
        ("symlink", P + "/link-out", {"target": "../../../outside/secret.txt"}),
        ("symlink", P + "/link-dangling", {"target": "nowhere.txt"}),
        ("symlink", P + "/link-conversations", {"target": "../conversations"}),
        ("fifo", P + "/fifo", {}),
        ("dir", P + "/sub", {}),
        ("file", P + "/sub/deep.txt", {"text": "deep\n"}),
        ("dir", P + "/many", {}),
        ("dir", P + "/.git", {}),
        ("dir", P + "/node_modules", {}),
    ]
    for name in ["b", "A", "a", "C", "_x", "Foo", "foo", "\u00e9t\u00e9", "Zed", "10", "9", "~tilde", ".dot", ".Dot2"]:
        entries.append(("dir", P + "/many/" + name, {}))
    entries += [
        ("file", P + "/many/file.txt", {"text": "a file\n"}),
        ("symlink", P + "/many/lnk", {"target": "a"}),
    ]
    for i in range(12):
        entries.append(("dir", f"{P}/paged/d{i:02d}", {}))
    entries = [("dir", P + "/paged", {})] + entries
    return entries


def trajectory_tree():
    c = W + "/conversations/" + CONV
    return [
        ("dir", c, {}),
        ("file", c + "/meta.json", {"text": json.dumps({"id": CONV_DASHED, "title": "t", "api_key": "sk-meta"})}),
        ("file", c + "/base_state.json", {"text": SECRETS_STATE}),
        ("file", c + "/plain.json", {"text": '{"nothing": "secret", "n": 1}\n'}),
        ("file", c + "/broken.json", {"text": "{not json"}),
        ("file", c + "/latin1.json", {"b64": base64.b64encode(b'{"api_key": "\xff"}').decode()}),
        ("file", c + "/UPPER.JSON", {"text": '{"api_key":"sk-upper"}'}),
        ("file", c + "/.json", {"text": '{"api_key":"dotfile, no suffix"}'}),
        ("file", c + "/notes.txt", {"text": '{"api_key":"not json by suffix"}'}),
        ("file", c + "/state.tmp", {"text": "being written"}),
        ("file", c + "/log.jsonl", {"text": '{"api_key": "sk-1"}\n\n  {"a": 1}  \nnot json\r\n{"x": ["gAAAAAy"]}\r\n{"api_key": "sk-2"}'}),
        ("file", c + "/clean.jsonl", {"text": '{"a": 1}\n{"b": 2}\n'}),
        ("dir", c + "/events", {}),
        ("file", c + "/events/event-00000-x.json", {"text": json.dumps({"kind": "E", "api_key": "sk-ev", "f": 1.0, "big": 10**20})}),
        ("dir", c + "/acp", {}),
        ("file", c + "/acp/creds.json", {"text": '{"token": "secret"}'}),
        ("dir", c + "/acp-not", {}),
        ("file", c + "/acp-not/x.txt", {"text": "kept"}),
        ("dir", c + "/dir.tmp", {}),
        ("file", c + "/dir.tmp/inner.txt", {"text": "inside a .tmp folder"}),
        ("dir", c + "/a", {}),
        ("file", c + "/a/b", {"text": "a/b"}),
        ("file", c + "/a-c", {"text": "a-c"}),
        ("symlink", c + "/link", {"target": "plain.json"}),
        ("symlink", c + "/dangling", {"target": "missing"}),
        ("dir", c + "/empty", {}),
        # A stale temp zip (removed) and a young one (kept).
        ("file", W + "/conversations/." + "a" * 32 + "-stale.zip", {"text": "old", "mtime": MTIME}),
        ("file", W + "/conversations/." + "b" * 32 + "-young.zip", {"text": "young", "mtime": "now"}),
        ("file", W + "/conversations/." + "c" * 31 + "-short.zip", {"text": "not a temp name", "mtime": MTIME}),
    ]


def lay_down(root, entries):
    for kind, rel, extra in entries:
        path = root / rel
        if kind == "dir":
            path.mkdir(parents=True, exist_ok=True)
        elif kind == "file":
            path.parent.mkdir(parents=True, exist_ok=True)
            data = base64.b64decode(extra["b64"]) if "b64" in extra else extra["text"].encode()
            path.write_bytes(data)
        elif kind == "symlink":
            path.symlink_to(extra["target"])
        elif kind == "fifo":
            os.mkfifo(path)
    # Mtimes last, so writing children does not move a folder's.
    for kind, rel, extra in entries:
        if kind in ("file", "dir") and extra.get("mtime") != "now":
            os.utime(root / rel, (MTIME, MTIME))


SKIP_AFTER = (W + "/conversations", W + "/bash_events", W + "/.openhands", "home/.config/browseruse")


def snapshot(root):
    out = []
    for path in sorted(root.rglob("*"), key=lambda p: str(p)):
        rel = str(path.relative_to(root))
        if any(rel == s or rel.startswith(s + "/") for s in SKIP_AFTER) and not rel.startswith(
            W + "/conversations/" + CONV
        ):
            continue
        if not git_kept(rel):
            continue
        st = path.lstat()
        if stat.S_ISLNK(st.st_mode):
            out.append({"path": rel, "kind": "symlink", "target": os.readlink(path)})
        elif stat.S_ISDIR(st.st_mode):
            out.append({"path": rel, "kind": "dir"})
        elif stat.S_ISFIFO(st.st_mode):
            out.append({"path": rel, "kind": "fifo"})
        else:
            out.append({"path": rel, "kind": "file", **content(path.read_bytes())})
    return out


# Creating a conversation runs `git init` in its workspace, and what that
# lays down depends on the installed git (its template folder, default
# branch). Keep only the layout every git makes: the `.git`, `objects` and
# `refs` folders.
def git_kept(rel):
    parts = rel.split("/")
    if ".git" not in parts[:-1]:
        return True
    below = parts[parts.index(".git") + 1 :]
    return len(below) == 1 and below[0] in ("objects", "refs")


def conversations_listing(root):
    d = root / W / "conversations"
    return sorted(p.name for p in d.iterdir()) if d.is_dir() else None


def content(data):
    try:
        return {"text": data.decode("utf-8")}
    except UnicodeDecodeError:
        return {"b64": base64.b64encode(data).decode()}


# -- recording ---------------------------------------------------------------

FIXED_DATE = "Tue, 14 Nov 2023 22:13:20 GMT"
ETAG = re.compile(r'"[0-9a-f]{32}"')
BOUNDARY_RE = re.compile(r"[0-9a-f]{26}")


def record_headers(response, root):
    out = []
    for k, v in response.headers.multi_items():
        k = k.lower()
        if k == "etag":
            v = ETAG.sub("<etag>", v)
        if k == "last-modified" and v != FIXED_DATE:
            v = "<now>"
        if k == "content-length" and response.content.startswith(b"PK"):
            v = "<length>"
        if k == "content-type" and v.startswith("multipart/byteranges"):
            v = BOUNDARY_RE.sub("<boundary>", v)
        out.append([k, v.replace(str(root), "{root}")])
    return out


def record_body(response, root):
    ctype = response.headers.get("content-type", "")
    data = response.content
    if ctype.startswith("application/json") and data:
        text = data.decode("utf-8").replace(str(root), "{root}")
        value = json.loads(text)
        if isinstance(value, dict) and "error_id" in value:
            value["error_id"] = "<error_id>"
        return {"json": value}
    if data.startswith(b"PK\x03\x04") or (data == b"PK\x05\x06" + bytes(18)):
        with zipfile.ZipFile(io.BytesIO(data)) as z:
            return {
                "zip": [
                    {"name": info.filename, **content(z.read(info))}
                    for info in z.infolist()
                ]
            }
    if ctype.startswith("multipart/byteranges"):
        data = re.sub(rb"[0-9a-f]{26}", b"<boundary>", data)
    return content(data)


def multipart(parts, boundary=BOUNDARY):
    """Multipart bytes: parts are (headers dict, bytes)."""
    out = b""
    for headers, data in parts:
        out += b"--" + boundary.encode() + b"\r\n"
        for k, v in headers.items():
            out += f"{k}: {v}\r\n".encode()
        out += b"\r\n" + data + b"\r\n"
    out += b"--" + boundary.encode() + b"--\r\n"
    return out


def file_part(data, filename="upload.bin", name="file", ctype="application/octet-stream"):
    disp = f'form-data; name="{name}"'
    if filename is not None:
        disp += f'; filename="{filename}"'
    headers = {"Content-Disposition": disp}
    if ctype:
        headers["Content-Type"] = ctype
    return (headers, data)


def run(scenario):
    root = Path(tempfile.mkdtemp(prefix="qa-files-")).resolve()
    workspace = root / W
    os.environ["HOME"] = scenario.get("home_env", "{root}/home").replace("{root}", str(root))
    os.environ["OH_PERSISTENCE_DIR"] = str(workspace / ".openhands")
    os.environ["OPENHANDS_AGENT_SERVER_CONFIG_PATH"] = str(workspace / "config.json")
    tree = base_tree() + (trajectory_tree() if scenario.get("trajectory") else []) + scenario.get("extra_tree", [])

    config = scenario.get("config", {})
    from urllib.parse import quote

    def sub(s):
        return s.replace("{root}", str(root)).replace("%7Broot%7D", quote(str(root), safe=""))

    kwargs = {
        "session_api_keys": [SESSION_KEY] if config.get("session_key", True) else [],
        "conversations_path": workspace / "conversations",
        "bash_events_dir": workspace / "bash_events",
        "workspace_path": workspace / "project",
        "workspace_root": Path(sub(config.get("workspace_root", "{root}/" + W))),
        "conversation_worktree_root": Path(sub(config.get("conversation_worktree_root", "{root}/" + W + "/worktrees"))),
    }
    if config.get("jwt"):
        kwargs["auth_public_keys"] = [
            {
                "kid": "qa-kid",
                "public_key": signing_key.as_pem(private=False).decode(),
                "issuer": "https://canvas.test",
                "audience": "agent-server",
            }
        ]

    steps = []
    with TestClient(create_app(Config(**kwargs)), raise_server_exceptions=False) as client:
        # Laid down after startup, so the server's conversation scan never
        # reads the trajectory folder.
        lay_down(root, tree)
        immutable = [root / p for p in scenario.get("immutable", [])]
        for p in immutable:
            subprocess.run(["chattr", "+i", str(p)], check=True)
        try:
            for step in scenario["steps"]:
                headers = {k: sub(v) for k, v in step.get("headers", {}).items()}
                auth = step.get("auth", "key")
                if auth == "key":
                    headers["X-Session-API-Key"] = SESSION_KEY
                elif auth in ("write", "read"):
                    headers["Authorization"] = "Bearer " + token("api" if auth == "write" else "api:read")
                body = None
                if "body" in step:
                    body = sub(step["body"]).encode()
                elif "body_b64" in step:
                    body = base64.b64decode(step["body_b64"])
                response = client.request(
                    step["method"], sub(step["path"]), headers=headers, content=body, follow_redirects=False
                )
                out = dict(step)
                out["status"] = response.status_code
                out["headers_out"] = record_headers(response, root)
                if step.get("setup"):
                    # Only the status: the answer holds ids and times.
                    out["headers_out"] = None
                    out["response"] = None
                elif step.get("zip_first"):
                    with zipfile.ZipFile(io.BytesIO(response.content)) as z:
                        out["response"] = {"zip_first": z.infolist()[0].filename}
                else:
                    out["response"] = record_body(response, root)
                if step.get("listing"):
                    out["conversations_after"] = conversations_listing(root)
                steps.append(out)
        finally:
            for p in immutable:
                subprocess.run(["chattr", "-i", str(p)], check=True)

    tree_out = []
    for kind, rel, extra in tree:
        extra = dict(extra)
        if extra.get("mtime") != "now":
            extra["mtime"] = MTIME
        tree_out.append({"kind": kind, "path": rel, **extra})

    return {
        "name": scenario["name"],
        "config": config,
        "immutable": scenario.get("immutable", []),
        "home_env": scenario.get("home_env", "{root}/home"),
        "tree": tree_out,
        "steps": steps,
        "after": snapshot(root),
    }


def step(name, method, path, **extra):
    return {"name": name, "method": method, "path": path, **extra}


def get(name, path, **extra):
    return step(name, "GET", path, **extra)


def upload(name, query, parts=None, raw=None, ctype=None, **extra):
    out = step(name, "POST", "/api/file/upload" + query, **extra)
    if parts is not None:
        data = multipart(parts)
        ctype = ctype or f"multipart/form-data; boundary={BOUNDARY}"
    else:
        data = raw
    if data is not None:
        try:
            out["body"] = data.decode("utf-8")
        except UnicodeDecodeError:
            out["body_b64"] = base64.b64encode(data).decode()
    if ctype:
        out.setdefault("headers", {})["Content-Type"] = ctype
    return out


R = "{root}"
WS = R + "/" + W
PJ = R + "/" + P
HOME = "/api/file/home"
SUB = "/api/file/search_subdirs"
DL = "/api/file/download"
MK = "/api/file/create_directory"
TRAJ = "/api/file/download-trajectory/"


def q(**params):
    from urllib.parse import urlencode

    return "?" + urlencode(params)


home_steps = [
    get("home", HOME),
    get("home with hidden", HOME + "?include_hidden=true"),
    get("home, include_hidden=0", HOME + "?include_hidden=0"),
    get("home, include_hidden=YES", HOME + "?include_hidden=YES"),
    get("home, include_hidden=off", HOME + "?include_hidden=off"),
    get("home, include_hidden bad", HOME + "?include_hidden=maybe"),
    get("home, include_hidden empty", HOME + "?include_hidden="),
    get("home, include_hidden twice (last wins)", HOME + "?include_hidden=false&include_hidden=true"),
    get("home, unknown parameter", HOME + "?other=1"),
    step("home, POST", "POST", HOME),
    step("home, HEAD", "HEAD", HOME),
    get("home, trailing slash (redirected)", HOME + "/?include_hidden=1", headers={"Host": "qa.test"}),
]

search_steps = [
    get("search the project", SUB + q(path=PJ)),
    get("search the workspace root (protected left out)", SUB + q(path=WS)),
    get("search home", SUB + q(path=R + "/home")),
    get("search home with hidden (protected .ssh left out)", SUB + q(path=R + "/home", include_hidden="true")),
    get("search many", SUB + q(path=PJ + "/many")),
    get("search many with hidden", SUB + q(path=PJ + "/many", include_hidden="1")),
    get("search many, limit 3", SUB + q(path=PJ + "/many", limit=3)),
    get("search many, page A", SUB + q(path=PJ + "/many", limit=3, page_id="A")),
    get("search many, page foo", SUB + q(path=PJ + "/many", limit=3, page_id="foo")),
    get("search many, page Foo", SUB + q(path=PJ + "/many", limit=3, page_id="Foo")),
    get("search many, lowercase legacy cursor", SUB + q(path=PJ + "/many", limit=3, page_id="zed")),
    get("search many, unknown cursor", SUB + q(path=PJ + "/many", limit=3, page_id="nope")),
    get("search many, empty cursor", SUB + q(path=PJ + "/many", limit=3, page_id="")),
    get("search many, last page", SUB + q(path=PJ + "/many", limit=3, page_id="~tilde")),
    get("search paged, limit 5", SUB + q(path=PJ + "/paged", limit=5)),
    get("search paged, page d05", SUB + q(path=PJ + "/paged", limit=5, page_id="d05")),
    get("search paged, page d10", SUB + q(path=PJ + "/paged", limit=5, page_id="d10")),
    get("search paged, limit 12 (exact)", SUB + q(path=PJ + "/paged", limit=12)),
    get("search paged, limit 100", SUB + q(path=PJ + "/paged", limit=100)),
    get("search: limit 0", SUB + q(path=PJ, limit=0)),
    get("search: limit 101", SUB + q(path=PJ, limit=101)),
    get("search: limit -1", SUB + q(path=PJ, limit=-1)),
    get("search: limit abc", SUB + q(path=PJ, limit="abc")),
    get("search: limit 2.0", SUB + q(path=PJ, limit="2.0")),
    get("search: limit 2.5", SUB + q(path=PJ, limit="2.5")),
    get("search: limit with spaces", SUB + q(path=PJ, limit=" 4 ")),
    get("search: include_hidden bad", SUB + q(path=PJ, include_hidden="x")),
    get("search: no path", SUB),
    get("search: no path, bad limit and flag", SUB + q(limit=0, include_hidden="x")),
    get("search: empty path", SUB + q(path="")),
    get("search: relative path", SUB + q(path="srv/workspace")),
    get("search: missing folder", SUB + q(path=PJ + "/missing")),
    get("search: a file", SUB + q(path=PJ + "/readme.md")),
    get("search: a symlink to a folder", SUB + q(path=R + "/home/link-to-projects")),
    get("search: through a symlink into protected", SUB + q(path=PJ + "/link-conversations")),
    get("search: the conversations folder", SUB + q(path=WS + "/conversations")),
    get("search: outside the root", SUB + q(path=R + "/outside")),
    get("search: dot-dot", SUB + q(path=PJ + "/sub/../many")),
    get("search: trailing slash and doubled slashes", SUB + "?path=" + PJ + "//many/"),
    get("search: dangling link", SUB + q(path=PJ + "/link-dangling")),
    get("search: fifo", SUB + q(path=PJ + "/fifo")),
]

reader_steps = [
    get("reader: search the project", SUB + q(path=PJ), auth="read"),
    get("reader: search the root", SUB + q(path=WS), auth="read"),
    get("reader: search outside", SUB + q(path=R + "/outside"), auth="read"),
    get("reader: search outside, missing", SUB + q(path=R + "/nowhere"), auth="read"),
    get("reader: search home", SUB + q(path=R + "/home"), auth="read"),
    get("reader: search protected", SUB + q(path=WS + "/conversations"), auth="read"),
    get("reader: search through a link to protected", SUB + q(path=PJ + "/link-conversations"), auth="read"),
    get("reader: search a link out of the root", SUB + q(path=PJ + "/link-home"), auth="read"),
    get("writer: search a link out of the root", SUB + q(path=PJ + "/link-home"), auth="write"),
    upload("reader: upload, unparsable body", "", raw=b"garbage", ctype=f"multipart/form-data; boundary={BOUNDARY}", auth="read"),
    get("reader: search missing inside", SUB + q(path=PJ + "/missing"), auth="read"),
    get("reader: relative", SUB + q(path="x"), auth="read"),
    get("reader: invalid limit", SUB + q(path=PJ, limit=0), auth="read"),
    get("reader: home", HOME, auth="read"),
    get("reader: download", DL + q(path=PJ + "/readme.md"), auth="read"),
    upload("reader: upload", q(path=PJ + "/r.txt"), [file_part(b"r")], auth="read"),
    step("reader: create_directory", "POST", MK + q(path=PJ + "/rdir"), auth="read"),
    get("reader: archive", "/api/file/archive" + q(path=PJ), auth="read"),
    get("reader: trajectory", TRAJ + CONV, auth="read"),
    get("writer: home", HOME, auth="write"),
    get("writer: search outside", SUB + q(path=R + "/outside"), auth="write"),
    get("writer: download", DL + q(path=PJ + "/readme.md"), auth="write"),
]

download_steps = [
    get("download a file", DL + q(path=PJ + "/readme.md")),
    get("download a binary file", DL + q(path=PJ + "/binary.bin")),
    get("download an empty file", DL + q(path=PJ + "/empty.txt")),
    get("download a spaced name", DL + q(path=PJ + "/a b.txt")),
    get("download a non-ASCII name", DL + q(path=PJ + "/\u00fcn\u00ef \U0001f600.txt")),
    get("download a quoted name", DL + q(path=PJ + '/quote"d.txt')),
    get("download a symlink inside (named as its target)", DL + q(path=PJ + "/link-in")),
    get("download a symlink out", DL + q(path=PJ + "/link-out")),
    get("download a dangling symlink", DL + q(path=PJ + "/link-dangling")),
    get("download through a link to protected", DL + q(path=PJ + "/link-conversations/x.json")),
    get("download a folder", DL + q(path=PJ + "/sub")),
    get("download the root", DL + q(path=WS)),
    get("download a fifo", DL + q(path=PJ + "/fifo")),
    get("download missing", DL + q(path=PJ + "/missing.txt")),
    get("download under a file", DL + q(path=PJ + "/readme.md/x")),
    get("download outside", DL + q(path=R + "/outside/secret.txt")),
    get("download outside, missing", DL + q(path=R + "/outside/missing")),
    get("download via dot-dot out", DL + q(path=PJ + "/../../../outside/secret.txt")),
    get("download via dot-dot in", DL + q(path=PJ + "/sub/../readme.md")),
    get("download the config file", DL + q(path=WS + "/config.json")),
    get("download in the conversations folder", DL + q(path=WS + "/conversations/x")),
    get("download in bash events", DL + q(path=WS + "/bash_events/x")),
    get("download in the persistence folder", DL + q(path=WS + "/.openhands/settings.json")),
    get("download home ssh (outside)", DL + q(path=R + "/home/.ssh/id_ed25519")),
    get("download /proc", DL + q(path="/proc/self/environ")),
    get("download relative", DL + q(path="readme.md")),
    get("download empty path", DL + q(path="")),
    get("download no path", DL),
    get("download a null byte", DL + "?path=" + PJ + "/a%00b"),
    get("download a long name", DL + q(path=PJ + "/" + "x" * 300)),
    get("download, range", DL + q(path=PJ + "/digits.txt"), headers={"Range": "bytes=2-5"}),
    get("download, suffix range", DL + q(path=PJ + "/digits.txt"), headers={"Range": "bytes=-3"}),
    get("download, open range", DL + q(path=PJ + "/digits.txt"), headers={"Range": "bytes=15-"}),
    get("download, two ranges", DL + q(path=PJ + "/digits.txt"), headers={"Range": "bytes=0-1,5-6"}),
    get("download, unsatisfiable range", DL + q(path=PJ + "/digits.txt"), headers={"Range": "bytes=50-60"}),
    get("download, malformed range", DL + q(path=PJ + "/digits.txt"), headers={"Range": "items=1-2"}),
    get(
        "download, if-range matches the date",
        DL + q(path=PJ + "/digits.txt"),
        headers={"Range": "bytes=0-0", "If-Range": "Tue, 14 Nov 2023 22:13:20 GMT"},
    ),
    get(
        "download, if-range does not match",
        DL + q(path=PJ + "/digits.txt"),
        headers={"Range": "bytes=0-0", "If-Range": "Mon, 01 Jan 2001 00:00:00 GMT"},
    ),
    get("download, if-none-match is ignored", DL + q(path=PJ + "/readme.md"), headers={"If-None-Match": "*"}),
    step("download, HEAD", "HEAD", DL + q(path=PJ + "/readme.md")),
    step("download, POST", "POST", DL + q(path=PJ + "/readme.md")),
]

upload_steps = [
    upload("upload a new file", q(path=PJ + "/up/new.txt"), [file_part(b"hello upload\n", "ignored-name.txt")]),
    get("download it back", DL + q(path=PJ + "/up/new.txt")),
    upload("upload over a file (truncates)", q(path=PJ + "/up/new.txt"), [file_part(b"short")]),
    upload("upload binary", q(path=PJ + "/up/bin.dat"), [file_part(bytes(range(256)) * 3)]),
    upload("upload empty", q(path=PJ + "/up/empty"), [file_part(b"")]),
    upload("upload deep parents", q(path=PJ + "/up/a/b/c/d.txt"), [file_part(b"deep")]),
    upload("upload outside the root (allowed)", q(path=R + "/outside/up.txt"), [file_part(b"out")]),
    upload("upload a non-ASCII path", q(path=PJ + "/up/\u00fcn\u00ef \U0001f600.txt"), [file_part(b"u")]),
    upload("upload with a trailing slash", q(path=PJ + "/up/slash/"), [file_part(b"slash")]),
    upload("upload doubled slashes", q(path=PJ + "//up//dbl.txt"), [file_part(b"dbl")]),
    upload("upload through dot-dot", q(path=PJ + "/up/x/../dd.txt"), [file_part(b"dd")]),
    upload("upload through a symlink", q(path=PJ + "/link-in"), [file_part(b"# via link\n")]),
    upload("upload onto a folder", q(path=PJ + "/sub"), [file_part(b"x")]),
    upload("upload under a file", q(path=PJ + "/readme.md/x.txt"), [file_part(b"x")]),
    upload("upload two levels under a file", q(path=PJ + "/readme.md/x/y.txt"), [file_part(b"x")]),
    upload("upload a relative path", q(path="rel/x.txt"), [file_part(b"x")]),
    upload("upload an empty path", q(path=""), [file_part(b"x")]),
    upload("upload a null byte", "?path=" + PJ + "/up/a%00b", [file_part(b"x")]),
    upload("upload a long name", q(path=PJ + "/up/" + "x" * 300), [file_part(b"x")]),
    upload("upload no path", "", [file_part(b"x")]),
    upload("upload no file part", q(path=PJ + "/up/nofile"), [file_part(b"x", name="other")]),
    upload("upload no path, no file", "", [file_part(b"x", name="other")]),
    upload("upload a part without a filename", q(path=PJ + "/up/nofilename"), [file_part(b"field", filename=None, ctype=None)]),
    upload(
        "upload two file parts (the last wins)",
        q(path=PJ + "/up/two.txt"),
        [file_part(b"first"), file_part(b"second")],
    ),
    upload(
        "upload with other fields",
        q(path=PJ + "/up/fields.txt"),
        [file_part(b"v", filename=None, ctype=None, name="path"), file_part(b"content")],
    ),
    upload("upload no body", q(path=PJ + "/up/nobody")),
    upload("upload a JSON body", q(path=PJ + "/up/json"), raw=b'{"file": "x"}', ctype="application/json"),
    upload(
        "upload urlencoded",
        q(path=PJ + "/up/form"),
        raw=b"file=abc",
        ctype="application/x-www-form-urlencoded",
    ),
    upload(
        "upload multipart without a boundary",
        q(path=PJ + "/up/nob"),
        raw=multipart([file_part(b"x")]),
        ctype="multipart/form-data",
    ),
    upload(
        "upload multipart with another boundary",
        q(path=PJ + "/up/other"),
        raw=multipart([file_part(b"x")]),
        ctype="multipart/form-data; boundary=different",
    ),
    upload(
        "upload multipart, quoted boundary",
        q(path=PJ + "/up/quoted.txt"),
        raw=multipart([file_part(b"quoted")]),
        ctype=f'multipart/form-data; boundary="{BOUNDARY}"',
    ),
    upload(
        "upload multipart, truncated",
        q(path=PJ + "/up/trunc"),
        raw=multipart([file_part(b"x")])[:-30],
    ),
    upload(
        "upload multipart, CRLF in content",
        q(path=PJ + "/up/crlf.txt"),
        [file_part(b"line1\r\nline2\r\n--not-the-boundary\r\n")],
    ),
    upload("upload text/plain body", q(path=PJ + "/up/plain"), raw=b"just text", ctype="text/plain"),
    upload("upload an empty text field named file", q(path=PJ + "/up/emptyfield"), [file_part(b"", filename=None, ctype=None)]),
    upload("upload urlencoded, empty file", q(path=PJ + "/up/form2"), raw=b"file=&x=1", ctype="application/x-www-form-urlencoded"),
    upload("upload urlencoded, plus and escapes", q(path=PJ + "/up/form3"), raw=b"file=a+b%21", ctype="application/x-www-form-urlencoded"),
    upload("upload an empty file name", q(path=PJ + "/up/emptyname.txt"), [file_part(b"named", filename="")]),
    upload("upload a Windows path as the file name", q(path=PJ + "/up/win.txt"), [file_part(b"win", filename="C:\\Users\\x\\f.txt")]),
    upload(
        "upload a part without a name",
        q(path=PJ + "/up/noname"),
        [({"Content-Disposition": 'form-data; filename="f.txt"'}, b"x")],
    ),
    upload("upload a part without Content-Disposition", q(path=PJ + "/up/nodisp"), [({"Content-Type": "text/plain"}, b"x")]),
    upload(
        "upload header names in other cases",
        q(path=PJ + "/up/cased.txt"),
        [({"CONTENT-DISPOSITION": 'form-data; name="file"; filename="c.txt"', "content-type": "text/plain"}, b"cased")],
    ),
    upload(
        "upload an invalid header name",
        q(path=PJ + "/up/badheader"),
        [({"Content Disposition": 'form-data; name="file"; filename="c.txt"'}, b"x")],
    ),
    upload(
        "upload nine headers",
        q(path=PJ + "/up/nine"),
        [({"Content-Disposition": 'form-data; name="file"; filename="c.txt"', **{f"X-H{i}": "v" for i in range(8)}}, b"x")],
    ),
    upload(
        "upload eight headers",
        q(path=PJ + "/up/eight.txt"),
        [({"Content-Disposition": 'form-data; name="file"; filename="c.txt"', **{f"X-H{i}": "v" for i in range(7)}}, b"eight")],
    ),
    upload(
        "upload a header too long",
        q(path=PJ + "/up/longheader"),
        [({"Content-Disposition": 'form-data; name="file"; filename="c.txt"', "X-Long": "v" * 4300}, b"x")],
    ),
    upload(
        "upload quoted name with a semicolon and escapes",
        q(path=PJ + "/up/semi.txt"),
        [({"Content-Disposition": 'form-data; filename="a;b\\"c.txt"; name="file"'}, b"semi")],
    ),
    upload(
        "upload leading CRLF before the boundary",
        q(path=PJ + "/up/lead.txt"),
        raw=b"\r\n\r\n" + multipart([file_part(b"lead")]),
        ctype=f"multipart/form-data; boundary={BOUNDARY}",
    ),
    upload(
        "upload a preamble",
        q(path=PJ + "/up/preamble"),
        raw=b"preamble\r\n" + multipart([file_part(b"x")]),
        ctype=f"multipart/form-data; boundary={BOUNDARY}",
    ),
    upload(
        "upload an epilogue",
        q(path=PJ + "/up/epilogue.txt"),
        raw=multipart([file_part(b"epi")]) + b"trailing junk\r\n",
        ctype=f"multipart/form-data; boundary={BOUNDARY}",
    ),
    upload(
        "upload an empty multipart message",
        q(path=PJ + "/up/emptymsg"),
        raw=f"--{BOUNDARY}--\r\n".encode(),
        ctype=f"multipart/form-data; boundary={BOUNDARY}",
    ),
    upload(
        "upload a boundary followed by junk",
        q(path=PJ + "/up/junk"),
        raw=f"--{BOUNDARY}xx\r\n".encode(),
        ctype=f"multipart/form-data; boundary={BOUNDARY}",
    ),
    upload(
        "upload a boundary-like line inside the content",
        q(path=PJ + "/up/inner.txt"),
        [file_part(f"a\r\n--{BOUNDARY}x\r\nb\r\n--{BOUNDARY}-x".encode())],
    ),
    upload(
        "upload a field over 1 MiB",
        q(path=PJ + "/up/bigfield"),
        [file_part(b"v" * (1024 * 1024 + 1), filename=None, ctype=None, name="other"), file_part(b"x")],
    ),
    upload("upload a 3 MiB file", q(path=PJ + "/up/big.bin"), [file_part(bytes(range(256)) * (3 * 4096))]),
    upload(
        "upload a latin-1 charset field",
        q(path=PJ + "/up/latin"),
        [file_part("\u00e9".encode("latin-1"), filename=None, ctype=None)],
        ctype=f"multipart/form-data; boundary={BOUNDARY}; charset=latin-1",
    ),
    upload(
        "upload a non-UTF-8 text field",
        q(path=PJ + "/up/nonutf8"),
        [file_part(b"\xff\xfe", filename=None, ctype=None)],
    ),
    upload(
        "upload upper-case content type",
        q(path=PJ + "/up/upper"),
        raw=multipart([file_part(b"x")]),
        ctype=f"Multipart/Form-Data; boundary={BOUNDARY}",
    ),
    upload(
        "upload content type without parameters, upper-case",
        q(path=PJ + "/up/upper2"),
        raw=multipart([file_part(b"x")]),
        ctype="MULTIPART/FORM-DATA",
    ),
    get("search the upload folder", SUB + q(path=PJ + "/up")),
]

mkdir_steps = [
    step("create a folder", "POST", MK + q(path=PJ + "/made")),
    step("create it again (idempotent)", "POST", MK + q(path=PJ + "/made")),
    step("create nested", "POST", MK + q(path=PJ + "/made/a/b/c")),
    step("create outside the root (allowed)", "POST", MK + q(path=R + "/outside/made")),
    step("create over a file", "POST", MK + q(path=PJ + "/readme.md")),
    step("create under a file", "POST", MK + q(path=PJ + "/readme.md/x")),
    step("create two levels under a file", "POST", MK + q(path=PJ + "/readme.md/x/y")),
    step("create an existing symlink to a folder", "POST", MK + q(path=R + "/home/link-to-projects")),
    step("create on a dangling symlink", "POST", MK + q(path=PJ + "/link-dangling")),
    step("create on a fifo", "POST", MK + q(path=PJ + "/fifo")),
    step("create with a trailing slash", "POST", MK + q(path=PJ + "/slash/")),
    step("create non-ASCII", "POST", MK + q(path=PJ + "/\u00fcn\u00ef \U0001f600")),
    step("create relative", "POST", MK + q(path="rel")),
    step("create empty path", "POST", MK + q(path="")),
    step("create no path", "POST", MK),
    step("create a null byte", "POST", MK + "?path=" + PJ + "/a%00b"),
    step("create a long name", "POST", MK + q(path=PJ + "/" + "x" * 300)),
    step("create with a body (ignored)", "POST", MK + q(path=PJ + "/bodied"), body='{"path": "/x"}', headers={"Content-Type": "application/json"}),
    step("create, GET", "GET", MK + q(path=PJ + "/x")),
    get("search the project after", SUB + q(path=PJ)),
]

immutable_steps = [
    step("create in an immutable folder", "POST", MK + q(path=PJ + "/locked/new")),
    step("create nested in an immutable folder", "POST", MK + q(path=PJ + "/locked/new/deeper")),
    step("create an existing folder in an immutable folder", "POST", MK + q(path=PJ + "/locked/inner")),
    upload("upload into an immutable folder", q(path=PJ + "/locked/new.txt"), [file_part(b"x")]),
    upload("upload deep into an immutable folder", q(path=PJ + "/locked/a/b.txt"), [file_part(b"x")]),
    upload("upload over an immutable file's folder file", q(path=PJ + "/locked/inner/f.txt"), [file_part(b"x")]),
    get("download from an immutable folder", DL + q(path=PJ + "/locked/inner/f.txt")),
    get("search an immutable folder", SUB + q(path=PJ + "/locked")),
]

trajectory_steps = [
    get("trajectory", TRAJ + CONV, listing=True),
    get("trajectory, dashed id", TRAJ + CONV_DASHED),
    get("trajectory, upper-case id", TRAJ + CONV.upper()),
    get("trajectory, braced id", TRAJ + "{" + CONV_DASHED + "}"),
    get("trajectory, urn", TRAJ + "urn:uuid:" + CONV_DASHED),
    get("trajectory, unknown", TRAJ + "c0ffee01000040008000000000000999"),
    get("trajectory, invalid id", TRAJ + "not-a-uuid"),
    get("trajectory, short id", TRAJ + "c0ffee01"),
    get("trajectory, a file named as an id", TRAJ + "c0ffee01000040008000000000000002"),
    step("trajectory, POST", "POST", TRAJ + CONV),
    get("archive", "/api/file/archive" + q(path=PJ)),
    get("archive, git-delta", "/api/file/archive" + q(path=PJ, format="git-delta")),
    get("archive, no path", "/api/file/archive"),
    get("archive, bad format", "/api/file/archive" + q(path=PJ, format="zip")),
    get("archive, relative", "/api/file/archive" + q(path="x")),
]

auth_steps = [
    get("home, no key", HOME, auth="none"),
    get("search, no key", SUB + q(path=PJ), auth="none"),
    get("search, no key, invalid", SUB + "?limit=0", auth="none"),
    get("download, no key", DL + q(path=PJ + "/readme.md"), auth="none"),
    upload("upload, no key", q(path=PJ + "/nokey.txt"), [file_part(b"x")], auth="none"),
    upload("upload, no key, no body", "", auth="none"),
    upload(
        "upload, no key, no boundary (the body is read first)",
        "",
        raw=b"x",
        ctype="multipart/form-data",
        auth="none",
    ),
    upload(
        "upload, no key, unparsable body",
        "",
        raw=b"garbage",
        ctype=f"multipart/form-data; boundary={BOUNDARY}",
        auth="none",
    ),
    step("create_directory, no key", "POST", MK + q(path=PJ + "/nokey"), auth="none"),
    get("trajectory, no key", TRAJ + CONV, auth="none"),
    get("trajectory, no key, invalid id", TRAJ + "x", auth="none"),
    get("archive, no key", "/api/file/archive", auth="none"),
    get("home, wrong key", HOME, auth="none", headers={"X-Session-API-Key": "wrong"}),
]

RID = "c0ffee02-0000-4000-8000-000000000002"
RHEX = RID.replace("-", "")
ARCHIVED = "c0ffee03-0000-4000-8000-000000000003"
RT = "/api/conversations/" + RID + "/file"


def create_conversation(conv):
    body = {
        "conversation_id": conv,
        "workspace": {"working_dir": PJ},
        "agent_settings": {"llm": {"model": "placeholder/model", "api_key": "sk-qa-key"}},
    }
    return step("create " + conv, "POST", "/api/conversations", body=json.dumps(body), setup=True, headers={"Content-Type": "application/json"})


runtime_steps = [
    create_conversation(RID),
    create_conversation(ARCHIVED),
    step("archive " + ARCHIVED, "POST", "/api/conversations/" + ARCHIVED + "/archive", setup=True),
    get("runtime: download inside the workspace", RT + "/download" + q(path=PJ + "/readme.md")),
    get("runtime: download outside the workspace", RT + "/download" + q(path=WS + "/config.json")),
    get("runtime: download outside the root", RT + "/download" + q(path=R + "/outside/secret.txt")),
    get("runtime: download a link out of the workspace", RT + "/download" + q(path=PJ + "/link-out")),
    get("runtime: download relative", RT + "/download" + q(path="readme.md")),
    get("runtime: download empty path", RT + "/download" + q(path="")),
    get("runtime: download no path", RT + "/download"),
    get("runtime: download, workspace_dir outside", RT + "/download" + q(path=PJ + "/readme.md", workspace_dir="/tmp")),
    get("runtime: download, workspace_dir inside", RT + "/download" + q(path=PJ + "/readme.md", workspace_dir=PJ + "/sub")),
    get("runtime: download, path twice (the last is checked)", RT + "/download?path=/etc/passwd&path=" + PJ + "/readme.md"),
    get("runtime: download a folder inside", RT + "/download" + q(path=PJ + "/sub")),
    upload("runtime: upload inside", "", [file_part(b"runtime")]) | {"path": RT + "/upload" + q(path=PJ + "/rt/up.txt")},
    upload("runtime: upload outside", "", [file_part(b"x")]) | {"path": RT + "/upload" + q(path=R + "/outside/rt.txt")},
    upload("runtime: upload no path", "", [file_part(b"x")]) | {"path": RT + "/upload"},
    upload("runtime: upload no boundary", "", raw=b"x", ctype="multipart/form-data") | {"path": RT + "/upload" + q(path=R + "/outside/rt.txt")},
    step("runtime: create_directory inside", "POST", RT + "/create_directory" + q(path=PJ + "/rt/dir")),
    step("runtime: create_directory outside", "POST", RT + "/create_directory" + q(path=R + "/outside/rtdir")),
    step("runtime: create_directory the workspace itself", "POST", RT + "/create_directory" + q(path=PJ)),
    get("runtime: trajectory of itself", RT + "/download-trajectory/" + RHEX, zip_first=True),
    get("runtime: trajectory of another", RT + "/download-trajectory/" + ARCHIVED),
    get("runtime: trajectory, invalid id", RT + "/download-trajectory/nope"),
    get("runtime: archive", RT + "/archive" + q(path=PJ)),
    get("runtime: archive, invalid runtime id", "/api/conversations/nope/file/archive"),
    get("runtime: unknown conversation", "/api/conversations/c0ffee09-0000-4000-8000-000000000009/file/download" + q(path=PJ + "/readme.md")),
    get("runtime: archived conversation", "/api/conversations/" + ARCHIVED + "/file/download" + q(path=PJ + "/readme.md")),
    get("runtime: invalid runtime id", "/api/conversations/nope/file/download" + q(path=PJ + "/readme.md")),
    get("runtime: invalid runtime id, no path", "/api/conversations/nope/file/download"),
    get("runtime: invalid ids, trajectory", "/api/conversations/nope/file/download-trajectory/nope2"),
    upload("runtime: invalid runtime id, upload without a file", "", [file_part(b"x", name="other")]) | {"path": "/api/conversations/nope/file/upload"},
    get("runtime: no key", RT + "/download" + q(path=PJ + "/readme.md"), auth="none"),
]

scenarios = [
    {"name": "runtime aliases", "steps": runtime_steps},
    {"name": "home", "steps": home_steps},
    {"name": "search_subdirs", "steps": search_steps},
    {"name": "download", "steps": download_steps},
    {"name": "upload", "steps": upload_steps},
    {"name": "create_directory", "steps": mkdir_steps},
    {
        "name": "permission errors (immutable folders)",
        "extra_tree": [
            ("dir", P + "/locked", {}),
            ("dir", P + "/locked/inner", {}),
            ("file", P + "/locked/inner/f.txt", {"text": "locked"}),
        ],
        "immutable": [P + "/locked", P + "/locked/inner/f.txt"],
        "steps": immutable_steps,
    },
    {
        "name": "trajectory and archive",
        "trajectory": True,
        "extra_tree": [("file", W + "/conversations/c0ffee01000040008000000000000002", {"text": "a file"})],
        "steps": trajectory_steps,
    },
    {
        "name": "signed tokens",
        "config": {"jwt": True, "session_key": False},
        "trajectory": True,
        "extra_tree": [("symlink", P + "/link-home", {"target": "../../../home"})],
        "steps": reader_steps,
    },
    {
        "name": "HOME with trailing and doubled slashes",
        "home_env": "{root}//home//",
        "steps": [get("home", HOME), get("home with hidden", HOME + "?include_hidden=true")],
    },
    {"name": "authentication", "steps": auth_steps},
    {
        "name": "open server",
        "config": {"session_key": False},
        "steps": [get("home", HOME, auth="none"), get("search", SUB + q(path=PJ), auth="none")],
    },
    {
        "name": "workspace root is the filesystem root",
        "config": {"workspace_root": "/"},
        "steps": [
            get("home", HOME),
            get("download", DL + q(path=PJ + "/readme.md")),
            get("search", SUB + q(path=PJ)),
        ],
    },
    {
        "name": "workspace root inside server state",
        "config": {"workspace_root": "{root}/" + W + "/conversations"},
        "steps": [get("home", HOME), get("download", DL + q(path=WS + "/conversations/x"))],
    },
    {
        "name": "workspace root missing, worktrees elsewhere",
        "config": {"workspace_root": "{root}/missing", "conversation_worktree_root": "{root}/home/../wt/./x"},
        "steps": [get("home", HOME), get("download", DL + q(path=R + "/missing/x"))],
    },
    {
        "name": "workspace root is the project, through a symlink",
        "config": {"workspace_root": "{root}/home/proj-link"},
        "extra_tree": [("symlink", "home/proj-link", {"target": "../" + P})],
        "steps": [
            get("home", HOME),
            get("home with hidden", HOME + "?include_hidden=true"),
            get("download through the link's target", DL + q(path=PJ + "/readme.md")),
            get("download through the link", DL + q(path=R + "/home/proj-link/readme.md")),
            get("reader-less search outside", SUB + q(path=WS)),
        ],
    },
    {
        "name": "workspace root is a file",
        "config": {"workspace_root": "{root}/" + P + "/readme.md"},
        "steps": [get("home", HOME), get("download the file itself", DL + q(path=PJ + "/readme.md"))],
    },
]

only = os.environ.get("QA_ONLY")
result = {
    "generated_from": {
        "openhands-sdk": version("openhands-sdk"),
        "openhands-agent-server": version("openhands-agent-server"),
    },
    "session_key": SESSION_KEY,
    "mtime": MTIME,
    "scenarios": [run(s) for s in scenarios if not only or s["name"] == only],
}


# The upload scenario's multi-MiB bodies and files are mostly one short
# unit repeated. Store such a value under "<key>_repeat" as
# {"prefix", "unit", "count", "suffix"} (the replay expands it back) so
# the fixture stays small.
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


result = compact(result)
json.dump(result, sys.stdout, ensure_ascii=False, indent=1)
print()
sys.stdout.flush()
# The server leaves non-daemon threads (tool preload) behind; do not wait.
os._exit(0)
