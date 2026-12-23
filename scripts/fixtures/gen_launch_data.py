"""What a conversation launch reads from the Python process, as data for actor-box.

- `tool_modules`: `get_tool_module_qualnames()` in a started server (the
  tools its imports register: terminal, file editor, task tracker, browser,
  and the rest), which a new conversation's `meta.json` records for the
  tools its agent uses.
- `context_windows`: `LLM(model=name).effective_max_input_tokens` for every
  model name the catalog knows (the names `gen_reasoning_effort.py` asks
  about), where LiteLLM's metadata has one. The default condenser inherits
  it as `max_tokens` when the settings do not set one.

LiteLLM reads its model-cost map from the network unless
`LITELLM_LOCAL_MODEL_COST_MAP` is set; this script sets it.

Run with the agent-server's venv:
  cd /tmp
  OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_launch_data.py $ACTOR_BOX/priv/python/llm_catalog.json > $ACTOR_BOX/priv/python/launch.json
"""

import json
import logging
import os
import sys
import tempfile
from importlib.metadata import version
from pathlib import Path

os.environ["LITELLM_LOCAL_MODEL_COST_MAP"] = "True"
os.environ["OH_PERSISTENCE_DIR"] = tempfile.mkdtemp(prefix="qa-launch-")
logging.disable(logging.CRITICAL)

import litellm  # noqa: E402
from fastapi.testclient import TestClient  # noqa: E402

from openhands.agent_server.api import create_app  # noqa: E402
from openhands.agent_server.config import Config  # noqa: E402
from openhands.sdk.llm.llm import LLM  # noqa: E402
from openhands.sdk.tool.registry import get_tool_module_qualnames  # noqa: E402

root = Path(tempfile.mkdtemp(prefix="qa-launch-"))
config = Config(session_api_keys=["k"], conversations_path=root / "conversations", preload_tools=False)
with TestClient(create_app(config)):
    tool_modules = dict(sorted(get_tool_module_qualnames().items()))

catalog = json.load(open(sys.argv[1]))
names = set(catalog["models"])
for provider, models in catalog["verified"].items():
    for model in models:
        names.add(model)
        names.add(f"{provider}/{model}")
        names.add(f"litellm_proxy/{model}")
for key, info in litellm.model_cost.items():
    if key == "sample_spec" or not isinstance(info, dict):
        continue
    names.add(key)
    provider = info.get("litellm_provider")
    if isinstance(provider, str) and "/" not in key:
        names.add(f"{provider}/{key}")

windows = {}
for name in sorted(names):
    try:
        tokens = LLM(model=name).effective_max_input_tokens
    except Exception:
        continue
    if tokens is not None:
        windows[name] = tokens

json.dump(
    {
        "generated_from": {
            "litellm": version("litellm"),
            "openhands-sdk": version("openhands-sdk"),
            "openhands-agent-server": version("openhands-agent-server"),
        },
        "tool_modules": tool_modules,
        "context_windows": windows,
    },
    sys.stdout,
    ensure_ascii=False,
    indent=0,
)
print()
sys.stdout.flush()
os._exit(0)
