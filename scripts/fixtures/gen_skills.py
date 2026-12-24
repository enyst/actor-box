"""Record the SDK's skill loading on fixed inputs.

Writes three fixtures into the directory given as the first argument:

- `skills_yaml.json`: `yaml.load(fm, Loader=CSafeLoader)` (as python-frontmatter
  calls it) on adversarial YAML and on every frontmatter of the public
  extensions repository: `repr()` of the value, or the error.
- `skills_load.json`: skill trees written under `/tmp/actor-box-qa-skills`
  (each case's files are part of the fixture) and what the SDK makes of them:
  `Skill.load`, `load_skills_from_dir`, `load_user_skills`,
  `load_project_skills`, `load_public_skills` from a local copy
  (`EXTENSIONS_PATH`) and through the git cache (a local bare repository with
  fixed commit dates, so the commit IDs are the same everywhere),
  `load_available_skills`, `discover_profile_skills`,
  `discover_public_skill_names`; each skill as `json.dumps(model_dump(mode="json"))`,
  then `to_prompt`, `match_trigger` and `path_matches_glob` on sample inputs.
- `skills_public.json`: the public extensions repository as `load_public_skills`
  loads it from a clone at `/tmp/actor-box-qa-skills-extensions` (a hash per
  skill dump, a few full dumps, `to_prompt`'s hash), with and without a
  marketplace filter. The clone comes from `$EXTENSIONS_CLONE` (copied) or
  from GitHub, at `$EXTENSIONS_REF` (default `main`).

`test/actor_box/skills/*_test.exs` replays all of it through `ActorBox.Skills`.
An flock on `/tmp/actor-box-qa-skills.lock` keeps a recorder and a test run
apart.

Run with the agent-server's venv:
  cd /tmp
  OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_skills.py $ACTOR_BOX/test/fixtures
"""

import base64
import fcntl
import hashlib
import json
import logging
import os
import pathlib
import shutil
import subprocess
import sys

import yaml

ROOT = pathlib.Path("/tmp/actor-box-qa-skills")
LOCK = pathlib.Path("/tmp/actor-box-qa-skills.lock")
EXT = pathlib.Path("/tmp/actor-box-qa-skills-extensions")

logging.disable(logging.CRITICAL)

import openhands.sdk.skills.installed as installed_mod  # noqa: E402
import openhands.sdk.skills.skill as skill_mod  # noqa: E402
from frontmatter.default_handlers import YAMLHandler  # noqa: E402
from openhands.agent_server import skills_service  # noqa: E402
from openhands.sdk.skills.skill import (  # noqa: E402
    Skill,
    _invalidate_public_skills_cache,
    load_available_skills,
    load_project_skills,
    load_public_skills,
    load_skills_from_dir,
    load_user_skills,
    path_matches_glob,
    to_prompt,
)
from openhands.sdk.skills.utils import is_skills_repo_pinned, update_skills_repository  # noqa: E402

GIT_ENV = {
    "GIT_AUTHOR_NAME": "QA",
    "GIT_AUTHOR_EMAIL": "qa@example.com",
    "GIT_COMMITTER_NAME": "QA",
    "GIT_COMMITTER_EMAIL": "qa@example.com",
    "GIT_AUTHOR_DATE": "2026-01-01T00:00:00+00:00",
    "GIT_COMMITTER_DATE": "2026-01-01T00:00:00+00:00",
    "GIT_CONFIG_NOSYSTEM": "1",
    "HOME": "/tmp/actor-box-qa-skills",
}

LONG = "word " * 300

