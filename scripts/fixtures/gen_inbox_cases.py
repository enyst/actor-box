"""Record the resolution judge's pure parts and `ask_line` from the SDK.

Run with the agent server's venv:
    python -I -B scripts/fixtures/gen_inbox_cases.py > test/fixtures/inbox_cases.json
"""

import json
from importlib.metadata import version

from openhands.agent_server.conversation_turns import ask_line
from openhands.sdk.conversation.resolution import (
    RESOLUTION_QUESTIONS,
    _parse_llm_answers,
    verdict_from_judgments,
)

NAMES = list(RESOLUTION_QUESTIONS)

JUDGMENTS = [
    {},
    {"handled": 0.95, "task_done": 0.92},
    {"handled": 0.95, "task_done": 0.92, "asks_user": 0.19},
    {"handled": 0.95, "task_done": 0.92, "asks_user": 0.2},
    {"handled": 0.95, "task_done": 0.92, "reports_problem": 0.6},
    {"handled": 0.6, "task_done": 0.3, "asks_user": 0.9, "offers_choice": 0.7},
    {"handled": 0.9, "task_done": 0.9, "hands_off_review": 0.5, "asks_to_check": 0.5},
    {"handled": 0.9, "task_done": 0.5},
    {"handled": 1.0, "task_done": 1.0, "offers_choice": 0.49},
    {"handled": 0.855, "task_done": 0.86},
    {"handled": 0.125, "task_done": 0.135},
]

TEXTS = [
    None,
    "",
    "   \n\n  ",
    "One line.",
    "First paragraph.\n\nSecond   paragraph\nwith a break.",
    "Para one.\n\n\n\nPara two.\n\n   \n\n",
    "x" * 199,
    "x" * 200,
    "word " * 60,
    "Ünïcödé 🚀 " * 30,
]

REPLIES = [
    "",
    "no json here",
    '{"handled": {"probability": 0.9}}',
    'Sure:\n```json\n{"handled": {"probability": "0.7"}, "task_done": {"probability": true}}\n```\nDone {x}',
    '{"handled": {"probability": 1.5}, "task_done": {"probability": -2}, "asks_user": 0.9}',
    '{"handled": {"probability": "nope"}, "asks_user": {"probability": null}, "offers_choice": {"probability": " 0.25 "}}',
    '{"handled": {"probability": 0.9},}',
    '{"handled": {"probability": 1}, "task_done": {"probability": 0}, "reports_problem": {"probability": 0.5, "why": {"a": 1}}}',
]


def parse(text):
    try:
        answers = _parse_llm_answers(text, RESOLUTION_QUESTIONS)
    except Exception as error:  # the judge fails
        return {"error": type(error).__name__}
    return {"judgments": {name: answers[name].probability for name in NAMES}}


def main():
    out = {
        "generated_from": {
            "openhands-sdk": version("openhands-sdk"),
            "openhands-agent-server": version("openhands-agent-server"),
        },
        "verdicts": [],
        "ask_lines": [{"text": t, "line": ask_line(t)} for t in TEXTS],
        "replies": [{"text": r, **parse(r)} for r in REPLIES],
    }
    for judgments in JUDGMENTS:
        v = verdict_from_judgments(judgments)
        out["verdicts"].append(
            {
                "judgments": judgments,
                "probability": v.probability,
                "owed": v.owed,
                "note": v.note(),
                "needs_user": v.needs_user,
                "resolved": v.resolved,
            }
        )
    print(json.dumps(out, indent=1, ensure_ascii=False))


if __name__ == "__main__":
    main()
