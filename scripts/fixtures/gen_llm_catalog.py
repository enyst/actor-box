"""The LLM catalog the Python server serves, as data for ActorBox.LLM.Catalog.

Records the inputs of `llm_router.py`'s catalog routes, as the server
computes them at import: LiteLLM's provider names, the models
`get_supported_llm_models()` returns without AWS credentials (sorted and
unique: the routes only ever sort and dedupe them), the curated
`VERIFIED_MODELS` in their order, and `OPENAI_CODEX_MODELS` sorted.

LiteLLM reads its model-cost map from the network at import unless
`LITELLM_LOCAL_MODEL_COST_MAP` is set; this script sets it, so the snapshot
is the map bundled with the pinned LiteLLM (also what a server without
network access serves).

Run with the agent-server's venv:
  cd /tmp
  OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_llm_catalog.py > $ACTOR_BOX/priv/python/llm_catalog.json
"""

import json
import os
import sys
from importlib.metadata import version

os.environ["LITELLM_LOCAL_MODEL_COST_MAP"] = "True"

from openhands.sdk.llm.auth.openai import OPENAI_CODEX_MODELS
from openhands.sdk.llm.utils.unverified_models import (
    _get_litellm_provider_names,
    get_supported_llm_models,
)
from openhands.sdk.llm.utils.verified_models import VERIFIED_MODELS

json.dump(
    {
        "generated_from": {
            "litellm": version("litellm"),
            "openhands-sdk": version("openhands-sdk"),
            "openhands-agent-server": version("openhands-agent-server"),
        },
        "providers": sorted(_get_litellm_provider_names()),
        "models": sorted(set(get_supported_llm_models())),
        "verified": VERIFIED_MODELS,
        "openai_codex_models": sorted(OPENAI_CODEX_MODELS),
    },
    sys.stdout,
    ensure_ascii=False,
    indent=0,
)
print()
