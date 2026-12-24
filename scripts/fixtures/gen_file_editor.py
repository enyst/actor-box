"""Record openhands-tools' file editor on many small cases.

Each case writes its files into a fresh directory (`{root}`), makes a
`FileEditorExecutor` whose workspace is that directory, runs its actions in
order on that one executor (so `undo_edit` sees the edits before it) and
records each observation as the event files dump it (`exclude_none`), then
the files left in the directory. `test/actor_box/tools/file_editor_test.exs`
runs the same cases through `ActorBox.Tools.FileEditor`.

Normalized: the root becomes `{root}`, the random part of a temporary
file's name `{tmp}`. A file is its text when it is UTF-8, else base64; its
mode is kept. Output cut at a length depends on the root's length, so the
root's length is recorded and the replay makes its root as long.

Run with the agent-server's venv:
  cd /tmp
  OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_file_editor.py > $ACTOR_BOX/test/fixtures/file_editor_cases.json
"""

import base64
import fcntl
import json
import os
import re
import stat
import sys
import shutil
from importlib.metadata import version
from pathlib import Path

import random

ROOT = Path("/tmp/actor-box-qa-fe")
LOCK = Path("/tmp/actor-box-qa-fe.lock")

from binaryornot.helpers import is_binary_string

from openhands.tools.file_editor.definition import FileEditorAction
from openhands.tools.file_editor.impl import FileEditorExecutor

TMP = re.compile(r"(/\.[^/']+\.)[a-z0-9_]{8}(\.tmp)")

