"""Record what the SDK's agent puts in front of the model, for actor-box.

Writes `priv/python/agent_data.json`:

- `prompt`: the system prompt's section texts, taken from the SDK's section
  registry (`openhands.sdk.context.prompts`): every static body in
  registration order with the guard it needs, the variants of the
  templated ones (the memory guidance, the risk tiers, the model-specific
  `<IMPORTANT>` blocks), the default soul, and the dynamic sections
  rendered with marker inputs so actor-box only fills them in;
- `model_prompt_spec`: the family and variant patterns of
  `get_model_prompt_spec`;
- `tools`: for every tool spec the server can resolve without parameters,
  and every built-in tool class, the `ToolDefinition`s it creates, each as
  the `SystemPromptEvent` stores it (`model_dump(mode="json",
  exclude_none=True)`), as the Chat Completions request declares it
  (`to_openai_tool(add_security_risk_prediction=True)`), and its
  `prompt_guidance`. They are created in a real `LocalConversation` whose
  working directory is `WORKING_DIR`; each is created again under a second
  directory, and a tool whose output differs in anything but that path is
  left out (`unsupported`). `switch_llm`'s description keeps a
  `{profiles}` marker for the saved LLM profiles;
- `model_features`: what `LLM` decides from the model name for the Chat
  Completions request (`effective_max_output_tokens`,
  `_model_features()`, `vision_is_active()`) for the catalog's verified
  models and the fixtures' `openai/fake-model`, each with a `base_url`
  (a custom endpoint, as the fixtures use).

Run with the agent-server's venv:
  cd /tmp
  OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_agent_data.py $ACTOR_BOX/priv/python/llm_catalog.json > $ACTOR_BOX/priv/python/agent_data.json
"""

import json
import os
import sys
import tempfile
from importlib.metadata import version
from pathlib import Path

import openhands.agent_server.api  # noqa: F401  (registers the server's tools)
import openhands.tools  # noqa: F401
from openhands.sdk import LLM, Agent, Conversation
from openhands.sdk.context.prompts import presets
from openhands.sdk.context.prompts.section import PromptContext, SecretInfo
from openhands.sdk.context.prompts.sections import dynamic, static
from openhands.sdk.llm.utils import model_prompt_spec
from openhands.sdk.tool import Tool
from openhands.sdk.tool.builtins import BUILT_IN_TOOL_CLASSES
from openhands.sdk.tool.builtins.switch_llm import _DESCRIPTION_TEMPLATE
from openhands.sdk.tool.registry import list_registered_tools

WORKING_DIR = "/__actor_box_working_dir__"
MARK = "@@ACTOR_BOX@@"


def section_entries():
    out = []
    for section in presets._DEFAULT_STATIC_SECTIONS:
        persona = isinstance(section, presets._ReplacedByPersona)
        inner = section.section if persona else section
        entry = {"name": inner.name, "replaced_by_persona": persona}
        body = getattr(type(inner), "body", None)
        if isinstance(body, str):
            entry["body"] = body
        out.append(entry)
    return out


def prompt_data():
    memory = static.MemorySection
    risk = static.SecurityRiskAssessmentSection()
    risk_cli = risk.render(PromptContext(template_kwargs={"llm_security_analyzer": True}))
    risk_sandbox = risk.render(
        PromptContext(template_kwargs={"llm_security_analyzer": True, "cli_mode": False})
    )
    secrets = dynamic.CustomSecretsSection().render(
        PromptContext(secret_infos=(SecretInfo(name=MARK),))
    )
    head, tail = secrets.split(f"\n* **${MARK}**\n")
    return {
        "static": section_entries(),
        "default_soul": static.SoulSection._DEFAULT_SOUL,
        "memory_agents_md": memory._AGENTS_MD_GUIDANCE,
        "memory_two_tier": memory._TWO_TIER_GUIDANCE,
        "risk_cli": risk_cli,
        "risk_sandbox": risk_sandbox,
        "important_by_family": static.ModelSpecificSection._IMPORTANT_BY_FAMILY,
        "important_by_variant": static.ModelSpecificSection._IMPORTANT_BY_VARIANT,
        "dynamic_order": [s.name for s in presets._DYNAMIC_SECTIONS],
        "secrets_head": head,
        "secrets_tail": tail,
    }


def model_spec():
    return {
        "families": model_prompt_spec._MODEL_FAMILY_PATTERNS,
        "variants": model_prompt_spec._MODEL_VARIANT_PATTERNS,
    }