ADVERSARIAL = [
    "", "   \n", "# only a comment\n", "name: x", "name: x\n", "\nname: x\ndescription: y\n",
    "a: 'it''s'", 'a: "tab\\there \\u00e9 \\x41 \\U0001F600 \\N \\_ \\L \\P \\0 \\e \\/"',
    'a: "line one\n  line two\n\n  line four"', "a: 'single\n  folded\n\n\n  more'",
    'a: "escaped \\\n   newline"', 'a: "bad \\q escape"', "a: 'unterminated",
    "a: |\n  literal\n   more\n\n  end\n", "a: |-\n  strip\n\n", "a: |+\n  keep\n\n\nb: 1",
    "a: >\n  folded\n  text\n\n  para\n    indented\n  back\n", "a: >-\n  x\n  y\n", "a: >+\n  x\n\n",
    "a: |2\n   two extra\n  base\n", "a: |1\n  x\n", "a: >\n\n  leading blank\n", "a: |\n", "a: |\nb: 1",
    "a: | # comment\n  text\n", "a: |0\n  x\n", "- |\n  in seq\n- >\n  f\n  g\n",
    "list:\n  - a\n  - b\n", "list:\n- a\n- b\nnext: 1\n", "list: [a, b, 'c d', \"e\"]", "list: []", "m: {}",
    "m: {a: 1, b: [x, y], c: {d: e}}", "flow: [a, b,\n  c]\n", "pair: [a: 1, b]", "m: {a, b: 2}",
    "nested:\n  inner:\n    deep: value\n  other: 2\n", "- a\n- b\n", "- a: 1\n  b: 2\n- c\n", "- - x\n  - y\n- z",
    "plain\n", "multi\nline\n\nplain", "a: foo\n  bar\n\n  baz\n", "a: foo # comment\nb: bar#notcomment",
    "a: x: y", "a: b\n c: d", "a:\n  b\nc: d", "a: [1, 2", "a: {b: 1", "a: 1\n  b: 2", "a:\n- b\n  - c",
    "bools: [yes, No, ON, off, true, False, y, n, YES, nO]",
    "nums: [1, -2, +3, 0, 017, 0o17, 0x1F, 0b101, 1_000, 08, 09, 1:30, -1:30:00]",
    "floats: [1.0, -1.5, .5, 1., 1e3, 1.0e+3, 1.0E-3, 6.8523015e+5, 1_0.5, 1:30.5, .inf, -.Inf, +.INF, .nan, .NaN, 1.0e+999]",
    "nulls: [~, null, Null, NULL, nUll, '']\nempty:\nother: ~", "d: 2024-01-05", "d: 2024-1-5", "d: 2024-13-01",
    "ts: 2001-12-14t21:59:43.10-05:00", "ts: 2001-12-14 21:59:43.10", "ts: 2001-12-15T02:59:43.1Z",
    "ts: 2002-12-14 21:59:43 +01", "ts: 2001-12-14T21:59:43.1234567+05:30", "date_in: [2024-01-05, x]",
    "1: one\n2: two", "yes: true", "~: null", "1.5: x",
    "a: &anc value\nb: *anc", "a: &m {x: 1}\nb: *m", "base: &base\n  x: 1\n  y: 2\nderived:\n  <<: *base\n  y: 3\n",
    "a: *undefined", "a: !!str 123", "a: !!int '42'", "a: !!float '1'", "a: !!bool yes", "a: !!null x", "a: !custom x",
    "a: !!binary aGk=", "a: ! 123", "a: !!str", "s: !!seq [a]", "m: !!map {a: 1}", "a: =", "a: <<", "a: 1\na: 2",
    "a: 1\nb: 2\na: 3", "true: x\n1: y", "1: a\n1.0: b\ntrue: c", "[a]: b", "{a: 1}: b", "a:\n\tb: 1", "a:\tb",
    "a: b\t# c", "a: 'x'\t", "key with spaces: value with spaces", "\"quoted key\": v", "'k': v", "a: -1\nb: - x",
    "-a: 1", "a: -b", "a: :b", "a: b:c", "a: http://example.com:8080/x", "a: x #c\n#full\nb: y", "a: '#not comment'",
    "a: \"multi\n\nline\"", "a: @x", "a: `x", "a: %x", "? a\n: b", "a: [b, {c: d}]\n", "a:\n  - b: 1\n    c: 2\n  - d\n",
    "a:\n  -   b\n  -\n    c\n", "a: |\n    deep\n  shallow\n", "a: >\n  one\n\n\n  two\n", "a: \"\\x4\"", "é: ü\nñ: 日本",
    "a: 'trailing'  \n", "a: [ a , b ]", "a: { k : v }", "a: [a b, c  d]", "a: {k: v w}",
    "metadata:\n  author: me\n  version: 1.0\n  tags: [a, b]\n",
    "triggers:\n  - one\n  - two\ninputs:\n  - name: x\n    description: y\n", "description: >-\n  A long\n  folded desc.\n",
    "a: 'x'\nb: \"y\"\n---\nc: z", "--- doc", "a: 1\n...\n", "a: [1,2,]", "a: [,]", "a: {,}", "a:    \n  b",
    "a: |\n  x\n \tb: 1", "a: |\n\tx\n", "a:\n  b: 1\n c: 2", "  a: 1\n  b: 2", "a:\n    - x\n    - y\n",
    "x:\n- a\n-\n- b", "a: 12:30:45", "a: 190:20:30", "a: 0x_1F", "a: 0b_1", "a: +0", "a: -0", "a: -0.0", "a: 0.",
    "a: 00", "a: 0_7", "a: 2024-01-05 x", "k: v\n# trailing comment", "k: 'a\n\n\n  b  '", "s: \"  lead and trail  \"",
    "x: |\n  a\n\n  b\n\n\n",
    "a:\t# c\nb: 1", "a: 1\t\nb: 2", "-\ta", "- \ta", "a:\n  - x\t\n", "a: b\n\t\nc: d", "a: >\n  x\n\t\n  y",
    "a: \"x\ty\"", "a: 'x\n\ty'", "a: \"x\n\ty\"", "a: x\n\ty", "a: x\n  \ty", "a: [x,\n\ty]", "\ta: 1",
    "a: |\n  x\n\n  y\n# c\nb: 2", "a: |\n  x\n  # not comment\nb: 2", "a: >\n x\n  y\n z\n",
    "a: >\n  x\n\n   y\n  z\n", "a: |-\n\nb: 1", "a: |+\n\nb: 1", "a: >\n\n\n", "a: |\n  x\n   ", "a: |2-\n    x\n",
    "a: |-2\n    x\n", "a:\n  b:\n    c:\n      d: 1\n  e: 2\nf: 3", "a:\n  - b\n  -  c: 1\n     d: 2\n", "- a\n -b",
    "- a\n  - b", "a: [b, [c, [d]], {e: [f]}]", "a: {b: {c: {d: e}}}", "a: [\n  b,\n  c\n]\n", "a: {\n  b: 1,\n  c: 2\n}\n",
    "a: [b # c\n, d]", "a: ['x', \"y\"]", "a: [x: [y]]", "a: {x: [1, 2], y: {z: w}}", "a: [{x: 1}, {y: 2}]",
    "a: 'x' # c", "a: \"x\" # c", "a: 'x'y", "a: \"x\"y", "\"a\":b", "{a: b}", "[a, b]", "a: [x]y",
    "a: 1\nb:\n  c: 2\n  d:\n    - e\n    - f: g\n      h: i\n", "&a x", "a: &x\n  b: 1\nc: *x",
    "a: &x [1, 2]\nb: *x", "<<: [{a: 1}, {a: 2, b: 3}]\nc: 4", "a: !!str\n  x", "a: !!seq\n- x", "a: &a !!str 1\nb: *a",
    "a: x\n...", "a: x\n... # c\n", "a: \"\\\"\\\\\"", "a: 'a\\b'", "a: \"\\u263A\"", "a: \"\\ud800\"",
    "key: value:with:colons", "key: value: bad", "url: https://x.y/z?a=b#frag", "a: x #", "a: x#", "a: #",
    "a: 0xG", "a: 1__0", "a: _1", "a: 1_", "a: 0b2", "a: +1:00", "a: 1:60", "a: 1:5", "a: 1.5:30", "a: 1:30.",
    "a: 2024-02-30", "a: 2024-02-29", "a: 1900-02-29", "a: 2001-12-14t21:59:43", "a: 2001-12-14 21:59:43Z",
    "a: 2001-12-14 21:59:43 Z", "a: 2001-12-14 21:59:43.000001-00:30", "a: 2001-12-14 25:00:00", "a: 0001-01-01",
    "a: Yes\nb: NO\nc: oN", "a: True\nb: tRUE", "a: .Nan", "a: -.nan", "a: +.inf", "a: .infinity",
    "description: \"Use when: (1) x; (2) y\"\nname: n", "name: my-skill\ndescription: |\n  Multi\n  line\n",
    "allowed-tools: Bash(git:*) Read Write", "metadata:\n  a: 1\n  b: true\n  c: null\n  d: [1, 2]\n  e: {f: g}\n",
    "a: >\n  x\n\n  y\n\n", "a: >2\n   x\n  y\n", "a: |\n  \ttab\n", "a: |\n \tx\n", "x: \"a\nb\"\ny: 1",
    "a:\n- b\n-\n  c: d\n", "a: -", "a: - ", "a: ?", "a: ? x", "a: x ?", "-", "- ", "a:\n  -\n", "- -\n",
    "a: \tb", "-\t\n", "- \t# c", "- a\t", "-\t- a", "a:\t\n  b: 1", "- \n\t\n- b", "a:\n  b\n\t\n", "x: [a,\n\tb]",
    "- a\n\t- b", "a: |\n  x\n\t\n", "a: >\n\t\n  x", "a: 1\n\t\nb: 2", "a:\n\t\n  b: 1", "# c\n\t\nb: 1",
    "a: 1\n  \t\nb: 2", "a: 1\n\t# c\nb: 2", "\t\na: 1", "a: 'x'\n\t\nb: 1", "a: [1]\n\t\nb: 1", "- a\n\t\n- b",
    "a:\n  - 1\n\t\n  - 2", "a: |\n  x\n\nb: 1\n\t\n", "a: 1 \t\nb: 2", "a: 1\n \t \nb: 2", "- a\n  \t\n- b",
    "a: 'x'\n  \t\nb: 1", "a:\n  b: c\n \t\n  d: e", "a:\n  b: c\n  \t\n  d: e", "a: |2\n  \tx\n", "a: b\n  c\n\t\n",
    "- 'a'\n  \t\n- b",
]


