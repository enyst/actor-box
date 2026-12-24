"""Record what the SDK's terminal makes of commands before it sends them.

For each command: `split_bash_commands` (the statements a multi-line input
is refused as), `escape_bash_special_chars` (the text sent to the shell)
and `needs_heredoc_completion_boundary` (whether the completion marker is
appended), from `openhands.tools.terminal.utils.command`, which reads the
command with tree-sitter-bash. Also the PS1 prompt the shells are given.

Run with the agent-server's venv:
  cd /tmp
  OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_terminal_bash.py > $ACTOR_BOX/test/fixtures/terminal_bash_cases.json
"""

import json
import sys

from openhands.tools.terminal.metadata import CmdOutputMetadata
from openhands.tools.terminal.utils.command import (
    escape_bash_special_chars,
    needs_heredoc_completion_boundary,
    split_bash_commands,
)

CASES = [
    "",
    "   ",
    "ls",
    "echo hello && pwd",
    "echo one\necho two",
    "echo one\n\necho two\n",
    "echo a; echo b",
    "echo a;\necho b",
    "echo a &&\necho b",
    "echo a |\n  grep a",
    "ls # a comment\npwd",
    "# only a comment",
    "# comment\nls",
    "ls\n# trailing comment",
    "echo 'one\ntwo'",
    'echo "one\ntwo"',
    "echo $'a\\nb'\necho c",
    "echo 'unclosed",
    'echo "unclosed',
    "echo $(date\necho x)",
    "echo `date`\npwd",
    "if true; then\n  echo yes\nfi",
    "if true; then\n  echo yes\nfi\necho after",
    "for i in 1 2 3; do\n  echo $i\ndone",
    "while false; do :; done\necho end",
    "case $x in\n  a) echo a;;\n  *) echo other;;\nesac",
    "{ echo a\necho b; }",
    "( cd /tmp\npwd )",
    "fi",
    "echo )",
    "echo a &&",
    "cat <<EOF\nhello\nEOF",
    "cat <<EOF\nhello\nEOF\necho after",
    "cat <<'EOF' > notes.txt\nfirst line\n  indented $HOME\nEOF\ncat notes.txt",
    "cat <<-EOF\n\thello\n\tEOF\necho after",
    'cat <<"END"\n$not_expanded\nEND\nls',
    "cat <<EOF\nunterminated",
    "python - <<'EOF'\nprint('hi')\nEOF",
    "find . -name '*.py' -exec grep -l foo {} \\;",
    "echo x; echo y\\;z",
    "echo 'a\\;b' \"c\\;d\" e\\;f",
    "echo a\\|b a\\&b a\\<b a\\>b",
    "echo ${HOME}\\; $(echo \\;) `echo \\;`",
    "echo hi # tail \\; comment",
    "echo ${#API_TOKEN}",
    "read -p 'Name? ' name && echo \"Hello, $name\"",
    "printf '\\033[31mred\\033[0m\\n'",
    "ls missing-file",
    "echo hi &> /dev/null",
    "echo a\\\nb",
    "x=1\ny=2",
    "sleep 1 &\nwait",
    "echo $((1 + 2))\necho $(( 3 ))",
    "[[ -f x ]] && echo yes",
    "echo \"$(echo \"nested\")\"\npwd",
    "git commit -m 'msg' && git push",
    "seq 1 15000",
]


def main():
    out = {
        "ps1": CmdOutputMetadata.to_ps1_prompt(),
        "cases": [
            {
                "command": c,
                "split": split_bash_commands(c),
                "escaped": escape_bash_special_chars(c),
                "heredoc_boundary": needs_heredoc_completion_boundary(c),
            }
            for c in CASES
        ],
    }
    json.dump(out, sys.stdout, indent=1, ensure_ascii=False)
    print()


if __name__ == "__main__":
    main()