PNG = base64.b64encode(b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR" + bytes(20)).decode()
LONG_LINE = "x" * 99 + "\n"


def t(text, mode=None):
    out = {"text": text}
    if mode:
        out["mode"] = mode
    return out


def b(data):
    return {"base64": base64.b64encode(data).decode()}


def view(path, view_range=None):
    out = {"command": "view", "path": path}
    if view_range is not None:
        out["view_range"] = view_range
    return out


def act(command, path, **kw):
    return {"command": command, "path": path, **kw}


R = "{root}"
APP = "def f():\n    return 1\n\n\ndef g():\n    return 2\n"

CASES = [
    # Viewing files
    {"name": "view a file", "files": {"a.py": t(APP)}, "actions": [view(R + "/a.py")]},
    {"name": "view an empty file", "files": {"e.txt": t("")}, "actions": [view(R + "/e.txt"), view(R + "/e.txt", [1, 1])]},
    {"name": "view without a final newline", "files": {"a": t("one\ntwo")}, "actions": [view(R + "/a"), view(R + "/a", [2, 2])]},
    {"name": "view a blank-lines file", "files": {"a": t("\n\n\n")}, "actions": [view(R + "/a"), view(R + "/a", [2, -1])]},
    {
        "name": "view CRLF and lone CR",
        "files": {"crlf": t("a\r\nb\r\n"), "cr": t("a\rb\rc")},
        "actions": [view(R + "/crlf"), view(R + "/cr"), view(R + "/cr", [2, 3])],
    },
    {
        "name": "view form feeds and line separators",
        "files": {"a": t("one\x0ctwo\u2028three\nfour\u0085five\n")},
        "actions": [view(R + "/a"), view(R + "/a", [2, 2])],
    },
    {"name": "view unicode and tabs", "files": {"a": t("ünï\tcode ✓ 🎉\n\tindent\n")}, "actions": [view(R + "/a")]},
    {
        "name": "view ranges",
        "files": {"a": t("".join(f"line {i}\n" for i in range(1, 21)))},
        "actions": [
            view(R + "/a", [1, -1]),
            view(R + "/a", [20, 20]),
            view(R + "/a", [19, 30]),
            view(R + "/a", [5, 4]),
            view(R + "/a", [21, 22]),
            view(R + "/a", [-1, 2]),
            view(R + "/a", [3, -2]),
            view(R + "/a", [1]),
            view(R + "/a", []),
            view(R + "/a", [8, 12]),
        ],
    },
    {
        "name": "view long files cut in the middle",
        "files": {
            "at": t("y" * 15999),
            "over": t(LONG_LINE * 161),
            "multi": t("é✓🎉\n" * 6000),
            "lines": t("".join(f"{i}\n" for i in range(5000))),
        },
        "actions": [view(R + "/at"), view(R + "/over"), view(R + "/multi"), view(R + "/lines"), view(R + "/lines", [100, 4000])],
    },
    {
        "name": "view encodings",
        "files": {
            "bom": b("\ufeffbom text\nline two\n".encode("utf-8")),
            "cp1252": b("smart “quotes” – €\n".encode("cp1252")),
            "latin": b(b"undefined \x81 byte \xe9\n"),
        },
        "actions": [view(R + "/bom"), view(R + "/cp1252"), view(R + "/latin")],
    },
    {
        "name": "view binary and binary-looking files",
        "files": {
            "nul.dat": b(b"abc\x00def\n" * 10),
            "ctl.txt": b(b"text with a \x01 control\n"),
            "late.txt": b(b"a" * 600 + b"\x01 late control\n"),
            "esc.log": b(b"\x1b[31mred\x1b[0m\n" * 5),
            "data.bin": t("plain text in a .bin\n"),
            "archive.zip": b(b"PK\x03\x04" + bytes(30)),
            "ff.txt": b(b"page one\x0cpage two\n"),
        },
        "actions": [
            view(R + "/nul.dat"),
            view(R + "/ctl.txt"),
            view(R + "/late.txt"),
            view(R + "/esc.log"),
            view(R + "/data.bin"),
            view(R + "/archive.zip"),
            view(R + "/ff.txt"),
        ],
    },
    {
        "name": "view images",
        "files": {"pic.png": b(base64.b64decode(PNG)), "PIC.JPG": b(b"\xff\xd8\xff\xe0"), "x.webp": b(b"RIFF")},
        "actions": [view(R + "/pic.png"), view(R + "/PIC.JPG", [1, 2]), view(R + "/x.webp")],
    },
    {
        "name": "a file over 10 MB",
        "files": {"big": {"repeat": "a", "times": 10 * 1024 * 1024 + 1}, "ok": {"repeat": "b\n", "times": 5 * 1024 * 1024}},
        "actions": [view(R + "/big"), act("str_replace", R + "/big", old_str="a", new_str="b"), view(R + "/ok", [1, 2])],
    },
    # Directories
    {
        "name": "view directories",
        "files": {
            "Zeta.txt": t(""),
            "alpha/b.txt": t(""),
            "alpha/_c/deep.txt": t(""),
            "alpha/.hidden": t(""),
            "beta/": None,
            ".dot/x": t(""),
            "ünï/ç.txt": t(""),
            "10.txt": t(""),
            "9.txt": t(""),
        },
        "symlinks": {"link": "alpha", "flink": "Zeta.txt", "dangling": "nowhere"},
        "actions": [view(R), view(R + "/alpha"), view(R + "/beta"), view(R + "/link"), view(R + "/", None), view(R, [1, 2])],
    },
    {
        "name": "a directory listing cut in the middle",
        "files": {f"d/entry_{i:04d}_padded_name.txt": t("") for i in range(400)},
        "actions": [view(R + "/d")],
    },
    # Paths
    {
        "name": "relative and odd paths",
        "files": {"there.txt": t("x\n"), "sub/inner.txt": t("y\n")},
        "actions": [
            view("there.txt"),
            view("missing.txt"),
            view("sub/inner.txt"),
            view(""),
            view("."),
            view("~/no-such-file-here"),
            view(R + "//sub/./inner.txt"),
            view(R + "/sub/../there.txt"),
            view(R + "/nope"),
            act("create", R + "/sub", file_text="x"),
            act("str_replace", R + "/sub", old_str="a", new_str="b"),
            act("undo_edit", R + "/sub"),
        ],
    },
    # Creating
    {
        "name": "create files",
        "files": {"exists.txt": t("old\n")},
        "actions": [
            act("create", R + "/new.txt", file_text="hello\nwörld\n"),
            act("create", R + "/empty.txt", file_text=""),
            act("create", R + "/crlf.txt", file_text="a\r\nb\r\n"),
            act("create", R + "/exists.txt", file_text="new"),
            act("create", R + "/missing/dir/x.txt", file_text="x"),
            act("create", R + "/nofile.txt"),
            view(R + "/new.txt"),
            act("undo_edit", R + "/new.txt"),
            act("undo_edit", R + "/new.txt"),
        ],
    },
    # Replacing
    {
        "name": "str_replace basics",
        "files": {"a.py": t(APP)},
        "actions": [
            act("str_replace", R + "/a.py", old_str="return 1", new_str="return 10"),
            act("str_replace", R + "/a.py", old_str="def g():\n    return 2\n", new_str="def g():\n    return 20\n\n\ndef h():\n    pass\n"),
            act("str_replace", R + "/a.py", old_str="return", new_str="yield"),
            act("str_replace", R + "/a.py", old_str="absent", new_str="x"),
            act("str_replace", R + "/a.py", old_str="  def f():  ", new_str="  def first():"),
            act("str_replace", R + "/a.py", old_str="def h():\n    pass\n", new_str=""),
            act("str_replace", R + "/a.py", old_str="same", new_str="same"),
            act("str_replace", R + "/a.py", new_str="x"),
            act("str_replace", R + "/a.py", old_str="x"),
            act("undo_edit", R + "/a.py"),
            act("undo_edit", R + "/a.py"),
            act("undo_edit", R + "/a.py"),
            act("undo_edit", R + "/a.py"),
            act("undo_edit", R + "/a.py"),
        ],
    },
    {
        "name": "str_replace overlaps and empty strings",
        "files": {"aaa": t("aaa\n"), "e": t(""), "one": t("x")},
        "actions": [
            act("str_replace", R + "/aaa", old_str="aa", new_str="b"),
            act("str_replace", R + "/aaa", old_str="", new_str="b"),
            act("str_replace", R + "/e", old_str="", new_str="filled\n"),
            act("str_replace", R + "/one", old_str="", new_str="y"),
            act("str_replace", R + "/one", old_str="  ", new_str="z"),
        ],
    },
    {
        "name": "str_replace far down a file",
        "files": {"a": t("".join(f"row {i}\n" for i in range(1, 40)))},
        "actions": [
            act("str_replace", R + "/a", old_str="row 20\n", new_str="row twenty\nand more\n"),
            act("str_replace", R + "/a", old_str="row 39\n", new_str="last\n"),
            act("str_replace", R + "/a", old_str="row 1\n", new_str="first\n"),
        ],
    },
    {
        "name": "str_replace keeps CRLF, BOM and encodings",
        "files": {
            "crlf": t("one\r\ntwo\r\nthree\r\n"),
            "bom": b("\ufeffbom\nline\n".encode("utf-8")),
            "cp": b("caf\xe9\n".encode("latin-1")),
            "cp2": b("caf\xe9\n".encode("latin-1")),
            "mixed": t("a\nb\r\nc\n"),
            "crfirst": t("a\r\nb\nc\n"),
            "lone": t("a\rb\rc"),
        },
        "actions": [
            act("str_replace", R + "/crlf", old_str="two", new_str="2\n2"),
            act("str_replace", R + "/bom", old_str="line", new_str="ligne"),
            act("str_replace", R + "/cp", old_str="café", new_str="crème"),
            act("str_replace", R + "/cp2", old_str="café", new_str="café ✓"),
            act("str_replace", R + "/mixed", old_str="c", new_str="C"),
            act("str_replace", R + "/crfirst", old_str="c", new_str="C"),
            act("str_replace", R + "/lone", old_str="b", new_str="B"),
        ],
    },
    {
        "name": "str_replace whitespace retry keeps new_str whitespace",
        "files": {"a.md": t("first line\nsecond\n")},
        "actions": [act("str_replace", R + "/a.md", old_str="\tfirst line \n", new_str="first line  \n  ")],
    },
    {
        "name": "edits keep the mode and write through symlinks",
        "files": {"exec.sh": t("#!/bin/sh\necho hi\n", "0o755"), "target.txt": t("target\n")},
        "symlinks": {"link.txt": "target.txt"},
        "actions": [
            act("str_replace", R + "/exec.sh", old_str="hi", new_str="there"),
            act("str_replace", R + "/link.txt", old_str="target", new_str="through"),
            view(R + "/link.txt"),
        ],
    },
    # Inserting
    {
        "name": "insert",
        "files": {"a": t("one\ntwo\nthree\n"), "nofinal": t("one\ntwo"), "e": t("")},
        "actions": [
            act("insert", R + "/a", insert_line=0, new_str="zero"),
            act("insert", R + "/a", insert_line=2, new_str="1.5\n1.75"),
            act("insert", R + "/a", insert_line=6, new_str="end\n"),
            act("insert", R + "/a", insert_line=8, new_str="x"),
            act("insert", R + "/a", insert_line=99, new_str="x"),
            act("insert", R + "/a", insert_line=1, new_str=""),
            act("insert", R + "/nofinal", insert_line=2, new_str="three"),
            act("insert", R + "/e", insert_line=0, new_str="only"),
            act("insert", R + "/a", new_str="x"),
            act("insert", R + "/a", insert_line=1),
            act("undo_edit", R + "/a"),
            act("undo_edit", R + "/nofinal"),
        ],
    },
    {
        "name": "insert far down a file",
        "files": {"a": t("".join(f"row {i}\n" for i in range(1, 30)))},
        "actions": [
            act("insert", R + "/a", insert_line=15, new_str="new a\nnew b"),
            act("insert", R + "/a", insert_line=31, new_str="tail"),
        ],
    },
    {
        "name": "undo keeps ten versions",
        "files": {"a": t("v0\n")},
        "actions": [act("str_replace", R + "/a", old_str=f"v{i}", new_str=f"v{i + 1}") for i in range(12)]
        + [act("undo_edit", R + "/a") for _ in range(11)]
        + [view(R + "/a")],
    },
]


def write_files(root, case):
    for name, spec in case.get("files", {}).items():
        path = root / name
        if spec is None:
            path.mkdir(parents=True, exist_ok=True)
            continue
        path.parent.mkdir(parents=True, exist_ok=True)
        if "text" in spec:
            path.write_bytes(spec["text"].encode())
        elif "base64" in spec:
            path.write_bytes(base64.b64decode(spec["base64"]))
        else:
            path.write_bytes((spec["repeat"] * spec["times"]).encode())
        if "mode" in spec:
            path.chmod(int(spec["mode"], 8))
    for name, target in case.get("symlinks", {}).items():
        os.symlink(target, root / name)


def snapshot(root, norm):
    out = {}
    for path in sorted(root.rglob("*")):
        if path.is_symlink() or path.is_dir():
            continue
        data = path.read_bytes()
        mode = oct(stat.S_IMODE(path.lstat().st_mode))
        if len(data) > 1024 * 1024:
            entry = {"size": len(data), "mode": mode}
        else:
            try:
                entry = {"text": data.decode("utf-8"), "mode": mode}
            except UnicodeDecodeError:
                entry = {"base64": base64.b64encode(data).decode(), "mode": mode}
        out[norm(str(path))] = entry
    return out


def run(case):
    # One fixed root, whatever TMPDIR is, so paths (and any text cut
    # around them) are the same on every host; the replay uses it too.
    root = ROOT
    shutil.rmtree(root, ignore_errors=True)
    root.mkdir(parents=True)
    write_files(root, case)

    def norm(text):
        return TMP.sub(r"\1{tmp}\2", text.replace(str(root), "{root}"))

    executor = FileEditorExecutor(workspace_root=str(root))
    results = []
    for action in case["actions"]:
        resolved = json.loads(json.dumps(action).replace("{root}", str(root)))
        observation = executor(FileEditorAction.model_validate(resolved))
        results.append(json.loads(norm(observation.model_dump_json(exclude_none=True))))
    return {
        "name": case["name"],
        "files": case.get("files", {}),
        "symlinks": case.get("symlinks", {}),
        "actions": case["actions"],
        "observations": results,
        "after": snapshot(root, norm),
    }


def chunks():
    """Byte strings and binaryornot's verdict on each (`is_binary_string`)."""
    rng = random.Random(7)
    texts = [
        "plain ascii text\n" * 40,
        "Привет, мир! " * 30,
        "日本語のテキストです。" * 20,
        "中文文本内容。" * 30,
        "한국어 텍스트입니다. " * 30,
        "café crème brûlée " * 30,
    ]
    samples = [t.encode(enc) for t in texts for enc in ("utf-8", "utf-16", "utf-16-le", "utf-32")]
    for t, enc in [(texts[1], "cp1251"), (texts[1], "koi8-r"), (texts[2], "shift_jis"), (texts[2], "euc-jp"), (texts[3], "gb2312"), ("繁體中文文本。" * 30, "big5"), (texts[4], "euc-kr"), (texts[5], "latin-1"), (texts[5], "cp1252")]:
        samples.append(t.encode(enc))
    samples += [
        b"",
        b"short",
        b"\x00" * 64,
        bytes(range(256)) * 2,
        b"\x89PNG\r\n\x1a\n" + bytes(100),
        b"\x7fELF\x02\x01\x01" + bytes(200),
        b"%PDF-1.4\n%\xe2\xe3\xcf\xd3\n" + b"stream\n" * 30,
        b"abc\x00def\n" * 10,
        b"text with a \x01 control\n",
        b"\x1b[31mred\x1b[0m\n" * 5,
        b"page one\x0cpage two\n",
        b"a\tb\r\nc\n" * 30,
    ]
    for size in (16, 64, 512):
        for _ in range(12):
            samples.append(bytes(rng.randrange(256) for _ in range(size)))
        for _ in range(6):
            samples.append(bytes(rng.choice(b"abcdefghij \n\t\x00\x01\x02\x80\xff") for _ in range(size)))
        for _ in range(6):
            samples.append(bytes(rng.choice(range(0x20, 0x7F)) for _ in range(size)) + bytes([rng.randrange(256)]))
    return [{"base64": base64.b64encode(s[:512]).decode(), "binary": is_binary_string(s[:512])} for s in samples]


def main():
    # The replay takes the same lock around each case: runs on one machine
    # share ROOT, so they wait for each other instead of colliding.
    lock = open(LOCK, "a")
    fcntl.flock(lock, fcntl.LOCK_EX)
    only = sys.argv[1:] or None
    out = {
        "generated_from": {"openhands-tools": version("openhands-tools"), "binaryornot": version("binaryornot")},
        "cases": [run(c) for c in CASES if only is None or c["name"] in only],
        "chunks": chunks(),
    }
    json.dump(out, sys.stdout, indent=1, ensure_ascii=False)
    print()


if __name__ == "__main__":
    main()