def lock():
    fd = os.open(LOCK, os.O_CREAT | os.O_RDWR)
    fcntl.flock(fd, fcntl.LOCK_EX)
    return fd


def dump(skill):
    return json.dumps(skill.model_dump(mode="json"))


def dumps(skills):
    return [dump(s) for s in skills]


def git(args, cwd=None, env=None):
    subprocess.run(["git", *args], cwd=cwd, env={**os.environ, **GIT_ENV, **(env or {})},
                   check=True, capture_output=True)


def git_out(args, cwd):
    return subprocess.run(["git", *args], cwd=cwd, env={**os.environ, **GIT_ENV},
                          capture_output=True, text=True).stdout.strip()


# Files: text, {"base64": ...}, {"symlink": target}, {"dir": True}.
def materialize(root, files):
    for rel, spec in files.items():
        path = root / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        if isinstance(spec, str):
            path.write_bytes(spec.encode())
        elif "base64" in spec:
            path.write_bytes(base64.b64decode(spec["base64"]))
        elif "symlink" in spec:
            os.symlink(spec["symlink"], path)
        elif "dir" in spec:
            path.mkdir(parents=True, exist_ok=True)


def fm(text, body="Body text.\n"):
    return f"---\n{text}---\n\n{body}"


MCP_JSON = json.dumps({
    "mcpServers": {
        "local": {"command": "${SKILL_ROOT}/bin/run", "args": ["--x", "${QA_UNSET_VAR:-fallback}"],
                  "env": {"TOKEN": "secret"}, "unknown": 1},
        "remote": {"type": "shttp", "url": "https://example.com/mcp", "headers": {"X-Key": "k"}},
    }
})

