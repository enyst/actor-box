"""Which models offer a reasoning-effort setting, as data for actor-box.

A conversation's `current_effort` and `available_efforts` come from
`LLM.available_reasoning_efforts()`, which asks the SDK's model features
(LiteLLM metadata plus the SDK's own rules) whether the model supports
`reasoning_effort`. That cannot be ported line by line, so this records the
answer for every model the catalog knows (`llm_catalog.json`'s models,
each verified model under its provider's prefix, bare and as
`litellm_proxy/...`, and LiteLLM's model-cost names, bare and under their
provider's prefix), with no base URL and no capability overrides, plus the
SDK's effort levels.

LiteLLM reads its model-cost map from the network unless
`LITELLM_LOCAL_MODEL_COST_MAP` is set; this script sets it. Models behind
the OpenHands proxy (`openhands/...`) try to read the proxy's model info;
without network access they fall back as a server without network does.

Run with the agent-server's venv:
  cd /tmp
  OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_reasoning_effort.py $ACTOR_BOX/priv/python/llm_catalog.json > $ACTOR_BOX/priv/python/reasoning_effort.json
"""

import json
import logging
import os
import sys
from importlib.metadata import version

os.environ["LITELLM_LOCAL_MODEL_COST_MAP"] = "True"
logging.disable(logging.CRITICAL)

import litellm  # noqa: E402

from openhands.sdk.llm.llm import LLM, REASONING_EFFORT_LEVELS  # noqa: E402

catalog = json.load(open(sys.argv[1]))
names = set(catalog["models"])
for provider, models in catalog["verified"].items():
    for model in models:
        names.add(model)
        names.add(f"{provider}/{model}")
        names.add(f"litellm_proxy/{model}")
# LiteLLM's own names, bare and under their provider's prefix.
for key, info in litellm.model_cost.items():
    if key == "sample_spec" or not isinstance(info, dict):
        continue
    names.add(key)
    provider = info.get("litellm_provider")
    if isinstance(provider, str) and "/" not in key:
        names.add(f"{provider}/{key}")

supported = []
for name in sorted(names):
    try:
        if LLM(model=name).supports_reasoning_effort():
            supported.append(name)
    except Exception:
        pass

json.dump(
    {
        "generated_from": {
            "litellm": version("litellm"),
            "openhands-sdk": version("openhands-sdk"),
        },
        "levels": list(REASONING_EFFORT_LEVELS),
        "models": supported,
    },
    sys.stdout,
    ensure_ascii=False,
    indent=0,
)
print()
sys.stdout.flush()
os._exit(0)
