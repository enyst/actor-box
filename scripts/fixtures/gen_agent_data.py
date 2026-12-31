"""Record what the SDK's agent puts in front of the model, for actor-box.

Writes `priv/python/agent_data.json`:

- `prompt`: the system prompt's section texts, taken from the SDK's section
  registry (`openhands.sdk.context.prompts`): every static body in
  registration order with the guard it needs, the variants of the
  templated ones (the memory guidance, the risk tiers, the model-specific
  `<IMPORTANT>` blocks), the default soul, and the dynamic sections
  rendered with marker inputs so actor-box only fills them in; `presets`
  the static sections of the project presets (`project_coordinator`,
  `project_worker`, with the lines their <MEMORY> and <SECURITY> add);
- `responses_bridge`: the OpenAI models LiteLLM's `completion` sends to
  `/responses` instead of chat completions (its Responses bridge);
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
- `tools.scoped`: the delegation tools (`DELEGATION_TOOL_NAMES`) as an
  Agent Profile launch declares them, with
  `sub_agent_scope={"tools": true}`: which registered sub-agents are
  offered depends on the agent's own tools, so `definitions` lists each
  registered definition with the canonical names of the tools it needs
  (conversation-local ones left out, as `SubAgentScope.missing_from`
  does), and `variants` holds each tool's entries for every offered set
  (keyed by the offered names, sorted and joined with commas), created
  with every combination of those tools beside it;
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
from openhands.sdk.subagent.registry import get_registered_agent_definitions
from openhands.sdk.subagent.scope import (
    DELEGATION_TOOL_NAMES,
    SUB_AGENT_SCOPE_PARAM,
    _conversation_local,
)
from openhands.sdk.tool.defaults import canonical_tool_name
from openhands.sdk.tool.registry import list_registered_tools

WORKING_DIR = "/__actor_box_working_dir__"
MARK = "@@ACTOR_BOX@@"


def section_entries(sections=None):
    # Each static section of a preset: its name, whether a persona replaces
    # it, its text when it is fixed, and for the project variants of
    # <MEMORY> and <SECURITY> the lines they add inside the block.
    from openhands.sdk.context.prompts.sections import project

    inserts = {
        project.WorkerMemorySection: ["MEMORY", project.WorkerMemorySection._THREE_MEMORIES],
        project.ProjectSecuritySection: ["SECURITY", project.ProjectSecuritySection._WHO_APPROVES],
    }
    out = []
    for section in presets._DEFAULT_STATIC_SECTIONS if sections is None else sections:
        persona = isinstance(section, presets._ReplacedByPersona)
        inner = section.section if persona else section
        entry = {"name": inner.name, "replaced_by_persona": persona}
        body = getattr(type(inner), "body", None)
        if isinstance(body, str):
            entry["body"] = body
        if type(inner) in inserts:
            entry["insert"] = inserts[type(inner)]
        out.append(entry)
    return out


def preset_entries():
    from openhands.sdk.agent.base import _PRESET_BY_FILENAME

    by_preset = {
        "project_coordinator": presets._PROJECT_COORDINATOR_STATIC_SECTIONS,
        "project_worker": presets._PROJECT_WORKER_STATIC_SECTIONS,
    }
    return {
        "static": {name: section_entries(sections) for name, sections in by_preset.items()},
        "by_filename": {f: str(p) for f, p in _PRESET_BY_FILENAME.items()},
    }


def skill_knowledge():
    # skill_knowledge_info.j2 for one triggered skill with and without a
    # location, and for two: the text around the markers.
    from openhands.sdk.context.agent_context import PROMPT_DIR, SkillKnowledge, render_template

    def render(agents):
        return render_template(prompt_dir=str(PROMPT_DIR), template_name="skill_knowledge_info.j2", triggered_agents=agents)

    def k(i, location):
        return SkillKnowledge(name=f"{MARK}N{i}", trigger=f"{MARK}T{i}", content=f"{MARK}C{i}", location=location)

    return {
        "with_location": render([k(1, MARK + "L1")]),
        "without_location": render([k(1, None)]),
        "two": render([k(1, MARK + "L1"), k(2, None)]),
    }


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
    repo = dynamic.RepoContextSection().render(PromptContext(repo_skills=((MARK + "N", MARK + "C"),)))
    repo_head, repo_tail = repo.split(f"\n[BEGIN context from [{MARK}N]]\n{MARK}C\n[END Context]\n")
    available = dynamic.AvailableSkillsSection().render(PromptContext(available_skills_prompt=MARK))
    available_head, available_tail = available.split(MARK)
    return {
        "static": section_entries(),
        "presets": preset_entries(),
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
        "repo_context_head": repo_head,
        "repo_context_tail": repo_tail,
        "available_skills_head": available_head,
        "available_skills_tail": available_tail,
        "skill_knowledge": skill_knowledge(),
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


def tool_entries(working_dir, spec=None, default=None, params=None):
    specs = [Tool(name=spec, params=params or {})] if spec else []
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


def scoped_entries(working_dir, name, beside):
    scoped = Tool(name=name, params={SUB_AGENT_SCOPE_PARAM: {"tools": True}})
    conversation = make_conversation(working_dir, [scoped, *(Tool(name=t) for t in beside)], [])
    out = []
    for tool in conversation.agent.tools_map.values():
        if tool.name in ("finish", "think") or tool.name in {
            t.name for b in beside for t in tool_classes(b)
        }:
            continue
        entry = {
            "name": tool.name,
            "event": json.loads(tool.model_dump_json(exclude_none=True)),
            "openai": tool.to_openai_tool(add_security_risk_prediction=True),
            "prompt_guidance": tool.prompt_guidance,
        }
        out.append(json.loads(json.dumps(entry).replace(working_dir, WORKING_DIR)))
    return out


_BESIDE = {}


def tool_classes(name):
    # The tool names a spec `name` creates on its own (cached).
    if name not in _BESIDE:
        _BESIDE[name] = [
            type("T", (), {"name": e["name"]}) for e in tool_entries(tempfile.mkdtemp(), spec=name)
        ]
    return _BESIDE[name]


def offered(definitions, parent):
    return ",".join(sorted(d["name"] for d in definitions if not set(d["tools"]) - parent))


def scoped_data():
    from itertools import combinations

    definitions = []
    for d in sorted(get_registered_agent_definitions(), key=lambda d: d.name):
        needs = sorted({canonical_tool_name(t) for t in d.tools if not _conversation_local(canonical_tool_name(t))})
        definitions.append({"name": d.name, "tools": needs})
    candidates = sorted({t for d in definitions for t in d["tools"]})
    a = tempfile.mkdtemp(prefix="wd-a-")
    b = tempfile.mkdtemp(prefix="wd-b-longer-")
    variants = {}
    for name in DELEGATION_TOOL_NAMES:
        by_offer = {}
        for n in range(len(candidates) + 1):
            for beside in combinations(candidates, n):
                parent = {canonical_tool_name(name), *beside}
                key = offered(definitions, parent)
                first, second = scoped_entries(a, name, beside), scoped_entries(b, name, beside)
                assert first == second, (name, beside)
                if key in by_offer:
                    assert by_offer[key] == first, (name, beside)
                else:
                    by_offer[key] = first
        variants[name] = by_offer
    return {"definitions": definitions, "variants": variants}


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
    with_params = {}
    for name, params in PARAM_VARIANTS:
        first = tool_entries(a, spec=name, params=params)
        assert first == tool_entries(b, spec=name, params=params), name
        with_params.setdefault(name, []).append({"params": params, "entries": first})
    return {
        "specs": specs,
        "builtins": builtins,
        "unsupported": unsupported,
        "scoped": scoped_data(),
        "with_params": with_params,
    }


# Specs the server itself starts with parameters: a project coordinator's
# ask_user (project_service.start_coordinator).
PARAM_VARIANTS = [("ask_user", {"for_conversations": True})]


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
    out = catalog_features(catalog_path)
    # The models LiteLLM's completion bridges to /responses, with and
    # without their provider: a saved judge profile may name any of them.
    for name in responses_bridge():
        for model in (f"openai/{name}", name):
            if model not in out:
                try:
                    out[model] = features(model)
                except Exception as exc:
                    print(f"skipped {model}: {exc}", file=sys.stderr)
    return out


def catalog_features(catalog_path):
    catalog = json.loads(Path(catalog_path).read_text())
    # The credential gate's only model (egress.py) is called without a
    # catalog entry; it is priced from LiteLLM's table (`prices`), which
    # actor-box does not carry for other models.
    models = ["openai/fake-model", "openai/gpt-4o-mini"]
    for provider, names in (catalog.get("verified") or {}).items():
        for name in names:
            models.append(name if "/" in name else f"{provider}/{name}")
    out = {}
    for model in models:
        try:
            out[model] = features(model)
            if model == "openai/gpt-4o-mini":
                import litellm

                cost = litellm.model_cost["gpt-4o-mini"]
                out[model]["prices"] = {
                    k: cost[k] for k in ("input_cost_per_token", "output_cost_per_token", "cache_read_input_token_cost")
                }
        except Exception as exc:
            print(f"skipped {model}: {exc}", file=sys.stderr)
    return out


def responses_bridge():
    """The OpenAI models LiteLLM's completion sends to /responses (its
    Responses bridge: model info `mode: "responses"`), sorted."""
    import litellm
    from litellm.responses.bridge_check import responses_api_bridge_check

    out = []
    for name, info in litellm.model_cost.items():
        if info.get("litellm_provider") != "openai":
            continue
        model_info, _ = responses_api_bridge_check(name, "openai")
        if model_info.get("mode") == "responses":
            out.append(name)
    return sorted(out)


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
        "responses_bridge": responses_bridge(),
    }
    json.dump(out, sys.stdout, indent=1, ensure_ascii=False, sort_keys=False)
    print()
    sys.stdout.flush()
    os._exit(0)


if __name__ == "__main__":
    main()