SKILLS_DIR = {
    "pdf-tools/SKILL.md": fm(
        "name: pdf-tools\ndescription: Extract text from PDF files. Use when <pdf> & docs.\nlicense: MIT\n"
        "compatibility: Requires poppler\nmetadata:\n  author: qa\n  version: 1.0\n  when: 2024-01-05\n"
        "  flag: yes\n  none: ~\n  list: [a, 1]\nallowed-tools: Bash(git:*)  Read\n"
        "triggers: [pdf, /pdf]\n",
        "# PDF tools\n\nUse ${input_file}.\n"),
    "pdf-tools/scripts/run.sh": "#!/bin/sh\necho hi\n",
    "pdf-tools/scripts/sub/x.py": "print(1)\n",
    "pdf-tools/references/ref.md": fm("name: ref\n"),
    "pdf-tools/assets/logo.png": {"base64": base64.b64encode(b"\x89PNG\r\n").decode()},
    "pdf-tools/assets/.hidden": "h",
    "pdf-tools/.mcp.json": MCP_JSON,
    "mcp-wrapped/SKILL.md": fm("description: servers at the root of .mcp.json\n"),
    "mcp-wrapped/.mcp.json": json.dumps({"srv": {"command": "x"}}),
    "mcp-bad/SKILL.md": fm("description: bad mcp json\n"),
    "mcp-bad/.mcp.json": "{not json",
    "nomatch/SKILL.md": fm("name: other-name\ndescription: d\n"),
    "Upper/SKILL.md": fm("description: d\n"),
    "lc/skill.md": fm("description: lowercase file name\ndisable-model-invocation: 'yes'\n"),
    "plain-agentskill/SKILL.md": "No frontmatter at all.\n",
    "inputs-skill/SKILL.md": fm("inputs:\n  - name: repo\n    description: The repo\n"),
    "group/inner/SKILL.md": fm("description: too deep\n"),
    "plain-dir/notes.md": fm("triggers: [notes]\n"),
    "git.md": fm("triggers:\n  - git\n  - github\n  - /gh\n"),
    "task.md": fm("inputs:\n  - name: branch\n    description: Branch name\ntriggers: [deploy]\n",
                  "Deploy ${branch} now.\n"),
    "task-empty.md": fm("inputs: []\n", "Nothing to ask.\n"),
    "task-vars.md": fm("inputs: []\n", "Needs ${thing}.\n"),
    "repo.md": "Always-on repo guidance.\n",
    "nested/deep/thing.md": fm("description: nested legacy\n"),
    "README.md": "# not a skill\n",
    "AGENTS.md": fm("name: ignored\n", "Agents file inside a skills dir.\n"),
    "dup-a.md": fm("name: shared\n", "first\n"),
    "dup-b.md": fm("name: shared\n", "second\n"),
    "invalid.md": fm("name: [unclosed\n"),
    "badtriggers.md": fm("triggers: notalist\n"),
    "paths.md": fm("paths: 'src/**/*.py, *.md, '\ntriggers: [p]\ninputs: []\n"),
    "paths-list.md": fm("paths:\n  - docs/**\n  - 1\n  - '  '\n"),
    "paths-empty.md": fm("paths: ' , '\ntriggers: [pe]\n"),
    "paths-bad.md": fm("paths: {a: 1}\n"),
    "longdesc.md": fm(f"description: {LONG}\n"),
    "longdesc-uni.md": fm("description: " + "é" * 1100 + "\n"),
    "desc-int.md": fm("description: 123\n"),
    "desc-date.md": fm("description: 2024-01-05\n"),
    "name-list.md": fm("name: [a, b]\n"),
    "name-int.md": fm("name: 42\n"),
    "name-date.md": fm("name: 2001-12-14 21:59:43.10 -5\n"),
    "name-null.md": fm("name:\n"),
    "allowed-list.md": fm("allowed_tools: [Read, 1, true, 2024-01-05]\n"),
    "allowed-bad.md": fm("allowed-tools: {a: 1}\n"),
    "meta-bad.md": fm("metadata: [a]\n"),
    "disable.md": fm("disable_model_invocation: on\n"),
    "disable-bad.md": fm("disable-model-invocation: maybe\n"),
    "license-null.md": fm("license: null\ncompatibility: ''\n"),
    "mcp-legacy.md": fm("mcp_tools:\n  mcpServers:\n    fs:\n      command: npx\n      args: [a]\n      timeout: 5\n      type: stdio\n"),
    "mcp-legacy-flat.md": fm("mcp_tools:\n  fs:\n    url: https://x.y\n    transport: shttp\n    enabled: false\n"),
    "mcp-legacy-empty.md": fm("mcp_tools: {}\n"),
    "mcp-legacy-bad.md": fm("mcp_tools: x\n"),
    "mcp-legacy-noendpoint.md": fm("mcp_tools:\n  fs:\n    args: [a]\n"),
    "crlf.md": "---\r\ntriggers: [crlf]\r\n---\r\n\r\nLine one\r\nLine two\r\n",
    "cr.md": "---\rdescription: old mac\r---\rBody\r",
    "bom.md": "\ufeff---\ndescription: bom\n---\nBody\n",
    "json.md": "{\n\"description\": \"json fm\", \"triggers\": [\"js\"]\n}\nJSON body\n",
    "json-bad.md": "{\n\"description\": \n}\nbody\n",
    "empty-fm.md": "---\n---\nbody only\n",
    "only-open.md": "---\nname: x\nbody without close\n",
    "content-key.md": fm("content: x\n"),
    "handler-key.md": fm("handler: x\n"),
    "int-key.md": fm("1: x\n"),
    "scalar-fm.md": fm("just a string\n"),
    "list-fm.md": fm("- a\n- b\n"),
    "inputs-bad.md": fm("inputs: x\n"),
    "inputs-null.md": fm("inputs:\n"),
    "inputs-badentry.md": fm("inputs:\n  - name: a\n"),
    "trig-int.md": fm("triggers: [1]\n"),
    "trig-empty.md": fm("triggers: []\n"),
    "leading-ws.md": "\n\n  ---\nname: ws\n---\nbody\n",
    "dashes.md": "-----\ntriggers: [dash]\n----   \n\n  Body with --- inside\n---\nmore\n",
    "dir.md": {"dir": True},
    "link.md": {"symlink": "repo.md"},
    "broken.md": {"symlink": "does-not-exist.md"},
    ".hidden.md": fm("triggers: [hidden]\n"),
    ".hd/x.md": "hidden dir file\n",
    "é.md": "unicode name\n",
    "a-c.md": "order dash\n",
    "a/b.md": "order slash\n",
    "UPPER.MD": "not matched by *.md\n",
    "multi.dot.name.md": "dots\n",
    "notes.txt": "ignored\n",
    "agents-name.md": fm("name: agents\n", "a legacy skill named agents\n"),
}

