"""Record project_prompts' texts for `test/actor_box/projects/prompts_test.exs`.

Writes `test/fixtures/project_prompt_cases.json`: conversation mentions,
coordinator `<PROJECT>` bodies (memory cut included) and the source
conversation note, from the Python server's own functions.

  OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_project_prompt_cases.py > $ACTOR_BOX/test/fixtures/project_prompt_cases.json
"""

import json
import uuid

from openhands.agent_server.project_prompts import project_context, source_conversation_note
from openhands.sdk import LLM, Agent
from openhands.sdk.agent.base import PROJECT_COORDINATOR_PROMPT, PROJECT_WORKER_PROMPT
from openhands.sdk.conversation.types import conversation_mention

ID = uuid.UUID("c00d0001-0000-4000-8000-000000000001")
TITLES = [None, "", "  ", "Plain", "A [bracketed] (title) with \"quotes\" and `ticks`\\", "line\none\x1ctwo\u2003three", "é" * 100, "x" * 79 + " yz"]
CONTEXTS = [
    ("Alpha", "", None),
    ("  Beta \n release ", " Ship the beta. ", ""),
    ("Gamma\u2003x", "goal", "- Prefer small PRs.\n"),
    ("Delta", "\n", "é" * 5999 + " " + "tail " * 10),
    ("Eps", "g", "  " + "y" * 7000 + "  "),
]


def static_cases():
    # Each project preset's static system message (no tools), with and
    # without a persona, as the agent's plaintext dump renders it.
    llm = LLM(model="openai/fake-model", api_key="k", usage_id="default")
    out = []
    for filename in (PROJECT_COORDINATOR_PROMPT, PROJECT_WORKER_PROMPT):
        for persona in (None, "A terse helper."):
            agent = Agent(llm=llm, tools=[], system_prompt_filename=filename, persona=persona)
            out.append({"agent": json.loads(agent.model_dump_json(context={"expose_secrets": True})), "text": agent.static_system_message})
    return out


def main():
    out = {
        "mentions": [{"title": t, "id": str(ID), "text": conversation_mention(t, ID)} for t in TITLES],
        "contexts": [
            {"name": n, "description": d, "memory": m, "id": str(ID),
             "text": project_context(n, d, started_by=None, memory=m, coordinator_id=ID)}
            for n, d, m in CONTEXTS
        ],
        "static": static_cases(),
        "notes": [{"title": t, "id": str(ID), "text": source_conversation_note(t, ID)} for t in TITLES[:4]],
    }
    print(json.dumps(out, indent=1, ensure_ascii=False))


if __name__ == "__main__":
    main()