def make_conversation(working_dir, specs, defaults):
    llm = LLM(model="openai/fake-model", base_url="http://127.0.0.1:9/v1", api_key="k")
    agent = Agent(llm=llm, tools=specs, include_default_tools=defaults)
    conversation = Conversation(agent=agent, workspace=working_dir, persistence_dir=None, visualizer=None)
    conversation._ensure_agent_ready()
    return conversation


def tool_entries(working_dir, spec=None, default=None):
    specs = [Tool(name=spec)] if spec else []
    defaults = [default] if default else []
    conversation = make_conversation(working_dir, specs, defaults)
    out = []
    for tool in conversation.agent.tools_map.values():
        if default is None and tool.name in ("finish", "think"):
            continue
        entry = {
            "name": tool.name,
            "event": json.loads(tool.model_dump_json(exclude_none=True)),
            "openai": tool.to_openai_tool(add_security_risk_prediction=True),
            "prompt_guidance": tool.prompt_guidance,
        }
        out.append(json.loads(json.dumps(entry).replace(working_dir, WORKING_DIR)))
    return out


def tools_data():
    a = tempfile.mkdtemp(prefix="wd-a-")
    b = tempfile.mkdtemp(prefix="wd-b-longer-")
    specs, builtins, unsupported = {}, {}, {}
    for name in list_registered_tools():
        try:
            first, second = tool_entries(a, spec=name), tool_entries(b, spec=name)
        except Exception as exc:
            unsupported[name] = f"{type(exc).__name__}: {exc}"[:300]
            continue
        if first != second:
            unsupported[name] = "its definition depends on more than the working directory"
        else:
            specs[name] = first
    for name in BUILT_IN_TOOL_CLASSES:
        try:
            first, second = tool_entries(a, default=name), tool_entries(b, default=name)
        except Exception as exc:
            unsupported[name] = f"{type(exc).__name__}: {exc}"[:300]
            continue
        if first != second:
            unsupported[name] = "its definition depends on more than the working directory"
            continue
        if name == "SwitchLLMTool":
            for entry in first:
                text = json.dumps(entry)
                listed = json.dumps(_DESCRIPTION_TEMPLATE.format(profiles="- No saved LLM profiles are currently available."))[1:-1]
                template = json.dumps(_DESCRIPTION_TEMPLATE)[1:-1]
                entry.clear()
                entry.update(json.loads(text.replace(listed, template)))
        builtins[name] = first
    return {"specs": specs, "builtins": builtins, "unsupported": unsupported}


FEATURES = [
    "supports_reasoning_effort",
    "thinking_mode",
    "supports_sampling_params",
    "supports_prompt_cache",
    "supports_prompt_cache_key",
    "supports_stop_words",
    "supports_responses_api",
    "force_string_serializer",
    "send_reasoning_content",
    "supports_prompt_cache_retention",
    "supports_vision",
]


def features(model):
    llm = LLM(model=model, base_url="http://127.0.0.1:9/v1", api_key="k")
    f = llm._model_features()
    out = {k: getattr(f, k) for k in FEATURES}
    out["sources"] = dict(f.sources)
    out["max_output_tokens"] = llm.effective_max_output_tokens
    out["max_input_tokens"] = llm.effective_max_input_tokens
    out["uses_responses_api"] = llm.uses_responses_api()
    out["vision_active"] = llm.vision_is_active()
    out["native_tool_calling"] = llm.native_tool_calling
    return out


def model_features(catalog_path):
    catalog = json.loads(Path(catalog_path).read_text())
    models = ["openai/fake-model"]
    for provider, names in (catalog.get("verified") or {}).items():
        for name in names:
            models.append(name if "/" in name else f"{provider}/{name}")
    out = {}
    for model in models:
        try:
            out[model] = features(model)
        except Exception as exc:
            print(f"skipped {model}: {exc}", file=sys.stderr)
    return out


def main():
    out = {
        "generated_from": {
            "openhands-sdk": version("openhands-sdk"),
            "openhands-tools": version("openhands-tools"),
            "litellm": version("litellm"),
        },
        "working_dir": WORKING_DIR,
        "prompt": prompt_data(),
        "model_prompt_spec": model_spec(),
        "tools": tools_data(),
        "model_features": model_features(sys.argv[1]),
    }
    json.dump(out, sys.stdout, indent=1, ensure_ascii=False, sort_keys=False)
    print()
    sys.stdout.flush()
    os._exit(0)


if __name__ == "__main__":
    main()