USER_TREE = {
    "home/.agents/skills/alpha/SKILL.md": fm("description: alpha skill\n"),
    "home/.agents/skills/x.md": fm("triggers: [x]\n", "from .agents\n"),
    "home/.openhands/skills/x.md": fm("triggers: [x]\n", "from .openhands (shadowed)\n"),
    "home/.openhands/skills/y.md": "y repo skill\n",
    "home/.openhands/microagents/z.md": fm("triggers: [z]\n"),
    "home/.openhands/microagents/y.md": "y again (shadowed)\n",
    "home/.openhands/skills/installed/inst-one/SKILL.md": fm("description: installed one\n"),
    "home/.openhands/skills/installed/inst-two/SKILL.md": fm("description: installed two (disabled)\n"),
    "home/.openhands/skills/installed/alpha/SKILL.md": fm("description: shadowed by user alpha\n"),
    "home/.openhands/skills/installed/bad_name/SKILL.md": fm("description: bad dir name\n"),
    "home/.openhands/skills/installed/inst-three/SKILL.md": fm("name: inst-three\ndescription: tracked\n"),
    "home/.openhands/skills/installed/.installed.json": json.dumps({"extensions": {
        "inst-two": {"name": "inst-two", "source": "local", "enabled": False,
                     "install_path": "/x/inst-two"},
        "inst-three": {"name": "inst-three", "source": "local", "enabled": True,
                       "install_path": "/x/inst-three"},
        "gone": {"name": "gone", "source": "local", "install_path": "/x/gone"},
    }}),
}

USER_SYMLINK_TREE = {
    "home/.openhands/skills/real/SKILL.md": fm("description: via symlinked .agents/skills\n"),
    "home/.openhands/skills/installed/inst/SKILL.md": fm("description: installed\n"),
    "home/.openhands/skills/installed/inst/notes.md": "must not load as a user skill\n",
    "home/.agents/skills": {"symlink": "../.openhands/skills"},
}

PROJECT_TREE = {
    "work/AGENTS.md": "---\nname: frontmatter-kept\n---\nRoot agents.\n",
    "work/CLAUDE.md": {"symlink": "AGENTS.md"},
    "work/agent.md": "agent.md maps to agents too\n",
    "work/.cursorrules": "cursor rules\r\nline two\n",
    "work/GEMINI.md": "gemini\n",
    "work/sub/AGENTS.md": "sub agents\n",
    "work/sub/deeper/claude.md": "deeper claude\n",
    # One instruction file per directory: Python's walk keeps a directory's
    # files in listing order, which differs between file systems.
    "work/other/GEMINI.md": "other gemini\n",
    "work/node_modules/x/AGENTS.md": "skipped\n",
    "work/.hidden/AGENTS.md": "skipped\n",
    "work/.agents/skills/proj/SKILL.md": fm("description: project skill\n"),
    "work/.agents/skills/agents.md": "named agents: shadowed by AGENTS.md\n",
    "work/.openhands/skills/proj.md": fm("name: proj\n", "shadowed\n"),
    "work/.openhands/skills/other.md": fm("triggers: [other]\n"),
    "work/.openhands/microagents/legacy.md": "legacy microagent\n",
}

PROJECT_GIT_TREE = {
    "repo/AGENTS.md": "repo root agents\n",
    "repo/.gitignore": "ignored/\n",
    "repo/ignored/AGENTS.md": "ignored by git\n",
    "repo/.openhands/skills/root-skill.md": "root skill\n",
    "repo/.openhands/skills/shared.md": "root shared (shadowed)\n",
    "repo/sub/CLAUDE.md": "sub claude\n",
    "repo/sub/pkg/AGENTS.md": "pkg agents\n",
    "repo/sub/node_modules/AGENTS.md": "listed by git\n",
    "repo/sub/.openhands/skills/shared.md": "sub shared\n",
}

PUBLIC_TREE = {
    "ext/skills/alpha/SKILL.md": fm("description: public alpha\ntriggers: [alpha]\n"),
    "ext/skills/beta/SKILL.md": fm("description: public beta\n"),
    "ext/skills/beta/references/guide.md": "reference\n",
    "ext/skills/gamma.md": fm("triggers: [gamma]\n"),
    "ext/skills/delta/SKILL.md": fm("name: wrong\n"),
    "ext/skills/README.md": "readme\n",
    "ext/skills/nested/epsilon.md": "nested public\n",
    "ext/marketplaces/default.json": json.dumps({
        "name": "default", "owner": {"name": "QA"},
        "plugins": [{"name": "alpha", "source": "./skills/alpha"},
                    {"name": "gamma", "source": {"source": "github", "repo": "x/y"}},
                    {"name": "missing", "source": "./skills/missing"},
                    {"name": "delta", "source": "./skills/delta"}],
    }),
    "ext/marketplaces/broken.json": "{",
    "ext/marketplaces/noowner.json": json.dumps({"name": "x", "plugins": []}),
    "home/.agents/skills/alpha/SKILL.md": fm("description: user alpha shadows public\n"),
    "home/.openhands/skills/mine.md": "user skill\n",
    "work/.agents/skills/beta/SKILL.md": fm("description: project beta\n"),
    "work/AGENTS.md": "project agents\n",
}
# A copy of ext without the default marketplace, where every public skill
# loads in directory order.
PUBLIC_TREE.update({"nodefault/" + k[len("ext/"):]: v for k, v in PUBLIC_TREE.items()
                    if k.startswith("ext/") and not k.endswith("default.json")})


class Env:
    def __init__(self, **values):
        self.values = values

    def __enter__(self):
        self.saved = {k: os.environ.get(k) for k in self.values}
        for k, v in self.values.items():
            if v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = v

    def __exit__(self, *exc):
        for k, v in self.saved.items():
            if v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = v


def set_home(home):
    """USER_SKILLS_DIRS and the installed dir, as the SDK computes them at import."""
    persistence = home / ".openhands"
    skill_mod.USER_SKILLS_DIRS[:] = [home / ".agents" / "skills", persistence / "skills",
                                     persistence / "microagents"]
    installed_mod.DEFAULT_INSTALLED_SKILLS_DIR = persistence / "skills" / "installed"


def run_case(name, files, ops):
    case_root = ROOT / "cases" / name
    materialize(case_root, files)
    results = []
    for op in ops:
        results.append({"op": op, "result": run_op(case_root, op)})
    return {"name": name, "files": files, "ops": results}


def run_op(root, op):
    kind = op["kind"]
    _invalidate_public_skills_cache()
    env = {k: (v.replace("{root}", str(root)) if isinstance(v, str) else v)
           for k, v in op.get("env", {}).items()}
    with Env(**env):
        if "home" in op:
            set_home(root / op["home"])
        if kind == "file":
            base = root / op["base"] if "base" in op else None
            try:
                return {"dump": dump(Skill.load(root / op["path"], base, strict=op.get("strict", True)))}
            except Exception as e:
                return {"error": type(e).__name__}
        if kind == "dir":
            repo, knowledge, agent = load_skills_from_dir(root / op["path"])
            return {k: [[n, dump(s)] for n, s in d.items()]
                    for k, d in (("repo", repo), ("knowledge", knowledge), ("agent", agent))}
        if kind == "user":
            return dumps(load_user_skills())
        if kind == "project":
            return dumps(load_project_skills(root / op["path"]))
        if kind == "public":
            skills = load_public_skills(ref="main", marketplace_path=op.get("marketplace", "marketplaces/default.json"))
            out = dumps(skills)
            return sorted(out) if op.get("sorted") else out
        if kind == "available":
            work = root / op["work"] if "work" in op else None
            got = load_available_skills(work, include_user=op.get("user", False),
                                        include_project=op.get("project", False),
                                        include_public=op.get("public", False))
            return [[n, dump(s)] for n, s in got.items()]
        if kind == "profile":
            return dumps(skills_service.discover_profile_skills())
        if kind == "public_names":
            return sorted(skills_service.discover_public_skill_names())
        if kind == "all":
            r = skills_service.load_all_skills(load_public=op.get("public", True), load_user=op.get("user", True),
                                               load_project=op.get("project", True), load_org=False,
                                               project_dir=str(root / op["work"]) if "work" in op else None)
            return {"skills": dumps(r.skills), "sources": r.sources}
    raise ValueError(kind)


def load_cases():
    home_env = {"OH_PERSISTENCE_DIR": None, "EXTENSIONS_PATH": None}
    cases = [
        run_case("dir", SKILLS_DIR, [
            {"kind": "dir", "path": "."},
            {"kind": "file", "path": "nomatch/SKILL.md", "strict": False},
            {"kind": "file", "path": "Upper/SKILL.md", "strict": False},
            {"kind": "file", "path": "nested/deep/thing.md"},
            {"kind": "file", "path": "nested/deep/thing.md", "base": "nested"},
            {"kind": "file", "path": "multi.dot.name.md"},
            {"kind": "file", "path": ".hidden.md"},
            {"kind": "file", "path": "AGENTS.md", "base": "."},
            {"kind": "file", "path": "missing.md"},
            {"kind": "file", "path": "group/inner/SKILL.md"},
            {"kind": "dir", "path": "pdf-tools"},
        ]),
        run_case("user", USER_TREE, [{"kind": "user", "home": "home", "env": home_env}]),
        run_case("user-symlink", USER_SYMLINK_TREE, [{"kind": "user", "home": "home", "env": home_env}]),
        run_case("project", PROJECT_TREE, [{"kind": "project", "path": "work"},
                                           {"kind": "project", "path": "work/sub"},
                                           {"kind": "project", "path": "nowhere"}]),
    ]
    git_root = ROOT / "cases" / "project-git" / "repo"
    materialize(ROOT / "cases" / "project-git", PROJECT_GIT_TREE)
    git(["init", "-q", "-b", "main"], cwd=git_root)
    cases.append({"name": "project-git", "files": PROJECT_GIT_TREE, "git_init": ["repo"],
                  "ops": [{"op": op, "result": run_op(ROOT / "cases" / "project-git", op)}
                          for op in ({"kind": "project", "path": "repo/sub"},
                                     {"kind": "project", "path": "repo"})]})
    pub_env = {"EXTENSIONS_PATH": "{root}/ext", "OH_PERSISTENCE_DIR": None, "OH_PUBLIC_SKILLS_ENABLED": None}
    cases.append(run_case("public", PUBLIC_TREE, [
        {"kind": "public", "env": pub_env, "sorted": True},
        {"kind": "public", "env": pub_env, "marketplace": None},
        {"kind": "public", "env": pub_env, "marketplace": "marketplaces/nope.json"},
        {"kind": "public", "env": pub_env, "marketplace": "marketplaces/broken.json"},
        {"kind": "public", "env": pub_env, "marketplace": "marketplaces/noowner.json"},
        {"kind": "public", "env": {**pub_env, "OH_PUBLIC_SKILLS_ENABLED": "false"}, "marketplace": None},
        {"kind": "public", "env": {**pub_env, "OH_PUBLIC_SKILLS_ENABLED": "bogus"}, "marketplace": None},
        {"kind": "public", "env": {**pub_env, "EXTENSIONS_PATH": "{root}/home"}, "marketplace": None},
        {"kind": "available", "env": {**pub_env, "EXTENSIONS_PATH": "{root}/nodefault"}, "home": "home",
         "work": "work", "user": True, "project": True, "public": True},
        {"kind": "available", "env": {**pub_env, "EXTENSIONS_PATH": "{root}/nodefault"}, "home": "home",
         "work": "work", "project": True},
        {"kind": "profile", "env": {**pub_env, "EXTENSIONS_PATH": "{root}/nodefault"}, "home": "home"},
        {"kind": "public_names", "env": {**pub_env, "EXTENSIONS_PATH": "{root}/nodefault"}, "home": "home"},
        {"kind": "all", "env": {**pub_env, "EXTENSIONS_PATH": "{root}/nodefault"}, "home": "home",
         "work": "work"},
    ]))
    return cases


def git_cases():
    """update_skills_repository against a local bare repository."""
    base = ROOT / "git"
    origin = base / "origin.git"
    work = base / "work"
    cache = base / "cache"
    git(["init", "-q", "--bare", "-b", "main", str(origin)])
    git(["clone", "-q", str(origin), str(work)])
    (work / "skills").mkdir(parents=True)
    (work / "skills" / "one.md").write_text("first skill\n")
    git(["add", "."], cwd=work)
    git(["commit", "-q", "-m", "one"], cwd=work)
    git(["tag", "v1"], cwd=work)
    git(["push", "-q", "origin", "main", "v1"], cwd=work)
    first = git_out(["rev-parse", "HEAD"], work)

    url = f"file://{origin}"
    steps = []

    def state(ref, result):
        repo = cache / "public-skills"
        return {
            "ref": ref,
            "result": None if result is None else str(result),
            "head": git_out(["rev-parse", "HEAD"], repo) if repo.exists() else None,
            "branch": git_out(["config", "--get", "openhands.requested-branch"], repo) if repo.exists() else None,
            "refs": git_out(["for-each-ref", "--format=%(refname) %(objectname)"], repo) if repo.exists() else None,
            "pinned": is_skills_repo_pinned(repo, ref) if repo.exists() else None,
        }

    def step(ref):
        steps.append(state(ref, update_skills_repository(url, ref, cache)))

    step("main")
    (work / "skills" / "two.md").write_text("second skill\n")
    git(["add", "."], cwd=work)
    git(["commit", "-q", "-m", "two"], cwd=work, env={"GIT_COMMITTER_DATE": "2026-01-02T00:00:00+00:00",
                                                       "GIT_AUTHOR_DATE": "2026-01-02T00:00:00+00:00"})
    git(["push", "-q", "origin", "main"], cwd=work)
    step("main")
    step("v1")
    step(first)
    step("no-such-ref")
    step("main")
    with Env(OH_PERSISTENCE_DIR=str(base / "persist"), EXTENSIONS_PATH=None):
        _invalidate_public_skills_cache()
        public = dumps(load_public_skills(repo_url=url, ref="v1", marketplace_path=None))
        public_cache = sorted(str(p.relative_to(base / "persist")) for p in (base / "persist").glob("cache/skills/*"))
    origin.rename(base / "moved.git")
    step("main")
    step("v1")
    return {"first": first, "steps": steps, "public": public, "public_cache": public_cache}


PROMPT_SKILLS = [
    {"name": "with-desc", "content": "ignored", "description": "Does <things> & 'stuff'."},
    {"name": " spaced ", "content": "x", "description": "  padded  "},
    {"name": "no-desc", "content": "# Title\n\n## Sub\n\nFirst real line.\nSecond line.\n"},
    {"name": "only-headings", "content": "# A\n# B\n"},
    {"name": "empty", "content": ""},
    {"name": "long", "content": "x", "description": "d" * 1500},
    {"name": "long-content", "content": "\n\n  " + "c" * 50 + "  \nrest of the content\n"},
    {"name": "uni", "content": "é" * 30 + "\n" + "ü" * 10},
]

TRIGGER_SKILLS = [
    {"name": "kw", "content": "x", "trigger": {"type": "keyword", "keywords": ["git", "/linear", "C++", "pull request", "ÉTÉ", ""]}},
    {"name": "task", "content": "x", "trigger": {"type": "task", "triggers": ["/deploy", "ship it"]},
     "inputs": [{"name": "a", "description": "b"}]},
    {"name": "none", "content": "x"},
    {"name": "path", "content": "x", "trigger": {"type": "path", "paths": ["src/**/*.py", "*.md", "docs/?.txt", "a/**", "x[1].y"]}},
]

MESSAGES = ["use git please", "check github", "GIT!", "/linear ticket", "my/linear", "c++ code", "learn c++",
            "open a pull request", "pullrequest", "été", "ÉTÉ time", "/deploy now", "deploy", "ship it!",
            "", "tissue issue", "git-hub", "über git"]

PATHS = ["src/a.py", "src/x/y/z.py", "src/a.pyc", "README.md", "docs/sub/x.md", "docs/a.txt", "docs/ab.txt",
         "a", "a/b/c", "x[1].y", "x1.y", "src/.hidden.py", "main.py"]


def prompt_and_triggers():
    skills = [Skill(**s) for s in PROMPT_SKILLS]
    prompts = {
        "skills": PROMPT_SKILLS,
        "dumps": dumps(skills),
        "prompt": to_prompt(skills),
        "prompt_20": to_prompt(skills, max_description_length=20),
        "empty": to_prompt([]),
    }
    tskills = [Skill(**s) for s in TRIGGER_SKILLS]
    triggers = {
        "skills": TRIGGER_SKILLS,
        "dumps": dumps(tskills),
        "types": [s.get_skill_type() for s in tskills],
        "matches": [[s.match_trigger(m) for m in MESSAGES] for s in tskills],
        "messages": MESSAGES,
        "paths": PATHS,
        "path_matches": [[s.match_path_trigger(p) for p in PATHS] for s in tskills],
        "globs": [[p, g, path_matches_glob(p, g)] for p in PATHS
                  for g in ["**", "**/x", "*", "src/*", "", "a/**/c", "?", "docs/**/*.md"]],
    }
    return prompts, triggers


def yaml_cases():
    handler = YAMLHandler()
    cases = []

    def record(name, text):
        try:
            value = yaml.load(text, Loader=yaml.CSafeLoader)
            cases.append({"name": name, "yaml": text, "repr": repr(value)})
        except Exception as e:
            cases.append({"name": name, "yaml": text, "error": f"{type(e).__name__}: {e}"})

    for i, text in enumerate(ADVERSARIAL):
        record(f"adversarial {i}", text)
    for path in sorted(EXT.rglob("*.md")):
        if ".git" in path.parts:
            continue
        text = path.read_text(encoding="utf-8").replace("\r\n", "\n").strip()
        if not handler.detect(text):
            continue
        try:
            _, front, _ = handler.FM_BOUNDARY.split(text, 2)
        except ValueError:
            continue
        record(str(path.relative_to(EXT)), front)
    return cases


def public_fixture(commit):
    def digest(text):
        return hashlib.sha256(text.encode()).hexdigest()

    with Env(EXTENSIONS_PATH=str(EXT)):
        _invalidate_public_skills_cache()
        skills = load_public_skills(ref="main", marketplace_path=None)
        _invalidate_public_skills_cache()
        default = load_public_skills(ref="main")
        _invalidate_public_skills_cache()
        market = load_public_skills(ref="main", marketplace_path="marketplaces/openhands-extensions.json")
    keep = sorted(s.name for s in skills if s.resources or s.trigger is not None)[:3] + [skills[0].name]
    return {
        "commit": commit,
        "path": str(EXT),
        "all": [[s.name, digest(dump(s))] for s in skills],
        "full": {s.name: dump(s) for s in skills if s.name in keep},
        "prompt": digest(to_prompt(skills)),
        "default": [[s.name, digest(dump(s))] for s in default],
        "marketplace": sorted([s.name, digest(dump(s))] for s in market),
    }


def prepare_extensions():
    ref = os.environ.get("EXTENSIONS_REF", "main")
    if EXT.exists():
        shutil.rmtree(EXT)
    source = os.environ.get("EXTENSIONS_CLONE")
    if source:
        shutil.copytree(source, EXT, symlinks=True)
    else:
        subprocess.run(["git", "clone", "-q", "https://github.com/OpenHands/extensions", str(EXT)], check=True)
    subprocess.run(["git", "checkout", "-q", ref], cwd=EXT, check=True)
    return git_out(["rev-parse", "HEAD"], EXT)


def main():
    out = pathlib.Path(sys.argv[1])
    fd = lock()
    try:
        if ROOT.exists():
            shutil.rmtree(ROOT)
        ROOT.mkdir(parents=True)
        commit = prepare_extensions()
        prompts, triggers = prompt_and_triggers()
        load = {
            "root": str(ROOT),
            "cases": load_cases(),
            "git": git_cases(),
            "prompts": prompts,
            "triggers": triggers,
        }
        (out / "skills_yaml.json").write_text(json.dumps({"cases": yaml_cases()}, ensure_ascii=False, indent=1) + "\n")
        (out / "skills_load.json").write_text(json.dumps(load, ensure_ascii=False, indent=1) + "\n")
        (out / "skills_public.json").write_text(json.dumps(public_fixture(commit), ensure_ascii=False, indent=1) + "\n")
    finally:
        os.close(fd)


if __name__ == "__main__":
    main()
